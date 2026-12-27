# Remote15（代号）

iPhone 远程控制已 root 的小米 15。路线：安卓端 root 守护服务（借鉴 scrcpy server 思路）
抓屏 + MediaCodec 硬编，iPhone 端 SwiftUI + VideoToolbox 硬解，局域网 / Tailscale 直连。

- 技术方案：`../技术方案.md`（仓库内副本见 docs/ARCHITECTURE.md）
- 协议定义：`protocol/PROTOCOL.md`（双端常量必须与此一致）
- 安卓端：`android-server/`（Kotlin，KernelSU 模块部署）
- iOS 端：`ios-client/`（SwiftUI，XcodeGen + GitHub Actions 未签名 IPA）
- 联调工具：`tools/mock_server.py`（无手机时先测 iOS 握手/协议解析）

状态：骨架阶段。Phase 0 先实测抓屏接口、输入注入、伪熄屏抓屏三件事，再写 Phase 1 MVP。
