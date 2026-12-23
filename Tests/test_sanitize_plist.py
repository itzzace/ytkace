import os
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "Tools" / "sanitize_plist.py"


class SanitizePlistTests(unittest.TestCase):
    def test_preserves_icons_and_enables_file_access(self):
        value = {
            "CFBundleIcons": {
                "CFBundleAlternateIcons": {
                    "YTK": {},
                    "ExampleDark": {},
                    "ExampleLight": {},
                    "YouTubeBlue": {},
                }
            },
            "CFBundleIcons~ipad": {
                "CFBundleAlternateIcons": {
                    "ExampleTablet": {},
                    "YouTubeRed": {},
                }
            },
        }
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "Info.plist"
            with path.open("wb") as handle:
                plistlib.dump(value, handle)
            subprocess.run([sys.executable, str(SCRIPT), str(path)], check=True)
            with path.open("rb") as handle:
                result = plistlib.load(handle)

        phone = result["CFBundleIcons"]["CFBundleAlternateIcons"]
        tablet = result["CFBundleIcons~ipad"]["CFBundleAlternateIcons"]
        self.assertEqual(set(phone), {"YTK", "ExampleDark", "ExampleLight", "YouTubeBlue"})
        self.assertEqual(set(tablet), {"ExampleTablet", "YouTubeRed"})
        self.assertTrue(result["UIFileSharingEnabled"])
        self.assertTrue(result["LSSupportsOpeningDocumentsInPlace"])
        self.assertIn("audio", result["UIBackgroundModes"])

    def test_preserves_background_modes(self):
        value = {"UIBackgroundModes": ["fetch"]}
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "Info.plist"
            with path.open("wb") as handle:
                plistlib.dump(value, handle)
            subprocess.run([sys.executable, str(SCRIPT), str(path)], check=True)
            with path.open("rb") as handle:
                result = plistlib.load(handle)
        self.assertEqual(result["UIBackgroundModes"], ["fetch", "audio"])

    def test_stamps_build_with_tweak_version(self):
        value = {"CFBundleShortVersionString": "21.51.1", "CFBundleVersion": "21.51.1"}
        for tweak, expected in ((None, "21.51.1"), ("1.3.1", "21.51.10301"), ("1.4", "21.51.10400")):
            env = {k: v for k, v in os.environ.items() if k != "YTKACE_VERSION"}
            if tweak:
                env["YTKACE_VERSION"] = tweak
            with tempfile.TemporaryDirectory() as directory:
                path = pathlib.Path(directory) / "Info.plist"
                with path.open("wb") as handle:
                    plistlib.dump(value, handle)
                subprocess.run([sys.executable, str(SCRIPT), str(path)], check=True, env=env)
                with path.open("rb") as handle:
                    result = plistlib.load(handle)
            self.assertEqual(result["CFBundleVersion"], expected)
            self.assertEqual(result["CFBundleShortVersionString"], "21.51.1")


if __name__ == "__main__":
    unittest.main()
