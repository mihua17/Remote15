import SwiftUI

/// 设备列表 + 连接入口（骨架）。Phase 1 接 ConnectionManager 进遥控页。
struct ContentView: View {
    @State private var host = ""   // 小米 15 局域网/Tailscale 地址，配对后存 Keychain/设置，不硬编码
    @State private var token = ""
    var body: some View {
        NavigationStack {
            Form {
                Section("小米 15") {
                    TextField("地址（局域网或 Tailscale）", text: $host)
                        .autocapitalization(.none).keyboardType(.numbersAndPunctuation)
                    SecureField("配对 token", text: $token)
                }
                Section {
                    Button("连接") { /* TODO(Phase1): ConnectionManager.connect(host:token:) */ }
                }
                Section("说明") {
                    Text("手机锁定时只显示锁定状态，解锁后自动恢复画面。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Remote15")
        }
    }
}
