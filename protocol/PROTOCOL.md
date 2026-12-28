# 月遥 YueYao（原 Remote15）协议 v1

## 帧格式（所有消息统一）
magic(2B, 0x52 0x31 'R1') + version(1B, =1) + type(1B) + length(4B, 大端, payload 字节数) + payload

## 消息类型
| type | 名称 | 方向 | payload |
|---|---|---|---|
| 0x01 | hello | S→C | challenge(32B 随机) |
| 0x02 | auth | C→S | HMAC-SHA256(token, challenge) 32B |
| 0x03 | auth-result | S→C | 1B: 0=失败 1=成功 |
| 0x04 | device-info | S→C | JSON: `model`, `width`, `height`, `rotation`, `locked`, 可选 `keyguardShowing`(bool), `interactive`(bool), `lockScreenInputAllowed`(bool, v1.1.0+ 为 `true`), `fileTransferSupported`(bool, v1.1.0+ 为 `true`), `daemonVersion`(string), `lanIp`, `lanPrefixLen`, `lanIps`（wlan 私有 IPv4 数组，排除 Tailscale `100.x` 与回环）, `displayRefreshRate`, `targetFps`, `supportedFps` (`[30,60,90,120]`), `screenOff`(bool), `screenOffMethod`(string)；锁屏状态变化时服务端实时推送更新 |
| 0x10 | video-config | S→C | JSON: `codec`, `width`, `height`, `sps`(base64), `pps`(base64), 可选 `fps` |
| 0x11 | video-frame | S→C | ptsUs(8B 大端)+flags(1B, bit0=关键帧)+H.264 Annex-B 数据 |
| 0x12 | audio-config | S→C | JSON: `codec`(`"aac-lc"`), `sampleRate`(`48000`), `channels`(`2`), `bitrateBps`(`128000`), 可选 `asc`(base64 AudioSpecificConfig) |
| 0x13 | audio-frame | S→C | `ptsUs`(8B 大端, `CLOCK_MONOTONIC` 微秒，与视频同源) + raw AAC-LC Access Unit 数据（无 ADTS 头） |
| 0x20 | touch | C→S | action(1B:0=down,1=move,2=up,3=cancel)+pointerId(1B)+x(4B float 大端,安卓像素)+y(4B float) |
| 0x21 | key | C→S | keyCode(4B 大端, Android KeyEvent 码)+action(1B:0=down,1=up) |
| 0x22 | text | C→S | UTF-8 文本（commit-text 整段上屏，支持中文/Emoji 一次性粘贴提交） |
| 0x23 | clipboard | 双向 | UTF-8 文本（C→S 写入安卓剪贴板；S→C 回传安卓当前剪贴板文本） |
| 0x24 | get-clipboard | C→S | 空（主动请求服务端读取安卓系统剪贴板并回传 `0x23 clipboard` + `0x25 clipboard-state`） |
| 0x25 | clipboard-state | S→C | JSON: `ok`(bool), `direction`(`"get"`/`"set"`/`"text"`), `length`(int), 可选 `detail`(string) |
| 0x30 | ping | 双向 | seq(4B 大端) |
| 0x31 | pong | 双向 | seq(4B 大端) |
| 0x32 | request-keyframe | C→S | 空 |
| 0x33 | set-quality | C→S | JSON: `width`（短边目标像素，`0` 表示设备原画宽）, `fps`（30/60/90/120）, `bitrateBps`, 可选 `preset`（`"native"`/`"720p"`/`"480p"`） |
| 0x34 | set-screen-off | C→S | 1B: `0`=恢复亮屏/原亮度, `1`=开启伪熄屏 |
| 0x35 | screen-off-state | S→C | JSON: `off`(bool), `method`(`"sysfs"`/`"power-mode"`/`"framework-brightness"`/`"none"`), `ok`(bool), 可选 `detail`(string) |
| 0x36 | set-audio | C→S | 1B: `0`=关闭/停止音频采集, `1`=开启音频采集与编码推流 |
| 0x37 | audio-state | S→C | JSON: `enabled`(bool), `ok`(bool), 可选 `detail`(string) |
| 0x38 | set-fps | C→S | JSON: `fps`（目标帧率档位：`30` / `60` / `90` / `120`） |
| 0x39 | fps-state | S→C | JSON: `targetFps`(int), `width`(int), `height`(int), `bitrateBps`(int), `ok`(bool), 可选 `detail`(string) |
| 0x3F | stats | S→C | JSON: fps,bitrateBps,encodeMs（1s 一次，可选） |
| 0x40 | file-list-req | C→S | 空（请求列出安卓 `/sdcard/Download/YueYao/` 下普通非隐藏文件） |
| 0x41 | file-list-resp | S→C | JSON: `ok`(bool), `dir`(string), `files`(`[ {name, size, mtimeMs} ]`，按修改时间降序), 可选 `detail` |
| 0x42 | file-offer | 双向 | JSON: `transferId`(uint32), `name`(string), `size`(uint64), `sha256`(64 hex), `chunkSize`(16–256 KB，默认 131072), 可选 `overwrite`(bool，默认 `false`) |
| 0x43 | file-accept | 双向 | JSON: `transferId`, `ok`(bool), `offset`(uint64，支持断点续传起始偏移), `resumed`(bool), `windowChunks`(1–8，默认 `4`), 可选 `savedName`, `detail` |
| 0x44 | file-chunk | 双向 | 二进制：`transferId`(4B 大端 uint32) + `offset`(8B 大端 uint64) + 原始分片字节（16–256 KB，零 Base64 膨胀） |
| 0x45 | file-ack | 双向 | JSON: `transferId`, `receivedBytes`(uint64), `nextOffset`(uint64), `creditChunks`(int)（进度与滑窗额度确认） |
| 0x46 | file-done | 双向 | JSON: `transferId`, `ok`(bool), `sha256`(64 hex), `size`(uint64), 可选 `savedName`, `detail`（收端完成落盘与全量 SHA-256 核验后下发） |
| 0x47 | file-cancel | 双向 | JSON: `transferId`, `reason`(string)（显式取消并清理 `.part` 临时文件） |
| 0x48 | file-get | C→S | JSON: `transferId`, `name`(单段安全文件名), 可选 `offset`, `chunkSize`（客户端请求下载安卓文件） |

## 推荐画质与帧率档位（`0x33 set-quality` / `0x38 set-fps`）
- **原画 (`native`)**：`width=1200`（或 `0` 取设备原生短边，小米 15 为 `1200×2670`），`bitrateBps=14000000`（14 Mbps）
- **720p (`720p`)**：`width=720`（小米 15 为 `720×1602`），`bitrateBps=6000000`（6 Mbps）
- **480p (`480p`)**：`width=480`（小米 15 为 `480×1068`），`bitrateBps=2500000`（2.5 Mbps）
- **帧率档位 (`30` / `60` / `90` / `120`)**：通过 `0x33 set-quality` 的 `fps` 字段或 `0x38 set-fps` 独立切换。服务端按新目标帧率配置 `MediaCodec`（`KEY_FRAME_RATE`、`KEY_MAX_FPS_TO_ENCODER`、`KEY_OPERATING_RATE` 及编码输出帧率节流兜底）并下发 `0x10 video-config` + `0x39 fps-state`。注：静止画面下 SurfaceFlinger 仅在画面变化或 `KEY_REPEAT_PREVIOUS_FRAME_AFTER` 触发时送帧，实测输出帧率自然低于目标上限属于正常省电/省带宽行为。

### 连接分类与默认策略（v0.3.1 真同局域网判定）
- **连接前预判**：按拨号主机与 iPhone `en0` Wi-Fi 子网给出预判标签（`预判·同局域网` / `预判·远程`）。
- **连接后真实判定**：收到服务端 `0x04 device-info` 后，将 iPhone `en0` IP + 子网掩码与服务端上报的 `lanIps`（兼容旧版 `lanIp`）逐项比对：
  - 任一 `wlan` 私有地址与 `en0` 同子网 → **`同局域网`**（即使拨号地址是 Tailscale `100.x` 或域名）；自动模式下升级为 **原画 + 120 fps + 音频开启**。
  - 不同子网（包括拨号了另一子网的局域网 IP）或无 Wi-Fi → **`远程`**；自动模式默认 **720p + 60 fps + 音频关闭**。
- **偏好隔离**：同局域网与远程的手动偏好（画质、帧率、音频）独立记忆，手动选择始终覆盖自动策略，自动策略绝不覆盖已有手动选择。
- **首帧直达**：服务端在发送 `auth-result(1)` + `device-info` + `screen-off-state` 后短暂等待客户端首包 `set-quality`（最多 250ms）；客户端在收到 `device-info` 完成真实链路判定后立即下发首包 `set-quality` 与 `set-audio`，避免无谓先起 720p 再重建。

## 多点触控规则（`0x20 touch`）
- 每帧 10 字节：`action(1B: 0=down, 1=move, 2=up, 3=cancel)` + `pointerId(1B, 0..9)` + `x(4B BE float)` + `y(4B BE float)`。
- 服务端维护并发活动指针表（`pointerId -> (x, y)`），按标准 Android `MotionEvent` 生命周期组装 `PointerProperties[]` / `PointerCoords[]`，正确映射 `ACTION_DOWN`、`ACTION_POINTER_DOWN`、`ACTION_MOVE`、`ACTION_POINTER_UP`、`ACTION_UP`、`ACTION_CANCEL`（含 `pointerIndex << ACTION_POINTER_INDEX_SHIFT`），通过 `InputManagerGlobal.injectInputEvent` 注入。

## 文本输入与双向剪贴板（`0x22` / `0x23` / `0x24` / `0x25`）
- **`0x22 text`**：整段 UTF-8 文本提交（中文/Emoji 绝不逐键发送）。锁屏时拒绝注入；解锁状态下通过 `IClipboard.setPrimaryClip` + `KEYCODE_PASTE` 一次性整段上屏，并在短延迟后尝试恢复原剪贴板内容，回传 `0x25 clipboard-state`。
- **`0x23 clipboard` (C→S)**：iPhone → 安卓手动推送剪贴板，写入系统剪贴板并回传 `0x25 clipboard-state`。
- **`0x24 get-clipboard` (C→S)**：安卓 → iPhone 手动读取系统剪贴板，成功时先回传 `0x23 clipboard` 再发 `0x25 clipboard-state(ok=true)`；若受权限或空内容限制则诚实回传 `0x25 clipboard-state(ok=false)`。

## 音频流规则（`0x12` / `0x13` / `0x36` / `0x37`）
- 服务端仅在客户端发送 `0x36 set-audio (1)` 时启动音频采集（`AudioRecord` `REMOTE_SUBMIX`, 48 kHz 立体声 16-bit PCM → `MediaCodec` AAC-LC ~128 kbps）；发送 `0x36 set-audio (0)` 或客户端断开时立即停止并释放 `AudioRecord` 与编码器。
- 启动成功后服务端先发送 `0x12 audio-config`（含 Base64 `asc`），随后连续推送 `0x13 audio-frame`，并通过 `0x37 audio-state` 回报当前状态。
- 优雅降级：若设备/权限不支持 `REMOTE_SUBMIX` 或编码器初始化失败，服务端记录日志并下发 `audio-state(enabled=false, ok=false)`，继续正常推视频，绝不崩溃或中断会话。

## 伪熄屏规则（`0x34` / `0x35`，v0.3.1 持久化）
- 服务端按可用权限降级选择实现：
  1. `sysfs`（root 身份）：读写 `/sys/class/backlight/*/brightness` 置 `0` 并记录原值以便恢复；
  2. `power-mode`（shell/root 均可尝试）：通过 `DisplayControl` + `SurfaceControl.setDisplayPowerMode(token, 0/2)` 开关物理屏供电；
  3. `framework-brightness`（兜底）：记录并恢复 `cmd display get-brightness` / `set-brightness 0`。
- **会话独立与持久化（v0.3.1+）**：伪熄屏状态与客户端连接解耦——客户端断开或守护进程重启**不会**自动恢复亮屏。状态持久化到 `/data/local/tmp/remote15-screen-off.json`，守护启动时若持久化为 `off=true` 则重新应用伪熄屏；仅在收到显式 `0x34(0)` 恢复指令或检测到物理交互恢复硬件亮度时解除。无后台轮询写 0 循环，与手机 30 分钟空闲熄屏守护和平共存。连接建立时服务端立即通过 `device-info` 与 `0x35 screen-off-state` 同步当前伪熄屏状态。

## 锁屏连接与机主手动输 PIN 解锁规则（v1.1.0+）
- **绝不绕过锁屏**：仅允许已通过 `HMAC-SHA256` 鉴权的机主在锁屏界面看到画面，手动上滑并点击 PIN 键盘或发送按键自行解锁；仍禁止锁屏时执行 `0x22 text` 粘贴、`0x23/0x24` 剪贴板读写与 `0x40..0x48` 文件访问。
- **状态实时同步**：`0x04 device-info` 携带 `locked`、`keyguardShowing`、`interactive` 与 `lockScreenInputAllowed=true`；守护进程每 500ms 监测锁屏状态变化，解锁或重新锁屏时即时推送新 `device-info`。若连接时设备锁屏且熄屏休眠（且非伪熄屏），守护进程注入一次 `KEYCODE_WAKEUP` 唤醒锁屏画面以便抓帧。
- **限频与防泄漏日志**：锁屏状态下仅允许单指触控与按键输入，并由 `LockScreenRateLimiter` 强制限频（相邻 `TOUCH_DOWN`/`KEY_DOWN` 最小间隔 `220 ms`；10 秒滑窗最多 `12` 次离散点击/按键，超限进入 `5 s` 冷却；已放行的上滑手势 `MOVE`/`UP` 不受限）。锁屏期间**绝不记录任何触摸坐标 `(x, y)` 或按键码 `keyCode`**，仅带时间戳记录 `LOCKSCREEN_CONNECT` / `LOCKSCREEN_INJECT` / `LOCKSCREEN_RATELIMIT` / `LOCKSCREEN_STATE`。
- **BFU（首次解锁前）就绪**：KernelSU 模块将配对 Token 存储于设备加密/未加密 root 专属路径 `/data/adb/remote15/token`（目录 `700`、文件 `600`，`root:root`），`service.sh` 仅依赖 `sys.boot_completed=1` 与 `/data/adb` 等非 CE 路径启动，绝不在启动期访问 `/sdcard` 或 `/data/user/0`。

## 双向文件传输规则（`0x40`–`0x48`，v1.1.0+）
- **单连接低优先级复用**：复用同一条 TCP `28183` 连接。服务端 `SessionWriter` 严格维持四级优先级 **P0 控制/心跳 > P1 音频 > P2 视频 > P3 文件分片（有界 4 分片队列，拥塞/背压时自动让路不丢分片）**，配合接收端滑窗 `windowChunks=4`（默认 `128 KB × 4 = 512 KB` 在途上限），确保大文件传输期间心跳与控屏视频不被饿死。
- **目录与路径安全**：安卓端固定读写 `/sdcard/Download/YueYao/`（首次使用时自动创建，BFU 启动期不访问）。严格校验单段文件名（拒绝空名、`.`/`..`、`/`、`\`、`\0`、控制字符、前导 `.` 隐藏文件及特殊非法字符）并做 `getCanonicalPath()` 目录前缀逃逸检测。
- **覆盖策略**：默认 `overwrite=false`（安全不覆盖），同名文件自动重命名为 `name (1).ext`、`name (2).ext`…；仅当 `file-offer` 显式携带 `overwrite=true` 时才原子替换同名文件。
- **全量 SHA-256 校验与断点续传**：发送端与接收端均流式计算 SHA-256，接收端全部写盘后比对一致才将隐藏暂存文件 `.yueyao-<sha12>-<name>.part` 原子重命名为最终文件（校验失败自动删除暂存并回报 `sha256-mismatch`）。若传输中途因网络断线中断，双方保留 `.part` 暂存；重连后再次传输同文件时，收端检测匹配 `.part` 长度并预喂 SHA-256，通过 `file-accept.offset` 实现断点续传（显式 `file-cancel` 会立即删除 `.part`）。

## 规则
- 握手顺序：hello → auth → auth-result → device-info → (可选客户端初始 set-quality) → video-config → video-frame…
- 心跳 ping 每 2s，6s 无 pong 判定断线，客户端指数退避重连。
- 旋转/分辨率变化：服务端重发 device-info + video-config + 关键帧。
- 未知 type 直接忽略（向前兼容）；version 不匹配断开并提示升级。
- 端口 28183（避开 scrcpy 的 27183，可与电脑 scrcpy 并存调试）。
