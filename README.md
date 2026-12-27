<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="月遥 Remote15 Icon">
</p>

<h1 align="center">月遥 Remote15</h1>

<p align="center">
  用 iPhone 低延迟远程控制已 root 的安卓手机（借鉴 scrcpy 守护进程思路）
</p>

---

## 简介

**月遥（Remote15）** 是一套面向自用场景的轻量级远程控屏方案：在已 root 的安卓手机（首发验证机型：小米 15 / Android 17）上运行 `app_process` 守护进程完成系统级抓屏、MediaCodec 硬件编码与输入注入，在 iPhone 端通过 SwiftUI + `AVSampleBufferDisplayLayer` 硬解渲染，并经由 **局域网直连** 或 **Tailscale** 私有网络单端口复用传输。

与依赖电脑运行 ADB 转发的传统投屏不同，月遥将服务端常驻在安卓本机，iPhone 无需实现 ADB 协议即可直接控制手机。

## 核心特性

- **零依赖安卓守护端（~20 KB dex jar）**：`app_process` 调用系统虚拟显示镜像主屏，`MediaCodec` 低延迟 H.264 硬件编码，支持连接中动态切换 **原画 (`1200×2670` / 14 Mbps)**、**720p (`720×1602` / 6 Mbps)**、**480p (`480×1068` / 2.5 Mbps)** 三档画质并即时重发 `video-config` 与关键帧。
- **原生 iOS 客户端「月遥」（SwiftUI, iOS 16+）**：
  - `NWConnection` 低延迟 TCP（`TCP_NODELAY`）与 `AVSampleBufferDisplayLayer` 硬解渲染（黑边等比自适应）。
  - **智能默认画质 + 手动档位切换**：按主机网段自动选默认画质（局域网 `192.168.`/`10.`/`172.16-31.` → **原画**；Tailscale / 远程 → **720p**），同时支持连接页与遥控工具栏手动切换并持久化偏好（手动选择优先）。
  - **连接历史记录**：成功鉴权后自动保存主机与端口（最多 10 条，按最近优先去重），自动按网段打标（`局域网` / `Tailscale` / `主机`），支持点选回填、左滑删除与一键清空；配对 token 仅存于 iOS Keychain，绝不出现在历史列表中。
  - **伪熄屏开关（`0x34`/`0x35`）**：遥控工具栏一键开关手机背光（root 守护优先直写 `sysfs` 背光节点置 `0` 并在恢复/断线时自动还原，shell 身份自动降级 `cmd display set-brightness 0`）。
  - **左上角性能统计浮层**：默认开启、可随时隐藏，小号等宽字实时显示分辨率、`fps`、`Mbps`、`RTT`。
  - **全屏触摸与悬浮工具栏**：UIKit 多点结构触摸映射（等比黑边精确换算至安卓像素），底部可折叠半透明胶囊提供返回、主页、多任务、画质/统计菜单、伪熄屏与断开按钮。
  - **断线保护**：每 2s 心跳 `ping/pong`（6s 超时），断线时保留最后一帧并按指数退避自动重连。
- **KernelSU / Magisk 开机自启模块**：提供带 watchdog 自愈循环的 `service.sh` 打包脚本，异常退出后 3 秒自动拉起，不改动任何防火墙规则。
- **内置安全边界**：单端口 `28183` + `HMAC-SHA256` Challenge-Response 鉴权；锁屏状态（`isKeyguardLocked`）拒绝一切触摸/按键注入，绝不绕过锁屏。

## 系统架构

```mermaid
flowchart TB
    subgraph Android["安卓手机（KernelSU root / shell app_process 守护）"]
        CAP["DisplayManager.createVirtualDisplay\n系统级主屏镜像"]
        ENC["MediaCodec H.264 硬编\n原画 1200p / 720p / 480p 动态重建"]
        INJ["InputManagerGlobal.injectInputEvent\n触摸与按键注入（锁屏拒绝）"]
        BL["PseudoScreenOff\nsysfs 背光 0 / framework 降级 + 断线自动恢复"]
        SRV["Remote15Daemon\nTCP :28183 / HMAC-SHA256 / 协议 v1"]
        CAP --> ENC --> SRV
        SRV --> INJ
        SRV --> BL
    end

    NET["局域网 (192.168.x.x) 或 Tailscale (100.x.x.x)"]

    subgraph iOS["iPhone（月遥 SwiftUI App）"]
        CONN["ConnectionManager\nNWConnection / CryptoKit HMAC / 心跳重连 / 1s 统计"]
        DEC["VideoDecoder\nAnnex-B -> AVCC / AVSampleBufferDisplayLayer"]
        TOUCH["TouchCaptureView + 悬浮工具栏\n画质切换 / 伪熄屏 / 统计浮层 / 导航键"]
        HIST["UserDefaults（历史主机与画质）+ Keychain（Token）"]
        CONN --> DEC
        TOUCH --> CONN
        HIST -.-> CONN
    end

    SRV <-->|"单 TCP 连接多路复用（视频 / 控制 / 心跳）"| NET <--> CONN
```

## 实测性能

以下数据均在真机 **小米 15（`24129PN74C`，Android 17，物理屏幕 `1200×2670` @ 120 Hz）** 上通过 `tools/test_client.py` 局域网实测取得（详见 [docs/PHASE0.md](docs/PHASE0.md) 与 [docs/PHASE1.md](docs/PHASE1.md)）：

- **原画档（`1200×2670`，14 Mbps 上限）**：`59.26 fps` / `4.66 Mbps`（`239` 帧 / `4.03s`，实时切换无缝生效）
- **720p 档（`720×1602`，6 Mbps 上限）**：`58.98 – 59.44 fps` / `1.17 – 1.53 Mbps` 稳态（动态页面切换 `4.27 – 4.57 Mbps`）
- **480p 档（`480×1068`，2.5 Mbps 上限）**：`60.48 fps` / `0.74 Mbps`（`245` 帧 / `4.05s`，适合蜂窝/Tailscale 低带宽）
- **局域网 `ping/pong` RTT**：稳态约 `4.6 – 10.5 ms`
- **伪熄屏实测（3s 短测并立即恢复）**：熄屏窗口内持续出帧 `175` 帧（~`58 fps`），恢复后亮度自动还原
- **输入注入实测**：协议 `0x20 touch` 点击设置项与 `0x21 key` 返回键均通过 `dumpsys window` 焦点变化验证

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
# 6s 基础推流 + 心跳
python tools\test_client.py --host 192.168.x.x --port 28183 --token-file .local-token --seconds 6 --request-keyframe

# 三档画质动态切换实测
python tools\test_client.py --host 192.168.x.x --port 28183 --token-file .local-token --quality-sequence native,720p,480p --tier-seconds 4
```

停止手动守护进程：

```powershell
adb -s <phone-ip>:5555 shell 'kill $(cat /data/local/tmp/remote15.pid) 2>/dev/null; rm -f /data/local/tmp/remote15.pid'
```

### 2. 获取并自签安装 iOS 客户端「月遥」（未签名 IPA）

1. 在 GitHub 仓库 **Actions → `build-ios-unsigned`** 页面点击 **Run workflow**（或通过 CLI 执行 `gh workflow run build-ios.yml --ref main`；工作流仅支持手动 `workflow_dispatch` 触发）。
2. 构建完成后下载 artifact **`Remote15-unsigned-ipa`** 并解压得到 **`Remote15.ipa`**。
3. 使用以下任一方式自签安装到 iPhone：
   - **AltStore / SideStore**：将 `Remote15.ipa` 传至 iPhone，在 App 内点 `+` 导入并签名安装。
   - **Sideloadly / 个人证书工具**：电脑端导入 `Remote15.ipa` 签名后安装。
4. 首次运行前在 iPhone **设置 → 通用 → VPN 与设备管理** 中信任开发者证书。

### 3. 连接手机（局域网 vs Tailscale）

打开 iPhone 上的 **月遥**：
- **局域网直连**：主机 IP 填入安卓手机的局域网地址（如 `192.168.x.x`，自动标记为 `局域网`，默认画质自动选 **原画**），端口保持 `28183`。
- **Tailscale 远程**：确认双方均在线后，主机 IP 填入安卓手机的 Tailscale 地址（如 `100.x.x.x`，自动标记为 `Tailscale`，默认画质自动选 **720p**），端口保持 `28183`。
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
│   ├── daemon/                 # app_process 守护端（Java + build.py，支持画质切换与伪熄屏）
│   ├── magisk-module/          # KernelSU/Magisk 开机自启 + watchdog 模块与打包脚本
│   └── app/                    # Android 配置 App 骨架（Phase 2）
├── ios-client/
│   ├── project.yml             # XcodeGen 工程配置（iOS 16+，应用名「月遥」）
│   └── Remote15/               # SwiftUI 客户端源码与 Assets.xcassets（含 1024 AppIcon）
├── protocol/
│   └── PROTOCOL.md             # Remote15 协议 v1 规范（含 set-quality 与 set-screen-off）
├── tools/
│   ├── test_client.py          # Python 标准库联调测试客户端（流统计/注入/画质切换/伪熄屏）
│   └── mock_server.py          # 无手机握手联调 mock
├── docs/
│   ├── icon.png                # 应用图标（1024x1024）
│   ├── ARCHITECTURE.md         # 架构速览
│   ├── 技术方案.md              # 完整技术方案
│   ├── PHASE0.md               # Phase 0 真机可行性验证报告
│   └── PHASE1.md               # Phase 1 M1/M2 及优化轮实测记录
└── .github/workflows/
    └── build-ios.yml           # 手动触发（workflow_dispatch）构建未签名 IPA
```

## 路线图

- **Phase 2（体验与安全完善）**
  - 真多点触控手势调优（缩放/双指操作）
  - iOS 键盘文本整段上屏（`0x22 text`）与双向剪贴板同步（`0x23 clipboard`）
  - 会话中横竖屏旋转自动重发 `device-info` / `video-config` 并重建编码器
  - 局域网链路自签 TLS + 证书指纹固定
- **Phase 3（可选增强）**
  - 音频转发、H.265 编码支持、Metal 渲染后端

## 已知限制

- **不绕过锁屏**：当安卓设备处于锁屏状态时，守护进程拒绝一切触摸和按键注入，需人工解锁后恢复控制。
- **真 `sysfs` 背光 0 需 root 守护**：在 `adb shell` (`uid=2000`) 下伪熄屏走 `cmd display set-brightness 0` 降级路径；刷入 KernelSU 自启模块后守护以 `root` 运行，自动启用 `/sys/class/backlight/panel0-backlight/brightness` 写 0。
- **未签名 IPA 自签续签**：未上架 App Store，免费个人 Apple ID 自签证书需按 Apple 规则每 7 天续签（SideStore/AltStore 可自动刷新）。
- **单客户端互斥**：同一时间仅允许一个遥控客户端在线，新连接会被直接拒绝，避免操作冲突。

## 致谢与灵感

本项目安卓端系统级抓屏、MediaCodec 零拷贝硬编与 `InputManager` 注入架构深受 [Genymobile/scrcpy](https://github.com/Genymobile/scrcpy) 启发。
