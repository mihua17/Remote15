# Remote15 Phase 1 — Milestone M1 (Android Daemon + Test Client)

日期：2026-12-27
目标设备：Xiaomi 15 (`24129PN74C`), Android 17 (API 37), 物理显示 `1200×2670` (520 dpi, 120 Hz)
编码规格：`720×1602`, H.264 (Annex-B), 60 fps 上限, 6 Mbps 目标码率, 2s 关键帧间隔 + 按需关键帧, 低延迟模式

## 1. 工具链（全部位于 `D:`，未改动系统 PATH）

| 组件 | 版本 | 路径 |
|---|---|---|
| JDK | OpenJDK 17.0.20.1 (Temurin-17.0.20.1+1) | `D:\android-toolchain\jdk-17` |
| Android SDK | platforms `android-36`, `android-37.2`; build-tools `35.0.0`, `36.0.0` | `D:\android-toolchain\android-sdk` |
| Dex 打包器 (`d8`) | build-tools `36.0.0` | `D:\android-toolchain\android-sdk\build-tools\36.0.0\d8.bat` |
| Python | 3.15.2 (仅标准库) | `C:\Users\wyx16\AppData\Local\Python\bin\python.exe` |
| ADB | scrcpy 3.3.3 附带 `adb.exe` | `D:\scrcpy-win64-v3.3.3\adb.exe` |

说明：上述 JDK 与 Android SDK 已预装于 `D:\android-toolchain`，M1 阶段未安装额外系统组件，也未改动系统 PATH。

## 2. 守护进程实现与构建

源码位置：`android-server/daemon/`
- `src/com/dandan/remote15/daemon/Remote15Daemon.java`：入口、TCP 28183 监听、单客户端互斥、HMAC-SHA256 鉴权、心跳与控制分发。
- `src/com/dandan/remote15/daemon/Protocol.java`：协议 v1 帧封装与解析（严格对应 `protocol/PROTOCOL.md`）。
- `src/com/dandan/remote15/daemon/DeviceState.java`：`DisplayManagerGlobal.getDisplayInfo(0)` 与 `IWindowManager.isKeyguardLocked()` 反射查询。
- `src/com/dandan/remote15/daemon/ScreenEncoder.java`：`DisplayManager.createVirtualDisplay(String, int, int, int, Surface)` 镜像主屏至 `MediaCodec` H.264 编码 Surface，解析原始 SPS/PPS（去 Annex-B 起始码，Base64 写入 `video-config`，便于 iOS `VideoToolbox` 直接建 `CMVideoFormatDescription`），输出 Annex-B 帧。
- `src/com/dandan/remote15/daemon/InputInjector.java`：`InputManagerGlobal.getInstance().injectInputEvent` 反射注入触摸（含多点指针状态表）与按键；锁屏时拒绝注入；断线时自动发送 `ACTION_CANCEL` 清理悬空触点。
- `build.py`：`javac` (`-source 11 -target 11`) + `d8` (`--min-api 29`) 构建 dex jar。

### 构建命令（Windows）

```powershell
cd D:\Date\Desktop\Remote15
python android-server\daemon\build.py
```

输出产物：`android-server\daemon\build\remote15-daemon.jar`（已由 `.gitignore` 的 `build/` 忽略，不入库）。

## 3. Token 位置与部署 / 启停命令

### Token 位置（绝不提交至仓库）
- PC 本地随机生成：`D:\Date\Desktop\Remote15\.local-token`（已在 `.gitignore` 中排除）
- 手机端副本：`/data/local/tmp/remote15-token`（权限 `600`，仅 `shell` 可读）

### 推送到手机

```powershell
$adb = 'D:\scrcpy-win64-v3.3.3\adb.exe'
$dev = '<phone-ip>:5555'
& $adb -s $dev push android-server\daemon\build\remote15-daemon.jar /data/local/tmp/remote15-daemon.jar
& $adb -s $dev push .local-token /data/local/tmp/remote15-token
& $adb -s $dev shell "chmod 600 /data/local/tmp/remote15-token"
```

### 手动后台启动（shell 身份 `app_process`）

```powershell
& $adb -s $dev shell 'nohup app_process -Djava.class.path=/data/local/tmp/remote15-daemon.jar / com.dandan.remote15.daemon.Remote15Daemon /data/local/tmp/remote15-token 28183 >/data/local/tmp/remote15.log 2>&1 </dev/null & echo $! > /data/local/tmp/remote15.pid'
```

### 查看日志 / 进程状态

```powershell
& $adb -s $dev shell 'ps -p $(cat /data/local/tmp/remote15.pid) -o pid,uid,rss,args; tail -n 30 /data/local/tmp/remote15.log'
```

### 停止守护进程

```powershell
& $adb -s $dev shell 'kill $(cat /data/local/tmp/remote15.pid) 2>/dev/null; rm -f /data/local/tmp/remote15.pid'
```

### 重启守护进程

先执行上述停止命令，再执行手动后台启动命令即可（注意：避免在含 `Remote15Daemon` 字样的同一条 `adb shell` 命令里调用 `pkill -f`，以免误杀当前 shell）。

## 4. Python 测试客户端 (`tools/test_client.py`)

仅依赖 Python 标准库，支持参数：`--host`, `--port`, `--token-file`, `[--seconds N]`, `[--tap X Y]`, `[--swipe X1 Y1 X2 Y2]`, `[--key CODE]`, `[--request-keyframe]`。

```powershell
python tools\test_client.py --host <phone-ip> --port 28183 --token-file .local-token --seconds 6 --request-keyframe
```

## 5. M1 实机验收证据（Xiaomi 15, Android 17）

### 5.1 握手、推流、心跳与按需关键帧（6s 窗口）

```text
Auth OK (HMAC-SHA256 verified)
device-info: model=24129PN74C size=1200x2670 rotation=0 locked=False
video-config: codec=h264 size=720x1602 sps=19B(nal=7) pps=5B(nal=8)
[t=2.52s] Sent request-keyframe
--- Stream Stats ---
duration:  6.01 s
frames:    351 (keyframes=4, annexb_valid=351/351)
fps:       58.41
bitrate:   1.53 Mbps (1152515 bytes)
ping/pong: 3/3 ok (avg RTT 13.69 ms)
```

- 错误 token 负例测试：服务端返回 `auth-result=0` 并立即断开连接，随后正常客户端可继续接入。
- 客户端断开后编码器与 `VirtualDisplay` 在 ~20–30 ms 内释放干净，连续 4 次会话无警告、无资源泄漏。

### 5.2 安全界面输入注入实测（Android 设置，全程避开右上角 PiP）

1. 通过 `adb shell am start -a android.settings.SETTINGS` 打开系统设置：
   - 注入前焦点：`com.android.settings/com.android.settings.MiuiSettings`
2. 通过协议 `0x20 touch` 点击左侧无害条目「我的设备」中心 `(315, 964)`（`--tap 315 964`）：
   - 期间推流：112 帧 / 2.51s (44.66 fps, 4.27 Mbps, avg RTT 4.84 ms)
   - 注入后焦点：`com.android.settings/com.android.settings.SubSettings`（页面成功跳转）
3. 通过协议 `0x21 key` 发送 `BACK (4)`（`--key 4`）：
   - 期间推流：114 帧 / 2.50s (45.57 fps, 4.57 Mbps, avg RTT 6.09 ms)
   - 返回后焦点：`com.android.settings/com.android.settings.MiuiSettings`（成功返回设置主页）
4. 测完再按一次返回退出设置，恢复至测试前前台应用，未修改任何手机设置或账号。

## 6. 已知限制（留待后续里程碑）

- **屏幕旋转动态重建**：M1 在客户端建立会话时按当前方向初始化编码器尺寸（`720×1602`）；会话中途横竖屏旋转自动重发 `device-info` + `video-config` + 重建编码器留待 M2/Phase 2。
- **文本 / 剪贴板 / 动态画质切换**：`0x22 text`、`0x23 clipboard`、`0x33 set-quality` 在 M1 阶段按协议向前兼容规则接收后记录并忽略，Phase 2 补齐。
- **TLS 加密**：M1 为局域网/Tailscale 内网明文 TCP + HMAC 鉴权；局域网 TLS 固定指纹留待 Phase 2。
- **开机自启与防火墙**：M1 仅手动 `app_process` 启动，不安装 KernelSU 模块、不改动防火墙规则。
- **并发客户端**：单会话互斥，已有客户端在线时新连接会被直接关闭。
- **锁屏状态**：检测到 `isKeyguardLocked()==true` 时拒绝一切触摸/按键注入，不绕锁。

---

## 7. Milestone M2（iOS 客户端 MVP + 未签名 IPA CI + 主工作区迁移）

### 7.1 iOS 客户端实现 (`ios-client/`, SwiftUI, iOS 16+)

- **连接配置页 (`ContentView.swift` + `KeychainHelper.swift`)**：
  - 支持输入主机 IP（局域网或 Tailscale）、端口（默认 `28183`）与配对 token（支持显示/隐藏切换）。
  - 主机与端口持久化至 `UserDefaults`；配对 token 持久化至 iOS Keychain（`com.dandan.remote15` / `pairing-token`，无硬编码密钥或 IP）。
- **网络与协议 (`Protocol.swift` + `ConnectionManager.swift`)**：
  - `NWConnection` TCP（`TCP_NODELAY`），严格按 `protocol/PROTOCOL.md` 帧格式（`R1` magic, v1）收发。
  - 完成 `hello(32B challenge)` → `CryptoKit` `HMAC<SHA256>` `auth` → `auth-result` 握手；鉴权失败或版本不匹配直接停止重试并展示明确中文错误提示。
  - 解析 `device-info`、`video-config`（Base64 SPS/PPS）、`video-frame`（`ptsUs` + `flags` + Annex-B）；每 `2s` 发送 `ping` 并检测 `6s` `pong` 超时；网络中断时保留最后一帧并按 `1s/2s/4s/8s/15s` 指数退避自动重连。
- **视频解码与渲染 (`VideoDecoder.swift`)**：
  - `AVSampleBufferDisplayLayer`（`resizeAspect` 黑边自适应，黑色背景）。
  - 剥离 SPS/PPS 可能携带的 Annex-B 起始码构建 `CMVideoFormatDescription`；将每帧 H.264 Annex-B NAL 转为 4 字节大端长度前缀 AVCC，封装带 `PTS` 与 `DisplayImmediately` 的 `CMSampleBuffer` 入队渲染。
  - 收到新 `video-config` 时自动 flush 并重建格式描述；连接成功与解码异常（`AVSampleBufferDisplayLayerFailedToDecode` / `.failed`）时自动发送 `0x32 request-keyframe`。
- **全屏触摸与悬浮工具栏 (`TouchCaptureView.swift` + `RemoteControlView.swift`)**：
  - UIKit 透明触摸覆层（`isMultipleTouchEnabled = true`），精确按 aspect-fit 黑边偏移将视图坐标换算为 `device-info` 报告的安卓像素坐标（`1200×2670`），发送 `down/move/up/cancel` 与 `pointerId`（单指固定 `0`，已预留多指 ID 分配表）；按压时长自然支持长按。
  - 底部半透明可折叠胶囊工具栏，不遮挡屏幕中心，提供 **返回 (`4`)**、**主页 (`3`)**、**多任务 (`187`)**、**请求关键帧**、**断开** 按钮；顶部状态胶囊显示分辨率与 RTT；锁屏时弹出醒目提示并屏蔽触摸发送。
- **本地静态检查**：Windows 端 `swiftc -parse` 对全部 8 个 Swift 源文件语法解析通过（exit `0`）。

### 7.2 未签名 IPA CI（`.github/workflows/build-ios.yml`）

- 触发方式：**仅 `workflow_dispatch`**（无 `push` 自动触发，节省额度）。
- 构建流程：`macos-15` runner → `XcodeGen` 生成 `Remote15.xcodeproj` → `xcodebuild -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO` → 打包 `Payload/Remote15.app` 为 `ios-client/dist/Remote15.ipa` → 上传 artifact `Remote15-unsigned-ipa`。
- 手动触发命令：
  ```powershell
  D:\gh\bin\gh.exe workflow run build-ios.yml --ref main
  ```
- **M2 CI 阻塞记录（待账号账单/额度处理后复跑）**：
  - Run `52117414518`（`macos-latest`）：排队 >12 分钟无可用 runner（GitHub 提示 macOS arm64 容量紧张），已手动取消。
  - Run `52118741642`（`macos-15`）：GitHub 拒绝启动作业，精确报错：
    `The job was not started because recent account payments have failed or your spending limit needs to be increased. Please check the 'Billing & plans' section in your settings`
  - 待你在 GitHub `Settings → Billing & plans` 检查私有仓 Actions 额度/支出上限后，直接执行上述 `gh workflow run build-ios.yml --ref main` 即可产出未签名 IPA（`Remote15-unsigned-ipa`）。

### 7.3 iPhone 安装未签名 IPA 与连接步骤

1. **获取未签名 IPA**：在 GitHub Actions 成功运行 `build-ios-unsigned` 后，下载 artifact `Remote15-unsigned-ipa` 并解压出 `Remote15.ipa`（或使用 `D:\gh\bin\gh.exe run download <run-id> -n Remote15-unsigned-ipa`）。
2. **签名并安装到 iPhone（同 Coda 流程，任选其一）**：
   - **AltStore / SideStore**：将 `Remote15.ipa` 传至 iPhone，在 AltStore/SideStore 中选择 `+` 导入并使用个人 Apple ID 自签安装（免费证书每 7 天续签一次）。
   - **Sideloadly / 个人证书重签工具**：导入 `Remote15.ipa` 签名后安装到 iPhone；首次打开前在 iPhone「设置 → 通用 → VPN 与设备管理」信任开发者证书。
3. **在 iPhone 端连接小米 15**：
   - 确认小米 15 上 M1 守护进程正在运行（见 §3 启动/检查命令），且 iPhone 与小米 15 在同一局域网（或同在 Tailscale 网内）。
   - 打开 Remote15 App：
     - **主机 IP**：填写小米 15 的局域网 IP（`<phone-ip>`）或 Tailscale IP。
     - **端口**：保持默认 `28183`。
     - **配对 token**：填入 PC 本地 `D:\antigravity\Remote15\.local-token` 文件内的 64 位十六进制字符串（与手机 `/data/local/tmp/remote15-token` 相同；首次连接时允许 iOS「本地网络」权限弹窗）。
   - 点击「连接并开始遥控」。

### 7.4 主工作区迁移说明

- **主工作区（今后默认开发目录）**：`D:\antigravity\Remote15`（已从 `origin/main` 干净克隆，并同步本地 `.local-token` 副本，已被 `.gitignore` 排除）。
- **旧目录保留为备份**：`D:\Date\Desktop\Remote15` 保持原样未删除。

### 7.5 M2 已知限制

- **尚未完成 macOS 真机编译验证**：由于 GitHub 私有仓 Actions 额度/账单限制，CI 作业尚未进入 Xcode 编译阶段；额度恢复后首次运行若出现 Xcode SDK 小差异再微调即可。
- **尚未包含文本输入与剪贴板 UI**：iOS 端 M2 聚焦画面硬解 + 触摸 + 返回/主页/多任务键，键盘文本（`0x22`）与剪贴板同步（`0x23`）留待 Phase 2。
- **横竖屏动态切换**：当前连接按初始方向初始化渲染与坐标映射，连接中途旋转自适应留待 Phase 2。

---

## 8. 优化轮实测记录（画质切换 + 正式名「月遥」+ 自启模块 + 伪熄屏 + 统计浮层）

### 8.1 动态画质切换实测（`0x33 set-quality`）

在小米 15 上通过 `python tools/test_client.py --host <phone-ip> --port 28183 --token-file .local-token --quality-sequence native,720p,480p --tier-seconds 4` 单会话内连续切换三档，共接收 `731/731` 有效 Annex-B 帧，零断线：

- **原画 (`1200×2670`, 14 Mbps 上限)**：`239` 帧 (`kf=2`) / `4.03s` → **`59.26 fps`**, **`4.66 Mbps`**（`sps=19B pps=5B`）
- **720p (`720×1602`, 6 Mbps 上限)**：`237` 帧 (`kf=2`) / `4.02s` → **`58.98 fps`**, **`1.17 Mbps`**（`sps=19B pps=5B`）
- **480p (`480×1068`, 2.5 Mbps 上限)**：`245` 帧 (`kf=3`) / `4.05s` → **`60.48 fps`**, **`0.74 Mbps`**（`sps=18B pps=5B`）

iOS 端连接前按网段自动选择默认画质（局域网 `192.168.`/`10.`/`172.16-31.` → 原画，非局域网 → 720p），并支持在连接页与遥控工具栏手动切换且持久化至 `UserDefaults`（手动覆盖优先）。

### 8.2 伪熄屏短测（`0x34 set-screen-off` / `0x35 screen-off-state`）

通过 `python tools/test_client.py --host <phone-ip> --port 28183 --token-file .local-token --pseudo-off-seconds 3` 执行 3 秒短测并立即恢复：

- 开启返回：`off=True, method=framework-brightness, ok=True, detail=prev=8.54597E-4`
- 3s 熄屏窗口内推流：**`175` 帧**（`290,945` bytes，整段 6.01s 共 `358/358` Annex-B 帧、`59.58 fps`、avg RTT `4.61 ms`）
- 立即恢复返回：`off=False, method=framework-brightness, ok=True, detail=restored=8.54597E-4`（未留黑屏）
- 说明：由于 `adb shell` (`uid=2000`) 未被 KernelSU 授予 `su`，`/sys/class/backlight/panel0-backlight/` 对 `shell` 返回 `Permission denied`，守护进程自动降级至 `framework-brightness`；刷入 KernelSU 自启模块后守护进程将以 `root` (`uid=0`) 启动，届时将自动走第一优先级的 `sysfs` 真背光 0 节点并支持断线/退出自动恢复。

### 8.3 KernelSU 自启模块打包与部署状态

- 模块源码：`android-server/magisk-module/module.prop`、`service.sh`（纯 LF，带 3s 重启 watchdog，不改动任何防火墙规则）与 `pack_module.py`。
- 模块包产物：`android-server/magisk-module/build/remote15-ksu-module.zip`（`22,358` bytes，内置 `module.prop`、`service.sh` `0755` 与 `remote15-daemon.jar`）。
- 设备部署状态：因 `adb shell` 无 `/data/adb/modules` 写权限（`Permission denied`），已将模块包推送并校验至手机 **`/sdcard/Download/remote15-ksu-module.zip`**，未重启手机。在 **KernelSU 管理器 → 模块 → 从本地安装** 刷入后，将于下次自然重启时自动验证开机自启与 root `sysfs` 伪熄屏。

---

## 9. 音频流、仓库更名（月遥 YueYao）与 iOS UI/UX 升级

### 9.1 系统音频流实测（`0x12`/`0x13`/`0x36`/`0x37`）

- 协议与实现：安卓端 `AudioCaptureEncoder` + `FakeShellContext`（`AudioRecord` `REMOTE_SUBMIX`, 48 kHz 立体声 PCM16 → `MediaCodec` AAC-LC ~128 kbps；异常自动优雅降级为纯视频）；iOS 端 `AudioPlayer`（`AVAudioEngine` + `AVAudioConverter`，约 64 ms 预缓冲 / 256 ms 上限，配合视频 `ptsUs` 做粗粒度音画同步，音量跟随系统）。
- 6s 局域网实测（`python tools/test_client.py --host <phone-ip> --port 28183 --token-file .local-token --seconds 6 --audio --request-keyframe`，通话进行中未播放任何测试音）：
  - `audio-state`: `enabled=True, ok=True, detail=streaming`
  - `audio-config`: `codec=aac-lc, sampleRate=48000, channels=2, bitrateBps=128000, asc=2B (EZA=)`
  - 音频统计：`277` 帧 / `5.90s`（`46.92 pkt/s`），`128.12 kbps`（`94,549` bytes），AU 帧长 `341–342B`
  - 音频 PCM 能量：`pcmChunks=278, peak=0, rms=0.00`（实测期间手机正处于 `USAGE_VOICE_COMMUNICATION` 视频通话且无 `USAGE_MEDIA` 媒体播放，静音符合预期，未干扰通话）
  - 同期视频推流：`356/356` 有效 Annex-B 帧（`59.21 fps`, `1.30 Mbps`, avg RTT `3.38 ms`），音画并行稳定无卡顿。

### 9.2 仓库更名与主工作区迁移

- GitHub 仓库已由 `mihua17/Remote15` 更名为 **`mihua17/YueYao`**（保持 `PUBLIC`，旧 URL 自动 301 跳转至新地址）。
- CI 工作流 `.github/workflows/build-ios.yml` 保持仅 `workflow_dispatch` 手动触发，artifact 名称更新为 **`YueYao-unsigned-ipa`**（内含 `YueYao.ipa`）。
- **主工作区**：`D:\antigravity\YueYao`（已同步 `.local-token`，被 `.gitignore` 排除）；旧目录 `D:\antigravity\Remote15` 保留为备份。

### 9.3 iOS UI/UX 升级

- 视觉主题（`Theme.swift`）：沿用图标深海夜蓝 + 暖橙光晕 + 弯月奶油金配色。
- 连接页（`ContentView.swift`）：发光图标品牌头、卡片式主机历史（带局域网/Tailscale 标签、点选回填与原生左滑删除）、画质与音频默认策略选择（局域网默认原画+开启音频，非局域网默认 720p+静音，手动偏好持久化）、动效连接状态。
- 遥控页（`RemoteControlView.swift`）：底部磨砂玻璃胶囊工具栏、统一控制面板（画质/音频/伪熄屏/性能统计/刷新关键帧/断开集中管理）、关键操作触觉反馈、脉冲弯月重连横幅、横竖屏自适应布局。



