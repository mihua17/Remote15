# Remote15 协议 v1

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
| 0x20 | touch | C→S | action(1B:0=down,1=move,2=up,3=cancel)+pointerId(1B)+x(4B float 大端,安卓像素)+y(4B float) |
| 0x21 | key | C→S | keyCode(4B 大端, Android KeyEvent 码)+action(1B:0=down,1=up) |
| 0x22 | text | C→S | UTF-8 文本（commit-text 整段上屏） |
| 0x23 | clipboard | 双向 | UTF-8 文本 |
| 0x30 | ping | 双向 | seq(4B 大端) |
| 0x31 | pong | 双向 | seq(4B 大端) |
| 0x32 | request-keyframe | C→S | 空 |
| 0x33 | set-quality | C→S | JSON: width,fps,bitrateBps |
| 0x3F | stats | S→C | JSON: fps,bitrateBps,encodeMs（1s 一次，可选） |

## 规则
- 握手顺序：hello → auth → auth-result → device-info → video-config → video-frame…
- 心跳 ping 每 2s，6s 无 pong 判定断线，客户端指数退避重连。
- 旋转/分辨率变化：服务端重发 device-info + video-config + 关键帧。
- 未知 type 直接忽略（向前兼容）；version 不匹配断开并提示升级。
- 端口 28183（避开 scrcpy 的 27183，可与电脑 scrcpy 并存调试）。
