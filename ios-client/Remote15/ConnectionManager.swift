import Foundation
import Combine
import Network
import CryptoKit
import UIKit

/// Manages TCP NWConnection lifecycle, protocol v1 framing, HMAC-SHA256 handshake,
/// post-connect real same-LAN detection (comparing iPhone en0 against daemon-reported LAN IPs),
/// 2s ping/pong heartbeat with 6s timeout, exponential backoff reconnect, live quality & fps switching,
/// AAC-LC audio streaming, persistent pseudo screen-off sync, text commit, bidirectional clipboard,
/// diagnostic logging, and 1s stream stats sampling.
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
    @Published private(set) var routeIsPreliminary: Bool = true
    @Published private(set) var sameLanUpgradedFromNonLanDial: Bool = false
    @Published private(set) var lastRouteEvaluation: RouteEvaluation?
    @Published private(set) var lastDialedHost: String = ""
    @Published private(set) var lastDaemonLanIps: [String] = []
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
    let fileTransfer = FileTransferManager()
    let diagnosticLog = DiagnosticLogStore.shared
    var onAuthenticated: ((String, UInt16) -> Void)?

    private let netQueue = DispatchQueue(label: "com.dandan.remote15.network", qos: .userInteractive)
    private let heartbeatQueue = DispatchQueue(label: "com.dandan.remote15.heartbeat", qos: .userInteractive)
    private let heartbeatLock = NSLock()
    private var connection: NWConnection?
    private var generation: UInt64 = 0
    private var frameCursor = FrameBufferCursor()

    private var activeHost: String = ""
    private var activePort: UInt16 = RemoteProtocol.defaultPort
    private var activeToken: Data = Data()
    private var sessionRoute: NetworkRoute = .remote
    private var sessionLocalWifi: LocalIPv4Interface?
    private var sessionManualOverrides = SessionManualOverrides.none
    private var initialSettingsDispatched = false
    private var receivedDeviceInfo = false
    private var hasLoggedInitialScreenOff = false
    private var lastLoggedLockedState: Bool? = nil
    private var initialConfigFallbackWorkItem: DispatchWorkItem?
    private var deviceInfoTimeoutWorkItem: DispatchWorkItem?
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

    // Guarded by heartbeatLock so ping transmission and pong/media liveness checks
    // run on heartbeatQueue without waiting behind 120fps receive parsing on netQueue.
    private var hbGeneration: UInt64 = 0
    private var hbAuthenticated: Bool = false
    private var hbConnection: NWConnection?
    private var pingSeq: UInt32 = 0
    private var pendingPings: [UInt32: Date] = [:]
    private var lastPongDate = Date()
    private var lastInboundMediaDate = Date()
    private var lastDelayedPongLogDate = Date.distantPast
    private var pongSampleCount: Int = 0
    private var lastLoggedRttMs: Int = -1

    // Tracked strictly on netQueue
    private var latestVideoPtsUs: Int64 = 0
    private var latestStatsFps: Double = 0
    private var latestStatsMbps: Double = 0
    private var windowFrames: Int = 0
    private var windowBytes: Int = 0
    private var windowStartDate = Date()

    init() {
        videoDecoder.onRequestKeyframe = { [weak self] in
            self?.requestKeyframe()
        }
        fileTransfer.sendFrame = { [weak self] data, completion in
            self?.sendFileFrame(data, completion: completion)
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

        // Defense-in-depth: register secret in memory only so it can never be written to diagnostic logs.
        diagnosticLog.registerSensitiveToken(trimmedToken)

        let cachedEntry = HostLanCacheStore.shared.entry(for: trimmedHost)
        let prelimEval = NetworkClassifier.evaluatePreliminary(
            dialedHost: trimmedHost,
            localWifi: localWifi,
            cachedEntry: cachedEntry
        )
        let prelimPrefs = ConnectionPreferences.loadSnapshot(for: route)
        let prelimResolved = ResolvedSessionSettings.resolve(route: route, routePref: prelimPrefs)

        diagnosticLog.log(.session, "Connect initiated -> dialed=\(trimmedHost):\(port)")
        if let cacheMsg = prelimEval.cacheDiagnosticMessage {
            diagnosticLog.log(.detect, cacheMsg)
        }
        diagnosticLog.log(
            .detect,
            "Pre-connect preliminary verdict=\(prelimEval.route.label), cacheStatus=\(prelimEval.cacheStatus?.rawValue ?? "none"), dialed=\(trimmedHost), en0=\(localWifi?.displayText ?? "none"), summary=\(prelimEval.summary); steps=[\(prelimEval.steps.joined(separator: " | "))]"
        )
        diagnosticLog.log(
            .settings,
            "Preliminary settings (\(route.label)): \(prelimResolved.diagnosticDescription)"
        )

        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.cancelActiveConnectionLocked()
            self.activeHost = trimmedHost
            self.activePort = port
            self.activeToken = Data(trimmedToken.utf8)
            self.sessionRoute = route
            self.sessionLocalWifi = localWifi
            self.sessionManualOverrides = .none
            self.initialSettingsDispatched = false
            self.hasLoggedInitialScreenOff = false
            self.targetQuality = initialQuality
            self.targetFps = initialFps
            self.targetAudioEnabled = initialAudio
            self.manualDisconnect = false
            self.reconnectAttempt = 0
            self.latestVideoPtsUs = 0
            self.heartbeatLock.lock()
            self.pongSampleCount = 0
            self.lastLoggedRttMs = -1
            self.heartbeatLock.unlock()
            self.videoDecoder.reset(removeImage: true)
            self.audioPlayer.stop()
            self.audioPlayer.setMuted(!initialAudio)
            self.updateUI {
                self.lastError = nil
                self.pingRttMs = nil
                self.currentFps = 0
                self.currentBitrateMbps = 0
                self.activeRoute = route
                self.routeIsPreliminary = true
                self.sameLanUpgradedFromNonLanDial = false
                self.lastRouteEvaluation = prelimEval
                self.lastDialedHost = trimmedHost
                self.lastDaemonLanIps = []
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
            self.diagnosticLog.log(.session, "Manual retry requested -> \(self.activeHost):\(self.activePort)")
            self.manualDisconnect = false
            self.reconnectAttempt = 0
            self.cancelActiveConnectionLocked()
            self.startConnectionLocked()
        }
    }

    func disconnect() {
        netQueue.async { [weak self] in
            guard let self = self else { return }
            let wasHost = self.activeHost
            self.manualDisconnect = true
            self.cancelActiveConnectionLocked()
            self.videoDecoder.reset(removeImage: true)
            self.audioPlayer.stop()
            if !wasHost.isEmpty {
                self.diagnosticLog.log(.session, "Disconnected by user (host=\(wasHost); daemon pseudo-off persists independently)")
            }
            self.updateUI {
                self.state = .disconnected
                self.pingRttMs = nil
                self.currentFps = 0
                self.currentBitrateMbps = 0
                self.screenOff = false
                self.screenOffMethod = nil
                self.sameLanUpgradedFromNonLanDial = false
                self.clipboardFeedback = nil
            }
        }
    }

    func setQuality(_ quality: RemoteProtocol.VideoQuality) {
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.sessionManualOverrides.quality = quality.rawValue
            self.targetQuality = quality
            let fps = self.targetFps
            self.diagnosticLog.log(.settings, "Manual quality=\(quality.rawValue) (fps=\(fps.rawValue), route=\(self.sessionRoute.label))")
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
            self.sessionManualOverrides.fps = fps.rawValue
            self.targetFps = fps
            self.diagnosticLog.log(.settings, "Manual fps=\(fps.rawValue) (quality=\(self.targetQuality.rawValue), route=\(self.sessionRoute.label))")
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
            self.sessionManualOverrides.audio = enabled
            self.targetAudioEnabled = enabled
            self.audioPlayer.setMuted(!enabled)
            if !enabled {
                self.audioPlayer.stop()
            }
            self.diagnosticLog.log(.settings, "Manual audio=\(enabled ? "ON" : "OFF") (route=\(self.sessionRoute.label))")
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
        diagnosticLog.log(.screenOff, "Send set-screen-off -> \(off ? "ON" : "OFF")")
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

    /// Re-sends the active quality/fps configuration without marking a manual override.
    /// Prompts the daemon to re-query Android display dimensions/rotation and recreate
    /// the encoder if Android rotated, or emit a recovery keyframe if unchanged.
    func syncDisplayOrientation() {
        netQueue.async { [weak self] in
            guard let self = self,
                  self.authenticated,
                  self.initialSettingsDispatched,
                  let conn = self.connection else { return }
            let frame = RemoteProtocol.encodeSetQuality(self.targetQuality, fps: self.targetFps)
            self.diagnosticLog.log(
                .settings,
                "Display orientation sync requested (quality=\(self.targetQuality.rawValue), fps=\(self.targetFps.rawValue))"
            )
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    private func sendRaw(_ data: Data) {
        netQueue.async { [weak self] in
            guard let self = self, self.authenticated, let conn = self.connection else { return }
            conn.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    private func sendFileFrame(_ data: Data, completion: @escaping (Bool) -> Void) {
        netQueue.async { [weak self] in
            guard let self = self, self.authenticated, let conn = self.connection else {
                completion(false)
                return
            }
            let gen = self.generation
            conn.send(content: data, completion: .contentProcessed { [weak self] error in
                if let error = error {
                    completion(false)
                    guard let self = self else { return }
                    self.netQueue.async { [weak self] in
                        guard let self = self, self.generation == gen else { return }
                        self.diagnosticLog.log(.error, "TCP send failed (file-transfer): \(error.localizedDescription)")
                        self.handleDisconnectLocked(reason: "文件传输发送失败（\(error.localizedDescription)）", gen: gen)
                    }
                } else {
                    completion(true)
                }
            })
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
        initialConfigFallbackWorkItem?.cancel()
        initialConfigFallbackWorkItem = nil
        deviceInfoTimeoutWorkItem?.cancel()
        deviceInfoTimeoutWorkItem = nil
        stopTimersLocked()
        authenticated = false
        initialSettingsDispatched = false
        receivedDeviceInfo = false
        hasLoggedInitialScreenOff = false
        lastLoggedLockedState = nil
        latestVideoPtsUs = 0
        frameCursor.reset(keepingCapacity: false)
        fileTransfer.handleConnectionClosed()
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
        initialSettingsDispatched = false
        receivedDeviceInfo = false
        hasLoggedInitialScreenOff = false
        frameCursor.reset(keepingCapacity: true)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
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
                self.diagnosticLog.log(.session, "TCP ready (\(self.activeHost):\(self.activePort)); starting HMAC handshake")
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

    private func sendChecked(conn: NWConnection, data: Data, gen: UInt64, label: String) {
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let error = error, let self = self else { return }
            self.netQueue.async { [weak self] in
                guard let self = self, self.generation == gen else { return }
                self.diagnosticLog.log(.error, "TCP send failed (\(label)): \(error.localizedDescription)")
                self.handleDisconnectLocked(reason: "发送失败（\(error.localizedDescription)）", gen: gen)
            }
        })
    }

    private func receiveNextChunkLocked(conn: NWConnection, gen: UInt64) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] data, _, isComplete, error in
            guard let self = self, self.generation == gen else { return }

            if let data = data, !data.isEmpty {
                self.frameCursor.append(data)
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
        while true {
            switch frameCursor.nextFrame() {
            case .needMoreData:
                return true
            case .invalidMagic:
                handleDisconnectLocked(reason: "协议帧头校验失败", gen: gen)
                return false
            case .unsupportedVersion(let ver):
                failNonRetryableLocked("协议版本不兼容（收到 v\(ver)，仅支持 v\(RemoteProtocol.version)）")
                return false
            case .invalidLength(let length):
                handleDisconnectLocked(reason: "收到异常帧长度：\(length)", gen: gen)
                return false
            case .frame(let rawType, let payload):
                if !handleFrameLocked(rawType: rawType, payload: payload, conn: conn, gen: gen) {
                    return false
                }
            }
        }
    }

    private func dispatchInitialSettingsLocked(conn: NWConnection, gen: UInt64, reason: String) {
        guard !initialSettingsDispatched else { return }
        initialSettingsDispatched = true
        initialConfigFallbackWorkItem?.cancel()
        initialConfigFallbackWorkItem = nil

        let qualityFrame = RemoteProtocol.encodeSetQuality(targetQuality, fps: targetFps)
        sendChecked(conn: conn, data: qualityFrame, gen: gen, label: "initial-set-quality")

        audioPlayer.setMuted(!targetAudioEnabled)
        if targetAudioEnabled {
            let audioFrame = RemoteProtocol.encodeSetAudio(true)
            sendChecked(conn: conn, data: audioFrame, gen: gen, label: "initial-set-audio")
        } else {
            audioPlayer.stop()
        }

        let reqKf = RemoteProtocol.encodeFrame(type: .requestKeyframe)
        sendChecked(conn: conn, data: reqKf, gen: gen, label: "initial-request-keyframe")

        diagnosticLog.log(
            .settings,
            "Dispatched initial settings (\(reason), route=\(sessionRoute.label)): quality=\(targetQuality.rawValue), fps=\(targetFps.rawValue), audio=\(targetAudioEnabled ? "ON" : "OFF")"
        )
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
            sendChecked(conn: conn, data: authFrame, gen: gen, label: "auth")

        case .authResult:
            guard payload.count == 1 else {
                handleDisconnectLocked(reason: "鉴权响应格式异常", gen: gen)
                return false
            }
            if payload[payload.startIndex] == 1 {
                authenticated = true
                receivedDeviceInfo = false
                reconnectAttempt = 0
                startTimersLocked(conn: conn, gen: gen)
                diagnosticLog.log(.session, "Auth OK (HMAC-SHA256 verified); awaiting device-info (timeout=\(Int(SessionHealth.deviceInfoTimeoutSeconds))s)")

                // Fail-fast guard: if daemon never delivers device-info within 3s after Auth OK,
                // log, tear down, and auto-reconnect with exponential backoff instead of hanging.
                let diTimeoutWork = DispatchWorkItem { [weak self] in
                    guard let self = self,
                          self.generation == gen,
                          self.authenticated,
                          !self.receivedDeviceInfo else { return }
                    self.diagnosticLog.log(
                        .error,
                        "device-info timeout after \(Int(SessionHealth.deviceInfoTimeoutSeconds))s post-Auth OK; tearing down for auto-reconnect"
                    )
                    self.handleDisconnectLocked(reason: "握手超时（3s 未收到设备信息）", gen: gen)
                }
                deviceInfoTimeoutWorkItem?.cancel()
                deviceInfoTimeoutWorkItem = diTimeoutWork
                netQueue.asyncAfter(deadline: .now() + SessionHealth.deviceInfoTimeoutSeconds, execute: diTimeoutWork)

                // Daemon sends device-info immediately after auth-result (within ~1-5ms) and waits 450ms
                // for our initial set-quality. Wait briefly for device-info so we evaluate the REAL
                // same-LAN verdict first and start the encoder directly at 原画+120fps+audio when same-LAN!
                let fallbackWork = DispatchWorkItem { [weak self] in
                    guard let self = self, self.generation == gen, self.authenticated else { return }
                    self.dispatchInitialSettingsLocked(conn: conn, gen: gen, reason: "preliminary-fallback-timeout")
                }
                initialConfigFallbackWorkItem = fallbackWork
                netQueue.asyncAfter(deadline: .now() + 0.35, execute: fallbackWork)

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
                    self.state = .connected
                    self.onAuthenticated?(connectedHost, connectedPort)
                }
            } else {
                diagnosticLog.log(.error, "Auth FAILED (auth-result=0)")
                failNonRetryableLocked("鉴权失败：配对 token 不正确")
                return false
            }

        case .deviceInfo:
            recordInboundActivity()
            do {
                let info = try JSONDecoder().decode(RemoteProtocol.DeviceInfo.self, from: payload)
                receivedDeviceInfo = true
                deviceInfoTimeoutWorkItem?.cancel()
                deviceInfoTimeoutWorkItem = nil
                let prevRoute = sessionRoute
                let freshWifi = NetworkClassifier.currentWifiInterface()
                sessionLocalWifi = freshWifi

                let eval = NetworkClassifier.evaluatePostConnect(
                    dialedHost: activeHost,
                    localWifi: freshWifi,
                    daemonLanIps: info.lanIps,
                    legacyDaemonLanIp: info.lanIp
                )
                sessionRoute = eval.route

                // Persist authoritative post-connect daemon LAN IPs + verdict for future homepage pre-judgment
                let savedCache = HostLanCacheStore.shared.update(
                    host: activeHost,
                    daemonLanIps: eval.daemonLanIps,
                    route: eval.route
                )
                diagnosticLog.log(
                    .detect,
                    "LAN cache updated for host (cachedIpCount=\(savedCache?.daemonLanIps.count ?? 0), verdict=\(eval.route.label))"
                )

                let routePref = ConnectionPreferences.loadSnapshot(for: eval.route)
                let resolved = ResolvedSessionSettings.resolve(
                    route: eval.route,
                    routePref: routePref,
                    sessionManual: sessionManualOverrides
                )
                let nextQuality = RemoteProtocol.VideoQuality(rawValue: resolved.qualityPreset) ?? .p720
                let nextFps = RemoteProtocol.TargetFps.nearest(to: resolved.fps)
                let nextAudio = resolved.audioEnabled

                diagnosticLog.log(
                    .detect,
                    "Post-connect verdict=\(eval.route.label) (prev=\(prevRoute.label)), dialed=\(activeHost), en0=\(freshWifi?.displayText ?? "none"), daemonLanIps=\(eval.daemonLanIps), matched=\(eval.matchedDaemonLanIp ?? "none"), model=\(info.model) \(info.width)x\(info.height)@\(info.displayRefreshRate ?? 0)Hz locked=\(info.locked), summary=\(eval.summary); steps=[\(eval.steps.joined(separator: " | "))]"
                )

                if !initialSettingsDispatched {
                    targetQuality = nextQuality
                    targetFps = nextFps
                    targetAudioEnabled = nextAudio
                    diagnosticLog.log(.settings, "Post-connect resolved (\(eval.route.label)): \(resolved.diagnosticDescription)")
                    dispatchInitialSettingsLocked(conn: conn, gen: gen, reason: "post-connect-verdict")
                } else {
                    // Fallback already sent preliminary settings (or rotation device-info arrived):
                    // upgrade/update ONLY when resolved differs (never overriding manual selections!)
                    let videoChanged = (nextQuality != targetQuality) || (nextFps != targetFps)
                    let audioChanged = (nextAudio != targetAudioEnabled)
                    if videoChanged {
                        targetQuality = nextQuality
                        targetFps = nextFps
                        let qualityFrame = RemoteProtocol.encodeSetQuality(nextQuality, fps: nextFps)
                        conn.send(content: qualityFrame, completion: .contentProcessed { _ in })
                        diagnosticLog.log(.settings, "Post-connect upgraded video (\(eval.route.label)): \(resolved.diagnosticDescription)")
                    }
                    if audioChanged {
                        targetAudioEnabled = nextAudio
                        audioPlayer.setMuted(!nextAudio)
                        if !nextAudio {
                            audioPlayer.stop()
                        }
                        let audioFrame = RemoteProtocol.encodeSetAudio(nextAudio)
                        conn.send(content: audioFrame, completion: .contentProcessed { _ in })
                        diagnosticLog.log(.settings, "Post-connect updated audio (\(eval.route.label)): audio=\(nextAudio ? "ON" : "OFF")")
                    }
                }

                let upgradedFromNonLan = (eval.route == .sameLan)
                    && (eval.matchedDaemonLanIp != nil)
                    && (eval.matchedDaemonLanIp != activeHost)

                let reportedScreenOff = info.screenOff
                let reportedScreenOffMethod = info.screenOffMethod
                if let sOff = reportedScreenOff, !hasLoggedInitialScreenOff {
                    hasLoggedInitialScreenOff = true
                    diagnosticLog.log(.screenOff, "Daemon initial device-info screenOff=\(sOff) method=\(reportedScreenOffMethod ?? "none")")
                }

                let curLocked = info.isKeyguardActive
                if lastLoggedLockedState != curLocked {
                    lastLoggedLockedState = curLocked
                    diagnosticLog.log(
                        .session,
                        "Lock-screen state: keyguardShowing=\(curLocked), lockScreenInputAllowed=\(info.supportsLockScreenInput), interactive=\(info.interactive ?? true)"
                    )
                }

                let appliedQ = targetQuality
                let appliedF = targetFps
                let appliedA = targetAudioEnabled
                updateUI {
                    self.deviceInfo = info
                    self.activeRoute = eval.route
                    self.routeIsPreliminary = false
                    self.sameLanUpgradedFromNonLanDial = upgradedFromNonLan
                    self.lastRouteEvaluation = eval
                    self.lastDaemonLanIps = eval.daemonLanIps
                    self.activeQuality = appliedQ
                    self.activeFps = appliedF
                    self.audioEnabled = appliedA
                    if let sOff = reportedScreenOff {
                        self.screenOff = sOff
                        self.screenOffMethod = reportedScreenOffMethod
                    }
                }
            } catch {
                diagnosticLog.log(.error, "Failed to decode device-info JSON (\(payload.count)B): \(error.localizedDescription)")
            }

        case .videoConfig:
            recordInboundActivity()
            if let cfg = try? JSONDecoder().decode(RemoteProtocol.VideoConfig.self, from: payload),
               let sps = Data(base64Encoded: cfg.sps),
               let pps = Data(base64Encoded: cfg.pps) {
                videoDecoder.configure(sps: sps, pps: pps, width: cfg.width, height: cfg.height)
                diagnosticLog.log(.settings, "Daemon video-config: \(cfg.codec) \(cfg.width)x\(cfg.height) @\(cfg.fps ?? 0)fps")
                updateUI {
                    self.videoConfig = cfg
                    if let reportedFps = cfg.fps, reportedFps > 0 {
                        self.activeFps = RemoteProtocol.TargetFps.nearest(to: reportedFps)
                    }
                }
            }

        case .videoFrame:
            recordInboundActivity()
            if let vf = RemoteProtocol.parseVideoFrame(payload) {
                latestVideoPtsUs = vf.ptsUs
                windowFrames += 1
                windowBytes += vf.annexB.count
                videoDecoder.decode(annexB: vf.annexB, ptsUs: vf.ptsUs, keyFrame: vf.keyFrame)
            }

        case .audioConfig:
            recordInboundActivity()
            if let acfg = try? JSONDecoder().decode(RemoteProtocol.AudioConfig.self, from: payload) {
                let asc = acfg.asc.flatMap { Data(base64Encoded: $0) }
                audioPlayer.configure(sampleRate: acfg.sampleRate, channels: acfg.channels, asc: asc)
                updateUI {
                    self.audioConfig = acfg
                }
            }

        case .audioFrame:
            recordInboundActivity()
            if targetAudioEnabled, let af = RemoteProtocol.parseAudioFrame(payload) {
                audioPlayer.enqueue(aacData: af.aacData, ptsUs: af.ptsUs, latestVideoPtsUs: latestVideoPtsUs)
            }

        case .audioState:
            if let st = try? JSONDecoder().decode(RemoteProtocol.AudioState.self, from: payload) {
                if !st.enabled {
                    audioPlayer.stop()
                }
                diagnosticLog.log(.settings, "Daemon audio-state: enabled=\(st.enabled) ok=\(st.ok) detail=\(st.detail ?? "")")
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
                diagnosticLog.log(.screenOff, "Daemon screen-off-state: off=\(st.off) method=\(st.method) ok=\(st.ok) detail=\(st.detail ?? "")")
                updateUI {
                    self.screenOff = st.off
                    self.screenOffMethod = st.method
                }
            }

        case .ping:
            recordInboundActivity()
            let pong = RemoteProtocol.encodeFrame(type: .pong, payload: payload)
            sendChecked(conn: conn, data: pong, gen: gen, label: "pong")

        case .pong:
            let now = Date()
            var measuredRtt: (seq: UInt32, rtt: Int, shouldLog: Bool)? = nil
            heartbeatLock.lock()
            lastPongDate = now
            lastInboundMediaDate = now
            if let seq = RemoteProtocol.parseUInt32BE(payload), let sentAt = pendingPings.removeValue(forKey: seq) {
                let rtt = max(0, Int((now.timeIntervalSince(sentAt) * 1000.0).rounded()))
                pongSampleCount += 1
                let significantJump = (lastLoggedRttMs >= 0) && (abs(rtt - lastLoggedRttMs) >= 30)
                let shouldLog = pongSampleCount <= 3 || pongSampleCount % 5 == 0 || significantJump
                if shouldLog {
                    lastLoggedRttMs = rtt
                }
                measuredRtt = (seq, rtt, shouldLog)
            }
            heartbeatLock.unlock()

            if let sample = measuredRtt {
                if sample.shouldLog {
                    diagnosticLog.log(
                        .rtt,
                        String(
                            format: "RTT=%dms (seq=%u, route=%@, fps=%.1f, bitrate=%.2fMbps)",
                            sample.rtt, sample.seq, sessionRoute.label, latestStatsFps, latestStatsMbps
                        )
                    )
                }
                updateUI {
                    self.pingRttMs = sample.rtt
                }
            }

        case .fileListResp:
            recordInboundActivity()
            fileTransfer.handleListResponse(payload)

        case .fileOffer:
            recordInboundActivity()
            fileTransfer.handleFileOffer(payload)

        case .fileAccept:
            recordInboundActivity()
            fileTransfer.handleFileAccept(payload)

        case .fileChunk:
            recordInboundActivity()
            fileTransfer.handleFileChunk(payload)

        case .fileAck:
            recordInboundActivity()
            fileTransfer.handleFileAck(payload)

        case .fileDone:
            recordInboundActivity()
            fileTransfer.handleFileDone(payload)

        case .fileCancel:
            recordInboundActivity()
            fileTransfer.handleFileCancel(payload)

        case .auth, .touch, .key, .text, .getClipboard, .requestKeyframe, .setQuality, .setFps, .setScreenOff, .setAudio, .stats, .fileListReq, .fileGet:
            break
        }

        return true
    }

    private func recordInboundActivity() {
        let now = Date()
        heartbeatLock.lock()
        lastInboundMediaDate = now
        heartbeatLock.unlock()
    }

    private func startTimersLocked(conn: NWConnection, gen: UInt64) {
        stopTimersLocked()
        let now = Date()
        heartbeatLock.lock()
        hbGeneration = gen
        hbAuthenticated = true
        hbConnection = conn
        pingSeq = 0
        pendingPings.removeAll()
        lastPongDate = now
        lastInboundMediaDate = now
        lastDelayedPongLogDate = .distantPast
        pongSampleCount = 0
        lastLoggedRttMs = -1
        heartbeatLock.unlock()

        windowFrames = 0
        windowBytes = 0
        latestStatsFps = 0
        latestStatsMbps = 0
        windowStartDate = now

        // Run heartbeat timer on dedicated heartbeatQueue so ping sending & liveness checks
        // can never be starved by 120fps frame parsing on netQueue.
        let ping = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        ping.schedule(
            deadline: .now() + SessionHealth.pingIntervalSeconds,
            repeating: SessionHealth.pingIntervalSeconds
        )
        ping.setEventHandler { [weak self] in
            guard let self = self else { return }
            let tickNow = Date()
            var actionConn: NWConnection?
            var pingFrameToSend: Data?
            var timedOutReason: String?
            var delayedWarningMsg: String?

            self.heartbeatLock.lock()
            if self.hbGeneration == gen, self.hbAuthenticated, let activeConn = self.hbConnection {
                let verdict = SessionHealth.evaluateHeartbeat(
                    now: tickNow,
                    lastPongDate: self.lastPongDate,
                    lastInboundMediaDate: self.lastInboundMediaDate,
                    timeoutSeconds: SessionHealth.heartbeatTimeoutSeconds
                )
                switch verdict {
                case .timedOut(let pongAge, let mediaAge):
                    timedOutReason = String(
                        format: "心跳超时（pong %.1fs 且媒体帧 %.1fs 无响应）",
                        pongAge, mediaAge
                    )
                case .pongDelayedMediaActive(let pongAge, let mediaAge):
                    if tickNow.timeIntervalSince(self.lastDelayedPongLogDate) >= SessionHealth.delayedPongLogIntervalSeconds {
                        self.lastDelayedPongLogDate = tickNow
                        delayedWarningMsg = String(
                            format: "Pong delayed (pongAge=%.1fs) while media active (lastFrame=%.2fs ago); keeping session alive",
                            pongAge, mediaAge
                        )
                    }
                    self.pingSeq &+= 1
                    let seq = self.pingSeq
                    self.pendingPings[seq] = tickNow
                    if self.pendingPings.count > 16 {
                        self.pendingPings.removeAll()
                        self.pendingPings[seq] = tickNow
                    }
                    pingFrameToSend = RemoteProtocol.encodePing(seq: seq)
                    actionConn = activeConn
                case .healthy:
                    self.pingSeq &+= 1
                    let seq = self.pingSeq
                    self.pendingPings[seq] = tickNow
                    if self.pendingPings.count > 16 {
                        self.pendingPings.removeAll()
                        self.pendingPings[seq] = tickNow
                    }
                    pingFrameToSend = RemoteProtocol.encodePing(seq: seq)
                    actionConn = activeConn
                }
            }
            self.heartbeatLock.unlock()

            if let warn = delayedWarningMsg {
                self.diagnosticLog.log(.rtt, warn)
            }
            if let reason = timedOutReason {
                self.netQueue.async { [weak self] in
                    self?.handleDisconnectLocked(reason: reason, gen: gen)
                }
                return
            }
            if let connToUse = actionConn, let frame = pingFrameToSend {
                self.sendChecked(conn: connToUse, data: frame, gen: gen, label: "ping")
            }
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
            self.latestStatsFps = fps
            self.latestStatsMbps = mbps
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
        heartbeatLock.lock()
        hbAuthenticated = false
        hbConnection = nil
        pendingPings.removeAll()
        heartbeatLock.unlock()
        windowFrames = 0
        windowBytes = 0
    }

    private func failNonRetryableLocked(_ message: String) {
        cancelActiveConnectionLocked()
        audioPlayer.stop()
        manualDisconnect = true
        diagnosticLog.log(.error, "Non-retryable failure: \(message)")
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
        diagnosticLog.log(.session, "Disconnected (\(reason)); scheduling reconnect #\(attemptSnapshot) in \(delay)s")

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
