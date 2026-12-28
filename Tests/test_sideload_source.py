import importlib.util
import pathlib
import plistlib
import struct
import tempfile
import unittest
import zipfile


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "sideload_source", ROOT / "Tools" / "sideload_source.py")
SOURCE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SOURCE)


def signed_binary(values):
    """A Mach-O header with a code signature that holds only entitlements."""
    plist = plistlib.dumps(values)
    blob = struct.pack(">II", 0xFADE7171, 8 + len(plist)) + plist
    signature = struct.pack(">IIIII", 0xFADE0CC0, 20 + len(blob), 1, 5, 20) + blob
    return (struct.pack("<8I", 0xFEEDFACF, 0, 0, 0, 1, 16, 0, 0)
            + struct.pack("<4I", 0x1D, 16, 48, len(signature)) + signature)


def write_ipa(path, version, build, minimum):
    app = {"CFBundleExecutable": "YouTube", "CFBundleShortVersionString": version,
           "CFBundleVersion": build, "MinimumOSVersion": minimum,
           "NSCameraUsageDescription": "Scan"}
    extension = {"CFBundleExecutable": "Share", "CFBundleShortVersionString": "0",
                 "NSMicrophoneUsageDescription": "Record"}
    with zipfile.ZipFile(path, "w") as archive:
        archive.writestr("Payload/YouTube.app/Info.plist", plistlib.dumps(app))
        archive.writestr("Payload/YouTube.app/YouTube", signed_binary(
            {"application-identifier": "X.y", "aps-environment": "production"}))
        archive.writestr("Payload/YouTube.app/PlugIns/S.appex/Info.plist", plistlib.dumps(extension))
        archive.writestr("Payload/YouTube.app/PlugIns/S.appex/Share", signed_binary(
            {"com.apple.security.application-groups": ["group.x"]}))


def release(names):
    return {
        "tag_name": "v1.3.2", "body": "Notes", "published_at": "2026-01-01T00:00:00Z",
        "assets": [{"name": name, "size": 7, "digest": "sha256:ab",
                    "browser_download_url": f"https://example.com/{name}"} for name in names],
    }


class SideloadSourceTests(unittest.TestCase):
    def test_lists_every_ipa_newest_youtube_first(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = pathlib.Path(directory)
            write_ipa(folder / "old.ipa", "21.9.10302", "21.9.6", "16.0")
            write_ipa(folder / "new.ipa", "21.51.10302", "21.51.1", "17.0")
            app = SOURCE.build(release(["a.deb", "old.ipa", "new.ipa"]), folder, "Owner/repo")["apps"][0]
        self.assertEqual([entry["version"] for entry in app["versions"]], ["21.51.10302", "21.9.10302"])
        newest = app["versions"][0]
        self.assertEqual(newest["buildVersion"], "21.51.1")
        self.assertEqual(newest["minOSVersion"], "17.0")
        self.assertEqual(newest["downloadURL"], "https://example.com/new.ipa")
        self.assertEqual(newest["sha256"], "ab")
        self.assertEqual(app["appPermissions"], {
            "entitlements": ["aps-environment", "com.apple.security.application-groups"],
            "privacy": {"NSCameraUsageDescription": "Scan", "NSMicrophoneUsageDescription": "Record"},
        })

    def test_refuses_a_release_without_an_ipa(self):
        with self.assertRaises(ValueError):
            SOURCE.build(release(["a.deb"]), pathlib.Path("."), "Owner/repo")


if __name__ == "__main__":
    unittest.main()
