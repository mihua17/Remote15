#!/usr/bin/env python3
"""Remote15 Phase 1 (M1) test client (Python stdlib only).

Connects to the Remote15 Android daemon over TCP, completes protocol v1
HMAC-SHA256 handshake, receives device-info, video-config, and H.264 Annex-B
video frames, checks ping/pong, and optionally injects tap/swipe/key events.
"""

import argparse
import base64
import hashlib
import hmac
import json
import select
import socket
import struct
import sys
import time

MAGIC = b"R1"
VERSION = 1

MSG_HELLO = 0x01
MSG_AUTH = 0x02
MSG_AUTH_RESULT = 0x03
MSG_DEVICE_INFO = 0x04
MSG_VIDEO_CONFIG = 0x10
MSG_VIDEO_FRAME = 0x11
MSG_TOUCH = 0x20
MSG_KEY = 0x21
MSG_PING = 0x30
MSG_PONG = 0x31
MSG_REQUEST_KEYFRAME = 0x32

TOUCH_DOWN = 0
TOUCH_MOVE = 1
TOUCH_UP = 2
KEY_DOWN = 0
KEY_UP = 1


def send_frame(sock: socket.socket, msg_type: int, payload: bytes = b"") -> None:
    header = MAGIC + bytes([VERSION, msg_type]) + struct.pack(">I", len(payload))
    sock.sendall(header + payload)


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("Connection closed by peer")
        buf.extend(chunk)
    return bytes(buf)


def read_frame(sock: socket.socket) -> tuple[int, bytes]:
    header = recv_exact(sock, 8)
    if header[:2] != MAGIC:
        raise ValueError(f"Invalid magic: {header[:2]!r}")
    if header[2] != VERSION:
        raise ValueError(f"Unsupported version: {header[2]}")
    msg_type = header[3]
    length = struct.unpack(">I", header[4:8])[0]
    payload = recv_exact(sock, length) if length > 0 else b""
    return msg_type, payload


def send_touch(sock: socket.socket, action: int, pointer_id: int, x: float, y: float) -> None:
    payload = struct.pack(">BBff", action, pointer_id, float(x), float(y))
    send_frame(sock, MSG_TOUCH, payload)


def send_tap(sock: socket.socket, x: float, y: float) -> None:
    send_touch(sock, TOUCH_DOWN, 0, x, y)
    time.sleep(0.05)
    send_touch(sock, TOUCH_UP, 0, x, y)


def send_swipe(sock: socket.socket, x1: float, y1: float, x2: float, y2: float, steps: int = 12, duration: float = 0.30) -> None:
    send_touch(sock, TOUCH_DOWN, 0, x1, y1)
    dt = duration / max(1, steps)
    for i in range(1, steps + 1):
        time.sleep(dt)
        t = i / steps
        send_touch(sock, TOUCH_MOVE, 0, x1 + (x2 - x1) * t, y1 + (y2 - y1) * t)
    send_touch(sock, TOUCH_UP, 0, x2, y2)


def send_key(sock: socket.socket, keycode: int) -> None:
    send_frame(sock, MSG_KEY, struct.pack(">IB", int(keycode), KEY_DOWN))
    time.sleep(0.05)
    send_frame(sock, MSG_KEY, struct.pack(">IB", int(keycode), KEY_UP))


def has_annexb_start_code(data: bytes) -> bool:
    return data.startswith(b"\x00\x00\x00\x01") or data.startswith(b"\x00\x00\x01")


def load_token(path: str) -> bytes:
    with open(path, "r", encoding="utf-8") as f:
        token = f.read().strip()
    if not token:
        raise ValueError(f"Token file is empty: {path}")
    return token.encode("utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description="Remote15 protocol v1 test client")
    parser.add_argument("--host", required=True, help="Daemon host/IP")
    parser.add_argument("--port", type=int, default=28183, help="Daemon TCP port (default: 28183)")
    parser.add_argument("--token-file", required=True, help="Path to pairing token file")
    parser.add_argument("--seconds", type=float, default=5.0, help="Streaming test duration in seconds")
    parser.add_argument("--tap", nargs=2, type=float, metavar=("X", "Y"), help="Inject tap at (X, Y) after 1s")
    parser.add_argument("--swipe", nargs=4, type=float, metavar=("X1", "Y1", "X2", "Y2"), help="Inject swipe after 1s")
    parser.add_argument("--key", type=int, metavar="CODE", help="Inject Android KeyEvent code after 1s")
    parser.add_argument("--request-keyframe", action="store_true", help="Send request-keyframe at t=2.5s")
    args = parser.parse_args()

    token = load_token(args.token_file)

    print(f"Connecting to {args.host}:{args.port} ...")
    with socket.create_connection((args.host, args.port), timeout=10.0) as sock:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

        # 1. Hello challenge
        msg_type, challenge = read_frame(sock)
        if msg_type != MSG_HELLO or len(challenge) != 32:
            print(f"ERROR: expected hello(32B), got type=0x{msg_type:02x} len={len(challenge)}", file=sys.stderr)
            return 1

        # 2. HMAC-SHA256 auth
        digest = hmac.new(token, challenge, hashlib.sha256).digest()
        send_frame(sock, MSG_AUTH, digest)

        # 3. Auth result
        msg_type, auth_res = read_frame(sock)
        if msg_type != MSG_AUTH_RESULT or len(auth_res) != 1:
            print(f"ERROR: expected auth-result(1B), got type=0x{msg_type:02x} len={len(auth_res)}", file=sys.stderr)
            return 1
        if auth_res[0] != 1:
            print("Auth FAILED (auth-result=0)", file=sys.stderr)
            return 2
        print("Auth OK (HMAC-SHA256 verified)")

        start_t = time.monotonic()
        end_t = start_t + args.seconds
        next_ping_t = start_t + 0.2
        ping_seq = 0
        pending_pings: dict[int, float] = {}
        pong_rtts_ms: list[float] = []

        action_done = False
        kf_req_done = False

        device_info = None
        video_config = None
        frames = 0
        keyframes = 0
        annexb_ok = 0
        video_bytes = 0
        first_frame_t = None

        while True:
            now = time.monotonic()
            if now >= end_t:
                break

            # Periodic ping every 2s (first ping at 0.2s)
            if now >= next_ping_t:
                ping_seq += 1
                pending_pings[ping_seq] = now
                send_frame(sock, MSG_PING, struct.pack(">I", ping_seq))
                next_ping_t = now + 2.0

            # Optional keyframe request
            if args.request_keyframe and not kf_req_done and (now - start_t) >= min(2.5, args.seconds * 0.5):
                send_frame(sock, MSG_REQUEST_KEYFRAME, b"")
                print(f"[t={now - start_t:.2f}s] Sent request-keyframe")
                kf_req_done = True

            # Optional input injection at t >= 1.0s
            if not action_done and (now - start_t) >= 1.0:
                if args.tap:
                    x, y = args.tap
                    print(f"[t={now - start_t:.2f}s] Sending tap ({x:.1f}, {y:.1f})")
                    send_tap(sock, x, y)
                if args.swipe:
                    x1, y1, x2, y2 = args.swipe
                    print(f"[t={now - start_t:.2f}s] Sending swipe ({x1:.1f}, {y1:.1f}) -> ({x2:.1f}, {y2:.1f})")
                    send_swipe(sock, x1, y1, x2, y2)
                if args.key is not None:
                    print(f"[t={now - start_t:.2f}s] Sending key code={args.key}")
                    send_key(sock, args.key)
                action_done = True

            wait_s = min(0.05, max(0.005, end_t - time.monotonic()))
            readable, _, _ = select.select([sock], [], [], wait_s)
            if not readable:
                continue

            sock.settimeout(5.0)
            msg_type, payload = read_frame(sock)

            if msg_type == MSG_DEVICE_INFO:
                device_info = json.loads(payload.decode("utf-8"))
                print(
                    "device-info: "
                    f"model={device_info.get('model')} "
                    f"size={device_info.get('width')}x{device_info.get('height')} "
                    f"rotation={device_info.get('rotation')} "
                    f"locked={device_info.get('locked')}"
                )
            elif msg_type == MSG_VIDEO_CONFIG:
                video_config = json.loads(payload.decode("utf-8"))
                sps_raw = base64.b64decode(video_config.get("sps", ""))
                pps_raw = base64.b64decode(video_config.get("pps", ""))
                sps_nal = (sps_raw[0] & 0x1F) if sps_raw else -1
                pps_nal = (pps_raw[0] & 0x1F) if pps_raw else -1
                print(
                    "video-config: "
                    f"codec={video_config.get('codec')} "
                    f"size={video_config.get('width')}x{video_config.get('height')} "
                    f"sps={len(sps_raw)}B(nal={sps_nal}) "
                    f"pps={len(pps_raw)}B(nal={pps_nal})"
                )
            elif msg_type == MSG_VIDEO_FRAME:
                if len(payload) < 9:
                    print(f"WARN: short video-frame payload ({len(payload)}B)", file=sys.stderr)
                    continue
                _pts_us, flags = struct.unpack(">QB", payload[:9])
                h264 = payload[9:]
                if first_frame_t is None:
                    first_frame_t = time.monotonic()
                frames += 1
                if flags & 1:
                    keyframes += 1
                if has_annexb_start_code(h264):
                    annexb_ok += 1
                video_bytes += len(h264)
            elif msg_type == MSG_PONG:
                if len(payload) == 4:
                    seq = struct.unpack(">I", payload)[0]
                    sent_at = pending_pings.pop(seq, None)
                    if sent_at is not None:
                        rtt_ms = (time.monotonic() - sent_at) * 1000.0
                        pong_rtts_ms.append(rtt_ms)
            else:
                # Ignore unknown or optional messages per protocol v1
                pass

        elapsed = max(0.001, time.monotonic() - start_t)
        fps = frames / elapsed
        mbps = (video_bytes * 8.0) / elapsed / 1_000_000.0
        avg_rtt = sum(pong_rtts_ms) / len(pong_rtts_ms) if pong_rtts_ms else -1.0

        print("--- Stream Stats ---")
        print(f"duration:  {elapsed:.2f} s")
        print(f"frames:    {frames} (keyframes={keyframes}, annexb_valid={annexb_ok}/{frames})")
        print(f"fps:       {fps:.2f}")
        print(f"bitrate:   {mbps:.2f} Mbps ({video_bytes} bytes)")
        if pong_rtts_ms:
            print(f"ping/pong: {len(pong_rtts_ms)}/{ping_seq} ok (avg RTT {avg_rtt:.2f} ms)")
        else:
            print(f"ping/pong: 0/{ping_seq} FAILED")

        ok = (
            device_info is not None
            and video_config is not None
            and frames > 0
            and keyframes > 0
            and len(pong_rtts_ms) >= 1
        )
        return 0 if ok else 3


if __name__ == "__main__":
    sys.exit(main())
