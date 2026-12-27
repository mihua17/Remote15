# 联调工具
- `mock_server.py`：协议握手 mock。`REMOTE15_TOKEN=test python3 mock_server.py` 后用 iOS 端或 nc 验证。
- `test_client.py`：Phase 1 协议 v1 测试客户端（仅标准库），验证 HMAC 握手、视频流统计、ping/pong 及触摸/按键注入。用法：`python3 tools/test_client.py --host <phone-ip> --port 28183 --token-file .local-token --seconds 5`
