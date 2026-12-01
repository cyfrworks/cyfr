#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The licence boundary, checked over a checkout's tracked files:

    python3 -I scripts/ci/license-boundary.py [ROOT]

ROOT is the checkout, the current directory by default. Every breach is
printed as a GitHub error line and the exit is 1; a clean tree exits 0.
.github/workflows/license-lint.yml runs it, and
tests/license_boundary_test.py holds each rule to a case that breaks it.

A header is an `SPDX-License-Identifier:` line in a file's leading
comments: the comments before its first line of anything else, read in the
comment syntaxes the tree uses (`#`, `//`, `;`, `--`, `/* */`, `<!-- -->`),
past a shebang, an XML declaration or a doctype. A mention anywhere else (a
string, a block quotation, a comment after code) is no header.

The rules, with `apps/enterprise/` the one FSL-1.1-Apache-2.0 zone:
- every file of a checked type in the zone carries exactly one header,
  FSL-1.1-Apache-2.0; every checked source file outside it exactly one,
  Apache-2.0, but for the third-party files THIRD_PARTY names;
- no file anywhere outside the zone carries an FSL header, and no file in
  the zone carries a header of another licence, or two;
- each shipping image, the last stage of each Dockerfile SHIPPING names,
  has the effective licence label Apache-2.0, a later LABEL and one
  inherited from an earlier stage counted;
- the `locus` release holds `prima` and `locus` alone and its app depends
  in the umbrella on `prima` alone, so that image releases the contracts
  and its own app and nothing else.
"""

import os
import re
import shlex
import subprocess
import sys

ZONE = "apps/enterprise/"
FSL = "FSL-1.1-Apache-2.0"
APACHE = "Apache-2.0"

# The checked source outside the zone, as git pathspecs (a `*` crosses `/`).
CHECKED = [
    "*.ex",
    "*.exs",
    "apps/codex/*.go",
    "apps/locus/keeper/*.go",
    "tests/locus-backends-image/*.py",
    "tests/locus-backends-image/*.mjs",
    "tests/fixtures/*.go",
    "wit/*.wit",
    "apps/cyfr/assets/js/*.js",
    "apps/cyfr/assets/js/hooks/*.js",
]
# The same types, checked anywhere in the zone.
ZONE_TYPES = (".ex", ".exs", ".go", ".py", ".mjs", ".wit", ".js")

# Third-party files among the checked source outside the zone, each with
# the reason it carries its own licence and not CYFR's. Exact: a listed
# file that is gone, or that would pass without its entry, fails.
THIRD_PARTY = {}

SHIPPING = ["Dockerfile", "Dockerfile.locus"]
LICENSE_LABEL = "org.opencontainers.image.licenses"

LINE_MARKERS = ("#", "//", ";", "--")
BLOCKS = (("/*", "*/"), ("<!--", "-->"))
SPDX = re.compile(r"SPDX-License-Identifier:\s*(.*?)\s*$")


def leading_comments(text):
    """The text of each line of the file's leading comments, markers removed."""
    out = []
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i].strip()
        if not line or line.startswith("#!") or line.startswith("<?xml") or line.lower().startswith("<!doctype"):
            i += 1
            continue
        block = next((b for b in BLOCKS if line.startswith(b[0])), None)
        if block:
            opener, closer = block
            body = line[len(opener):]
            while closer not in body:
                out.append(body)
                i += 1
                if i == len(lines):
                    return out
                body = lines[i].strip()
                if opener == "/*":
                    body = body.lstrip("*")
            end = body.index(closer)
            out.append(body[:end])
            i += 1
            if body[end + len(closer):].strip():
                return out
            continue
        marker = next((m for m in LINE_MARKERS if line.startswith(m)), None)
        if marker is None:
            return out
        out.append(line.lstrip(marker[0]).lstrip("/-"))
        i += 1
    return out


def headers(text):
    """The licence expression of each header the file carries, in order."""
    found = []
    for line in leading_comments(text):
        m = SPDX.search(line)
        if m:
            found.append(m.group(1))
    return found


def git_files(root, *pathspecs):
    out = subprocess.run(
        ["git", "-C", root, "ls-files", "-z", "--", *pathspecs],
        check=True,
        capture_output=True,
    ).stdout
    return [p for p in out.decode().split("\0") if p]


def read_text(root, path):
    """The file's text, or None for a binary, a symlink or a file not on disk."""
    full = os.path.join(root, path)
    if os.path.islink(full) or not os.path.isfile(full):
        return None
    with open(full, "rb") as f:
        data = f.read()
    if b"\0" in data[:8192]:
        return None
    return data.decode("utf-8", errors="replace")


def check_headers(root, third_party):
    errors = []
    for pattern in CHECKED:
        if not git_files(root, pattern):
            errors.append((None, f"no tracked source matches {pattern}; the lint would check nothing there"))
    checked = set(git_files(root, *CHECKED))
    for path in git_files(root):
        text = read_text(root, path)
        if text is None:
            continue
        found = headers(text)
        if path.startswith(ZONE):
            if path.endswith(ZONE_TYPES):
                if found != [FSL]:
                    errors.append((path, f"a file in the FSL zone must carry exactly one header, {FSL}; it carries {found or 'none'}"))
            elif found not in ([], [FSL]):
                errors.append((path, f"a file in the FSL zone carries no header but {FSL}, and one at most; it carries {found}"))
            continue
        if any("FSL-" in expression for expression in found):
            errors.append((path, f"an FSL header outside the FSL zone ({ZONE}); it carries {found}"))
        elif path in checked and path not in third_party and found != [APACHE]:
            errors.append((path, f"a source file outside the FSL zone must carry exactly one header, {APACHE}; it carries {found or 'none'}"))
    for path, reason in sorted(third_party.items()):
        text = read_text(root, path) if path in checked else None
        if text is None:
            errors.append((path, f"a third-party exception names a file that is not checked source ({reason})"))
        elif headers(text) == [APACHE]:
            errors.append((path, f"a third-party exception names a file that carries CYFR's header; remove its entry ({reason})"))
    return errors


def instructions(text):
    """(line number, keyword, arguments) of each Dockerfile instruction."""
    out = []
    pending, start = "", 0
    for n, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if not pending and (not stripped or stripped.startswith("#")):
            continue
        if pending and stripped.startswith("#"):
            continue
        if not pending:
            start = n
        if stripped.endswith("\\"):
            pending += stripped[:-1] + " "
            continue
        whole = (pending + stripped).strip()
        pending = ""
        keyword, _, rest = whole.partition(" ")
        out.append((start, keyword.upper(), rest.strip()))
    return out


def label_pairs(rest):
    words = shlex.split(rest)
    if words and "=" not in words[0]:
        return [(words[0], " ".join(words[1:]))]
    return [tuple(w.split("=", 1)) for w in words if "=" in w]


def check_label(root, dockerfile):
    path = os.path.join(root, dockerfile)
    if not os.path.isfile(path):
        return [(dockerfile, "a shipping Dockerfile is missing")]
    stages = []
    for n, keyword, rest in instructions(open(path).read()):
        if keyword == "FROM":
            words = [w for w in rest.split() if not w.startswith("--")]
            name = words[2].lower() if len(words) >= 3 and words[1].upper() == "AS" else None
            stages.append({"name": name, "base": words[0].lower(), "labels": []})
        elif keyword == "LABEL" and stages:
            for key, value in label_pairs(rest):
                if key == LICENSE_LABEL:
                    stages[-1]["labels"].append((n, value))
    if not stages:
        return [(dockerfile, "no stage")]
    chain, stage = [], stages[-1]
    while stage is not None:
        chain.insert(0, stage)
        earlier = stages[: stages.index(stage)]
        stage = next((s for s in reversed(earlier) if s["name"] == stage["base"]), None)
    labels = [label for s in chain for label in s["labels"]]
    if not labels:
        return [(dockerfile, f"the shipping image has no {LICENSE_LABEL} label; it must be {APACHE}")]
    n, value = labels[-1]
    if value != APACHE:
        return [(dockerfile, f"the shipping image's effective {LICENSE_LABEL} label (line {n}) is {value!r}; it must be {APACHE} alone")]
    return []


def check_locus(root):
    errors = []
    roster, in_block, in_apps = [], False, False
    for line in open(os.path.join(root, "mix.exs")).read().splitlines():
        if not in_block:
            in_block = line == "      locus: ["
        elif not in_apps:
            in_apps = "applications: [" in line
        elif "]" in line:
            break
        else:
            roster.append(line.lstrip(" ").split(":", 1)[0])
    if sorted(roster) != ["locus", "prima"]:
        errors.append(("mix.exs", f"the locus release must hold prima and locus alone, found: {sorted(roster) or 'nothing'}"))
    deps_text = open(os.path.join(root, "apps/locus/mix.exs")).read()
    deps = sorted(set(re.findall(r"\{:([a-z_]+), in_umbrella: true", deps_text)))
    if deps != ["prima"]:
        errors.append(("apps/locus/mix.exs", f"locus may depend in the umbrella on prima alone, found: {deps or 'nothing'}"))
    return errors


def check(root, third_party=None):
    """Every breach in the checkout at ROOT, as (path or None, message)."""
    third_party = THIRD_PARTY if third_party is None else third_party
    errors = check_headers(root, third_party)
    for dockerfile in SHIPPING:
        errors += check_label(root, dockerfile)
    return errors + check_locus(root)


def main(argv):
    root = argv[1] if len(argv) > 1 else "."
    errors = check(root)
    for path, message in errors:
        print(f"::error file={path}::{message}" if path else f"::error::{message}")
    if errors:
        print("License boundary check failed. Fix the files above.")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
