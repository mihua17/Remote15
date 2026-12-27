#!/usr/bin/env python3
"""Build script for Remote15 Android app_process daemon dex jar.

Compiles Java sources against Android SDK android.jar and packages classes.dex
into android-server/daemon/build/remote15-daemon.jar using Android build-tools d8.
"""

import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path


def main() -> int:
    default_jdk = os.environ.get("JAVA_HOME", r"D:\android-toolchain\jdk-17")
    default_sdk = os.environ.get("ANDROID_SDK_ROOT") or os.environ.get("ANDROID_HOME") or r"D:\android-toolchain\android-sdk"

    parser = argparse.ArgumentParser(description="Build Remote15 Android daemon dex jar")
    parser.add_argument("--jdk", default=default_jdk, help="JDK 17 root directory")
    parser.add_argument("--sdk", default=default_sdk, help="Android SDK root directory")
    parser.add_argument("--platform", default="android-36", help="Android SDK platform (e.g. android-36)")
    parser.add_argument("--build-tools", default="36.0.0", help="Android build-tools version (e.g. 36.0.0)")
    args = parser.parse_args()

    daemon_dir = Path(__file__).resolve().parent
    src_dir = daemon_dir / "src"
    build_dir = daemon_dir / "build"
    classes_dir = build_dir / "classes"
    out_jar = build_dir / "remote15-daemon.jar"

    exe_ext = ".exe" if os.name == "nt" else ""
    d8_name = "d8.bat" if os.name == "nt" else "d8"

    javac = Path(args.jdk) / "bin" / f"javac{exe_ext}"
    android_jar = Path(args.sdk) / "platforms" / args.platform / "android.jar"
    d8 = Path(args.sdk) / "build-tools" / args.build_tools / d8_name

    for req in (javac, android_jar, d8):
        if not req.is_file():
            print(f"ERROR: missing required file: {req}", file=sys.stderr)
            return 2

    if classes_dir.exists():
        shutil.rmtree(classes_dir)
    classes_dir.mkdir(parents=True, exist_ok=True)

    java_files = sorted(str(p) for p in src_dir.rglob("*.java"))
    if not java_files:
        print(f"ERROR: no .java files under {src_dir}", file=sys.stderr)
        return 2

    print(f"Compiling {len(java_files)} Java files with {javac} against {android_jar} ...")
    res = subprocess.run(
        [
            str(javac),
            "-source", "11",
            "-target", "11",
            "-Xlint:-options",
            "-encoding", "UTF-8",
            "-classpath", str(android_jar),
            "-d", str(classes_dir),
            *java_files,
        ],
        check=False,
    )
    if res.returncode != 0:
        return res.returncode

    class_files = sorted(str(p) for p in classes_dir.rglob("*.class"))
    print(f"Dexing {len(class_files)} class files with {d8} ...")
    d8_cmd = ["cmd", "/c", str(d8)] if os.name == "nt" else [str(d8)]
    res = subprocess.run(
        [
            *d8_cmd,
            "--min-api", "29",
            "--lib", str(android_jar),
            "--output", str(out_jar),
            *class_files,
        ],
        check=False,
    )
    if res.returncode != 0:
        return res.returncode

    print(f"Built {out_jar} ({out_jar.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
