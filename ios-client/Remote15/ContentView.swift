import SwiftUI

/// Connection entry screen with persisted host/port, host history, quality picker, and Keychain token.
struct ContentView: View {
    @StateObject private var connection = ConnectionManager()
    @StateObject private var historyStore = ConnectionHistoryStore()

    @State private var host: String = ConnectionPreferences.loadHost()
    @State private var portText: String = ConnectionPreferences.loadPort()
    @State private var qualityPref: RemoteProtocol.QualityPreference = ConnectionPreferences.loadQualityPreference()
    @State private var token: String = KeychainHelper.loadToken()
    @State private var showToken = false
    @State private var showingRemote = false

    private var parsedPort: UInt16? {
        UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var resolvedQuality: RemoteProtocol.VideoQuality {
        qualityPref.resolved(forHost: host)
    }

    private var canConnect: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (parsedPort ?? 0) > 0
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("连接配置（小米 15）") {
                    TextField("主机 IP（局域网或 Tailscale）", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.numbersAndPunctuation)

                    HStack {
                        Text("端口")
                        Spacer()
                        TextField("28183", text: $portText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                            .frame(maxWidth: 120)
                    }

                    HStack {
                        if showToken {
                            TextField("配对 token", text: $token)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .font(.footnote.monospaced())
                        } else {
                            SecureField("配对 token", text: $token)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                        }
                        Button {
                            showToken.toggle()
                        } label: {
                            Image(systemName: showToken ? "eye.slash" : "eye")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section {
                    Picker("画质", selection: $qualityPref) {
                        ForEach(RemoteProtocol.QualityPreference.allCases) { pref in
                            Text(pref.title).tag(pref)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: qualityPref) { newValue in
                        ConnectionPreferences.saveQualityPreference(newValue)
                    }

                    Text(qualityHintText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("默认画质")
                }

                Section {
                    Button {
                        startSession()
                    } label: {
                        HStack {
                            Spacer()
                            Label("连接并开始遥控", systemImage: "iphone.radiowaves.left.and.right")
                                .font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(!canConnect)
                }

                if let err = connection.lastError, !err.isEmpty {
                    Section("上次状态") {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }

                if !historyStore.entries.isEmpty {
                    Section {
                        ForEach(historyStore.entries) { entry in
                            Button {
                                host = entry.host
                                portText = String(entry.port)
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.host)
                                            .font(.body.monospaced())
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("端口 \(entry.port)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(entry.tag.rawValue)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(tagColor(for: entry.tag))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(tagColor(for: entry.tag).opacity(0.14), in: Capsule())
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .onDelete { offsets in
                            historyStore.delete(at: offsets)
                        }
                    } header: {
                        HStack {
                            Text("历史连接")
                            Spacer()
                            Button("清空", role: .destructive) {
                                historyStore.clearAll()
                            }
                            .font(.caption)
                            .textCase(nil)
                        }
                    }
                }

                Section("说明") {
                    Text("主机、历史记录与画质偏好保存在本地设置，配对 token 仅保存在 iOS Keychain。手机锁定时仅显示锁定状态，解锁后自动恢复控制。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("月遥")
            .onAppear {
                qualityPref = ConnectionPreferences.loadQualityPreference()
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
                    onClose: {
                        showingRemote = false
                    }
                )
            }
        }
    }

    private var qualityHintText: String {
        if qualityPref == .auto {
            return "自动策略：局域网默认原画，Tailscale / 远程默认 720p（当前将使用 \(resolvedQuality.detailLabel)）"
        }
        return "已手动指定：\(resolvedQuality.detailLabel)（手动选择优先于自动策略）"
    }

    private func tagColor(for tag: ConnectionHistoryEntry.HostTag) -> Color {
        switch tag {
        case .lan:
            return .blue
        case .tailscale:
            return .purple
        case .host:
            return .secondary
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

        ConnectionPreferences.save(host: cleanHost, port: port)
        ConnectionPreferences.saveQualityPreference(qualityPref)
        KeychainHelper.saveToken(cleanToken)
        bindAuthHistoryCallback()

        showingRemote = true
        connection.connect(host: cleanHost, port: port, token: cleanToken, initialQuality: initialQuality)
    }
}
