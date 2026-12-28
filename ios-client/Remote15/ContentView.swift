import SwiftUI
import Network

/// Watches iOS network path updates and refreshes `en0` Wi-Fi IP + netmask snapshots.
final class WifiInterfaceMonitor: ObservableObject {
    @Published private(set) var wifiInterface: LocalIPv4Interface? = NetworkClassifier.currentWifiInterface()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.dandan.remote15.wifiMonitor")

    init() {
        monitor.pathUpdateHandler = { [weak self] _ in
            self?.refresh()
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }

    func refresh() {
        let latest = NetworkClassifier.currentWifiInterface()
        DispatchQueue.main.async { [weak self] in
            if self?.wifiInterface != latest {
                self?.wifiInterface = latest
            }
        }
    }
}

/// 月遥 (YueYao) connection screen styled with deep navy night, warm orange glow,
/// crescent moon motif, live same-LAN / remote subnet classification, per-route
/// independent manual preferences, card-based history, and Keychain token storage.
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var connection = ConnectionManager()
    @StateObject private var historyStore = ConnectionHistoryStore()
    @StateObject private var wifiMonitor = WifiInterfaceMonitor()
    @ObservedObject private var lanCache = HostLanCacheStore.shared

    @State private var host: String = ConnectionPreferences.loadHost()
    @State private var portText: String = ConnectionPreferences.loadPort()
    @State private var qualityPref: RemoteProtocol.QualityPreference = .auto
    @State private var fpsPref: RemoteProtocol.FpsPreference = .auto
    @State private var audioPref: RemoteProtocol.AudioPreference = .auto
    @State private var token: String = KeychainHelper.loadToken()
    @State private var showToken = false
    @State private var showingRemote = false
    @State private var showingDiagnosticLog = false
    @State private var lastLoggedHomepageKey: String = ""

    private var parsedPort: UInt16? {
        UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var currentRouteEvaluation: RouteEvaluation {
        NetworkClassifier.evaluatePreliminary(
            dialedHost: host,
            localWifi: wifiMonitor.wifiInterface,
            cachedEntry: lanCache.entry(for: host)
        )
    }

    private var currentRoute: NetworkRoute {
        currentRouteEvaluation.route
    }

    private var homepageRouteSubtitle: String {
        guard wifiMonitor.wifiInterface != nil else {
            return "未连 Wi-Fi"
        }
        switch currentRouteEvaluation.cacheStatus {
        case .cacheHit:
            return "上次连接缓存命中 · 同子网"
        case .cacheInvalidated:
            return currentRoute == .sameLan ? "Wi-Fi 同子网" : "Wi-Fi 子网已变 · 连接后复核"
        case .noCache, .none:
            return currentRoute == .sameLan ? "Wi-Fi 同子网" : "连接后按设备 LAN IP 复核"
        }
    }

    private var resolvedQuality: RemoteProtocol.VideoQuality {
        qualityPref.resolved(for: currentRoute)
    }

    private var resolvedFps: RemoteProtocol.TargetFps {
        fpsPref.resolved(for: currentRoute)
    }

    private var resolvedAudio: Bool {
        audioPref.resolved(for: currentRoute)
    }

    private var canConnect: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (parsedPort ?? 0) > 0
    }

    var body: some View {
        ZStack {
            YueYaoNightBackground()

            List {
                // Brand Header
                brandHeader
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 16, leading: 20, bottom: 8, trailing: 20))

                // Main Connection Card
                connectionCard
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 10, trailing: 16))

                // Last Error Banner (if any)
                if let err = connection.lastError, !err.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(YueYaoTheme.warmGlow)
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(YueYaoTheme.textPrimary)
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(YueYaoTheme.coralAccent.opacity(0.28))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(YueYaoTheme.coralAccent.opacity(0.6), lineWidth: 1)
                            )
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 8, trailing: 16))
                }

                // History Cards Section (native swipe-to-delete via List)
                if !historyStore.entries.isEmpty {
                    Section {
                        ForEach(historyStore.entries) { entry in
                            historyRowCard(entry)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        }
                        .onDelete { offsets in
                            YueYaoHaptics.light()
                            historyStore.delete(at: offsets)
                        }
                    } header: {
                        HStack {
                            Label("历史连接", systemImage: "clock.arrow.circlepath")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(YueYaoTheme.moonCream)
                            Spacer()
                            Button("清空", role: .destructive) {
                                YueYaoHaptics.warning()
                                historyStore.clearAll()
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(YueYaoTheme.warmGlow)
                        }
                        .textCase(nil)
                        .padding(.horizontal, 4)
                    }
                }

                // Footer Note
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.caption)
                        .foregroundStyle(YueYaoTheme.warmGlow.opacity(0.8))
                    Text("Token 仅存 iOS Keychain；锁屏支持手动输 PIN 解锁（不绕过锁屏、不记录 PIN），仅在局域网或 Tailscale 内网使用。")
                        .font(.caption)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                }
                .padding(.vertical, 6)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 24, trailing: 20))
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(false)
        .onAppear {
            wifiMonitor.refresh()
            reloadPreferences(for: currentRoute)
            bindAuthHistoryCallback()
            logHomepagePrejudgmentIfNeeded()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                wifiMonitor.refresh()
                logHomepagePrejudgmentIfNeeded()
            }
        }
        .onChange(of: currentRoute) { newRoute in
            // Load the independent preference bucket for this route without ever overwriting stored choices
            reloadPreferences(for: newRoute)
        }
        .onChange(of: wifiMonitor.wifiInterface) { _ in
            reloadPreferences(for: currentRoute)
            logHomepagePrejudgmentIfNeeded()
        }
        .onChange(of: lanCache.entries) { _ in
            reloadPreferences(for: currentRoute)
            logHomepagePrejudgmentIfNeeded()
        }
        .onChange(of: host) { newHost in
            let trimmed = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if NetworkClassifier.parseIPv4(trimmed) != nil || lanCache.entry(for: trimmed) != nil {
                logHomepagePrejudgmentIfNeeded()
            }
        }
        .fullScreenCover(isPresented: $showingRemote) {
            RemoteControlView(
                connection: connection,
                fileTransfer: connection.fileTransfer,
                onManualQualitySelected: { quality in
                    let route = connection.activeRoute
                    let pref = RemoteProtocol.QualityPreference.from(quality: quality)
                    ConnectionPreferences.saveQualityPreference(pref, for: route)
                    if route == currentRoute {
                        qualityPref = pref
                    }
                },
                onManualFpsSelected: { fps in
                    let route = connection.activeRoute
                    let pref = RemoteProtocol.FpsPreference.from(fps: fps)
                    ConnectionPreferences.saveFpsPreference(pref, for: route)
                    if route == currentRoute {
                        fpsPref = pref
                    }
                },
                onManualAudioSelected: { enabled in
                    let route = connection.activeRoute
                    let pref: RemoteProtocol.AudioPreference = enabled ? .on : .off
                    ConnectionPreferences.saveAudioPreference(pref, for: route)
                    if route == currentRoute {
                        audioPref = pref
                    }
                },
                onClose: {
                    showingRemote = false
                    wifiMonitor.refresh()
                    reloadPreferences(for: currentRoute)
                    logHomepagePrejudgmentIfNeeded()
                }
            )
        }
        .sheet(isPresented: $showingDiagnosticLog) {
            DiagnosticLogView(
                logStore: connection.diagnosticLog,
                liveWifi: wifiMonitor.wifiInterface,
                lastDialedHost: connection.lastDialedHost.isEmpty ? host : connection.lastDialedHost,
                lastDaemonLanIps: connection.lastDaemonLanIps.isEmpty
                    ? (lanCache.entry(for: host)?.daemonLanIps ?? [])
                    : connection.lastDaemonLanIps,
                lastVerdictText: connection.lastRouteEvaluation?.summary ?? currentRouteEvaluation.summary
            )
        }
    }

    private var brandHeader: some View {
        HStack(spacing: 16) {
            ZStack {
                if let icon = Bundle.main.appIconImage {
                    Image(uiImage: icon)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 62, height: 62)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(YueYaoTheme.cardSurface)
                        .frame(width: 62, height: 62)
                        .overlay(
                            Image(systemName: "moon.stars.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(YueYaoTheme.moonCream)
                        )
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(YueYaoTheme.warmGlow.opacity(0.45), lineWidth: 1.2)
            )
            .shadow(color: YueYaoTheme.warmOrange.opacity(0.35), radius: 14, y: 4)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("月遥")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundStyle(YueYaoTheme.textPrimary)
                    Image(systemName: "moon.fill")
                        .font(.subheadline)
                        .foregroundStyle(YueYaoTheme.moonCream)
                }
                Text("低延迟远程控屏 · 同局域网 / 远程")
                    .font(.caption)
                    .foregroundStyle(YueYaoTheme.textSecondary)
            }

            Spacer()

            Button {
                YueYaoHaptics.light()
                wifiMonitor.refresh()
                showingDiagnosticLog = true
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 16, weight: .semibold))
                    Text("日志")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(YueYaoTheme.warmGlow)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(YueYaoTheme.cardSurface.opacity(0.9))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(YueYaoTheme.cardBorder, lineWidth: 1)
                        )
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开诊断日志")
        }
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Host + Port + Token rows
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "network")
                        .foregroundStyle(YueYaoTheme.warmGlow)
                        .frame(width: 20)
                    TextField("主机 IP（192.168.x.x 或 100.x.x.x）", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.numbersAndPunctuation)
                        .font(.body.monospaced())
                        .foregroundStyle(YueYaoTheme.textPrimary)
                    if !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        routeBadge(for: currentRoute)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(YueYaoTheme.fieldBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack(spacing: 10) {
                    Image(systemName: "number")
                        .foregroundStyle(YueYaoTheme.warmGlow)
                        .frame(width: 20)
                    Text("端口")
                        .font(.subheadline)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                    Spacer()
                    TextField("28183", text: $portText)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numberPad)
                        .font(.body.monospacedDigit())
                        .foregroundStyle(YueYaoTheme.textPrimary)
                        .frame(maxWidth: 110)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(YueYaoTheme.fieldBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(YueYaoTheme.warmGlow)
                        .frame(width: 20)
                    if showToken {
                        TextField("配对 token（存 Keychain）", text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .font(.footnote.monospaced())
                            .foregroundStyle(YueYaoTheme.textPrimary)
                    } else {
                        SecureField("配对 token（存 Keychain）", text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .foregroundStyle(YueYaoTheme.textPrimary)
                    }
                    Button {
                        showToken.toggle()
                    } label: {
                        Image(systemName: showToken ? "eye.slash" : "eye")
                            .foregroundStyle(YueYaoTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(YueYaoTheme.fieldBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            // Route classification summary + per-route preferences
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: currentRoute == .sameLan ? "wifi" : "globe")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(routeColor(for: currentRoute))
                    Text("连接前预判：\(currentRoute.label)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(routeColor(for: currentRoute))
                    Spacer()
                    Text(homepageRouteSubtitle)
                        .font(.caption2)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(routeColor(for: currentRoute).opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                // Quality preference (per-route)
                HStack {
                    Label("画质", systemImage: "sparkles.tv")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(YueYaoTheme.moonCream)
                    Spacer()
                    Text(qualityPref == .auto ? "自动 → \(resolvedQuality.title)" : resolvedQuality.title)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(YueYaoTheme.warmGlow)
                }
                Picker("画质", selection: qualityBinding) {
                    ForEach(RemoteProtocol.QualityPreference.allCases) { pref in
                        Text(pref.title).tag(pref)
                    }
                }
                .pickerStyle(.segmented)

                // FPS preference (per-route)
                HStack {
                    Label("帧率上限", systemImage: "speedometer")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(YueYaoTheme.moonCream)
                    Spacer()
                    Text(fpsPref == .auto ? "自动 → \(resolvedFps.title)" : resolvedFps.title)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(YueYaoTheme.warmGlow)
                }
                Picker("帧率", selection: fpsBinding) {
                    ForEach(RemoteProtocol.FpsPreference.allCases) { pref in
                        Text(pref.title).tag(pref)
                    }
                }
                .pickerStyle(.segmented)

                // Audio preference (per-route)
                HStack {
                    Label("系统音频", systemImage: resolvedAudio ? "speaker.wave.2.fill" : "speaker.slash")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(YueYaoTheme.moonCream)
                    Spacer()
                    Text(audioPref == .auto
                         ? (resolvedAudio ? "自动 → 开启 (AAC)" : "自动 → 静音")
                         : (resolvedAudio ? "开启 (AAC)" : "静音"))
                        .font(.caption2)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                }
                Picker("音频", selection: audioBinding) {
                    ForEach(RemoteProtocol.AudioPreference.allCases) { pref in
                        Text(pref.title).tag(pref)
                    }
                }
                .pickerStyle(.segmented)

                Text("自动默认：同局域网 = 原画 + 120fps + 有声；远程 = 720p + 60fps + 静音。经 Tailscale 连接且双方在同一 Wi-Fi 时，连上后自动升级并缓存同局域网判定供首页预判复用；手动选择绝不被覆盖。")
                    .font(.caption2)
                    .foregroundStyle(YueYaoTheme.textSecondary)
            }

            // Glowing Primary Connect Button
            Button {
                YueYaoHaptics.medium()
                startSession()
            } label: {
                HStack(spacing: 10) {
                    if connection.state.isConnectingOrReconnecting {
                        ProgressView()
                            .tint(YueYaoTheme.navyBottom)
                            .controlSize(.small)
                        Text(connection.state.statusText)
                            .font(.headline)
                    } else {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.headline)
                        Text("连接并开始遥控")
                            .font(.headline)
                    }
                }
                .foregroundStyle(YueYaoTheme.navyBottom)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(YueYaoTheme.primaryGradient)
                        .opacity(canConnect ? 1.0 : 0.4)
                )
                .shadow(color: canConnect ? YueYaoTheme.warmOrange.opacity(0.35) : .clear, radius: 10, y: 4)
            }
            .buttonStyle(.plain)
            .disabled(!canConnect)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(YueYaoTheme.cardSurface.opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(YueYaoTheme.cardBorder, lineWidth: 1)
                )
        )
    }

    private func historyRowCard(_ entry: ConnectionHistoryEntry) -> some View {
        let entryRoute = entry.route(
            localWifi: wifiMonitor.wifiInterface,
            cachedEntry: lanCache.entry(for: entry.host)
        )
        return HStack(spacing: 12) {
            Button {
                YueYaoHaptics.light()
                host = entry.host
                portText = String(entry.port)
                reloadPreferences(for: entryRoute)
                logHomepagePrejudgmentIfNeeded()
            } label: {
                HStack(spacing: 12) {
                    Circle()
                        .fill(routeColor(for: entryRoute).opacity(0.2))
                        .frame(width: 36, height: 36)
                        .overlay(
                            Image(systemName: entryRoute == .sameLan ? "wifi" : (entry.tag == .tailscale ? "globe" : "server.rack"))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(routeColor(for: entryRoute))
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.host)
                            .font(.body.monospaced())
                            .foregroundStyle(YueYaoTheme.textPrimary)
                            .lineLimit(1)
                        Text("端口 \(entry.port) · \(entry.tag.rawValue)")
                            .font(.caption2)
                            .foregroundStyle(YueYaoTheme.textSecondary)
                    }

                    Spacer()

                    routeBadge(for: entryRoute)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Quick-connect button goes through the exact same connect-time classification & default resolution path
            Button {
                YueYaoHaptics.medium()
                host = entry.host
                portText = String(entry.port)
                startSession(targetHost: entry.host, targetPort: entry.port)
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(YueYaoTheme.navyBottom)
                    .frame(width: 30, height: 30)
                    .background(YueYaoTheme.primaryGradient, in: Circle())
                    .opacity(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.35 : 1.0)
            }
            .buttonStyle(.plain)
            .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel("直接连接 \(entry.host)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(YueYaoTheme.cardSurface.opacity(0.82))
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .stroke(YueYaoTheme.cardBorder.opacity(0.75), lineWidth: 0.8)
                )
        )
    }

    private func routeBadge(for route: NetworkRoute) -> some View {
        Text(route.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(routeColor(for: route))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(routeColor(for: route).opacity(0.18), in: Capsule())
    }

    private func routeColor(for route: NetworkRoute) -> Color {
        switch route {
        case .sameLan:
            return Color(red: 0.42, green: 0.90, blue: 0.62)
        case .remote:
            return Color(red: 0.56, green: 0.76, blue: 1.0)
        }
    }

    private var qualityBinding: Binding<RemoteProtocol.QualityPreference> {
        Binding(
            get: { qualityPref },
            set: { newVal in
                qualityPref = newVal
                ConnectionPreferences.saveQualityPreference(newVal, for: currentRoute)
            }
        )
    }

    private var fpsBinding: Binding<RemoteProtocol.FpsPreference> {
        Binding(
            get: { fpsPref },
            set: { newVal in
                fpsPref = newVal
                ConnectionPreferences.saveFpsPreference(newVal, for: currentRoute)
            }
        )
    }

    private var audioBinding: Binding<RemoteProtocol.AudioPreference> {
        Binding(
            get: { audioPref },
            set: { newVal in
                audioPref = newVal
                ConnectionPreferences.saveAudioPreference(newVal, for: currentRoute)
            }
        )
    }

    private func reloadPreferences(for route: NetworkRoute) {
        qualityPref = ConnectionPreferences.loadQualityPreference(for: route)
        fpsPref = ConnectionPreferences.loadFpsPreference(for: route)
        audioPref = ConnectionPreferences.loadAudioPreference(for: route)
    }

    private func bindAuthHistoryCallback() {
        connection.onAuthenticated = { [historyStore] connectedHost, connectedPort in
            historyStore.record(host: connectedHost, port: connectedPort)
        }
    }

    private func logHomepagePrejudgmentIfNeeded() {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let eval = currentRouteEvaluation
        let wifiKey: String
        if let wifi = wifiMonitor.wifiInterface,
           let ip = NetworkClassifier.parseIPv4(wifi.ip),
           let mask = NetworkClassifier.parseIPv4(wifi.netmask),
           NetworkClassifier.isValidNetmask(mask) {
            wifiKey = "\(ip & mask)/\(mask)"
        } else {
            wifiKey = "none"
        }
        let dedupKey = "\(trimmed.lowercased())|\(wifiKey)|\(eval.cacheStatus?.rawValue ?? "none")|\(eval.route.rawValue)"
        guard dedupKey != lastLoggedHomepageKey else { return }
        lastLoggedHomepageKey = dedupKey
        if let msg = eval.cacheDiagnosticMessage {
            connection.diagnosticLog.log(.detect, msg)
        }
    }

    /// Unified session entry point used by both the main Connect button and history-entry quick-connect.
    /// Always classifies at connect time from the FINAL target address + fresh `en0` Wi-Fi interface
    /// + per-host cached daemon LAN info, then resolves per-route preferences without overwriting manual choices.
    private func startSession(targetHost: String? = nil, targetPort: UInt16? = nil) {
        let cleanHost = (targetHost ?? host).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = targetPort ?? parsedPort ?? RemoteProtocol.defaultPort
        guard !cleanHost.isEmpty, !cleanToken.isEmpty, port > 0 else { return }

        let freshWifi = NetworkClassifier.currentWifiInterface()
        let cachedEntry = lanCache.entry(for: cleanHost)
        let finalRoute = NetworkClassifier.classify(
            targetHost: cleanHost,
            localWifi: freshWifi,
            cachedEntry: cachedEntry
        )

        let qPref = ConnectionPreferences.loadQualityPreference(for: finalRoute)
        let fPref = ConnectionPreferences.loadFpsPreference(for: finalRoute)
        let aPref = ConnectionPreferences.loadAudioPreference(for: finalRoute)

        let initialQuality = qPref.resolved(for: finalRoute)
        let initialFps = fPref.resolved(for: finalRoute)
        let initialAudio = aPref.resolved(for: finalRoute)

        // Keep UI pickers synced to the final route's persisted settings
        qualityPref = qPref
        fpsPref = fPref
        audioPref = aPref

        ConnectionPreferences.save(host: cleanHost, port: port)
        KeychainHelper.saveToken(cleanToken)
        bindAuthHistoryCallback()

        showingRemote = true
        connection.connect(
            host: cleanHost,
            port: port,
            token: cleanToken,
            route: finalRoute,
            initialQuality: initialQuality,
            initialFps: initialFps,
            initialAudio: initialAudio,
            localWifi: freshWifi
        )
    }
}
