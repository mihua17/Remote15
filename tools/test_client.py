#!/usr/bin/env python3
"""Remote15 (月遥 YueYao) protocol v1 test client (Python stdlib only).

Supports:
- HMAC-SHA256 handshake, device-info (with lanIp presence check), video-config, H.264 Annex-B stats
- Ping/pong RTT, request-keyframe, audio stream (0x12/0x13/0x36/0x37)
- Immediate post-auth set-quality/set-fps (--initial-quality, --initial-fps)
- Live quality tier switching (--quality-sequence native,720p,480p)
- Live fps tier switching (--fps-sequence 30,60,90,120) via 0x38 set-fps / 0x39 fps-state
- Single-touch tap/swipe, key injection, and real multi-touch 2-finger pinch / 2-finger swipe
- Whole-string UTF-8 text commit (0x22) and bidirectional clipboard (0x23/0x24/0x25)
- Brief pseudo screen-off verification with guaranteed restore (0x34/0x35)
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
MSG_AUDIO_CONFIG = 0x12
MSG_AUDIO_FRAME = 0x13
MSG_TOUCH = 0x20
MSG_KEY = 0x21
MSG_TEXT = 0x22
MSG_CLIPBOARD = 0x23
MSG_GET_CLIPBOARD = 0x24
MSG_CLIPBOARD_STATE = 0x25
MSG_PING = 0x30
MSG_PONG = 0x31
MSG_REQUEST_KEYFRAME = 0x32
MSG_SET_QUALITY = 0x33
MSG_SET_SCREEN_OFF = 0x34
MSG_SCREEN_OFF_STATE = 0x35
MSG_SET_AUDIO = 0x36
MSG_AUDIO_STATE = 0x37
MSG_SET_FPS = 0x38
MSG_FPS_STATE = 0x39

TOUCH_DOWN = 0
TOUCH_MOVE = 1
TOUCH_UP = 2
TOUCH_CANCEL = 3
KEY_DOWN = 0
KEY_UP = 1

QUALITY_PRESETS = {
    "native": {"width": 1200, "fps": 60, "bitrateBps": 14_000_000, "preset": "native"},
    "720p": {"width": 720, "fps": 60, "bitrateBps": 6_000_000, "preset": "720p"},
    "480p": {"width": 480, "fps": 60, "bitrateBps": 2_500_000, "preset": "480p"},
}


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


def send_pinch(
    sock: socket.socket,
    cx: float,
    cy: float,
    start_half: float,
    end_half: float,
    steps: int = 18,
    duration: float = 0.45,
) -> None:
    """Sends a real 2-finger pinch (pointerId 0 and 1 moving symmetrically along diagonal)."""
    dx0 = start_half * 0.7071
    dy0 = start_half * 0.7071
    send_touch(sock, TOUCH_DOWN, 0, cx - dx0, cy - dy0)
    time.sleep(0.025)
    send_touch(sock, TOUCH_DOWN, 1, cx + dx0, cy + dy0)
    dt = duration / max(1, steps)
    for i in range(1, steps + 1):
        time.sleep(dt)
        t = i / steps
        half = start_half + (end_half - start_half) * t
        dx = half * 0.7071
        dy = half * 0.7071
        send_touch(sock, TOUCH_MOVE, 0, cx - dx, cy - dy)
        send_touch(sock, TOUCH_MOVE, 1, cx + dx, cy + dy)
    time.sleep(0.03)
    dx1 = end_half * 0.7071
    dy1 = end_half * 0.7071
    send_touch(sock, TOUCH_UP, 1, cx + dx1, cy + dy1)
    time.sleep(0.025)
    send_touch(sock, TOUCH_UP, 0, cx - dx1, cy - dy1)


def send_two_finger_swipe(
    sock: socket.socket,
    x1: float,
    y1: float,
    x2: float,
    y2: float,
    spread: float = 160.0,
    steps: int = 14,
    duration: float = 0.35,
) -> None:
    """Sends a real 2-finger parallel swipe (pointerId 0 & 1 separated horizontally by spread)."""
    half = spread * 0.5
    send_touch(sock, TOUCH_DOWN, 0, x1 - half, y1)
    time.sleep(0.02)
    send_touch(sock, TOUCH_DOWN, 1, x1 + half, y1)
    dt = duration / max(1, steps)
    for i in range(1, steps + 1):
        time.sleep(dt)
        t = i / steps
        cx = x1 + (x2 - x1) * t
        cy = y1 + (y2 - y1) * t
        send_touch(sock, TOUCH_MOVE, 0, cx - half, cy)
        send_touch(sock, TOUCH_MOVE, 1, cx + half, cy)
    time.sleep(0.02)
    send_touch(sock, TOUCH_UP, 1, x2 + half, y2)
    time.sleep(0.02)
    send_touch(sock, TOUCH_UP, 0, x2 - half, y2)


def send_key(sock: socket.socket, keycode: int) -> None:
    send_frame(sock, MSG_KEY, struct.pack(">IB", int(keycode), KEY_DOWN))
    time.sleep(0.05)
    send_frame(sock, MSG_KEY, struct.pack(">IB", int(keycode), KEY_UP))


def send_text(sock: socket.socket, text: str) -> None:
    send_frame(sock, MSG_TEXT, text.encode("utf-8"))


def send_clipboard(sock: socket.socket, text: str) -> None:
    send_frame(sock, MSG_CLIPBOARD, text.encode("utf-8"))


def send_get_clipboard(sock: socket.socket) -> None:
    send_frame(sock, MSG_GET_CLIPBOARD, b"")


def send_quality(sock: socket.socket, preset_name: str, fps_override: int | None = None) -> None:
    cfg = dict(QUALITY_PRESETS[preset_name])
    if fps_override is not None:
        cfg["fps"] = int(fps_override)
    payload = json.dumps(cfg).encode("utf-8")
    send_frame(sock, MSG_SET_QUALITY, payload)


def send_fps(sock: socket.socket, fps: int) -> None:
    payload = json.dumps({"fps": int(fps)}).encode("utf-8")
    send_frame(sock, MSG_SET_FPS, payload)


def send_screen_off(sock: socket.socket, off: bool) -> None:
    send_frame(sock, MSG_SET_SCREEN_OFF, bytes([1 if off else 0]))


def send_audio(sock: socket.socket, enabled: bool) -> None:
    send_frame(sock, MSG_SET_AUDIO, bytes([1 if enabled else 0]))


def has_annexb_start_code(data: bytes) -> bool:
    return data.startswith(b"\x00\x00\x00\x01") or data.startswith(b"\x00\x00\x01")


def mask_ip(ip: str) -> str:
    parts = ip.split(".")
    if len(parts) == 4:
        return f"{parts[0]}.{parts[1]}.x.x"
    return "<masked>"


def load_token(path: str) -> bytes:
    with open(path, "r", encoding="utf-8") as f:
        token = f.read().strip()
    if not token:
        raise ValueError(f"Token file is empty: {path}")
    return token.encode("utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description="Remote15 (月遥) protocol v1 test client")
    parser.add_argument("--host", required=True, help="Daemon host/IP")
    parser.add_argument("--port", type=int, default=28183, help="Daemon TCP port (default: 28183)")
    parser.add_argument("--token-file", required=True, help="Path to pairing token file")
    parser.add_argument("--seconds", type=float, default=5.0, help="Streaming test duration in seconds")
    parser.add_argument("--initial-quality", choices=list(QUALITY_PRESETS.keys()), help="Send set-quality immediately after auth-result")
    parser.add_argument("--initial-fps", type=int, choices=[30, 60, 90, 120], help="Initial fps sent with --initial-quality (or via set-fps)")
    parser.add_argument("--tap", nargs=2, type=float, metavar=("X", "Y"), help="Inject tap at (X, Y) after 0.8s")
    parser.add_argument("--swipe", nargs=4, type=float, metavar=("X1", "Y1", "X2", "Y2"), help="Inject swipe after 0.8s")
    parser.add_argument(
        "--pinch",
        nargs=4,
        type=float,
        metavar=("CX", "CY", "START_HALF", "END_HALF"),
        help="Inject real 2-finger pinch centered at (CX, CY) from START_HALF to END_HALF radius",
    )
    parser.add_argument(
        "--two-finger-swipe",
        nargs=4,
        type=float,
        metavar=("X1", "Y1", "X2", "Y2"),
        help="Inject real 2-finger parallel swipe",
    )
    parser.add_argument("--key", type=int, metavar="CODE", help="Inject Android KeyEvent code after 0.8s")
    parser.add_argument("--send-text", help="Send whole UTF-8 string via 0x22 text after 0.8s")
    parser.add_argument("--set-clipboard", help="Push UTF-8 string to Android clipboard via 0x23 after 0.8s")
    parser.add_argument("--get-clipboard", action="store_true", help="Pull Android clipboard via 0x24 after 1.3s")
    parser.add_argument("--request-keyframe", action="store_true", help="Send request-keyframe midway")
    parser.add_argument(
        "--quality-sequence",
        help="Comma-separated quality presets to switch live (e.g. native,720p,480p); holds each tier for --tier-seconds",
    )
    parser.add_argument(
        "--fps-sequence",
        help="Comma-separated fps tiers to switch live via 0x38 set-fps (e.g. 30,60,90,120)",
    )
    parser.add_argument("--tier-seconds", type=float, default=4.0, help="Seconds per tier in --quality-sequence / --fps-sequence")
    parser.add_argument(
        "--pseudo-off-seconds",
        type=float,
        default=0.0,
        help="Briefly enable pseudo screen-off for N seconds (<=8s), verify frames, then restore immediately",
    )
    parser.add_argument(
        "--pseudo-off-set",
        choices=["on", "off"],
        help="Explicitly set persistent pseudo screen-off ON or OFF (does NOT auto-restore on disconnect)",
    )
    parser.add_argument(
        "--audio",
        action="store_true",
        help="Enable audio stream (0x36 set-audio=1) and report AAC frame count/bitrate/sample rate/size stats",
    )
    args = parser.parse_args()

    if args.pseudo_off_seconds > 8.0:
        print("ERROR: --pseudo-off-seconds capped at 8.0s for safety", file=sys.stderr)
        return 2

    quality_list: list[str] = []
    if args.quality_sequence:
        for item in args.quality_sequence.split(","):
            name = item.strip().lower()
            if name not in QUALITY_PRESETS:
                print(f"ERROR: unknown quality preset {name!r} (valid: {list(QUALITY_PRESETS)})", file=sys.stderr)
                return 2
            quality_list.append(name)

    fps_list: list[int] = []
    if args.fps_sequence:
        for item in args.fps_sequence.split(","):
            val = int(item.strip())
            if val not in (30, 60, 90, 120):
                print(f"ERROR: unsupported fps tier {val} (valid: 30,60,90,120)", file=sys.stderr)
                return 2
            fps_list.append(val)

    token = load_token(args.token_file)

    print(f"Connecting to target port {args.port} ...")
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

        # Send immediate post-auth initial quality/fps if requested (mirrors iOS client connect sequence)
        if args.initial_quality:
            send_quality(sock, args.initial_quality, fps_override=args.initial_fps)
            print(f"[t=0.00s] Sent initial set-quality preset={args.initial_quality} fps={args.initial_fps or 60}")
        elif args.initial_fps:
            send_fps(sock, args.initial_fps)
            print(f"[t=0.00s] Sent initial set-fps fps={args.initial_fps}")

        total_duration = args.seconds
        if quality_list:
            total_duration = max(total_duration, len(quality_list) * args.tier_seconds + 0.5)
        if fps_list:
            total_duration = max(total_duration, len(fps_list) * args.tier_seconds + 0.5)
        if args.pseudo_off_seconds > 0:
            total_duration = max(total_duration, args.pseudo_off_seconds + 3.0)

        start_t = time.monotonic()
        end_t = start_t + total_duration
        next_ping_t = start_t + 0.2
        ping_seq = 0
        pending_pings: dict[int, float] = {}
        pong_rtts_ms: list[float] = []

        action_done = False
        get_clip_done = False
        kf_req_done = False

        # Quality / FPS schedule
        next_q_idx = 0
        next_q_t = start_t + 0.25
        next_fps_idx = 0
        next_fps_t = start_t + 0.25
        tier_stats: list[dict] = []
        current_tier: dict | None = None

        # Pseudo-off schedule
        pseudo_on_sent = False
        pseudo_off_sent = False
        pseudo_set_sent = False
        pseudo_on_time = start_t + 1.0
        pseudo_restore_time = pseudo_on_time + args.pseudo_off_seconds
        pseudo_active = False
        pseudo_off_frames = 0
        pseudo_off_bytes = 0
        pseudo_states: list[dict] = []

        device_info = None
        video_config = None
        audio_config = None
        audio_state = None
        fps_states: list[dict] = []
        clipboard_states: list[dict] = []
        received_clipboard: list[str] = []

        frames = 0
        keyframes = 0
        annexb_ok = 0
        video_bytes = 0
        audio_frames = 0
        audio_bytes = 0
        audio_sizes: list[int] = []
        audio_start_t = None

        if args.audio:
            send_audio(sock, True)
            print("[t=0.00s] Sent set-audio ON")

        try:
            while True:
                now = time.monotonic()
                if now >= end_t:
                    break

                if now >= next_ping_t:
                    ping_seq += 1
                    pending_pings[ping_seq] = now
                    send_frame(sock, MSG_PING, struct.pack(">I", ping_seq))
                    next_ping_t = now + 2.0

                if args.request_keyframe and not kf_req_done and (now - start_t) >= min(2.5, total_duration * 0.5):
                    send_frame(sock, MSG_REQUEST_KEYFRAME, b"")
                    print(f"[t={now - start_t:.2f}s] Sent request-keyframe")
                    kf_req_done = True

                if quality_list and next_q_idx < len(quality_list) and now >= next_q_t:
                    preset_name = quality_list[next_q_idx]
                    send_quality(sock, preset_name, fps_override=args.initial_fps)
                    print(f"[t={now - start_t:.2f}s] Sent set-quality preset={preset_name}")
                    next_q_idx += 1
                    next_q_t = now + args.tier_seconds

                if fps_list and next_fps_idx < len(fps_list) and now >= next_fps_t:
                    fps_val = fps_list[next_fps_idx]
                    send_fps(sock, fps_val)
                    print(f"[t={now - start_t:.2f}s] Sent set-fps fps={fps_val}")
                    next_fps_idx += 1
                    next_fps_t = now + args.tier_seconds

                if args.pseudo_off_set and not pseudo_set_sent and (now - start_t) >= 0.4:
                    want = (args.pseudo_off_set == "on")
                    send_screen_off(sock, want)
                    print(f"[t={now - start_t:.2f}s] Sent persistent set-screen-off {'ON' if want else 'OFF'}")
                    pseudo_set_sent = True

                if args.pseudo_off_seconds > 0:
                    if not pseudo_on_sent and now >= pseudo_on_time:
                        send_screen_off(sock, True)
                        print(f"[t={now - start_t:.2f}s] Sent set-screen-off ON")
                        pseudo_on_sent = True
                    if pseudo_on_sent and not pseudo_off_sent and now >= pseudo_restore_time:
                        send_screen_off(sock, False)
                        print(f"[t={now - start_t:.2f}s] Sent set-screen-off OFF (restore)")
                        pseudo_off_sent = True

                if not action_done and (now - start_t) >= 0.8:
                    if args.tap:
                        x, y = args.tap
                        print(f"[t={now - start_t:.2f}s] Sending tap ({x:.1f}, {y:.1f})")
                        send_tap(sock, x, y)
                    if args.swipe:
                        x1, y1, x2, y2 = args.swipe
                        print(f"[t={now - start_t:.2f}s] Sending swipe ({x1:.1f}, {y1:.1f}) -> ({x2:.1f}, {y2:.1f})")
                        send_swipe(sock, x1, y1, x2, y2)
                    if args.pinch:
                        cx, cy, sh, eh = args.pinch
                        print(f"[t={now - start_t:.2f}s] Sending 2-finger pinch center=({cx:.1f},{cy:.1f}) half={sh:.1f}->{eh:.1f}")
                        send_pinch(sock, cx, cy, sh, eh)
                    if args.two_finger_swipe:
                        x1, y1, x2, y2 = args.two_finger_swipe
                        print(f"[t={now - start_t:.2f}s] Sending 2-finger swipe ({x1:.1f},{y1:.1f})->({x2:.1f},{y2:.1f})")
                        send_two_finger_swipe(sock, x1, y1, x2, y2)
                    if args.key is not None:
                        print(f"[t={now - start_t:.2f}s] Sending key code={args.key}")
                        send_key(sock, args.key)
                    if args.set_clipboard is not None:
                        print(f"[t={now - start_t:.2f}s] Sending clipboard ({len(args.set_clipboard)} chars)")
                        send_clipboard(sock, args.set_clipboard)
                    if args.send_text is not None:
                        print(f"[t={now - start_t:.2f}s] Sending commit-text ({len(args.send_text)} chars)")
                        send_text(sock, args.send_text)
                    action_done = True

                if args.get_clipboard and not get_clip_done and (now - start_t) >= 1.4:
                    print(f"[t={now - start_t:.2f}s] Sending get-clipboard")
                    send_get_clipboard(sock)
                    get_clip_done = True

                wait_s = min(0.05, max(0.005, end_t - time.monotonic()))
                readable, _, _ = select.select([sock], [], [], wait_s)
                if not readable:
                    continue

                sock.settimeout(5.0)
                msg_type, payload = read_frame(sock)

                if msg_type == MSG_DEVICE_INFO:
                    device_info = json.loads(payload.decode("utf-8"))
                    has_lan = bool(device_info.get("lanIp"))
                    raw_lan_ips = device_info.get("lanIps")
                    masked_list = [mask_ip(ip) for ip in raw_lan_ips] if isinstance(raw_lan_ips, list) else None
                    print(
                        "device-info: "
                        f"model={device_info.get('model')} "
                        f"size={device_info.get('width')}x{device_info.get('height')} "
                        f"rotation={device_info.get('rotation')} "
                        f"hz={device_info.get('displayRefreshRate')} "
                        f"targetFps={device_info.get('targetFps')} "
                        f"supportedFps={device_info.get('supportedFps')} "
                        f"locked={device_info.get('locked')} "
                        f"lanIp={'<present>/' + str(device_info.get('lanPrefixLen', '')) if has_lan else 'none'} "
                        f"lanIps={masked_list} "
                        f"screenOff={device_info.get('screenOff')}({device_info.get('screenOffMethod')})"
                    )
                elif msg_type == MSG_VIDEO_CONFIG:
                    if current_tier is not None:
                        current_tier["end_t"] = time.monotonic()
                        tier_stats.append(current_tier)
                    video_config = json.loads(payload.decode("utf-8"))
                    sps_raw = base64.b64decode(video_config.get("sps", ""))
                    pps_raw = base64.b64decode(video_config.get("pps", ""))
                    sps_nal = (sps_raw[0] & 0x1F) if sps_raw else -1
                    pps_nal = (pps_raw[0] & 0x1F) if pps_raw else -1
                    size_str = f"{video_config.get('width')}x{video_config.get('height')}"
                    fps_cfg = video_config.get("fps")
                    print(
                        "video-config: "
                        f"codec={video_config.get('codec')} "
                        f"size={size_str} "
                        f"fps={fps_cfg} "
                        f"sps={len(sps_raw)}B(nal={sps_nal}) "
                        f"pps={len(pps_raw)}B(nal={pps_nal})"
                    )
                    current_tier = {
                        "size": size_str,
                        "target_fps": fps_cfg,
                        "start_t": time.monotonic(),
                        "end_t": None,
                        "frames": 0,
                        "keyframes": 0,
                        "bytes": 0,
                    }
                elif msg_type == MSG_VIDEO_FRAME:
                    if len(payload) < 9:
                        continue
                    _pts_us, flags = struct.unpack(">QB", payload[:9])
                    h264 = payload[9:]
                    frames += 1
                    is_kf = (flags & 1) != 0
                    if is_kf:
                        keyframes += 1
                    if has_annexb_start_code(h264):
                        annexb_ok += 1
                    video_bytes += len(h264)
                    if current_tier is not None:
                        current_tier["frames"] += 1
                        if is_kf:
                            current_tier["keyframes"] += 1
                        current_tier["bytes"] += len(h264)
                    if pseudo_active:
                        pseudo_off_frames += 1
                        pseudo_off_bytes += len(h264)
                elif msg_type == MSG_FPS_STATE:
                    fst = json.loads(payload.decode("utf-8"))
                    fps_states.append(fst)
                    print(
                        "fps-state: "
                        f"targetFps={fst.get('targetFps')} "
                        f"size={fst.get('width')}x{fst.get('height')} "
                        f"ok={fst.get('ok')} detail={fst.get('detail', '')}"
                    )
                elif msg_type == MSG_CLIPBOARD:
                    txt = payload.decode("utf-8", errors="replace")
                    received_clipboard.append(txt)
                    print(f"clipboard(S->C): len={len(txt)} text={txt!r}")
                elif msg_type == MSG_CLIPBOARD_STATE:
                    cst = json.loads(payload.decode("utf-8"))
                    clipboard_states.append(cst)
                    print(
                        "clipboard-state: "
                        f"direction={cst.get('direction')} ok={cst.get('ok')} "
                        f"length={cst.get('length')} detail={cst.get('detail', '')}"
                    )
                elif msg_type == MSG_AUDIO_CONFIG:
                    audio_config = json.loads(payload.decode("utf-8"))
                    asc_len = len(base64.b64decode(audio_config["asc"])) if audio_config.get("asc") else 0
                    print(
                        "audio-config: "
                        f"codec={audio_config.get('codec')} "
                        f"sampleRate={audio_config.get('sampleRate')} "
                        f"channels={audio_config.get('channels')} "
                        f"bitrateBps={audio_config.get('bitrateBps')} "
                        f"asc={asc_len}B"
                    )
                elif msg_type == MSG_AUDIO_FRAME:
                    if len(payload) < 8:
                        continue
                    aac = payload[8:]
                    if audio_start_t is None:
                        audio_start_t = time.monotonic()
                    audio_frames += 1
                    audio_bytes += len(aac)
                    audio_sizes.append(len(aac))
                elif msg_type == MSG_AUDIO_STATE:
                    audio_state = json.loads(payload.decode("utf-8"))
                    print(
                        "audio-state: "
                        f"enabled={audio_state.get('enabled')} "
                        f"ok={audio_state.get('ok')} "
                        f"detail={audio_state.get('detail', '')}"
                    )
                elif msg_type == MSG_SCREEN_OFF_STATE:
                    st = json.loads(payload.decode("utf-8"))
                    pseudo_states.append(st)
                    pseudo_active = bool(st.get("off", False))
                    print(
                        "screen-off-state: "
                        f"off={st.get('off')} method={st.get('method')} "
                        f"ok={st.get('ok')} detail={st.get('detail', '')}"
                    )
                elif msg_type == MSG_PONG:
                    if len(payload) == 4:
                        seq = struct.unpack(">I", payload)[0]
                        sent_at = pending_pings.pop(seq, None)
                        if sent_at is not None:
                            pong_rtts_ms.append((time.monotonic() - sent_at) * 1000.0)
        finally:
            if pseudo_on_sent and not pseudo_off_sent:
                try:
                    send_screen_off(sock, False)
                    print("Safety restore: sent set-screen-off OFF in finally")
                except OSError:
                    pass

        if current_tier is not None:
            current_tier["end_t"] = time.monotonic()
            tier_stats.append(current_tier)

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

        if len(tier_stats) > 1 or quality_list or fps_list:
            print("--- Per-Config Tier Stats ---")
            for idx, t in enumerate(tier_stats, 1):
                dur = max(0.001, (t["end_t"] or time.monotonic()) - t["start_t"])
                tfps = t["frames"] / dur
                tmbps = (t["bytes"] * 8.0) / dur / 1_000_000.0
                print(
                    f"  tier#{idx} {t['size']} @{t['target_fps']}fps: {t['frames']} frames "
                    f"(kf={t['keyframes']}) in {dur:.2f}s -> {tfps:.2f} fps, {tmbps:.2f} Mbps"
                )

        if args.audio:
            print("--- Audio Stats ---")
            a_dur = max(0.001, time.monotonic() - (audio_start_t or start_t))
            a_kbps = (audio_bytes * 8.0) / a_dur / 1000.0
            a_fps = audio_frames / a_dur
            min_sz = min(audio_sizes) if audio_sizes else 0
            max_sz = max(audio_sizes) if audio_sizes else 0
            avg_sz = (audio_bytes / audio_frames) if audio_frames else 0.0
            print(f"  audio_state:  {audio_state}")
            print(f"  audio_config: {audio_config}")
            print(f"  audio_frames: {audio_frames} ({a_fps:.2f} pkt/s over {a_dur:.2f}s)")
            print(f"  audio_bitrate:{a_kbps:.2f} kbps ({audio_bytes} bytes)")
            print(f"  aac_au_bytes: min={min_sz}B avg={avg_sz:.1f}B max={max_sz}B")

        if args.pseudo_off_seconds > 0:
            print("--- Pseudo Screen-Off Test ---")
            print(f"  states={pseudo_states}")
            print(f"  frames_while_off={pseudo_off_frames} ({pseudo_off_bytes} bytes)")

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
