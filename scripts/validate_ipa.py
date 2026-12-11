#!/usr/bin/env python3
"""Validate the structure and arm64 payload of an unsigned iOS IPA."""

from __future__ import annotations

import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path


def run(*args: str) -> str:
    result = subprocess.run(args, check=True, text=True, capture_output=True)
    return result.stdout


def verify_arm64(binary: Path) -> None:
    subprocess.run(["lipo", str(binary), "-verify_arch", "arm64"], check=True)


def main() -> int:
    if len(sys.argv) != 2:
        raise SystemExit("usage: validate_ipa.py VisionClaude.ipa")
    ipa = Path(sys.argv[1])
    if not ipa.is_file() or ipa.stat().st_size == 0:
        raise SystemExit(f"IPA is missing or empty: {ipa}")

    with zipfile.ZipFile(ipa) as archive:
        bad_member = archive.testzip()
        if bad_member:
            raise SystemExit(f"Corrupt IPA member: {bad_member}")
        names = archive.namelist()
        app_plists = [name for name in names if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", name)]
        if len(app_plists) != 1:
            raise SystemExit(f"Expected one Payload/*.app/Info.plist, found {app_plists}")
        plist_member = app_plists[0]
        app_prefix = plist_member.removesuffix("Info.plist")
        with tempfile.TemporaryDirectory(prefix="visionclaude-ipa-") as temp_dir:
            archive.extractall(temp_dir)
            app = Path(temp_dir, *app_prefix.rstrip("/").split("/"))
            with (app / "Info.plist").open("rb") as handle:
                info = plistlib.load(handle)
            executable_name = info.get("CFBundleExecutable")
            if not executable_name:
                raise SystemExit("Info.plist has no CFBundleExecutable")
            executable = app / executable_name
            if not executable.is_file():
                raise SystemExit(f"App executable is missing: {executable}")
            verify_arm64(executable)

            linked_frameworks = set()
            for line in run("otool", "-L", str(executable)).splitlines()[1:]:
                match = re.search(r"@rpath/([^/]+\.framework)/", line)
                if match:
                    linked_frameworks.add(match.group(1))

            framework_dir = app / "Frameworks"
            for framework_name in sorted(linked_frameworks):
                framework_binary = framework_dir / framework_name / framework_name.removesuffix(".framework")
                if not framework_binary.is_file():
                    raise SystemExit(f"Referenced framework is not embedded: {framework_binary}")
                verify_arm64(framework_binary)

            if info.get("CFBundlePackageType") != "APPL":
                raise SystemExit("Payload bundle is not an iOS application")
            if info.get("CFBundleIdentifier") != "com.claudevision.app":
                raise SystemExit(f"Unexpected bundle identifier: {info.get('CFBundleIdentifier')!r}")

            print(f"IPA: {ipa} ({ipa.stat().st_size:,} bytes)")
            print(f"App: {info.get('CFBundleDisplayName')} ({info['CFBundleIdentifier']})")
            print(f"Executable: {executable_name} contains arm64")
            if linked_frameworks:
                print("Embedded arm64 frameworks: " + ", ".join(sorted(linked_frameworks)))
            else:
                print("Linked dynamic frameworks: none (SDK may be statically linked)")
            print("Payload layout and Info.plist: valid")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
