#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The V2 side of test_seams.exs: a release of `cyfrd` and `cyfr-teller` holds
# nothing a proof or a test would come in by.
#
#   python3 -I tests/release-boot/test_seams.py REL       release-v2.sh's folder
#   python3 -I tests/release-boot/test_seams.py --image IMAGE     Dockerfile.cyfrd's
#
# A test double is compiled in or it is not: no setting reaches one at run
# time, so what is read is the release itself.
#
#   - It is made of the files it is known to be made of, and no others: two
#     programs, Prism as its manifest lists it with the licence of the font it
#     bundles (OFL.txt), that licence and the seed byte for byte as the tree
#     has them and, in an image, what Dockerfile.cyfrd writes of users and
#     licences, and the link service with those it trusts for its relays. So
#     cyfr-fixture is in none, under any name.
#   - Neither program has a function of a `testkit` or `testing` module of any
#     crate, by its symbols, which a release keeps, nor says anything that only
#     those modules' source says. That the symbols are there to be read, and
#     that what a program does say is found, is held first.
#   - No program names cyfr-fixture.
#
# Every finding is printed. Exit 0 and one line, `CYFR_TEST_SEAMS=ok`, when
# there is none, 1 when there is, 64 on usage.

import json
import pathlib
import re
import subprocess
import sys
import tarfile
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
# Each program, a crate of its own whose functions it must have, and what it
# says on usage.
PROGRAMS = {
    "cyfrd": (b"5cyfrd", b"usage: cyfrd serve --description"),
    "cyfr-teller": (b"6teller", b"it needs a user of its own"),
}
DOUBLES = ("testkit", "testing")
# A double's own words, long enough that nothing else says them by chance.
SHORTEST = 16
LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"')


def literals(text):
    """Each text a Rust source says that is one piece in the program: without
    an escape, and between what a format puts in."""
    for said in LITERAL.findall(text):
        for piece in re.split(r"\{[^}]*\}", said):
            if len(piece) >= SHORTEST and "\\" not in piece:
                yield piece


def doubles_words():
    """What the crates' test doubles say, in words, that no other source of
    theirs says anywhere."""
    own, others = set(), []
    for path in ROOT.glob("crates/*/src/**/*.rs"):
        # A text that goes on in the next line is one text.
        text = re.sub(r"\\\n\s*", "", path.read_text())
        parts = {part.removesuffix(".rs") for part in path.relative_to(ROOT).parts[3:]}
        if parts & set(DOUBLES):
            own.update(said for said in literals(text) if said.count(" ") >= 2)
        else:
            others.append(text)
    others = "\n".join(others)
    words = {word.encode() for word in own if word not in others}
    if len(words) < 50:
        sys.exit("test_seams: the test doubles' source was not found, so nothing would be")
    return words


def of_a_program(name, data, words):
    crate, usage = PROGRAMS[name]
    if data[:4] != b"\x7fELF":
        return [f"{name} is no program"]
    if crate not in data or usage not in data:
        return [f"{name} has no symbols, or is not that program: nothing can be told of it"]
    # A path's parts are written with their length before them, in both of
    # rustc's manglings.
    found = [f"{name} has functions of a `{it}` module" for it in DOUBLES if f"{len(it)}{it}".encode() in data]
    found += [f"{name} says what only a test double does: {word.decode()!r}" for word in sorted(words) if word in data]
    if b"cyfr-fixture" in data or b"cyfr_fixture" in data:
        found.append(f"{name} names cyfr-fixture")
    return found


# Where a release has each part of the tree's seed. What else is there is not
# this release's.
SEED = {"seed/entries/": "seed/entries/", "seed/aqua-v2/": "seed/aqua/"}


def seed():
    """Each file of the seed as a release has it, and the tree's that it is."""
    tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--cached", "--others", "--exclude-standard", *SEED],
                             check=True, capture_output=True, text=True).stdout.split("\0")
    files = {}
    for name in filter(None, tracked):
        folder = next(it for it in SEED if name.startswith(it))
        if (ROOT / name).is_file():
            files[SEED[folder] + name.removeprefix(folder)] = ROOT / name
    return files


# What Prism has beside what its manifest lists, which is what it serves, and
# the tree's file that each is: the licence of the font it bundles.
PRISM_COMPANIONS = {"prism/OFL.txt": ROOT / "web/prism/app/static/OFL.txt"}


def shipped(prefix, manifest):
    """The files of a release under `prefix`: those Prism's manifest lists, the
    licence of the font it bundles, and the seed."""
    said = json.loads(manifest)
    app = said["app"]
    prism = ["manifest.json", said["kernel"]["document"], said["kernel"]["script"]]
    prism += [app["root"] + name for name in app["files"]]
    return {f"{prefix}/prism/{name}" for name in prism} | {f"{prefix}/{name}" for name in PRISM_COMPANIONS | seed()}


def of_the_tree(files, read, prefix):
    """What of the seed and beside Prism's manifest is there, and is not byte
    for byte the tree's."""
    return [f"its {name} is not the tree's {path.relative_to(ROOT)}" for name, path in sorted((PRISM_COMPANIONS | seed()).items())
            if f"{prefix}/{name}" in files and read(f"{prefix}/{name}") != path.read_bytes()]


def of_the_files(files, expected):
    return [f"it has {name}, which no release has" for name in sorted(files - expected)] + \
           [f"it has no {name}" for name in sorted(expected - files)]


def of_a_folder(rel):
    if not (rel / "bin").is_dir():
        sys.exit(f"test_seams: no release at {rel}")
    files = {str(path.relative_to(rel)) for path in rel.rglob("*") if not path.is_dir()}
    read = lambda name: (rel / name).read_bytes()
    return files, read, "share/cyfr", {f"bin/{name}" for name in PROGRAMS}, "bin"


def of_an_image(image, scratch):
    made = subprocess.run(["docker", "create", image], check=True, capture_output=True, text=True).stdout.strip()
    try:
        archive = pathlib.Path(scratch) / "image.tar"
        subprocess.run(["docker", "export", "--output", str(archive), made], check=True)
    finally:
        subprocess.run(["docker", "rm", made], check=True, capture_output=True)
    held = tarfile.open(archive)
    # What Docker puts in any container it makes.
    dockers = {".dockerenv", "etc/hostname", "etc/hosts", "etc/resolv.conf", "etc/mtab", "dev/console"}
    files = {member.name for member in held if not member.isdir()} - dockers
    read = lambda name: held.extractfile(name).read()
    licences = {f"usr/share/doc/cyfr/{path.name}" for path in [ROOT / "LICENSE", *(ROOT / "LICENSES").iterdir()]}
    link = {"usr/local/bin/cyfr-link", "etc/ssl/certs/ca-certificates.crt"}
    also = {f"usr/local/bin/{name}" for name in PROGRAMS} | {"etc/passwd", "etc/group", "etc/nsswitch.conf"} | link | licences
    return files, read, "usr/share/cyfr", also, "usr/local/bin"


def main(argv):
    if len(argv) not in (1, 2) or (len(argv) == 2) != (argv[0] == "--image"):
        print("usage: test_seams.py REL | --image IMAGE", file=sys.stderr)
        return 64
    with tempfile.TemporaryDirectory(prefix="cyfr-test-seams.") as scratch:
        files, read, prefix, also, programs = of_an_image(argv[1], scratch) if len(argv) == 2 else of_a_folder(pathlib.Path(argv[0]))
        manifest = f"{prefix}/prism/manifest.json"
        if manifest not in files:
            sys.exit(f"test_seams: the release has no {manifest}")
        found = of_the_files(files, shipped(prefix, read(manifest)) | also) + of_the_tree(files, read, prefix)
        words = doubles_words()
        for name in PROGRAMS:
            if f"{programs}/{name}" in files:
                found += of_a_program(name, read(f"{programs}/{name}"), words)
    for why in found:
        print(f"::error::the release: {why}", file=sys.stderr)
    if found:
        return 1
    print("CYFR_TEST_SEAMS=ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
