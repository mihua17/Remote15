#!/usr/bin/env python3
"""YueYao v1.1.0 protocol test client for bidirectional file transfer & lock-screen verification.

Uses Python 3 stdlib only. Reads pairing token strictly from a file (e.g. .local-token).
NEVER prints real IP addresses, pairing token, or any PIN.

Modes:
  file-bench  - Generate 10MB+ random file, upload PC->phone, verify list & SHA-256, download phone->PC,
                verify SHA-256, test concurrent video streaming + heartbeat liveness, clean up test files.
  file-resume - Test interrupted upload resume via `.part` continuation & full-file SHA-256 verify.
  lock-test   - Connect while phone keyguard is showing, prove auth + lock-screen frames received,
                inject swipe-up to reveal PIN pad, prove frame delta/change, inject BACK to return to
                lock screen (NEVER enters any PIN!), and write sanitized evidence log.
"""

import argparse
import datetime as dt
import hashlib
import hmac
import json
import os
import select
import socket
import struct
import sys
import tempfile
import time
from pathlib import Path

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
MSG_SET_QUALITY = 0x33
MSG_STATS = 0x3F

MSG_FILE_LIST_REQ = 0x40
MSG_FILE_LIST_RESP = 0x41
MSG_FILE_OFFER = 0x42
MSG_FILE_ACCEPT = 0x43
MSG_FILE_CHUNK = 0x44
MSG_FILE_ACK = 0x45
MSG_FILE_DONE = 0x46
MSG_FILE_CANCEL = 0x47
MSG_FILE_GET = 0x48

TOUCH_DOWN = 0
TOUCH_MOVE = 1
TOUCH_UP = 2
KEY_DOWN = 0
KEY_UP = 1
KEYCODE_BACK = 4


def send_frame(sock: socket.socket, msg_type: int, payload: bytes = b"") -> None:
    hdr = MAGIC + bytes([VERSION, msg_type]) + struct.pack(">I", len(payload))
    sock.sendall(hdr + payload)


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("Connection closed by peer")
        buf.extend(chunk)
    return bytes(buf)


def read_frame(sock: socket.socket) -> tuple[int, bytes]:
    hdr = recv_exact(sock, 8)
    if hdr[:2] != MAGIC:
        raise ValueError(f"Invalid magic: {hdr[:2]!r}")
    if hdr[2] != VERSION:
        raise ValueError(f"Unsupported version: {hdr[2]}")
    msg_type = hdr[3]
    length = struct.unpack(">I", hdr[4:8])[0]
    payload = recv_exact(sock, length) if length > 0 else b""
    return msg_type, payload


def load_token(path: str) -> bytes:
    txt = Path(path).read_text(encoding="utf-8").strip()
    if not txt:
        raise ValueError("Token file is empty")
    return txt.encode("utf-8")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            b = f.read(65536)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


class YueYaoSession:
    def __init__(self, host: str, port: int, token: bytes, quality_width: int = 720, fps: int = 60):
        self.sock = socket.create_connection((host, port), timeout=12.0)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.device_info: dict = {}
        self.video_config: dict | None = None
        self.video_frames = 0
        self.video_keyframes = 0
        self.video_bytes = 0
        self.recent_frame_hashes: list[str] = []
        self.ping_seq = 0
        self.pending_pings: dict[int, float] = {}
        self.pong_rtts_ms: list[float] = []
        self.last_ping_sent = 0.0
        self.server_pings_replied = 0

        # 1. Hello
        t, challenge = read_frame(self.sock)
        if t != MSG_HELLO or len(challenge) != 32:
            raise RuntimeError(f"Expected hello(32B), got 0x{t:02x} len={len(challenge)}")
        # 2. Auth
        digest = hmac.new(token, challenge, hashlib.sha256).digest()
        send_frame(self.sock, MSG_AUTH, digest)
        # 3. Auth Result
        t, res = read_frame(self.sock)
        if t != MSG_AUTH_RESULT or len(res) != 1 or res[0] != 1:
            raise RuntimeError("HMAC authentication failed")
        # 4. Initial quality request
        q = {"width": quality_width, "fps": fps, "bitrateBps": 6_000_000 if quality_width <= 720 else 14_000_000, "preset": "720p" if quality_width <= 720 else "native"}
        send_frame(self.sock, MSG_SET_QUALITY, json.dumps(q).encode("utf-8"))

        # Wait up to 4s for device-info
        deadline = time.monotonic() + 4.0
        while not self.device_info and time.monotonic() < deadline:
            ev = self.poll_one(0.1)
            if ev is not None and ev[0] == MSG_DEVICE_INFO:
                break
        if not self.device_info:
            raise RuntimeError("Did not receive device-info within 4s")

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()

    def maybe_send_ping(self, interval_s: float = 1.0) -> None:
        now = time.monotonic()
        if now - self.last_ping_sent >= interval_s:
            self.ping_seq += 1
            self.pending_pings[self.ping_seq] = now
            send_frame(self.sock, MSG_PING, struct.pack(">I", self.ping_seq))
            self.last_ping_sent = now

    def poll_one(self, timeout_s: float = 0.05) -> tuple[int, bytes] | None:
        r, _, _ = select.select([self.sock], [], [], max(0.001, timeout_s))
        if not r:
            return None
        self.sock.settimeout(10.0)
        msg_type, payload = read_frame(self.sock)
        if msg_type == MSG_PING:
            send_frame(self.sock, MSG_PONG, payload)
            self.server_pings_replied += 1
        elif msg_type == MSG_PONG and len(payload) == 4:
            seq = struct.unpack(">I", payload)[0]
            sent_at = self.pending_pings.pop(seq, None)
            if sent_at is not None:
                self.pong_rtts_ms.append((time.monotonic() - sent_at) * 1000.0)
        elif msg_type == MSG_DEVICE_INFO:
            self.device_info = json.loads(payload.decode("utf-8"))
        elif msg_type == MSG_VIDEO_CONFIG:
            self.video_config = json.loads(payload.decode("utf-8"))
        elif msg_type == MSG_VIDEO_FRAME and len(payload) >= 9:
            _pts, flags = struct.unpack(">QB", payload[:9])
            h264 = payload[9:]
            self.video_frames += 1
            if flags & 1:
                self.video_keyframes += 1
            self.video_bytes += len(h264)
            self.recent_frame_hashes.append(hashlib.sha256(h264).hexdigest()[:16])
            if len(self.recent_frame_hashes) > 30:
                self.recent_frame_hashes.pop(0)
        return msg_type, payload

    def list_files(self, timeout_s: float = 10.0) -> dict:
        send_frame(self.sock, MSG_FILE_LIST_REQ, b"")
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            self.maybe_send_ping(1.0)
            ev = self.poll_one(0.05)
            if ev and ev[0] == MSG_FILE_LIST_RESP:
                return json.loads(ev[1].decode("utf-8"))
        raise TimeoutError("Timed out waiting for file-list-resp")

    def upload_file(
        self,
        local_path: Path,
        remote_name: str,
        transfer_id: int,
        chunk_size: int = 131_072,
        overwrite: bool = True,
        stop_after_bytes: int | None = None,
        stall_timeout_s: float = 30.0,
    ) -> dict:
        total_size = local_path.stat().st_size
        expected_sha = sha256_file(local_path)
        offer = {
            "transferId": transfer_id,
            "name": remote_name,
            "size": total_size,
            "sha256": expected_sha,
            "chunkSize": chunk_size,
            "overwrite": overwrite,
        }
        send_frame(self.sock, MSG_FILE_OFFER, json.dumps(offer).encode("utf-8"))

        accept = None
        deadline = time.monotonic() + min(15.0, stall_timeout_s)
        while accept is None and time.monotonic() < deadline:
            self.maybe_send_ping(1.0)
            ev = self.poll_one(0.05)
            if ev:
                if ev[0] == MSG_FILE_ACCEPT:
                    obj = json.loads(ev[1].decode("utf-8"))
                    if obj.get("transferId") == transfer_id:
                        accept = obj
                elif ev[0] == MSG_FILE_CANCEL:
                    raise RuntimeError(f"Upload cancelled by server: {ev[1].decode('utf-8', 'replace')}")
        if accept is None or not accept.get("ok"):
            raise RuntimeError(f"Upload rejected: {accept}")

        start_offset = int(accept.get("offset", 0))
        if start_offset < 0 or start_offset > total_size:
            send_frame(self.sock, MSG_FILE_CANCEL, json.dumps({"transferId": transfer_id, "reason": "invalid-offset"}).encode("utf-8"))
            raise RuntimeError(f"Invalid resume offset from server: {start_offset} (size={total_size})")
        resumed = bool(accept.get("resumed", False))
        window_chunks = max(1, min(8, int(accept.get("windowChunks", 4))))
        window_bytes = window_chunks * chunk_size
        acked = start_offset
        sent = start_offset

        t0 = time.monotonic()
        last_progress_t = t0
        done_msg = None
        with local_path.open("rb") as f:
            f.seek(start_offset)
            while done_msg is None:
                self.maybe_send_ping(1.0)
                if time.monotonic() - last_progress_t > stall_timeout_s:
                    raise TimeoutError(f"Upload stalled for >{stall_timeout_s:.1f}s (sent={sent}, acked={acked})")

                # Fill bounded in-flight window
                while sent < total_size and (sent - acked) < window_bytes:
                    if stop_after_bytes is not None and sent >= stop_after_bytes:
                        break
                    to_read = chunk_size
                    if stop_after_bytes is not None:
                        to_read = min(to_read, stop_after_bytes - sent)
                    data = f.read(to_read)
                    if not data:
                        break
                    payload = struct.pack(">IQ", transfer_id, sent) + data
                    send_frame(self.sock, MSG_FILE_CHUNK, payload)
                    sent += len(data)
                    last_progress_t = time.monotonic()
                    # Poll briefly between chunks so pings/video/acks drain smoothly
                    ev = self.poll_one(0.002)
                    if ev:
                        mt, pl = ev
                        if mt == MSG_FILE_ACK:
                            a = json.loads(pl.decode("utf-8"))
                            if a.get("transferId") == transfer_id:
                                new_acked = max(acked, int(a.get("receivedBytes", acked)))
                                if new_acked > acked:
                                    acked = new_acked
                                    last_progress_t = time.monotonic()
                        elif mt == MSG_FILE_DONE:
                            d = json.loads(pl.decode("utf-8"))
                            if d.get("transferId") == transfer_id:
                                done_msg = d
                                break
                        elif mt == MSG_FILE_CANCEL:
                            raise RuntimeError(f"Upload cancelled by server: {pl.decode('utf-8', 'replace')}")

                if stop_after_bytes is not None and acked >= stop_after_bytes:
                    return {
                        "partial": True,
                        "sent": sent,
                        "acked": acked,
                        "sha256": expected_sha,
                    }

                if done_msg is not None:
                    break

                ev = self.poll_one(0.05)
                if ev:
                    mt, pl = ev
                    if mt == MSG_FILE_ACK:
                        a = json.loads(pl.decode("utf-8"))
                        if a.get("transferId") == transfer_id:
                            new_acked = max(acked, int(a.get("receivedBytes", acked)))
                            if new_acked > acked:
                                acked = new_acked
                                last_progress_t = time.monotonic()
                    elif mt == MSG_FILE_DONE:
                        d = json.loads(pl.decode("utf-8"))
                        if d.get("transferId") == transfer_id:
                            done_msg = d
                    elif mt == MSG_FILE_CANCEL:
                        raise RuntimeError(f"Upload cancelled by server: {pl.decode('utf-8', 'replace')}")

        elapsed = max(0.001, time.monotonic() - t0)
        transferred = total_size - start_offset
        return {
            "ok": bool(done_msg.get("ok")),
            "size": total_size,
            "transferred": transferred,
            "start_offset": start_offset,
            "resumed": resumed,
            "seconds": elapsed,
            "mb_per_s": (transferred / (1024.0 * 1024.0)) / elapsed,
            "local_sha256": expected_sha,
            "remote_sha256": done_msg.get("sha256", ""),
            "sha256_match": done_msg.get("sha256", "").lower() == expected_sha.lower(),
            "saved_name": done_msg.get("savedName", remote_name),
            "detail": done_msg.get("detail", ""),
        }

    def download_file(
        self,
        remote_name: str,
        local_out: Path,
        transfer_id: int,
        chunk_size: int = 131_072,
        window_chunks: int = 4,
        resume_part: Path | None = None,
        stop_after_bytes: int | None = None,
        stall_timeout_s: float = 30.0,
    ) -> dict:
        req = {"transferId": transfer_id, "name": remote_name, "offset": 0, "chunkSize": chunk_size}
        send_frame(self.sock, MSG_FILE_GET, json.dumps(req).encode("utf-8"))

        offer = None
        deadline = time.monotonic() + min(20.0, stall_timeout_s)
        while offer is None and time.monotonic() < deadline:
            self.maybe_send_ping(1.0)
            ev = self.poll_one(0.05)
            if ev:
                if ev[0] == MSG_FILE_OFFER:
                    obj = json.loads(ev[1].decode("utf-8"))
                    if obj.get("transferId") == transfer_id:
                        offer = obj
                elif ev[0] == MSG_FILE_CANCEL:
                    raise RuntimeError(f"Download cancelled by server: {ev[1].decode('utf-8', 'replace')}")
        if offer is None:
            raise TimeoutError("Timed out waiting for file-offer")

        total_size = int(offer["size"])
        expected_sha = str(offer.get("sha256", "")).lower()
        if total_size < 0 or len(expected_sha) != 64 or any(c not in "0123456789abcdef" for c in expected_sha):
            reject = {"transferId": transfer_id, "ok": False, "offset": 0, "resumed": False, "detail": "invalid-offer"}
            send_frame(self.sock, MSG_FILE_ACCEPT, json.dumps(reject).encode("utf-8"))
            raise RuntimeError(f"Invalid download offer: size={total_size}")

        target_write_path = resume_part if resume_part is not None else local_out
        resume_offset = 0
        hasher = hashlib.sha256()
        already_complete_sha = None
        if resume_part is not None and resume_part.is_file() and total_size > 0:
            existing = resume_part.stat().st_size
            if 0 < existing < total_size:
                with resume_part.open("rb") as pf:
                    rem = existing
                    while rem > 0:
                        b = pf.read(min(65536, rem))
                        if not b:
                            break
                        hasher.update(b)
                        rem -= len(b)
                resume_offset = existing - rem
            elif existing == total_size:
                candidate_sha = sha256_file(resume_part).lower()
                if candidate_sha == expected_sha:
                    resume_offset = total_size
                    already_complete_sha = candidate_sha
                else:
                    resume_part.unlink(missing_ok=True)
            else:
                resume_part.unlink(missing_ok=True)

        resumed = resume_offset > 0
        accept = {
            "transferId": transfer_id,
            "ok": True,
            "offset": resume_offset,
            "resumed": resumed,
            "windowChunks": max(1, min(8, window_chunks)),
        }
        send_frame(self.sock, MSG_FILE_ACCEPT, json.dumps(accept).encode("utf-8"))

        t0 = time.monotonic()
        last_progress_t = t0
        received = resume_offset
        if already_complete_sha is None:
            mode = "r+b" if resumed else "wb"
            try:
                with target_write_path.open(mode) as f:
                    if resumed:
                        f.seek(resume_offset)
                    while received < total_size:
                        if stop_after_bytes is not None and received >= stop_after_bytes:
                            return {
                                "partial": True,
                                "received": received,
                                "resumed": resumed,
                                "start_offset": resume_offset,
                            }
                        if time.monotonic() - last_progress_t > stall_timeout_s:
                            raise TimeoutError(f"Download stalled for >{stall_timeout_s:.1f}s (received={received}/{total_size})")
                        self.maybe_send_ping(1.0)
                        ev = self.poll_one(0.1)
                        if not ev:
                            continue
                        mt, pl = ev
                        if mt == MSG_FILE_CHUNK and len(pl) >= 12:
                            tid, off = struct.unpack(">IQ", pl[:12])
                            if tid != transfer_id:
                                continue
                            body = pl[12:]
                            if len(body) == 0 and total_size > 0:
                                send_frame(self.sock, MSG_FILE_CANCEL, json.dumps({"transferId": transfer_id, "reason": "invalid-chunk"}).encode("utf-8"))
                                raise RuntimeError("Download received empty chunk for non-empty file")
                            if off != received or received + len(body) > total_size:
                                send_frame(self.sock, MSG_FILE_CANCEL, json.dumps({"transferId": transfer_id, "reason": "offset-mismatch"}).encode("utf-8"))
                                raise RuntimeError(f"Download offset mismatch: expected={received}, got={off}, len={len(body)}")
                            f.write(body)
                            hasher.update(body)
                            received += len(body)
                            last_progress_t = time.monotonic()
                            ack = {
                                "transferId": transfer_id,
                                "receivedBytes": received,
                                "nextOffset": received,
                                "creditChunks": 1,
                            }
                            send_frame(self.sock, MSG_FILE_ACK, json.dumps(ack).encode("utf-8"))
                        elif mt == MSG_FILE_CANCEL:
                            raise RuntimeError(f"Download cancelled mid-stream: {pl.decode('utf-8', 'replace')}")
            except BaseException:
                if resume_part is None:
                    local_out.unlink(missing_ok=True)
                raise

        actual_sha = already_complete_sha if already_complete_sha is not None else hasher.hexdigest().lower()
        ok = actual_sha == expected_sha
        if resume_part is not None:
            if ok:
                os.replace(resume_part, local_out)
            else:
                resume_part.unlink(missing_ok=True)
        elif not ok:
            local_out.unlink(missing_ok=True)
        done = {
            "transferId": transfer_id,
            "ok": ok,
            "sha256": actual_sha,
            "size": received,
            "detail": "ok" if ok else "sha256-mismatch",
        }
        send_frame(self.sock, MSG_FILE_DONE, json.dumps(done).encode("utf-8"))
        elapsed = max(0.001, time.monotonic() - t0)
        transferred = max(0, total_size - resume_offset)
        return {
            "ok": ok,
            "size": total_size,
            "transferred": transferred,
            "start_offset": resume_offset,
            "resumed": resumed,
            "seconds": elapsed,
            "mb_per_s": (transferred / (1024.0 * 1024.0)) / elapsed,
            "expected_sha256": expected_sha,
            "actual_sha256": actual_sha,
            "sha256_match": ok,
        }

    def send_swipe(self, x1: float, y1: float, x2: float, y2: float, steps: int = 12, duration: float = 0.30) -> None:
        send_frame(self.sock, MSG_TOUCH, struct.pack(">BBff", TOUCH_DOWN, 0, float(x1), float(y1)))
        dt_s = duration / max(1, steps)
        for i in range(1, steps + 1):
            time.sleep(dt_s)
            t = i / steps
            send_frame(self.sock, MSG_TOUCH, struct.pack(">BBff", TOUCH_MOVE, 0, x1 + (x2 - x1) * t, y1 + (y2 - y1) * t))
        send_frame(self.sock, MSG_TOUCH, struct.pack(">BBff", TOUCH_UP, 0, float(x2), float(y2)))

    def send_key(self, keycode: int) -> None:
        send_frame(self.sock, MSG_KEY, struct.pack(">IB", int(keycode), KEY_DOWN))
        time.sleep(0.05)
        send_frame(self.sock, MSG_KEY, struct.pack(">IB", int(keycode), KEY_UP))


def run_file_bench(args: argparse.Namespace, token: bytes) -> int:
    size_bytes = int(args.size_mb * 1024 * 1024)
    remote_name = f"yueyao_bench_{int(time.time())}.bin"
    with tempfile.TemporaryDirectory(prefix="yueyao-ft-") as td:
        td_path = Path(td)
        src_file = td_path / remote_name
        dl_file = td_path / ("dl_" + remote_name)
        src_file.write_bytes(os.urandom(size_bytes))
        src_sha = sha256_file(src_file)
        print(f"Generated random test file: {size_bytes} bytes ({args.size_mb:.2f} MiB), sha256={src_sha}")

        with YueYaoSession(args.host, args.port, token, quality_width=720, fps=60) as sess:
            print(
                f"Connected: model={sess.device_info.get('model')} "
                f"version={sess.device_info.get('daemonVersion')} "
                f"locked={sess.device_info.get('locked')} "
                f"fileTransferSupported={sess.device_info.get('fileTransferSupported')}"
            )
            # Let video start streaming first so transfer runs concurrently with live H.264 stream!
            warm_end = time.monotonic() + 1.5
            while time.monotonic() < warm_end:
                sess.maybe_send_ping(0.5)
                sess.poll_one(0.05)
            pre_frames = sess.video_frames
            pre_pongs = len(sess.pong_rtts_ms)
            print(f"Pre-transfer video warmup: frames={pre_frames}, pongs={pre_pongs}")

            # 1) Upload PC -> Phone during active video streaming
            up_res = sess.upload_file(src_file, remote_name, transfer_id=101, chunk_size=args.chunk_size, overwrite=True)
            print(
                f"PC->Phone Upload: ok={up_res['ok']} bytes={up_res['size']} "
                f"seconds={up_res['seconds']:.3f}s speed={up_res['mb_per_s']:.2f} MB/s "
                f"sha256_match={up_res['sha256_match']} savedName={up_res['saved_name']}"
            )

            # 2) List remote directory and verify file appears
            listing = sess.list_files()
            found = next((f for f in listing.get("files", []) if f.get("name") == up_res["saved_name"]), None)
            print(f"Remote list ok={listing.get('ok')} count={len(listing.get('files', []))} found_uploaded={found is not None}")

            # 3) Download Phone -> PC during active video streaming
            dl_res = sess.download_file(up_res["saved_name"], dl_file, transfer_id=102, chunk_size=args.chunk_size)
            dl_disk_sha = sha256_file(dl_file)
            full_roundtrip_match = (dl_disk_sha == src_sha) and dl_res["sha256_match"]
            print(
                f"Phone->PC Download: ok={dl_res['ok']} bytes={dl_res['size']} "
                f"seconds={dl_res['seconds']:.3f}s speed={dl_res['mb_per_s']:.2f} MB/s "
                f"sha256_match={full_roundtrip_match}"
            )

            # 4) Confirm video + heartbeat stayed alive throughout transfer
            post_end = time.monotonic() + 1.0
            while time.monotonic() < post_end:
                sess.maybe_send_ping(0.5)
                sess.poll_one(0.05)

            avg_rtt = sum(sess.pong_rtts_ms) / len(sess.pong_rtts_ms) if sess.pong_rtts_ms else -1.0
            max_rtt = max(sess.pong_rtts_ms) if sess.pong_rtts_ms else -1.0
            print(
                f"Concurrent Video+Heartbeat: total_frames={sess.video_frames} (delta={sess.video_frames - pre_frames}), "
                f"pongs={len(sess.pong_rtts_ms)}/{sess.ping_seq} (avg_rtt={avg_rtt:.1f}ms, max_rtt={max_rtt:.1f}ms), "
                f"server_pings_replied={sess.server_pings_replied}"
            )
            print(f"REMOTE_TEST_FILE={up_res['saved_name']}")

            all_ok = (
                up_res["ok"]
                and up_res["sha256_match"]
                and found is not None
                and dl_res["ok"]
                and full_roundtrip_match
                and len(sess.pong_rtts_ms) >= 2
                and sess.video_frames > pre_frames
            )
            return 0 if all_ok else 3


def run_resume_test(args: argparse.Namespace, token: bytes) -> int:
    size_bytes = 2 * 1024 * 1024  # 2 MiB quick resume verification
    remote_name = f"yueyao_resume_{int(time.time())}.bin"
    with tempfile.TemporaryDirectory(prefix="yueyao-res-") as td:
        src_file = Path(td) / remote_name
        src_file.write_bytes(os.urandom(size_bytes))

        # First session: upload ~50% then disconnect cleanly without sending cancel -> leaves .part
        with YueYaoSession(args.host, args.port, token) as s1:
            part = s1.upload_file(src_file, remote_name, transfer_id=201, chunk_size=131_072, overwrite=True, stop_after_bytes=1024 * 1024)
            print(f"Phase 1 interrupted at acked={part['acked']} / {size_bytes} bytes")

        time.sleep(0.4)

        # Second session: re-offer same file -> must resume from ~1MiB offset and pass SHA-256!
        with YueYaoSession(args.host, args.port, token) as s2:
            res = s2.upload_file(src_file, remote_name, transfer_id=202, chunk_size=131_072, overwrite=True)
            print(
                f"Phase 2 resumed={res['resumed']} start_offset={res['start_offset']} "
                f"ok={res['ok']} sha256_match={res['sha256_match']} savedName={res['saved_name']}"
            )
            print(f"REMOTE_RESUME_FILE={res['saved_name']}")
            return 0 if (res["resumed"] and res["start_offset"] >= 1024 * 1024 and res["ok"] and res["sha256_match"]) else 3


def run_lock_test(args: argparse.Namespace, token: bytes) -> int:
    lines: list[str] = []

    def emit(msg: str) -> None:
        ts = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
        line = f"[{ts}] {msg}"
        lines.append(line)
        print(line)

    emit("=== YueYao v1.1.0 Lock-Screen Connect + Swipe-Up + BACK Verification ===")
    emit("SECURITY: No real IPs, no token, no PIN digits entered or logged.")

    with YueYaoSession(args.host, args.port, token, quality_width=720, fps=60) as sess:
        di = sess.device_info
        emit(
            f"AUTH_OK device-info: model={di.get('model')} size={di.get('width')}x{di.get('height')} "
            f"daemonVersion={di.get('daemonVersion')} locked={di.get('locked')} "
            f"keyguardShowing={di.get('keyguardShowing')} interactive={di.get('interactive')} "
            f"lockScreenInputAllowed={di.get('lockScreenInputAllowed')}"
        )
        if not di.get("locked"):
            emit("ERROR: Device reported locked=false! Lock phone before running lock-test.")
            return 2

        # Collect initial lock-screen frames for 2.0s
        t_end = time.monotonic() + 2.0
        while time.monotonic() < t_end:
            sess.maybe_send_ping(0.8)
            sess.poll_one(0.05)
        frames_before = sess.video_frames
        kf_before = sess.video_keyframes
        bytes_before = sess.video_bytes
        hash_before = sess.recent_frame_hashes[-1] if sess.recent_frame_hashes else "none"
        emit(
            f"LOCKSCREEN_FRAMES_BEFORE_SWIPE: frames={frames_before} keyframes={kf_before} "
            f"bytes={bytes_before} last_frame_hash={hash_before} pongs={len(sess.pong_rtts_ms)}"
        )

        # Swipe up in center-lower safe zone (avoids upper-right call PiP!) to reveal PIN pad
        w = int(di.get("width", 1200))
        h = int(di.get("height", 2670))
        x_mid = w * 0.50
        y_start = h * 0.80
        y_end = h * 0.30
        emit("INJECT_SWIPE_UP: center-lower safe zone -> reveal PIN pad (no PIN entered)")
        sess.send_swipe(x_mid, y_start, x_mid, y_end, steps=14, duration=0.35)

        # Wait 1.8s and observe frame burst / frame change proving PIN pad appeared
        t_end2 = time.monotonic() + 1.8
        while time.monotonic() < t_end2:
            sess.maybe_send_ping(0.8)
            sess.poll_one(0.05)
        frames_after_swipe = sess.video_frames
        bytes_after_swipe = sess.video_bytes
        hash_after_swipe = sess.recent_frame_hashes[-1] if sess.recent_frame_hashes else "none"
        emit(
            f"AFTER_SWIPE_UP: frames={frames_after_swipe} (delta=+{frames_after_swipe - frames_before}) "
            f"bytes_delta=+{bytes_after_swipe - bytes_before} last_frame_hash={hash_after_swipe} "
            f"frame_changed={hash_after_swipe != hash_before} locked={sess.device_info.get('locked')}"
        )

        if args.pause_after_swipe > 0:
            emit(f"PAUSE_AFTER_SWIPE: waiting {args.pause_after_swipe:.1f}s for external dumpsys check")
            p_end = time.monotonic() + args.pause_after_swipe
            while time.monotonic() < p_end:
                sess.maybe_send_ping(0.8)
                sess.poll_one(0.05)

        # Inject BACK to cancel PIN entry and return to lock screen (NEVER enter any PIN!)
        emit("INJECT_KEY_BACK: cancelling PIN pad to return to lock screen")
        sess.send_key(KEYCODE_BACK)

        t_end3 = time.monotonic() + 1.5
        while time.monotonic() < t_end3:
            sess.maybe_send_ping(0.8)
            sess.poll_one(0.05)
        frames_after_back = sess.video_frames
        hash_after_back = sess.recent_frame_hashes[-1] if sess.recent_frame_hashes else "none"
        emit(
            f"AFTER_BACK: frames={frames_after_back} (delta=+{frames_after_back - frames_after_swipe}) "
            f"last_frame_hash={hash_after_back} locked={sess.device_info.get('locked')} "
            f"pongs={len(sess.pong_rtts_ms)}/{sess.ping_seq}"
        )

        ok = (
            bool(di.get("locked"))
            and bool(di.get("lockScreenInputAllowed"))
            and frames_before > 0
            and (frames_after_swipe - frames_before) > 0
            and hash_after_swipe != hash_before
            and bool(sess.device_info.get("locked"))
        )
        emit(f"LOCK_TEST_RESULT: {'PASS' if ok else 'FAIL'}")

    if args.log_file:
        Path(args.log_file).write_text("\n".join(lines) + "\n", encoding="utf-8")
        print(f"Wrote lock-test evidence log to {args.log_file}")

    return 0 if ok else 3


def main() -> int:
    parser = argparse.ArgumentParser(description="YueYao v1.1.0 file transfer & lock-screen protocol test client")
    parser.add_argument("--host", required=True, help="Target daemon host")
    parser.add_argument("--port", type=int, default=28183, help="Target daemon port")
    parser.add_argument("--token-file", required=True, help="Path to pairing token file")
    parser.add_argument("--mode", choices=["file-bench", "file-resume", "lock-test"], required=True)
    parser.add_argument("--size-mb", type=float, default=10.5, help="Test file size in MiB for file-bench (default: 10.5)")
    parser.add_argument("--chunk-size", type=int, default=131_072, help="Chunk size in bytes (default: 131072)")
    parser.add_argument("--pause-after-swipe", type=float, default=0.0, help="Seconds to pause after swipe-up in lock-test")
    parser.add_argument("--log-file", help="Write lock-test evidence log to path")
    args = parser.parse_args()

    token = load_token(args.token_file)
    if args.mode == "file-bench":
        return run_file_bench(args, token)
    if args.mode == "file-resume":
        return run_resume_test(args, token)
    return run_lock_test(args, token)


if __name__ == "__main__":
    sys.exit(main())
