# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Reading the box's screen and pressing what it shows, run inside labwc
as the box's account (box.sh): by what is on the output, read by tesseract
on grim's picture of it, and pressed by tap.py's virtual pointer, with
nothing of a page's insides.

  screen.py shows TEXT     exits 0 when TEXT, one or more words, is shown
  screen.py bar TEXT       exits 0 when TEXT is shown within the output's
                           top BAR pixels, Prism's top bar, where the
                           device's pages show nothing: Prism's Lock read
                           there is Prism shown, not the device's own Lock
  screen.py press TEXT     presses the middle of TEXT where it is shown
                           first, top to bottom; exits 1 when it is not
  screen.py words LIST     prints the six words of LIST (one word a line,
                           BIP-0039's English) a line shows and nothing else,
                           the passphrase a box without a chip shows once,
                           as two readings of the output agree on them;
                           exits 1 when they do not
  screen.py said           prints each line the output shows, once, top to
                           bottom, for a failure's record: each word read
                           as or near one of the secret words given on
                           stdin (the passphrase typed), each word with a
                           digit and each of five or more letters at
                           least half capitals is printed as a dot, so neither the passphrase nor
                           a recovery code (CYFR- and groups of eight
                           capitals and digits) is printed
A picture or a tesseract that fails exits 2, so that no failed read
passes for words not shown. Words are read on the output's grey, on its
inverse and on its bright pixels alone, twice its size: the app's light
words on its dark pages and white on its buttons' colour alike; a word is
compared by its letters and digits alone."""

import os
import subprocess
import sys
import tempfile

from PIL import Image, ImageOps

HERE = os.path.dirname(os.path.abspath(__file__))
# Prism's top bar, 48 pixels high at the top of the content.
BAR = 48


def picture():
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "screen.png")
        subprocess.run(["grim", "-t", "png", path], check=True, capture_output=True)
        with Image.open(path) as img:
            return img.convert("RGB")


def tesseract(img):
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "read.png")
        img.save(path)
        out = subprocess.run(["tesseract", path, "-", "--psm", "11", "tsv"],
                             capture_output=True, text=True, check=True).stdout
    rows = []
    for line in out.splitlines()[1:]:
        f = line.split("\t")
        if len(f) == 12 and f[11].strip() and float(f[10]) >= 0:
            rows.append((f[11].strip(), int(f[6]), int(f[7]), int(f[8]), int(f[9]), (f[2], f[3], f[4])))
    return rows


def words(img, scale=2):
    """Each word shown, in reading order per line: (text, x0, y0, x1, y1,
    line) in output pixels."""
    grey = img.convert("L").resize((img.width * scale, img.height * scale), Image.LANCZOS)
    found = []
    # The grey, its inverse, and its bright pixels alone, black on white
    # (white on a coloured button).
    for n, variant in enumerate((grey, ImageOps.invert(grey), grey.point(lambda v: 0 if v > 200 else 255))):
        for text, x, y, w, h, line in tesseract(variant):
            found.append((text, x // scale, y // scale, (x + w) // scale, (y + h) // scale, (n,) + line))
    return found


def plain(text):
    return "".join(c for c in text.lower() if c.isalnum())


def lines(img):
    by = {}
    for w in words(img):
        by.setdefault(w[5], []).append(w)
    return by.values()


def places(img, phrase):
    """Each place phrase is shown: its words, in order, on one line."""
    want = [plain(w) for w in phrase.split()]
    found = []
    for ws in lines(img):
        texts = [plain(w[0]) for w in ws]
        for i in range(len(ws) - len(want) + 1):
            if texts[i:i + len(want)] == want:
                span = ws[i:i + len(want)]
                found.append((min(w[1] for w in span), min(w[2] for w in span),
                              max(w[3] for w in span), max(w[4] for w in span)))
    return sorted(set(found), key=lambda b: (b[1], b[0]))


def passphrase(img, listed):
    """The line that is six listed words and nothing else, as at least two
    of the readings agree on it, or None: prose of listed words runs on
    within its line ("keep this device where only people you trust")."""
    seen = {}
    for ws in lines(img):
        texts = [plain(w[0]) for w in ws]
        if len(texts) == 6 and all(t in listed for t in texts):
            seen.setdefault(" ".join(texts), set()).add(ws[0][5][0])
    agreed = [p for p, readings in seen.items() if len(readings) >= 2]
    return agreed[0] if len(agreed) == 1 else None


def near(a, b):
    """Whether a and b are at most two edits apart."""
    if abs(len(a) - len(b)) > 2:
        return False
    row = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        prev, row[0] = row[0], i
        for j, cb in enumerate(b, 1):
            prev, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, prev + (ca != cb))
    return row[-1] <= 2


def hidden(word, secret):
    """Whether a word read is kept out of a failure's record: one of the
    secret words or read near one (its first four letters, two letters
    wrong, or a piece of one), one with a digit, or five or more letters at
    least half of them capitals (a recovery code's group, read with or
    without its hyphens, some of its capitals read small)."""
    letters = "".join(c for c in word if c.isalnum())
    known = plain(word)
    if any(c.isdigit() for c in word) or (len(letters) >= 5 and 2 * sum(c.isupper() for c in letters) >= len(letters)):
        return True
    return any(known == s or (len(known) >= 4 and known[:4] == s[:4]) or near(known, s)
               or (len(known) >= 3 and known in s) for s in secret)


def record(lines_read, secret):
    """The lines read, each a list of words in reading order, as a
    failure's record prints them: each line once, its hidden words a dot."""
    shown = []
    for texts in lines_read:
        line = " ".join("\u2022" if hidden(t, secret) else t for t in texts)
        if line and line not in shown:
            shown.append(line)
    return shown


def tap(img, x, y):
    """tap.py takes a 1280x720 output's place."""
    subprocess.run([sys.executable, "-I", os.path.join(HERE, "tap.py"),
                    str(x * 1280 // img.width), str(y * 720 // img.height)], check=True)


def main(argv):
    try:
        img = picture()
        if argv[:1] == ["shows"] and len(argv) == 2:
            return 0 if places(img, argv[1]) else 1
        if argv[:1] == ["bar"] and len(argv) == 2:
            return 0 if any(y1 <= BAR for _, _, _, y1 in places(img, argv[1])) else 1
        if argv[:1] == ["press"] and len(argv) == 2:
            found = places(img, argv[1])
            if not found:
                return 1
            x0, y0, x1, y1 = found[0]
            tap(img, (x0 + x1) // 2, (y0 + y1) // 2)
            print(f"pressed {argv[1]!r} at {(x0 + x1) // 2},{(y0 + y1) // 2}")
            return 0
        if argv == ["said"]:
            secret = {plain(w) for w in sys.stdin.read().split() if plain(w)}
            # Top to bottom, as the lines are drawn.
            read = sorted(lines(img), key=lambda ws: (min(w[2] for w in ws), min(w[1] for w in ws)))
            for line in record([[w[0] for w in ws] for ws in read], secret):
                print(line)
            return 0
        if argv[:1] == ["words"] and len(argv) == 2:
            with open(argv[1]) as f:
                listed = {w.strip() for w in f if w.strip()}
            said = passphrase(img, listed)
            if said is None:
                return 1
            print(said)
            return 0
    except (OSError, subprocess.CalledProcessError) as e:
        print(f"screen.py: {e}", file=sys.stderr)
        return 2
    print("usage: screen.py shows TEXT | bar TEXT | press TEXT | words LIST | said", file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
