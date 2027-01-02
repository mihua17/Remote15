#!/usr/bin/env python3
"""Generate, sync, and validate YueYao's AltStore / SideStore / LCSign source JSON.

Examples:
  # Update repo-root altstore.json from a newly built YueYao.ipa for release v1.1.0:
  python tools/sync_altstore.py --ipa dist/YueYao.ipa --tag v1.1.0 --notes "v1.1.0 release notes..."

  # Dry-run an update without modifying files on disk:
  python tools/sync_altstore.py --version 1.1.0 --build 7 --size 2015466 --dry-run

  # Validate local altstore.json schema and repository consistency (docs/icon.png, project.yml, CHANGELOG):
  python tools/sync_altstore.py --validate --check-repo

  # Also verify remote downloadURL/iconURL reachability and exact byte size via HTTP HEAD:
  python tools/sync_altstore.py --validate --verify-remote
"""

import argparse
import datetime as dt
import difflib
import json
import os
import plistlib
import re
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path
from typing import Any

DEFAULT_REPO = "mihua17/YueYao"
DEFAULT_BRANCH = "main"
DEFAULT_BUNDLE_ID = "com.dandan.Remote15"
DEFAULT_MIN_OS = "16.0"
DEFAULT_TINT = "#F07C44"
USER_AGENT = "YueYao-AltStore-Sync/1.1.0"

HEX_COLOR_RE = re.compile(r"^#[0-9A-Fa-f]{6}$")
SEMVER_RE = re.compile(r"^\d+(?:\.\d+){1,3}$")
BUILD_VER_RE = re.compile(r"^\d+$")
MIN_OS_RE = re.compile(r"^\d+(?:\.\d+){0,2}$")
RELEASE_TAG_URL_RE = re.compile(r"/releases/download/v([^/]+)/")

REQUIRED_TOP_KEYS = (
    "name",
    "subtitle",
    "description",
    "iconURL",
    "website",
    "tintColor",
    "featuredApps",
    "apps",
)
REQUIRED_APP_KEYS = (
    "name",
    "bundleIdentifier",
    "developerName",
    "subtitle",
    "localizedDescription",
    "iconURL",
    "tintColor",
    "versions",
)
REQUIRED_VERSION_KEYS = (
    "version",
    "buildVersion",
    "date",
    "localizedDescription",
    "downloadURL",
    "size",
    "minOSVersion",
)


def default_source_skeleton(repo: str = DEFAULT_REPO, bundle_id: str = DEFAULT_BUNDLE_ID) -> dict[str, Any]:
    raw_icon = f"https://raw.githubusercontent.com/{repo}/{DEFAULT_BRANCH}/docs/icon.png"
    website = f"https://github.com/{repo}"
    return {
        "name": "月遥 YueYao",
        "subtitle": "用 iPhone 低延迟远程控制已 root 的安卓手机",
        "description": (
            "月遥（YueYao）官方 AltStore / SideStore / LiveContainer (LCSign) 应用源，"
            "提供官方 GitHub Release 未签名 IPA，支持 120fps H.264 控屏、AAC-LC 音频、"
            "锁屏连接手动输 PIN 解锁、双向断点续传文件传输、同局域网自动判定与持久伪熄屏。"
        ),
        "iconURL": raw_icon,
        "website": website,
        "tintColor": DEFAULT_TINT,
        "featuredApps": [bundle_id],
        "apps": [
            {
                "name": "月遥",
                "bundleIdentifier": bundle_id,
                "developerName": repo.split("/")[0],
                "subtitle": "低延迟远程控制已 root 安卓手机",
                "localizedDescription": (
                    "用 iPhone 经局域网或 Tailscale 低延迟远程控制已 root 的安卓手机。\n"
                    "• 最高 120fps MediaCodec H.264 硬件编码与原画/720p/480p 动态切换\n"
                    "• 48kHz AAC-LC 系统音频流、真多点触控捏合缩放、整段中文上屏与双向剪贴板\n"
                    "• 锁屏连接与手动输 PIN 解锁（不绕过锁屏、不记录 PIN、防爆破限频）\n"
                    "• 双向分片文件传输（SHA-256 校验、断点续传、低优先队列不卡控屏与心跳）\n"
                    "• 同局域网自动判定、持久伪熄屏、HMAC-SHA256 鉴权与诊断日志"
                ),
                "iconURL": raw_icon,
                "tintColor": DEFAULT_TINT,
                "appPermissions": {
                    "entitlements": [],
                    "privacy": {
                        "NSLocalNetworkUsageDescription": "连接小米 15 进行远程控制",
                    },
                },
                "versions": [],
            }
        ],
    }


def extract_ipa_metadata(ipa_path: Path) -> dict[str, Any]:
    if not ipa_path.is_file():
        raise FileNotFoundError(f"IPA not found: {ipa_path}")
    size = ipa_path.stat().st_size
    if size <= 0:
        raise ValueError(f"IPA file is empty: {ipa_path}")
    with zipfile.ZipFile(ipa_path, "r") as zf:
        plist_entries = [n for n in zf.namelist() if n.startswith("Payload/") and n.endswith(".app/Info.plist")]
        if not plist_entries:
            raise ValueError(f"No Payload/*.app/Info.plist found inside {ipa_path}")
        # Choose shallowest app bundle Info.plist
        plist_entries.sort(key=lambda s: (s.count("/"), s))
        plist = plistlib.loads(zf.read(plist_entries[0]))
        if not isinstance(plist, dict):
            raise ValueError(f"Expected dict Info.plist inside {plist_entries[0]}")

    bundle_id = str(plist.get("CFBundleIdentifier") or DEFAULT_BUNDLE_ID).strip()
    version = str(plist.get("CFBundleShortVersionString") or "").strip()
    build_version = str(plist.get("CFBundleVersion") or "").strip()
    min_os = str(plist.get("MinimumOSVersion") or DEFAULT_MIN_OS).strip()
    if not version or not build_version:
        raise ValueError(f"Missing CFBundleShortVersionString/CFBundleVersion in {plist_entries[0]}")
    return {
        "bundleIdentifier": bundle_id,
        "version": version,
        "buildVersion": build_version,
        "minOSVersion": min_os,
        "size": int(size),
    }


def parse_version_tuple(ver: str) -> tuple[int, ...]:
    parts = []
    for p in ver.split("."):
        try:
            parts.append(int(p))
        except ValueError:
            parts.append(0)
    return tuple(parts)


def _parse_build_int(build: Any) -> int:
    s = str(build).strip()
    if s.isdigit():
        return int(s)
    m = re.match(r"^(\d+)", s)
    return int(m.group(1)) if m else 0


def _version_sort_key(ver_entry: dict[str, Any]) -> tuple[tuple[int, ...], int]:
    return (
        parse_version_tuple(str(ver_entry.get("version", "0"))),
        _parse_build_int(ver_entry.get("buildVersion", "0")),
    )


def _require_non_empty_str(obj: dict[str, Any], key: str, path: str) -> str:
    val = obj.get(key)
    if not isinstance(val, str) or not val.strip():
        raise ValueError(f"{path}.{key} must be a non-empty string")
    return val


def _require_https_url(val: Any, label: str) -> str:
    if not isinstance(val, str) or not val.strip():
        raise ValueError(f"{label} must be a non-empty https:// URL")
    parsed = urllib.parse.urlparse(val)
    if parsed.scheme != "https" or not parsed.netloc:
        raise ValueError(f"{label} must be a valid https:// URL with host: {val!r}")
    return val


def _require_hex_color(val: Any, label: str) -> str:
    if not isinstance(val, str) or not HEX_COLOR_RE.match(val):
        raise ValueError(f"{label} must be a #RRGGBB hex color: {val!r}")
    return val


def _require_iso8601_date(val: Any, label: str) -> str:
    if not isinstance(val, str) or not val.strip():
        raise ValueError(f"{label} must be an ISO-8601 date string")
    try:
        parsed = dt.datetime.fromisoformat(val.replace("Z", "+00:00"))
    except ValueError as exc:
        raise ValueError(f"{label} is not a valid ISO-8601 timestamp: {val!r}") from exc
    if "T" in val and parsed.tzinfo is None:
        raise ValueError(f"{label} with time component must include timezone (e.g. 'Z'): {val!r}")
    return val


def upsert_version(
    source: dict[str, Any],
    *,
    bundle_id: str,
    version: str,
    build_version: str,
    date_iso: str,
    notes: str,
    download_url: str,
    size: int,
    min_os_version: str,
) -> dict[str, Any]:
    featured = source.get("featuredApps")
    if isinstance(featured, list) and featured:
        if bundle_id not in featured:
            featured.insert(0, bundle_id)
    else:
        source["featuredApps"] = [bundle_id]

    apps = source.setdefault("apps", [])
    app = next((a for a in apps if isinstance(a, dict) and a.get("bundleIdentifier") == bundle_id), None)
    if app is None:
        if apps and isinstance(apps[0], dict):
            app = apps[0]
            app["bundleIdentifier"] = bundle_id
        else:
            app = default_source_skeleton(bundle_id=bundle_id)["apps"][0]
            apps.append(app)

    entry = {
        "version": str(version).strip(),
        "buildVersion": str(build_version).strip(),
        "date": str(date_iso).strip(),
        "localizedDescription": notes,
        "downloadURL": download_url,
        "size": int(size),
        "minOSVersion": str(min_os_version).strip(),
    }

    versions = [
        v for v in app.get("versions", [])
        if not (str(v.get("version")) == entry["version"] and str(v.get("buildVersion")) == entry["buildVersion"])
    ]
    versions.insert(0, entry)
    versions.sort(key=_version_sort_key, reverse=True)
    app["versions"] = versions
    return source


def validate_source_dict(data: dict[str, Any]) -> None:
    if not isinstance(data, dict):
        raise ValueError("Source root must be a JSON object")
    for key in REQUIRED_TOP_KEYS:
        if key not in data:
            raise ValueError(f"Missing top-level key: {key}")

    for key in ("name", "subtitle", "description"):
        _require_non_empty_str(data, key, "source")
    _require_https_url(data["iconURL"], "source.iconURL")
    _require_https_url(data["website"], "source.website")
    _require_hex_color(data["tintColor"], "source.tintColor")

    featured = data["featuredApps"]
    if not isinstance(featured, list) or not featured:
        raise ValueError("featuredApps must be a non-empty list")
    seen_featured: set[str] = set()
    for fidx, fid in enumerate(featured):
        if not isinstance(fid, str) or not fid.strip():
            raise ValueError(f"featuredApps[{fidx}] must be a non-empty string")
        if fid in seen_featured:
            raise ValueError(f"Duplicate featuredApps entry: {fid!r}")
        seen_featured.add(fid)

    apps = data["apps"]
    if not isinstance(apps, list) or not apps:
        raise ValueError("apps must be a non-empty list")

    bundle_ids: set[str] = set()
    for idx, app in enumerate(apps):
        app_path = f"apps[{idx}]"
        if not isinstance(app, dict):
            raise ValueError(f"{app_path} must be a JSON object")
        for key in REQUIRED_APP_KEYS:
            if key not in app:
                raise ValueError(f"{app_path} missing key: {key}")
        for key in ("name", "bundleIdentifier", "developerName", "subtitle", "localizedDescription"):
            _require_non_empty_str(app, key, app_path)
        _require_https_url(app["iconURL"], f"{app_path}.iconURL")
        _require_hex_color(app["tintColor"], f"{app_path}.tintColor")

        bid = app["bundleIdentifier"]
        if bid in bundle_ids:
            raise ValueError(f"Duplicate bundleIdentifier: {bid!r}")
        bundle_ids.add(bid)

        if "appPermissions" in app:
            perms = app["appPermissions"]
            if not isinstance(perms, dict):
                raise ValueError(f"{app_path}.appPermissions must be an object")
            if "entitlements" in perms:
                ent = perms["entitlements"]
                if not isinstance(ent, list) or not all(isinstance(x, str) and x.strip() for x in ent):
                    raise ValueError(f"{app_path}.appPermissions.entitlements must be a list of non-empty strings")
            if "privacy" in perms:
                priv = perms["privacy"]
                if not isinstance(priv, dict) or not all(
                    isinstance(k, str) and k.strip() and isinstance(v, str) and v.strip()
                    for k, v in priv.items()
                ):
                    raise ValueError(f"{app_path}.appPermissions.privacy must map non-empty strings to non-empty strings")

        versions = app["versions"]
        if not isinstance(versions, list) or not versions:
            raise ValueError(f"{app_path}.versions must be a non-empty list")

        seen_ver_pairs: set[tuple[str, str]] = set()
        prev_sort_key: tuple[tuple[int, ...], int] | None = None
        for vidx, ver in enumerate(versions):
            vpath = f"{app_path}.versions[{vidx}]"
            if not isinstance(ver, dict):
                raise ValueError(f"{vpath} must be a JSON object")
            for key in REQUIRED_VERSION_KEYS:
                if key not in ver:
                    raise ValueError(f"{vpath} missing key: {key}")

            ver_str = _require_non_empty_str(ver, "version", vpath)
            if not SEMVER_RE.match(ver_str):
                raise ValueError(f"{vpath}.version must be numeric semver (e.g. 1.1.0): {ver_str!r}")

            build_str = _require_non_empty_str(ver, "buildVersion", vpath)
            if not BUILD_VER_RE.match(build_str):
                raise ValueError(f"{vpath}.buildVersion must be a numeric string: {build_str!r}")

            min_os_str = _require_non_empty_str(ver, "minOSVersion", vpath)
            if not MIN_OS_RE.match(min_os_str):
                raise ValueError(f"{vpath}.minOSVersion must be a version string (e.g. 16.0): {min_os_str!r}")

            _require_non_empty_str(ver, "localizedDescription", vpath)
            _require_iso8601_date(ver["date"], f"{vpath}.date")
            dl_url = _require_https_url(ver["downloadURL"], f"{vpath}.downloadURL")

            size_val = ver["size"]
            if isinstance(size_val, bool) or not isinstance(size_val, int) or size_val <= 0:
                raise ValueError(f"{vpath}.size must be positive int")

            tag_match = RELEASE_TAG_URL_RE.search(dl_url)
            if tag_match and tag_match.group(1) != ver_str:
                raise ValueError(
                    f"{vpath}.downloadURL tag v{tag_match.group(1)} does not match version {ver_str}"
                )

            pair = (ver_str, build_str)
            if pair in seen_ver_pairs:
                raise ValueError(f"Duplicate version/build entry in {app_path}.versions: {pair}")
            seen_ver_pairs.add(pair)

            cur_key = _version_sort_key(ver)
            if prev_sort_key is not None and cur_key > prev_sort_key:
                raise ValueError(
                    f"{app_path}.versions must be sorted newest-first (descending); "
                    f"entry {vidx} ({ver_str} build {build_str}) out of order"
                )
            prev_sort_key = cur_key

    for fid in featured:
        if fid not in bundle_ids:
            raise ValueError(f"featuredApps entry {fid!r} not found in apps[].bundleIdentifier")


def validate_repo_consistency(data: dict[str, Any], repo_root: Path) -> list[str]:
    """Cross-check altstore.json against local repository files (docs/icon.png,
    ios-client/project.yml bundle/minOS/privacy, and CHANGELOG.md formal release entry).
    Intentionally does NOT require altstore.json latest version to match an unpublished
    test build version in project.yml.
    Returns list of human-readable check notes; raises ValueError on mismatch.
    """
    notes: list[str] = []
    app = data["apps"][0]
    latest = app["versions"][0]

    # 1. Local icon file check when iconURL references repo docs/icon.png
    icon_urls = [str(data.get("iconURL", "")), str(app.get("iconURL", ""))]
    if any(u.endswith("/docs/icon.png") for u in icon_urls):
        icon_file = repo_root / "docs" / "icon.png"
        if not icon_file.is_file() or icon_file.stat().st_size <= 0:
            raise ValueError(f"iconURL references docs/icon.png, but file is missing/empty: {icon_file}")
        notes.append(f"docs/icon.png present ({icon_file.stat().st_size} bytes)")

    # 2. ios-client/project.yml checks (bundleId, deploymentTarget, privacy description)
    project_yml = repo_root / "ios-client" / "project.yml"
    if project_yml.is_file():
        yml_text = project_yml.read_text(encoding="utf-8")
        prefix_m = re.search(r"^\s*bundleIdPrefix:\s*([^\s#]+)", yml_text, re.MULTILINE)
        target_m = re.search(r"^targets:\s*\r?\n\s{2}([A-Za-z0-9_]+):", yml_text, re.MULTILINE)
        if prefix_m and target_m:
            expected_bid = f"{prefix_m.group(1).strip()}.{target_m.group(1).strip()}"
            if app["bundleIdentifier"] != expected_bid:
                raise ValueError(
                    f"bundleIdentifier {app['bundleIdentifier']!r} != project.yml {expected_bid!r}"
                )
            notes.append(f"bundleIdentifier matches project.yml ({expected_bid})")

        ios_target_m = re.search(r'^\s*iOS:\s*"?([0-9.]+)"?', yml_text, re.MULTILINE)
        if ios_target_m:
            expected_min_os = ios_target_m.group(1).strip()
            if latest["minOSVersion"] != expected_min_os:
                raise ValueError(
                    f"latest minOSVersion {latest['minOSVersion']!r} != project.yml iOS {expected_min_os!r}"
                )
            notes.append(f"minOSVersion matches project.yml ({expected_min_os})")

        priv = app.get("appPermissions", {}).get("privacy", {})
        for key in priv:
            if f"{key}:" not in yml_text:
                raise ValueError(f"appPermissions.privacy key {key!r} not found in ios-client/project.yml")
        if priv:
            notes.append(f"appPermissions.privacy keys verified against project.yml ({len(priv)})")

    # 3. CHANGELOG.md formal release section check for all listed versions
    changelog = repo_root / "CHANGELOG.md"
    if changelog.is_file():
        cl_text = changelog.read_text(encoding="utf-8")
        checked_versions: list[str] = []
        for ver_entry in app["versions"]:
            ver_str = ver_entry["version"]
            heading = f"## [{ver_str}]"
            if heading not in cl_text:
                raise ValueError(f"AltStore version {ver_str!r} not found in CHANGELOG.md ({heading})")
            checked_versions.append(ver_str)
        notes.append(f"CHANGELOG.md contains formal release sections for {', '.join(checked_versions)}")

    return notes


def head_url_size(url: str, timeout: float = 20.0) -> tuple[int, int]:
    req = urllib.request.Request(url, method="HEAD", headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status = getattr(resp, "status", 200)
            cl = resp.headers.get("Content-Length")
            if cl is not None:
                return status, int(cl)
    except urllib.error.HTTPError as err:
        code = err.code
        try:
            err.close()
        except Exception:
            pass
        if code not in (403, 405, 501):
            raise

    # Fallback: GET first byte with Range header to read Content-Range total size
    req2 = urllib.request.Request(
        url, method="GET", headers={"User-Agent": USER_AGENT, "Range": "bytes=0-0"}
    )
    with urllib.request.urlopen(req2, timeout=timeout) as resp2:
        status = getattr(resp2, "status", 200)
        cr = resp2.headers.get("Content-Range", "")
        if "/" in cr:
            total_part = cr.rsplit("/", 1)[1].strip()
            if total_part.isdigit():
                return status, int(total_part)
        cl2 = resp2.headers.get("Content-Length")
        return status, int(cl2) if cl2 is not None else -1


def verify_remote_urls(data: dict[str, Any], *, all_versions: bool = False) -> None:
    checked_icons: set[str] = set()
    icon_urls = [data["iconURL"]] + [a["iconURL"] for a in data["apps"]]
    for icon_url in icon_urls:
        if icon_url in checked_icons:
            continue
        checked_icons.add(icon_url)
        icon_status, icon_len = head_url_size(icon_url)
        print(f"HEAD iconURL -> HTTP {icon_status}, Content-Length={icon_len} ({icon_url})")
        if icon_status not in (200, 206) or icon_len <= 0:
            raise RuntimeError(f"iconURL check failed: HTTP {icon_status}, len={icon_len}")

    versions_to_check = data["apps"][0]["versions"] if all_versions else [data["apps"][0]["versions"][0]]
    for ver in versions_to_check:
        dl_url = ver["downloadURL"]
        expected_size = int(ver["size"])
        dl_status, dl_len = head_url_size(dl_url)
        print(
            f"HEAD downloadURL ({ver['version']}) -> HTTP {dl_status}, Content-Length={dl_len}, "
            f"expected={expected_size} ({dl_url})"
        )
        if dl_status not in (200, 206):
            raise RuntimeError(f"downloadURL returned HTTP {dl_status}")
        if dl_len != expected_size:
            raise RuntimeError(
                f"downloadURL Content-Length mismatch for {ver['version']}: got {dl_len}, expected {expected_size}"
            )
    print("Remote verification OK: iconURL and downloadURL reachable with exact byte size match!")


def _atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".altstore-", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def main(argv: list[str] | None = None) -> int:
    repo_root = Path(__file__).resolve().parent.parent
    default_source = repo_root / "altstore.json"

    parser = argparse.ArgumentParser(description="Sync and validate YueYao AltStore/LCSign source JSON")
    parser.add_argument("--source", type=Path, default=default_source, help="Input altstore.json path")
    parser.add_argument("--out", type=Path, help="Output path (defaults to --source in-place)")
    parser.add_argument("--repo", default=DEFAULT_REPO, help="GitHub owner/repo (default: mihua17/YueYao)")
    parser.add_argument("--ipa", type=Path, help="Built YueYao.ipa to inspect Info.plist and exact byte size")
    parser.add_argument("--tag", help="Release tag (e.g. v1.1.0; defaults to v<version>)")
    parser.add_argument("--version", help="Override marketing version (e.g. 1.1.0)")
    parser.add_argument("--build", help="Override buildVersion (e.g. 7)")
    parser.add_argument("--size", type=int, help="Override IPA size in bytes (when --ipa not supplied)")
    parser.add_argument("--min-os", dest="min_os", help="Override minOSVersion (default: from IPA or 16.0)")
    parser.add_argument("--bundle-id", dest="bundle_id", help="Override bundleIdentifier")
    parser.add_argument("--date", help="ISO-8601 UTC date (defaults to current UTC time)")
    parser.add_argument("--notes", help="Release notes for localizedDescription")
    parser.add_argument("--notes-file", type=Path, help="Read release notes from UTF-8 text file")
    parser.add_argument("--download-url", dest="download_url", help="Override downloadURL")
    parser.add_argument("--dry-run", action="store_true", help="Compute and validate changes without writing any file")
    parser.add_argument("--validate", action="store_true", help="Validate JSON schema")
    parser.add_argument("--check-repo", action="store_true", help="Cross-check against docs/icon.png, project.yml, CHANGELOG.md")
    parser.add_argument("--verify-remote", action="store_true", help="HTTP HEAD verify iconURL and latest downloadURL")
    parser.add_argument("--verify-all-versions", action="store_true", help="With --verify-remote, verify every version entry")
    args = parser.parse_args(argv)

    out_path = args.out or args.source
    updating = bool(args.ipa or args.version or args.size)
    original_text = ""
    if args.source.is_file():
        try:
            original_text = args.source.read_text(encoding="utf-8")
            data = json.loads(original_text)
        except (OSError, json.JSONDecodeError) as exc:
            print(f"ERROR: failed to read/parse {args.source}: {exc}", file=sys.stderr)
            return 2
    else:
        if not updating:
            print(f"ERROR: source file not found: {args.source}", file=sys.stderr)
            return 2
        data = default_source_skeleton(repo=args.repo)
    try:
        if updating:
            meta: dict[str, Any] = {}
            if args.ipa:
                meta = extract_ipa_metadata(args.ipa)
                print(
                    f"Inspected IPA {args.ipa}: bundleId={meta['bundleIdentifier']} "
                    f"version={meta['version']} ({meta['buildVersion']}) "
                    f"minOS={meta['minOSVersion']} size={meta['size']} bytes"
                )
            bundle_id = args.bundle_id or meta.get("bundleIdentifier") or DEFAULT_BUNDLE_ID
            version = args.version or meta.get("version")
            build_ver = args.build or meta.get("buildVersion")
            size = args.size if args.size is not None else meta.get("size")
            min_os = args.min_os or meta.get("minOSVersion") or DEFAULT_MIN_OS
            if not version or not build_ver or not size:
                print("ERROR: --ipa or (--version, --build, --size) are required when updating", file=sys.stderr)
                return 2

            tag = args.tag or f"v{version}"
            dl_url = args.download_url or f"https://github.com/{args.repo}/releases/download/{tag}/YueYao.ipa"
            date_iso = args.date or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            if args.notes_file:
                notes = args.notes_file.read_text(encoding="utf-8").strip()
            elif args.notes:
                notes = args.notes
            else:
                notes = f"月遥 YueYao v{version} (build {build_ver}) 正式发布。"

            upsert_version(
                data,
                bundle_id=bundle_id,
                version=version,
                build_version=build_ver,
                date_iso=date_iso,
                notes=notes,
                download_url=dl_url,
                size=int(size),
                min_os_version=min_os,
            )
            validate_source_dict(data)
            rendered = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
            if args.dry_run:
                print(f"[DRY-RUN] Validated updated AltStore source (no file written to {out_path})")
                if original_text:
                    diff_lines = list(
                        difflib.unified_diff(
                            original_text.splitlines(keepends=True),
                            rendered.splitlines(keepends=True),
                            fromfile=str(args.source),
                            tofile=f"{out_path} (dry-run)",
                        )
                    )
                    if diff_lines:
                        print("".join(diff_lines), end="")
                    else:
                        print("[DRY-RUN] No diff against existing source.")
            else:
                _atomic_write_text(out_path, rendered)
                print(f"Wrote updated AltStore source to {out_path}")

        if args.validate or args.check_repo or args.verify_remote or not updating:
            validate_source_dict(data)
            latest = data["apps"][0]["versions"][0]
            print(
                f"Validated {out_path}: bundleId={data['apps'][0]['bundleIdentifier']} "
                f"latest={latest['version']} ({latest['buildVersion']}) size={latest['size']} bytes "
                f"versions={len(data['apps'][0]['versions'])}"
            )

        if args.check_repo:
            repo_notes = validate_repo_consistency(data, repo_root)
            for note in repo_notes:
                print(f"Repo consistency OK: {note}")

        if args.verify_remote:
            verify_remote_urls(data, all_versions=args.verify_all_versions)
    except (ValueError, FileNotFoundError, RuntimeError, zipfile.BadZipFile) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
