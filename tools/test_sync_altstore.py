#!/usr/bin/env python3
"""Unit tests for altstore.json schema, formal v1.1.0 consistency, and tools/sync_altstore.py."""

import copy
import io
import json
import plistlib
import sys
import tempfile
import unittest
import urllib.error
import zipfile
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

TOOLS_DIR = Path(__file__).resolve().parent
REPO_ROOT = TOOLS_DIR.parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import sync_altstore  # noqa: E402


def _make_fake_ipa(
    path: Path,
    *,
    bundle_id: str = "com.dandan.Remote15",
    version: str = "1.2.0",
    build: str = "9",
    min_os: str = "16.0",
    include_nested_plugin: bool = False,
) -> Path:
    plist = {
        "CFBundleIdentifier": bundle_id,
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "MinimumOSVersion": min_os,
    }
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_STORED) as zf:
        if include_nested_plugin:
            zf.writestr(
                "Payload/Remote15.app/PlugIns/Ext.app/Info.plist",
                plistlib.dumps(
                    {
                        "CFBundleIdentifier": "com.dandan.Remote15.ext",
                        "CFBundleShortVersionString": "0.0.1",
                        "CFBundleVersion": "1",
                    }
                ),
            )
        zf.writestr("Payload/Remote15.app/Info.plist", plistlib.dumps(plist))
        zf.writestr("Payload/Remote15.app/Remote15", b"\x00" * 2048)
    return path


class TestAltStoreRepoSource(unittest.TestCase):
    def setUp(self) -> None:
        self.altstore_path = REPO_ROOT / "altstore.json"
        self.data = json.loads(self.altstore_path.read_text(encoding="utf-8"))

    def test_repo_altstore_schema_and_formal_v110_consistency(self) -> None:
        sync_altstore.validate_source_dict(self.data)
        notes = sync_altstore.validate_repo_consistency(self.data, REPO_ROOT)
        self.assertGreaterEqual(len(notes), 3)

        app = self.data["apps"][0]
        latest = app["versions"][0]
        # Formal release MUST stay v1.1.0 (build 7, exact IPA size 2015466B) — never bumped to unpublished test build
        self.assertEqual(app["bundleIdentifier"], "com.dandan.Remote15")
        self.assertEqual(latest["version"], "1.1.0")
        self.assertEqual(latest["buildVersion"], "7")
        self.assertEqual(latest["size"], 2015466)
        self.assertEqual(latest["minOSVersion"], "16.0")
        self.assertEqual(
            latest["downloadURL"],
            "https://github.com/mihua17/YueYao/releases/download/v1.1.0/YueYao.ipa",
        )
        self.assertEqual(len(app["versions"]), 2)
        self.assertEqual(app["versions"][1]["version"], "1.0.1")

    def test_cli_validate_and_check_repo(self) -> None:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = sync_altstore.main(["--source", str(self.altstore_path), "--validate", "--check-repo"])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("latest=1.1.0 (7)", out)
        self.assertIn("Repo consistency OK", out)


class TestSyncAltStoreValidation(unittest.TestCase):
    def _valid_copy(self) -> dict:
        return json.loads((REPO_ROOT / "altstore.json").read_text(encoding="utf-8"))

    def test_rejects_non_dict_and_missing_keys(self) -> None:
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict([])  # type: ignore[arg-type]
        bad = self._valid_copy()
        del bad["tintColor"]
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(bad)

    def test_rejects_bool_size_trap_and_non_positive_size(self) -> None:
        for bad_size in (True, False, 0, -100, "2015466"):
            bad = self._valid_copy()
            bad["apps"][0]["versions"][0]["size"] = bad_size
            with self.assertRaises(ValueError, msg=f"size={bad_size!r} should fail"):
                sync_altstore.validate_source_dict(bad)

    def test_rejects_invalid_urls_and_tint_colors(self) -> None:
        bad_url = self._valid_copy()
        bad_url["iconURL"] = "http://example.com/icon.png"
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(bad_url)

        bad_host = self._valid_copy()
        bad_host["apps"][0]["versions"][0]["downloadURL"] = "https:///YueYao.ipa"
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(bad_host)

        bad_tint = self._valid_copy()
        bad_tint["tintColor"] = "orange"
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(bad_tint)

    def test_rejects_unsorted_duplicate_and_tag_mismatched_versions(self) -> None:
        # Unsorted (older first)
        unsorted = self._valid_copy()
        unsorted["apps"][0]["versions"].reverse()
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(unsorted)

        # Duplicate version/build
        dup = self._valid_copy()
        dup["apps"][0]["versions"].append(copy.deepcopy(dup["apps"][0]["versions"][0]))
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(dup)

        # Download URL tag mismatch
        mismatch = self._valid_copy()
        mismatch["apps"][0]["versions"][0]["downloadURL"] = (
            "https://github.com/mihua17/YueYao/releases/download/v9.9.9/YueYao.ipa"
        )
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(mismatch)

    def test_rejects_bad_dates_semver_and_permissions(self) -> None:
        bad_date = self._valid_copy()
        bad_date["apps"][0]["versions"][0]["date"] = "2026-12-28T13:02:24"  # missing timezone
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(bad_date)

        bad_ver = self._valid_copy()
        bad_ver["apps"][0]["versions"][0]["version"] = "v1.1.0"
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(bad_ver)

        bad_perms = self._valid_copy()
        bad_perms["apps"][0]["appPermissions"]["privacy"] = {"NSLocalNetworkUsageDescription": ""}
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(bad_perms)

        bad_featured = self._valid_copy()
        bad_featured["featuredApps"] = ["com.unknown.App"]
        with self.assertRaises(ValueError):
            sync_altstore.validate_source_dict(bad_featured)


class TestSyncAltStoreOperations(unittest.TestCase):
    def test_extract_ipa_metadata_prefers_shallowest_plist(self) -> None:
        with tempfile.TemporaryDirectory(prefix="yueyao-ipa-") as td:
            ipa = _make_fake_ipa(Path(td) / "YueYao.ipa", version="1.2.3", build="12", include_nested_plugin=True)
            meta = sync_altstore.extract_ipa_metadata(ipa)
            self.assertEqual(meta["bundleIdentifier"], "com.dandan.Remote15")
            self.assertEqual(meta["version"], "1.2.3")
            self.assertEqual(meta["buildVersion"], "12")
            self.assertEqual(meta["minOSVersion"], "16.0")
            self.assertEqual(meta["size"], ipa.stat().st_size)

    def test_dry_run_validates_and_never_modifies_disk(self) -> None:
        with tempfile.TemporaryDirectory(prefix="yueyao-dryrun-") as td:
            td_path = Path(td)
            src_file = td_path / "altstore.json"
            original_text = (REPO_ROOT / "altstore.json").read_text(encoding="utf-8")
            src_file.write_text(original_text, encoding="utf-8")
            ipa = _make_fake_ipa(td_path / "YueYao.ipa", version="1.2.0", build="9")

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = sync_altstore.main(
                    [
                        "--source",
                        str(src_file),
                        "--ipa",
                        str(ipa),
                        "--date",
                        "2027-01-02T12:00:00Z",
                        "--notes",
                        "Dry-run test release",
                        "--dry-run",
                        "--validate",
                    ]
                )
            self.assertEqual(rc, 0)
            out = buf.getvalue()
            self.assertIn("[DRY-RUN]", out)
            self.assertIn("latest=1.2.0 (9)", out)
            # Source file on disk MUST be byte-for-byte unchanged!
            self.assertEqual(src_file.read_text(encoding="utf-8"), original_text)

    def test_atomic_write_and_upsert_dedup_sorting(self) -> None:
        with tempfile.TemporaryDirectory(prefix="yueyao-write-") as td:
            td_path = Path(td)
            out_file = td_path / "altstore.json"
            out_file.write_text((REPO_ROOT / "altstore.json").read_text(encoding="utf-8"), encoding="utf-8")

            # Re-sync existing 1.1.0 (7) -> must update in-place without duplicating
            rc = sync_altstore.main(
                [
                    "--source",
                    str(out_file),
                    "--version",
                    "1.1.0",
                    "--build",
                    "7",
                    "--size",
                    "2015466",
                    "--date",
                    "2026-12-28T13:02:24Z",
                    "--notes",
                    "Updated notes",
                    "--validate",
                ]
            )
            self.assertEqual(rc, 0)
            updated = json.loads(out_file.read_text(encoding="utf-8"))
            self.assertEqual(len(updated["apps"][0]["versions"]), 2)
            self.assertEqual(updated["apps"][0]["versions"][0]["localizedDescription"], "Updated notes")

    def test_head_url_size_falls_back_to_range_get_on_http_405(self) -> None:
        class _FakeResp:
            def __init__(self, status: int, headers: dict[str, str]):
                self.status = status
                self.headers = headers

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

        calls = []

        def fake_urlopen(req, timeout=20.0):
            calls.append((req.get_method(), req.get_header("Range")))
            if req.get_method() == "HEAD":
                raise urllib.error.HTTPError(req.full_url, 405, "Method Not Allowed", {}, None)
            return _FakeResp(206, {"Content-Range": "bytes 0-0/2015466"})

        with mock.patch.object(sync_altstore.urllib.request, "urlopen", side_effect=fake_urlopen):
            status, size = sync_altstore.head_url_size("https://example.invalid/YueYao.ipa")
        self.assertEqual(status, 206)
        self.assertEqual(size, 2015466)
        self.assertEqual(calls, [("HEAD", None), ("GET", "bytes=0-0")])

    def test_missing_source_without_update_returns_exit_2(self) -> None:
        with tempfile.TemporaryDirectory(prefix="yueyao-missing-") as td:
            missing = Path(td) / "does_not_exist.json"
            err_buf = io.StringIO()
            with mock.patch.object(sys, "stderr", err_buf):
                rc = sync_altstore.main(["--source", str(missing), "--check-repo"])
            self.assertEqual(rc, 2)
            self.assertIn("source file not found", err_buf.getvalue())

    def test_repo_consistency_rejects_unreleased_version_missing_from_changelog(self) -> None:
        bad = json.loads((REPO_ROOT / "altstore.json").read_text(encoding="utf-8"))
        bad["apps"][0]["versions"].insert(
            0,
            {
                "version": "1.1.1",
                "buildVersion": "8",
                "date": "2027-01-02T12:00:00Z",
                "localizedDescription": "Unpublished test build",
                "downloadURL": "https://github.com/mihua17/YueYao/releases/download/v1.1.1/YueYao.ipa",
                "size": 2015466,
                "minOSVersion": "16.0",
            },
        )
        with self.assertRaisesRegex(ValueError, "CHANGELOG.md"):
            sync_altstore.validate_repo_consistency(bad, REPO_ROOT)


if __name__ == "__main__":
    unittest.main(verbosity=2)
