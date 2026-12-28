#!/usr/bin/env python3
"""Generate, sync, and validate YueYao's AltStore / SideStore / LCSign source JSON.

Examples:
  # Update repo-root altstore.json from a newly built YueYao.ipa for release v1.1.0:
  python tools/sync_altstore.py --ipa dist/YueYao.ipa --tag v1.1.0 --notes "v1.1.0 release notes..."

  # Validate local altstore.json schema and verify remote downloadURL/iconURL size via HTTP HEAD:
  python tools/sync_altstore.py --validate --verify-remote
"""

import argparse
import datetime as dt
import json
import plistlib
import sys
import urllib.error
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
    with zipfile.ZipFile(ipa_path, "r") as zf:
        plist_entries = [n for n in zf.namelist() if n.startswith("Payload/") and n.endswith(".app/Info.plist")]
        if not plist_entries:
            raise ValueError(f"No Payload/*.app/Info.plist found inside {ipa_path}")
        # Choose shallowest app bundle Info.plist
        plist_entries.sort(key=lambda s: s.count("/"))
        plist = plistlib.loads(zf.read(plist_entries[0]))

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
    source["featuredApps"] = [bundle_id]
    apps = source.setdefault("apps", [])
    app = next((a for a in apps if a.get("bundleIdentifier") == bundle_id), None)
    if app is None:
        if apps:
            app = apps[0]
            app["bundleIdentifier"] = bundle_id
        else:
            app = default_source_skeleton(bundle_id=bundle_id)["apps"][0]
            apps.append(app)

    entry = {
        "version": version,
        "buildVersion": str(build_version),
        "date": date_iso,
        "localizedDescription": notes,
        "downloadURL": download_url,
        "size": int(size),
        "minOSVersion": str(min_os_version),
    }

    versions = [
        v for v in app.get("versions", [])
        if not (str(v.get("version")) == version and str(v.get("buildVersion")) == str(build_version))
    ]
    versions.insert(0, entry)
    versions.sort(
        key=lambda v: (parse_version_tuple(str(v.get("version", "0"))), int(str(v.get("buildVersion", "0")) or "0")),
        reverse=True,
    )
    app["versions"] = versions
    return source


def validate_source_dict(data: dict[str, Any]) -> None:
    for key in REQUIRED_TOP_KEYS:
        if key not in data:
            raise ValueError(f"Missing top-level key: {key}")
    if not isinstance(data["featuredApps"], list) or not data["featuredApps"]:
        raise ValueError("featuredApps must be a non-empty list")
    if not isinstance(data["apps"], list) or not data["apps"]:
        raise ValueError("apps must be a non-empty list")

    bundle_ids = set()
    for idx, app in enumerate(data["apps"]):
        for key in REQUIRED_APP_KEYS:
            if key not in app:
                raise ValueError(f"apps[{idx}] missing key: {key}")
        bundle_ids.add(app["bundleIdentifier"])
        versions = app["versions"]
        if not isinstance(versions, list) or not versions:
            raise ValueError(f"apps[{idx}].versions must be a non-empty list")
        for vidx, ver in enumerate(versions):
            for key in REQUIRED_VERSION_KEYS:
                if key not in ver:
                    raise ValueError(f"apps[{idx}].versions[{vidx}] missing key: {key}")
            if not isinstance(ver["size"], int) or ver["size"] <= 0:
                raise ValueError(f"apps[{idx}].versions[{vidx}].size must be positive int")
            # Validate ISO-8601 date string
            date_s = str(ver["date"])
            dt.datetime.fromisoformat(date_s.replace("Z", "+00:00"))
            if not str(ver["downloadURL"]).startswith("https://"):
                raise ValueError(f"apps[{idx}].versions[{vidx}].downloadURL must be https://")

    for fid in data["featuredApps"]:
        if fid not in bundle_ids:
            raise ValueError(f"featuredApps entry {fid!r} not found in apps[].bundleIdentifier")


def head_url_size(url: str, timeout: float = 20.0) -> tuple[int, int]:
    req = urllib.request.Request(url, method="HEAD", headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        status = getattr(resp, "status", 200)
        cl = resp.headers.get("Content-Length")
        if cl is not None:
            return status, int(cl)
    # Fallback: GET first byte with Range header to read Content-Range total size
    req2 = urllib.request.Request(
        url, method="GET", headers={"User-Agent": USER_AGENT, "Range": "bytes=0-0"}
    )
    with urllib.request.urlopen(req2, timeout=timeout) as resp2:
        status = getattr(resp2, "status", 200)
        cr = resp2.headers.get("Content-Range", "")
        if "/" in cr:
            return status, int(cr.rsplit("/", 1)[1])
        cl2 = resp2.headers.get("Content-Length")
        return status, int(cl2) if cl2 is not None else -1


def verify_remote_urls(data: dict[str, Any]) -> None:
    icon_url = data["iconURL"]
    icon_status, icon_len = head_url_size(icon_url)
    print(f"HEAD iconURL -> HTTP {icon_status}, Content-Length={icon_len} ({icon_url})")
    if icon_status not in (200, 206) or icon_len <= 0:
        raise RuntimeError(f"iconURL check failed: HTTP {icon_status}, len={icon_len}")

    latest = data["apps"][0]["versions"][0]
    dl_url = latest["downloadURL"]
    expected_size = int(latest["size"])
    dl_status, dl_len = head_url_size(dl_url)
    print(
        f"HEAD downloadURL -> HTTP {dl_status}, Content-Length={dl_len}, "
        f"expected={expected_size} ({dl_url})"
    )
    if dl_status not in (200, 206):
        raise RuntimeError(f"downloadURL returned HTTP {dl_status}")
    if dl_len != expected_size:
        raise RuntimeError(f"downloadURL Content-Length mismatch: got {dl_len}, expected {expected_size}")
    print("Remote verification OK: downloadURL reachable and exact byte size matches!")


def main() -> int:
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
    parser.add_argument("--validate", action="store_true", help="Validate JSON schema")
    parser.add_argument("--verify-remote", action="store_true", help="HTTP HEAD verify iconURL and latest downloadURL")
    args = parser.parse_args()

    out_path = args.out or args.source
    if args.source.is_file():
        data = json.loads(args.source.read_text(encoding="utf-8"))
    else:
        data = default_source_skeleton(repo=args.repo)

    updating = bool(args.ipa or args.version or args.size)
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
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"Wrote updated AltStore source to {out_path}")

    if args.validate or args.verify_remote or not updating:
        validate_source_dict(data)
        latest = data["apps"][0]["versions"][0]
        print(
            f"Validated {out_path}: bundleId={data['apps'][0]['bundleIdentifier']} "
            f"latest={latest['version']} ({latest['buildVersion']}) size={latest['size']} bytes"
        )

    if args.verify_remote:
        verify_remote_urls(data)

    return 0


if __name__ == "__main__":
    sys.exit(main())
