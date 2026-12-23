#!/usr/bin/env python3

import os
import pathlib
import plistlib
import sys


def enable_file_access(root: dict) -> None:
    root["UIFileSharingEnabled"] = True
    root["LSSupportsOpeningDocumentsInPlace"] = True
    modes = root.get("UIBackgroundModes")
    if not isinstance(modes, list):
        modes = []
    if "audio" not in modes:
        modes.append("audio")
    root["UIBackgroundModes"] = modes


def enable_ipad_icons(root: dict) -> None:
    # YouTube lists its Premium app icons for iPhone only; give iPad the same set so
    # YTKACE's App Icon setting works there too.
    phone = root.get("CFBundleIcons")
    ipad = root.get("CFBundleIcons~ipad")
    if not isinstance(phone, dict) or not isinstance(ipad, dict):
        return
    alternates = phone.get("CFBundleAlternateIcons")
    if isinstance(alternates, dict) and "CFBundleAlternateIcons" not in ipad:
        ipad["CFBundleAlternateIcons"] = alternates


def stamp_build(root: dict, tweak: str) -> None:
    # AltStore offers an update when the version or the build changes, and
    # YouTube's stay the same across releases on one base: put the YTKACE
    # version in the last part of the build (21.51 and 1.3.1: 21.51.10301).
    youtube = root["CFBundleShortVersionString"].split(".")
    major, minor, patch = ([int(part) for part in tweak.split(".")] + [0, 0])[:3]
    root["CFBundleVersion"] = f"{youtube[0]}.{youtube[1]}.{major * 10000 + minor * 100 + patch}"


def main() -> int:
    if len(sys.argv) != 2:
        return 2
    path = pathlib.Path(sys.argv[1])
    with path.open("rb") as handle:
        root = plistlib.load(handle)
    enable_file_access(root)
    enable_ipad_icons(root)
    tweak = os.environ.get("YTKACE_VERSION")
    if tweak:
        stamp_build(root, tweak)
    with path.open("wb") as handle:
        plistlib.dump(root, handle, fmt=plistlib.FMT_BINARY, sort_keys=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
