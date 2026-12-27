<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Remote15 Icon">
</p>

<h1 align="center">Remote15</h1>

<p align="center">
  用 iPhone 低延迟远程控制已 root 的安卓手机（借鉴 scrcpy 守护进程思路）
</p>

---

## 简介

**Remote15** 是一套面向自用场景的轻量级远程控屏方案：在已 root 的安卓手机（首发验证机型：小米 15 / Android 17）上运行 `app_process` 守护进程完成系统级抓屏、MediaCodec 硬件编码与输入注入，在 iPhone 端通过 SwiftUI + `AVSampleBufferDisplayLayer` 硬解渲染，并经由 **局域网直连** 或 **Tailscale** 私有网络单端口复用传输。

与依赖电脑运行 ADB 转发的传统投屏不同，Remote15 将服务端常驻在安卓本机，iPhone 无需实现 ADB 协议即可直接控制手机。

## 核心特性

- **零依赖安卓守护端（~16 KB dex jar）**：`app_process` + `shell` 身份调用系统虚拟显示镜像主屏，`MediaCodec` 低延迟 H.264 硬件编码（720 宽等比 `720×1602`，60 fps 上限，6 Mbps 码率上限，2s 关键帧 + 按需关键帧）。
- **原生 iOS 客户端（SwiftUI, iOS 16+）**：
  - `NWConnection` 低延迟 TCP（`TCP_NODELAY`）与 `AVSampleBufferDisplayLayer` 硬解渲染（黑边等比自适应）。
  - 全屏多点结构触摸映射（UIKit 触摸层按等比黑边精确换算至安卓物理像素，自然支持点按、滑动、长按）。
  - 底部可折叠半透明悬浮工具栏：返回（`BACK`）、主页（`HOME`）、多任务（`RECENTS`）、请求关键帧、断开连接。
  - **连接历史记录**：成功鉴权后自动保存主机与端口（最多 10 条，按最近优先去重），自动按网段打标（`局域网` / `Tailscale` / `主机`），支持点选回填、左滑删除与一键清空；配对 token 仅存于 iOS Keychain，绝不出现在历史列表中。
  - **断线保护**：每 2s 心跳 `ping/pong`（6s 超时），断线时保留最后一帧并按指数退避自动重连。
- **内置安全边界**：单端口 `28183` + `HMAC-SHA256` Challenge-Response 鉴权；锁屏状态（`isKeyguardLocked`）拒绝一切触摸/按键注入，绝不绕过锁屏。

## 系统架构

```mermaid
flowchart TB
    subgraph Android["安卓手机（root / shell app_process 守护）"]
        CAP["DisplayManager.createVirtualDisplay\n系统级主屏镜像"]
        ENC["MediaCodec H.264 硬编\n720x1602 / 60fps / 低延迟"]
        INJ["InputManagerGlobal.injectInputEvent\n触摸与按键注入（锁屏拒绝）"]
        SRV["Remote15Daemon\nTCP :28183 / HMAC-SHA256 / 协议 v1"]
        CAP --> ENC --> SRV
        SRV --> INJ
    end

    NET["局域网 (192.168.x.x) 或 Tailscale (100.x.x.x)"]

    subgraph iOS["iPhone（Remote15 SwiftUI App）"]
        CONN["ConnectionManager\nNWConnection / CryptoKit HMAC / 心跳重连"]
        DEC["VideoDecoder\nAnnex-B -> AVCC / AVSampleBufferDisplayLayer"]
        TOUCH["TouchCaptureView + 悬浮工具栏\n等比黑边坐标映射 / 导航按键"]
        HIST["UserDefaults（历史主机）+ Keychain（Token）"]
        CONN --> DEC
        TOUCH --> CONN
        HIST -.-> CONN
    end

    SRV <-->|"单 TCP 连接多路复用（视频 / 控制 / 心跳）"| NET <--> CONN
```

## 实测性能

以下数据均在真机 **小米 15（`24129PN74C`，Android 17，物理屏幕 `1200×2670` @ 120 Hz）** 上通过 `tools/test_client.py` 局域网实测取得（详见 [docs/PHASE0.md](docs/PHASE0.md) 与 [docs/PHASE1.md](docs/PHASE1.md)）：

| 指标 | 实测结果 | 说明 |
|---|---|---|
| 编码分辨率与格式 | `720×1602` H.264 (Annex-B) | SPS 19B (NAL 7) + PPS 5B (NAL 8) |
| 稳态帧率（6s 窗口） | **58.4 – 59.4 fps** | 351–357 帧 / 6.01s，稳定限帧 ~60 fps |
| 稳态码率（静态/轻交互） | **1.34 – 1.53 Mbps** | 远低于 6 Mbps 上限 |
| 动态页面切换码率 | **4.27 – 4.57 Mbps** | 系统设置跳转动画期间 ~45 fps |
| 局域网 `ping/pong` RTT | **~10.5 ms**（动态 4.8–6.1 ms） | `3/3` 心跳正常 |
| 触摸与按键注入 | ✅ 通过 | 协议点击「我的设备」切换至 `SubSettings`，协议 `BACK` 返回 `MiuiSettings` |

## 快速开始

### 1. 构建与启动安卓守护端

前置工具（Windows 示例）：JDK 17、Android SDK（含 `platforms/android-36` 与 `build-tools/36.0.0/d8`）、Python 3、ADB。

```powershell
# 1) 编译并打包 dex jar（产物位于 android-server/daemon/build/remote15-daemon.jar，已 gitignore）
python android-server\daemon\build.py

# 2) 生成本地随机配对 token（.local-token 已加入 .gitignore，绝不提交）
python -c "import secrets; open('.local-token', 'w', encoding='utf-8', newline='\n').write(secrets.token_hex(16) + '\n')"

# 3) 推送 jar 与 token 到手机（替换 <phone-ip> 为手机局域网 IP，如 192.168.x.x）
adb connect <phone-ip>:5555
adb -s <phone-ip>:5555 push android-server\daemon\build\remote15-daemon.jar /data/local/tmp/remote15-daemon.jar
adb -s <phone-ip>:5555 push .local-token /data/local/tmp/remote15-token
adb -s <phone-ip>:5555 shell "chmod 600 /data/local/tmp/remote15-token"

# 4) 手动后台启动守护进程（监听 TCP 28183）
adb -s <phone-ip>:5555 shell 'nohup app_process -Djava.class.path=/data/local/tmp/remote15-daemon.jar / com.dandan.remote15.daemon.Remote15Daemon /data/local/tmp/remote15-token 28183 >/data/local/tmp/remote15.log 2>&1 </dev/null & echo $! > /data/local/tmp/remote15.pid'
```

可选：使用 Python 测试客户端验证链路（仅标准库）：

```powershell
python tools\test_client.py --host 192.168.x.x --port 28183 --token-file .local-token --seconds 6 --request-keyframe
```

停止守护进程：

```powershell
adb -s <phone-ip>:5555 shell 'kill $(cat /data/local/tmp/remote15.pid) 2>/dev/null; rm -f /data/local/tmp/remote15.pid'
```

### 2. 获取并自签安装 iOS 客户端（未签名 IPA）

1. 在 GitHub 仓库 **Actions → `build-ios-unsigned`** 页面点击 **Run workflow**（或通过 CLI 执行 `gh workflow run build-ios.yml --ref main`；工作流仅支持手动 `workflow_dispatch` 触发）。
2. 构建完成后下载 artifact **`Remote15-unsigned-ipa`** 并解压得到 **`Remote15.ipa`**。
3. 使用以下任一方式自签安装到 iPhone：
   - **AltStore / SideStore**：将 `Remote15.ipa` 传至 iPhone，在 App 内点 `+` 导入并签名安装。
   - **Sideloadly / 个人证书工具**：电脑端导入 `Remote15.ipa` 签名后安装。
4. 首次运行前在 iPhone **设置 → 通用 → VPN 与设备管理** 中信任开发者证书。

### 3. 连接手机（局域网 vs Tailscale）

打开 iPhone 上的 **Remote15**：
- **局域网直连**：主机 IP 填入安卓手机的局域网地址（如 `192.168.x.x`，自动标记为 `局域网`），端口保持 `28183`。
- **Tailscale 远程**：确认双方均在线后，主机 IP 填入安卓手机的 Tailscale 地址（如 `100.x.x.x`，自动标记为 `Tailscale`），端口保持 `28183`。
- **配对 token**：粘贴 `.local-token`（与手机 `/data/local/tmp/remote15-token` 一致）中的字符串，点击 **连接并开始遥控**，并在首次弹出时允许 iOS **本地网络** 权限。

连接成功后主机与端口会自动记录到下方「历史连接」，下次一键回填即可在局域网与 Tailscale 地址间快速切换。

## 协议与安全

- **单端口多路复用**：所有消息统一走 TCP `28183`（避开 scrcpy 默认的 `27183`，可并存调试），帧头 `magic('R1') + version(1) + type(1B) + length(4B BE)`，完整定义见 [protocol/PROTOCOL.md](protocol/PROTOCOL.md)。
- **双向鉴权流程**：服务端下发 32 字节随机 `challenge` → 客户端计算 `HMAC-SHA256(token, challenge)` 应答 → 服务端常量时间校验，失败立即断开。
- **仅限私有网络**：服务只用于局域网或 Tailscale 加密隧道，**严禁做路由器端口转发或暴露至公网**。
- **Token 管理与轮换**：
  - Token 从文件读取，绝不硬编码进代码或提交至仓库（`.gitignore` 已屏蔽 `.local-token` 与 `token.txt`）。
  - 手机端 token 文件权限保持 `chmod 600`；iOS 端持久化至 Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）。
  - 轮换步骤：在手机端生成新随机 token 写入 `/data/local/tmp/remote15-token`（`chmod 600`）→ 重启守护进程 → 同步更新 PC `.local-token` 与 iPhone App 内的配对 token。

## 仓库结构

```text
Remote15/
├── android-server/
│   ├── daemon/                 # Phase 1 M1 app_process 守护端（Java + build.py）
│   ├── app/                    # Android 配置 App 骨架（Phase 2）
│   └── magisk-module/          # KernelSU/Magisk 模块骨架（Phase 2，未部署）
├── ios-client/
│   ├── project.yml             # XcodeGen 工程配置（iOS 16+）
│   └── Remote15/               # SwiftUI 客户端源码与 Assets.xcassets（含 AppIcon）
├── protocol/
│   └── PROTOCOL.md             # Remote15 协议 v1 规范
├── tools/
│   ├── test_client.py          # Python 标准库联调测试客户端（流统计 + 触摸/按键注入）
│   └── mock_server.py          # 无手机握手联调 mock
├── docs/
│   ├── icon.png                # 应用图标（1024x1024）
│   ├── ARCHITECTURE.md         # 架构速览
│   ├── 技术方案.md              # 完整技术方案
│   ├── PHASE0.md               # Phase 0 真机可行性验证报告
│   └── PHASE1.md               # Phase 1 M1/M2 实现与实测记录
└── .github/workflows/
    └── build-ios.yml           # 手动触发（workflow_dispatch）构建未签名 IPA
```

## 路线图

- **Phase 2（体验与安全完善）**
  - 真多点触控手势调优（缩放/双指操作）
  - iOS 键盘文本整段上屏（`0x22 text`）与双向剪贴板同步（`0x23 clipboard`）
  - 动态画质/码率切换（`0x33 set-quality`）与会话中横竖屏旋转自动重建编码器
  - KernelSU / Magisk 开机自启守护模块与防火墙规则整合
  - 局域网链路自签 TLS + 证书指纹固定
- **Phase 3（可选增强）**
  - 音频转发、H.265 编码支持、Metal 渲染后端

## 已知限制

- **不绕过锁屏**：当安卓设备处于锁屏状态时，守护进程拒绝一切触摸和按键注入，需人工解锁后恢复控制。
- **守护进程当前需手动启动**：Phase 1 未部署开机自启模块，手机重启后需重新通过 `adb shell` 启动守护进程。
- **未签名 IPA 自签续签**：未上架 App Store，免费个人 Apple ID 自签证书需按 Apple 规则每 7 天续签（SideStore/AltStore 可自动刷新）。
- **单客户端互斥**：同一时间仅允许一个遥控客户端在线，新连接会被直接拒绝，避免操作冲突。

## 致谢与灵感

本项目安卓端系统级抓屏、MediaCodec 零拷贝硬编与 `InputManager` 注入架构深受 [Genymobile/scrcpy](https://github.com/Genymobile/scrcpy) 启发。
