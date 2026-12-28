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


def add_tweak_version(root: dict, tweak: str) -> None:
    # Sideloading apps offer an update only when this version goes up, and YouTube's
    # stays the same across releases on one base. Put the YTKACE version in the last
    # part: YTKACE 1.3.2 on YouTube 21.51.1 is 21.51.10302. CFBundleVersion keeps
    # YouTube's version, and SideloadCompatibility.mm puts it back at launch.
    youtube = root["CFBundleVersion"].split(".")
    major, minor, patch = ([int(part) for part in tweak.split(".")] + [0, 0])[:3]
    if minor > 99 or patch > 99:
        raise ValueError(f"YTKACE version {tweak} does not fit in two digits per part")
    root["CFBundleShortVersionString"] = (
        f"{youtube[0]}.{youtube[1]}.{major * 10000 + minor * 100 + patch}")


def main() -> int:
    if len(sys.argv) not in (2, 3):
        return 2
    path = pathlib.Path(sys.argv[1])
    with path.open("rb") as handle:
        root = plistlib.load(handle)
    enable_file_access(root)
    enable_ipad_icons(root)
    if len(sys.argv) == 3:
        add_tweak_version(root, sys.argv[2])
    with path.open("wb") as handle:
        plistlib.dump(root, handle, fmt=plistlib.FMT_BINARY, sort_keys=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
