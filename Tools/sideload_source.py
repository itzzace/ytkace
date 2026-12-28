#!/usr/bin/env python3
"""Print the AltStore-format source (apps.json) for one release.

usage: sideload_source.py release.json ipa_dir owner/repo

release.json is the release from GitHub's API and ipa_dir holds its IPAs.
"""

import json
import pathlib
import plistlib
import re
import struct
import sys
import zipfile

MH_MAGIC_64 = 0xFEEDFACF
LC_CODE_SIGNATURE = 0x1D
SIGNATURE_MAGIC = 0xFADE0CC0
ENTITLEMENTS_MAGIC = 0xFADE7171
BUNDLE = re.compile(r"(Payload/[^/]+\.app/(?:(?:PlugIns|Extensions)/[^/]+\.appex/)?)Info\.plist")


def entitlements(binary: bytes) -> dict:
    if struct.unpack_from("<I", binary)[0] != MH_MAGIC_64:
        raise ValueError("not a thin 64-bit Mach-O")
    offset = 32
    for _ in range(struct.unpack_from("<I", binary, 16)[0]):
        command, size, start = struct.unpack_from("<III", binary, offset)
        if command == LC_CODE_SIGNATURE:
            magic, _, count = struct.unpack_from(">III", binary, start)
            if magic != SIGNATURE_MAGIC:
                raise ValueError("unreadable code signature")
            for index in range(count):
                blob = start + struct.unpack_from(">I", binary, start + 16 + index * 8)[0]
                magic, length = struct.unpack_from(">II", binary, blob)
                if magic == ENTITLEMENTS_MAGIC:
                    return plistlib.loads(binary[blob + 8:blob + length])
        offset += size
    return {}


def read_ipa(path: pathlib.Path) -> tuple[dict, set, dict]:
    """The app's Info.plist, then the entitlements and privacy texts of the app and its extensions."""
    app, keys, privacy = {}, set(), {}
    with zipfile.ZipFile(path) as archive:
        for name in archive.namelist():
            match = BUNDLE.fullmatch(name)
            if match is None:
                continue
            info = plistlib.loads(archive.read(name))
            if match[1].endswith(".app/"):
                app = info
            keys.update(entitlements(archive.read(match[1] + info["CFBundleExecutable"])))
            privacy.update({key: text for key, text in info.items() if key.endswith("UsageDescription")})
    # Every signed app has these two, and AltStore leaves them out of its check.
    keys -= {"application-identifier", "com.apple.developer.team-identifier"}
    return app, keys, privacy


def build(release: dict, ipas: pathlib.Path, repo: str) -> dict:
    versions, keys, privacy = [], set(), {}
    for asset in release["assets"]:
        if not asset["name"].endswith(".ipa"):
            continue
        info, app_keys, app_privacy = read_ipa(ipas / asset["name"])
        keys |= app_keys
        privacy |= app_privacy
        entry = {
            "version": info["CFBundleShortVersionString"],
            "buildVersion": info["CFBundleVersion"],
            "date": release["published_at"],
            "localizedDescription": f"YTKACE {release['tag_name'].removeprefix('v')}\n\n{release['body'] or ''}".strip(),
            "downloadURL": asset["browser_download_url"],
            "size": asset["size"],
            "minOSVersion": info["MinimumOSVersion"],
        }
        if (asset.get("digest") or "").startswith("sha256:"):
            entry["sha256"] = asset["digest"].removeprefix("sha256:")
        versions.append(entry)
    if not versions:
        raise ValueError("the release has no IPA")
    # AltStore and SideStore offer the first version the device can run.
    versions.sort(key=lambda entry: [int(part) for part in entry["version"].split(".")], reverse=True)

    owner, name = repo.split("/")
    pages = f"https://{owner}.github.io/{name}"
    return {
        "name": "YTKACE",
        "identifier": f"io.github.{owner}.{name}".lower(),
        "sourceURL": f"{pages}/apps.json",
        "website": f"{pages}/",
        "iconURL": f"{pages}/icon.png",
        "apps": [{
            "name": "YTKACE",
            "bundleIdentifier": "com.google.ios.youtube",
            "developerName": owner,
            "subtitle": "Open-source YouTube enhancement for iOS",
            "localizedDescription":
                "YouTube with downloads, SponsorBlock, background playback and interface controls.",
            "iconURL": f"{pages}/icon.png",
            "tintColor": "#DC2828",
            "versions": versions,
            # AltStore and SideStore refuse an IPA that has a permission not listed here.
            "appPermissions": {"entitlements": sorted(keys), "privacy": dict(sorted(privacy.items()))},
        }],
        "news": [],
    }


def main() -> int:
    if len(sys.argv) != 4:
        print(__doc__, file=sys.stderr)
        return 2
    release = json.loads(pathlib.Path(sys.argv[1]).read_text())
    print(json.dumps(build(release, pathlib.Path(sys.argv[2]), sys.argv[3]), indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
