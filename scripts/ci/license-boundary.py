#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The licence boundary, checked over a checkout's tracked files:

    python3 -I scripts/ci/license-boundary.py [ROOT]
    python3 -I scripts/ci/license-boundary.py --self-test

ROOT is the checkout, the current directory by default. Every breach is
printed as a GitHub error line and the exit is 1. tests/license_boundary_test.py
holds each rule to a case, and runs this on the checkout itself.

1. A header is one whole line: an optional comment opener (OPENERS), then
   `SPDX-License-Identifier: <id>`, then an optional closer (CLOSERS).
2. Required: a checked file carries exactly one header in its first five
   lines, before any line that is neither blank, a shebang, an XML
   declaration, a doctype nor begun by an opener or closer; its id is
   FSL-1.1-Apache-2.0 in the FSL zones, which are apps/enterprise/ and
   enterprise/ (ZONES), and Apache-2.0 elsewhere.
3. Forbidden, on any line of any tracked text file: outside the zones a
   header whose id holds FSL; inside them a header of any other id. A file
   that must show such a line is in EXAMPLES, which is exact.
4. Checked: every file of CHECKED_TYPES, but under the paths NOT_CHECKED
   names, which is exact; in the zones every one.
5. Each shipping Dockerfile sets org.opencontainers.image.licenses in a
   LABEL instruction after its last FROM. Every LABEL instruction setting
   that key gives it the value Apache-2.0. One exception,
   the image that carries the hosting application: in `Dockerfile` alone,
   when its last FROM line is exactly the release selector
   `FROM final-${CYFR_RELEASE}`, no line after it sets the key; the
   stages named final-* are exactly final-cyfr and final-cyfr_enterprise,
   each setting it, final-cyfr to Apache-2.0 alone and
   final-cyfr_enterprise to `Apache-2.0 AND FSL-1.1-Apache-2.0` alone;
   and the argument's default, before the first FROM, is
   `ARG CYFR_RELEASE=cyfr`. The two-licence value anywhere else fails.
6. Nothing Apache-2.0 depends on a zone: no file of DEPENDENTS' folders,
   outside the zones, that is of READ_TYPES
   - holds a path with a step back in it, quoted or not and whatever is
     before it, that leads from its own folder, or a Rust file from its
     crate's, into a zone: what Cargo.toml, a Rust include, package.json,
     tsconfig.json, a JavaScript or TypeScript import, a stylesheet's url(),
     mix.exs or a contract's $ref would reach one by;
   - imports GO_MODULE or a package of it (.go), or names it or a path into a
     zone in go.mod or go.work;
   - names the application :enterprise in a mix.exs, or takes in a module of
     Enterprise's by alias, import, require or use (.ex: a test's own .exs
     may show one that is refused).
   A path that a file must show as an example is in SHOWS, which is exact.
7. Every tracked symlink resolves inside the checkout to a target with the
   same licence. An Apache-2.0 link also has no FSL zone under its target.
   A file it names is read under the symlink's tracked path.

What it deliberately does not do: it reads no comment or string for a
header, so one below line five, or after code, is missing; for rule 6 a
path in a comment counts, and a Go import in one does not, and an Elixir module that is only called by
its whole name does not, which Cyfr.BoundariesTest finds in what was
compiled. A Dockerfile stage's own LABEL sets its licence. The built
image's label is checked by tests/release-boot/enterprise-image.sh.
"""

import os
import re
import shlex
import subprocess
import sys
from collections import deque
from pathlib import Path

ZONES = ("apps/enterprise/", "enterprise/")
FSL = "FSL-1.1-Apache-2.0"
APACHE = "Apache-2.0"

OPENERS = ("<%!--", "<!--", "//", ";;", ";", "--", "/*", "*", "#")
CLOSERS = ("--%>", "-->", "*/")
HEADER = re.compile(
    r"^\s*(?:%s)?\s*SPDX-License-Identifier:\s*(\S.*?)\s*(?:%s)?\s*$"
    % ("|".join(map(re.escape, OPENERS)), "|".join(map(re.escape, CLOSERS)))
)

CHECKED_TYPES = (".ex", ".exs", ".go", ".py", ".mjs", ".js", ".wit", ".rs", ".ts")
# CYFR's own source of the checked types that carries no header yet, and
# third parties' code; each path must still hold a checked file without one.
NOT_CHECKED = {
    "apps/cyfr/assets/vendor/": "third parties' browser libraries, under their own licences",
    "apps/codex/internal/desktop/assets/": "the desktop's page scripts, written without headers",
    "apps/cyfr/priv/static/sw.js": "the service worker, written without a header",
    "seed/entries/": "the seed tinctures' scripts and built bundles, written without headers",
    "tests/wasm/json_form/": "the json_form guest's WIT, written without headers",
}
# Files that must show a forbidden header line as an example, with why.
EXAMPLES = {}

# Where everything is Apache-2.0 but for the zones, and what of it is read for
# what it depends on.
DEPENDENTS = ("crates/", "web/", "apps/", "contracts/")
READ_TYPES = (".go", "go.mod", "go.work", ".rs", ".toml", ".json", ".js", ".mjs", ".cjs", ".jsx", ".ts", ".mts", ".cts",
              ".tsx", ".css", ".ex", ".exs", ".yaml", ".yml")
# Paths into a zone that a file must show as an example, by the file and the
# path, with why. Any other path of that file's is refused as ever.
SHOWS = {
    ("crates/workspace-check/src/apart.rs", "../../../enterprise/a.rs"): "a case of workspace-check's own, which refuses it too",
}
# The one thing in a zone that has a name of its own to be asked for by.
GO_MODULE = "github.com/cyfrworks/cyfr/enterprise"
# What of a Go file is no code, each to its end: a comment, and a string.
GO_COMMENT = r"//[^\n]*|/\*.*?\*/"
GO_STRING = r'"(?:[^"\\\n]|\\.)*"|`[^`]*`|\'(?:[^\'\\\n]|\\.)*\''
GO_ASIDE = re.compile(f"({GO_COMMENT})|({GO_STRING})", re.DOTALL)
GO_IMPORTS = re.compile(r"(?:^|;)[ \t]*import\b\s*(?:\(([^)]*)\)|([^\n;(]*))", re.MULTILINE)
# A path, by the letters one has, whatever is before it and after it.
PATH_SAID = re.compile(r"[\w.@~+*$%/-]+")
ELIXIR_APP = re.compile(r"(?<![\w:]):enterprise\b")
ELIXIR_TAKES = re.compile(r"^\s*(?:alias|import|require|use)[\s(]+Enterprise\b", re.MULTILINE)

SHIPPING = ["Dockerfile", "Dockerfile.locus", "Dockerfile.cyfrd"]
LABEL_KEY = "org.opencontainers.image.licenses"
LABEL_LINE = re.compile(r"^\s*LABEL\s+(.*)$", re.IGNORECASE)
FROM_LINE = re.compile(r"^\s*FROM\s", re.IGNORECASE)
# A FROM line's stage name, when it gives one.
STAGE_NAME = re.compile(r"^\s*FROM\s+(?:--\S+\s+)*\S+\s+AS\s+(\S+)\s*$", re.IGNORECASE)
# The image that carries the hosting application: `Dockerfile`'s last stage
# chosen by the build argument, each choice a stage of its own label.
BOTH = f"{APACHE} AND {FSL}"
SELECTOR = "FROM final-${CYFR_RELEASE}"
SELECTED = {"final-cyfr": APACHE, "final-cyfr_enterprise": BOTH}
SELECTOR_DEFAULT = "ARG CYFR_RELEASE=cyfr"
# An ARG instruction's names, each with its default when it gives one.
ARG_LINE = re.compile(r"^\s*ARG\s+(.*)$", re.IGNORECASE)
HEREDOC_INSTRUCTION = re.compile(r"^\s*(?:RUN|COPY|ADD)\s", re.IGNORECASE)
# Match a heredoc opener, or consume a quoted argument before looking again.
HEREDOC = re.compile(r"""(?<![<\\])<<(?P<tabs>-?)(?P<quote>['"]?)(?P<end>[\w.-]+)(?P=quote)(?=\s|$)|"[^"]*"|'[^']*'""")


def header_id(line):
    m = HEADER.match(line)
    return m.group(1) if m else None


def head_ids(lines):
    """The ids of the headers in the file's head, as rule 2 bounds it."""
    ids = []
    for line in lines[:5]:
        s = line.strip()
        if header_id(line) is not None:
            ids.append(header_id(line))
            continue
        if not (not s or s.startswith("<?xml") or s.lower().startswith("<!doctype") or s.startswith(OPENERS + CLOSERS)):
            break
    return ids


def tracked(root):
    out = subprocess.run(["git", "-C", root, "ls-files", "-z"], check=True, capture_output=True).stdout
    return [p for p in out.decode().split("\0") if p]


def is_fsl(path):
    # A target can be the directory that starts the zone.
    return (path + "/").startswith(ZONES)


def link_stays_in_zone(path, target, root):
    if not target.is_relative_to(root):
        return False
    relative = target.relative_to(root)
    if is_fsl(path):
        return is_fsl(relative.as_posix())
    return not is_fsl(relative.as_posix()) and not any(
        Path(zone).is_relative_to(relative) for zone in ZONES
    )


def file_paths(root):
    """Tracked files and permitted targets, with a breach for each invalid link."""
    paths, errors = {}, []
    for path in tracked(root):
        full = root / path
        if full.is_symlink():
            try:
                target = full.resolve(strict=True)
            except (OSError, RuntimeError) as why:
                errors.append((path, f"cannot resolve symlink: {why}"))
                continue
            if not link_stays_in_zone(path, target, root):
                errors.append((path, f"symlink leaves its licence zone: {target}"))
                continue
            full = target
        paths[path] = full
    return paths, errors


def lines_of(full):
    """The file's lines, or None for a binary or a file not on disk."""
    if full is None or full.is_symlink() or not full.is_file():
        return None
    data = full.read_bytes()
    return None if b"\0" in data[:8192] else data.decode("utf-8", errors="replace").splitlines()


def check_files(paths, not_checked, examples):
    errors, unheaded, shown = [], set(), set()
    for path, full in paths.items():
        lines = lines_of(full)
        if lines is None:
            continue
        zone = is_fsl(path)
        want = FSL if zone else APACHE
        if path.endswith(CHECKED_TYPES):
            skip = None if zone else next((p for p in not_checked if path == p or (p.endswith("/") and path.startswith(p))), None)
            ids = head_ids(lines)
            if skip is not None:
                if ids != [want]:
                    unheaded.add(skip)
            elif ids != [want]:
                errors.append((path, f"a checked file must carry exactly one header, {want}, in its first five lines; it carries {ids or 'none'}"))
        for n, line in enumerate(lines, 1):
            id_ = header_id(line)
            if id_ is None or (id_ == FSL if zone else "FSL" not in id_):
                continue
            if path in examples:
                shown.add(path)
            elif zone:
                errors.append((path, f"a header other than {FSL} in an FSL zone, line {n}: {id_}"))
            else:
                errors.append((path, f"an FSL header outside the FSL zones ({', '.join(ZONES)}), line {n}: {id_}"))
    for p in sorted(set(not_checked) - unheaded):
        errors.append((p, f"a NOT_CHECKED entry is no longer needed, every checked file under it carries its header ({not_checked[p]})"))
    for p in sorted(set(examples) - shown):
        errors.append((p, f"an EXAMPLES entry is no longer needed, the file shows no forbidden header ({examples[p]})"))
    return errors


def go_module(said):
    return said == GO_MODULE or said.startswith(GO_MODULE + "/")


def bases(root, path):
    """The folders a relative path in the file may be from: its own, and for a
    Rust file its crate's, by CARGO_MANIFEST_DIR."""
    own = os.path.dirname(path)
    yield own
    while path.endswith(".rs") and own:
        if os.path.isfile(os.path.join(root, own, "Cargo.toml")):
            yield own
            return
        own = os.path.dirname(own)


def into_zone(folders, said):
    """Whether the relative path `said` leads into a zone from one of them."""
    return any((os.path.normpath(os.path.join(folder, said)) + "/").startswith(ZONES) for folder in folders)


def go_imports(text):
    """What a Go file imports, each with where it is said."""
    # Its comments are blank, and in its strings nothing looks like code; what
    # is left is where it was.
    blank = lambda said: re.sub(r"[^\n]", " ", said)
    code = GO_ASIDE.sub(lambda m: blank(m.group()) if m.group(1) else m.group()[0] + blank(m.group()[1:-1]) + m.group()[-1], text)
    for block in GO_IMPORTS.finditer(code):
        part = 1 if block.group(1) is not None else 2
        for one in re.finditer(r"([\"`])[\s]*\1", block.group(part)):
            start, end = block.start(part) + one.start(), block.start(part) + one.end()
            yield start, text[start + 1 : end - 1]


def dependencies(path, text, folders):
    """What the file depends on in a zone, as (line, what), each found once."""
    found = {}
    at = lambda offset: text.count("\n", 0, offset) + 1
    name = os.path.basename(path)
    if name in ("go.mod", "go.work"):
        for n, line in enumerate(text.splitlines(), 1):
            for word in line.split("//")[0].split():
                word = word.strip("\"`()")
                if go_module(word) or word.startswith((".", "/.")) and into_zone(folders, word.lstrip("/")):
                    found.setdefault(n, word)
        return sorted(found.items())
    if path.endswith(".go"):
        for start, said in go_imports(text):
            if go_module(said):
                found.setdefault(at(start), said)
    for n, line in enumerate(text.splitlines(), 1):
        if "enterprise" not in line:  # Which every path into a zone has in it.
            continue
        # JSON may have a slash as `\\/`.
        for one in PATH_SAID.findall(line.replace("\\/", "/")):
            if ".." in one.split("/") and into_zone(folders, one.lstrip("/")):
                found.setdefault(n, one)
    if name == "mix.exs":
        for one in ELIXIR_APP.finditer(text):
            found.setdefault(at(one.start()), one.group())
    if path.endswith(".ex"):
        for one in ELIXIR_TAKES.finditer(text):
            found.setdefault(at(one.start() + len(one.group()) - 1), one.group().strip())
    return sorted(found.items())


def check_dependencies(root, paths, shows):
    errors, shown = [], set()
    for path, full in paths.items():
        if not path.startswith(DEPENDENTS) or is_fsl(path) or not path.endswith(READ_TYPES):
            continue
        for n, what in dependencies(path, "\n".join(lines_of(full) or []), list(bases(root, path))):
            if (path, what) in shows:
                shown.add((path, what))
                continue
            errors.append((path, f"an Apache-2.0 file that depends on an FSL zone ({', '.join(ZONES)}), line {n}: {what}"))
    for path, what in sorted(set(shows) - shown):
        errors.append((path, f"a SHOWS entry is no longer needed, the file shows no {what} ({shows[path, what]})"))
    return errors


def check_label(paths, dockerfile):
    lines = lines_of(paths.get(dockerfile))
    if lines is None:
        return [(dockerfile, "a shipping Dockerfile is missing")]
    parsed = instructions(lines)
    froms = [(n, line) for n, line in parsed if FROM_LINE.match(line)]
    last_from, last_stage = froms[-1] if froms else (0, "")
    selector = dockerfile == "Dockerfile" and last_stage.strip() == SELECTOR
    errors, last_set, stage, finals = [], 0, None, {}
    for n, line in parsed:
        if FROM_LINE.match(line):
            m = STAGE_NAME.match(line)
            stage = m.group(1) if m else None
            if stage and stage.lower().startswith("final-"):
                finals.setdefault(stage, [])
        label = LABEL_LINE.match(line)
        if label is None:
            continue
        values = licence_values(label.group(1))
        if not values:
            continue
        want = SELECTED.get(stage, APACHE) if selector else APACHE
        if stage == "final-cyfr_enterprise" and selector and any(v != BOTH for v in values):
            errors.append((dockerfile, f"line {n} labels final-cyfr_enterprise, the Fair Source image's stage, other than {BOTH}: {line.strip()}"))
        elif any(v != want for v in values):
            errors.append((dockerfile, f"line {n} sets {LABEL_KEY} to other than {APACHE}: {line.strip()}"))
        if stage in finals:
            finals[stage] += values
        last_set = n
    if selector:
        errors += [(dockerfile, f"the last FROM line is the release selector {SELECTOR}, but {why}") for why in selector_breaches(parsed, last_set, last_from, finals)]
    elif not last_set:
        errors.append((dockerfile, f"no line sets {LABEL_KEY}; it must be {APACHE}"))
    elif last_set < last_from:
        errors.append((dockerfile, f"no line sets {LABEL_KEY} after the last FROM line ({last_from})"))
    return errors


def licence_values(arguments):
    """Values of the licence key in LABEL's assignment or legacy pair form."""
    try:
        words = shlex.split(arguments)
    except ValueError:
        return [None] if LABEL_KEY in arguments else []
    if not words:
        return []
    if "=" not in words[0]:
        return [" ".join(words[1:])] if words[0] == LABEL_KEY else []
    return [value for key, _, value in (word.partition("=") for word in words) if key == LABEL_KEY]


def instructions(lines):
    """Join continuations and skip comment lines and heredoc bodies."""
    out, start, parts = [], 0, []
    heredocs = deque()
    for n, line in enumerate(lines, 1):
        if heredocs:
            end, strip_tabs = heredocs[0]
            if (line.lstrip("\t") if strip_tabs else line) == end:
                heredocs.popleft()
            continue
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if not parts:
            start = n
        if line.rstrip().endswith("\\"):
            parts.append(line.rstrip()[:-1])
            continue
        text = " ".join(parts + [line])
        out.append((start, text))
        if HEREDOC_INSTRUCTION.match(text):
            heredocs.extend((m["end"], m["tabs"] == "-") for m in HEREDOC.finditer(text) if m["end"])
        parts = []
    if parts:
        out.append((start, " ".join(parts)))
    return out


def selector_breaches(parsed, last_set, last_from, finals):
    """What the release selector's shape lacks: no label after it, exactly
    the two final stages each labelled, and the argument's default."""
    breaches = []
    if last_set > last_from:
        breaches.append(f"line {last_set} after it sets {LABEL_KEY} for both images")
    if set(finals) != set(SELECTED):
        breaches.append(f"the final-* stages are {sorted(finals)}, not {sorted(SELECTED)}")
    for name in sorted(set(SELECTED) & set(finals)):
        if not finals[name]:
            breaches.append(f"the stage {name} labels no licence; it must be {SELECTED[name]}")
    first_from = next(n for n, line in parsed if FROM_LINE.match(line))
    args = [(n, text) for n, text in parsed if (m := ARG_LINE.match(text))
            and any(word.startswith("CYFR_RELEASE=") for word in m.group(1).split())]
    defaults = [n for n, _text in args]
    if len(args) != 1 or args[0][0] >= first_from or args[0][1].strip() != SELECTOR_DEFAULT:
        breaches.append(f"the lines giving CYFR_RELEASE a default are {defaults}, not one line before the first FROM reading {SELECTOR_DEFAULT}, the ordinary image's default")
    return breaches


def check(root, not_checked=None, examples=None, shows=None):
    """Every breach in the checkout at ROOT, as (path, message)."""
    root = Path(root).resolve()
    paths, errors = file_paths(root)
    errors += check_files(paths, NOT_CHECKED if not_checked is None else not_checked, EXAMPLES if examples is None else examples)
    errors += check_dependencies(root, paths, SHOWS if shows is None else shows)
    for dockerfile in SHIPPING:
        errors += check_label(paths, dockerfile)
    return errors


def self_test():
    from tempfile import TemporaryDirectory

    with TemporaryDirectory(prefix="cyfr-license-boundary-") as directory:
        root = Path(directory) / "checkout"
        root.mkdir()

        def write(path, text):
            full = root / path
            full.parent.mkdir(parents=True, exist_ok=True)
            full.write_text(text, encoding="utf-8")

        def track():
            subprocess.run(["git", "-C", root, "add", "-A"], check=True)

        def breaches():
            return check(root, not_checked={}, examples={}, shows={})

        subprocess.run(["git", "-C", root, "init", "-q"], check=True)
        shipping = f'FROM scratch\nLABEL {LABEL_KEY}="{APACHE}"\n'
        for path in ("Dockerfile", "Dockerfile.locus", "Dockerfile.cyfrd"):
            write(path, shipping)
        write("crates/a.rs", f"// SPDX-License-Identifier: {APACHE}\n")
        write("enterprise/a.ts", f"// SPDX-License-Identifier: {FSL}\n")
        (root / "crates/alias.rs").symlink_to("a.rs")
        track()
        assert not (errors := breaches()), errors

        outside = Path(directory) / "outside.txt"
        outside.touch()
        (root / "crates/outside").symlink_to(outside)
        (root / "crates/fsl").symlink_to("../enterprise")
        (root / "enterprise/apache").symlink_to("../crates")
        (root / "crates/indirect").symlink_to("fsl/a.ts")
        (root / "crates/dangling").symlink_to("missing")
        write("crates/unheaded.rs", "fn f() {}\n")
        write("enterprise/unheaded.ts", "export {};\n")
        write("Dockerfile.cyfrd", shipping + "FROM scratch\n")
        track()
        expected = {
            "crates/outside": "symlink leaves its licence zone",
            "crates/fsl": "symlink leaves its licence zone",
            "enterprise/apache": "symlink leaves its licence zone",
            "crates/indirect": "symlink leaves its licence zone",
            "crates/dangling": "cannot resolve symlink",
            "crates/unheaded.rs": "a checked file must carry exactly one header",
            "enterprise/unheaded.ts": "a checked file must carry exactly one header",
            "Dockerfile.cyfrd": "after the last FROM line",
        }
        errors = breaches()
        assert len(errors) == len(expected), errors
        for path, message in errors:
            assert expected.pop(path) in message, (path, message)
    print("license boundary self-test passed")
    return 0


def main(argv):
    if argv[1:] == ["--self-test"]:
        return self_test()
    errors = check(argv[1] if len(argv) > 1 else ".")
    for path, message in errors:
        print(f"::error file={path}::{message}")
    if errors:
        print("License boundary check failed. Fix the files above.")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
