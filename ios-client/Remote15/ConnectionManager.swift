import Foundation
import Network
import CryptoKit

/// TCP 连接 + 握手 + 帧解析（骨架）。
/// TODO(Phase1): NWConnection 收发、hello/auth HMAC、video-config 建解码会话、
/// video-frame 送 VideoDecoder、2s ping、断线指数退避重连。
final class ConnectionManager: ObservableObject {
    @Published var connected = false
    @Published var deviceInfo: String = ""

    func connect(host: String, token: String) {
        // 占位：真实实现按 PROTOCOL.md 帧格式走
        _ = (host, token)
    }

    static func authResponse(token: Data, challenge: Data) -> Data {
        let key = SymmetricKey(data: token)
        return Data(HMAC<SHA256>.authenticationCode(for: challenge, using: key))
    }
}
