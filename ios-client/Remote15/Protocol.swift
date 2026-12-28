import Foundation
import CryptoKit

/// 月遥 YueYao (formerly Remote15) protocol v1 definitions and framing helpers.
/// Matches protocol/PROTOCOL.md and Android daemon Protocol.java exactly.
enum RemoteProtocol {
    static let defaultPort: UInt16 = 28183
    static let version: UInt8 = 1
    static let magic: [UInt8] = [0x52, 0x31] // 'R', '1'
    static let maxPayloadBytes: Int = 16 * 1024 * 1024

    enum Msg: UInt8 {
        case hello = 0x01
        case auth = 0x02
        case authResult = 0x03
        case deviceInfo = 0x04

        case videoConfig = 0x10
        case videoFrame = 0x11
        case audioConfig = 0x12
        case audioFrame = 0x13

        case touch = 0x20
        case key = 0x21
        case text = 0x22
        case clipboard = 0x23
        case getClipboard = 0x24
        case clipboardState = 0x25

        case ping = 0x30
        case pong = 0x31
        case requestKeyframe = 0x32
        case setQuality = 0x33
        case setScreenOff = 0x34
        case screenOffState = 0x35
        case setAudio = 0x36
        case audioState = 0x37
        case setFps = 0x38
        case fpsState = 0x39
        case stats = 0x3F

        case fileListReq = 0x40
        case fileListResp = 0x41
        case fileOffer = 0x42
        case fileAccept = 0x43
        case fileChunk = 0x44
        case fileAck = 0x45
        case fileDone = 0x46
        case fileCancel = 0x47
        case fileGet = 0x48
    }

    enum TouchAction: UInt8 {
        case down = 0
        case move = 1
        case up = 2
        case cancel = 3
    }

    enum KeyAction: UInt8 {
        case down = 0
        case up = 1
    }

    enum AndroidKeyCode {
        static let home: Int32 = 3
        static let back: Int32 = 4
        static let enter: Int32 = 66
        static let del: Int32 = 67
        static let appSwitch: Int32 = 187
        static let wakeup: Int32 = 224
    }

    enum VideoQuality: String, CaseIterable, Identifiable, Codable {
        case native = "native"
        case p720 = "720p"
        case p480 = "480p"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .native: return "原画"
            case .p720: return "720p"
            case .p480: return "480p"
            }
        }

        var detailLabel: String {
            switch self {
            case .native: return "原画 (1200p · 14 Mbps)"
            case .p720: return "720p (6 Mbps)"
            case .p480: return "480p (2.5 Mbps)"
            }
        }

        var targetWidth: Int {
            switch self {
            case .native: return 1200
            case .p720: return 720
            case .p480: return 480
            }
        }

        var bitrateBps: Int {
            switch self {
            case .native: return 14_000_000
            case .p720: return 6_000_000
            case .p480: return 2_500_000
            }
        }
    }

    enum TargetFps: Int, CaseIterable, Identifiable, Codable {
        case fps30 = 30
        case fps60 = 60
        case fps90 = 90
        case fps120 = 120

        var id: Int { rawValue }

        var title: String {
            "\(rawValue) fps"
        }

        var shortTitle: String {
            "\(rawValue)"
        }

        static func nearest(to value: Int) -> TargetFps {
            if value >= 105 { return .fps120 }
            if value >= 75 { return .fps90 }
            if value >= 45 { return .fps60 }
            return .fps30
        }
    }

    enum QualityPreference: String, CaseIterable, Identifiable {
        case auto = "auto"
        case native = "native"
        case p720 = "720p"
        case p480 = "480p"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .auto: return "自动"
            case .native: return "原画"
            case .p720: return "720p"
            case .p480: return "480p"
            }
        }

        func resolved(for route: NetworkRoute) -> VideoQuality {
            switch self {
            case .native: return .native
            case .p720: return .p720
            case .p480: return .p480
            case .auto:
                return route == .sameLan ? .native : .p720
            }
        }

        static func from(quality: VideoQuality) -> QualityPreference {
            switch quality {
            case .native: return .native
            case .p720: return .p720
            case .p480: return .p480
            }
        }
    }

    enum FpsPreference: String, CaseIterable, Identifiable {
        case auto = "auto"
        case fps30 = "30"
        case fps60 = "60"
        case fps90 = "90"
        case fps120 = "120"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .auto: return "自动"
            case .fps30: return "30"
            case .fps60: return "60"
            case .fps90: return "90"
            case .fps120: return "120"
            }
        }

        func resolved(for route: NetworkRoute) -> TargetFps {
            switch self {
            case .fps30: return .fps30
            case .fps60: return .fps60
            case .fps90: return .fps90
            case .fps120: return .fps120
            case .auto:
                return route == .sameLan ? .fps120 : .fps60
            }
        }

        static func from(fps: TargetFps) -> FpsPreference {
            switch fps {
            case .fps30: return .fps30
            case .fps60: return .fps60
            case .fps90: return .fps90
            case .fps120: return .fps120
            }
        }
    }

    enum AudioPreference: String, CaseIterable, Identifiable {
        case auto = "auto"
        case on = "on"
        case off = "off"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .auto: return "自动"
            case .on: return "开启"
            case .off: return "静音"
            }
        }

        func resolved(for route: NetworkRoute) -> Bool {
            switch self {
            case .on: return true
            case .off: return false
            case .auto:
                return route == .sameLan
            }
        }
    }

    struct DeviceInfo: Codable, Equatable {
        let model: String
        let width: Int
        let height: Int
        let rotation: Int
        let locked: Bool
        let keyguardShowing: Bool?
        let interactive: Bool?
        let lockScreenInputAllowed: Bool?
        let fileTransferSupported: Bool?
        let daemonVersion: String?
        let lanIp: String?
        let lanPrefixLen: Int?
        let lanIps: [String]?
        let displayRefreshRate: Int?
        let targetFps: Int?
        let supportedFps: [Int]?
        let screenOff: Bool?
        let screenOffMethod: String?

        var isKeyguardActive: Bool {
            keyguardShowing ?? locked
        }

        var supportsLockScreenInput: Bool {
            lockScreenInputAllowed ?? false
        }

        var allReportedLanIps: [String] {
            var list: [String] = []
            if let ips = lanIps {
                for ip in ips where !ip.isEmpty && !list.contains(ip) {
                    list.append(ip)
                }
            }
            if let primary = lanIp, !primary.isEmpty && !list.contains(primary) {
                list.append(primary)
            }
            return list
        }
    }

    struct VideoConfig: Codable, Equatable {
        let codec: String
        let width: Int
        let height: Int
        let sps: String
        let pps: String
        let fps: Int?
    }

    struct AudioConfig: Codable, Equatable {
        let codec: String
        let sampleRate: Int
        let channels: Int
        let bitrateBps: Int?
        let asc: String?
    }

    struct VideoFrame {
        let ptsUs: Int64
        let keyFrame: Bool
        let annexB: Data
    }

    struct AudioFrame {
        let ptsUs: Int64
        let aacData: Data
    }

    struct SetQualityPayload: Codable {
        let width: Int
        let fps: Int
        let bitrateBps: Int
        let preset: String
    }

    struct SetFpsPayload: Codable {
        let fps: Int
    }

    struct FpsState: Codable, Equatable {
        let targetFps: Int
        let width: Int?
        let height: Int?
        let bitrateBps: Int?
        let ok: Bool
        let detail: String?
    }

    struct ScreenOffState: Codable, Equatable {
        let off: Bool
        let method: String
        let ok: Bool
        let detail: String?
    }

    struct AudioState: Codable, Equatable {
        let enabled: Bool
        let ok: Bool
        let detail: String?
    }

    struct ClipboardState: Codable, Equatable {
        let ok: Bool
        let direction: String
        let length: Int?
        let detail: String?
    }

    struct RemoteFileEntry: Codable, Equatable, Identifiable {
        let name: String
        let size: Int64
        let mtimeMs: Int64

        var id: String { "\(name)#\(mtimeMs)#\(size)" }
    }

    struct FileListResponse: Codable, Equatable {
        let ok: Bool
        let dir: String?
        let files: [RemoteFileEntry]
        let detail: String?
    }

    struct FileOfferPayload: Codable, Equatable {
        let transferId: UInt32
        let name: String
        let size: Int64
        let sha256: String
        let chunkSize: Int
        let overwrite: Bool?
    }

    struct FileAcceptPayload: Codable, Equatable {
        let transferId: UInt32
        let ok: Bool
        let offset: Int64
        let resumed: Bool?
        let windowChunks: Int?
        let savedName: String?
        let detail: String?
    }

    struct FileAckPayload: Codable, Equatable {
        let transferId: UInt32
        let receivedBytes: Int64
        let nextOffset: Int64?
        let creditChunks: Int?
    }

    struct FileDonePayload: Codable, Equatable {
        let transferId: UInt32
        let ok: Bool
        let sha256: String?
        let size: Int64?
        let savedName: String?
        let detail: String?
    }

    struct FileCancelPayload: Codable, Equatable {
        let transferId: UInt32
        let reason: String?
    }

    struct FileGetPayload: Codable, Equatable {
        let transferId: UInt32
        let name: String
        let offset: Int64?
        let chunkSize: Int?
    }

    struct FileChunkFrame {
        let transferId: UInt32
        let offset: UInt64
        let data: Data
    }

    static func encodeFrame(type: Msg, payload: Data = Data()) -> Data {
        var data = Data(capacity: 8 + payload.count)
        data.append(magic[0])
        data.append(magic[1])
        data.append(version)
        data.append(type.rawValue)
        var lengthBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { data.append(contentsOf: $0) }
        if !payload.isEmpty {
            data.append(payload)
        }
        return data
    }

    static func encodeTouch(action: TouchAction, pointerId: UInt8, x: Float, y: Float) -> Data {
        var payload = Data(capacity: 10)
        payload.append(action.rawValue)
        payload.append(pointerId)
        var xBE = x.bitPattern.bigEndian
        var yBE = y.bitPattern.bigEndian
        withUnsafeBytes(of: &xBE) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &yBE) { payload.append(contentsOf: $0) }
        return encodeFrame(type: .touch, payload: payload)
    }

    static func encodeKey(keyCode: Int32, action: KeyAction) -> Data {
        var payload = Data(capacity: 5)
        var codeBE = keyCode.bigEndian
        withUnsafeBytes(of: &codeBE) { payload.append(contentsOf: $0) }
        payload.append(action.rawValue)
        return encodeFrame(type: .key, payload: payload)
    }

    static func encodeText(_ text: String) -> Data {
        encodeFrame(type: .text, payload: Data(text.utf8))
    }

    static func encodeClipboard(_ text: String) -> Data {
        encodeFrame(type: .clipboard, payload: Data(text.utf8))
    }

    static func encodeGetClipboard() -> Data {
        encodeFrame(type: .getClipboard)
    }

    static func encodePing(seq: UInt32) -> Data {
        var payload = Data(capacity: 4)
        var seqBE = seq.bigEndian
        withUnsafeBytes(of: &seqBE) { payload.append(contentsOf: $0) }
        return encodeFrame(type: .ping, payload: payload)
    }

    static func encodeSetQuality(_ quality: VideoQuality, fps: TargetFps) -> Data {
        let body = SetQualityPayload(
            width: quality.targetWidth,
            fps: fps.rawValue,
            bitrateBps: quality.bitrateBps,
            preset: quality.rawValue
        )
        let payload = (try? JSONEncoder().encode(body)) ?? Data()
        return encodeFrame(type: .setQuality, payload: payload)
    }

    static func encodeSetFps(_ fps: TargetFps) -> Data {
        let body = SetFpsPayload(fps: fps.rawValue)
        let payload = (try? JSONEncoder().encode(body)) ?? Data()
        return encodeFrame(type: .setFps, payload: payload)
    }

    static func encodeSetScreenOff(_ off: Bool) -> Data {
        encodeFrame(type: .setScreenOff, payload: Data([off ? 1 : 0]))
    }

    static func encodeSetAudio(_ enabled: Bool) -> Data {
        encodeFrame(type: .setAudio, payload: Data([enabled ? 1 : 0]))
    }

    static func encodeFileListReq() -> Data {
        encodeFrame(type: .fileListReq)
    }

    static func encodeFileOffer(_ offer: FileOfferPayload) -> Data {
        let payload = (try? JSONEncoder().encode(offer)) ?? Data()
        return encodeFrame(type: .fileOffer, payload: payload)
    }

    static func encodeFileAccept(_ accept: FileAcceptPayload) -> Data {
        let payload = (try? JSONEncoder().encode(accept)) ?? Data()
        return encodeFrame(type: .fileAccept, payload: payload)
    }

    static func encodeFileChunk(transferId: UInt32, offset: UInt64, data: Data) -> Data {
        var payload = Data(capacity: 12 + data.count)
        var tidBE = transferId.bigEndian
        var offBE = offset.bigEndian
        withUnsafeBytes(of: &tidBE) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &offBE) { payload.append(contentsOf: $0) }
        if !data.isEmpty {
            payload.append(data)
        }
        return encodeFrame(type: .fileChunk, payload: payload)
    }

    static func encodeFileAck(_ ack: FileAckPayload) -> Data {
        let payload = (try? JSONEncoder().encode(ack)) ?? Data()
        return encodeFrame(type: .fileAck, payload: payload)
    }

    static func encodeFileDone(_ done: FileDonePayload) -> Data {
        let payload = (try? JSONEncoder().encode(done)) ?? Data()
        return encodeFrame(type: .fileDone, payload: payload)
    }

    static func encodeFileCancel(transferId: UInt32, reason: String) -> Data {
        let body = FileCancelPayload(transferId: transferId, reason: reason)
        let payload = (try? JSONEncoder().encode(body)) ?? Data()
        return encodeFrame(type: .fileCancel, payload: payload)
    }

    static func encodeFileGet(_ req: FileGetPayload) -> Data {
        let payload = (try? JSONEncoder().encode(req)) ?? Data()
        return encodeFrame(type: .fileGet, payload: payload)
    }

    static func parseFileChunk(_ payload: Data) -> FileChunkFrame? {
        guard payload.count >= 12 else { return nil }
        let base = payload.startIndex
        let tid = (UInt32(payload[base]) << 24)
            | (UInt32(payload[base + 1]) << 16)
            | (UInt32(payload[base + 2]) << 8)
            | UInt32(payload[base + 3])
        var offset: UInt64 = 0
        for i in 0..<8 {
            offset = (offset << 8) | UInt64(payload[base + 4 + i])
        }
        let body = payload.count > 12 ? Data(payload[(base + 12)..<payload.endIndex]) : Data()
        return FileChunkFrame(transferId: tid, offset: offset, data: body)
    }

    static func authResponse(token: Data, challenge: Data) -> Data {
        let key = SymmetricKey(data: token)
        return Data(HMAC<SHA256>.authenticationCode(for: challenge, using: key))
    }

    static func parseVideoFrame(_ payload: Data) -> VideoFrame? {
        guard payload.count >= 9 else { return nil }
        let base = payload.startIndex
        var ptsRaw: UInt64 = 0
        for i in 0..<8 {
            ptsRaw = (ptsRaw << 8) | UInt64(payload[base + i])
        }
        let ptsUs = Int64(bitPattern: ptsRaw)
        let flags = payload[base + 8]
        let keyFrame = (flags & 1) != 0
        let annexB = Data(payload[(base + 9)..<payload.endIndex])
        return VideoFrame(ptsUs: ptsUs, keyFrame: keyFrame, annexB: annexB)
    }

    static func parseAudioFrame(_ payload: Data) -> AudioFrame? {
        guard payload.count > 8 else { return nil }
        let base = payload.startIndex
        var ptsRaw: UInt64 = 0
        for i in 0..<8 {
            ptsRaw = (ptsRaw << 8) | UInt64(payload[base + i])
        }
        let ptsUs = Int64(bitPattern: ptsRaw)
        let aacData = Data(payload[(base + 8)..<payload.endIndex])
        return AudioFrame(ptsUs: ptsUs, aacData: aacData)
    }

    static func parseUInt32BE(_ payload: Data) -> UInt32? {
        guard payload.count >= 4 else { return nil }
        let base = payload.startIndex
        return (UInt32(payload[base]) << 24)
            | (UInt32(payload[base + 1]) << 16)
            | (UInt32(payload[base + 2]) << 8)
            | UInt32(payload[base + 3])
    }
}
