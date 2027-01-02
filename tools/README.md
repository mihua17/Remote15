# 联调与测试工具

- `sync_altstore.py`：从构建出的 `YueYao.ipa` 自动提取真实 `CFBundleIdentifier`、`version`、`buildVersion`、`minOSVersion` 与精确字节数，更新仓库根目录 `altstore.json` 并执行严格 JSON 结构校验、仓库一致性校验（`--check-repo`）、演练模式（`--dry-run`）与远程 HTTP `HEAD`（含 405 Range 回退）校验。
  - 同步示例：`python3 tools/sync_altstore.py --ipa dist/YueYao.ipa --tag v1.1.0 --notes "..."`
  - 演练校验：`python3 tools/sync_altstore.py --ipa dist/YueYao.ipa --dry-run --validate`
  - 仓库与远程校验：`python3 tools/sync_altstore.py --validate --check-repo --verify-remote`
- `test_sync_altstore.py`：`altstore.json` 结构/v1.1.0 一致性与 `sync_altstore.py`（`--dry-run`、IPA 提取、排序去重、非法字段拒绝、405 Range 回退）离线单测。
- `file_transfer_client.py`：v1.1.0 协议客户端（仅标准库），支持双向文件传输（列表/上传/下载/断点续传/超时保护/10MB+ 双向压测 + 并发视频流心跳保活验证）与锁屏连接/上滑/BACK 安全验证（绝不打印 IP、Token 或输入 PIN）。
- `test_file_transfer_client.py`：`file_transfer_client.py` 离线回环单测（上传/下载断点续传、SHA-256 校验、锁屏拒绝与传输卡死超时）。
- `test_client.py`：协议 v1 控屏测试客户端（仅标准库），验证 HMAC 握手、视频/音频流统计、ping/pong、画质与 30/60/90/120 fps 切换、单指/多点触控、整段文本提交、双向剪贴板与伪熄屏。
- `diag_bench.py`：高负载稳定性与重连基准工具（长稳 120fps+音频、快速重连、慢读背压、错误 Token 探测）。
- `TestDaemonTransport.java`：纯 JDK 17 守护端单测与回环集成测试（四级优先级写队列、视频关键帧感知丢帧、写卡死超时、非阻塞读帧器、锁屏限频器、文件传输安全路径/UTF-8 字节预算/原子重命名/过期 `.part` 清理与 `FileTransferSession` 全流程回环测试）。
- `test_file_transfer_rules.swift`：独立 Swift 单测，覆盖 iOS 端 `FileTransferRules` 文件名安全清洗、UTF-8 字节截断、SHA-256/偏移校验、续传速率计算与过期 `.part` 清理。
- `test_network_classifier.swift`：独立 Swift 单测，覆盖同局域网子网判定、缓存预判、诊断日志脱敏、悬浮工具栏布局与 v1.0.1 心跳/帧游标逻辑。
- `mock_server.py`：无手机协议握手 mock。
