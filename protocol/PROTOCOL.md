# 月遥 YueYao（原 Remote15）协议 v1

## 帧格式（所有消息统一）
magic(2B, 0x52 0x31 'R1') + version(1B, =1) + type(1B) + length(4B, 大端, payload 字节数) + payload

## 消息类型
| type | 名称 | 方向 | payload |
|---|---|---|---|
| 0x01 | hello | S→C | challenge(32B 随机) |
| 0x02 | auth | C→S | HMAC-SHA256(token, challenge) 32B |
| 0x03 | auth-result | S→C | 1B: 0=失败 1=成功 |
| 0x04 | device-info | S→C | JSON: model,width,height,rotation,locked |
| 0x10 | video-config | S→C | JSON: codec,width,height,sps(base64),pps(base64) |
| 0x11 | video-frame | S→C | ptsUs(8B 大端)+flags(1B, bit0=关键帧)+H.264 Annex-B 数据 |
| 0x12 | audio-config | S→C | JSON: `codec`(`"aac-lc"`), `sampleRate`(`48000`), `channels`(`2`), `bitrateBps`(`128000`), 可选 `asc`(base64 AudioSpecificConfig) |
| 0x13 | audio-frame | S→C | `ptsUs`(8B 大端, `CLOCK_MONOTONIC` 微秒，与视频同源) + raw AAC-LC Access Unit 数据（无 ADTS 头） |
| 0x20 | touch | C→S | action(1B:0=down,1=move,2=up,3=cancel)+pointerId(1B)+x(4B float 大端,安卓像素)+y(4B float) |
| 0x21 | key | C→S | keyCode(4B 大端, Android KeyEvent 码)+action(1B:0=down,1=up) |
| 0x22 | text | C→S | UTF-8 文本（commit-text 整段上屏） |
| 0x23 | clipboard | 双向 | UTF-8 文本 |
| 0x30 | ping | 双向 | seq(4B 大端) |
| 0x31 | pong | 双向 | seq(4B 大端) |
| 0x32 | request-keyframe | C→S | 空 |
| 0x33 | set-quality | C→S | JSON: `width`（短边目标像素，`0` 表示设备原画宽）, `fps`, `bitrateBps`, 可选 `preset`（`"native"`/`"720p"`/`"480p"`） |
| 0x34 | set-screen-off | C→S | 1B: `0`=恢复亮屏/原亮度, `1`=开启伪熄屏 |
| 0x35 | screen-off-state | S→C | JSON: `off`(bool), `method`(`"sysfs"`/`"power-mode"`/`"framework-brightness"`/`"none"`), `ok`(bool), 可选 `detail`(string) |
| 0x36 | set-audio | C→S | 1B: `0`=关闭/停止音频采集, `1`=开启音频采集与编码推流 |
| 0x37 | audio-state | S→C | JSON: `enabled`(bool), `ok`(bool), 可选 `detail`(string) |
| 0x3F | stats | S→C | JSON: fps,bitrateBps,encodeMs（1s 一次，可选） |

## 推荐画质档位（`0x33 set-quality`）
- **原画 (`native`)**：`width=1200`（或 `0` 取设备原生短边，小米 15 为 `1200×2670`），`fps=60`，`bitrateBps=14000000`（14 Mbps，建议范围 12–16 Mbps）
- **720p (`720p`)**：`width=720`（小米 15 为 `720×1602`），`fps=60`，`bitrateBps=6000000`（6 Mbps）
- **480p (`480p`)**：`width=480`（小米 15 为 `480×1068`），`fps=60`，`bitrateBps=2500000`（2.5 Mbps）

收到 `0x33 set-quality` 后，服务端按新参数重建编码器与虚拟显示，重新下发 `0x10 video-config`（新宽高与 Base64 SPS/PPS）及新关键帧；客户端收到新 `video-config` 后自动 flush 并重建解码会话。

## 音频流规则（`0x12` / `0x13` / `0x36` / `0x37`）
- 服务端仅在客户端发送 `0x36 set-audio (1)` 时启动音频采集（`AudioRecord` `REMOTE_SUBMIX`, 48 kHz 立体声 16-bit PCM → `MediaCodec` AAC-LC ~128 kbps）；发送 `0x36 set-audio (0)` 或客户端断开时立即停止并释放 `AudioRecord` 与编码器。
- 启动成功后服务端先发送 `0x12 audio-config`（含 Base64 `asc`），随后连续推送 `0x13 audio-frame`，并通过 `0x37 audio-state` 回报当前状态。
- 优雅降级：若设备/权限不支持 `REMOTE_SUBMIX` 或编码器初始化失败，服务端记录日志并下发 `audio-state(enabled=false, ok=false)`，继续正常推视频，绝不崩溃或中断会话。
- 客户端默认策略：局域网地址默认开启音频，非局域网（如 Tailscale）默认关闭，手动开关偏好持久化覆盖。

## 伪熄屏规则（`0x34` / `0x35`）
- 服务端按可用权限降级选择实现：
  1. `sysfs`（root 身份）：读写 `/sys/class/backlight/*/brightness` 置 `0` 并记录原值以便恢复；
  2. `power-mode`（shell/root 均可尝试）：通过 `DisplayControl` + `SurfaceControl.setDisplayPowerMode(token, 0/2)` 开关物理屏供电；
  3. `framework-brightness`（兜底）：记录并恢复 `cmd display get-brightness` / `set-brightness 0`。
- 安全兜底：客户端断开连接或守护进程退出时，若当前处于伪熄屏状态，服务端自动恢复屏幕亮度/供电，避免手机黑屏失联。

## 规则
- 握手顺序：hello → auth → auth-result → device-info → video-config → video-frame…
- 心跳 ping 每 2s，6s 无 pong 判定断线，客户端指数退避重连。
- 旋转/分辨率变化：服务端重发 device-info + video-config + 关键帧。
- 未知 type 直接忽略（向前兼容）；version 不匹配断开并提示升级。
- 端口 28183（避开 scrcpy 的 27183，可与电脑 scrcpy 并存调试）。
