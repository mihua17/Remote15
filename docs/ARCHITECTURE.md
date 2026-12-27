# 架构速览

见上级目录《技术方案.md》全文。要点：
- 单 TCP 端口 28183 多路复用：视频 / 控制 / 剪贴板 / 心跳一条连接。
- 安卓：Capture（虚拟显示/SurfaceControl，降级 MediaProjection）→ MediaCodec H.264 → Session。
- 注入：InputManager.injectInputEvent 与 uinput 二选一，Phase 0 实测。
- iOS：VideoToolbox 解码，AVSampleBufferDisplayLayer 渲染（MVP），触摸坐标 letterbox 映射。
- 安全：只监听局域网+Tailscale，token HMAC 鉴权，绝不公网裸奔，锁屏不绕过。
