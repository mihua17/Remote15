#!/usr/bin/env python3
"""Remote15 mock 服务端：无手机时验证 iOS 端握手与帧解析。
用法: REMOTE15_TOKEN=test python3 mock_server.py [port]
只做 hello/auth/device-info，不推视频帧。token 从环境变量读，不写死在代码里。
"""
import hashlib, hmac, json, os, socket, struct, sys

MAGIC = b"R1"; VERSION = 1
MSG_HELLO, MSG_AUTH, MSG_AUTH_RESULT, MSG_DEVICE_INFO = 0x01, 0x02, 0x03, 0x04

def write_frame(conn, msg_type, payload):
    conn.sendall(MAGIC + bytes([VERSION, msg_type]) + struct.pack(">I", len(payload)) + payload)

def read_frame(conn):
    header = conn.recv(8)
    if len(header) < 8 or header[:2] != MAGIC or header[2] != VERSION:
        return None, b""
    length = struct.unpack(">I", header[4:8])[0]
    payload = b""
    while len(payload) < length:
        chunk = conn.recv(length - len(payload))
        if not chunk: break
        payload += chunk
    return header[3], payload

def main():
    token = os.environ.get("REMOTE15_TOKEN", "").encode()
    if not token:
        sys.exit("请先设置 REMOTE15_TOKEN 环境变量")
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 28183
    with socket.create_server(("127.0.0.1", port)) as server:
        print(f"mock server listening on 127.0.0.1:{port}")
        conn, addr = server.accept()
        with conn:
            challenge = os.urandom(32)
            write_frame(conn, MSG_HELLO, challenge)
            msg_type, payload = read_frame(conn)
            expected = hmac.new(token, challenge, hashlib.sha256).digest()
            ok = msg_type == MSG_AUTH and hmac.compare_digest(payload, expected)
            write_frame(conn, MSG_AUTH_RESULT, bytes([1 if ok else 0]))
            print("auth", "ok" if ok else "failed", "from", addr)
            if ok:
                info = json.dumps({"model": "mock-xiaomi15", "width": 1200,
                                   "height": 2664, "rotation": 0, "locked": False}).encode()
                write_frame(conn, MSG_DEVICE_INFO, info)

if __name__ == "__main__":
    main()
