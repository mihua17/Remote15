#!/usr/bin/env python3
"""Offline loopback unit tests for tools/file_transfer_client.py (no real IPs or real tokens)."""

import hashlib
import hmac
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import unittest
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import file_transfer_client as ftc  # noqa: E402


class _MockDaemonServer:
    """Minimal protocol v1 mock server on 127.0.0.1 for testing file_transfer_client.py."""

    def __init__(
        self,
        token: bytes,
        storage_dir: Path,
        *,
        locked: bool = False,
        stall_upload: bool = False,
        corrupt_download: bool = False,
        cancel_upload_on_offer: bool = False,
    ):
        self.token = token
        self.storage_dir = storage_dir
        self.locked = locked
        self.stall_upload = stall_upload
        self.corrupt_download = corrupt_download
        self.cancel_upload_on_offer = cancel_upload_on_offer
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(4)
        self.port = self.sock.getsockname()[1]
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._stop.set()
        try:
            self.sock.close()
        except OSError:
            pass
        self._thread.join(timeout=1.5)

    def _accept_loop(self) -> None:
        self.sock.settimeout(0.2)
        while not self._stop.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            t = threading.Thread(target=self._handle_client, args=(conn,), daemon=True)
            t.start()

    def _handle_client(self, conn: socket.socket) -> None:
        active_upload = None
        active_download = None
        try:
            conn.settimeout(5.0)
            challenge = os.urandom(32)
            ftc.send_frame(conn, ftc.MSG_HELLO, challenge)
            mt, auth_pl = ftc.read_frame(conn)
            expected = hmac.new(self.token, challenge, hashlib.sha256).digest()
            ok = (mt == ftc.MSG_AUTH) and hmac.compare_digest(auth_pl, expected)
            ftc.send_frame(conn, ftc.MSG_AUTH_RESULT, bytes([1 if ok else 0]))
            if not ok:
                return
            info = {
                "model": "MockPhone",
                "width": 1200,
                "height": 2670,
                "rotation": 0,
                "locked": self.locked,
                "keyguardShowing": self.locked,
                "fileTransferSupported": True,
                "daemonVersion": "1.1.0",
            }
            ftc.send_frame(conn, ftc.MSG_DEVICE_INFO, json.dumps(info).encode("utf-8"))

            while not self._stop.is_set():
                try:
                    mt, pl = ftc.read_frame(conn)
                except (EOFError, OSError, socket.timeout):
                    break

                if mt == ftc.MSG_PING:
                    ftc.send_frame(conn, ftc.MSG_PONG, pl)
                elif mt == ftc.MSG_FILE_LIST_REQ:
                    if self.locked:
                        resp = {"ok": False, "dir": str(self.storage_dir), "files": [], "detail": "device-locked"}
                    else:
                        files = [
                            {"name": p.name, "size": p.stat().st_size, "mtimeMs": int(p.stat().st_mtime * 1000)}
                            for p in self.storage_dir.iterdir()
                            if p.is_file() and not p.name.startswith(".")
                        ]
                        resp = {"ok": True, "dir": str(self.storage_dir), "files": files, "detail": "ok"}
                    ftc.send_frame(conn, ftc.MSG_FILE_LIST_RESP, json.dumps(resp).encode("utf-8"))
                elif mt == ftc.MSG_FILE_OFFER:
                    obj = json.loads(pl.decode("utf-8"))
                    tid = int(obj["transferId"])
                    if self.cancel_upload_on_offer:
                        ftc.send_frame(
                            conn,
                            ftc.MSG_FILE_CANCEL,
                            json.dumps({"transferId": tid, "reason": "server-rejected"}).encode(),
                        )
                        continue
                    if self.locked:
                        ftc.send_frame(
                            conn,
                            ftc.MSG_FILE_ACCEPT,
                            json.dumps({"transferId": tid, "ok": False, "offset": 0, "detail": "device-locked"}).encode(),
                        )
                        continue
                    name = obj["name"]
                    size = int(obj["size"])
                    sha = obj["sha256"].lower()
                    part = self.storage_dir / f".yueyao-{sha[:12]}-{name}.part"
                    offset = part.stat().st_size if part.is_file() and 0 < part.stat().st_size < size else 0
                    resumed = offset > 0
                    if not resumed and part.exists():
                        part.unlink()
                    active_upload = {"tid": tid, "name": name, "size": size, "sha": sha, "part": part, "received": offset}
                    ftc.send_frame(
                        conn,
                        ftc.MSG_FILE_ACCEPT,
                        json.dumps({"transferId": tid, "ok": True, "offset": offset, "resumed": resumed, "windowChunks": 4}).encode(),
                    )
                elif mt == ftc.MSG_FILE_CHUNK and active_upload is not None:
                    if self.stall_upload:
                        continue
                    tid, off = struct.unpack(">IQ", pl[:12])
                    body = pl[12:]
                    if tid != active_upload["tid"] or off != active_upload["received"]:
                        ftc.send_frame(conn, ftc.MSG_FILE_DONE, json.dumps({"transferId": tid, "ok": False, "detail": "offset-mismatch"}).encode())
                        active_upload = None
                        continue
                    with active_upload["part"].open("ab") as f:
                        f.write(body)
                    active_upload["received"] += len(body)
                    ftc.send_frame(conn, ftc.MSG_FILE_ACK, json.dumps({"transferId": tid, "receivedBytes": active_upload["received"]}).encode())
                    if active_upload["received"] == active_upload["size"]:
                        actual = ftc.sha256_file(active_upload["part"])
                        if actual == active_upload["sha"]:
                            final_path = self.storage_dir / active_upload["name"]
                            os.replace(active_upload["part"], final_path)
                            ftc.send_frame(
                                conn,
                                ftc.MSG_FILE_DONE,
                                json.dumps({"transferId": tid, "ok": True, "sha256": actual, "size": active_upload["size"], "savedName": final_path.name, "detail": "ok"}).encode(),
                            )
                        else:
                            active_upload["part"].unlink(missing_ok=True)
                            ftc.send_frame(conn, ftc.MSG_FILE_DONE, json.dumps({"transferId": tid, "ok": False, "sha256": actual, "detail": "sha256-mismatch"}).encode())
                        active_upload = None
                elif mt == ftc.MSG_FILE_GET:
                    obj = json.loads(pl.decode("utf-8"))
                    tid = int(obj["transferId"])
                    if self.locked:
                        ftc.send_frame(conn, ftc.MSG_FILE_CANCEL, json.dumps({"transferId": tid, "reason": "device-locked"}).encode())
                        continue
                    fpath = self.storage_dir / obj["name"]
                    if not fpath.is_file():
                        ftc.send_frame(conn, ftc.MSG_FILE_CANCEL, json.dumps({"transferId": tid, "reason": "file-not-found"}).encode())
                        continue
                    active_download = {"tid": tid, "path": fpath, "chunkSize": int(obj.get("chunkSize", 16384))}
                    ftc.send_frame(
                        conn,
                        ftc.MSG_FILE_OFFER,
                        json.dumps({"transferId": tid, "name": fpath.name, "size": fpath.stat().st_size, "sha256": ftc.sha256_file(fpath), "chunkSize": active_download["chunkSize"]}).encode(),
                    )
                elif mt == ftc.MSG_FILE_ACCEPT and active_download is not None:
                    obj = json.loads(pl.decode("utf-8"))
                    if obj.get("ok") and obj.get("transferId") == active_download["tid"]:
                        off = int(obj.get("offset", 0))
                        cs = active_download["chunkSize"]
                        with active_download["path"].open("rb") as f:
                            f.seek(off)
                            while True:
                                chunk = f.read(cs)
                                if not chunk:
                                    break
                                if self.corrupt_download:
                                    chunk = bytes([chunk[0] ^ 0xFF]) + chunk[1:]
                                ftc.send_frame(conn, ftc.MSG_FILE_CHUNK, struct.pack(">IQ", active_download["tid"], off) + chunk)
                                off += len(chunk)
        finally:
            try:
                conn.close()
            except OSError:
                pass


class TestFileTransferClient(unittest.TestCase):
    def test_upload_resume_and_download_resume_roundtrip(self) -> None:
        token = b"unit-test-ephemeral-token"
        with tempfile.TemporaryDirectory(prefix="yueyao-ftc-") as td:
            td_path = Path(td)
            srv_dir = td_path / "android"
            srv_dir.mkdir()
            src_file = td_path / "payload.bin"
            src_file.write_bytes(os.urandom(96 * 1024))
            expected_sha = ftc.sha256_file(src_file)

            srv = _MockDaemonServer(token, srv_dir)
            try:
                # 1. Partial upload -> disconnect -> resume upload
                with ftc.YueYaoSession("127.0.0.1", srv.port, token) as s1:
                    part = s1.upload_file(src_file, "payload.bin", transfer_id=1, chunk_size=16384, stop_after_bytes=32768)
                    self.assertTrue(part["partial"])
                    self.assertEqual(part["acked"], 32768)

                with ftc.YueYaoSession("127.0.0.1", srv.port, token) as s2:
                    up = s2.upload_file(src_file, "payload.bin", transfer_id=2, chunk_size=16384)
                    self.assertTrue(up["ok"])
                    self.assertTrue(up["resumed"])
                    self.assertEqual(up["start_offset"], 32768)
                    self.assertTrue(up["sha256_match"])

                    listing = s2.list_files()
                    self.assertTrue(listing["ok"])
                    self.assertTrue(any(f["name"] == "payload.bin" for f in listing["files"]))

                # 2. Partial download -> resume download via .part
                dl_part = td_path / "dl.part"
                dl_out = td_path / "downloaded.bin"
                with ftc.YueYaoSession("127.0.0.1", srv.port, token) as s3:
                    p_dl = s3.download_file("payload.bin", dl_out, transfer_id=3, chunk_size=16384, resume_part=dl_part, stop_after_bytes=32768)
                    self.assertTrue(p_dl["partial"])
                    self.assertEqual(p_dl["received"], 32768)

                with ftc.YueYaoSession("127.0.0.1", srv.port, token) as s4:
                    dl = s4.download_file("payload.bin", dl_out, transfer_id=4, chunk_size=16384, resume_part=dl_part)
                    self.assertTrue(dl["ok"])
                    self.assertTrue(dl["resumed"])
                    self.assertEqual(dl["start_offset"], 32768)
                    self.assertTrue(dl["sha256_match"])
                    self.assertEqual(ftc.sha256_file(dl_out), expected_sha)
                    self.assertFalse(dl_part.exists())
            finally:
                srv.close()

    def test_locked_device_refuses_list_upload_download(self) -> None:
        token = b"unit-test-ephemeral-token"
        with tempfile.TemporaryDirectory(prefix="yueyao-ftc-lock-") as td:
            td_path = Path(td)
            srv_dir = td_path / "android"
            srv_dir.mkdir()
            src_file = td_path / "a.bin"
            src_file.write_bytes(b"hello")

            srv = _MockDaemonServer(token, srv_dir, locked=True)
            try:
                with ftc.YueYaoSession("127.0.0.1", srv.port, token) as sess:
                    listing = sess.list_files()
                    self.assertFalse(listing["ok"])
                    self.assertEqual(listing["detail"], "device-locked")
                    with self.assertRaisesRegex(RuntimeError, "device-locked"):
                        sess.upload_file(src_file, "a.bin", transfer_id=10)
                    with self.assertRaisesRegex(RuntimeError, "device-locked"):
                        sess.download_file("a.bin", td_path / "out.bin", transfer_id=11)
            finally:
                srv.close()

    def test_upload_stall_timeout_raises_cleanly(self) -> None:
        token = b"unit-test-ephemeral-token"
        with tempfile.TemporaryDirectory(prefix="yueyao-ftc-stall-") as td:
            td_path = Path(td)
            srv_dir = td_path / "android"
            srv_dir.mkdir()
            src_file = td_path / "stall.bin"
            src_file.write_bytes(b"x" * 1024)

            srv = _MockDaemonServer(token, srv_dir, stall_upload=True)
            try:
                with ftc.YueYaoSession("127.0.0.1", srv.port, token) as sess:
                    with self.assertRaises(TimeoutError):
                        sess.upload_file(src_file, "stall.bin", transfer_id=20, stall_timeout_s=0.4)
            finally:
                srv.close()

    def test_download_sha256_mismatch_removes_corrupt_output(self) -> None:
        token = b"unit-test-ephemeral-token"
        with tempfile.TemporaryDirectory(prefix="yueyao-ftc-corrupt-") as td:
            td_path = Path(td)
            srv_dir = td_path / "android"
            srv_dir.mkdir()
            (srv_dir / "bad.bin").write_bytes(b"A" * 32768)
            out_file = td_path / "bad_out.bin"

            srv = _MockDaemonServer(token, srv_dir, corrupt_download=True)
            try:
                with ftc.YueYaoSession("127.0.0.1", srv.port, token) as sess:
                    res = sess.download_file("bad.bin", out_file, transfer_id=30, chunk_size=16384)
                    self.assertFalse(res["ok"])
                    self.assertFalse(res["sha256_match"])
                    self.assertFalse(out_file.exists(), "corrupt download output must be deleted on SHA-256 mismatch")
            finally:
                srv.close()

    def test_download_already_complete_part_finalizes_without_resend(self) -> None:
        token = b"unit-test-ephemeral-token"
        with tempfile.TemporaryDirectory(prefix="yueyao-ftc-fullpart-") as td:
            td_path = Path(td)
            srv_dir = td_path / "android"
            srv_dir.mkdir()
            payload = os.urandom(32768)
            (srv_dir / "done.bin").write_bytes(payload)
            part_file = td_path / "done.part"
            part_file.write_bytes(payload)
            out_file = td_path / "done_out.bin"

            srv = _MockDaemonServer(token, srv_dir)
            try:
                with ftc.YueYaoSession("127.0.0.1", srv.port, token) as sess:
                    res = sess.download_file("done.bin", out_file, transfer_id=31, chunk_size=16384, resume_part=part_file)
                    self.assertTrue(res["ok"])
                    self.assertTrue(res["resumed"])
                    self.assertEqual(res["start_offset"], len(payload))
                    self.assertEqual(res["transferred"], 0)
                    self.assertTrue(out_file.is_file())
                    self.assertEqual(out_file.read_bytes(), payload)
                    self.assertFalse(part_file.exists())
            finally:
                srv.close()

    def test_upload_immediate_server_cancel_raises_without_waiting(self) -> None:
        token = b"unit-test-ephemeral-token"
        with tempfile.TemporaryDirectory(prefix="yueyao-ftc-cancel-") as td:
            td_path = Path(td)
            srv_dir = td_path / "android"
            srv_dir.mkdir()
            src_file = td_path / "c.bin"
            src_file.write_bytes(b"hello")

            srv = _MockDaemonServer(token, srv_dir, cancel_upload_on_offer=True)
            try:
                with ftc.YueYaoSession("127.0.0.1", srv.port, token) as sess:
                    with self.assertRaisesRegex(RuntimeError, "server-rejected"):
                        sess.upload_file(src_file, "c.bin", transfer_id=32, stall_timeout_s=5.0)
            finally:
                srv.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
