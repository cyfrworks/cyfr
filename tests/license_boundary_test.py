#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/ci/license-boundary.py held to each rule its header states: a
# small checkout that passes, then one change per case, each refused for
# the reason named or passed, and the real checkout passing as the
# workflow runs it. Needs git and python3.
#   python3 -I tests/license_boundary_test.py
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts", "ci", "license-boundary.py")
spec = importlib.util.spec_from_file_location("license_boundary", SCRIPT)
lb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lb)

GIT_ENV = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"):
    GIT_ENV.pop(name, None)

APACHE = "SPDX-License-Identifier: Apache-2.0"
FSL = "SPDX-License-Identifier: FSL-1.1-Apache-2.0"
COPY = "Copyright 2026 CYFR Works Inc."
LABEL = 'LABEL org.opencontainers.image.licenses="Apache-2.0"'
OLD_LABEL = 'LABEL org.opencontainers.image.licenses="Apache-2.0 AND FSL-1.1-Apache-2.0"'

# The reasons, each a phrase only its rule's message holds.
ZONE_ONE = "a file in the FSL zone must carry exactly one header"
ZONE_OTHER = "a file in the FSL zone carries no header but"
OUTSIDE_FSL = "an FSL header outside the FSL zone"
OUTSIDE_APACHE = "outside the FSL zone must carry exactly one header, Apache-2.0"
LABEL_WRONG = "effective org.opencontainers.image.licenses label"
LABEL_NONE = "has no org.opencontainers.image.licenses label"
EXCEPTION_GONE = "names a file that is not checked source"
EXCEPTION_STALE = "names a file that carries CYFR's header"
EMPTY = "no tracked source matches"
ROSTER = "the locus release must hold"
DEPS = "locus may depend"
REASONS = [ZONE_ONE, ZONE_OTHER, OUTSIDE_FSL, OUTSIDE_APACHE, LABEL_WRONG, LABEL_NONE, EXCEPTION_GONE, EXCEPTION_STALE, EMPTY, ROSTER, DEPS]

MIX = f"""# {APACHE}
# {COPY}
  defp releases do
    [
      locus: [
        applications: [
          prima: :permanent,
          locus: :permanent
        ]
      ]
    ]
  end
"""

# A checkout that passes: a file of each checked type outside the zone, one
# in the zone, both images, the locus release, and a prose quotation.
BASE = {
    "mix.exs": MIX,
    "apps/locus/mix.exs": f"# {APACHE}\n# {COPY}\n  defp deps, do: [{{:prima, in_umbrella: true}}]\n",
    "apps/sanctum/lib/sanctum.ex": f"# {APACHE}\n# {COPY}\n\ndefmodule Sanctum do\nend\n",
    "apps/codex/a.go": f"// {APACHE}\n// {COPY}\n\npackage a\n",
    "apps/locus/keeper/a.go": f"// {APACHE}\npackage a\n",
    "tests/fixtures/a.go": f"// {APACHE}\npackage a\n",
    "tests/locus-backends-image/a.py": f"#!/usr/bin/env python3\n# {APACHE}\n",
    "tests/locus-backends-image/a.mjs": f"// {APACHE}\n",
    "wit/a.wit": f"// {APACHE}\npackage cyfr:a;\n",
    "apps/cyfr/assets/js/a.js": f"// {APACHE}\n",
    "apps/cyfr/assets/js/hooks/a.js": f"/* {APACHE} */\nexport default {{}};\n",
    "apps/locus/a.css": f"/*\n * {APACHE}\n */\n",
    "README.md": f"# CYFR\n\nA header reads `{FSL}` in the zone.\n",
    "apps/enterprise/lib/enterprise.ex": f"# {FSL}\n# {COPY}\n\ndefmodule Enterprise do\nend\n",
    "Dockerfile": f"FROM hexpm/elixir AS builder\nRUN true\n\nFROM debian AS runner\nLABEL org.opencontainers.image.source=\"s\"\n{LABEL}\n",
    "Dockerfile.locus": f"FROM debian\n{LABEL}\n",
}

DOCKERFILE = BASE["Dockerfile"]

# (case, changes: path -> text, or None to remove; the third-party list;
#  the refusals expected, as (path, reason); none means it passes)
CASES = [
    # The review's probes (#651).
    ("an FSL identifier indented in a leading block comment of Locus CSS, line four",
     {"apps/locus/review.css": f"/*\n *\n *\n         * {FSL}\n */\n"}, None,
     [("apps/locus/review.css", OUTSIDE_FSL)]),
    ("a Go file in the zone with no header",
     {"apps/enterprise/review.go": "package enterprise\n"}, None,
     [("apps/enterprise/review.go", ZONE_ONE)]),
    ("an Elixir file in the zone whose only SPDX text is a quoted @example",
     {"apps/enterprise/review.ex": f'defmodule Review do\n  @example "{FSL}"\nend\n'}, None,
     [("apps/enterprise/review.ex", ZONE_ONE)]),
    ("a shell file in the zone declaring Apache-2.0 OR MIT",
     {"apps/enterprise/review.sh": f"# {APACHE} OR MIT\n"}, None,
     [("apps/enterprise/review.sh", ZONE_OTHER)]),
    ("the old label appended after the right one in the ordinary Dockerfile",
     {"Dockerfile": DOCKERFILE + "\n" + OLD_LABEL + "\n"}, None,
     [("Dockerfile", LABEL_WRONG)]),
    ("the ordinary Dockerfile's label replaced by the old one",
     {"Dockerfile": DOCKERFILE.replace(LABEL, OLD_LABEL)}, None,
     [("Dockerfile", LABEL_WRONG)]),
    ("a Sanctum file given back its FSL header",
     {"apps/sanctum/lib/sanctum.ex": f"# {FSL}\n# {COPY}\n\ndefmodule Sanctum do\nend\n"}, None,
     [("apps/sanctum/lib/sanctum.ex", OUTSIDE_FSL)]),
    ("an Elixir file in the zone with both headers",
     {"apps/enterprise/both.ex": f"# {FSL}\n\n\n# {APACHE}\n"}, None,
     [("apps/enterprise/both.ex", ZONE_ONE)]),
    ("an Elixir file in the zone with no header",
     {"apps/enterprise/missing.ex": "defmodule Missing do\nend\n"}, None,
     [("apps/enterprise/missing.ex", ZONE_ONE)]),
    ("an FSL header on line four of CSS, after blank lines",
     {"apps/locus/line4.css": f"\n\n\n/* {FSL} */\n"}, None,
     [("apps/locus/line4.css", OUTSIDE_FSL)]),
    ("a Markdown block quotation of the FSL identifier is no header",
     {"quoted.md": f"> {FSL}\n"}, None, []),
    # The writer's first mutants.
    ("an FSL header in a Markdown file's HTML comment, outside the zone",
     {"apps/cyfr/test/support/README.md": f"<!-- {FSL} -->\n# Guests\n"}, None,
     [("apps/cyfr/test/support/README.md", OUTSIDE_FSL)]),
    ("a file in the zone with an Apache header beside a headerless one",
     {"apps/enterprise/lib/x.ex": f"# {FSL}\n# {APACHE}\n# {COPY}\n", "apps/enterprise/lib/y.ex": "x\n"}, None,
     [("apps/enterprise/lib/x.ex", ZONE_ONE), ("apps/enterprise/lib/y.ex", ZONE_ONE)]),
    # What the rule implies besides.
    ("a file of each checked type in the zone with the FSL header",
     {"apps/enterprise/a.go": f"// {FSL}\npackage a\n", "apps/enterprise/a.js": f"/* {FSL} */\n",
      "apps/enterprise/a.py": f"#!/usr/bin/env python3\n# {FSL}\n", "apps/enterprise/a.mjs": f"// {FSL}\n",
      "apps/enterprise/a.wit": f"// {FSL}\n", "apps/enterprise/a.exs": f"# {FSL}\n"}, None, []),
    ("an unchecked type in the zone with no header",
     {"apps/enterprise/README.md": "# Hosting\n"}, None, []),
    ("an unchecked type in the zone with the FSL header",
     {"apps/enterprise/run.sh": f"#!/bin/sh\n# {FSL}\n"}, None, []),
    ("an unchecked type in the zone with an Apache header",
     {"apps/enterprise/README.md": f"<!-- {APACHE} -->\n# Hosting\n"}, None,
     [("apps/enterprise/README.md", ZONE_OTHER)]),
    ("an Elixir file in the zone with the FSL header twice",
     {"apps/enterprise/twice.ex": f"# {FSL}\n# {FSL}\n"}, None,
     [("apps/enterprise/twice.ex", ZONE_ONE)]),
    ("a checked file outside the zone declaring Apache-2.0 OR MIT",
     {"apps/codex/b.go": f"// {APACHE} OR MIT\npackage a\n"}, None,
     [("apps/codex/b.go", OUTSIDE_APACHE)]),
    ("a checked file outside the zone with two Apache headers",
     {"apps/codex/b.go": f"// {APACHE}\n// {APACHE}\npackage a\n"}, None,
     [("apps/codex/b.go", OUTSIDE_APACHE)]),
    ("a checked file outside the zone with no header",
     {"apps/codex/b.go": "package a\n"}, None,
     [("apps/codex/b.go", OUTSIDE_APACHE)]),
    ("a checked file outside the zone whose Apache line follows code",
     {"lib/late.ex": f"defmodule Late do\nend\n# {APACHE}\n"}, None,
     [("lib/late.ex", OUTSIDE_APACHE)]),
    ("an FSL identifier in a comment after code is no header",
     {"scripts/x.sh": f"echo hi\n# {FSL}\n"}, None, []),
    ("an FSL identifier in an Elixir string outside the zone is no header",
     {"lib/s.ex": f'# {APACHE}\ndefmodule S do\n  @x "{FSL}"\nend\n'}, None, []),
    ("a shebang, then an FSL header, in an unchecked script outside the zone",
     {"scripts/x.sh": f"#!/bin/sh\n# {FSL}\n"}, None,
     [("scripts/x.sh", OUTSIDE_FSL)]),
    ("another FSL licence, FSL-1.1-MIT, outside the zone",
     {"scripts/x.py": "# SPDX-License-Identifier: FSL-1.1-MIT\n"}, None,
     [("scripts/x.py", OUTSIDE_FSL)]),
    ("an FSL header after a Go build constraint, outside the zone",
     {"apps/codex/c.go": f"//go:build linux\n\n// {FSL}\npackage c\n"}, None,
     [("apps/codex/c.go", OUTSIDE_FSL)]),
    ("an FSL header in an XML comment after the declaration, outside the zone",
     {"apps/codex/menu.xml": f'<?xml version="1.0"?>\n<!-- {FSL} -->\n<menu/>\n'}, None,
     [("apps/codex/menu.xml", OUTSIDE_FSL)]),
    ("an FSL header in a ;; comment of WebAssembly text, outside the zone",
     {"tests/wasm/a.wat": f";; {FSL}\n(module)\n"}, None,
     [("tests/wasm/a.wat", OUTSIDE_FSL)]),
    ("an Apache header with CRLF line ends",
     {"apps/codex/b.go": f"// {APACHE}\r\n// {COPY}\r\npackage a\r\n"}, None, []),
    ("the shipping stage inheriting its label from an earlier stage",
     {"Dockerfile": f"FROM debian AS base\n{LABEL}\n\nFROM base\nRUN true\n"}, None, []),
    ("an earlier stage's old label overridden in the shipping stage",
     {"Dockerfile": f"FROM debian AS base\n{OLD_LABEL}\n\nFROM base\n{LABEL}\n"}, None, []),
    ("an unshipped stage's old label, the shipping stage from another image",
     {"Dockerfile": f"FROM debian AS b\n{OLD_LABEL}\n\nFROM debian\n{LABEL}\n"}, None, []),
    ("the shipping stage inheriting the old label",
     {"Dockerfile": f"FROM debian AS base\n{OLD_LABEL}\n\nFROM base\nRUN true\n"}, None,
     [("Dockerfile", LABEL_WRONG)]),
    ("the label on the builder alone, none on the shipping stage",
     {"Dockerfile": f"FROM debian AS builder\n{LABEL}\n\nFROM debian\nRUN true\n"}, None,
     [("Dockerfile", LABEL_NONE)]),
    ("the old label among other pairs of a continued LABEL",
     {"Dockerfile": DOCKERFILE + 'LABEL a="b" \\\n    org.opencontainers.image.licenses="Apache-2.0 AND FSL-1.1-Apache-2.0"\n'}, None,
     [("Dockerfile", LABEL_WRONG)]),
    ("the right label among other pairs of a continued LABEL",
     {"Dockerfile": 'FROM debian\nLABEL a="b" \\\n    org.opencontainers.image.licenses="Apache-2.0"\n'}, None, []),
    ("the label taken from a build argument",
     {"Dockerfile": 'FROM debian\nARG LICENSES=Apache-2.0\nLABEL org.opencontainers.image.licenses="${LICENSES}"\n'}, None,
     [("Dockerfile", LABEL_WRONG)]),
    ("the locus image's label replaced by the old one",
     {"Dockerfile.locus": f"FROM debian\n{OLD_LABEL}\n"}, None,
     [("Dockerfile.locus", LABEL_WRONG)]),
    ("a third-party checked file with its own licence and no exception",
     {"apps/cyfr/assets/js/vendor.js": "// SPDX-License-Identifier: MIT\n"}, None,
     [("apps/cyfr/assets/js/vendor.js", OUTSIDE_APACHE)]),
    ("a third-party checked file named with its reason",
     {"apps/cyfr/assets/js/vendor.js": "// SPDX-License-Identifier: MIT\n"},
     {"apps/cyfr/assets/js/vendor.js": "vendored, MIT"}, []),
    ("an exception naming a file that carries CYFR's header",
     {}, {"apps/codex/a.go": "stale"},
     [("apps/codex/a.go", EXCEPTION_STALE)]),
    ("an exception naming a file that is gone",
     {}, {"apps/cyfr/assets/js/gone.js": "removed"},
     [("apps/cyfr/assets/js/gone.js", EXCEPTION_GONE)]),
    ("a checked pattern that matches nothing",
     {"wit/a.wit": None}, None,
     [(None, EMPTY)]),
    ("the locus release holding a third app",
     {"mix.exs": MIX.replace("          locus: :permanent\n", "          locus: :permanent,\n          arca: :permanent\n")}, None,
     [("mix.exs", ROSTER)]),
    ("the locus app depending on arca in the umbrella",
     {"apps/locus/mix.exs": BASE["apps/locus/mix.exs"] + "  {:arca, in_umbrella: true}\n"}, None,
     [("apps/locus/mix.exs", DEPS)]),
]

FAILED = []


def report(what, ok, said=""):
    print(("ok: " if ok else "FAIL: ") + what + ("" if ok else f"\n  {said}"))
    if not ok:
        FAILED.append(what)


def checkout(scratch, changes):
    root = tempfile.mkdtemp(dir=scratch)
    files = {**BASE, **changes}
    for path, text in files.items():
        if text is None:
            continue
        full = os.path.join(root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", newline="") as f:
            f.write(text)
    subprocess.run(["git", "init", "-q", root], check=True, env=GIT_ENV)
    subprocess.run(["git", "-C", root, "add", "-A"], check=True, env=GIT_ENV)
    return root


def reason(message):
    named = [r for r in REASONS if r in message]
    return named[0] if len(named) == 1 else f"unnamed: {message}"


def main():
    scratch = tempfile.mkdtemp(prefix="cyfr-license-boundary-test.")
    try:
        root = checkout(scratch, {})
        found = lb.check(root, third_party={})
        report("the small checkout passes", found == [], found)
        for name, changes, third_party, expected in CASES:
            root = checkout(scratch, changes)
            found = sorted((path or "", reason(message)) for path, message in lb.check(root, third_party=third_party or {}))
            want = sorted((path or "", r) for path, r in expected)
            outcome = "passes" if not expected else "refused: " + "; ".join(f"{p or '(tree)'}: {r}" for p, r in expected)
            report(f"{name}: {outcome}", found == want, f"found {found}")
        root = checkout(scratch, CASES[6][1])
        run = subprocess.run([sys.executable, "-I", SCRIPT, root], capture_output=True, text=True)
        report("the command exits 1 with an error line naming the file",
               run.returncode == 1 and f"::error file=apps/sanctum/lib/sanctum.ex::{OUTSIDE_FSL}" in run.stdout, run.stdout)
        run = subprocess.run([sys.executable, "-I", SCRIPT], capture_output=True, text=True, cwd=ROOT)
        report("the real checkout passes, its third-party list exact", run.returncode == 0 and run.stdout == "", run.stdout)
    finally:
        shutil.rmtree(scratch)
    print(f"{len(FAILED)} failed" if FAILED else "all passed")
    return 1 if FAILED else 0


if __name__ == "__main__":
    sys.exit(main())
