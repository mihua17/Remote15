import Foundation
import Combine
import CryptoKit

/// Manages bidirectional chunked file transfers over the existing YueYao TCP connection (v1.1.0+):
/// - Upload: iPhone file picker -> Android `/sdcard/Download/YueYao/` (128 KB chunks, bounded in-flight window,
///   streaming SHA-256 verification, resume via `.part` on reconnect, cancel including mid-hash).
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

    static let defaultChunkSize: Int = FileTransferRules.defaultChunkSize
    static let defaultWindowChunks: Int = FileTransferRules.defaultWindowChunks
    private static let progressPublishMinInterval: TimeInterval = 0.08
    private static let transferStallTimeoutSeconds: TimeInterval = 30.0
    private static let listTimeoutSeconds: TimeInterval = 10.0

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
    private let cancelLock = NSLock()
    private var cancelledUploadHashes = Set<UInt32>()
    private var activeHashingTransferId: UInt32?
    private var nextTransferId: UInt32 = 1
    private var stallTimer: DispatchSourceTimer?
    private var listTimeoutWorkItem: DispatchWorkItem?
    private var lastTransferActivityDate = Date()

    private final class UploadJob {
        let transferId: UInt32
        let localURL: URL
        let securityScoped: Bool
        let fileName: String
        let totalSize: Int64
        let sha256: String
        let chunkSize: Int
        var transferStartDate = Date()
        var initialOffset: Int64 = 0
        var lastProgressPublishDate = Date.distantPast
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
        var initialOffset: Int64 = 0
        var receivedBytes: Int64 = 0
        var resumed = false
        var offerHandled = false
        var transferStartDate = Date()
        var lastProgressPublishDate = Date.distantPast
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

    deinit {
        stallTimer?.cancel()
        listTimeoutWorkItem?.cancel()
    }

    func refreshRemoteList() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.listTimeoutWorkItem?.cancel()
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.listTimeoutWorkItem = nil
                self.publish {
                    if self.isLoadingList {
                        self.isLoadingList = false
                        self.listError = "获取文件列表超时，请确认手机端守护进程已升级至 v1.1.0+"
                    }
                }
            }
            self.listTimeoutWorkItem = timeoutItem
            self.ioQueue.asyncAfter(deadline: .now() + Self.listTimeoutSeconds, execute: timeoutItem)

            self.publish {
                self.isLoadingList = true
                self.listError = nil
            }
            self.transmit(RemoteProtocol.encodeFileListReq()) { [weak self] ok in
                if !ok {
                    self?.ioQueue.async { [weak self] in
                        guard let self = self else { return }
                        self.listTimeoutWorkItem?.cancel()
                        self.listTimeoutWorkItem = nil
                        self.publish {
                            self.isLoadingList = false
                            self.listError = "发送文件列表请求失败，请确认连接正常"
                        }
                    }
                }
            }
        }
    }

    func reportPickerError(_ error: Error) {
        publish {
            self.errorMessage = "无法选择文件：\(error.localizedDescription)"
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
            let rawName = pickedURL.lastPathComponent
            let fileName = FileTransferRules.sanitizeOutgoingFileName(rawName)
            let tid = self.allocateTransferId()

            self.cancelLock.lock()
            self.cancelledUploadHashes.remove(tid)
            self.activeHashingTransferId = tid
            self.cancelLock.unlock()

            defer {
                self.cancelLock.lock()
                if self.activeHashingTransferId == tid {
                    self.activeHashingTransferId = nil
                }
                self.cancelledUploadHashes.remove(tid)
                self.cancelLock.unlock()
            }

            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: pickedURL.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0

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

                guard let sha256 = try Self.computeFileSha256(url: pickedURL, isCancelled: { [weak self] in
                    self?.isHashingCancelled(tid) ?? true
                }) else {
                    if scoped {
                        pickedURL.stopAccessingSecurityScopedResource()
                    }
                    self.publish {
                        self.activeTransfer = nil
                        if self.errorMessage == nil && self.statusBanner == nil {
                            self.statusBanner = "已取消发送：\(fileName)"
                        }
                    }
                    DiagnosticLogStore.shared.log(.session, "File upload cancelled during SHA-256 hash: id=\(tid)")
                    return
                }

                if self.isHashingCancelled(tid) {
                    if scoped {
                        pickedURL.stopAccessingSecurityScopedResource()
                    }
                    self.publish {
                        self.activeTransfer = nil
                    }
                    return
                }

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
                self.startStallWatchdogLocked()

                let offer = RemoteProtocol.FileOfferPayload(
                    transferId: tid,
                    name: fileName,
                    size: size,
                    sha256: sha256,
                    chunkSize: job.chunkSize,
                    overwrite: false
                )
                self.transmit(RemoteProtocol.encodeFileOffer(offer)) { [weak self] ok in
                    if !ok {
                        self?.handleUploadTransmitFailure(transferId: tid)
                    }
                }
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
            job.totalSize = max(0, entry.size)
            self.currentDownload = job
            self.startStallWatchdogLocked()

            self.publish {
                self.errorMessage = nil
                self.statusBanner = nil
                self.activeTransfer = ActiveTransfer(
                    transferId: tid,
                    direction: .download,
                    fileName: entry.name,
                    totalBytes: job.totalSize,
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
            self.transmit(RemoteProtocol.encodeFileGet(req)) { [weak self] ok in
                if !ok {
                    self?.ioQueue.async { [weak self] in
                        guard let self = self, let dl = self.currentDownload, dl.transferId == tid, !dl.cancelled else {
                            return
                        }
                        dl.cancelled = true
                        dl.closeHandle()
                        self.currentDownload = nil
                        self.stopStallWatchdogLocked()
                        self.publish {
                            self.activeTransfer = nil
                            self.errorMessage = "发送下载请求失败，请确认连接正常"
                        }
                    }
                }
            }
            DiagnosticLogStore.shared.log(
                .session,
                "File download requested: id=\(tid), size=\(entry.size)B"
            )
        }
    }

    func cancelActiveTransfer() {
        // Immediately signal any in-progress SHA-256 hashing on ioQueue to abort without waiting
        cancelLock.lock()
        if let hashingId = activeHashingTransferId {
            cancelledUploadHashes.insert(hashingId)
        }
        cancelLock.unlock()

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.stopStallWatchdogLocked()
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
        var interruptedHashing = false
        cancelLock.lock()
        if let hashingId = activeHashingTransferId {
            cancelledUploadHashes.insert(hashingId)
            interruptedHashing = true
        }
        cancelLock.unlock()

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.stopStallWatchdogLocked()
            self.listTimeoutWorkItem?.cancel()
            self.listTimeoutWorkItem = nil
            var interrupted = interruptedHashing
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
            self.listTimeoutWorkItem?.cancel()
            self.listTimeoutWorkItem = nil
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
                  !dl.cancelled,
                  !dl.offerHandled else {
                return
            }

            if let validationError = FileTransferRules.validateDownloadOffer(
                size: offer.size,
                sha256: offer.sha256,
                name: offer.name
            ) {
                dl.cancelled = true
                dl.closeHandle()
                self.currentDownload = nil
                self.stopStallWatchdogLocked()
                let reject = RemoteProtocol.FileAcceptPayload(
                    transferId: dl.transferId,
                    ok: false,
                    offset: 0,
                    resumed: false,
                    windowChunks: nil,
                    savedName: nil,
                    detail: validationError
                )
                self.transmit(RemoteProtocol.encodeFileAccept(reject))
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "拒绝下载：\(Self.localizedDetail(validationError))"
                }
                return
            }

            guard let safeName = FileTransferRules.sanitizeIncomingFileName(offer.name) else {
                return
            }

            self.touchTransferActivityLocked()
            dl.offerHandled = true
            dl.fileName = safeName
            dl.totalSize = offer.size
            dl.expectedSha256 = offer.sha256.lowercased()
            dl.chunkSize = FileTransferRules.clampChunkSize(offer.chunkSize)

            let tid = dl.transferId
            self.cancelLock.lock()
            self.cancelledUploadHashes.remove(tid)
            self.activeHashingTransferId = tid
            self.cancelLock.unlock()

            defer {
                self.cancelLock.lock()
                if self.activeHashingTransferId == tid {
                    self.activeHashingTransferId = nil
                }
                self.cancelledUploadHashes.remove(tid)
                self.cancelLock.unlock()
            }

            do {
                let stageDir = Self.stagingDirectory()
                try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
                let partName = FileTransferRules.stagingPartFileName(sha256: dl.expectedSha256, safeName: safeName)
                FileTransferRules.pruneStalePartFiles(in: stageDir, keepFileName: partName)
                let partURL = stageDir.appendingPathComponent(partName)
                dl.partURL = partURL

                var resumeOffset: Int64 = 0
                var hasher = SHA256()
                if offer.size > 0, FileManager.default.fileExists(atPath: partURL.path) {
                    let existing = ((try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
                    if existing > 0 && existing < offer.size {
                        let completed = try Self.feedFileIntoHasher(
                            url: partURL,
                            hasher: &hasher,
                            maxBytes: existing,
                            isCancelled: { [weak self] in self?.isHashingCancelled(tid) ?? true }
                        )
                        if !completed || self.isHashingCancelled(tid) {
                            dl.cancelled = true
                            dl.closeHandle()
                            if self.currentDownload?.transferId == tid {
                                self.currentDownload = nil
                            }
                            self.stopStallWatchdogLocked()
                            self.transmit(RemoteProtocol.encodeFileCancel(transferId: tid, reason: "user-cancelled"))
                            self.publish { self.activeTransfer = nil }
                            return
                        }
                        resumeOffset = existing
                    } else if existing == offer.size {
                        var verifyHasher = SHA256()
                        let completed = try Self.feedFileIntoHasher(
                            url: partURL,
                            hasher: &verifyHasher,
                            maxBytes: offer.size,
                            isCancelled: { [weak self] in self?.isHashingCancelled(tid) ?? true }
                        )
                        if !completed || self.isHashingCancelled(tid) {
                            dl.cancelled = true
                            dl.closeHandle()
                            if self.currentDownload?.transferId == tid {
                                self.currentDownload = nil
                            }
                            self.stopStallWatchdogLocked()
                            self.transmit(RemoteProtocol.encodeFileCancel(transferId: tid, reason: "user-cancelled"))
                            self.publish { self.activeTransfer = nil }
                            return
                        }
                        let existingSha = verifyHasher.finalize().map { String(format: "%02x", $0) }.joined()
                        if existingSha == dl.expectedSha256 {
                            // Full `.part` already on disk and verified -> accept at end and finalize immediately
                            dl.receivedBytes = offer.size
                            dl.initialOffset = offer.size
                            dl.resumed = true
                            dl.transferStartDate = Date()
                            let accept = RemoteProtocol.FileAcceptPayload(
                                transferId: dl.transferId,
                                ok: true,
                                offset: offer.size,
                                resumed: true,
                                windowChunks: Self.defaultWindowChunks,
                                savedName: nil,
                                detail: "ok"
                            )
                            self.transmit(RemoteProtocol.encodeFileAccept(accept))
                            self.finalizeDownload(dl, precomputedSha256: existingSha)
                            return
                        } else {
                            try? FileManager.default.removeItem(at: partURL)
                        }
                    } else {
                        try? FileManager.default.removeItem(at: partURL)
                    }
                } else if FileManager.default.fileExists(atPath: partURL.path) {
                    try? FileManager.default.removeItem(at: partURL)
                }

                self.touchTransferActivityLocked()

                if !FileManager.default.fileExists(atPath: partURL.path) {
                    FileManager.default.createFile(atPath: partURL.path, contents: nil)
                }
                let fh = try FileHandle(forWritingTo: partURL)
                if resumeOffset > 0 {
                    try fh.seek(toOffset: UInt64(resumeOffset))
                }
                dl.fileHandle = fh
                dl.hasher = hasher
                dl.initialOffset = resumeOffset
                dl.receivedBytes = resumeOffset
                dl.resumed = resumeOffset > 0
                dl.transferStartDate = Date()
                dl.lastProgressPublishDate = .distantPast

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
                    self.finalizeDownload(dl, precomputedSha256: nil)
                }
            } catch {
                dl.closeHandle()
                self.currentDownload = nil
                self.stopStallWatchdogLocked()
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
                  !up.cancelled,
                  !up.accepted else {
                return
            }

            guard accept.ok else {
                up.cleanup()
                self.currentUpload = nil
                self.stopStallWatchdogLocked()
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "手机端拒绝接收：\(Self.localizedDetail(accept.detail))"
                }
                return
            }

            guard FileTransferRules.validateAcceptOffset(accept.offset, totalSize: up.totalSize) else {
                up.cancelled = true
                up.cleanup()
                self.currentUpload = nil
                self.stopStallWatchdogLocked()
                self.transmit(RemoteProtocol.encodeFileCancel(transferId: up.transferId, reason: "invalid-offset"))
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "手机端返回异常续传偏移，已中止"
                }
                return
            }

            self.touchTransferActivityLocked()

            let offset = accept.offset
            let windowChunks = FileTransferRules.clampWindowChunks(accept.windowChunks)
            up.accepted = true
            up.resumed = accept.resumed ?? (offset > 0)
            up.initialOffset = offset
            up.sendOffset = offset
            up.ackedBytes = offset
            up.transferStartDate = Date()
            up.lastProgressPublishDate = .distantPast
            up.windowBytes = Int64(windowChunks * up.chunkSize)

            do {
                if offset > 0 && offset < up.totalSize {
                    try up.fileHandle?.seek(toOffset: UInt64(offset))
                }
            } catch {
                up.cleanup()
                self.currentUpload = nil
                self.stopStallWatchdogLocked()
                self.transmit(RemoteProtocol.encodeFileCancel(transferId: up.transferId, reason: "seek-failed"))
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "断点定位失败：\(error.localizedDescription)"
                }
                return
            }

            let phaseText = offset >= up.totalSize
                ? "正在核验手机端 SHA-256..."
                : (up.resumed ? "断点续传发送中..." : "正在发送...")
            self.publish {
                self.activeTransfer = ActiveTransfer(
                    transferId: up.transferId,
                    direction: .upload,
                    fileName: up.fileName,
                    totalBytes: up.totalSize,
                    transferredBytes: offset,
                    speedMBps: 0,
                    resumed: up.resumed,
                    phaseText: phaseText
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

            if chunk.data.isEmpty && dl.totalSize > 0 {
                dl.closeHandle()
                if let p = dl.partURL { try? FileManager.default.removeItem(at: p) }
                self.currentDownload = nil
                self.stopStallWatchdogLocked()
                self.transmit(RemoteProtocol.encodeFileCancel(transferId: dl.transferId, reason: "invalid-chunk"))
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = Self.localizedDetail("invalid-chunk")
                }
                return
            }

            let expected = UInt64(max(0, dl.receivedBytes))
            guard chunk.offset == expected,
                  dl.receivedBytes + Int64(chunk.data.count) <= dl.totalSize else {
                dl.closeHandle()
                if let p = dl.partURL { try? FileManager.default.removeItem(at: p) }
                self.currentDownload = nil
                self.stopStallWatchdogLocked()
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
                self.touchTransferActivityLocked()
                let ack = RemoteProtocol.FileAckPayload(
                    transferId: dl.transferId,
                    receivedBytes: dl.receivedBytes,
                    nextOffset: dl.receivedBytes,
                    creditChunks: 1
                )
                self.transmit(RemoteProtocol.encodeFileAck(ack))

                let now = Date()
                let isComplete = dl.receivedBytes == dl.totalSize
                if isComplete || now.timeIntervalSince(dl.lastProgressPublishDate) >= Self.progressPublishMinInterval {
                    dl.lastProgressPublishDate = now
                    let speed = FileTransferRules.computeSpeedMBps(
                        transferredBytes: dl.receivedBytes,
                        initialOffset: dl.initialOffset,
                        elapsedSeconds: now.timeIntervalSince(dl.transferStartDate)
                    )
                    let transferred = dl.receivedBytes
                    self.publish {
                        self.activeTransfer = ActiveTransfer(
                            transferId: dl.transferId,
                            direction: .download,
                            fileName: dl.fileName,
                            totalBytes: dl.totalSize,
                            transferredBytes: transferred,
                            speedMBps: speed,
                            resumed: dl.resumed,
                            phaseText: isComplete ? "正在核验 SHA-256..." : "正在下载..."
                        )
                    }
                }

                if isComplete {
                    self.finalizeDownload(dl, precomputedSha256: nil)
                }
            } catch {
                dl.closeHandle()
                if let p = dl.partURL { try? FileManager.default.removeItem(at: p) }
                self.currentDownload = nil
                self.stopStallWatchdogLocked()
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
            let clampedAck = min(ack.receivedBytes, up.totalSize)
            if clampedAck > up.ackedBytes {
                up.ackedBytes = clampedAck
                self.touchTransferActivityLocked()
            }
            let now = Date()
            let reachedEnd = up.ackedBytes >= up.totalSize
            if reachedEnd || now.timeIntervalSince(up.lastProgressPublishDate) >= Self.progressPublishMinInterval {
                up.lastProgressPublishDate = now
                let speed = FileTransferRules.computeSpeedMBps(
                    transferredBytes: up.ackedBytes,
                    initialOffset: up.initialOffset,
                    elapsedSeconds: now.timeIntervalSince(up.transferStartDate)
                )
                let acked = up.ackedBytes
                self.publish {
                    self.activeTransfer = ActiveTransfer(
                        transferId: up.transferId,
                        direction: .upload,
                        fileName: up.fileName,
                        totalBytes: up.totalSize,
                        transferredBytes: acked,
                        speedMBps: speed,
                        resumed: up.resumed,
                        phaseText: reachedEnd ? "正在核验手机端 SHA-256..." : "正在发送..."
                    )
                }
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
            self.stopStallWatchdogLocked()

            let elapsed = max(0.05, Date().timeIntervalSince(up.transferStartDate))
            let speed = FileTransferRules.computeSpeedMBps(
                transferredBytes: up.totalSize,
                initialOffset: up.initialOffset,
                elapsedSeconds: elapsed
            )
            let remoteShaMatches = done.sha256?.lowercased() == up.sha256.lowercased()
            if done.ok && remoteShaMatches {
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
                let detail = done.ok ? "sha256-mismatch" : done.detail
                DiagnosticLogStore.shared.log(
                    .error,
                    "File upload failed: id=\(up.transferId) detail=\(detail ?? "unknown")"
                )
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "发送校验失败：\(Self.localizedDetail(detail))"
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
                self.stopStallWatchdogLocked()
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
                self.stopStallWatchdogLocked()
                self.publish {
                    self.activeTransfer = nil
                    self.errorMessage = "手机端取消了下载：\(reason)"
                }
            }
        }
    }

    // MARK: - Internal Upload Pump & Download Finalize

    private func handleUploadTransmitFailure(transferId: UInt32) {
        ioQueue.async { [weak self] in
            guard let self = self, let cur = self.currentUpload, cur.transferId == transferId, !cur.cancelled else {
                return
            }
            cur.cancelled = true
            cur.cleanup()
            self.currentUpload = nil
            self.stopStallWatchdogLocked()
            self.publish {
                self.activeTransfer = nil
                self.errorMessage = "发送数据失败，连接已中断（重连后重选同文件支持断点续传）"
            }
        }
    }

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
                    } else if !ok && !cur.cancelled {
                        cur.cancelled = true
                        cur.cleanup()
                        self.currentUpload = nil
                        self.stopStallWatchdogLocked()
                        self.publish {
                            self.activeTransfer = nil
                            self.errorMessage = "发送分片失败，传输已中止（重连后重选同文件支持断点续传）"
                        }
                    }
                }
            }
        } catch {
            up.cleanup()
            currentUpload = nil
            stopStallWatchdogLocked()
            transmit(RemoteProtocol.encodeFileCancel(transferId: up.transferId, reason: "read-error"))
            publish {
                self.activeTransfer = nil
                self.errorMessage = "读取本地文件失败：\(error.localizedDescription)"
            }
        }
    }

    private func finalizeDownload(_ dl: DownloadJob, precomputedSha256: String?) {
        dl.closeHandle()
        currentDownload = nil
        stopStallWatchdogLocked()

        let actualSha = precomputedSha256 ?? dl.hasher.finalize().map { String(format: "%02x", $0) }.joined()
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
            let finalURL = FileTransferRules.uniqueLocalURL(in: outDir, preferredName: dl.fileName)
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

            let elapsed = max(0.05, Date().timeIntervalSince(dl.transferStartDate))
            let speed = FileTransferRules.computeSpeedMBps(
                transferredBytes: dl.totalSize,
                initialOffset: dl.initialOffset,
                elapsedSeconds: elapsed
            )
            let record = CompletedDownload(
                fileName: finalURL.lastPathComponent,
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
            if let p = dl.partURL { try? FileManager.default.removeItem(at: p) }
            let done = RemoteProtocol.FileDonePayload(
                transferId: dl.transferId,
                ok: false,
                sha256: actualSha,
                size: dl.receivedBytes,
                savedName: nil,
                detail: "save-failed"
            )
            transmit(RemoteProtocol.encodeFileDone(done))
            publish {
                self.activeTransfer = nil
                self.errorMessage = "保存已下载文件失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Helpers

    private func touchTransferActivityLocked() {
        lastTransferActivityDate = Date()
    }

    private func startStallWatchdogLocked() {
        stopStallWatchdogLocked()
        lastTransferActivityDate = Date()
        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.checkTransferStallLocked()
        }
        stallTimer = timer
        timer.resume()
    }

    private func stopStallWatchdogLocked() {
        stallTimer?.cancel()
        stallTimer = nil
    }

    private func checkTransferStallLocked() {
        guard currentUpload != nil || currentDownload != nil else {
            stopStallWatchdogLocked()
            return
        }
        let idle = Date().timeIntervalSince(lastTransferActivityDate)
        guard idle >= Self.transferStallTimeoutSeconds else { return }

        stopStallWatchdogLocked()
        if let up = currentUpload {
            up.cancelled = true
            up.cleanup()
            currentUpload = nil
            transmit(RemoteProtocol.encodeFileCancel(transferId: up.transferId, reason: "ack-timeout"))
            DiagnosticLogStore.shared.log(.error, "File upload stalled >\(Int(Self.transferStallTimeoutSeconds))s: id=\(up.transferId)")
            publish {
                self.activeTransfer = nil
                self.errorMessage = Self.localizedDetail("ack-timeout")
            }
        }
        if let dl = currentDownload {
            dl.cancelled = true
            dl.closeHandle()
            // Preserve dl.partURL on stall timeout so user can resume on retry
            currentDownload = nil
            transmit(RemoteProtocol.encodeFileCancel(transferId: dl.transferId, reason: "ack-timeout"))
            DiagnosticLogStore.shared.log(.error, "File download stalled >\(Int(Self.transferStallTimeoutSeconds))s: id=\(dl.transferId)")
            publish {
                self.activeTransfer = nil
                self.errorMessage = Self.localizedDetail("ack-timeout")
            }
        }
    }

    private func isHashingCancelled(_ transferId: UInt32) -> Bool {
        cancelLock.lock()
        let cancelled = cancelledUploadHashes.contains(transferId)
        cancelLock.unlock()
        return cancelled
    }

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

    private static func computeFileSha256(url: URL, isCancelled: (() -> Bool)? = nil) throws -> String? {
        var hasher = SHA256()
        let completed = try feedFileIntoHasher(url: url, hasher: &hasher, maxBytes: nil, isCancelled: isCancelled)
        guard completed else { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    private static func feedFileIntoHasher(
        url: URL,
        hasher: inout SHA256,
        maxBytes: Int64?,
        isCancelled: (() -> Bool)? = nil
    ) throws -> Bool {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var remaining = maxBytes
        while true {
            if let check = isCancelled, check() {
                return false
            }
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
        return true
    }

    private static func stagingDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("YueYaoFileStaging", isDirectory: true)
    }

    private static func completedDownloadsDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("YueYaoDownloads", isDirectory: true)
    }

    static func localizedDetail(_ detail: String?) -> String {
        FileTransferRules.localizedDetail(detail)
    }

    static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
