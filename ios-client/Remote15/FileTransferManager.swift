import Foundation
import Combine
import CryptoKit

/// Manages bidirectional chunked file transfers over the existing YueYao TCP connection (v1.1.0+):
/// - Upload: iPhone file picker -> Android `/sdcard/Download/YueYao/` (128 KB chunks, bounded in-flight window,
///   streaming SHA-256 verification, resume via `.part` on reconnect, cancel).
/// - Download: Browse Android `/sdcard/Download/YueYao/` -> stream to iOS temporary staging file ->
///   verify SHA-256 -> expose clean local file URL for Save to Files / Share sheet.
/// - Sends chunks paced by `.contentProcessed` + receiver ACK window so heartbeat/touch/video are never starved.
final class FileTransferManager: ObservableObject {
    enum Direction: String {
        case upload = "发送到安卓"
        case download = "从安卓下载"
    }

    struct ActiveTransfer: Equatable {
        let transferId: UInt32
        let direction: Direction
        let fileName: String
        let totalBytes: Int64
        var transferredBytes: Int64
        var speedMBps: Double
        var resumed: Bool
        var phaseText: String

        var progress: Double {
            guard totalBytes > 0 else { return 1.0 }
            return min(1.0, max(0.0, Double(transferredBytes) / Double(totalBytes)))
        }
    }

    struct CompletedDownload: Identifiable, Equatable {
        let id = UUID()
        let fileName: String
        let localURL: URL
        let size: Int64
        let sha256: String
        let completedAt: Date
    }

    static let defaultChunkSize: Int = 131_072 // 128 KB
    static let defaultWindowChunks: Int = 4    // 512 KB bounded in-flight

    @Published private(set) var remoteDirectory: String = "/sdcard/Download/YueYao"
    @Published private(set) var remoteFiles: [RemoteProtocol.RemoteFileEntry] = []
    @Published private(set) var isLoadingList: Bool = false
    @Published private(set) var listError: String? = nil
    @Published private(set) var activeTransfer: ActiveTransfer? = nil
    @Published private(set) var statusBanner: String? = nil
    @Published private(set) var errorMessage: String? = nil
    @Published private(set) var completedDownloads: [CompletedDownload] = []

    /// Callback injected by ConnectionManager to transmit frames over the live NWConnection.
    /// The completion closure fires once the TCP stack accepts the bytes (.contentProcessed),
    /// keeping upload send buffering shallow so pings & touches stay responsive.
    var sendFrame: ((Data, @escaping (Bool) -> Void) -> Void)?

    private let ioQueue = DispatchQueue(label: "com.dandan.remote15.filetransfer", qos: .utility)
    private var nextTransferId: UInt32 = 1

    private final class UploadJob {
        let transferId: UInt32
        let localURL: URL
        let securityScoped: Bool
        let fileName: String
        let totalSize: Int64
        let sha256: String
        let chunkSize: Int
        let startDate = Date()
        var fileHandle: FileHandle?
        var sendOffset: Int64 = 0
        var ackedBytes: Int64 = 0
        var windowBytes: Int64 = Int64(defaultChunkSize * defaultWindowChunks)
        var awaitingSendCompletion = false
        var accepted = false
        var resumed = false
        var cancelled = false
        var finishedSending = false

        init(
            transferId: UInt32,
            localURL: URL,
            securityScoped: Bool,
            fileName: String,
            totalSize: Int64,
            sha256: String,
            chunkSize: Int
        ) {
            self.transferId = transferId
            self.localURL = localURL
            self.securityScoped = securityScoped
            self.fileName = fileName
            self.totalSize = totalSize
            self.sha256 = sha256
            self.chunkSize = chunkSize
        }

        func cleanup() {
            try? fileHandle?.close()
            fileHandle = nil
            if securityScoped {
                localURL.stopAccessingSecurityScopedResource()
            }
        }
    }

    private final class DownloadJob {
        let transferId: UInt32
        let requestedName: String
        var fileName: String
        var totalSize: Int64 = 0
        var expectedSha256: String = ""
        var chunkSize: Int = defaultChunkSize
        var partURL: URL?
        var fileHandle: FileHandle?
        var hasher = SHA256()
        var receivedBytes: Int64 = 0
        var resumed = false
        let startDate = Date()
        var cancelled = false

        init(transferId: UInt32, requestedName: String) {
            self.transferId = transferId
            self.requestedName = requestedName
            self.fileName = requestedName
        }

        func closeHandle() {
            try? fileHandle?.close()
            fileHandle = nil
        }
    }

    private var currentUpload: UploadJob?
    private var currentDownload: DownloadJob?

    func refreshRemoteList() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.publish {
                self.isLoadingList = true
                self.listError = nil
            }
            self.transmit(RemoteProtocol.encodeFileListReq())
        }
    }

    func startUpload(pickedURL: URL) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.currentUpload == nil && self.currentDownload == nil else {
                self.publish { self.errorMessage = "当前已有正在进行的文件传输，请先等待完成或取消" }
                return
            }

            let scoped = pickedURL.startAccessingSecurityScopedResource()
            let fileName = pickedURL.lastPathComponent
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: pickedURL.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let tid = self.allocateTransferId()

                self.publish {
                    self.errorMessage = nil
                    self.statusBanner = nil
                    self.activeTransfer = ActiveTransfer(
                        transferId: tid,
                        direction: .upload,
                        fileName: fileName,
                        totalBytes: size,
                        transferredBytes: 0,
                        speedMBps: 0,
                        resumed: false,
                        phaseText: "正在计算 SHA-256 校验..."
                    )
                }

                let sha256 = try Self.computeFileSha256(url: pickedURL)
                let handle = try FileHandle(forReadingFrom: pickedURL)
                let job = UploadJob(
                    transferId: tid,
                    localURL: pickedURL,
                    securityScoped: scoped,
                    fileName: fileName,
                    totalSize: size,
                    sha256: sha256,
                    chunkSize: Self.defaultChunkSize
                )
                job.fileHandle = handle
                self.currentUpload = job

                let offer = RemoteProtocol.FileOfferPayload(
                    transferId: tid,
                    name: fileName,
                    size: size,
                    sha256: sha256,
                    chunkSize: job.chunkSize,
                    overwrite: false
                )
                self.transmit(RemoteProtocol.encodeFileOffer(offer))
                DiagnosticLogStore.shared.log(
                    .session,
                    "File upload offer sent: id=\(tid), size=\(size)B"
                )
            } catch {
                if scoped {
                    pickedURL.stopAccessingSecurityScopedResource()
                }
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "无法读取所选文件：\(error.localizedDescription)"
                }
            }
        }
    }

    func startDownload(entry: RemoteProtocol.RemoteFileEntry) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.currentUpload == nil && self.currentDownload == nil else {
                self.publish { self.errorMessage = "当前已有正在进行的文件传输，请先等待完成或取消" }
                return
            }

            let tid = self.allocateTransferId()
            let job = DownloadJob(transferId: tid, requestedName: entry.name)
            job.totalSize = entry.size
            self.currentDownload = job

            self.publish {
                self.errorMessage = nil
                self.statusBanner = nil
                self.activeTransfer = ActiveTransfer(
                    transferId: tid,
                    direction: .download,
                    fileName: entry.name,
                    totalBytes: entry.size,
                    transferredBytes: 0,
                    speedMBps: 0,
                    resumed: false,
                    phaseText: "正在请求手机端校验并准备文件..."
                )
            }

            let req = RemoteProtocol.FileGetPayload(
                transferId: tid,
                name: entry.name,
                offset: 0,
                chunkSize: Self.defaultChunkSize
            )
            self.transmit(RemoteProtocol.encodeFileGet(req))
            DiagnosticLogStore.shared.log(
                .session,
                "File download requested: id=\(tid), size=\(entry.size)B"
            )
        }
    }

    func cancelActiveTransfer() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            if let up = self.currentUpload {
                up.cancelled = true
                up.cleanup()
                self.currentUpload = nil
                self.transmit(RemoteProtocol.encodeFileCancel(transferId: up.transferId, reason: "user-cancelled"))
                self.publish {
                    self.activeTransfer = nil
                    self.statusBanner = "已取消发送：\(up.fileName)"
                }
                DiagnosticLogStore.shared.log(.session, "File upload cancelled by user: id=\(up.transferId)")
            }
            if let dl = self.currentDownload {
                dl.cancelled = true
                dl.closeHandle()
                if let part = dl.partURL {
                    try? FileManager.default.removeItem(at: part)
                }
                self.currentDownload = nil
                self.transmit(RemoteProtocol.encodeFileCancel(transferId: dl.transferId, reason: "user-cancelled"))
                self.publish {
                    self.activeTransfer = nil
                    self.statusBanner = "已取消下载：\(dl.fileName)"
                }
                DiagnosticLogStore.shared.log(.session, "File download cancelled by user: id=\(dl.transferId)")
            }
        }
    }

    /// Called when TCP disconnects. Preserves `.part` staging files on disk so a subsequent
    /// attempt can resume from the last written byte.
    func handleConnectionClosed() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            var interrupted = false
            if let up = self.currentUpload {
                up.cancelled = true
                up.cleanup()
                self.currentUpload = nil
                interrupted = true
            }
            if let dl = self.currentDownload {
                dl.cancelled = true
                dl.closeHandle()
                // Keep dl.partURL intact for resume on reconnect!
                self.currentDownload = nil
                interrupted = true
            }
            self.publish {
                self.isLoadingList = false
                self.activeTransfer = nil
                if interrupted {
                    self.errorMessage = "连接已断开，传输已暂停（重连后重选同文件支持断点续传）"
                }
            }
        }
    }

    // MARK: - Inbound Protocol Handlers

    func handleListResponse(_ payload: Data) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard let resp = try? JSONDecoder().decode(RemoteProtocol.FileListResponse.self, from: payload) else {
                self.publish {
                    self.isLoadingList = false
                    self.listError = "解析手机文件列表失败"
                }
                return
            }
            self.publish {
                self.isLoadingList = false
                if let dir = resp.dir, !dir.isEmpty {
                    self.remoteDirectory = dir
                }
                if resp.ok {
                    self.remoteFiles = resp.files
                    self.listError = nil
                } else {
                    self.remoteFiles = []
                    self.listError = Self.localizedDetail(resp.detail)
                }
            }
        }
    }

    func handleFileOffer(_ payload: Data) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard let offer = try? JSONDecoder().decode(RemoteProtocol.FileOfferPayload.self, from: payload),
                  let dl = self.currentDownload,
                  dl.transferId == offer.transferId,
                  !dl.cancelled else {
                return
            }

            dl.fileName = offer.name
            dl.totalSize = offer.size
            dl.expectedSha256 = offer.sha256.lowercased()
            dl.chunkSize = max(16_384, min(262_144, offer.chunkSize))

            do {
                let stageDir = Self.stagingDirectory()
                try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
                let shaPrefix = String(dl.expectedSha256.prefix(12))
                let safeName = offer.name.replacingOccurrences(of: "/", with: "_")
                let partURL = stageDir.appendingPathComponent(".yueyao-\(shaPrefix)-\(safeName).part")
                dl.partURL = partURL

                var resumeOffset: Int64 = 0
                var hasher = SHA256()
                if offer.size > 0, FileManager.default.fileExists(atPath: partURL.path) {
                    let existing = ((try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
                    if existing > 0 && existing < offer.size {
                        try Self.feedFileIntoHasher(url: partURL, hasher: &hasher, maxBytes: existing)
                        resumeOffset = existing
                    } else {
                        try? FileManager.default.removeItem(at: partURL)
                    }
                } else if FileManager.default.fileExists(atPath: partURL.path) {
                    try? FileManager.default.removeItem(at: partURL)
                }

                if !FileManager.default.fileExists(atPath: partURL.path) {
                    FileManager.default.createFile(atPath: partURL.path, contents: nil)
                }
                let fh = try FileHandle(forWritingTo: partURL)
                if resumeOffset > 0 {
                    try fh.seek(toOffset: UInt64(resumeOffset))
                }
                dl.fileHandle = fh
                dl.hasher = hasher
                dl.receivedBytes = resumeOffset
                dl.resumed = resumeOffset > 0

                let accept = RemoteProtocol.FileAcceptPayload(
                    transferId: dl.transferId,
                    ok: true,
                    offset: resumeOffset,
                    resumed: dl.resumed,
                    windowChunks: Self.defaultWindowChunks,
                    savedName: nil,
                    detail: "ok"
                )
                self.transmit(RemoteProtocol.encodeFileAccept(accept))

                self.publish {
                    self.activeTransfer = ActiveTransfer(
                        transferId: dl.transferId,
                        direction: .download,
                        fileName: dl.fileName,
                        totalBytes: dl.totalSize,
                        transferredBytes: dl.receivedBytes,
                        speedMBps: 0,
                        resumed: dl.resumed,
                        phaseText: dl.resumed ? "断点续传下载中..." : "正在下载..."
                    )
                }

                if dl.totalSize == 0 {
                    self.finalizeDownload(dl)
                }
            } catch {
                dl.closeHandle()
                self.currentDownload = nil
                let reject = RemoteProtocol.FileAcceptPayload(
                    transferId: dl.transferId,
                    ok: false,
                    offset: 0,
                    resumed: false,
                    windowChunks: nil,
                    savedName: nil,
                    detail: error.localizedDescription
                )
                self.transmit(RemoteProtocol.encodeFileAccept(reject))
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "准备本地暂存文件失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func handleFileAccept(_ payload: Data) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard let accept = try? JSONDecoder().decode(RemoteProtocol.FileAcceptPayload.self, from: payload),
                  let up = self.currentUpload,
                  up.transferId == accept.transferId,
                  !up.cancelled else {
                return
            }

            guard accept.ok else {
                up.cleanup()
                self.currentUpload = nil
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "手机端拒绝接收：\(Self.localizedDetail(accept.detail))"
                }
                return
            }

            let offset = max(0, min(accept.offset, up.totalSize))
            let windowChunks = max(1, min(8, accept.windowChunks ?? Self.defaultWindowChunks))
            up.accepted = true
            up.resumed = accept.resumed ?? (offset > 0)
            up.sendOffset = offset
            up.ackedBytes = offset
            up.windowBytes = Int64(windowChunks * up.chunkSize)

            do {
                if offset > 0 {
                    try up.fileHandle?.seek(toOffset: UInt64(offset))
                }
            } catch {
                up.cleanup()
                self.currentUpload = nil
                self.transmit(RemoteProtocol.encodeFileCancel(transferId: up.transferId, reason: "seek-failed"))
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "断点定位失败：\(error.localizedDescription)"
                }
                return
            }

            self.publish {
                self.activeTransfer = ActiveTransfer(
                    transferId: up.transferId,
                    direction: .upload,
                    fileName: up.fileName,
                    totalBytes: up.totalSize,
                    transferredBytes: offset,
                    speedMBps: 0,
                    resumed: up.resumed,
                    phaseText: up.resumed ? "断点续传发送中..." : "正在发送..."
                )
            }

            self.pumpUploadLocked()
        }
    }

    func handleFileChunk(_ payload: Data) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard let chunk = RemoteProtocol.parseFileChunk(payload),
                  let dl = self.currentDownload,
                  dl.transferId == chunk.transferId,
                  !dl.cancelled else {
                return
            }

            let expected = UInt64(max(0, dl.receivedBytes))
            guard chunk.offset == expected,
                  dl.receivedBytes + Int64(chunk.data.count) <= dl.totalSize else {
                dl.closeHandle()
                if let p = dl.partURL { try? FileManager.default.removeItem(at: p) }
                self.currentDownload = nil
                self.transmit(RemoteProtocol.encodeFileCancel(transferId: dl.transferId, reason: "offset-mismatch"))
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "下载分片偏移异常，已中止"
                }
                return
            }

            do {
                if !chunk.data.isEmpty {
                    try dl.fileHandle?.write(contentsOf: chunk.data)
                    dl.hasher.update(data: chunk.data)
                    dl.receivedBytes += Int64(chunk.data.count)
                }
                let ack = RemoteProtocol.FileAckPayload(
                    transferId: dl.transferId,
                    receivedBytes: dl.receivedBytes,
                    nextOffset: dl.receivedBytes,
                    creditChunks: 1
                )
                self.transmit(RemoteProtocol.encodeFileAck(ack))

                let elapsed = max(0.05, Date().timeIntervalSince(dl.startDate))
                let speed = (Double(dl.receivedBytes) / (1024.0 * 1024.0)) / elapsed
                self.publish {
                    self.activeTransfer = ActiveTransfer(
                        transferId: dl.transferId,
                        direction: .download,
                        fileName: dl.fileName,
                        totalBytes: dl.totalSize,
                        transferredBytes: dl.receivedBytes,
                        speedMBps: speed,
                        resumed: dl.resumed,
                        phaseText: "正在下载..."
                    )
                }

                if dl.receivedBytes == dl.totalSize {
                    self.finalizeDownload(dl)
                }
            } catch {
                dl.closeHandle()
                self.currentDownload = nil
                self.transmit(RemoteProtocol.encodeFileCancel(transferId: dl.transferId, reason: "disk-write-error"))
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "写入本地暂存文件失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func handleFileAck(_ payload: Data) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard let ack = try? JSONDecoder().decode(RemoteProtocol.FileAckPayload.self, from: payload),
                  let up = self.currentUpload,
                  up.transferId == ack.transferId,
                  !up.cancelled else {
                return
            }
            if ack.receivedBytes > up.ackedBytes {
                up.ackedBytes = ack.receivedBytes
            }
            let elapsed = max(0.05, Date().timeIntervalSince(up.startDate))
            let speed = (Double(up.ackedBytes) / (1024.0 * 1024.0)) / elapsed
            self.publish {
                self.activeTransfer = ActiveTransfer(
                    transferId: up.transferId,
                    direction: .upload,
                    fileName: up.fileName,
                    totalBytes: up.totalSize,
                    transferredBytes: up.ackedBytes,
                    speedMBps: speed,
                    resumed: up.resumed,
                    phaseText: up.ackedBytes >= up.totalSize ? "正在核验手机端 SHA-256..." : "正在发送..."
                )
            }
            self.pumpUploadLocked()
        }
    }

    func handleFileDone(_ payload: Data) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard let done = try? JSONDecoder().decode(RemoteProtocol.FileDonePayload.self, from: payload),
                  let up = self.currentUpload,
                  up.transferId == done.transferId else {
                return
            }
            up.cleanup()
            self.currentUpload = nil

            let elapsed = max(0.05, Date().timeIntervalSince(up.startDate))
            let speed = (Double(up.totalSize) / (1024.0 * 1024.0)) / elapsed
            if done.ok {
                let savedName = done.savedName ?? up.fileName
                DiagnosticLogStore.shared.log(
                    .session,
                    String(format: "File upload complete: id=%u size=%lldB %.2fs %.2fMB/s sha256=OK", up.transferId, up.totalSize, elapsed, speed)
                )
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = nil
                    self.statusBanner = String(format: "发送完成（SHA-256 校验通过，%.1f MB/s）：%@", speed, savedName)
                }
                // Refresh Android directory list so newly uploaded file appears immediately
                self.transmit(RemoteProtocol.encodeFileListReq())
            } else {
                DiagnosticLogStore.shared.log(
                    .error,
                    "File upload failed: id=\(up.transferId) detail=\(done.detail ?? "unknown")"
                )
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "发送校验失败：\(Self.localizedDetail(done.detail))"
                }
            }
        }
    }

    func handleFileCancel(_ payload: Data) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let cancel = try? JSONDecoder().decode(RemoteProtocol.FileCancelPayload.self, from: payload)
            let tid = cancel?.transferId
            let reason = Self.localizedDetail(cancel?.reason)

            if let up = self.currentUpload, (tid == nil || up.transferId == tid) {
                up.cancelled = true
                up.cleanup()
                self.currentUpload = nil
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "手机端取消了上传：\(reason)"
                }
            }
            if let dl = self.currentDownload, (tid == nil || dl.transferId == tid) {
                dl.cancelled = true
                dl.closeHandle()
                if let p = dl.partURL { try? FileManager.default.removeItem(at: p) }
                self.currentDownload = nil
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "手机端取消了下载：\(reason)"
                }
            }
        }
    }

    // MARK: - Internal Upload Pump & Download Finalize

    private func pumpUploadLocked() {
        guard let up = currentUpload, up.accepted, !up.cancelled, !up.finishedSending, !up.awaitingSendCompletion else {
            return
        }
        guard up.sendOffset < up.totalSize else {
            up.finishedSending = true
            return
        }
        guard (up.sendOffset - up.ackedBytes) < up.windowBytes else {
            return
        }

        do {
            guard let fh = up.fileHandle else { return }
            let chunk = try fh.read(upToCount: up.chunkSize) ?? Data()
            if chunk.isEmpty {
                up.finishedSending = true
                return
            }
            let offsetToSend = UInt64(up.sendOffset)
            up.sendOffset += Int64(chunk.count)
            up.awaitingSendCompletion = true

            let frame = RemoteProtocol.encodeFileChunk(
                transferId: up.transferId,
                offset: offsetToSend,
                data: chunk
            )
            transmit(frame) { [weak self] ok in
                self?.ioQueue.async { [weak self] in
                    guard let self = self, let cur = self.currentUpload, cur.transferId == up.transferId else {
                        return
                    }
                    cur.awaitingSendCompletion = false
                    if ok && !cur.cancelled {
                        self.pumpUploadLocked()
                    }
                }
            }
        } catch {
            up.cleanup()
            currentUpload = nil
            transmit(RemoteProtocol.encodeFileCancel(transferId: up.transferId, reason: "read-error"))
            publish {
                self.activeTransfer = nil
                self.errorMessage = "读取本地文件失败：\(error.localizedDescription)"
            }
        }
    }

    private func finalizeDownload(_ dl: DownloadJob) {
        dl.closeHandle()
        currentDownload = nil

        let actualSha = dl.hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard actualSha == dl.expectedSha256 else {
            if let p = dl.partURL { try? FileManager.default.removeItem(at: p) }
            let done = RemoteProtocol.FileDonePayload(
                transferId: dl.transferId,
                ok: false,
                sha256: actualSha,
                size: dl.receivedBytes,
                savedName: nil,
                detail: "sha256-mismatch"
            )
            transmit(RemoteProtocol.encodeFileDone(done))
            publish {
                self.activeTransfer = nil
                self.errorMessage = "下载文件 SHA-256 校验不匹配，已删除损坏暂存文件"
            }
            return
        }

        do {
            let outDir = Self.completedDownloadsDirectory()
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let safeName = dl.fileName.replacingOccurrences(of: "/", with: "_")
            let finalURL = Self.uniqueLocalURL(in: outDir, preferredName: safeName)
            if let partURL = dl.partURL {
                if FileManager.default.fileExists(atPath: finalURL.path) {
                    try FileManager.default.removeItem(at: finalURL)
                }
                try FileManager.default.moveItem(at: partURL, to: finalURL)
            }

            let done = RemoteProtocol.FileDonePayload(
                transferId: dl.transferId,
                ok: true,
                sha256: actualSha,
                size: dl.totalSize,
                savedName: finalURL.lastPathComponent,
                detail: "ok"
            )
            transmit(RemoteProtocol.encodeFileDone(done))

            let elapsed = max(0.05, Date().timeIntervalSince(dl.startDate))
            let speed = (Double(dl.totalSize) / (1024.0 * 1024.0)) / elapsed
            let record = CompletedDownload(
                fileName: dl.fileName,
                localURL: finalURL,
                size: dl.totalSize,
                sha256: actualSha,
                completedAt: Date()
            )
            DiagnosticLogStore.shared.log(
                .session,
                String(format: "File download complete: id=%u size=%lldB %.2fs %.2fMB/s sha256=OK", dl.transferId, dl.totalSize, elapsed, speed)
            )
            publish {
                self.activeTransfer = nil
                self.errorMessage = nil
                self.completedDownloads.insert(record, at: 0)
                if self.completedDownloads.count > 10 {
                    self.completedDownloads = Array(self.completedDownloads.prefix(10))
                }
                self.statusBanner = String(format: "下载完成（SHA-256 校验通过，%.1f MB/s），点击「保存/分享」导出", speed)
            }
        } catch {
            publish {
                self.activeTransfer = nil
                self.errorMessage = "保存已下载文件失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Helpers

    private func allocateTransferId() -> UInt32 {
        let id = nextTransferId
        nextTransferId &+= 1
        if nextTransferId == 0 { nextTransferId = 1 }
        return id
    }

    private func transmit(_ data: Data, completion: ((Bool) -> Void)? = nil) {
        if let sender = sendFrame {
            sender(data, completion ?? { _ in })
        } else {
            completion?(false)
        }
    }

    private func publish(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }

    private static func computeFileSha256(url: URL) throws -> String {
        var hasher = SHA256()
        try feedFileIntoHasher(url: url, hasher: &hasher, maxBytes: nil)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func feedFileIntoHasher(url: URL, hasher: inout SHA256, maxBytes: Int64?) throws {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var remaining = maxBytes
        while true {
            let chunkLen: Int
            if let rem = remaining {
                if rem <= 0 { break }
                chunkLen = Int(min(Int64(65_536), rem))
            } else {
                chunkLen = 65_536
            }
            guard let data = try fh.read(upToCount: chunkLen), !data.isEmpty else {
                break
            }
            hasher.update(data: data)
            if let rem = remaining {
                remaining = rem - Int64(data.count)
            }
        }
    }

    private static func stagingDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("YueYaoFileStaging", isDirectory: true)
    }

    private static func completedDownloadsDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("YueYaoDownloads", isDirectory: true)
    }

    private static func uniqueLocalURL(in dir: URL, preferredName: String) -> URL {
        let base = dir.appendingPathComponent(preferredName)
        if !FileManager.default.fileExists(atPath: base.path) {
            return base
        }
        let stem = base.deletingPathExtension().lastPathComponent
        let ext = base.pathExtension
        for n in 1...999 {
            let candidateName = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return dir.appendingPathComponent("\(UUID().uuidString)-\(preferredName)")
    }

    static func localizedDetail(_ detail: String?) -> String {
        switch detail ?? "" {
        case "device-locked": return "手机当前处于锁屏状态，请先解锁后再访问文件"
        case "storage-unavailable": return "手机存储目录暂不可用（请确认手机已解锁）"
        case "invalid-filename": return "文件名包含非法字符"
        case "file-not-found": return "手机端未找到该文件"
        case "sha256-mismatch": return "SHA-256 校验不一致"
        case "user-cancelled", "client-cancelled": return "已取消"
        case "": return "未知原因"
        default: return detail ?? "未知原因"
        }
    }

    static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
