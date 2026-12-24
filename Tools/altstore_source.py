#!/usr/bin/env python3
"""Write an AltStore/SideStore source (apps.json) for the newest release that has IPAs.

usage: altstore_source.py owner/repo output.json
"""

import json
import pathlib
import plistlib
import re
import struct
import subprocess
import sys
import tempfile
import zipfile


def newest_release(releases: list) -> dict | None:
    for release in releases:
        if release["draft"] or release["prerelease"]:
            continue
        if any(asset["name"].endswith(".ipa") for asset in release["assets"]):
            return release
    return None


def entitlements(binary: bytes) -> dict:
    """The entitlements in a thin 64-bit Mach-O's code signature."""
    if binary[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError("not a thin 64-bit Mach-O")
    offset = 32
    for _ in range(struct.unpack_from("<I", binary, 16)[0]):
        command, size = struct.unpack_from("<II", binary, offset)
        if command == 0x1D:  # LC_CODE_SIGNATURE
            start = struct.unpack_from("<I", binary, offset + 8)[0]
            for index in range(struct.unpack_from(">I", binary, start + 8)[0]):
                blob = start + struct.unpack_from(">I", binary, start + 16 + index * 8)[0]
                magic, length = struct.unpack_from(">II", binary, blob)
                if magic == 0xFADE7171:  # XML entitlements
                    return plistlib.loads(binary[blob + 8:blob + length])
        offset += size
    return {}


def read_ipa(path: pathlib.Path) -> tuple[dict, set, dict]:
    """The app's Info.plist, and the entitlements and privacy texts of the app and its extensions."""
    keys, privacy, app = set(), {}, {}
    with zipfile.ZipFile(path) as archive:
        for name in archive.namelist():
            match = re.fullmatch(r"(Payload/[^/]+\.app/(?:PlugIns/[^/]+\.appex/)?)Info\.plist", name)
            if match is None:
                continue
            info = plistlib.loads(archive.read(name))
            if match[1].endswith(".app/"):
                app = info
            values = entitlements(archive.read(match[1] + info["CFBundleExecutable"]))
            keys.update(key for key, value in values.items()
                        if key not in ("application-identifier", "com.apple.developer.team-identifier")
                        and not (key == "get-task-allow" and value is False))
            privacy.update({key: value for key, value in info.items()
                            if re.fullmatch(r".+UsageDescription", key)})
    return app, keys, privacy


def version_entry(release: dict, asset: dict, info: dict) -> dict:
    # AltStore and SideStore check the version and build against the IPA.
    return {
        "version": info["CFBundleShortVersionString"],
        "buildVersion": info["CFBundleVersion"],
        "date": release["published_at"],
        "localizedDescription": f"YTKACE {release['tag_name']}\n\n{release['body'] or ''}".strip(),
        "downloadURL": asset["browser_download_url"],
        "size": asset["size"],
        "minOSVersion": info.get("MinimumOSVersion", "16.0"),
    }


def build_source(repo: str, versions: list, keys: set, privacy: dict) -> dict:
    owner, name = repo.split("/")
    pages = f"https://{owner}.github.io/{name}"
    # Newest YouTube first: the apps offer the first one the device can run.
    versions = sorted(versions, key=lambda v: [int(p) for p in v["version"].split(".")],
                      reverse=True)
    return {
        "name": "YTKACE",
        "identifier": f"io.github.{owner.lower()}.{name.lower()}",
        "website": pages,
        "apps": [{
            "name": "YTKACE",
            "bundleIdentifier": "com.google.ios.youtube",
            "developerName": owner,
            "subtitle": "Open-source YouTube enhancement for iOS",
            "localizedDescription": "Downloads, SponsorBlock, background playback, and no ads.",
            "iconURL": f"{pages}/screenshots/audio-player.png",
            "tintColor": "BF0013",
            "versions": versions,
            # AltStore refuses an app with an entitlement or privacy text not listed here.
            "appPermissions": {"entitlements": sorted(keys), "privacy": dict(sorted(privacy.items()))},
        }],
        "news": [],
    }


def main() -> int:
    if len(sys.argv) != 3:
        return 2
    repo, output = sys.argv[1:]
    release = newest_release(json.loads(subprocess.check_output(
        ["gh", "api", f"repos/{repo}/releases?per_page=30"])))
    if release is None:
        print("no release with an IPA", file=sys.stderr)
        return 1
    versions, keys, privacy = [], set(), {}
    with tempfile.TemporaryDirectory() as directory:
        subprocess.run(["gh", "release", "download", release["tag_name"], "--repo", repo,
                        "--pattern", "*.ipa", "--dir", directory], check=True)
        for asset in release["assets"]:
            if asset["name"].endswith(".ipa"):
                info, app_keys, app_privacy = read_ipa(pathlib.Path(directory) / asset["name"])
                versions.append(version_entry(release, asset, info))
                keys |= app_keys
                privacy |= app_privacy
    pathlib.Path(output).write_text(json.dumps(build_source(repo, versions, keys, privacy), indent=2) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
