import SwiftUI

/// Connection entry screen with persisted host/port (UserDefaults) and pairing token (Keychain).
struct ContentView: View {
    @StateObject private var connection = ConnectionManager()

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

                Section("说明") {
                    Text("主机与端口保存在本地设置，配对 token 保存在 iOS Keychain。手机锁定时仅显示锁定状态，解锁后自动恢复控制。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Remote15")
            .fullScreenCover(isPresented: $showingRemote) {
                RemoteControlView(connection: connection) {
                    showingRemote = false
                }
            }
        }
    }

    private func startSession() {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = parsedPort ?? RemoteProtocol.defaultPort

        ConnectionPreferences.save(host: cleanHost, port: port)
        KeychainHelper.saveToken(cleanToken)

        showingRemote = true
        connection.connect(host: cleanHost, port: port, token: cleanToken)
    }
}
