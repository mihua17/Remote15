# 联调与测试工具

- `sync_altstore.py`：从构建出的 `YueYao.ipa` 自动提取真实 `CFBundleIdentifier`、`version`、`buildVersion`、`minOSVersion` 与精确字节数，更新仓库根目录 `altstore.json` 并执行 JSON 结构与远程 HTTP `HEAD` 校验。
  - 同步示例：`python3 tools/sync_altstore.py --ipa dist/YueYao.ipa --tag v1.1.0 --notes "..."`
  - 远程校验：`python3 tools/sync_altstore.py --validate --verify-remote`
- `file_transfer_client.py`：v1.1.0 协议客户端（仅标准库），支持双向文件传输（列表/上传/下载/10MB+ 双向压测 + 并发视频流心跳保活验证 + 断点续传验证）与锁屏连接/上滑/BACK 安全验证（绝不打印 IP、Token 或输入 PIN）。
- `test_client.py`：协议 v1 控屏测试客户端（仅标准库），验证 HMAC 握手、视频/音频流统计、ping/pong、画质与 30/60/90/120 fps 切换、单指/多点触控、整段文本提交、双向剪贴板与伪熄屏。
- `diag_bench.py`：高负载稳定性与重连基准工具（长稳 120fps+音频、快速重连、慢读背压、错误 Token 探测）。
- `TestDaemonTransport.java`：纯 JDK 17 守护端单测（四级优先级写队列、视频关键帧感知丢帧、写卡死超时、非阻塞读帧器、锁屏限频器与文件传输安全路径/重命名/SHA-256 工具）。
- `test_network_classifier.swift`：独立 Swift 单测，覆盖同局域网子网判定、缓存预判、诊断日志脱敏、悬浮工具栏布局与 v1.0.1 心跳/帧游标逻辑。
- `mock_server.py`：无手机协议握手 mock。
