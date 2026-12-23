import importlib.util
import pathlib
import plistlib
import struct
import tempfile
import unittest
import zipfile


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "altstore_source", ROOT / "Tools" / "altstore_source.py")
SOURCE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SOURCE)


def release(tag, names, draft=False, prerelease=False):
    return {
        "tag_name": tag, "draft": draft, "prerelease": prerelease, "body": "Notes",
        "published_at": "2026-01-01T00:00:00Z",
        "assets": [{"name": n, "size": 7, "browser_download_url": f"https://example.com/{n}"}
                   for n in names],
    }


def mach_o(values):
    """A header, one LC_CODE_SIGNATURE and a signature holding only entitlements."""
    plist = plistlib.dumps(values)
    blob = struct.pack(">II", 0xFADE7171, 8 + len(plist)) + plist
    signature = struct.pack(">IIIII", 0xFADE0CC0, 20 + len(blob), 1, 5, 20) + blob
    return (struct.pack("<8I", 0xFEEDFACF, 0, 0, 0, 1, 16, 0, 0) +
            struct.pack("<4I", 0x1D, 16, 48, len(signature)) + signature)


class AltStoreSourceTests(unittest.TestCase):
    def test_picks_newest_public_release_with_an_ipa(self):
        releases = [
            release("v5", ["a.ipa"], draft=True),
            release("v4", ["a.ipa"], prerelease=True),
            release("v3", ["a.deb"]),
            release("v2", ["a.deb", "a.ipa"]),
            release("v1", ["a.ipa"]),
        ]
        self.assertEqual(SOURCE.newest_release(releases)["tag_name"], "v2")
        self.assertIsNone(SOURCE.newest_release(releases[:3]))

    def test_lists_newest_youtube_first(self):
        item = release("v2", ["old.ipa", "new.ipa"])
        versions = [
            SOURCE.version_entry(item, item["assets"][0], {
                "CFBundleShortVersionString": "21.9.6", "CFBundleVersion": "21.9.10301",
                "MinimumOSVersion": "16.0"}),
            SOURCE.version_entry(item, item["assets"][1], {
                "CFBundleShortVersionString": "21.51.1", "CFBundleVersion": "21.51.10301",
                "MinimumOSVersion": "17.0"}),
        ]
        app = SOURCE.build_source("Owner/repo", versions, set(), {})["apps"][0]
        self.assertEqual([v["version"] for v in app["versions"]], ["21.51.1", "21.9.6"])
        self.assertEqual(app["versions"][0]["buildVersion"], "21.51.10301")
        self.assertEqual(app["versions"][0]["downloadURL"], "https://example.com/new.ipa")

    def test_reads_permissions_of_app_and_extensions(self):
        app = {"CFBundleExecutable": "YouTube", "NSCameraUsageDescription": "Scan"}
        extension = {"CFBundleExecutable": "Share", "NSMicrophoneUsageDescription": "Record"}
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "a.ipa"
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("Payload/YouTube.app/Info.plist", plistlib.dumps(app))
                archive.writestr("Payload/YouTube.app/YouTube", mach_o({
                    "application-identifier": "X.y", "get-task-allow": False, "aps-environment": "production"}))
                archive.writestr("Payload/YouTube.app/PlugIns/S.appex/Info.plist", plistlib.dumps(extension))
                archive.writestr("Payload/YouTube.app/PlugIns/S.appex/Share", mach_o({
                    "com.apple.security.application-groups": ["group.x"]}))
            info, keys, privacy = SOURCE.read_ipa(path)
        self.assertEqual(info, app)
        self.assertEqual(keys, {"aps-environment", "com.apple.security.application-groups"})
        self.assertEqual(privacy, {"NSCameraUsageDescription": "Scan",
                                   "NSMicrophoneUsageDescription": "Record"})


if __name__ == "__main__":
    unittest.main()
