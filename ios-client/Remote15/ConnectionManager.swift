import Foundation
import Combine
import Network
import CryptoKit
import UIKit

/// Manages TCP NWConnection lifecycle, protocol v1 framing, HMAC-SHA256 handshake,
/// 2s ping/pong heartbeat with 6s timeout, exponential backoff reconnect, live quality & fps switching,
/// AAC-LC audio streaming, pseudo screen-off control, text commit, bidirectional clipboard,
/// and 1s stream stats sampling.
final class ConnectionManager: ObservableObject {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case authenticating
        case connected
        case reconnecting(attempt: Int, delaySeconds: Int)
        case failed(String)

        var isConnectingOrReconnecting: Bool {
            switch self {
            case .connecting, .authenticating, .reconnecting:
                return true
            default:
                return false
            }
        }

        var statusText: String {
            switch self {
            case .disconnected:
                return "未连接"
            case .connecting:
                return "正在连接..."
            case .authenticating:
                return "正在鉴权..."
            case .connected:
                return "已连接"
            case .reconnecting(let attempt, let delay):
                return "连接中断，\(delay)s 后重连（第 \(attempt) 次）"
            case .failed(let message):
                return message
            }
        }
    }

    @Published private(set) var state: ConnectionState = .disconnected
    @Published private(set) var activeRoute: NetworkRoute = .remote
    @Published private(set) var sameLanCrossCheckHint: Bool = false
    @Published private(set) var deviceInfo: RemoteProtocol.DeviceInfo?
    @Published private(set) var videoConfig: RemoteProtocol.VideoConfig?
    @Published private(set) var audioConfig: RemoteProtocol.AudioConfig?
    @Published private(set) var activeQuality: RemoteProtocol.VideoQuality = .p720
    @Published private(set) var activeFps: RemoteProtocol.TargetFps = .fps60
    @Published private(set) var audioEnabled: Bool = false
    @Published private(set) var audioStatusNote: String?
    @Published private(set) var screenOff: Bool = false
    @Published private(set) var screenOffMethod: String?
    @Published private(set) var clipboardFeedback: String?
    @Published private(set) var currentFps: Double = 0
    @Published private(set) var currentBitrateMbps: Double = 0
    @Published private(set) var pingRttMs: Int?
    @Published private(set) var lastError: String?

    let videoDecoder = VideoDecoder()
    let audioPlayer = AudioPlayer()
    var onAuthenticated: ((String, UInt16) -> Void)?

    private let netQueue = DispatchQueue(label: "com.dandan.remote15.network", qos: .userInteractive)
    private var connection: NWConnection?
    private var generation: UInt64 = 0
    private var receiveBuffer = Data()

    private var activeHost: String = ""
    private var activePort: UInt16 = RemoteProtocol.defaultPort
    private var activeToken: Data = Data()
    private var sessionRoute: NetworkRoute = .remote
    private var sessionLocalWifi: LocalIPv4Interface?
    private var targetQuality: RemoteProtocol.VideoQuality = .p720
    private var targetFps: RemoteProtocol.TargetFps = .fps60
    private var targetAudioEnabled: Bool = false
    private var manualDisconnect = true
    private var authenticated = false

    private var reconnectAttempt = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var feedbackClearWorkItem: DispatchWorkItem?
    private var pingTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var pingSeq: UInt32 = 0
    private var pendingPings: [UInt32: Date] = [:]
    private var lastPongDate = Date()

    // Tracked strictly on netQueue
    private var latestVideoPtsUs: Int64 = 0
    private var windowFrames: Int = 0
    private var windowBytes: Int = 0
    private var windowStartDate = Date()

    init() {
        videoDecoder.onRequestKeyframe = { [weak self] in
            self?.requestKeyframe()
        }
    }

    func connect(
        host: String,
        port: UInt16,
        token: String,
        route: NetworkRoute,
        initialQuality: RemoteProtocol.VideoQuality,
        initialFps: RemoteProtocol.TargetFps,
        initialAudio: Bool,
        localWifi: LocalIPv4Interface?
    ) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            updateUI {
                self.lastError = "请输入安卓设备 IP 地址"
                self.state = .failed("请输入安卓设备 IP 地址")
            }
            return
        }
        guard !trimmedToken.isEmpty else {
            updateUI {
                self.lastError = "请输入配对 token"
                self.state = .failed("请输入配对 token")
            }
            return
        }

        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.cancelActiveConnectionLocked()
            self.activeHost = trimmedHost
            self.activePort = port
            self.activeToken = Data(trimmedToken.utf8)
            self.sessionRoute = route
            self.sessionLocalWifi = localWifi
            self.targetQuality = initialQuality
            self.targetFps = initialFps
            self.targetAudioEnabled = initialAudio
            self.manualDisconnect = false
            self.reconnectAttempt = 0
            self.latestVideoPtsUs = 0
            self.videoDecoder.reset(removeImage: true)
            self.audioPlayer.stop()
            self.audioPlayer.setMuted(!initialAudio)
            self.updateUI {
                self.lastError = nil
                self.pingRttMs = nil
                self.currentFps = 0
                self.currentBitrateMbps = 0
                self.activeRoute = route
                self.sameLanCrossCheckHint = false
                self.activeQuality = initialQuality
                self.activeFps = initialFps
                self.audioEnabled = initialAudio
                self.audioStatusNote = nil
                self.screenOff = false
                self.screenOffMethod = nil
                self.clipboardFeedback = nil
                self.deviceInfo = nil
                self.videoConfig = nil
                self.audioConfig = nil
            }
            self.startConnectionLocked()
        }
    }

    func retryNow() {
        netQueue.async { [weak self] in
            guard let self = self, !self.activeHost.isEmpty, !self.activeToken.isEmpty else { return }
            self.manualDisconnect = false
            self.reconnectAttempt = 0
            self.cancelActiveConnectionLocked()
            self.startConnectionLocked()
        }
    }

    func disconnect() {
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.manualDisconnect = true
            self.cancelActiveConnectionLocked()
            self.videoDecoder.reset(removeImage: true)
            self.audioPlayer.stop()
            self.updateUI {
                self.state = .disconnected
                self.pingRttMs = nil
                self.currentFps = 0
                self.currentBitrateMbps = 0
                self.screenOff = false
                self.screenOffMethod = nil
                self.sameLanCrossCheckHint = false
                self.clipboardFeedback = nil
            }
        }
    }

    func setQuality(_ quality: RemoteProtocol.VideoQuality) {
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.targetQuality = quality
            let fps = self.targetFps
            self.updateUI {
                self.activeQuality = quality
            }
            guard self.authenticated, let conn = self.connection else { return }
            let frame = RemoteProtocol.encodeSetQuality(quality, fps: fps)
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    func setFps(_ fps: RemoteProtocol.TargetFps) {
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.targetFps = fps
            self.updateUI {
                self.activeFps = fps
            }
            guard self.authenticated, let conn = self.connection else { return }
            let frame = RemoteProtocol.encodeSetFps(fps)
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    func setAudioEnabled(_ enabled: Bool) {
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.targetAudioEnabled = enabled
            self.audioPlayer.setMuted(!enabled)
            if !enabled {
                self.audioPlayer.stop()
            }
            self.updateUI {
                self.audioEnabled = enabled
                if !enabled {
                    self.audioStatusNote = nil
                }
            }
            guard self.authenticated, let conn = self.connection else { return }
            let frame = RemoteProtocol.encodeSetAudio(enabled)
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    func toggleAudio() {
        setAudioEnabled(!audioEnabled)
    }

    func setScreenOff(_ off: Bool) {
        let frame = RemoteProtocol.encodeSetScreenOff(off)
        sendRaw(frame)
    }

    func toggleScreenOff() {
        setScreenOff(!screenOff)
    }

    func sendTouch(action: RemoteProtocol.TouchAction, pointerId: UInt8, x: Float, y: Float) {
        let frame = RemoteProtocol.encodeTouch(action: action, pointerId: pointerId, x: x, y: y)
        sendRaw(frame)
    }

    func sendKeyPress(keyCode: Int32) {
        let down = RemoteProtocol.encodeKey(keyCode: keyCode, action: .down)
        let up = RemoteProtocol.encodeKey(keyCode: keyCode, action: .up)
        netQueue.async { [weak self] in
            guard let self = self, self.authenticated, let conn = self.connection else { return }
            conn.send(content: down, completion: .contentProcessed { _ in })
            self.netQueue.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                guard let self = self, self.authenticated, let conn2 = self.connection else { return }
                conn2.send(content: up, completion: .contentProcessed { _ in })
            }
        }
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        let frame = RemoteProtocol.encodeText(text)
        sendRaw(frame)
    }

    func pushClipboardToAndroid(_ text: String) {
        guard !text.isEmpty else {
            showTransientFeedback("iPhone 剪贴板为空")
            return
        }
        let frame = RemoteProtocol.encodeClipboard(text)
        sendRaw(frame)
    }

    func pullClipboardFromAndroid() {
        let frame = RemoteProtocol.encodeGetClipboard()
        sendRaw(frame)
    }

    func requestKeyframe() {
        let frame = RemoteProtocol.encodeFrame(type: .requestKeyframe)
        sendRaw(frame)
    }

    private func sendRaw(_ data: Data) {
        netQueue.async { [weak self] in
            guard let self = self, self.authenticated, let conn = self.connection else { return }
            conn.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    private func showTransientFeedback(_ message: String) {
        updateUI {
            self.feedbackClearWorkItem?.cancel()
            self.clipboardFeedback = message
            let work = DispatchWorkItem { [weak self] in
                self?.clipboardFeedback = nil
            }
            self.feedbackClearWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
        }
    }

    private func cancelActiveConnectionLocked() {
        generation &+= 1
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        stopTimersLocked()
        authenticated = false
        latestVideoPtsUs = 0
        receiveBuffer.removeAll(keepingCapacity: false)
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    private func startConnectionLocked() {
        guard let nwPort = NWEndpoint.Port(rawValue: activePort) else {
            failNonRetryableLocked("无效端口：\(activePort)")
            return
        }

        generation &+= 1
        let gen = generation
        authenticated = false
        receiveBuffer.removeAll(keepingCapacity: true)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 8
        let params = NWParameters(tls: nil, tcp: tcpOptions)

        let nwHost = NWEndpoint.Host(activeHost)
        let conn = NWConnection(host: nwHost, port: nwPort, using: params)
        connection = conn

        updateUI {
            self.state = .connecting
        }

        conn.stateUpdateHandler = { [weak self] newState in
            guard let self = self, self.generation == gen else { return }
            switch newState {
            case .ready:
                self.updateUI {
                    self.state = .authenticating
                }
                self.receiveNextChunkLocked(conn: conn, gen: gen)
            case .waiting(let error):
                self.handleDisconnectLocked(
                    reason: "无法连接到 \(self.activeHost):\(self.activePort)（\(error.localizedDescription)）",
                    gen: gen
                )
            case .failed(let error):
                self.handleDisconnectLocked(
                    reason: "连接失败（\(error.localizedDescription)）",
                    gen: gen
                )
            case .cancelled:
                break
            default:
                break
            }
        }

        conn.start(queue: netQueue)
    }

    private func receiveNextChunkLocked(conn: NWConnection, gen: UInt64) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self, self.generation == gen else { return }

            if let data = data, !data.isEmpty {
                self.receiveBuffer.append(data)
                if !self.drainFramesLocked(conn: conn, gen: gen) {
                    return
                }
            }

            if let error = error {
                self.handleDisconnectLocked(reason: "网络中断（\(error.localizedDescription)）", gen: gen)
                return
            }

            if isComplete {
                self.handleDisconnectLocked(reason: "服务端已断开连接", gen: gen)
                return
            }

            self.receiveNextChunkLocked(conn: conn, gen: gen)
        }
    }

    private func drainFramesLocked(conn: NWConnection, gen: UInt64) -> Bool {
        while receiveBuffer.count >= 8 {
            let base = receiveBuffer.startIndex
            let m0 = receiveBuffer[base]
            let m1 = receiveBuffer[base + 1]
            let ver = receiveBuffer[base + 2]
            let rawType = receiveBuffer[base + 3]

            if m0 != RemoteProtocol.magic[0] || m1 != RemoteProtocol.magic[1] {
                handleDisconnectLocked(reason: "协议帧头校验失败", gen: gen)
                return false
            }
            if ver != RemoteProtocol.version {
                failNonRetryableLocked("协议版本不兼容（收到 v\(ver)，仅支持 v\(RemoteProtocol.version)）")
                return false
            }

            let length = Int(
                (UInt32(receiveBuffer[base + 4]) << 24)
                    | (UInt32(receiveBuffer[base + 5]) << 16)
                    | (UInt32(receiveBuffer[base + 6]) << 8)
                    | UInt32(receiveBuffer[base + 7])
            )
            if length < 0 || length > RemoteProtocol.maxPayloadBytes {
                handleDisconnectLocked(reason: "收到异常帧长度：\(length)", gen: gen)
                return false
            }
            guard receiveBuffer.count >= 8 + length else {
                break
            }

            let payload = Data(receiveBuffer[(base + 8)..<(base + 8 + length)])
            let remaining = receiveBuffer.count - (8 + length)
            if remaining == 0 {
                receiveBuffer.removeAll(keepingCapacity: true)
            } else {
                receiveBuffer = Data(receiveBuffer[(base + 8 + length)..<receiveBuffer.endIndex])
            }

            if !handleFrameLocked(rawType: rawType, payload: payload, conn: conn, gen: gen) {
                return false
            }
        }
        return true
    }

    private func handleFrameLocked(rawType: UInt8, payload: Data, conn: NWConnection, gen: UInt64) -> Bool {
        guard let msgType = RemoteProtocol.Msg(rawValue: rawType) else {
            return true
        }

        switch msgType {
        case .hello:
            guard payload.count == 32 else {
                handleDisconnectLocked(reason: "握手 challenge 长度异常", gen: gen)
                return false
            }
            let digest = RemoteProtocol.authResponse(token: activeToken, challenge: payload)
            let authFrame = RemoteProtocol.encodeFrame(type: .auth, payload: digest)
            conn.send(content: authFrame, completion: .contentProcessed { _ in })

        case .authResult:
            guard payload.count == 1 else {
                handleDisconnectLocked(reason: "鉴权响应格式异常", gen: gen)
                return false
            }
            if payload[payload.startIndex] == 1 {
                authenticated = true
                reconnectAttempt = 0
                lastPongDate = Date()
                startTimersLocked(conn: conn, gen: gen)

                // Send set-quality (carrying width + target fps + bitrate) FIRST so daemon starts
                // the encoder directly in the resolved tier (e.g. 原画 @120fps on same-LAN) with no 720p flash.
                let qualityFrame = RemoteProtocol.encodeSetQuality(targetQuality, fps: targetFps)
                conn.send(content: qualityFrame, completion: .contentProcessed { _ in })
                if targetAudioEnabled {
                    let audioFrame = RemoteProtocol.encodeSetAudio(true)
                    conn.send(content: audioFrame, completion: .contentProcessed { _ in })
                }
                let reqKf = RemoteProtocol.encodeFrame(type: .requestKeyframe)
                conn.send(content: reqKf, completion: .contentProcessed { _ in })

                let connectedHost = activeHost
                let connectedPort = activePort
                let appliedQuality = targetQuality
                let appliedFps = targetFps
                let appliedAudio = targetAudioEnabled
                let appliedRoute = sessionRoute
                updateUI {
                    self.lastError = nil
                    self.activeRoute = appliedRoute
                    self.activeQuality = appliedQuality
                    self.activeFps = appliedFps
                    self.audioEnabled = appliedAudio
                    self.audioStatusNote = nil
                    self.screenOff = false
                    self.screenOffMethod = nil
                    self.state = .connected
                    self.onAuthenticated?(connectedHost, connectedPort)
                }
            } else {
                failNonRetryableLocked("鉴权失败：配对 token 不正确")
                return false
            }

        case .deviceInfo:
            if let info = try? JSONDecoder().decode(RemoteProtocol.DeviceInfo.self, from: payload) {
                let crossHint = NetworkClassifier.daemonSharesLocalSubnetWhileRemote(
                    targetHost: activeHost,
                    localWifi: sessionLocalWifi,
                    daemonLanIp: info.lanIp
                )
                updateUI {
                    self.deviceInfo = info
                    self.sameLanCrossCheckHint = crossHint
                }
            }

        case .videoConfig:
            if let cfg = try? JSONDecoder().decode(RemoteProtocol.VideoConfig.self, from: payload),
               let sps = Data(base64Encoded: cfg.sps),
               let pps = Data(base64Encoded: cfg.pps) {
                videoDecoder.configure(sps: sps, pps: pps, width: cfg.width, height: cfg.height)
                updateUI {
                    self.videoConfig = cfg
                    if let reportedFps = cfg.fps, reportedFps > 0 {
                        self.activeFps = RemoteProtocol.TargetFps.nearest(to: reportedFps)
                    }
                }
            }

        case .videoFrame:
            if let vf = RemoteProtocol.parseVideoFrame(payload) {
                latestVideoPtsUs = vf.ptsUs
                windowFrames += 1
                windowBytes += vf.annexB.count
                videoDecoder.decode(annexB: vf.annexB, ptsUs: vf.ptsUs, keyFrame: vf.keyFrame)
            }

        case .audioConfig:
            if let acfg = try? JSONDecoder().decode(RemoteProtocol.AudioConfig.self, from: payload) {
                let asc = acfg.asc.flatMap { Data(base64Encoded: $0) }
                audioPlayer.configure(sampleRate: acfg.sampleRate, channels: acfg.channels, asc: asc)
                updateUI {
                    self.audioConfig = acfg
                }
            }

        case .audioFrame:
            if targetAudioEnabled, let af = RemoteProtocol.parseAudioFrame(payload) {
                audioPlayer.enqueue(aacData: af.aacData, ptsUs: af.ptsUs, latestVideoPtsUs: latestVideoPtsUs)
            }

        case .audioState:
            if let st = try? JSONDecoder().decode(RemoteProtocol.AudioState.self, from: payload) {
                if !st.enabled {
                    audioPlayer.stop()
                }
                updateUI {
                    self.audioEnabled = st.enabled
                    if !st.ok {
                        self.audioStatusNote = "音频不可用（已降级仅视频）"
                    } else {
                        self.audioStatusNote = nil
                    }
                }
            }

        case .fpsState:
            if let st = try? JSONDecoder().decode(RemoteProtocol.FpsState.self, from: payload),
               st.ok, st.targetFps > 0 {
                let tier = RemoteProtocol.TargetFps.nearest(to: st.targetFps)
                targetFps = tier
                updateUI {
                    self.activeFps = tier
                }
            }

        case .clipboard:
            let text = String(data: payload, encoding: .utf8) ?? ""
            if text.isEmpty {
                showTransientFeedback("安卓剪贴板当前为空")
            } else {
                DispatchQueue.main.async {
                    UIPasteboard.general.string = text
                }
                showTransientFeedback("已从安卓复制 \(text.count) 字到 iPhone 剪贴板")
            }

        case .clipboardState:
            if let st = try? JSONDecoder().decode(RemoteProtocol.ClipboardState.self, from: payload) {
                switch st.direction {
                case "set":
                    if st.ok {
                        showTransientFeedback("已推送 \(st.length ?? 0) 字到安卓剪贴板")
                    } else {
                        showTransientFeedback("推送剪贴板失败：\(st.detail ?? "未知错误")")
                    }
                case "text":
                    if st.ok {
                        showTransientFeedback("已整段发送 \(st.length ?? 0) 字")
                    } else {
                        showTransientFeedback("文本发送失败：\(st.detail ?? "请确认未锁屏")")
                    }
                case "get":
                    if !st.ok {
                        showTransientFeedback("读取安卓剪贴板受限：\(st.detail ?? "系统权限限制")")
                    }
                default:
                    break
                }
            }

        case .screenOffState:
            if let st = try? JSONDecoder().decode(RemoteProtocol.ScreenOffState.self, from: payload) {
                updateUI {
                    self.screenOff = st.off
                    self.screenOffMethod = st.method
                }
            }

        case .ping:
            let pong = RemoteProtocol.encodeFrame(type: .pong, payload: payload)
            conn.send(content: pong, completion: .contentProcessed { _ in })

        case .pong:
            lastPongDate = Date()
            if let seq = RemoteProtocol.parseUInt32BE(payload), let sentAt = pendingPings.removeValue(forKey: seq) {
                let rtt = max(0, Int((Date().timeIntervalSince(sentAt) * 1000.0).rounded()))
                updateUI {
                    self.pingRttMs = rtt
                }
            }

        case .auth, .touch, .key, .text, .getClipboard, .requestKeyframe, .setQuality, .setFps, .setScreenOff, .setAudio, .stats:
            break
        }

        return true
    }

    private func startTimersLocked(conn: NWConnection, gen: UInt64) {
        stopTimersLocked()
        pingSeq = 0
        pendingPings.removeAll()
        lastPongDate = Date()
        windowFrames = 0
        windowBytes = 0
        windowStartDate = Date()

        let ping = DispatchSource.makeTimerSource(queue: netQueue)
        ping.schedule(deadline: .now() + 2.0, repeating: 2.0)
        ping.setEventHandler { [weak self] in
            guard let self = self, self.generation == gen, self.authenticated else { return }
            if Date().timeIntervalSince(self.lastPongDate) > 6.0 {
                self.handleDisconnectLocked(reason: "心跳超时（6s 无 pong）", gen: gen)
                return
            }
            self.pingSeq &+= 1
            let seq = self.pingSeq
            self.pendingPings[seq] = Date()
            if self.pendingPings.count > 16 {
                self.pendingPings.removeAll()
                self.pendingPings[seq] = Date()
            }
            let frame = RemoteProtocol.encodePing(seq: seq)
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }
        pingTimer = ping
        ping.resume()

        let stats = DispatchSource.makeTimerSource(queue: netQueue)
        stats.schedule(deadline: .now() + 1.0, repeating: 1.0)
        stats.setEventHandler { [weak self] in
            guard let self = self, self.generation == gen, self.authenticated else { return }
            let now = Date()
            let dt = max(0.1, now.timeIntervalSince(self.windowStartDate))
            let fps = Double(self.windowFrames) / dt
            let mbps = (Double(self.windowBytes) * 8.0) / dt / 1_000_000.0
            self.windowFrames = 0
            self.windowBytes = 0
            self.windowStartDate = now
            self.updateUI {
                self.currentFps = fps
                self.currentBitrateMbps = mbps
            }
        }
        statsTimer = stats
        stats.resume()
    }

    private func stopTimersLocked() {
        pingTimer?.cancel()
        pingTimer = nil
        statsTimer?.cancel()
        statsTimer = nil
        pendingPings.removeAll()
        windowFrames = 0
        windowBytes = 0
    }

    private func failNonRetryableLocked(_ message: String) {
        cancelActiveConnectionLocked()
        audioPlayer.stop()
        manualDisconnect = true
        updateUI {
            self.lastError = message
            self.state = .failed(message)
            self.pingRttMs = nil
            self.currentFps = 0
            self.currentBitrateMbps = 0
            self.screenOff = false
        }
    }

    private func handleDisconnectLocked(reason: String, gen: UInt64) {
        guard generation == gen else { return }
        cancelActiveConnectionLocked()
        audioPlayer.stop()
        // Keep last rendered frame visible during reconnect (avoid black screen)
        videoDecoder.reset(removeImage: false)

        if manualDisconnect {
            updateUI {
                self.state = .disconnected
                self.pingRttMs = nil
                self.currentFps = 0
                self.currentBitrateMbps = 0
                self.screenOff = false
            }
            return
        }

        reconnectAttempt += 1
        let delay = min(15, 1 << min(reconnectAttempt - 1, 4))
        let attemptSnapshot = reconnectAttempt

        updateUI {
            self.lastError = reason
            self.pingRttMs = nil
            self.currentFps = 0
            self.currentBitrateMbps = 0
            self.screenOff = false
            self.state = .reconnecting(attempt: attemptSnapshot, delaySeconds: delay)
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.manualDisconnect else { return }
            self.startConnectionLocked()
        }
        reconnectWorkItem = work
        netQueue.asyncAfter(deadline: .now() + .seconds(delay), execute: work)
    }

    private func updateUI(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}
