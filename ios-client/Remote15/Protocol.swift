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

        case ping = 0x30
        case pong = 0x31
        case requestKeyframe = 0x32
        case setQuality = 0x33
        case setScreenOff = 0x34
        case screenOffState = 0x35
        case setAudio = 0x36
        case audioState = 0x37
        case stats = 0x3F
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
        static let appSwitch: Int32 = 187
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

        var fps: Int { 60 }

        var bitrateBps: Int {
            switch self {
            case .native: return 14_000_000
            case .p720: return 6_000_000
            case .p480: return 2_500_000
            }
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

        func resolved(forHost host: String) -> VideoQuality {
            switch self {
            case .native: return .native
            case .p720: return .p720
            case .p480: return .p480
            case .auto:
                return ConnectionHistoryEntry.classifyTag(host: host) == .lan ? .native : .p720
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

        func resolved(forHost host: String) -> Bool {
            switch self {
            case .on: return true
            case .off: return false
            case .auto:
                return ConnectionHistoryEntry.classifyTag(host: host) == .lan
            }
        }
    }

    struct DeviceInfo: Codable, Equatable {
        let model: String
        let width: Int
        let height: Int
        let rotation: Int
        let locked: Bool
    }

    struct VideoConfig: Codable, Equatable {
        let codec: String
        let width: Int
        let height: Int
        let sps: String
        let pps: String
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

    static func encodePing(seq: UInt32) -> Data {
        var payload = Data(capacity: 4)
        var seqBE = seq.bigEndian
        withUnsafeBytes(of: &seqBE) { payload.append(contentsOf: $0) }
        return encodeFrame(type: .ping, payload: payload)
    }

    static func encodeSetQuality(_ quality: VideoQuality) -> Data {
        let body = SetQualityPayload(
            width: quality.targetWidth,
            fps: quality.fps,
            bitrateBps: quality.bitrateBps,
            preset: quality.rawValue
        )
        let payload = (try? JSONEncoder().encode(body)) ?? Data()
        return encodeFrame(type: .setQuality, payload: payload)
    }

    static func encodeSetScreenOff(_ off: Bool) -> Data {
        encodeFrame(type: .setScreenOff, payload: Data([off ? 1 : 0]))
    }

    static func encodeSetAudio(_ enabled: Bool) -> Data {
        encodeFrame(type: .setAudio, payload: Data([enabled ? 1 : 0]))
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
