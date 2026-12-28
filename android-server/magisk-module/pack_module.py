#!/usr/bin/env python3
"""Packages the 月遥 YueYao (Remote15) KernelSU / Magisk autostart module zip.

Bundles module.prop, customize.sh, service.sh (with LF line endings and 0755 mode), and the
compiled android-server/daemon/build/remote15-daemon.jar into:
  android-server/magisk-module/build/YueYao-ksu-module.zip
"""

import sys
import zipfile
from pathlib import Path


def add_unix_file(zf: zipfile.ZipFile, arcname: str, data: bytes, mode: int) -> None:
    info = zipfile.ZipInfo(arcname)
    info.create_system = 3  # Unix
    info.external_attr = (mode & 0xFFFF) << 16
    info.compress_type = zipfile.ZIP_DEFLATED
    zf.writestr(info, data)


def main() -> int:
    mod_dir = Path(__file__).resolve().parent
    daemon_jar = mod_dir.parent / "daemon" / "build" / "remote15-daemon.jar"
    if not daemon_jar.is_file():
        print(f"ERROR: daemon jar missing ({daemon_jar}); run android-server/daemon/build.py first", file=sys.stderr)
        return 2

    out_dir = mod_dir / "build"
    out_dir.mkdir(parents=True, exist_ok=True)
    out_zip = out_dir / "YueYao-ksu-module.zip"

    prop_bytes = (mod_dir / "module.prop").read_bytes().replace(b"\r\n", b"\n")
    cust_bytes = (mod_dir / "customize.sh").read_bytes().replace(b"\r\n", b"\n")
    svc_bytes = (mod_dir / "service.sh").read_bytes().replace(b"\r\n", b"\n")
    jar_bytes = daemon_jar.read_bytes()

    with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        add_unix_file(zf, "module.prop", prop_bytes, 0o644)
        add_unix_file(zf, "customize.sh", cust_bytes, 0o755)
        add_unix_file(zf, "service.sh", svc_bytes, 0o755)
        add_unix_file(zf, "remote15-daemon.jar", jar_bytes, 0o644)

    print(f"Packaged {out_zip} ({out_zip.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
