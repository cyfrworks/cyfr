#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What app-name.py finds, by a wrong name planted in each place it reads:
python3 -I scripts/ci/app_name_test.py"""

import json
import lzma
import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().with_name("app-name.py")
CONF = pathlib.Path("apps/prism/shell/tauri.conf.json")
NAME = json.loads((SCRIPT.parents[2] / CONF).read_text())["identifier"]
# Each in parts, since the tree's own check reads this file too.
BEFORE = ("run", "cyfr", "app")
OLD = ".".join(BEFORE)
WRONG = {
    "the name of before": OLD,
    "that in capitals": OLD.upper(),
    "that with hyphens": "-".join(BEFORE),
    "that as a path": "/".join(BEFORE),
    "that as a path of Windows'": "\\".join(BEFORE),
    "that in an address": "%2E".join(BEFORE),
    "that with colons": ":".join(BEFORE),
    "that in words": " ".join(BEFORE),
    "another of the same domain": ".".join(("works", "cyfr", "other")),
    "the name with a dot behind it": f"{NAME}.app",
    "the name with a hyphen behind it": f"{NAME}-old",
    "the name of another domain": ".".join(("com", "cyfr", "prism")),
}


def packs(held):
    """An installer of Windows', as its packer writes one that holds `held`."""
    way = {"id": lzma.FILTER_LZMA1, "dict_size": 1 << 16, "lc": 3, "lp": 0, "pb": 2}
    packed = bytes([0x5D]) + struct.pack("<I", 1 << 16) + lzma.compress(held, lzma.FORMAT_RAW, filters=[way])
    return b"MZ\0\0" + struct.pack("<I", 0) + b"\xef\xbe\xad\xdeNullsoftInst" + struct.pack("<II", len(held), len(packed)) + packed


def wide(text):
    return text.encode("utf-16-le") + b"\0\0"


class AppName(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.at = pathlib.Path(scratch.name)

    def says(self, *args, script=SCRIPT):
        ran = subprocess.run([sys.executable, "-I", script, *args], capture_output=True, text=True)
        self.assertEqual(ran.stderr if ran.returncode != 64 else "", "")
        return ran.returncode, ran.stdout

    def built(self, **files):
        place = self.at / "built"
        shutil.rmtree(place, ignore_errors=True)
        for name, held in files.items():
            path = place / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(held if isinstance(held, bytes) else held.encode())
        return self.says(place)

    def finds(self, wrong, came):
        status, said = came
        self.assertEqual(status, 1, said)
        self.assertIn(wrong, said)

    def test_what_says_the_name_alone_passes(self):
        text = f"Icon={NAME}\nMimeType=x-scheme-handler/{NAME};\n{NAME}.sign {NAME}.metainfo.xml. It is {NAME}.\nhttps://github.com/cyfrworks/cyfr/releases"
        self.assertEqual(self.built(entry=text), (0, ""))
        # As a program has it: between others' texts, and as a path.
        program = f"\0CYFR{NAME}Spawn\0{NAME}/rustc/20\0{NAME}c-light\0/{NAME.replace('.', '/')}Invalid\0github.com/cyfrworks/cyfr/apps".encode()
        self.assertEqual(self.built(program=program), (0, ""))
        self.assertEqual(self.built(installer=packs(b"\0\0" + wide(f"Software\\Classes\\{NAME}\\shell") + program)), (0, ""))

    def test_another_name_is_found_in_what_was_built(self):
        name = f"\0{NAME}\0"
        for why, wrong in WRONG.items():
            with self.subTest(why):
                self.finds(wrong, self.built(text=f"{NAME}\nIcon={wrong}\n"))
                self.finds(wrong, self.built(program=f"{name}before{wrong}after\0".encode()))
                # A text of Windows' begins at any byte.
                for shift in (b"\0", b"\0\0"):
                    self.finds(wrong, self.built(program=name.encode() + shift + wide(f'w "{wrong}")')))
                self.finds(wrong, self.built(installer=packs(wide(NAME) + wide(wrong))))
                # The uninstaller lies packed in what the installer packs.
                inner = packs(wide(NAME) + wide(wrong))
                self.finds(wrong, self.built(installer=packs(wide(NAME) + inner)))

    def test_what_follows_the_name_is_a_part_of_it_where_it_has_an_end(self):
        longer = f"{NAME}atic"
        self.finds(longer, self.built(text=f"{NAME} {longer}"))
        self.finds(longer, self.built(program=f"\0{NAME}\0".encode() + wide(longer)))

    def test_what_stands_before_the_name_is_a_part_of_it_where_it_begins_nowhere_else(self):
        for before in ("net", "my-", "2", "com.", "a.b.", "-", "abcde12345.", "ABCDE1234.", "x.ABCDE12345."):
            with self.subTest(before):
                self.finds(f"{before}{NAME}", self.built(text=f"{NAME} {before}{NAME}"))
                self.finds(f"{before}{NAME}", self.built(program=f"\0{NAME}\0".encode() + wide(f"{before}{NAME}")))
                self.finds(f"{before}{NAME}", self.tree(**{"README.md": f"{before}{NAME}"}))
        # Whose app it is, as Apple says it.
        text = f"ABCDE12345.{NAME} {NAME.join('/;')} ({NAME})"
        self.assertEqual(self.built(text=text, program=b"\0" + wide(text)), (0, ""))
        self.assertEqual(self.tree(**{"README.md": text}), (0, ""))

    def test_a_dot_stands_for_a_dot(self):
        self.finds(f"nothing there says {NAME}", self.built(text=NAME.replace(".", "X"), program=b"\0" + NAME.replace(".", "X").encode()))

    def test_a_file_is_called_by_no_other_name(self):
        self.assertEqual(self.built(**{f"icons/{NAME}.png": NAME})[0], 0)
        self.finds(f"icons/{OLD}.png", self.built(**{f"icons/{OLD}.png": NAME}))

    def test_an_installer_says_the_name_itself_and_can_be_read(self):
        self.finds("whose own texts do not say", self.built(installer=packs(f"\0{NAME}\0".encode())))
        # What is packed so begins with a byte of nothing.
        torn = bytearray(packs(wide(NAME)))
        torn[torn.index(b"NullsoftInst") + 12 + 8 + 5] = 1
        self.finds("cannot be unpacked", self.built(installer=bytes(torn), text=NAME))

    def tree(self, **files):
        """What is said of a tree that has these files, by its own copy of the script."""
        place = self.at / "tree"
        shutil.rmtree(place, ignore_errors=True)
        held = {"scripts/ci/app-name.py": SCRIPT.read_text(), str(CONF): json.dumps({"identifier": NAME}), **files}
        for name, text in held.items():
            (place / name).parent.mkdir(parents=True, exist_ok=True)
            (place / name).write_text(text)
        for asks in (["init", "-q"], ["add", "-A"]):
            subprocess.run(["git", "-C", place, *asks], check=True, capture_output=True)
        return self.says("--tree", script=place / "scripts/ci/app-name.py")

    def test_a_tree_that_says_the_name_alone_passes(self):
        labels = ".".join(("run", "cyfr", "folder")), ".".join(("works", "cyfr", "image-inputs"))
        text = f"{NAME}:/oauth {NAME.replace('.', chr(92) + '.')} {NAME.upper()} {NAME}.evil {NAME}.policy\n{' '.join(labels)}\n/run/cyfr/teller.sock /run/cyfr-edge cyfrworks/cyfr/apps the-cyfr-app CYFR.app run cyfr up, run cyfr: app"
        self.assertEqual(self.tree(**{"README.md": text}), (0, ""))

    def test_another_name_is_found_in_the_tree(self):
        wrongs = {**WRONG, "its dots escaped": "\\.".join(BEFORE), "its slashes escaped": "\\/".join(BEFORE), "an underscore": "_".join(BEFORE)}
        for why, wrong in wrongs.items():
            with self.subTest(why):
                self.finds("apps/codex/it.go:2: says ", self.tree(**{"apps/codex/it.go": f"first\nname = \"{wrong}\""}))
        self.finds(f"is called {OLD}", self.tree(**{f"docs/{OLD}.md": "nothing"}))

    def test_the_apps_own_tree_reads_the_name_from_one_place(self):
        for written in (NAME, "/" + NAME.replace(".", "/"), NAME.replace(".", "\\."), f"{NAME}.sign"):
            self.finds("apps/prism/shell/src/it.rs:1: writes", self.tree(**{"apps/prism/shell/src/it.rs": f'"{written}"'}))
            self.assertEqual(self.tree(**{"README.md": written})[0], 0)

    def test_it_asks_what_to_read(self):
        self.assertEqual(self.says()[0], 64)
        self.assertEqual(self.says("--all")[0], 64)


if __name__ == "__main__":
    unittest.main()
