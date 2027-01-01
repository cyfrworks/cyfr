#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Compiles cyfr-dial, by which the app reaches a CYFR by its link
(apps/codex/cmd/cyfr-dial), for the systems the app is packed for:

    python3 -I apps/prism/package/dial.py FOLDER [KIND]

FOLDER then has `cyfr-dial-TARGET` for each, as Tauri calls a program that an
app brings, and `cyfr-dial-TARGET.licences.txt`, which has the licence of
everything that is linked into it and goes wherever it goes. A TARGET is Rust's
name of a system. KIND is macos, windows or linux, and none is all of them.

It has the build tags that the pinned tailcat ships, as the service at a
CYFR's end has (Dockerfile). Nothing of it is C, so that one machine compiles it
for every system, and no path of that machine is in it.

Exit 0, 1 when something is not as it has to be, 64 on usage.
"""
import json, os, re, subprocess, sys
from pathlib import Path

CODEX = Path(__file__).resolve().parents[2] / "codex"
# Each kind of system: as Rust calls each of it, and as Go does.
KINDS = {
    "macos": {"aarch64-apple-darwin": ("darwin", "arm64")},
    "windows": {"x86_64-pc-windows-msvc": ("windows", "amd64"), "aarch64-pc-windows-msvc": ("windows", "arm64")},
    "linux": {"x86_64-unknown-linux-gnu": ("linux", "amd64"), "aarch64-unknown-linux-gnu": ("linux", "arm64")},
}
TERMS = re.compile(r"(licen[cs]e|copying|notice|patents)([.-].*)?$", re.IGNORECASE)


def go(*args, **more):
    return subprocess.run(["go", *args], cwd=CODEX, env={**os.environ, "CGO_ENABLED": "0", **more}, check=True, stdout=subprocess.PIPE, text=True).stdout


def objects(text):
    at, read = 0, json.JSONDecoder()
    while at < len(text):
        one, at = read.raw_decode(text, at)
        at += len(text[at:]) - len(text[at:].lstrip())
        yield one


def licences(listed):
    """The terms of each module that is linked in, and of Go itself: those at
    its root, and those of a folder that is linked in and has its own."""
    terms = {("Go", go("env", "GOVERSION").strip()): {"LICENSE": Path(go("env", "GOROOT").strip(), "LICENSE")}}
    for package in listed:
        module = package.get("Module")
        if not module or module.get("Main"):
            continue
        module = module.get("Replace", module)
        root, folder = Path(module["Dir"]), Path(package["Dir"])
        its = terms.setdefault((module["Path"], module.get("Version", "")), {})
        for at in [folder, *folder.parents]:
            its.update({str(one.relative_to(root)): one for one in at.iterdir() if one.is_file() and TERMS.match(one.name)})
            if at == root:
                break
    for (name, version), its in sorted(terms.items()):
        if not its:
            sys.exit(f"refused: {name} {version} says no terms")
        for at, file in sorted(its.items()):
            yield f"{'=' * 78}\n{name} {version}: {at}\n{'=' * 78}\n\n{file.read_text(errors='replace').strip()}\n"


def main(argv):
    if not 1 <= len(argv) <= 2 or not set(argv[1:]) <= set(KINDS):
        print(__doc__, file=sys.stderr)
        return 64
    folder = Path(argv[0]).resolve()
    folder.mkdir(parents=True, exist_ok=True)
    go("mod", "download")
    tags = Path(go("list", "-m", "-f", "{{.Dir}}", "github.com/tailscale/tailcat").strip(), "build-tags.txt").read_text().strip()
    for target, (system, processor) in [it for kind in argv[1:] or KINDS for it in KINDS[kind].items()]:
        its = {"GOOS": system, "GOARCH": processor}
        program = folder / f"cyfr-dial-{target}{'.exe' if system == 'windows' else ''}"
        go("build", "-trimpath", "-buildvcs=false", "-ldflags=-s -w", "-tags", tags, "-o", str(program), "./cmd/cyfr-dial", **its)
        listed = objects(go("list", "-deps", "-json=Dir,Module", "-tags", tags, "./cmd/cyfr-dial", **its))
        said = "cyfr-dial is CYFR's, under the Apache License 2.0. What follows is linked into it, each\nunder its own terms.\n\n" + "\n".join(licences(listed))
        (folder / f"cyfr-dial-{target}.licences.txt").write_text(said)
        print(f"{program.name}: {program.stat().st_size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
