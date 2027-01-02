import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
HEADER = ROOT / "Tweak" / "Features" / "Interface" / "ChannelSearchResponse.h"
VERSION = "2.1.site"
CONTEXT = (1, "context " + VERSION)
UNAVAILABLE = "No search here."
PROGRAM = """
#include "%s"
#include <iostream>
#include <iterator>
int main() {
    std::string response((std::istreambuf_iterator<char>(std::cin)), {});
    const bool changed = YTKACEChannelSearch::Rewrite(response, "%s", "%s");
    std::cout << response;
    return changed ? 0 : 3;
}
""" % (HEADER, VERSION, UNAVAILABLE)

TAB, LIST, SECTION, COLUMN = 58174010, 49399797, 50195462, 58173949
VIDEO, PLAYLIST, SEARCH_BOX, MESSAGE = 50630979, 50742631, 65526376, 58508690
BADGE = 128361622
CONTINUATION, COMMAND, APPEND, NEXT = 159495980, 280298060, 160980450, 52047593


def varint(value: int) -> bytes:
    out = bytearray()
    while value >= 0x80:
        out.append(value & 0x7F | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


def message(*fields: tuple) -> bytes:
    out = b""
    for number, value in fields:
        if isinstance(value, int):
            out += varint(number << 3) + varint(value)
        else:
            value = value.encode() if isinstance(value, str) else value
            out += varint(number << 3 | 2) + varint(len(value)) + value
    return out


def nest(value, *path: int) -> bytes:
    for number in reversed(path):
        value = message((number, value))
    return value


def section(*items: bytes) -> bytes:
    return nest(message(*((1, item) for item in items)), SECTION)


def video(name: str) -> bytes:
    return nest(message((1, name), (25, "menu")), VIDEO)


def more(token: str) -> bytes:
    return nest(message((1, 1), (2, nest(message((1, token), (2, 1)), COMMAND))), CONTINUATION)


def page(*tabs: bytes) -> bytes:
    column = message(*((1, nest(tab, TAB)) for tab in tabs))
    return message(CONTEXT, (9, nest(column, COLUMN)), (13, "header"))


def tab(title: str, *sections: bytes) -> bytes:
    return message((2, title), (4, nest(message(*((1, item) for item in sections)), LIST)))


@unittest.skipUnless(shutil.which("c++"), "needs a C++ compiler")
class ChannelSearchResponseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.folder.cleanup)
        cls.program = pathlib.Path(cls.folder.name) / "rewrite"
        source = cls.program.with_suffix(".cpp")
        source.write_text(PROGRAM)
        subprocess.run(["c++", "-std=c++17", str(source), "-o", str(cls.program)], check=True)

    def rewrite(self, response: bytes) -> tuple[bool, bytes]:
        result = subprocess.run([str(self.program)], input=response, capture_output=True)
        self.assertIn(result.returncode, (0, 3))
        return result.returncode == 0, result.stdout

    def expected_page(self, *fields: tuple) -> bytes:
        selected = message((3, 1), (4, nest(message(*fields), LIST)))
        return nest(message((1, nest(selected, TAB)), (2, 1), (3, 1)), 9, COLUMN)

    def test_keeps_only_the_results_and_the_next_page(self) -> None:
        changed, result = self.rewrite(page(
            tab("Home", section(video("unrelated"))),
            tab("Search", section(nest("box", SEARCH_BOX)), section(video("one")),
                section(nest(message((1, "two"), (18, "menu")), PLAYLIST)), more("token")),
        ))
        self.assertTrue(changed)
        rows = section(nest(message((1, "one")), VIDEO), nest(message((1, "two")), PLAYLIST))
        self.assertEqual(result, self.expected_page((1, rows), (2, nest("token", NEXT, 1))))

    def test_drops_only_the_captions_badge(self) -> None:
        def badge(style: int, label: str) -> bytes:
            return nest(message((2, style), (3, label)), BADGE)

        row = nest(message((1, "one"), (13, badge(4, "Free with ads")), (13, badge(1, "CC"))), VIDEO)
        changed, result = self.rewrite(page(tab("Search", section(nest("box", SEARCH_BOX)), section(row))))
        self.assertTrue(changed)
        kept = nest(message((1, "one"), (13, badge(4, "Free with ads"))), VIDEO)
        self.assertEqual(result, self.expected_page((1, section(kept))))

    def test_keeps_the_no_results_message(self) -> None:
        text = nest("nothing matched", MESSAGE, 1, 1, 1)
        changed, result = self.rewrite(page(tab("Search", section(nest("box", SEARCH_BOX)), section(text))))
        self.assertTrue(changed)
        self.assertEqual(result, self.expected_page((1, section(text))))

    def test_says_when_the_channel_has_no_search(self) -> None:
        changed, result = self.rewrite(page(tab("Home", section(video("unrelated")))))
        self.assertTrue(changed)
        self.assertEqual(result, self.expected_page((1, section(nest(UNAVAILABLE, MESSAGE, 1, 1, 1)))))

    def test_converts_a_later_page(self) -> None:
        items = message((2, section(video("three"))), (2, section(video("four"))), (2, more("next")))
        changed, result = self.rewrite(message(CONTEXT, (30, nest(items, APPEND))))
        self.assertTrue(changed)
        rows = section(nest(message((1, "three")), VIDEO), nest(message((1, "four")), VIDEO))
        self.assertEqual(result, nest(message((1, rows), (2, nest("next", NEXT, 1))), 10, LIST))

    def test_last_page_has_no_next_page(self) -> None:
        items = message((2, section(video("three"))))
        changed, result = self.rewrite(message(CONTEXT, (30, nest(items, APPEND))))
        self.assertTrue(changed)
        rows = section(nest(message((1, "three")), VIDEO))
        self.assertEqual(result, nest(message((1, rows)), 10, LIST))

    def test_leaves_other_responses_alone(self) -> None:
        for response in (b"\xff\xff", message(CONTEXT, (9, "other"))):
            self.assertEqual(self.rewrite(response), (False, response))

    def test_leaves_the_apps_own_pages_alone(self) -> None:
        # A post or title may contain the version; only the context counts.
        column = nest(nest(tab("Home", section(video(VERSION))), TAB), 1)
        response = message((1, "context of the app"), (9, nest(column, COLUMN)))
        self.assertEqual(self.rewrite(response), (False, response))


if __name__ == "__main__":
    unittest.main()
