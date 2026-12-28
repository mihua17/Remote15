#!/usr/bin/env python3
"""YueYao (月遥) protocol v1 diagnostic & verification benchmark client.

Reads pairing token strictly from a runtime file (default: .local-token).
Never prints tokens or unmasked host IP addresses.

Modes:
  sustained   - Auth, time device-info, stream native@120+audio (or custom), 1s ping/pong RTT stats
  reconnect   - N rapid disconnect/reconnect cycles (clean / rst / zombie / mixed), report every device-info latency
  slow-read   - Force socket backpressure via read pause or read throttling, measure pong/recovery & fresh connect
  wrong-token - Verify invalid HMAC token is rejected and daemon remains healthy
"""

import argparse
import hashlib
import hmac
import json
import math
import os
import select
import socket
import struct
import subprocess
import sys
import time
from typing import Any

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
MSG_PING = 0x30
MSG_PONG = 0x31
MSG_REQUEST_KEYFRAME = 0x32
MSG_SET_QUALITY = 0x33
MSG_SCREEN_OFF_STATE = 0x35
MSG_SET_AUDIO = 0x36
MSG_AUDIO_STATE = 0x37
MSG_SET_FPS = 0x38
MSG_FPS_STATE = 0x39
MSG_STATS = 0x3F

TOUCH_DOWN = 0
TOUCH_MOVE = 1
TOUCH_UP = 2

QUALITY_PRESETS = {
    "native": {"width": 1200, "fps": 120, "bitrateBps": 14_000_000, "preset": "native"},
    "720p": {"width": 720, "fps": 60, "bitrateBps": 6_000_000, "preset": "720p"},
    "480p": {"width": 480, "fps": 60, "bitrateBps": 2_500_000, "preset": "480p"},
}


def mask_ip(ip: str) -> str:
    parts = ip.strip().split(".")
    if len(parts) == 4 and all(p.isdigit() for p in parts):
        if parts[0] == "192" and parts[1] == "168":
            return f"192.168.{parts[2]}.x"
        if parts[0] == "100":
            return "100.x.x.x"
        return f"{parts[0]}.{parts[1]}.x.x"
    return "<masked-host>"


def resolve_host(args: argparse.Namespace) -> tuple[str, str]:
    """Resolves target IP at runtime without echoing real IPs into CLI args or logs."""
    if args.host:
        return args.host.strip(), f"explicit({mask_ip(args.host)})"
    if args.host_from_adb_lan:
        out = subprocess.check_output(
            ["adb", "shell", "ip -4 -o addr show wlan0"],
            text=True,
            timeout=10,
        )
        for token in out.split():
            if "/" in token and token[0].isdigit():
                ip = token.split("/", 1)[0]
                return ip, f"adb-wlan0({mask_ip(ip)})"
        raise RuntimeError("Could not resolve wlan0 IPv4 via adb")
    if args.host_from_tailscale:
        ts_exe = args.tailscale_bin
        out = subprocess.check_output([ts_exe, "status", "--json"], text=True, timeout=10)
        data = json.loads(out)
        want = args.host_from_tailscale.lower()
        for peer in data.get("Peer", {}).values():
            host_name = (peer.get("HostName") or "").lower()
            dns_name = (peer.get("DNSName") or "").lower()
            if want == host_name or dns_name.startswith(want + "."):
                for ip in peer.get("TailscaleIPs", []):
                    if "." in ip:
                        return ip, f"tailscale:{peer.get('HostName')}({mask_ip(ip)})"
        raise RuntimeError(f"Tailscale peer not found: {args.host_from_tailscale}")
    raise ValueError("Must specify --host, --host-from-adb-lan, or --host-from-tailscale")


def load_token(path: str) -> bytes:
    with open(path, "r", encoding="utf-8") as f:
        tok = f.read().strip()
    if not tok:
        raise ValueError(f"Empty token file: {path}")
    return tok.encode("utf-8")


def encode_frame(msg_type: int, payload: bytes = b"") -> bytes:
    return MAGIC + bytes([VERSION, msg_type]) + struct.pack(">I", len(payload)) + payload


def send_frame(sock: socket.socket, msg_type: int, payload: bytes = b"") -> None:
    sock.sendall(encode_frame(msg_type, payload))


def send_quality(sock: socket.socket, preset: str, fps: int | None = None) -> None:
    cfg = dict(QUALITY_PRESETS[preset])
    if fps is not None:
        cfg["fps"] = int(fps)
    send_frame(sock, MSG_SET_QUALITY, json.dumps(cfg).encode("utf-8"))


def send_audio(sock: socket.socket, enabled: bool) -> None:
    send_frame(sock, MSG_SET_AUDIO, bytes([1 if enabled else 0]))


def send_touch(sock: socket.socket, action: int, pointer_id: int, x: float, y: float) -> None:
    send_frame(sock, MSG_TOUCH, struct.pack(">BBff", action, pointer_id, float(x), float(y)))


def send_gentle_swipe_step_schedule(
    direction_down: bool,
    width: int,
    height: int,
    start_t: float,
    steps: int = 8,
    duration: float = 0.24,
) -> list[tuple[float, int, float, float]]:
    cx = width * 0.50
    y_top = height * 0.35
    y_bot = height * 0.72
    y1, y2 = (y_top, y_bot) if direction_down else (y_bot, y_top)
    ev: list[tuple[float, int, float, float]] = [(start_t, TOUCH_DOWN, cx, y1)]
    for i in range(1, steps + 1):
        t = i / steps
        ev.append((start_t + duration * t, TOUCH_MOVE, cx, y1 + (y2 - y1) * t))
    ev.append((start_t + duration + 0.01, TOUCH_UP, cx, y2))
    return ev


class FrameReader:
    """Non-blocking-friendly incremental frame parser for protocol v1."""

    def __init__(self, sock: socket.socket):
        self.sock = sock
        self.buf = bytearray()
        self.bytes_read = 0

    def recv_some(self, max_bytes: int = 65536) -> int:
        chunk = self.sock.recv(max_bytes)
        if not chunk:
            raise EOFError("Peer closed socket (EOF)")
        self.buf.extend(chunk)
        self.bytes_read += len(chunk)
        return len(chunk)

    def pop_frame(self) -> tuple[int, bytes] | None:
        if len(self.buf) < 8:
            return None
        if self.buf[0:2] != MAGIC:
            raise ValueError(f"Bad magic: {bytes(self.buf[0:2])!r}")
        if self.buf[2] != VERSION:
            raise ValueError(f"Bad version: {self.buf[2]}")
        msg_type = self.buf[3]
        length = struct.unpack(">I", self.buf[4:8])[0]
        if length > 16 * 1024 * 1024:
            raise ValueError(f"Invalid frame length: {length}")
        if len(self.buf) < 8 + length:
            return None
        payload = bytes(self.buf[8 : 8 + length])
        del self.buf[: 8 + length]
        return msg_type, payload

    def read_frame_timeout(self, timeout_s: float) -> tuple[int, bytes]:
        deadline = time.monotonic() + timeout_s
        while True:
            frame = self.pop_frame()
            if frame is not None:
                return frame
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"Timed out after {timeout_s:.2f}s waiting for frame")
            r, _, _ = select.select([self.sock], [], [], min(rem, 0.25))
            if r:
                self.recv_some()


def percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    s = sorted(values)
    idx = (len(s) - 1) * (p / 100.0)
    lo = math.floor(idx)
    hi = math.ceil(idx)
    if lo == hi:
        return s[lo]
    return s[lo] + (s[hi] - s[lo]) * (idx - lo)


def connect_and_auth(
    host: str,
    port: int,
    token: bytes,
    connect_timeout: float = 8.0,
    device_info_timeout: float = 8.0,
    expect_device_info: bool = True,
) -> tuple[socket.socket, FrameReader, dict[str, Any]]:
    t0 = time.monotonic()
    sock = socket.create_connection((host, port), timeout=connect_timeout)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    t_conn = time.monotonic()
    reader = FrameReader(sock)

    mtype, challenge = reader.read_frame_timeout(connect_timeout)
    if mtype != MSG_HELLO or len(challenge) != 32:
        sock.close()
        raise RuntimeError(f"Expected HELLO(32B), got 0x{mtype:02x} len={len(challenge)}")
    t_hello = time.monotonic()

    digest = hmac.new(token, challenge, hashlib.sha256).digest()
    send_frame(sock, MSG_AUTH, digest)

    mtype, auth_res = reader.read_frame_timeout(connect_timeout)
    if mtype != MSG_AUTH_RESULT or len(auth_res) != 1:
        sock.close()
        raise RuntimeError(f"Expected AUTH_RESULT(1B), got 0x{mtype:02x} len={len(auth_res)}")
    t_auth = time.monotonic()
    auth_ok = auth_res[0] == 1

    timings: dict[str, Any] = {
        "connect_ms": (t_conn - t0) * 1000.0,
        "hello_ms": (t_hello - t_conn) * 1000.0,
        "auth_ms": (t_auth - t_hello) * 1000.0,
        "auth_ok": auth_ok,
        "device_info_ms": None,
        "device_info": None,
        "extra_frames": [],
    }
    if not auth_ok or not expect_device_info:
        return sock, reader, timings

    deadline = time.monotonic() + device_info_timeout
    while time.monotonic() < deadline:
        rem = max(0.01, deadline - time.monotonic())
        try:
            mt, pl = reader.read_frame_timeout(rem)
        except TimeoutError:
            break
        if mt == MSG_DEVICE_INFO:
            timings["device_info_ms"] = (time.monotonic() - t_auth) * 1000.0
            timings["device_info"] = json.loads(pl.decode("utf-8"))
            break
        if mt == MSG_PING:
            try:
                send_frame(sock, MSG_PONG, pl)
            except OSError:
                pass
        timings["extra_frames"].append((mt, pl))

    return sock, reader, timings


def close_socket_mode(sock: socket.socket, mode: str) -> None:
    if mode == "rst":
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        except OSError:
            pass
    try:
        sock.close()
    except OSError:
        pass


def cmd_sustained(args: argparse.Namespace, host: str, label: str, token: bytes) -> int:
    print(f"[sustained] target={label} port={args.port} preset={args.preset} fps={args.fps} "
          f"audio={args.audio} duration={args.seconds}s ping_interval={args.ping_interval}s "
          f"motion={args.motion_swipes}")
    sock, reader, timings = connect_and_auth(
        host, args.port, token,
        device_info_timeout=args.device_info_timeout,
    )
    try:
        if not timings["auth_ok"]:
            print("FAIL: auth rejected")
            return 2
        print(f"  handshake: connect={timings['connect_ms']:.1f}ms hello={timings['hello_ms']:.1f}ms "
              f"auth={timings['auth_ms']:.1f}ms device_info={timings['device_info_ms']}")
        if timings["device_info"] is None:
            print(f"FAIL: device-info did NOT arrive within {args.device_info_timeout}s!")
            return 3

        di = timings["device_info"]
        disp_w = int(di.get("width", 1200))
        disp_h = int(di.get("height", 2670))
        lan_ips = di.get("lanIps") or []
        print(f"  device-info: model={di.get('model')} {disp_w}x{disp_h} hz={di.get('displayRefreshRate')} "
              f"locked={di.get('locked')} lanIps={[mask_ip(x) for x in lan_ips]} "
              f"screenOff={di.get('screenOff')}({di.get('screenOffMethod')})")

        send_quality(sock, args.preset, fps=args.fps)
        if args.audio:
            send_audio(sock, True)
        send_frame(sock, MSG_REQUEST_KEYFRAME, b"")

        start_t = time.monotonic()
        end_t = start_t + args.seconds
        next_ping_t = start_t + args.ping_interval
        next_report_t = start_t + args.report_interval
        next_swipe_t = start_t + 1.5
        swipe_dir_down = False
        pending_touches: list[tuple[float, int, float, float]] = []

        ping_seq = 0
        pending_pings: dict[int, float] = {}
        rtts_ms: list[float] = []
        last_pong_t = start_t
        max_pong_gap_s = 0.0
        last_rx_t = start_t

        v_frames = 0
        v_keyframes = 0
        v_bytes = 0
        a_frames = 0
        a_bytes = 0
        last_stats_payload: dict[str, Any] | None = None
        video_cfg = None
        audio_cfg = None
        audio_state = None
        death_reason = None

        # Interval counters
        iv_start = start_t
        iv_vframes = 0
        iv_vbytes = 0
        iv_aframes = 0
        iv_rtts: list[float] = []

        while True:
            now = time.monotonic()
            if now >= end_t:
                break

            pong_gap = now - last_pong_t
            if pong_gap > max_pong_gap_s:
                max_pong_gap_s = pong_gap

            if now >= next_ping_t:
                ping_seq += 1
                pending_pings[ping_seq] = now
                try:
                    send_frame(sock, MSG_PING, struct.pack(">I", ping_seq))
                except OSError as e:
                    death_reason = f"send PING failed at t={now - start_t:.2f}s: {e}"
                    break
                next_ping_t += args.ping_interval
                if next_ping_t < now:
                    next_ping_t = now + args.ping_interval

            if args.motion_swipes and not di.get("locked"):
                if not pending_touches and now >= next_swipe_t:
                    pending_touches = send_gentle_swipe_step_schedule(
                        swipe_dir_down, disp_w, disp_h, now
                    )
                    swipe_dir_down = not swipe_dir_down
                    next_swipe_t = now + args.swipe_interval
                while pending_touches and pending_touches[0][0] <= now:
                    _, act, tx, ty = pending_touches.pop(0)
                    try:
                        send_touch(sock, act, 0, tx, ty)
                    except OSError as e:
                        death_reason = f"send TOUCH failed at t={now - start_t:.2f}s: {e}"
                        break
                if death_reason:
                    break

            if now >= next_report_t:
                dt = max(0.001, now - iv_start)
                ifps = iv_vframes / dt
                imbps = (iv_vbytes * 8.0) / dt / 1_000_000.0
                iafps = iv_aframes / dt
                irtt = (f"avg={sum(iv_rtts)/len(iv_rtts):.1f}ms max={max(iv_rtts):.1f}ms (n={len(iv_rtts)})"
                        if iv_rtts else f"NONE (pong_age={now - last_pong_t:.2f}s)")
                drop_str = ""
                if last_stats_payload:
                    drop_str = (f" srvDropped={last_stats_payload.get('droppedVideoFrames', 0)}"
                                f" qLen={last_stats_payload.get('videoQueueLen', 0)}")
                print(f"  [t={now - start_t:6.1f}s] video={ifps:5.1f}fps {imbps:5.2f}Mbps "
                      f"audio={iafps:4.1f}pkt/s rtt={irtt}{drop_str}", flush=True)
                iv_start = now
                iv_vframes = 0
                iv_vbytes = 0
                iv_aframes = 0
                iv_rtts = []
                next_report_t += args.report_interval

            wait_s = min(0.02, max(0.002, end_t - time.monotonic()))
            had_buffered = len(reader.buf) > 0
            r, _, _ = select.select([sock], [], [], 0.0 if had_buffered else wait_s)
            if r:
                try:
                    reader.recv_some(131072)
                except (EOFError, OSError) as e:
                    death_reason = f"recv ended at t={time.monotonic() - start_t:.2f}s: {e}"
                    break
            elif not had_buffered:
                continue

            rx_now = time.monotonic()
            last_rx_t = rx_now
            popped_any = False
            while True:
                fr = reader.pop_frame()
                if fr is None:
                    break
                popped_any = True
                mt, pl = fr
                if mt == MSG_VIDEO_CONFIG:
                    video_cfg = json.loads(pl.decode("utf-8"))
                    print(f"  [t={rx_now - start_t:6.2f}s] video-config: {video_cfg.get('codec')} "
                          f"{video_cfg.get('width')}x{video_cfg.get('height')} @{video_cfg.get('fps')}fps",
                          flush=True)
                elif mt == MSG_VIDEO_FRAME:
                    if len(pl) >= 9:
                        v_frames += 1
                        iv_vframes += 1
                        if (pl[8] & 1) != 0:
                            v_keyframes += 1
                        sz = len(pl) - 9
                        v_bytes += sz
                        iv_vbytes += sz
                elif mt == MSG_AUDIO_CONFIG:
                    audio_cfg = json.loads(pl.decode("utf-8"))
                    print(f"  [t={rx_now - start_t:6.2f}s] audio-config: {audio_cfg.get('codec')} "
                          f"{audio_cfg.get('sampleRate')}Hz {audio_cfg.get('channels')}ch", flush=True)
                elif mt == MSG_AUDIO_FRAME:
                    if len(pl) > 8:
                        a_frames += 1
                        iv_aframes += 1
                        a_bytes += len(pl) - 8
                elif mt == MSG_AUDIO_STATE:
                    audio_state = json.loads(pl.decode("utf-8"))
                    print(f"  [t={rx_now - start_t:6.2f}s] audio-state: {audio_state}", flush=True)
                elif mt == MSG_FPS_STATE:
                    fst = json.loads(pl.decode("utf-8"))
                    print(f"  [t={rx_now - start_t:6.2f}s] fps-state: {fst}", flush=True)
                elif mt == MSG_PING:
                    # Echo server ping with pong (mirrors iOS ConnectionManager behavior)
                    try:
                        send_frame(sock, MSG_PONG, pl)
                    except OSError:
                        pass
                elif mt == MSG_PONG:
                    last_pong_t = rx_now
                    if len(pl) == 4:
                        seq = struct.unpack(">I", pl)[0]
                        sent_at = pending_pings.pop(seq, None)
                        if sent_at is not None:
                            rtt = (rx_now - sent_at) * 1000.0
                            rtts_ms.append(rtt)
                            iv_rtts.append(rtt)
                elif mt == MSG_STATS:
                    try:
                        last_stats_payload = json.loads(pl.decode("utf-8"))
                    except Exception:
                        pass
            if not popped_any and not r:
                # Partial frame buffered; wait briefly for rest of frame instead of busy-spinning
                r2, _, _ = select.select([sock], [], [], wait_s)
                if r2:
                    try:
                        reader.recv_some(131072)
                    except (EOFError, OSError) as e:
                        death_reason = f"recv ended at t={time.monotonic() - start_t:.2f}s: {e}"
                        break

        elapsed = max(0.001, time.monotonic() - start_t)
        final_gap = time.monotonic() - last_pong_t
        max_pong_gap_s = max(max_pong_gap_s, final_gap)

        print("=== SUSTAINED SUMMARY ===")
        print(f"  status:         {'SURVIVED' if death_reason is None else 'DIED: ' + death_reason}")
        print(f"  elapsed:        {elapsed:.2f} s")
        print(f"  device_info_ms: {timings['device_info_ms']:.2f} ms")
        print(f"  video:          {v_frames} frames (kf={v_keyframes}), {v_frames/elapsed:.2f} fps, "
              f"{v_bytes} bytes ({(v_bytes*8.0)/elapsed/1e6:.2f} Mbps)")
        print(f"  audio:          {a_frames} frames ({a_frames/elapsed:.2f} pkt/s), "
              f"{a_bytes} bytes ({(a_bytes*8.0)/elapsed/1e3:.2f} kbps) state={audio_state}")
        if rtts_ms:
            print(f"  pong_rtt_ms:    recv={len(rtts_ms)}/{ping_seq} "
                  f"min={min(rtts_ms):.2f} avg={sum(rtts_ms)/len(rtts_ms):.2f} "
                  f"p95={percentile(rtts_ms, 95):.2f} max={max(rtts_ms):.2f} "
                  f"max_pong_gap={max_pong_gap_s:.2f}s")
        else:
            print(f"  pong_rtt_ms:    recv=0/{ping_seq} FAILED max_pong_gap={max_pong_gap_s:.2f}s")
        if last_stats_payload:
            print(f"  daemon_stats:   {last_stats_payload}")

        ok = (
            death_reason is None
            and video_cfg is not None
            and v_frames > 0
            and len(rtts_ms) >= max(1, int(ping_seq * 0.8))
            and max_pong_gap_s < 5.5
        )
        return 0 if ok else 4
    finally:
        close_socket_mode(sock, "clean")


def cmd_reconnect(args: argparse.Namespace, host: str, label: str, token: bytes) -> int:
    print(f"[reconnect] target={label} port={args.port} cycles={args.cycles} mode={args.mode} "
          f"stream_hold={args.hold_seconds}s")
    di_latencies: list[float | None] = []
    errors: list[str] = []
    abandoned_socks: list[socket.socket] = []

    try:
        for i in range(1, args.cycles + 1):
            if args.mode == "mixed":
                cycle_mode = ["clean", "rst", "zombie"][(i - 1) % 3]
            else:
                cycle_mode = args.mode
            try:
                sock, reader, timings = connect_and_auth(
                    host, args.port, token,
                    connect_timeout=args.timeout,
                    device_info_timeout=args.timeout,
                )
                di_ms = timings["device_info_ms"]
                di_latencies.append(di_ms)
                if not timings["auth_ok"] or di_ms is None:
                    msg = f"cycle#{i} ({cycle_mode}): auth_ok={timings['auth_ok']} device_info_ms={di_ms}"
                    errors.append(msg)
                    print(f"  FAIL {msg}", flush=True)
                    close_socket_mode(sock, "clean")
                    continue

                if args.hold_seconds > 0:
                    send_quality(sock, args.preset, fps=args.fps)
                    if args.audio:
                        send_audio(sock, True)
                    hold_end = time.monotonic() + args.hold_seconds
                    vf = 0
                    while time.monotonic() < hold_end:
                        r, _, _ = select.select([sock], [], [], 0.05)
                        if r:
                            try:
                                reader.recv_some(65536)
                            except (EOFError, OSError):
                                break
                            while True:
                                fr = reader.pop_frame()
                                if fr is None:
                                    break
                                if fr[0] == MSG_VIDEO_FRAME:
                                    vf += 1
                    print(f"  cycle#{i:2d} ({cycle_mode:6s}): connect={timings['connect_ms']:5.1f}ms "
                          f"auth={timings['auth_ms']:5.1f}ms device_info={di_ms:6.2f}ms (rx_vf={vf})",
                          flush=True)
                else:
                    print(f"  cycle#{i:2d} ({cycle_mode:6s}): connect={timings['connect_ms']:5.1f}ms "
                          f"auth={timings['auth_ms']:5.1f}ms device_info={di_ms:6.2f}ms",
                          flush=True)

                if cycle_mode == "zombie":
                    # Leave old socket open & unread to simulate half-open/dead client before next cycle!
                    abandoned_socks.append(sock)
                else:
                    close_socket_mode(sock, cycle_mode)

                if args.gap_ms > 0:
                    time.sleep(args.gap_ms / 1000.0)
            except Exception as e:
                di_latencies.append(None)
                msg = f"cycle#{i} ({cycle_mode}): EXCEPTION {type(e).__name__}: {e}"
                errors.append(msg)
                print(f"  FAIL {msg}", flush=True)
                time.sleep(0.3)
    finally:
        for s in abandoned_socks:
            close_socket_mode(s, "rst")

    valid = [x for x in di_latencies if x is not None]
    print("=== RECONNECT SUMMARY ===")
    print(f"  succeeded:      {len(valid)}/{args.cycles}")
    print(f"  all_di_ms:      {[round(x, 2) if x is not None else None for x in di_latencies]}")
    if valid:
        print(f"  di_stats_ms:    min={min(valid):.2f} avg={sum(valid)/len(valid):.2f} "
              f"p95={percentile(valid, 95):.2f} max={max(valid):.2f}")
    if errors:
        print(f"  errors ({len(errors)}): {errors[:5]}")
    return 0 if (len(valid) == args.cycles and not errors) else 4


def cmd_slow_read(args: argparse.Namespace, host: str, label: str, token: bytes) -> int:
    print(f"[slow-read] target={label} port={args.port} mode={args.slow_mode} "
          f"slow_seconds={args.slow_seconds} throttle_kbps={args.throttle_kbps} motion={args.motion_swipes}")
    sock, reader, timings = connect_and_auth(host, args.port, token, device_info_timeout=8.0)
    if not timings["auth_ok"] or timings["device_info"] is None:
        close_socket_mode(sock, "clean")
        print(f"FAIL: initial handshake failed: {timings}")
        return 2

    di = timings["device_info"]
    disp_w = int(di.get("width", 1200))
    disp_h = int(di.get("height", 2670))
    print(f"  initial device-info={timings['device_info_ms']:.2f}ms")

    send_quality(sock, "native", fps=120)
    if args.audio:
        send_audio(sock, True)
    send_frame(sock, MSG_REQUEST_KEYFRAME, b"")

    start_t = time.monotonic()
    warmup_end = start_t + args.warmup_seconds
    slow_end = warmup_end + args.slow_seconds
    recovery_end = slow_end + args.recovery_seconds

    ping_seq = 0
    pending_pings: dict[int, float] = {}
    phase_rtts: dict[str, list[float]] = {"warmup": [], "slow": [], "recovery": []}
    phase_vframes: dict[str, int] = {"warmup": 0, "slow": 0, "recovery": 0}
    phase_vbytes: dict[str, int] = {"warmup": 0, "slow": 0, "recovery": 0}
    phase_kf: dict[str, int] = {"warmup": 0, "slow": 0, "recovery": 0}
    last_stats: dict[str, Any] | None = None

    next_ping_t = start_t + 1.0
    next_swipe_t = start_t + 0.8
    swipe_down = False
    pending_touches: list[tuple[float, int, float, float]] = []
    token_bucket_bytes = 0.0
    last_bucket_t = start_t
    session_died_at = None
    session_died_reason = None
    prev_phase = None

    try:
        while True:
            now = time.monotonic()
            if now >= recovery_end:
                break
            if now < warmup_end:
                phase = "warmup"
            elif now < slow_end:
                phase = "slow"
            else:
                phase = "recovery"

            if phase != prev_phase:
                print(f"  [t={now - start_t:5.2f}s] >>> ENTER PHASE: {phase}", flush=True)
                prev_phase = phase
                last_bucket_t = now
                token_bucket_bytes = 0.0

            if now >= next_ping_t:
                ping_seq += 1
                pending_pings[ping_seq] = now
                try:
                    send_frame(sock, MSG_PING, struct.pack(">I", ping_seq))
                except OSError as e:
                    session_died_at = now - start_t
                    session_died_reason = f"send PING error in {phase}: {e}"
                    break
                next_ping_t += 1.0

            if args.motion_swipes and not di.get("locked"):
                if not pending_touches and now >= next_swipe_t:
                    pending_touches = send_gentle_swipe_step_schedule(swipe_down, disp_w, disp_h, now)
                    swipe_down = not swipe_down
                    next_swipe_t = now + 1.1
                while pending_touches and pending_touches[0][0] <= now:
                    _, act, tx, ty = pending_touches.pop(0)
                    try:
                        send_touch(sock, act, 0, tx, ty)
                    except OSError as e:
                        session_died_at = now - start_t
                        session_died_reason = f"send TOUCH error in {phase}: {e}"
                        break
                if session_died_reason:
                    break

            if phase == "slow" and args.slow_mode == "pause":
                # Completely pause reading to force kernel + daemon backpressure
                time.sleep(0.05)
                continue

            max_read = 131072
            if phase == "slow" and args.slow_mode == "throttle":
                dt_b = max(0.0, now - last_bucket_t)
                last_bucket_t = now
                rate_bps = args.throttle_kbps * 1024.0
                token_bucket_bytes = min(rate_bps * 0.25, token_bucket_bytes + dt_b * rate_bps)
                if token_bucket_bytes < 1024:
                    time.sleep(0.02)
                    continue
                max_read = int(token_bucket_bytes)

            r, _, _ = select.select([sock], [], [], 0.02)
            if not r:
                continue
            try:
                got = reader.recv_some(max_read)
                if phase == "slow" and args.slow_mode == "throttle":
                    token_bucket_bytes = max(0.0, token_bucket_bytes - got)
            except (EOFError, OSError) as e:
                session_died_at = time.monotonic() - start_t
                session_died_reason = f"recv ended in {phase}: {e}"
                break

            rx_now = time.monotonic()
            while True:
                fr = reader.pop_frame()
                if fr is None:
                    break
                mt, pl = fr
                if mt == MSG_VIDEO_FRAME and len(pl) >= 9:
                    phase_vframes[phase] += 1
                    phase_vbytes[phase] += len(pl) - 9
                    if (pl[8] & 1) != 0:
                        phase_kf[phase] += 1
                elif mt == MSG_PING:
                    try:
                        send_frame(sock, MSG_PONG, pl)
                    except OSError:
                        pass
                elif mt == MSG_PONG and len(pl) == 4:
                    seq = struct.unpack(">I", pl)[0]
                    sent_at = pending_pings.pop(seq, None)
                    if sent_at is not None:
                        rtt = (rx_now - sent_at) * 1000.0
                        phase_rtts[phase].append(rtt)
                elif mt == MSG_STATS:
                    try:
                        last_stats = json.loads(pl.decode("utf-8"))
                    except Exception:
                        pass
    finally:
        close_socket_mode(sock, "clean")

    # Immediately test fresh connection responsiveness afterwards
    time.sleep(0.15)
    fresh_di_ms = None
    fresh_pong_ms = None
    fresh_err = None
    try:
        sock2, reader2, t2 = connect_and_auth(host, args.port, token, device_info_timeout=5.0)
        try:
            fresh_di_ms = t2["device_info_ms"]
            p_t0 = time.monotonic()
            send_frame(sock2, MSG_PING, struct.pack(">I", 999))
            deadline = time.monotonic() + 3.0
            while time.monotonic() < deadline:
                mt, pl = reader2.read_frame_timeout(max(0.05, deadline - time.monotonic()))
                if mt == MSG_PONG:
                    fresh_pong_ms = (time.monotonic() - p_t0) * 1000.0
                    break
        finally:
            close_socket_mode(sock2, "clean")
    except Exception as e:
        fresh_err = f"{type(e).__name__}: {e}"

    print("=== SLOW-READ SUMMARY ===")
    print(f"  session_ended:  {session_died_reason or 'stayed connected through recovery'}")
    for ph in ("warmup", "slow", "recovery"):
        rs = phase_rtts[ph]
        rtt_s = (f"n={len(rs)} min={min(rs):.1f} avg={sum(rs)/len(rs):.1f} max={max(rs):.1f}ms"
                 if rs else "n=0")
        print(f"  phase[{ph:8s}]: vf={phase_vframes[ph]} kf={phase_kf[ph]} bytes={phase_vbytes[ph]} rtt=({rtt_s})")
    if last_stats:
        print(f"  daemon_stats:   {last_stats}")
    print(f"  fresh_connect:  device_info_ms={fresh_di_ms} pong_ms={fresh_pong_ms} err={fresh_err}")

    ok = fresh_err is None and fresh_di_ms is not None and fresh_di_ms < 1000.0 and fresh_pong_ms is not None
    return 0 if ok else 4


def cmd_wrong_token(args: argparse.Namespace, host: str, label: str, token: bytes) -> int:
    print(f"[wrong-token] target={label} port={args.port}")
    bad_token = b"definitely-wrong-token-12345"
    if bad_token == token:
        bad_token = b"another-wrong-token-67890"
    sock, reader, timings = connect_and_auth(
        host, args.port, bad_token, expect_device_info=False
    )
    rejected = not timings["auth_ok"]
    closed_cleanly = False
    try:
        reader.read_frame_timeout(2.0)
    except (EOFError, OSError):
        closed_cleanly = True
    except TimeoutError:
        closed_cleanly = False
    finally:
        close_socket_mode(sock, "clean")

    # Verify daemon still accepts valid token immediately
    sock2, _, timings2 = connect_and_auth(host, args.port, token, device_info_timeout=3.0)
    close_socket_mode(sock2, "clean")
    valid_ok = timings2["auth_ok"] and timings2["device_info_ms"] is not None

    print(f"  wrong_token_rejected={rejected} closed_after_reject={closed_cleanly} "
          f"subsequent_valid_ok={valid_ok} device_info_ms={timings2['device_info_ms']}")
    return 0 if (rejected and closed_cleanly and valid_ok) else 4


def main() -> int:
    parser = argparse.ArgumentParser(description="YueYao protocol v1 diagnostic & stress benchmark")
    parser.add_argument("--host", help="Explicit target host/IP")
    parser.add_argument("--host-from-adb-lan", action="store_true", help="Resolve phone wlan0 IP via adb")
    parser.add_argument("--host-from-tailscale", help="Resolve Tailscale peer IPv4 by HostName")
    parser.add_argument("--tailscale-bin", default=r"C:\Program Files\Tailscale\tailscale.exe")
    parser.add_argument("--port", type=int, default=28183)
    parser.add_argument("--token-file", default=".local-token")

    sub = parser.add_subparsers(dest="cmd", required=True)

    p_sus = sub.add_parser("sustained")
    p_sus.add_argument("--preset", choices=list(QUALITY_PRESETS.keys()), default="native")
    p_sus.add_argument("--fps", type=int, choices=[30, 60, 90, 120], default=120)
    p_sus.add_argument("--audio", action="store_true")
    p_sus.add_argument("--seconds", type=float, default=30.0)
    p_sus.add_argument("--ping-interval", type=float, default=1.0)
    p_sus.add_argument("--report-interval", type=float, default=5.0)
    p_sus.add_argument("--device-info-timeout", type=float, default=8.0)
    p_sus.add_argument("--motion-swipes", action="store_true")
    p_sus.add_argument("--swipe-interval", type=float, default=1.2)

    p_rec = sub.add_parser("reconnect")
    p_rec.add_argument("--cycles", type=int, default=10)
    p_rec.add_argument("--mode", choices=["clean", "rst", "zombie", "mixed"], default="mixed")
    p_rec.add_argument("--hold-seconds", type=float, default=0.5)
    p_rec.add_argument("--gap-ms", type=int, default=50)
    p_rec.add_argument("--preset", choices=list(QUALITY_PRESETS.keys()), default="native")
    p_rec.add_argument("--fps", type=int, default=120)
    p_rec.add_argument("--audio", action="store_true")
    p_rec.add_argument("--timeout", type=float, default=5.0)

    p_slow = sub.add_parser("slow-read")
    p_slow.add_argument("--slow-mode", choices=["pause", "throttle"], default="pause")
    p_slow.add_argument("--warmup-seconds", type=float, default=3.0)
    p_slow.add_argument("--slow-seconds", type=float, default=12.0)
    p_slow.add_argument("--recovery-seconds", type=float, default=8.0)
    p_slow.add_argument("--throttle-kbps", type=float, default=150.0)
    p_slow.add_argument("--audio", action="store_true")
    p_slow.add_argument("--motion-swipes", action="store_true")

    sub.add_parser("wrong-token")

    args = parser.parse_args()
    host, label = resolve_host(args)
    token = load_token(args.token_file)

    if args.cmd == "sustained":
        return cmd_sustained(args, host, label, token)
    if args.cmd == "reconnect":
        return cmd_reconnect(args, host, label, token)
    if args.cmd == "slow-read":
        return cmd_slow_read(args, host, label, token)
    if args.cmd == "wrong-token":
        return cmd_wrong_token(args, host, label, token)
    return 2


if __name__ == "__main__":
    sys.exit(main())
