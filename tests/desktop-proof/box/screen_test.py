#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# screen.py's record of a failed step (`said`, `record/2`), off the box: what the lines
# read print, and that neither the passphrase typed nor a recovery code is
# among it, however the screen's reading spells them. No picture is
# taken: the lines are given as tesseract would read them.
#   python3 -I tests/desktop-proof/box/screen_test.py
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
screen = types.ModuleType("screen")
screen.__file__ = os.path.join(HERE, "screen.py")
with open(screen.__file__) as f:
    exec(compile(f.read(), screen.__file__, "exec"), screen.__dict__)

def check(what, ok, said=""):
    print(("ok: " if ok else "FAIL: ") + what + ("" if ok else f"\n{said}"))
    if not ok:
        FAILED.append(what)


SIX = ["rabbit", "velvet", "orbit", "candle", "zebra", "hollow"]
SECRET = set(SIX)
CODE = "CYFR-7K3M9QXA-PQRSTVWX-0A1B2C3D-ZZYYXXWW"
READ = [
    ["Your", "recovery", "code"],
    ["Your", "recovery", "code"],
    [CODE],
    CODE.split("-"),
    ["PQRSTVWX", "ABCDEFGH"],
    ["PQRsTVWX", "aBcDeFgH"],
    SIX,
    ["rabbi1", "velvel", "Orbit,", "CANDLE", "zebra.", "hollo"],
    ["rab", "bit", "vel", "vet", "zebrra", "kandle"],
    ["Show", "the", "passphrase"],
    ["the", "account", "service", "could", "not", "be", "reached"],
    ["I", "saved", "it"],
]


def test_said():
    shown = screen.record(READ, SECRET)
    text = "\n".join(shown)
    check("each line is printed once", shown.count("Your recovery code") == 1, text)
    check("the page's other words are printed as read",
          all(line in shown for line in ("I saved it", "Show the passphrase", "Your recovery code",
                                         "the account service could not be reached")), text)
    for word in SIX + ["rabbi1", "velvel", "hollo", "zebrra", "kandle"]:
        check(f"the passphrase's word {word!r} is not printed", word.lower() not in text.lower(), text)
    for group in CODE.split("-")[1:] + ["PQRSTVWX", "ABCDEFGH", "PQRsTVWX", "aBcDeFgH"]:
        check(f"the recovery code's group {group} is not printed", group not in text, text)
    check("the passphrase's lines are printed as dots alone", " ".join(["•"] * 6) in shown, text)


def test_hidden():
    check("a secret word is hidden whatever its case or stops", screen.hidden("Rabbit.", SECRET))
    check("a secret word read two letters wrong is hidden", screen.hidden("rabblt", SECRET) and screen.hidden("rabbbt", SECRET))
    check("a piece of a secret word is hidden", screen.hidden("bbi", SECRET))
    check("a word with a digit is hidden", screen.hidden("a1", SECRET))
    check("five capitals are hidden", screen.hidden("CYFRX", SECRET))
    check("a group read with some capitals small is hidden", screen.hidden("PQRsTvWX", SECRET))
    check("a capitalised word of prose is printed", not screen.hidden("Recovery", SECRET))
    check("a short capital word is printed", not screen.hidden("CYFR", SECRET))
    check("a word far from every secret word is printed", not screen.hidden("reached", SECRET))


test_said()
test_hidden()
if FAILED:
    print(f"{len(FAILED)} failed", file=sys.stderr)
    sys.exit(1)
print("all held")
