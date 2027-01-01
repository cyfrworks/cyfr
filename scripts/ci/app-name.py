#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""That the CYFR app is called by its one name to every system, and by no other.

    app-name.py WHAT...   in what was built: each file, or all that a folder holds
    app-name.py --tree    in every file that Git tracks here

The name is a domain read backwards, and the app's package says it
(apps/prism/shell/tauri.conf.json). Whatever else looks like one is another name of it, in
either case of letters and with its dots escaped: so is what begins as the name
and goes on after a dot or a hyphen, but for what SUFFIXES lists, and what ends as
the name after a part or a letter of another's, but for Apple's word for a team. So
is the name that the app once had, whatever stands between its parts.

In what was built a program is read as it lies there, in the letters of ASCII and
in Windows' of two bytes, and so are an installer of Windows' and the uninstaller
in it, which are unpacked for it. A compiler lays texts side by side with nothing
between them, so letters right before and after the name in a program's ASCII may be
another text's, and are passed over. Everywhere else the name is compared whole.

In the tree the app's own folder reads the name from the one place, and does not
write it again, as a path neither.

Exit 0, 1 naming each other name, 64 on usage.
"""

import json
import lzma
import pathlib
import re
import struct
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
ITS = "apps/prism/"
CONF = f"{ITS}shell/tauri.conf.json"
NAME = json.loads((ROOT / CONF).read_text(encoding="utf-8"))["identifier"]

# What is called by the name and a word of its own: files of the Linux package,
# what polkit is asked for, and who signed cyfr-dial on a Mac.
SUFFIXES = (".desktop", ".dial", ".metainfo.xml", ".png", ".policy", ".sign")
# A scheme that begins as the app's, which the vectors have refused.
REFUSED = (".evil",)
# Docker's labels, of a home and of its images: no name of the app's.
LABELS = ("run.cyfr.folder", "run.cyfr.home", "run.cyfr.smoke", "run.cyfr.started-with", "works.cyfr.image-inputs")

# The name's middle, which stands in few places, and what is around it: a domain
# before it, and after it the rest of a name, each past a dot, a hyphen or a slash
# that may be escaped, or past what else the name of before could be written with.
MIDDLE = re.compile("cyfr", re.IGNORECASE)
BEFORE = re.compile(r"([a-z0-9-]*?(run|works)?)\\*([./_: \\-]|%2e)\Z", re.IGNORECASE)
AFTER = re.compile(r"\\*([./_: \\-]|%2e)([a-z0-9_-]+)((?:\\*\.[a-z0-9_-]+)*)", re.IGNORECASE)
# What goes before a name without an end, and what Apple puts there: whose app it is.
AHEAD = re.compile(r"(?:[a-z0-9-]+\\*\.)*[a-z0-9-]*\Z", re.IGNORECASE)
TEAM = re.compile(r"[A-Z0-9]{10}\\*\.")
# What an installer of Windows' has before all that it packs.
PACKED = b"\xef\xbe\xad\xdeNullsoftInst"


def like(text, is_program=False):
    """Whatever in `text` looks like the name: where it begins and ends."""
    for middle in MIDDLE.finditer(text):
        before = BEFORE.search(text, max(0, middle.start() - 24), middle.start())
        after = AFTER.match(text, middle.end(), middle.end() + 96)
        if not before or not after:
            continue
        ours, last = (before[2] or "").lower(), after[2].lower()

        def ends_as(*words):
            return last.startswith(words) if is_program else last in words

        # Of our domains it is any, and of another's what ends as ours does. As a
        # path, or as words, it is the name of before: a home has folders of its own
        # there, and one may run cyfr.
        if ours and {before[3], after[1]} <= set("._-") or ours == "run" and ends_as("app"):
            yield before.start(2), after.end()
        elif before[1] and before[3] == after[1] == "." and ends_as("app", "prism"):
            yield before.start(1), after.end()


def whole(text, also=()):
    """Each other name in `text`, where a name has an end."""
    for begins, ends in like(text):
        ahead = AHEAD.search(text, max(0, begins - 64), begins)[0]
        said = re.sub(r"\\+(?=[./_-])", "", text[begins:ends])
        is_right = said == NAME or said in also or said[: len(NAME)] == NAME and said[len(NAME) :] in SUFFIXES + REFUSED
        if not is_right or ahead and not TEAM.fullmatch(ahead):
            yield begins, ahead + said


def glued(text):
    """Each other name in `text` of a program's, where the next text may begin right after one."""
    for begins, ends in like(text, is_program=True):
        after = text[begins + len(NAME) :][: max(map(len, SUFFIXES)) + 1]
        goes_on = re.match(r"[._-][A-Za-z0-9]", after) and not after.startswith(SUFFIXES)
        if text[begins : begins + len(NAME)] != NAME or goes_on:
            yield begins, text[begins:ends]


def written(text):
    """Where `text` writes any name of the app's, as a path too."""
    for middle in MIDDLE.finditer(text):
        before = BEFORE.search(text, max(0, middle.start() - 24), middle.start())
        after = AFTER.match(text, middle.end(), middle.end() + 96)
        if before and after and (before[1] or "").lower() in ("run", "works"):
            yield before.start(1)


def unpacked(data):
    """What each installer in `data` packs, and that of an uninstaller in there."""
    at = data.find(PACKED)
    while at >= 0:
        begins = at + len(PACKED) + 8
        (length,) = struct.unpack_from("<I", data, begins - 4)
        # One byte says how the packer counts, and four how far it looks back.
        how, back = struct.unpack_from("<BI", data, begins)
        if how < 225:
            way = {"id": lzma.FILTER_LZMA1, "dict_size": back, "lc": how % 9, "lp": how // 9 % 5, "pb": how // 45}
            packed = data[begins + 5 : begins + length]
            try:
                held = lzma.LZMADecompressor(lzma.FORMAT_RAW, filters=[way]).decompress(packed)
            except (lzma.LZMAError, ValueError) as why:
                raise ValueError(f"an installer that cannot be unpacked: {why}") from why
            yield held
            yield from unpacked(held)
        at = data.find(PACKED, at + 1)


def built(data):
    """Each other name in a file that was built, and how often it says the name in each way of writing."""
    if b"\0" not in data:
        text = data.decode("utf-8", "replace")
        return [said for _, said in whole(text)], text.count(NAME), 0
    others, says, wide = [], 0, 0
    for held in [data, *unpacked(data)]:
        text = held.decode("latin-1")
        others += [said for _, said in glued(text)]
        says += text.count(NAME)
        for begins in (0, 1):
            text = held[begins:].decode("utf-16-le", "replace")
            others += [said for _, said in whole(text)]
            wide += text.count(NAME)
    return others, says, wide


def files_of(places):
    for place in map(pathlib.Path, places):
        if place.is_dir():
            held = sorted(path for path in place.rglob("*") if path.is_file() and not path.is_symlink())
            yield from ((path, path.relative_to(place).as_posix()) for path in held)
        else:
            yield place, place.as_posix()


def was_built(places):
    wrong, named = [], 0
    for path, shown in files_of(places):
        data = path.read_bytes()
        wrong += [f"{shown}: is called {said}" for _, said in whole(shown)]
        try:
            others, says, wide = built(data)
        except ValueError as why:
            wrong.append(f"{shown}: {why}")
            continue
        wrong += [f"{shown}: says {said}" for said in others]
        # An installer of Windows' writes the name where the system looks for it.
        if PACKED in data and not wide:
            wrong.append(f"{shown}: an installer whose own texts do not say {NAME}")
        named += says + wide
    if not named:
        wrong.append(f"nothing there says {NAME}")
    return wrong


def in_the_tree():
    def git(*asks):
        return subprocess.run(["git", "-C", ROOT, *asks], check=True, capture_output=True).stdout.decode()

    wrong = []
    for path in git("ls-files", "-z").split("\0"):
        wrong += [f"{path}: is called {said}" for _, said in whole(path)]
    # Git's own search is the quick way to the few files that have any.
    for path in git("grep", "-lzIiE", r"cyfr([\]|%2e|[./_:-]| app)").split("\0")[:-1]:
        text = (ROOT / path).read_text(encoding="utf-8", errors="replace")
        found = {at: f"says {said}" for at, said in whole(text, (*LABELS, NAME.upper()))}
        if path.startswith(ITS) and path != CONF:
            found |= {at: f"writes the app's name, which is read from {CONF}" for at in written(text)}
        wrong += [f"{path}:{text.count(chr(10), 0, at) + 1}: {what}" for at, what in sorted(found.items())]
    return wrong


def main(args):
    if not args or args[0].startswith("-") and args != ["--tree"]:
        print(__doc__, file=sys.stderr)
        return 64
    wrong = in_the_tree() if args == ["--tree"] else was_built(args)
    for line in wrong:
        print(line)
    if wrong:
        print(f"the app is called {NAME} ({CONF}), and by no other name")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
