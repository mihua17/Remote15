import Foundation

/// 与 protocol/PROTOCOL.md 一一对应，改协议先改文档再改这里和安卓端。
enum RemoteProtocol {
    static let port: UInt16 = 28183
    static let version: UInt8 = 1
    static let magic: [UInt8] = [0x52, 0x31] // 'R1'
    enum Msg: UInt8 {
        case hello = 0x01, auth = 0x02, authResult = 0x03, deviceInfo = 0x04
        case videoConfig = 0x10, videoFrame = 0x11
        case touch = 0x20, key = 0x21, text = 0x22, clipboard = 0x23
        case ping = 0x30, pong = 0x31, requestKeyframe = 0x32, setQuality = 0x33, stats = 0x3F
    }
}
