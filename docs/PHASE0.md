# Remote15 Phase 0 验证报告

日期：2026-12-27 21:17–21:21（Asia/Shanghai）
设备：小米 15（24129PN74C），Android 17，KernelSU root
通道：A（PC 子网路由，serial 127.0.0.1:15556）实测连通；手机解锁、Awake，前台 Multigravity，视频通话 PiP 在右上角（全程避开，未碰通话/抖音/微信内容）
总部任务：24（阿呆）

## 结论表

| # | 验证项 | 结论 | Phase 1 选型 |
|---|---|---|---|
| 1 | 抓屏 + 硬编通路 | ✅ 通过 | scrcpy 式 app_process 守护（shell 身份系统抓屏 + MediaCodec），MediaProjection 仅作降级 |
| 2 | 输入注入 | ✅ 通过 | InputManager.injectInputEvent 为主（真多点），uinput 备选，shell input 兜底 |
| 3 | 伪熄屏抓屏 | ⚠️ 降级通过 | 框架亮度 0 时抓屏/录制与亮屏无差异；真 sysfs 背光 0 待 root 守护复测 |

## 1. 抓屏 + 硬编

显示信息：物理 1200×2670，520dpi，120Hz（支持 120/90/60/40/30/24），rotation 0，state ON。
注：实际高度 2670，方案文档里写的 2664 需修正；720 宽等比高 = 1602。

- screencap 一帧：PNG 4,230,118 字节，1200×2670，平均亮度 54.76，非黑像素（亮度>10）85.23%，最高亮度 255。非黑、完整。
  - 小插曲：screencap 进程写完文件后不退出（30s 超时），文件本身完整。守护进程不要用 screencap 轮询。
- screenrecord 4 秒（--size 720x1602 --bit-rate 6000000）：MP4 888,752 字节；ffprobe：h264，720×1602，483 帧 / 3.971s ≈ 122fps（跟随 120Hz 面板），实际码率 1.76 Mbps（静态画面远低于 6 Mbps 上限）。
- 服务探查（只读）：SurfaceFlinger（android.ui.ISurfaceComposer）与 SurfaceFlingerAIDL（android.gui.ISurfaceComposer）、display（IDisplayManager）、media_projection（IMediaProjectionManager）、input（IInputManager）均在 service list 中。
- 结合已知证据：电脑 scrcpy 3.3.3 有线/无线投屏控制已实测通过，其 server 正是 app_process + 系统抓屏 + MediaCodec 硬编。

选型理由：app_process 以 shell 身份运行即可系统级抓屏，无需 MediaProjection 的每次授权弹窗，也不受 FLAG_SECURE 黑屏限制（scrcpy 已证明）；守护进程由 KernelSU 模块开机拉起即可。MediaProjection 只在 app_process 路被 HyperOS 更新封堵时作降级。

观察：通道 A 拉文件仅 0.1 MB/s（4.2MB 用了 38.6s），这是 ADB 经子网路由的吞吐，不代表局域网直连；Phase 1 iPhone 局域网直连延迟需单独实测。

## 2. 输入注入

安全界面实测（系统设置，UI dump + 焦点前后对比）：
- swipe：设置列表从「我的设备/WLAN/蓝牙…」滚动到「更多连接/小米澎湃AI/系统个性化…」，滑动生效。
- tap：点「显示与亮度」bounds [221,1119][456,1185] 中心，焦点 MiuiSettings → SubSettings，页面出现「浅色模式/深色模式…」，点击生效。
- keyevent BACK ×2：SubSettings → MiuiSettings → 回到 Multigravity 前台，返回键生效。
- /dev/uinput：crw-rw---- uhid:uhid；adb shell 的 groups 含 uhid(3011)，即 shell 身份可写 uinput（只查权限，未写事件）。/dev/input/event0–9 存在。
- 结合已知证据：scrcpy 鼠标控制实测通过（INJECT_EVENTS 未被小米安全设置拦截）；scrcpy UHID 键盘曾创建成功但按键无效果（布局未设）。

选型理由：InputManager.injectInputEvent 是 scrcpy 同款，多点触控带 pointerId 全生命周期，Phase 1 主选；uinput 权限已确认可写，作为真多点/压力备选，但 UHID 前车之鉴说明要预留调试时间；shell input 只能单点且每事件起进程，只作兜底和调试手段。

## 3. 伪熄屏抓屏

限制如实报：adb shell 身份没有 su（KernelSU 未给 shell 授权，/sys/class/backlight 节点 Permission denied），本轮无法直接写 sysfs 背光 0；且蛋蛋视频通话进行中，测完没有把屏幕留在黑屏，而是恢复到测试前亮度。

等效测试（框架亮度置 0）：
- settings screen_brightness 20 → 0，cmd display get-brightness 读回 8.546e-4（面板最低），mWakefulness=Awake，系统保持唤醒解锁。
- 暗屏 screencap：PNG 4,227,660 字节，1200×2670，平均亮度 54.79，非黑像素 85.37%——与亮屏帧（54.76 / 85.23%）统计上无差异，合成器照常出帧。
- 暗屏 screenrecord 3 秒（720x1602，6 Mbps 上限）：MP4 661,505 字节，h264，360 帧 / 2.953s ≈ 122fps，实际码率 1.76 Mbps，与亮屏录制一致。
- 测完恢复 screen_brightness=20，读回 cmd 亮度 0.0187，与测试前 0.0190 一致。

结论：亮度归零不影响抓屏/编码（抓的是合成器帧，与背光无关），伪熄屏遥控原理成立。真 sysfs 背光 0 与框架亮度 0 的差别只在面板发光，Phase 1 守护进程以 root 运行时复测一次即可确认。

## 待测项

1. sysfs 背光写 0（真伪熄屏）下抓屏复测——需 root 守护或给 shell 授 su 后测，预期与本轮一致。
2. 锁屏画面表现——需蛋蛋配合解锁，预期只显示锁定状态、不绕锁（方案红线）。
3. iPhone 局域网直连的端到端延迟与码率——Phase 1 MVP 实测。
4. app_process 守护在 HyperOS 上的长驻稳定性（被杀/重启自愈）——Phase 1 实测。

## 卫生记录

抓取文件只走 /data/local/tmp 临时路径，未进相册；手机端文件拉回后立即删除，本地 /tmp/phase0 分析完已整目录删除。未改手机设置（亮度测试后恢复原值）、账号、防火墙，未部署任何守护进程。
