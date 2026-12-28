#!/usr/bin/env python3
"""Validate the device preview bundle before wrapping it in an unsigned IPA."""
import argparse
import plistlib
import re
import subprocess
from pathlib import Path

from audit_macos_bundle import audit_bundle


def audit_mobile_runtime(bundle):
    required = [
        "Frameworks/NodeMobile.framework/NodeMobile",
        "SpiderGateway/mobile-entry.mjs",
        "SpiderGateway/mobile-catvod-process.mjs",
        "SpiderGateway/mobile-catvod-worker.mjs",
        "SpiderGateway/mobile-file-descriptors.mjs",
        "SpiderGateway/catvod-runner.mjs",
        "LICENSE.node.txt",
    ]
    return [(relative, "missing mobile script runtime") for relative in required
            if not (bundle / relative).is_file()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    args = parser.parse_args()
    try:
        info = plistlib.loads((args.bundle / "Info.plist").read_bytes())
    except (OSError, ValueError, plistlib.InvalidFileException):
        parser.error("missing or invalid app Info.plist")
    issues = []
    if info.get("CFBundleExecutable") != "TVBox" or not (args.bundle / "TVBox").is_file():
        parser.error("not a TVBox application bundle")
    if info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"] or info.get("DTPlatformName") != "iphoneos":
        issues.append(("Info.plist", "not an iOS device application"))
    if set(info.get("UIDeviceFamily", [])) != {1, 2}:
        issues.append(("Info.plist", "preview must support both iPhone and iPad"))
    version = str(info.get("CFBundleShortVersionString", ""))
    build = str(info.get("CFBundleVersion", ""))
    if not re.fullmatch(r"\d+\.\d+(?:\.\d+)?", version) or not re.fullmatch(r"\d+", build):
        issues.append(("Info.plist", "invalid version or build number"))
    if str(info.get("TVBoxCloudSyncEnabled", "")).lower() not in {"no", "false", "0"}:
        issues.append(("Info.plist", "unsigned preview cannot enable CloudKit"))
    if not str(info.get("TVBoxCloudContainer", "")).startswith("iCloud."):
        issues.append(("Info.plist", "unexpanded shared cloud configuration"))

    executable = args.bundle / "TVBox"
    architectures = subprocess.check_output(["xcrun", "lipo", "-archs", str(executable)], text=True).split()
    if not architectures or not set(architectures).issubset({"arm64", "arm64e"}):
        issues.append(("TVBox", "unexpected device architectures"))
    load_commands = subprocess.check_output(["xcrun", "vtool", "-show-build", str(executable)], text=True)
    platforms = re.findall(r"^\s*platform\s+(\S+)\s*$", load_commands, re.MULTILINE)
    if not platforms or any(platform != "IOS" for platform in platforms):
        issues.append(("TVBox", "Mach-O is not built for iOS devices"))
    issues += audit_mobile_runtime(args.bundle)
    libraries = subprocess.check_output(["xcrun", "otool", "-L", str(executable)], text=True)
    if "@rpath/NodeMobile.framework/NodeMobile" not in libraries:
        issues.append(("TVBox", "mobile script runtime is not linked"))
    repository = Path(__file__).resolve().parent.parent
    issues += audit_bundle(args.bundle, [Path.home(), repository, (repository / "build/DerivedData").resolve()],
                           "TVBoxPresets.json")
    for relative, category in issues:
        print(f"iOS bundle audit failed: {relative}: {category}")
    if issues:
        return 1
    print(f"iOS device bundle audit passed ({version} build {build}; empty presets, no private files or local paths)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
