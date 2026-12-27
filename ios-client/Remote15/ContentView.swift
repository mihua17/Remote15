import SwiftUI

/// Connection entry screen with persisted host/port (UserDefaults), host history, and pairing token (Keychain).
struct ContentView: View {
    @StateObject private var connection = ConnectionManager()
    @StateObject private var historyStore = ConnectionHistoryStore()

    @State private var host: String = ConnectionPreferences.loadHost()
    @State private var portText: String = ConnectionPreferences.loadPort()
    @State private var token: String = KeychainHelper.loadToken()
    @State private var showToken = false
    @State private var showingRemote = false

    private var parsedPort: UInt16? {
        UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines))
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
                    Text("主机与历史记录保存在本地设置，配对 token 仅保存在 iOS Keychain。手机锁定时仅显示锁定状态，解锁后自动恢复控制。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Remote15")
            .onAppear {
                bindAuthHistoryCallback()
            }
            .fullScreenCover(isPresented: $showingRemote) {
                RemoteControlView(connection: connection) {
                    showingRemote = false
                }
            }
        }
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

        ConnectionPreferences.save(host: cleanHost, port: port)
        KeychainHelper.saveToken(cleanToken)
        bindAuthHistoryCallback()

        showingRemote = true
        connection.connect(host: cleanHost, port: port, token: cleanToken)
    }
}
