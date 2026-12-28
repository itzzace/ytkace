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

    def add_version(self, tweak, youtube="21.51.1"):
        value = {"CFBundleShortVersionString": youtube, "CFBundleVersion": youtube}
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "Info.plist"
            with path.open("wb") as handle:
                plistlib.dump(value, handle)
            subprocess.run([sys.executable, str(SCRIPT), str(path), tweak],
                           check=True, stderr=subprocess.DEVNULL)
            with path.open("rb") as handle:
                result = plistlib.load(handle)
        self.assertEqual(result["CFBundleVersion"], youtube)
        return result["CFBundleShortVersionString"]

    def test_each_release_raises_the_version(self):
        versions = [self.add_version(*args) for args in (
            ("1.3.2",), ("1.3.10",), ("1.4",), ("2.0.0",), ("2.0.1", "21.52.3"))]
        self.assertEqual(versions[0], "21.51.10302")
        numbers = [[int(part) for part in version.split(".")] for version in [
            "21.51.1", *versions]]
        self.assertEqual(numbers, sorted(numbers))
        self.assertEqual(len(set(versions)), len(versions))
        self.assertTrue(all(len(number) == 3 for number in numbers))

    def test_refuses_a_version_that_would_overlap(self):
        with self.assertRaises(subprocess.CalledProcessError):
            self.add_version("1.3.100")


if __name__ == "__main__":
    unittest.main()
