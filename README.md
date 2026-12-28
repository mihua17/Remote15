<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="月遥 YueYao Icon">
</p>

<h1 align="center">月遥 YueYao</h1>

<p align="center">
  用 iPhone 低延迟远程控制已 root 的安卓手机（借鉴 scrcpy 守护进程思路）
</p>

---

## 简介

**月遥（YueYao）** 是一套面向自用场景的轻量级远程控屏方案：在已 root 的安卓手机（首发验证机型：小米 15 / Android 17）上运行 `app_process` 守护进程完成系统级抓屏、最高 120 fps MediaCodec H.264 硬件编码、系统音频 AAC-LC 采集编码、真多点触控与文本/剪贴板同步，在 iPhone 端通过 SwiftUI + `AVSampleBufferDisplayLayer` + `AVAudioEngine` 硬解音画同步渲染，并经由 **局域网直连** 或 **Tailscale** 私有网络单端口复用传输。

与依赖电脑运行 ADB 转发的传统投屏不同，月遥将服务端常驻在安卓本机，iPhone 无需实现 ADB 协议即可直接控制手机。

## 正式发布：v1.1.0

最新版本 **v1.1.0**（iOS `1.1.0 (7)` / 安卓守护端 `1.1.0` / KernelSU 模块 `1.1.0`，`versionCode=7`）已发布，在完整保留 v1.0.1 高负载优先级流控与心跳加固的基础上，新增 **AltStore / LCSign 官方应用源**、**锁屏连接与机主手动输 PIN 解锁（含 BFU Token 路径迁移）** 以及 **单连接双向断点续传文件传输**，完整变更见 [CHANGELOG.md](CHANGELOG.md)。

- **主要功能**：
  - **AltStore / SideStore / LCSign 官方应用源**：仓库根目录提供标准 [`altstore.json`](altstore.json)（源地址：`https://raw.githubusercontent.com/mihua17/YueYao/main/altstore.json`），配套 `tools/sync_altstore.py` 自动从构建产物同步版本、大小、日期与 Release 下载链接。
  - **锁屏连接 + 机主手动输 PIN 解锁（绝不绕过锁屏）**：支持设备锁屏时通过 `HMAC-SHA256` 鉴权连接、实时抓屏、上滑呼出密码界面并由机主自行输入 PIN 解锁；内置防爆破限频与零坐标/零按键脱敏日志；KernelSU 模块支持 **BFU（首次解锁前）** root-only Token 路径 `/data/adb/remote15/token`（`600 root:root`）并自动静默迁移旧安装。
  - **双向文件传输（同连接低优先级流控）**：iPhone ↔ 安卓 `/sdcard/Download/YueYao/` 分片传输（默认 128 KB 分片，4 分片有界在途窗口）、双向流式 **SHA-256** 校验、进度与速度展示、取消与断线断点续传；复用服务端四级优先级写队列（`P0 控制/心跳 > P1 音频 > P2 视频 > P3 文件分片`），传大文件时不饿死心跳与视频流。
  - **全部既有核心能力完整保留**：H.264 硬编 **原画 / 720p / 480p** + **30 / 60 / 90 / 120 fps** 动态切换、48 kHz **AAC-LC** 系统音频、整段中文上屏与双向剪贴板、真多点触控捏合缩放、**v1.0.1 优先级非阻塞流控 + 僵尸会话即时抢占**、同局域网自动判定与首页缓存预判、持久伪熄屏、可拖动边缘吸附悬浮工具栏与诊断日志导出。
- **安装方式**：
  1. **iPhone 客户端（推荐 AltStore / SideStore / LCSign 源订阅）**：
     - 在 AltStore / SideStore / LiveContainer (LCSign) 中添加官方源 URL：
       `https://raw.githubusercontent.com/mihua17/YueYao/main/altstore.json`
     - 或在 [GitHub Releases (`v1.1.0`)](https://github.com/mihua17/YueYao/releases/tag/v1.1.0) 手动下载未签名 **`YueYao.ipa`**（或通过手动 `workflow_dispatch` 触发 CI 构建）后自签安装并信任证书。
  2. **安卓服务端（推荐 KernelSU 模块）**：将 `YueYao-ksu-module.zip` 放入手机 `/sdcard/Download/YueYao-ksu-module.zip`，在 KernelSU 管理器中本地刷入并重启手机即可 root 自启。安装脚本与 `service.sh` 会自动将旧 `/data/local/tmp/remote15-token` 静默迁移至 BFU 可读的 `/data/adb/remote15/token`（`600 root:root`）。
  3. **Token 与连接**：新安装建议将 `<your-token>` 写入 `/data/adb/remote15/token`（`chmod 600`，`chown 0:0`；手动 shell 调试或旧安装仍兼容 `/data/local/tmp/remote15-token`），iPhone 端主机填入 `<phone-lan-ip>` 或 `<tailscale-ip>`、端口 `28183`、粘贴 `<your-token>` 连接。
- **已知限制摘要**：仅限局域网或 Tailscale 内网使用（严禁端口转发到公网）；锁屏连接绝不绕过锁屏、需机主手动输入 PIN 且锁屏时禁止剪贴板/文本/文件访问；真 `sysfs` 背光 0 伪熄屏与 BFU 自启需要刷入 KernelSU root 模块；未签名 IPA 需个人证书自签并按期续签（详见下方 [已知限制](#已知限制)）。

## 核心特性

- **零依赖安卓守护端（~33 KB dex jar）**：
  - `app_process` 调用系统虚拟显示镜像主屏，`MediaCodec` 低延迟 H.264 硬件编码，支持连接中动态切换 **原画 (`1200×2670` / 14 Mbps)**、**720p (`720×1602` / 6 Mbps)**、**480p (`480×1068` / 2.5 Mbps)** 三档画质，以及 **30 / 60 / 90 / 120 fps** 四档帧率（`0x38 set-fps` / `0x39 fps-state`）。
  - **首帧直达目标档位**：鉴权后短暂等待客户端首包 `set-quality`，避免无谓先起 720p 再重建。
  - **真多点触控注入（`0x20 touch`）**：维护并发多指生命周期（`ACTION_DOWN` / `ACTION_POINTER_DOWN` / `ACTION_MOVE` / `ACTION_POINTER_UP` / `ACTION_UP` / `ACTION_CANCEL` 及精确 `pointerIndex`），支持双指捏合缩放与双指滑动。
  - **整段中文上屏 + 双向剪贴板（`0x22` / `0x23` / `0x24` / `0x25`）**：UTF-8 整段提交（中文/Emoji 绝不逐键发送）并在粘贴后自动恢复原剪贴板；支持手动双向同步系统剪贴板。
  - **系统音频流（`0x12`/`0x13`/`0x36`/`0x37`）**：借鉴 scrcpy `REMOTE_SUBMIX` 方案，48 kHz 立体声 PCM16 → `MediaCodec` AAC-LC ~128 kbps 编码回传；任一异常自动记录并优雅降级为纯视频模式，绝不崩溃。
- **原生 iOS 客户端「月遥」（SwiftUI, iOS 16+）**：
  - 深蓝夜色 + 暖橙光晕 + 弯月主题，支持竖屏与横屏自适应布局及触觉反馈（Haptics）。
  - `NWConnection` 低延迟 TCP（`TCP_NODELAY`）、`AVSampleBufferDisplayLayer` 硬解渲染与 `AVAudioEngine` + `AVAudioConverter` 低延迟 AAC 播放（小抖动缓冲 + 粗粒度时间戳音画同步，音量跟随系统）。
  - **真同局域网判定 + 首页缓存预判 + 诊断日志 + 分链路偏好记忆**：连接后由服务端 `device-info` 上报本机 `wlan` 私有 IPv4 列表（`lanIps`，排除 Tailscale `100.x` 与回环），iPhone 以 `en0` IP + 掩码逐项核验——即使经 Tailscale `100.x` 连接，只要双方同处同一 Wi-Fi 子网即自动判定为 **`同局域网`** 并在自动模式下升级至 **原画 + 120 fps + 音频开启**（手动选择绝不被覆盖），同时按主机持久化缓存 `lanIps` 与判定结果；下次在首页连接前与历史记录卡片中会用当前 `en0` 子网实时重算缓存，同网直接显示 **`同局域网`** 及原画/120fps/有声默认项，换网或断开 Wi-Fi 时缓存失效并自动回退原预判（**`远程`** / 720p / 60fps / 静音）。内置持久化 **诊断日志页**（保留最近 500 条、不含 Token、缓存状态日志不含真实 IP），支持一键复制与系统分享导出纯文本。
  - **卡片式连接历史**：成功鉴权后自动保存主机与端口（最多 10 条，最近优先去重），实时显示 `同局域网` / `远程` 标签，支持点选回填、一键直连（同样走连接时最终地址分类逻辑）、左滑删除与一键清空；配对 token 仅存 iOS Keychain。
  - **可拖动边缘吸附悬浮工具栏与弯月浮球 + 统一控制面板 + 文本/剪贴板快捷栏**：展开工具栏左侧带独立拖动手柄（亦支持长按后拖动，绝不与按钮点击冲突），收起后的弯月浮球支持自由拖动并自动吸附最近边缘，竖屏/横屏分别记忆停靠位置；单手切换画质、30/60/90/120 帧率、系统音频、持久伪熄屏（`0x34`/`0x35`，断开与守护重启后保持，仅显式关闭或物理亮屏恢复）、诊断日志、整段文字发送与双向剪贴板。
  - **真多点触控采集**：UIKit 多点触控层支持并发多指（含边缘容错与指针清理），支持双指缩放与双指滑动。
  - **断线保护**：每 2s 心跳 `ping/pong`（6s 超时），断线时保留最后一帧并按指数退避自动重连。
- **KernelSU / Magisk 开机自启模块（BFU 就绪）**：带 3 秒自愈 watchdog 循环与安装/启动自动迁移脚本的 `YueYao-ksu-module.zip` 模块包；Token 存放于设备加密/未加密 root 专属路径 `/data/adb/remote15/token`（`600 root:root`），不访问 CE 存储，不改动任何防火墙规则。
- **内置安全边界与锁屏可控解锁**：单端口 `28183` + `HMAC-SHA256` Challenge-Response 鉴权；锁屏时允许已鉴权机主看画面、上滑并自行输入 PIN（绝不绕过锁屏、单指限频防爆破、日志零坐标/零按键脱敏），同时严格禁止锁屏态文本粘贴、剪贴板读写与文件访问。
- **同连接双向文件传输（`0x40`–`0x48`）**：iPhone 选文件上传至安卓 `/sdcard/Download/YueYao/`，或浏览安卓该目录下载回 iPhone 并调起系统保存/分享表；默认 128 KB 分片 + 4 分片有界在途窗口 + 双端流式 SHA-256 校验 + 断线 `.part` 断点续传；默认同名不覆盖自动编号（`name (1).ext`），服务端 P3 最低优先队列保障心跳与音视频流畅。

## 系统架构

```mermaid
flowchart TB
    subgraph Android["安卓手机（KernelSU root / shell app_process 守护）"]
        CAP["DisplayManager.createVirtualDisplay\n系统级主屏镜像"]
        ENC["MediaCodec H.264 硬编\n原画/720p/480p · 30/60/90/120fps 动态切换"]
        AUD["AudioRecord (REMOTE_SUBMIX)\n48kHz Stereo -> AAC-LC 128kbps"]
        INJ["InputManagerGlobal + IClipboard\n多点触控 / 按键 / 整段上屏 / 双向剪贴板"]
        BL["PseudoScreenOff\nsysfs 背光 0 / framework 降级 + 磁盘持久化"]
        SRV["Remote15Daemon\nTCP :28183 / HMAC-SHA256 / 协议 v1"]
        CAP --> ENC --> SRV
        AUD --> SRV
        SRV --> INJ
        SRV --> BL
    end

    NET["同局域网 (<phone-lan-ip>) 或 Tailscale (<tailscale-ip>)"]

    subgraph iOS["iPhone（月遥 YueYao SwiftUI App）"]
        CLS["NetworkClassifier\ngetifaddrs en0 子网判定（同局域网 / 远程）"]
        CONN["ConnectionManager\nNWConnection / CryptoKit HMAC / 心跳重连 / 1s 统计"]
        DEC["VideoDecoder\nAnnex-B -> AVCC / AVSampleBufferDisplayLayer"]
        PLAY["AudioPlayer\nAVAudioConverter AAC -> AVAudioEngine"]
        UI["多点触控层 + 悬浮工具栏 + 统一控制面板 + 文本/剪贴板栏"]
        HIST["UserDefaults（分链路独立偏好与历史）+ Keychain（Token）"]
        CLS --> CONN
        CONN --> DEC
        CONN --> PLAY
        UI --> CONN
        HIST -.-> CONN
    end

    SRV <-->|"单 TCP 连接多路复用（视频 / 音频 / 多点触控 / 文本剪贴板 / 心跳）"| NET <--> CONN
```

## 实测性能

以下数据均在真机 **小米 15（`24129PN74C`，Android 17，物理屏幕 `1200×2670` @ 120 Hz）** 上通过 `tools/test_client.py` 局域网实测取得：

- **四档帧率实测（`1200×2670` 原画，系统设置页持续滑动动态画面）**：
  - **30 fps 档**：`29.61 fps`（`123` 帧 / `4.15s`）
  - **60 fps 档**：`59.48 fps`（`228` 帧 / `3.83s`）
  - **90 fps 档**：`87.94 fps`（`353` 帧 / `4.01s`）
  - **120 fps 档**：`118.34 fps`（`489` 帧 / `4.13s`）
  - *注：静止画面下 SurfaceFlinger 仅在内容更新或重复帧定时器触发时送帧，实测输出帧率自然低于目标上限属于正常省电/省流量行为。*
- **同局域网默认档直连（`原画 @120fps + AAC 音频`）**：`115.03 fps` / `5.18 Mbps`（`576` 帧 / `5.01s`，无 720p 先起重建）+ AAC-LC `227` 帧（`48.05 pkt/s`，`131.21 kbps`，`asc=2B`）
- **文本整段上屏 + 双向剪贴板**：在系统设置搜索框一次原子提交中文+英文字符串并验证回读，iPhone↔安卓剪贴板双向读写正常
- **真多点触控捏合缩放**：双指 `ACTION_POINTER_DOWN`/`MOVE`/`ACTION_POINTER_UP` 实测触发 WebView 放大与缩小（元素宽度 `697px → 1200px → 527px`）
- **伪熄屏短测**：熄屏窗口内持续出帧，恢复或断线自动还原亮度

## 快速开始

### 1. 构建与部署安卓守护端

前置工具（Windows 示例）：JDK 17、Android SDK（含 `platforms/android-36` 与 `build-tools/36.0.0/d8`）、Python 3、ADB。

```powershell
# 1) 编译并打包 dex jar（产物位于 android-server/daemon/build/remote15-daemon.jar，已 gitignore）
python android-server\daemon\build.py

# 2) （可选）打包 KernelSU / Magisk 开机自启模块 zip（产物位于 android-server/magisk-module/build/YueYao-ksu-module.zip）
python android-server\magisk-module\pack_module.py

# 3) 生成本地随机配对 token（.local-token 已加入 .gitignore，绝不提交）
python -c "import secrets; open('.local-token', 'w', encoding='utf-8', newline='\n').write(secrets.token_hex(8))"

# 4) 推送 jar 与 token 到手机（替换 <phone-lan-ip> 为手机局域网 IP）
adb connect <phone-lan-ip>:5555
adb -s <phone-lan-ip>:5555 push android-server\daemon\build\remote15-daemon.jar /data/local/tmp/remote15-daemon.jar
adb -s <phone-lan-ip>:5555 push .local-token /data/local/tmp/remote15-token
adb -s <phone-lan-ip>:5555 shell "chmod 600 /data/local/tmp/remote15-token"

# 5) 手动后台启动守护进程（监听 TCP 28183）
adb -s <phone-lan-ip>:5555 shell 'nohup app_process -Djava.class.path=/data/local/tmp/remote15-daemon.jar / com.dandan.remote15.daemon.Remote15Daemon /data/local/tmp/remote15-token 28183 >/data/local/tmp/remote15.log 2>&1 </dev/null & echo $! > /data/local/tmp/remote15.pid'
```

**KernelSU 开机自启安装（推荐）**：将 `android-server\magisk-module\build\YueYao-ksu-module.zip` 推送至手机 `/sdcard/Download/YueYao-ksu-module.zip`，在 **KernelSU 管理器 → 模块 → 从本地安装** 刷入，下次自然重启后 `service.sh` 将以 `root` 身份自动拉起守护进程（同时启用真 `sysfs` 背光 0 伪熄屏与 watchdog 自愈）。

**联调验证（Python 标准库）**：

```powershell
# 同局域网原画 120fps + 音频联调
python tools\test_client.py --host <phone-lan-ip> --port 28183 --token-file .local-token --initial-quality native --initial-fps 120 --audio --seconds 5

# 四档帧率切换（30/60/90/120）
python tools\test_client.py --host <phone-lan-ip> --port 28183 --token-file .local-token --initial-quality native --fps-sequence 30,60,90,120 --tier-seconds 4

# 子网分类器、诊断日志与工具栏布局单元测试（Swift）
swiftc ios-client\Remote15\NetworkClassifier.swift ios-client\Remote15\DiagnosticLogStore.swift ios-client\Remote15\ToolbarLayoutMath.swift tools\test_network_classifier.swift -o build\test_network_classifier && .\build\test_network_classifier
```

停止手动守护进程：

```powershell
adb -s <phone-lan-ip>:5555 shell 'kill $(cat /data/local/tmp/remote15.pid) 2>/dev/null; rm -f /data/local/tmp/remote15.pid'
```

### 2. 获取并自签安装 iOS 客户端「月遥」（AltStore / LCSign 源或未签名 IPA）

**方式 A（推荐）：添加 AltStore / SideStore / LiveContainer (LCSign) 应用源**
- 源地址：`https://raw.githubusercontent.com/mihua17/YueYao/main/altstore.json`
- 在 AltStore / SideStore / LCSign 的 Sources 页面粘贴上述 URL 即可获取最新 Release 版本与后续更新提示。

**方式 B：手动下载或 CI 构建未签名 IPA**
1. 在 [GitHub Releases](https://github.com/mihua17/YueYao/releases) 下载对应版本的未签名 **`YueYao.ipa`**；或在 [Actions → `build-ios-unsigned`](https://github.com/mihua17/YueYao/actions/workflows/build-ios.yml) 页面点击 **Run workflow**（或执行 `gh workflow run build-ios.yml --ref main`；工作流仅支持手动 `workflow_dispatch` 触发），下载 artifact **`YueYao-unsigned-ipa`**。
2. 使用 **AltStore** / **SideStore** / **Sideloadly** / **LCSign** 自签安装到 iPhone，并在 **设置 → 通用 → VPN 与设备管理** 中信任开发者证书。

**发布者同步 `altstore.json` 清单步骤（未来发版复用）**：
```powershell
# CI 构建产出 YueYao.ipa 并上传至 GitHub Release 后，本地一键同步 altstore.json 并远程校验：
python tools\sync_altstore.py --ipa path\to\YueYao.ipa --tag v1.1.0 --notes "版本更新说明"
git add altstore.json
git commit -m "chore(altstore): sync v1.1.0 metadata"
git push origin main
python tools\sync_altstore.py --validate --verify-remote
```

### 3. 连接手机（同局域网 vs 远程）、锁屏解锁与文件传输

打开 iPhone 上的 **月遥**：
- **同局域网直连**：主机 IP 填入安卓手机局域网地址 `<phone-lan-ip>`（且 iPhone 与安卓连入同一 Wi-Fi 子网，自动判定为 **`同局域网`**，默认 **原画 + 120 fps + 开启音频**），端口保持 `28183`。
- **Tailscale / 远程**：主机 IP 填入安卓手机 Tailscale 地址 `<tailscale-ip>`（或跨子网/蜂窝网络，自动判定为 **`远程`**，默认 **720p + 60 fps + 静音**），端口保持 `28183`。
- **配对 token**：粘贴 `<your-token>`（与手机 `/data/adb/remote15/token` 或 `/data/local/tmp/remote15-token` 一致），点击 **连接并开始遥控**，并在首次弹出时允许 iOS **本地网络** 权限。
- **锁屏连接与手动输 PIN 解锁**：
  - 当手机处于锁屏状态时，连上后画面顶部会显示「设备处于锁屏状态」横幅（若手机息屏休眠可点横幅右侧「唤醒」按钮）。
  - 直接在画面中向上滑动呼出 PIN 键盘，由机主本人手动点按输入 PIN 解锁（系统绝不绕过锁屏，也不记录任何 PIN 或锁屏触摸坐标；锁屏态单指输入启用 220ms 最小间隔与突发冷却限频）。解锁后约 0.5 秒内横幅自动消失并恢复全功能多点触控。
  - **旧安装 Token 迁移至 BFU 路径**（无需打印 Token）：刷入 `v1.1.0` KernelSU 模块时 `customize.sh` 与开机 `service.sh` 会自动将 `/data/local/tmp/remote15-token` 静默复制到 `/data/adb/remote15/token` 并设置 `chmod 600`（`root:root`）。如需手动迁移：
    ```sh
    su -c 'mkdir -p /data/adb/remote15 && chmod 700 /data/adb/remote15 && cp /data/local/tmp/remote15-token /data/adb/remote15/token && chown 0:0 /data/adb/remote15/token && chmod 600 /data/adb/remote15/token'
    ```
- **双向文件传输**：
  - 连接并解锁手机后，点击悬浮工具栏 **控制 → 双向文件传输** 打开文件面板：
  - **iPhone → 安卓**：点击「选择 iPhone 文件发送」从系统文件选择器挑选任意文件，分片发送至安卓 `/sdcard/Download/YueYao/`（自动建目录、默认同名自动加 `(1)` 编号不覆盖、双端流式 SHA-256 校验、支持取消与断线断点续传）。
  - **安卓 → iPhone**：面板自动列出 `/sdcard/Download/YueYao/` 内文件（文件名、大小、修改时间），点击「下载」完成 SHA-256 校验后点「保存/分享」调起 iOS 系统分享/存储到「文件」。
  - 传输全程走服务端 P3 最低优先队列与有界在途滑窗，边控屏边传大文件不会卡死心跳。

## 协议与安全

- **单端口多路复用**：所有消息统一走 TCP `28183`（避开 scrcpy 默认的 `27183`，可并存调试），帧头 `magic('R1') + version(1) + type(1B) + length(4B BE)`，完整定义见 [protocol/PROTOCOL.md](protocol/PROTOCOL.md)。
- **双向鉴权流程**：服务端下发 32 字节随机 `challenge` → 客户端计算 `HMAC-SHA256(token, challenge)` 应答 → 服务端常量时间校验，失败立即断开。
- **仅限私有网络**：服务只用于局域网或 Tailscale 加密隧道，**严禁做路由器端口转发或暴露至公网**。
- **Token 管理与轮换**：
  - Token 从文件读取，绝不硬编码进代码或提交至仓库（`.gitignore` 已屏蔽 `.local-token` 与 `token.txt`）。
  - 手机端 token 主路径（KernelSU root BFU）：`/data/adb/remote15/token`（目录 `700`、文件 `600`，`root:root`）；旧路径 `/data/local/tmp/remote15-token`（`600`）仍兼容并自动静默迁移；iOS 端持久化至 Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）。
  - 轮换步骤：在手机端生成新随机 token 写入 `/data/adb/remote15/token`（`chmod 600`；若手动 shell 启动则同步更新 `/data/local/tmp/remote15-token`）→ 重启守护进程 → 同步更新 PC `.local-token` 与 iPhone App 内的配对 token。

## 仓库结构

```text
YueYao/
├── android-server/
│   ├── daemon/                 # app_process 守护端（120fps H.264 + AAC-LC + 多点触控 + 文本剪贴板 + 伪熄屏）
│   ├── magisk-module/          # KernelSU/Magisk 开机自启 + watchdog 模块与打包脚本
│   └── app/                    # Android 配置 App 骨架
├── ios-client/
│   ├── project.yml             # XcodeGen 工程配置（iOS 16+，应用名「月遥」）
│   └── Remote15/               # SwiftUI 客户端、子网分类器、音视频管线、多点触控与主题
├── protocol/
│   └── PROTOCOL.md             # 协议 v1 规范（视频/音频/帧率/多点触控/文本剪贴板/伪熄屏）
├── tools/
│   ├── test_client.py          # Python 标准库联调测试客户端
│   ├── test_network_classifier.swift # 同局域网子网分类器与分链路偏好单测
│   └── mock_server.py          # 无手机握手联调 mock
├── docs/
│   ├── icon.png                # 应用图标（1024x1024）
│   ├── ARCHITECTURE.md         # 架构速览
│   ├── 技术方案.md              # 完整技术方案
│   ├── PHASE0.md               # Phase 0 真机可行性验证报告
│   └── PHASE1.md               # Phase 1 实测与里程碑记录
├── .github/workflows/
│   └── build-ios.yml           # 手动触发（workflow_dispatch）构建未签名 YueYao.ipa
└── CHANGELOG.md                # 版本更新日志
```

## 已知限制

- **锁屏安全边界（不绕过锁屏）**：锁屏态允许已鉴权机主查看锁屏画面、上滑并手动输入 PIN 解锁，但强制执行单指限频（220ms 最小间隔 + 12 次/10s 触发 5s 冷却）、日志零坐标/零按键脱敏，且锁屏时继续禁止文本粘贴、剪贴板与文件传输；BFU（重启首次解锁前）自启依赖 KernelSU 模块在 `/data/adb/remote15/token` 读取密钥（需实机重启完成端到端验收）。
- **文件传输存储与目录限制**：双向文件传输限定在安卓 `/sdcard/Download/YueYao/` 单级目录内（禁止路径穿越与隐藏文件访问），且在锁屏/CE 存储未挂载前自动拒绝并返回明确状态提示。
- **静止画面帧率自然下降**：30/60/90/120 fps 为编码器上限；画面静止时系统不产生新帧，输出帧率会自然低于目标上限以节省电量与带宽。
- **文本提交方式**：整段文本通过系统剪贴板 + `KEYCODE_PASTE` 原子上屏并在约 450ms 后尝试恢复原剪贴板；少数禁用粘贴的密码/特殊输入框可能不接受粘贴事件。
- **Android 后台剪贴板权限**：在 `adb shell (uid=2000)` 下 `IClipboard` 读写均实测可用；在部分 ROM/高权限策略变动下若读取被系统限制，客户端会明确提示而不崩溃。
- **多点触控限制**：跨 TCP 传输每指独立事件包，极端网络抖动下可能出现微毫秒级双指不同步；部分应用自身若禁用缩放（如 MIUI 开放源代码许可页）不会响应捏合。
- **系统音频不采集通话语音**：`REMOTE_SUBMIX` 捕获媒体播放音频，不介入 `USAGE_VOICE_COMMUNICATION` 通话通道。
- **真 `sysfs` 背光 0 需 root 守护**：在 `adb shell` (`uid=2000`) 下伪熄屏走 `cmd display set-brightness 0` 降级路径；刷入 KernelSU 自启模块后守护以 `root` 运行，自动启用 `/sys/class/backlight/panel0-backlight/brightness` 写 0。
- **未签名 IPA 自签续签**：未上架 App Store，免费个人 Apple ID 自签证书需按 Apple 规则每 7 天续签（SideStore/AltStore 可自动刷新）。
- **单客户端互斥**：同一时间仅允许一个遥控客户端在线，新连接会被直接拒绝，避免操作冲突。

## 致谢与灵感

本项目安卓端系统级抓屏、MediaCodec 零拷贝硬编、`REMOTE_SUBMIX` 音频采集、`IClipboard` 文本剪贴板与 `InputManager` 多点触控注入架构深受 [Genymobile/scrcpy](https://github.com/Genymobile/scrcpy) 启发。
