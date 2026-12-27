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
