#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A release holds nothing a proof or a test would come in by. Check the
# home's release contents and the CYFR programs in each shipped image.
#
#   python3 -I tests/release-boot/test_seams.py REL       release.sh's folder
#   python3 -I tests/release-boot/test_seams.py --image IMAGE     Dockerfile's
#   python3 -I tests/release-boot/test_seams.py --image-programs KIND IMAGE
#
# A test double is compiled in or it is not: no setting reaches one at run
# time, so what is read is the release itself.
#
#   - It is made of the files it is known to be made of, and no others: two
#     programs, Prism as its manifest lists it with the licence of the font it
#     bundles (OFL.txt), that licence and the seed byte for byte as the tree
#     has them and, in an image, what Dockerfile writes of users and
#     licences, and the link service with those it trusts for its relays. So
#     cyfr-fixture is in none, under any name.
#   - No Rust program has a function of a `testkit` or `testing` module of any
#     crate, by its symbols, which a release keeps, nor says anything that only
#     those modules' source says. That the symbols are there to be read, and
#     that what a program does say is found, is held first.
#   - No program names cyfr-fixture, and no Go program enables directlaunch.
#
# Every finding is printed. Exit 0 and one line, `CYFR_TEST_SEAMS=ok`, when
# there is none, 1 when there is, 64 on usage.

import json
import os
import pathlib
import posixpath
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
GO_BUILD_INFO = b"\xff Go buildinf:"
KEEPER = "github.com/cyfr/locus/keeper"


def go_program(path):
    return GO_BUILD_INFO, f"path\t{path}\n".encode()


HOME_IMAGE_PROGRAMS = {
    **{f"usr/local/bin/{name}": markers for name, markers in PROGRAMS.items()},
    "usr/local/bin/cyfr-link": go_program("github.com/cyfr/codex/cmd/cyfr-link"),
}
IMAGE_PROGRAMS = {
    "cyfr": HOME_IMAGE_PROGRAMS,
    "cyfr-enterprise": {
        **HOME_IMAGE_PROGRAMS,
        "usr/local/bin/cyfr-hostd": go_program("github.com/cyfrworks/cyfr/enterprise/cmd/cyfr-hostd"),
    },
    "cyfr-locus": {
        "usr/local/bin/cyfr-locus": go_program(KEEPER),
        "usr/local/bin/cyfr-runner": (b"11cyfr_runner", b"cyfr-runner: the control descriptor"),
        "usr/local/bin/cyfr-guest": go_program(f"{KEEPER}/cmd/cyfr-guest"),
        **{
            f"opt/cyfr/bin/{name}": go_program(f"{KEEPER}/cmd/{name}")
            for name in ("cyfr-stub", "cyfr-claude-code", "cyfr-codex", "cyfr-acp")
        },
    },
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


def of_a_program(name, data, words, markers):
    identity, usage = markers
    if data[:4] != b"\x7fELF":
        return [f"{name} is no program"]
    if identity not in data or usage not in data:
        return [f"{name} has no symbols, or is not that program: nothing can be told of it"]
    # A path's parts are written with their length before them, in both of
    # rustc's manglings.
    found = []
    if identity == GO_BUILD_INFO:
        if re.search(rb"build\t-tags=[^\n]*\bdirectlaunch\b", data):
            found.append(f"{name} was built with directlaunch")
    else:
        found += [f"{name} has functions of a `{it}` module" for it in DOUBLES if f"{len(it)}{it}".encode() in data]
        found += [f"{name} says what only a test double does: {word.decode()!r}" for word in sorted(words) if word in data]
    if b"cyfr-fixture" in data or b"cyfr_fixture" in data:
        found.append(f"{name} names cyfr-fixture")
    return found


def image_programs(kind, image, words):
    """Check the actual image's CYFR programs without running any of them."""
    expected = IMAGE_PROGRAMS[kind]
    locus = kind == "cyfr-locus"
    links = {}
    if locus:
        drivers = json.loads((ROOT / "apps/locus/keeper/internal/drivers/drivers.json").read_text())
        links = {f"opt/cyfr/bin/{row['driver']}": row["binary"] for row in drivers["drivers"]
                 if row["driver"] != row["binary"] and f"opt/cyfr/bin/{row['binary']}" in expected}
        # Dockerfile.locus installs the pinned Node distribution alongside wac.
        links.update({f"usr/local/bin/{tool}": f"../lib/node_modules/npm/bin/{tool}-cli.js"
                      for tool in ("npm", "npx")})
    made = subprocess.run(["docker", "create", "--pull", "never", image], check=True,
                          capture_output=True, text=True).stdout.strip()
    found, seen = [], set()
    try:
        with subprocess.Popen(["docker", "export", made], stdout=subprocess.PIPE) as exported:
            with tarfile.open(fileobj=exported.stdout, mode="r|") as held:
                for member in held:
                    path = member.name.removeprefix("./")
                    parent, name = posixpath.split(path)
                    executable = member.isfile() and member.mode & 0o111
                    if path in expected:
                        if executable:
                            seen.add(path)
                            found += of_a_program(name, held.extractfile(member).read(), words, expected[path])
                    elif path in links:
                        if not member.issym() or member.linkname != links[path]:
                            found.append(f"{path} is not the declared link")
                    elif locus and path == "usr/local/bin/locus-health":
                        if not executable or held.extractfile(member).read() != (ROOT / "apps/locus/health.sh").read_bytes():
                            found.append(f"{path} is not the tree's health check")
                    elif locus and executable and path in ("usr/local/bin/node", "usr/local/bin/wac"):
                        continue
                    elif (locus and parent == "usr/local/bin" and member.issym()
                          and member.linkname == f"/usr/local/cargo/bin/{name}"
                          and not name.startswith("cyfr")):
                        # Dockerfile.locus links the Rust toolchain's commands here.
                        continue
                    elif executable or member.issym() or member.islnk():
                        if path.startswith(("usr/local/bin/", "opt/cyfr/bin/")) or name.startswith("cyfr"):
                            found.append(f"it has an unlisted program: {path}")
        if exported.returncode:
            raise subprocess.CalledProcessError(exported.returncode, exported.args)
    finally:
        subprocess.run(["docker", "rm", "--volumes", made], check=True, capture_output=True)
    return found + [f"it has no readable executable {path}" for path in sorted(expected.keys() - seen)]


# What of the tree's seed a release has, each where the tree has it, and what
# it does not: no home is given a tincture.
SEED = ("seed/entries/", "seed/aqua/")
TINCTURES = "seed/entries/local/t/"


def seed():
    """Each file of the seed as a release has it, and the tree's that it is."""
    tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--cached", "--others", "--exclude-standard", *SEED],
                             check=True, capture_output=True, text=True).stdout.split("\0")
    return {name: ROOT / name for name in tracked if name and not name.startswith(TINCTURES) and (ROOT / name).is_file()}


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
    licences = {f"usr/share/doc/cyfr/{path.relative_to(ROOT)}" for path in [ROOT / "LICENSE", *(ROOT / "LICENSES").iterdir()]}
    link = {"usr/local/bin/cyfr-link", "etc/ssl/certs/ca-certificates.crt"}
    also = {f"usr/local/bin/{name}" for name in PROGRAMS} | {"etc/passwd", "etc/group", "etc/nsswitch.conf"} | link | licences
    return files, read, "usr/share/cyfr", also, "usr/local/bin"


def main(argv):
    programs_only = len(argv) == 3 and argv[0] == "--image-programs" and argv[1] in IMAGE_PROGRAMS
    from_image = len(argv) == 2 and argv[0] == "--image"
    if not (programs_only or from_image or len(argv) == 1 and not argv[0].startswith("-")):
        print("usage: test_seams.py REL | --image IMAGE | --image-programs KIND IMAGE", file=sys.stderr)
        return 64
    with tempfile.TemporaryDirectory(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-test-seams.") as scratch:
        words = doubles_words()
        if programs_only:
            found = image_programs(argv[1], argv[2], words)
        else:
            files, read, prefix, also, programs = of_an_image(argv[1], scratch) if from_image else of_a_folder(pathlib.Path(argv[0]))
            manifest = f"{prefix}/prism/manifest.json"
            if manifest not in files:
                sys.exit(f"test_seams: the release has no {manifest}")
            found = of_the_files(files, shipped(prefix, read(manifest)) | also) + of_the_tree(files, read, prefix)
            expected = HOME_IMAGE_PROGRAMS if from_image else {f"{programs}/{name}": markers for name, markers in PROGRAMS.items()}
            for path, markers in expected.items():
                if path in files:
                    found += of_a_program(pathlib.Path(path).name, read(path), words, markers)
    for why in found:
        print(f"::error::the release: {why}", file=sys.stderr)
    if found:
        return 1
    print("CYFR_TEST_SEAMS=ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
