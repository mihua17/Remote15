import SwiftUI

/// 月遥 (YueYao) connection screen styled with deep navy night, warm orange glow,
/// crescent moon motif, card-based history with LAN/Tailscale tags, and Keychain token storage.
struct ContentView: View {
    @StateObject private var connection = ConnectionManager()
    @StateObject private var historyStore = ConnectionHistoryStore()

    @State private var host: String = ConnectionPreferences.loadHost()
    @State private var portText: String = ConnectionPreferences.loadPort()
    @State private var qualityPref: RemoteProtocol.QualityPreference = ConnectionPreferences.loadQualityPreference()
    @State private var audioPref: RemoteProtocol.AudioPreference = ConnectionPreferences.loadAudioPreference()
    @State private var token: String = KeychainHelper.loadToken()
    @State private var showToken = false
    @State private var showingRemote = false

    private var parsedPort: UInt16? {
        UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var resolvedQuality: RemoteProtocol.VideoQuality {
        qualityPref.resolved(forHost: host)
    }

    private var resolvedAudio: Bool {
        audioPref.resolved(forHost: host)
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
                    Text("Token 仅存 iOS Keychain；锁屏时拒绝注入，仅在局域网或 Tailscale 内网使用。")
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
        .onAppear {
            qualityPref = ConnectionPreferences.loadQualityPreference()
            audioPref = ConnectionPreferences.loadAudioPreference()
            bindAuthHistoryCallback()
        }
        .fullScreenCover(isPresented: $showingRemote) {
            RemoteControlView(
                connection: connection,
                onManualQualitySelected: { quality in
                    let pref = RemoteProtocol.QualityPreference.from(quality: quality)
                    qualityPref = pref
                    ConnectionPreferences.saveQualityPreference(pref)
                },
                onManualAudioSelected: { enabled in
                    let pref: RemoteProtocol.AudioPreference = enabled ? .on : .off
                    audioPref = pref
                    ConnectionPreferences.saveAudioPreference(pref)
                },
                onClose: {
                    showingRemote = false
                }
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
                Text("低延迟远程控屏 · 局域网 / Tailscale")
                    .font(.caption)
                    .foregroundStyle(YueYaoTheme.textSecondary)
            }

            Spacer()
        }
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Host + Port row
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

            // Quality & Audio Preferences
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("画质", systemImage: "sparkles.tv")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(YueYaoTheme.moonCream)
                    Spacer()
                    Text(resolvedQuality.title)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(YueYaoTheme.warmGlow)
                }
                Picker("画质", selection: $qualityPref) {
                    ForEach(RemoteProtocol.QualityPreference.allCases) { pref in
                        Text(pref.title).tag(pref)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: qualityPref) { newVal in
                    ConnectionPreferences.saveQualityPreference(newVal)
                }

                HStack {
                    Label("系统音频", systemImage: resolvedAudio ? "speaker.wave.2.fill" : "speaker.slash")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(YueYaoTheme.moonCream)
                    Spacer()
                    Text(resolvedAudio ? "连接后开启 (AAC)" : "连接后静音")
                        .font(.caption2)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                }
                Picker("音频", selection: $audioPref) {
                    ForEach(RemoteProtocol.AudioPreference.allCases) { pref in
                        Text(pref.title).tag(pref)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: audioPref) { newVal in
                    ConnectionPreferences.saveAudioPreference(newVal)
                }

                Text("自动策略：局域网默认原画 + 开启音频，Tailscale / 远程默认 720p + 静音。")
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
        Button {
            YueYaoHaptics.light()
            host = entry.host
            portText = String(entry.port)
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(tagColor(for: entry.tag).opacity(0.2))
                    .frame(width: 36, height: 36)
                    .overlay(
                        Image(systemName: entry.tag == .lan ? "wifi" : (entry.tag == .tailscale ? "globe" : "server.rack"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(tagColor(for: entry.tag))
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.host)
                        .font(.body.monospaced())
                        .foregroundStyle(YueYaoTheme.textPrimary)
                        .lineLimit(1)
                    Text("端口 \(entry.port)")
                        .font(.caption2)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                }

                Spacer()

                Text(entry.tag.rawValue)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tagColor(for: entry.tag))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(tagColor(for: entry.tag).opacity(0.16), in: Capsule())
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func tagColor(for tag: ConnectionHistoryEntry.HostTag) -> Color {
        switch tag {
        case .lan:
            return YueYaoTheme.warmGlow
        case .tailscale:
            return Color(red: 0.56, green: 0.76, blue: 1.0)
        case .host:
            return YueYaoTheme.textSecondary
        }
    }

    private func bindAuthHistoryCallback() {
        connection.onAuthenticated = { [historyStore] connectedHost, connectedPort in
            historyStore.record(host: connectedHost, port: connectedPort)
        }
    }

    private func startSession() {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = parsedPort ?? RemoteProtocol.defaultPort
        let initialQuality = qualityPref.resolved(forHost: cleanHost)
        let initialAudio = audioPref.resolved(forHost: cleanHost)

        ConnectionPreferences.save(host: cleanHost, port: port)
        ConnectionPreferences.saveQualityPreference(qualityPref)
        ConnectionPreferences.saveAudioPreference(audioPref)
        KeychainHelper.saveToken(cleanToken)
        bindAuthHistoryCallback()

        showingRemote = true
        connection.connect(
            host: cleanHost,
            port: port,
            token: cleanToken,
            initialQuality: initialQuality,
            initialAudio: initialAudio
        )
    }
}
