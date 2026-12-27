# 联调与测试工具

- `mock_server.py`：协议握手 mock。`REMOTE15_TOKEN=<your-token> python3 tools/mock_server.py` 后用 iOS 端或 nc 验证。
- `test_client.py`：协议 v1 测试客户端（仅标准库），验证 HMAC 握手、视频/音频流统计、ping/pong、画质与 30/60/90/120 fps 切换、单指/多点触控（`--pinch` / `--two-finger-swipe`）、整段文本提交（`--send-text`）、双向剪贴板（`--set-clipboard` / `--get-clipboard`）与伪熄屏。
  - 示例：`python3 tools/test_client.py --host <phone-lan-ip> --port 28183 --token-file .local-token --initial-quality native --initial-fps 120 --audio --seconds 5`
- `test_network_classifier.swift`：直接编译运行 `ios-client/Remote15/NetworkClassifier.swift` 的独立单测，覆盖同局域网子网判定决策表、Tailscale `100.x`、跨子网私有地址、无 Wi-Fi、daemon `lanIp` 交叉检查与分链路偏好隔离。
  - 示例：`swiftc ios-client/Remote15/NetworkClassifier.swift tools/test_network_classifier.swift -o build/test_network_classifier && ./build/test_network_classifier`
