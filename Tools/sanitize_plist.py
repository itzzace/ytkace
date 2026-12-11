#!/usr/bin/env python3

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


def main() -> int:
    if len(sys.argv) != 2:
        return 2
    path = pathlib.Path(sys.argv[1])
    with path.open("rb") as handle:
        root = plistlib.load(handle)
    enable_file_access(root)
    enable_ipad_icons(root)
    with path.open("wb") as handle:
        plistlib.dump(root, handle, fmt=plistlib.FMT_BINARY, sort_keys=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
