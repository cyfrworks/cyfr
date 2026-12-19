#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# screen.py's record of a failed step (`seen`), off the box: it prints which
# of the phrases it is given the screen shows, or "none of them", and
# nothing the screen read, however the reading splits a passphrase word or
# a recovery code's group. No picture is taken: the lines are given as
# tesseract would read them, and the mode runs whole, from its arguments to
# what it prints.
#   python3 -I tests/desktop-proof/box/screen_test.py
import contextlib
import io
import os
import sys
import types

HERE = os.path.dirname(os.path.abspath(__file__))
FAILED = []

# screen.py reads pictures with Pillow, which the box has and this test
# never calls: a stand-in lets it load where Pillow is not installed.
pil = types.ModuleType("PIL")
pil.Image = types.SimpleNamespace(LANCZOS=1)
pil.ImageOps = types.SimpleNamespace()
sys.modules.setdefault("PIL", pil)
# Beside screen.py on the box (box.sh), from where the other reader keeps it.
sys.path.insert(0, os.path.join(HERE, "..", "..", "install-screen-proof", "guest"))
screen = types.ModuleType("screen")
screen.__file__ = os.path.join(HERE, "screen.py")
with open(screen.__file__) as f:
    exec(compile(f.read(), screen.__file__, "exec"), screen.__dict__)


def check(what, ok, said=""):
    print(("ok: " if ok else "FAIL: ") + what + ("" if ok else f"\n{said}"))
    if not ok:
        FAILED.append(what)


# The setup page's own words, as box.sh gives them.
PHRASES = ["Show the passphrase", "Get your", "saved it", "accept the terms",
           "could not be reached"]
# The passphrase a review typed, each word read split in two-letter pieces,
# and a recovery code's groups read spaced and in mixed case (review #2857).
SIX = ["lantern", "thunder", "platinum", "cobalt", "sequoia", "compass"]
SPLIT = [[w[i:i + 2] for i in range(0, len(w), 2)] for w in SIX]
READ = SPLIT + [
    "la nt er n".split(),
    "A B CD EF GH".split(),
    ["abcdeFGH"],
    ["CYFR-7K3M9QXA-PQRSTVWX-0A1B2C3D-ZZYYXXWW"],
    SIX,
]


def as_read(texts_per_line):
    """Lines of word tuples as screen.words gives them: (text, x0, y0, x1,
    y1, line)."""
    return [[(t, 10 * i, 20 * n, 10 * i + 8, 20 * n + 10, (0, n)) for i, t in enumerate(texts)]
            for n, texts in enumerate(texts_per_line)]


def printed(texts_per_line):
    """What `screen.py seen PHRASES...` prints over these lines."""
    screen.picture = lambda: None
    screen.lines = lambda _img: as_read(texts_per_line)
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        status = screen.main(["seen"] + PHRASES)
    return status, out.getvalue()


def test_secrets_alone():
    status, out = printed(READ)
    check("a screen of secrets alone exits 0", status == 0, out)
    check("a screen of secrets alone prints none of them", out == "none of them\n", out)


def test_page_words_and_secrets():
    status, out = printed(READ + [["Your", "recovery", "code"], ["Show", "the", "passphrase"],
                                  ["the", "account", "service", "could", "not", "be", "reached"]])
    check("the page's own words shown are printed, in the order given",
          out == "Show the passphrase\ncould not be reached\n", out)
    for line in out.splitlines():
        check(f"the printed line {line!r} is one of the phrases given", line in PHRASES, out)


def test_nothing_read_is_printed():
    _status, out = printed(READ + [["Show", "the", "passphrase"]])
    flat = "".join(out.split()).lower()
    for piece in sorted({p for line in READ for p in line}):
        if piece.lower() not in "".join("".join(PHRASES).split()).lower():
            check(f"the read piece {piece!r} is not printed", piece.lower() not in flat, out)
    for word in SIX:
        check(f"the passphrase's word {word!r} is not printed", word not in flat, out)
    check("the recovery code's spaced group is not printed", "abcdefgh" not in flat, out)


test_secrets_alone()
test_page_words_and_secrets()
test_nothing_read_is_printed()
if FAILED:
    print(f"{len(FAILED)} failed", file=sys.stderr)
    sys.exit(1)
print("all held")
