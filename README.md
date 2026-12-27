<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="月遥 YueYao Icon">
</p>

<h1 align="center">月遥 YueYao</h1>

<p align="center">
  用 iPhone 低延迟远程控制已 root 的安卓手机（原名 Remote15，借鉴 scrcpy 守护进程思路）
</p>

---

## 简介

**月遥（YueYao）** 是一套面向自用场景的轻量级远程控屏方案：在已 root 的安卓手机（首发验证机型：小米 15 / Android 17）上运行 `app_process` 守护进程完成系统级抓屏、MediaCodec H.264 硬件编码、系统音频 AAC-LC 采集编码与输入注入，在 iPhone 端通过 SwiftUI + `AVSampleBufferDisplayLayer` + `AVAudioEngine` 硬解音画同步渲染，并经由 **局域网直连** 或 **Tailscale** 私有网络单端口复用传输。

与依赖电脑运行 ADB 转发的传统投屏不同，月遥将服务端常驻在安卓本机，iPhone 无需实现 ADB 协议即可直接控制手机。

## 核心特性

- **零依赖安卓守护端（~25 KB dex jar）**：
  - `app_process` 调用系统虚拟显示镜像主屏，`MediaCodec` 低延迟 H.264 硬件编码，支持连接中动态切换 **原画 (`1200×2670` / 14 Mbps)**、**720p (`720×1602` / 6 Mbps)**、**480p (`480×1068` / 2.5 Mbps)** 三档画质并即时重发 `video-config` 与关键帧。
  - **系统音频流（`0x12`/`0x13`/`0x36`/`0x37`）**：借鉴 scrcpy `REMOTE_SUBMIX` 方案，48 kHz 立体声 PCM16 → `MediaCodec` AAC-LC ~128 kbps 编码回传；任一异常自动记录并优雅降级为纯视频模式，绝不崩溃。
- **原生 iOS 客户端「月遥」（SwiftUI, iOS 16+）**：
  - 深蓝夜色 + 暖橙光晕 + 弯月主题，支持竖屏与横屏自适应布局及触觉反馈（Haptics）。
  - `NWConnection` 低延迟 TCP（`TCP_NODELAY`）、`AVSampleBufferDisplayLayer` 硬解渲染与 `AVAudioEngine` + `AVAudioConverter` 低延迟 AAC 播放（小抖动缓冲 + 粗粒度时间戳音画同步，音量跟随系统）。
  - **智能默认策略 + 手动偏好记忆**：局域网（`192.168.`/`10.`/`172.16-31.`）默认 **原画 + 开启音频**；非局域网（如 Tailscale `100.x`）默认 **720p + 静音**；手动切换画质或音频后自动持久化至 `UserDefaults`（手动覆盖优先）。
  - **卡片式连接历史**：成功鉴权后自动保存主机与端口（最多 10 条，最近优先去重），自动标注 `局域网` / `Tailscale` / `主机`，支持点选回填、左滑删除与一键清空；配对 token 仅存 iOS Keychain。
  - **磨砂玻璃悬浮工具栏 + 统一控制面板**：单手一键切换画质、系统音频、手机伪熄屏（`0x34`/`0x35`）、左上角性能统计浮层（默认开启）与刷新关键帧。
  - **断线保护**：每 2s 心跳 `ping/pong`（6s 超时），断线时保留最后一帧并按指数退避自动重连。
- **KernelSU / Magisk 开机自启模块**：带 3 秒自愈 watchdog 循环的 `service.sh` 模块包，不改动任何防火墙规则。
- **内置安全边界**：单端口 `28183` + `HMAC-SHA256` Challenge-Response 鉴权；锁屏状态（`isKeyguardLocked`）拒绝一切触摸/按键注入，绝不绕过锁屏。

## 系统架构

```mermaid
flowchart TB
    subgraph Android["安卓手机（KernelSU root / shell app_process 守护）"]
        CAP["DisplayManager.createVirtualDisplay\n系统级主屏镜像"]
        ENC["MediaCodec H.264 硬编\n原画 1200p / 720p / 480p 动态重建"]
        AUD["AudioRecord (REMOTE_SUBMIX)\n48kHz Stereo -> AAC-LC 128kbps"]
        INJ["InputManagerGlobal.injectInputEvent\n触摸与按键注入（锁屏拒绝）"]
        BL["PseudoScreenOff\nsysfs 背光 0 / framework 降级 + 断线自动恢复"]
        SRV["Remote15Daemon\nTCP :28183 / HMAC-SHA256 / 协议 v1"]
        CAP --> ENC --> SRV
        AUD --> SRV
        SRV --> INJ
        SRV --> BL
    end

    NET["局域网 (192.168.x.x) 或 Tailscale (100.x.x.x)"]

    subgraph iOS["iPhone（月遥 YueYao SwiftUI App）"]
        CONN["ConnectionManager\nNWConnection / CryptoKit HMAC / 心跳重连 / 1s 统计"]
        DEC["VideoDecoder\nAnnex-B -> AVCC / AVSampleBufferDisplayLayer"]
        PLAY["AudioPlayer\nAVAudioConverter AAC -> AVAudioEngine"]
        UI["TouchCaptureView + 磨砂胶囊工具栏 + 统一控制面板"]
        HIST["UserDefaults（历史/画质/音频偏好）+ Keychain（Token）"]
        CONN --> DEC
        CONN --> PLAY
        UI --> CONN
        HIST -.-> CONN
    end

    SRV <-->|"单 TCP 连接多路复用（视频 / 音频 / 控制 / 心跳）"| NET <--> CONN
```

## 实测性能

以下数据均在真机 **小米 15（`24129PN74C`，Android 17，物理屏幕 `1200×2670` @ 120 Hz）** 上通过 `tools/test_client.py` 局域网实测取得（详见 [docs/PHASE0.md](docs/PHASE0.md) 与 [docs/PHASE1.md](docs/PHASE1.md)）：

- **原画档（`1200×2670`，14 Mbps 上限）**：`59.26 fps` / `4.66 Mbps`（`239` 帧 / `4.03s`）
- **720p 档（`720×1602`，6 Mbps 上限）**：`58.98 – 59.44 fps` / `1.17 – 1.53 Mbps` 稳态（动态页面切换 `4.27 – 4.57 Mbps`）
- **480p 档（`480×1068`，2.5 Mbps 上限）**：`60.48 fps` / `0.74 Mbps`（`245` 帧 / `4.05s`）
- **系统音频流（`48 kHz` 立体声 AAC-LC）**：`277` 帧 / `5.90s`（`46.92 pkt/s`，`128.12 kbps`，`asc=2B`），与视频 `59.21 fps` 同步推送无掉帧
- **局域网 `ping/pong` RTT**：稳态 `3.4 – 10.5 ms`
- **伪熄屏短测（3s 并立即恢复）**：熄屏窗口内持续出帧 `175` 帧（~`58 fps`），恢复后亮度自动还原
- **输入注入实测**：协议 `0x20 touch` 与 `0x21 key` 均通过 `dumpsys window` 焦点变化验证

## 快速开始

### 1. 构建与部署安卓守护端

前置工具（Windows 示例）：JDK 17、Android SDK（含 `platforms/android-36` 与 `build-tools/36.0.0/d8`）、Python 3、ADB。

```powershell
# 1) 编译并打包 dex jar（产物位于 android-server/daemon/build/remote15-daemon.jar，已 gitignore）
python android-server\daemon\build.py

# 2) （可选）打包 KernelSU / Magisk 开机自启模块 zip
python android-server\magisk-module\pack_module.py

# 3) 生成本地随机配对 token（.local-token 已加入 .gitignore，绝不提交）
python -c "import secrets; open('.local-token', 'w', encoding='utf-8', newline='\n').write(secrets.token_hex(8))"

# 4) 推送 jar 与 token 到手机（替换 <phone-ip> 为手机局域网 IP，如 192.168.x.x）
adb connect <phone-ip>:5555
adb -s <phone-ip>:5555 push android-server\daemon\build\remote15-daemon.jar /data/local/tmp/remote15-daemon.jar
adb -s <phone-ip>:5555 push .local-token /data/local/tmp/remote15-token
adb -s <phone-ip>:5555 shell "chmod 600 /data/local/tmp/remote15-token"

# 5) 手动后台启动守护进程（监听 TCP 28183）
adb -s <phone-ip>:5555 shell 'nohup app_process -Djava.class.path=/data/local/tmp/remote15-daemon.jar / com.dandan.remote15.daemon.Remote15Daemon /data/local/tmp/remote15-token 28183 >/data/local/tmp/remote15.log 2>&1 </dev/null & echo $! > /data/local/tmp/remote15.pid'
```

**KernelSU 开机自启安装（可选，推荐）**：将 `android-server\magisk-module\build\remote15-ksu-module.zip` 推送至手机 `/sdcard/Download/`，在 **KernelSU 管理器 → 模块 → 从本地安装** 刷入，下次自然重启后 `service.sh` 将以 `root` 身份自动拉起守护进程（同时启用真 `sysfs` 背光 0 伪熄屏与 watchdog 自愈）。

**联调验证（Python 标准库）**：

```powershell
# 6s 音视频联调 + 心跳
python tools\test_client.py --host 192.168.x.x --port 28183 --token-file .local-token --seconds 6 --audio --request-keyframe

# 三档画质动态切换实测
python tools\test_client.py --host 192.168.x.x --port 28183 --token-file .local-token --quality-sequence native,720p,480p --tier-seconds 4
```

停止手动守护进程：

```powershell
adb -s <phone-ip>:5555 shell 'kill $(cat /data/local/tmp/remote15.pid) 2>/dev/null; rm -f /data/local/tmp/remote15.pid'
```

### 2. 获取并自签安装 iOS 客户端「月遥」（未签名 IPA）

1. 在 GitHub 仓库 [mihua17/YueYao Actions → `build-ios-unsigned`](https://github.com/mihua17/YueYao/actions/workflows/build-ios.yml) 页面点击 **Run workflow**（或执行 `gh workflow run build-ios.yml --ref main`；工作流仅支持手动 `workflow_dispatch` 触发）。
2. 构建完成后下载 artifact **`YueYao-unsigned-ipa`** 并解压得到 **`YueYao.ipa`**。
3. 使用 **AltStore** / **SideStore** / **Sideloadly** 自签安装到 iPhone，并在 **设置 → 通用 → VPN 与设备管理** 中信任开发者证书。

### 3. 连接手机（局域网 vs Tailscale）

打开 iPhone 上的 **月遥**：
- **局域网直连**：主机 IP 填入安卓手机的局域网地址（如 `192.168.x.x`，自动标记为 `局域网`，默认 **原画 + 开启音频**），端口保持 `28183`。
- **Tailscale 远程**：确认双方均在线后，主机 IP 填入安卓手机的 Tailscale 地址（如 `100.x.x.x`，自动标记为 `Tailscale`，默认 **720p + 静音**），端口保持 `28183`。
- **配对 token**：粘贴 `.local-token`（与手机 `/data/local/tmp/remote15-token` 一致）中的字符串，点击 **连接并开始遥控**，并在首次弹出时允许 iOS **本地网络** 权限。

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
YueYao/
├── android-server/
│   ├── daemon/                 # app_process 守护端（H.264 + AAC-LC + 画质切换 + 伪熄屏）
│   ├── magisk-module/          # KernelSU/Magisk 开机自启 + watchdog 模块与打包脚本
│   └── app/                    # Android 配置 App 骨架
├── ios-client/
│   ├── project.yml             # XcodeGen 工程配置（iOS 16+，应用名「月遥」）
│   └── Remote15/               # SwiftUI 客户端源码、音视频管线、主题与 AppIcon
├── protocol/
│   └── PROTOCOL.md             # 协议 v1 规范（视频/音频/触摸/按键/画质/伪熄屏）
├── tools/
│   ├── test_client.py          # Python 标准库联调测试客户端
│   └── mock_server.py          # 无手机握手联调 mock
├── docs/
│   ├── icon.png                # 应用图标（1024x1024）
│   ├── ARCHITECTURE.md         # 架构速览
│   ├── 技术方案.md              # 完整技术方案
│   ├── PHASE0.md               # Phase 0 真机可行性验证报告
│   └── PHASE1.md               # Phase 1 实测与里程碑记录
└── .github/workflows/
    └── build-ios.yml           # 手动触发（workflow_dispatch）构建未签名 YueYao.ipa
```

## 路线图

- **Phase 2（体验与安全完善）**
  - 真多点触控手势调优（缩放/双指操作）
  - iOS 键盘文本整段上屏（`0x22 text`）与双向剪贴板同步（`0x23 clipboard`）
  - 会话中横竖屏旋转自动重发 `device-info` / `video-config` 并重建编码器
  - 局域网链路自签 TLS + 证书指纹固定
- **Phase 3（可选增强）**
  - H.265 编码支持、Metal 渲染后端

## 已知限制

- **不绕过锁屏**：当安卓设备处于锁屏状态时，守护进程拒绝一切触摸和按键注入，需人工解锁后恢复控制。
- **系统音频不采集通话语音**：`REMOTE_SUBMIX` 捕获媒体播放音频，不介入 `USAGE_VOICE_COMMUNICATION` 通话通道。
- **真 `sysfs` 背光 0 需 root 守护**：在 `adb shell` (`uid=2000`) 下伪熄屏走 `cmd display set-brightness 0` 降级路径；刷入 KernelSU 自启模块后守护以 `root` 运行，自动启用 `/sys/class/backlight/panel0-backlight/brightness` 写 0。
- **未签名 IPA 自签续签**：未上架 App Store，免费个人 Apple ID 自签证书需按 Apple 规则每 7 天续签（SideStore/AltStore 可自动刷新）。
- **单客户端互斥**：同一时间仅允许一个遥控客户端在线，新连接会被直接拒绝，避免操作冲突。

## 致谢与灵感

本项目安卓端系统级抓屏、MediaCodec 零拷贝硬编、`REMOTE_SUBMIX` 音频采集与 `InputManager` 注入架构深受 [Genymobile/scrcpy](https://github.com/Genymobile/scrcpy) 启发。
