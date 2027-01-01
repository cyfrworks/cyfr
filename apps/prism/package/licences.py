#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Writes the list of everything of others that a package of the app has in it,
each with its licence, which the app opens from its menu:

    python3 -I apps/prism/package/licences.py FILE WEB DIAL [TARGET]

TARGET is the system the package is for, as Rust calls it, and the one this runs
on where it is not said. Nobody keeps the list by hand. What the program is
linked with is asked of Cargo, what Rust's own library has of others of the
toolchain that is here, WEB is what web/prism/build.mjs says it bundled, and
DIAL is the folder that dial.py filled. What no package manager knows of, and
the terms of a part that brings none, are in `licences/` beside this.

A part whose terms are nowhere, or are none of those known here, is refused by
its name, and so is one under a licence of GNU's: a person then looks at it
before anybody is given it.

Exit 0, 1 when a part is refused, 64 on usage.
"""
import html, json, os, re, subprocess, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
# What a file of terms is called, in a part's own folder and below it.
TERMS = re.compile(r"(un)?(licen[cs]es?|copying|copyright|notice|patents)([._-][\w.-]*)?$", re.IGNORECASE)
CODE = re.compile(r"\.(rs|c|h|cc|cpp|go|py|js|ts|json|toml|ya?ml|sh|pl)$", re.IGNORECASE)
# The terms that are known here, by what each says of itself.
KNOWN = {
    "Apache-2.0": r"Apache License",
    "MIT": r"Permission is hereby granted, free of\s+charge",
    "BSD": r"Redistribution and use in source and binary forms",
    "ISC": r"Permission to use, copy, modify,? and(/or)? distribute",
    "MPL-2.0": r"Mozilla Public License",
    "Zlib": r"Permission is granted to anyone to use this software for any\s+purpose",
    "OFL-1.1": r"SIL OPEN FONT LICENSE",
    "Unicode-3.0": r"UNICODE LICENSE V3",
    "Unlicense": r"released into the public domain",
    "CC0-1.0": r"CC0 1\.0 Universal",
    "CDLA-Permissive-2.0": r"Community Data License Agreement",
}
GNU = re.compile(r"GNU (LESSER |AFFERO |LIBRARY )?GENERAL PUBLIC LICENSE\s+Version")


def part(name, version, licence, at, texts):
    return {"name": name, "version": version, "licence": licence, "from": at, "texts": texts}


def kept(name):
    return (HERE / "licences" / f"{name}.txt").read_text(encoding="utf-8")


def cargo(*args):
    return subprocess.run(["cargo", *args, "--manifest-path", str(ROOT / "apps/prism/Cargo.toml"), "--locked"], cwd=ROOT, check=True, stdout=subprocess.PIPE, encoding="utf-8").stdout


def linked(target):
    """Every crate the program is linked with, without what only compiles it."""
    tree = cargo("tree", "--package=prism", "--edges=normal,no-proc-macro", f"--target={target}", "--prefix=none", "--format={p}")
    named = {tuple(line.split()[:2]) for line in tree.splitlines() if line.strip()}
    for crate in json.loads(cargo("metadata", "--format-version=1"))["packages"]:
        name, version = crate["name"], crate["version"]
        # One without a source is CYFR's own.
        if (name, f"v{version}") not in named or not crate["source"]:
            continue
        folder = Path(crate["manifest_path"]).parent
        texts = [one.read_text(encoding="utf-8", errors="replace") for one in sorted(folder.rglob("*")) if TERMS.match(one.name) and not CODE.search(one.name) and one.is_file()]
        of = (crate["repository"] or "").rstrip("/").rpartition("/")[2].removesuffix(".git")
        if not texts and (HERE / "licences" / f"{of}.txt").exists():
            texts = [kept(of)]
        yield part(name, version, crate["license"] or "", f"https://crates.io/crates/{name}/{version}", texts)


def library(target):
    """Rust's own library, and what it has of others in it for this system."""
    system = Path(subprocess.run(["rustc", "--print", "sysroot"], cwd=ROOT, check=True, stdout=subprocess.PIPE, encoding="utf-8").stdout.strip())
    release = subprocess.run(["rustc", "--version"], cwd=ROOT, check=True, stdout=subprocess.PIPE, encoding="utf-8").stdout.split()[1]
    there = {re.match(r"lib(\w+)-[0-9a-f]+$", one.stem)[1] for one in (system / "lib/rustlib" / target / "lib").glob("lib*.rlib")}
    if not there:
        sys.exit(f"refused: the toolchain has no library for {target}")
    said = (system / "share/doc/rust/COPYRIGHT-library.html").read_text(encoding="utf-8")
    own, *others = re.split(r"<h3>\W*(?=[\w-]+-\d)", said)
    terms = [one.read_text(encoding="utf-8") for name in ("Apache-2.0", "MIT", "Unicode-3.0") for one in [system / f"share/doc/rust/licenses/{name}.txt"]]
    yield part("Rust's standard library", release, "(MIT OR Apache-2.0) AND Unicode-3.0", "https://github.com/rust-lang/rust", terms)
    for other in others:
        name, version = re.match(r"([\w-]+?)-(\d[\w.+-]*)", other).groups()
        if name.replace("-", "_") in there:
            licence = re.search(r"<strong>License:</strong>\s*([^<]+)|License:\s*([^<\n]+)", other)
            texts = [html.unescape(re.sub(r"<[^>]+>", "", one)) for one in re.findall(r"(?s)<pre>(.*?)</pre>", other)]
            yield part(name, version, next(filter(None, licence.groups())).strip() if licence else "", f"https://crates.io/crates/{name}/{version}", texts)


def beside(target):
    """What the package has that no package manager knows of."""
    if "windows" in target:
        yield part("Microsoft's loader of WebView2", "", "BSD-3-Clause", "https://www.nuget.org/packages/Microsoft.Web.WebView2", [kept("webview2-loader")])
        yield part("NSIS, in the installer and the uninstaller", "", "Zlib AND bzip2 AND CPL-1.0 with an exception for what it is linked with", "https://nsis.sourceforge.io", [kept("nsis")])
        yield part("nsis-tauri-utils, in the installer and the uninstaller", "", "MIT OR Apache-2.0", "https://github.com/tauri-apps/nsis-tauri-utils", [kept("nsis-tauri-utils")])


def held(parts):
    """The parts, each once, refusing what nobody has looked at."""
    once = {}
    for one in parts:
        its = [text for text in one["texts"] if text.strip()]
        known = [name for name, says in KNOWN.items() if any(re.search(says, text, re.IGNORECASE) for text in its)]
        who = f"{one['name']} {one['version']}".strip()
        if not known:
            sys.exit(f"refused: {who} ({one['licence'] or 'no licence said'}) has no terms that are known here")
        if any(GNU.search(text) for text in its):
            sys.exit(f"refused: {who} has terms of GNU's, which a package cannot keep to")
        once[who.lower(), one["from"]] = {**one, "who": who, "licence": one["licence"] or ", ".join(known), "texts": its}
    return [once[key] for key in sorted(once)]


def written(groups):
    """The list, and then each text once, with a number that the list names."""
    texts, lines = {}, []
    # Two that differ in where their lines break are one.
    number = lambda text: texts.setdefault(" ".join(text.split()), (len(texts) + 1, text.strip("\n").rstrip()))[0]
    own = number((ROOT / "LICENSES/Apache-2.0.txt").read_text(encoding="utf-8"))
    for title, parts in groups:
        lines += ["", title, "-" * len(title), ""]
        for one in parts:
            numbers = sorted({number(text) for text in one["texts"]})
            lines += [f"{one['who']}: {one['licence']}", f"    {one['from']}", f"    Text {', '.join(map(str, numbers))}"]
    head = f"""CYFR
Copyright 2026 CYFR Works Inc.

CYFR is under the Apache License 2.0, text {own} below. This app also has in it
what others made, each part under its own terms. Here is each, with its licence,
where its source is, and which of the texts below are its terms. CYFR changed
none of them."""
    below = [f"\n{'=' * 78}\nText {nth}\n{'=' * 78}\n\n{text}" for nth, text in texts.values()]
    return "\n".join([head, *lines, *below]) + "\n"


def main(argv):
    if not 3 <= len(argv) <= 4:
        print(__doc__, file=sys.stderr)
        return 64
    file, web, dial = map(Path, argv[:3])
    target = argv[3] if argv[3:] else subprocess.run(["rustc", "--print", "host-tuple"], cwd=ROOT, check=True, stdout=subprocess.PIPE, encoding="utf-8").stdout.strip()
    groups = [
        ("What the app shows itself by", held(json.loads(web.read_text(encoding="utf-8")))),
        ("What its program is made of", held([*linked(target), *library(target), *beside(target)])),
        ("What reaches a CYFR by its link, cyfr-dial", held(json.loads((dial / f"cyfr-dial-{target}.licences.json").read_text(encoding="utf-8")))),
    ]
    file.parent.mkdir(parents=True, exist_ok=True)
    with open(file, "w", encoding="utf-8", newline="\n") as out:
        out.write(written(groups))
    print(f"{file}: {sum(len(parts) for _, parts in groups)} parts, {file.stat().st_size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
