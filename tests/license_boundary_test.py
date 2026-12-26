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
from pathlib import Path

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
KEY = "org.opencontainers.image.licenses"
LABEL = f'LABEL {KEY}="Apache-2.0"'
OLD_LABEL = f'LABEL {KEY}="Apache-2.0 AND FSL-1.1-Apache-2.0"'

# The reasons, each a phrase only its rule's message holds.
REQUIRED = "a checked file must carry exactly one header"
OUTSIDE = "an FSL header outside the FSL zones"
INSIDE = "a header other than FSL-1.1-Apache-2.0 in an FSL zone"
NOT_CHECKED_STALE = "a NOT_CHECKED entry is no longer needed"
EXAMPLE_STALE = "an EXAMPLES entry is no longer needed"
LABEL_VALUE = f"sets {KEY} to other than"
LABEL_NONE = f"no line sets {KEY};"
LABEL_FROM = "after the last FROM line"
LABEL_FAIR = "the Fair Source image's stage"
LABEL_SELECTOR = "the release selector"
DEPENDS = "an Apache-2.0 file that depends on an FSL zone"
SHOWS_STALE = "a SHOWS entry is no longer needed"
SYMLINK_ZONE = "symlink leaves its licence zone"
REASONS = [REQUIRED, OUTSIDE, INSIDE, NOT_CHECKED_STALE, EXAMPLE_STALE, LABEL_VALUE, LABEL_NONE, LABEL_FROM,
           LABEL_FAIR, LABEL_SELECTOR, DEPENDS, SHOWS_STALE, SYMLINK_ZONE]

# A checkout with checked files in both zones and outside them, shipping
# Dockerfiles with their labels, and a prose mention.
BASE = {
    "apps/sanctum/lib/sanctum.ex": f"# {APACHE}\n# {COPY}\n\ndefmodule Sanctum do\nend\n",
    "apps/codex/a.go": f"// {APACHE}\n// {COPY}\n\npackage a\n",
    "tests/link-proof/main.go": f"// {APACHE}\n// {COPY}\n\npackage main\n",
    "tests/locus-backends-image/a.py": f"#!/usr/bin/env python3\n# {APACHE}\n",
    "tests/browser/a.mjs": f"// {APACHE}\n",
    "wit/a.wit": f"// {APACHE}\npackage cyfr:a;\n",
    "apps/cyfr/assets/js/hooks/a.js": f"/* {APACHE} */\nexport default {{}};\n",
    "apps/locus/a.css": f"/*\n * {APACHE}\n */\n",
    "crates/x/src/model.rs": f"// {APACHE}\nfn model() {{}}\n",
    "web/prism/app.ts": f"// {APACHE}\nexport {{}};\n",
    "README.md": f"# CYFR\n\nA header reads `{FSL}` in the zone.\n",
    "apps/enterprise/lib/enterprise.ex": f"# {FSL}\n# {COPY}\n\ndefmodule Enterprise do\nend\n",
    "enterprise/cmd/cyfr-hostd/main.go": f"// {FSL}\n// {COPY}\n\npackage main\n",
    "enterprise/go.mod": f"// {FSL}\n// {COPY}\n\nmodule example.com/enterprise\n",
    "Dockerfile": f"FROM hexpm/elixir AS builder\nRUN true\n\nFROM debian AS runner\nLABEL org.opencontainers.image.source=\"s\"\n{LABEL}\n",
    "Dockerfile.locus": f"FROM debian\n{LABEL}\n",
    "Dockerfile.cyfrd": f"FROM debian\n{LABEL}\n",
}
DOCKERFILE = BASE["Dockerfile"]
# The app image's Dockerfile as it ships: its release's build stage and its
# last stage chosen by CYFR_RELEASE, the hosting application's image
# labelled with both licences.
SELECTOR_ARG = "ARG CYFR_RELEASE=cyfr\n"
SELECTOR_FINALS = (f"FROM runner AS final-cyfr\n{LABEL}\n\n"
                   f"FROM runner AS final-cyfr_enterprise\n{OLD_LABEL}\n\n")
SELECTOR_LAST = "FROM final-${CYFR_RELEASE}\n"
SELECTED = (SELECTOR_ARG + "FROM scratch AS enterprise\nFROM hexpm/elixir AS builder\nRUN true\n\n"
            "FROM builder AS builder-cyfr\nRUN true\n\n"
            "FROM builder AS builder-cyfr_enterprise\nCOPY --from=enterprise / apps/enterprise/\nRUN true\n\n"
            "FROM builder-${CYFR_RELEASE} AS release\n\n"
            "FROM debian AS runner\nLABEL org.opencontainers.image.source=\"s\"\n\n"
            + SELECTOR_FINALS + SELECTOR_LAST)
# The hosting daemon's module, by the one name it can be asked for by.
MODULE = "github.com/cyfrworks/cyfr/enterprise"


def depends(case, path, text, more=()):
    """A file outside the zones that reaches into one: refused for that alone."""
    header = {
        ".go": f"// {APACHE}\n", ".mjs": f"// {APACHE}\n", ".js": f"// {APACHE}\n",
        ".rs": f"// {APACHE}\n", ".ts": f"// {APACHE}\n",
        ".ex": f"# {APACHE}\n", ".exs": f"# {APACHE}\n",
    }
    text = header.get(os.path.splitext(path)[1], "") + text
    return (case, {path: text, **dict(more)}, {}, {}, [(path, DEPENDS)])


def apart(case, path, text, more=()):
    """One that only looks as if it did."""
    return (*depends(case, path, text, more)[:4], [])


CRATE = [("crates/x/Cargo.toml", '[package]\nname = "x"\n')]
VENDOR = {"apps/cyfr/assets/vendor/lib.js": "// SPDX-License-Identifier: MIT\n"}

# Each case gives its file changes, NOT_CHECKED and EXAMPLES, and expected
# (path, reason) refusals. A change may be text, a symlink target as a Path,
# or None to remove a file.
CASES = [
    # The confirmation's probes (#715).
    ("a HEEx header outside the zone",
     {"apps/cyfr/layout.html.heex": f"<%!-- {FSL} --%>\n<div />\n"}, {}, {},
     [("apps/cyfr/layout.html.heex", OUTSIDE)]),
    ("a comment quoting a header in prose is no header",
     {"apps/locus/example.css": f'/* Example: "{FSL}" */\n'}, {}, {}, []),
    ("link-proof's main.go without its header",
     {"tests/link-proof/main.go": "package main\nfunc main() {}\n"}, {}, {},
     [("tests/link-proof/main.go", REQUIRED)]),
    ("an Apache Rust file without its SPDX header",
     {"crates/x/src/model.rs": "fn model() {}\n"}, {}, {},
     [("crates/x/src/model.rs", REQUIRED)]),
    ("an Apache TypeScript file without its SPDX header",
     {"web/prism/app.ts": "export {};\n"}, {}, {},
     [("web/prism/app.ts", REQUIRED)]),
    ("a Go file in the zone whose only SPDX text is in a sentence",
     {"apps/enterprise/example.go": f"// Example of a license line: {FSL}\npackage enterprise\n"}, {}, {},
     [("apps/enterprise/example.go", REQUIRED)]),
    ("a header after package, within line five",
     {"apps/enterprise/late.go": f"/*\n * banner\n */\npackage enterprise\n// {FSL}\n"}, {}, {},
     [("apps/enterprise/late.go", REQUIRED)]),
    ("a header after package, below line five",
     {"apps/enterprise/late.go": f"package enterprise\n\n\n\n\n// {FSL}\n"}, {}, {},
     [("apps/enterprise/late.go", REQUIRED)]),
    ("an unlabelled last stage after a tab",
     {"Dockerfile": f"FROM scratch AS labelled\n{LABEL}\nFROM\tscratch\n"}, {}, {},
     [("Dockerfile", LABEL_FROM)]),
    ("a FROM line inside a heredoc after the label",
     {"Dockerfile": f"FROM scratch AS labelled\n{LABEL}\nFROM scratch\nCOPY <<EOF /example\nFROM labelled\nEOF\n"}, {}, {},
     [("Dockerfile", LABEL_FROM)]),
    # The first review's probes (#651).
    ("an FSL header indented in a block comment, line four",
     {"apps/locus/review.css": f"/*\n *\n *\n         * {FSL}\n */\n"}, {}, {},
     [("apps/locus/review.css", OUTSIDE)]),
    ("a Go file in the zone with no header",
     {"apps/enterprise/review.go": "package enterprise\n"}, {}, {},
     [("apps/enterprise/review.go", REQUIRED)]),
    ("an Elixir file in the zone whose only SPDX text is a quoted @example",
     {"apps/enterprise/review.ex": f'defmodule Review do\n  @example "{FSL}"\nend\n'}, {}, {},
     [("apps/enterprise/review.ex", REQUIRED)]),
    ("a shell file in the zone declaring Apache-2.0 OR MIT",
     {"apps/enterprise/review.sh": f"# {APACHE} OR MIT\n"}, {}, {},
     [("apps/enterprise/review.sh", INSIDE)]),
    ("the old label appended after the right one",
     {"Dockerfile": DOCKERFILE + "\n" + OLD_LABEL + "\n"}, {}, {},
     [("Dockerfile", LABEL_VALUE)]),
    ("the label replaced by the old one",
     {"Dockerfile": DOCKERFILE.replace(LABEL, OLD_LABEL)}, {}, {},
     [("Dockerfile", LABEL_VALUE)]),
    ("a Sanctum file given back its FSL header",
     {"apps/sanctum/lib/sanctum.ex": f"# {FSL}\n# {COPY}\n\ndefmodule Sanctum do\nend\n"}, {}, {},
     [("apps/sanctum/lib/sanctum.ex", REQUIRED), ("apps/sanctum/lib/sanctum.ex", OUTSIDE)]),
    ("an Elixir file in the zone with both headers",
     {"apps/enterprise/both.ex": f"# {FSL}\n\n\n# {APACHE}\n"}, {}, {},
     [("apps/enterprise/both.ex", REQUIRED), ("apps/enterprise/both.ex", INSIDE)]),
    ("an Elixir file in the zone with no header",
     {"apps/enterprise/missing.ex": "defmodule Missing do\nend\n"}, {}, {},
     [("apps/enterprise/missing.ex", REQUIRED)]),
    ("an FSL header on line four of CSS, after blank lines",
     {"apps/locus/line4.css": f"\n\n\n/* {FSL} */\n"}, {}, {},
     [("apps/locus/line4.css", OUTSIDE)]),
    ("a Markdown block quotation of the FSL identifier is no header",
     {"quoted.md": f"> {FSL}\n"}, {}, {}, []),
    # The hosting daemon's module, a zone of its own beside apps/enterprise/:
    # each rule there, and what only looks like it.
    ("an Apache header on a Go file of the daemon's",
     {"enterprise/internal/a.go": f"// {APACHE}\n// {COPY}\n\npackage a\n"}, {}, {},
     [("enterprise/internal/a.go", REQUIRED), ("enterprise/internal/a.go", INSIDE)]),
    ("a Go file of the daemon's with no header",
     {"enterprise/bench/a_test.go": "package bench\n"}, {}, {},
     [("enterprise/bench/a_test.go", REQUIRED)]),
    ("a Go file of the daemon's with both headers",
     {"enterprise/a.go": f"// {FSL}\n// {APACHE}\n\npackage a\n"}, {}, {},
     [("enterprise/a.go", REQUIRED), ("enterprise/a.go", INSIDE)]),
    ("an Apache header on an unchecked type of the daemon's",
     {"enterprise/go.mod": f"// {APACHE}\n\nmodule example.com/enterprise\n"}, {}, {},
     [("enterprise/go.mod", INSIDE)]),
    ("a file of each checked type of the daemon's with the FSL header",
     {"enterprise/a.go": f"// {FSL}\npackage a\n", "enterprise/a.js": f"/* {FSL} */\n",
      "enterprise/a.py": f"#!/usr/bin/env python3\n# {FSL}\n", "enterprise/a.mjs": f"// {FSL}\n",
      "enterprise/a.wit": f"// {FSL}\n", "enterprise/a.exs": f"# {FSL}\n", "enterprise/a.ex": f"# {FSL}\n",
      "enterprise/a.rs": f"// {FSL}\n", "enterprise/a.ts": f"// {FSL}\n"},
     {}, {}, []),
    ("a NOT_CHECKED path in the daemon's zone excuses nothing",
     {"enterprise/a.go": "package a\n"}, {"enterprise/": "no reason"}, {},
     [("enterprise/a.go", REQUIRED), ("enterprise/", NOT_CHECKED_STALE)]),
    ("FSL headers in folders that only look like a zone",
     {"scripts/enterprise/a.sh": f"# {FSL}\n", "enterprises/a.sh": f"# {FSL}\n", "apps/enterprise.sh": f"# {FSL}\n",
      "crates/enterprise/a.rs": f"// {FSL}\n"}, {}, {},
     [("scripts/enterprise/a.sh", OUTSIDE), ("enterprises/a.sh", OUTSIDE), ("apps/enterprise.sh", OUTSIDE),
      ("crates/enterprise/a.rs", REQUIRED), ("crates/enterprise/a.rs", OUTSIDE)]),
    ("the daemon's own file moved to an Apache folder, header and all",
     {"apps/codex/moved.go": f"// {FSL}\n// {COPY}\n\npackage moved\n"}, {}, {},
     [("apps/codex/moved.go", REQUIRED), ("apps/codex/moved.go", OUTSIDE)]),
    ("an Apache symlink to a file of the hosting daemon",
     {"crates/x/hostd.rs": Path("../../enterprise/hostd.rs"),
      "enterprise/hostd.rs": f"// {FSL}\nfn main() {{}}\n"}, {}, {},
     [("crates/x/hostd.rs", SYMLINK_ZONE)]),
    ("Apache symlinks to directories holding FSL zones",
     {"crates/x/apps": Path("../../apps"), "crates/x/checkout": Path("../..")}, {}, {},
     [("crates/x/apps", SYMLINK_ZONE), ("crates/x/checkout", SYMLINK_ZONE)]),
    ("a tracked symlink named data that leads to the hosting daemon",
     {"crates/x/data": Path("../../enterprise")}, {}, {},
     [("crates/x/data", SYMLINK_ZONE)]),
    ("an Apache symlink to the checkout's parent",
     {"crates/x/parent": Path("../../..")}, {}, {},
     [("crates/x/parent", SYMLINK_ZONE)]),
    # Nothing Apache-2.0 depends on a zone, by whatever its language has for
    # that; each is planted once.
    depends("a Go file that imports the daemon", "apps/codex/b.go", f'package a\n\nimport "{MODULE}/internal/homes"\n'),
    depends("a Go file that imports it by another name, among others", "apps/codex/b.go",
            f'package a\n\nimport (\n\t"fmt"\n\n\thosted "{MODULE}"\n)\n'),
    depends("a Go file that imports it in backquotes", "apps/locus/b.go", f"package a\n\nimport `{MODULE}/internal/store`\n"),
    depends("a Go module that requires the daemon's", "apps/codex/go.mod", f"module m\n\ngo 1.27\n\nrequire {MODULE} v0.0.0\n"),
    depends("one that requires it among others, as if by another", "apps/codex/go.mod",
            f"module m\n\nrequire (\n\tgolang.org/x/sys v0.51.0\n\t{MODULE} v0.0.0 // indirect\n)\n"),
    depends("one that has it in the place of another module", "apps/codex/go.mod", "module m\n\nreplace example.com/a => ../../enterprise\n"),
    depends("a Go workspace with it", "apps/go.work", "go 1.27\n\nuse (\n\t./codex\n\t../enterprise\n)\n"),
    depends("a crate that depends on a path in the zone", "crates/x/Cargo.toml",
            '[package]\nname = "x"\n\n[dependencies]\nhostd = { path = "../../enterprise/crate" }\n'),
    depends("a crate that has a file of the zone's for a module", "crates/x/src/lib.rs",
            '#[path = "../../../enterprise/a.rs"]\nmod a;\n', CRATE),
    depends("a crate that includes one from where its manifest is", "crates/x/tests/unit/a.rs",
            'const A: &str = include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../../enterprise/a.sql"));\n', CRATE),
    depends("a package that depends on a folder of the zone's", "web/prism/package.json",
            '{"dependencies": {"hosted": "file:../../enterprise/web"}}\n'),
    depends("a TypeScript file that imports from the zone", "web/prism/a.ts", "import { a } from '../../enterprise/web/a';\n"),
    depends("a script that imports from it as it runs", "web/prism/a.mjs", "const a = await import(`../../enterprise/web/a.mjs`);\n"),
    depends("one that requires it", "apps/cyfr/assets/js/a.js", 'const a = require("../../../enterprise/a.js");\n'),
    depends("a TypeScript project with a path into it", "web/prism/tsconfig.json",
            '{"compilerOptions": {"paths": {"@hosted/*": ["../../enterprise/web/*"]}}}\n'),
    depends("an application that declares the hosting application", "apps/arca/mix.exs", "defp deps, do: [{:enterprise, in_umbrella: true}]\n"),
    depends("one that has it by its path", "apps/arca/mix.exs", 'defp deps, do: [{:hosting, path: "../enterprise"}]\n'),
    depends("a module that takes in one of the hosting application's", "apps/arca/lib/a.ex",
            "defmodule Arca.A do\n  alias Enterprise.Hosting.Index\nend\n"),
    depends("a contract that refers to a file of the daemon's", "contracts/catalog/a.yaml", '$ref: "../../enterprise/a.yaml#/x"\n'),
    # And with what else a line or a file may have around it.
    depends("a Go file whose imports have a comment with a parenthesis before it", "apps/codex/b.go",
            f'package a\n\nimport (\n\t"fmt" // for (some) reason\n\n\t// Beside (the) others.\n\t"{MODULE}/internal/homes"\n)\n'),
    depends("a Go file that imports it after a block comment, on a line and in a group", "apps/codex/b.go",
            f'/* a (long)\n   story */ package a\n\n/* why */ import /* what */ "{MODULE}/internal/homes"\n'),
    depends("one in a group, after a block comment", "apps/codex/b.go",
            f'package a\n\nimport (\n\t/* why (not) */ h "{MODULE}/internal/homes"\n)\n'),
    depends("one on the line of its package", "apps/codex/b.go", f'package a; import "fmt"; import "{MODULE}"\n'),
    depends("one after a string that looks like a comment", "apps/codex/b.go",
            f'package a\n\nimport "C//"\n\nimport "{MODULE}"\n\nconst a = "/*"\n'),
    depends("a contract that refers to it without quotes", "contracts/catalog/a.yaml", "a:\n  $ref: ../../enterprise/a.yaml#/x\n"),
    depends("one that does in a list on one line", "contracts/catalog/a.yml", "allOf: [{$ref: ../../enterprise/a.yaml}, {$ref: ./b.yaml}]\n"),
    depends("a stylesheet with an address without quotes", "web/prism/a.css", ".a { background: url(../../enterprise/web/a.svg) }\n"),
    depends("a stylesheet that takes in another", "web/prism/a.css", "@import url( '../../enterprise/web/a.css' );\n"),
    depends("a quoted path after a quote that is none", "web/prism/a.ts", "// It isn't ours.\nlet a = 1 /* isn't */, b = require('../../enterprise/a');\n"),
    depends("a path after other text in one string", "web/prism/package.json",
            '{"scripts": {"build": "tsc && cp -r ../../enterprise/web/dist ./dist"}}\n'),
    depends("a path that steps back on its way", "web/prism/a.ts", "import a from './lib/../../../enterprise/a';\n"),
    depends("a path whose slashes are escaped", "web/prism/package.json", '{"dependencies": {"a": "file:..\\/..\\/enterprise\\/web"}}\n'),
    # What is not that.
    apart("a Go file that says the module's name in a comment, a string and beside its imports", "apps/codex/b.go",
          f'package a\n\nimport (\n\t"fmt" // not "{MODULE}"\n\t/* "{MODULE}" */\n)\n\n// import "{MODULE}"\nconst a = "{MODULE}"\n\nconst b = `\nimport "{MODULE}"\n`\n'),
    apart("modules whose names begin with the daemon's", "apps/codex/go.mod",
          f"module m // beside {MODULE}\n\nrequire {MODULE}-tools v0.0.0\n\nrequire example.com/enterprise v0.0.0\n"),
    apart("a folder of a crate's own that is called enterprise", "crates/x/src/lib.rs",
          '#[path = "enterprise/a.rs"]\nmod a;\n#[path = "../enterprise/b.rs"]\nmod b;\n', CRATE),
    apart("a package of its own that is", "web/prism/a.ts", "import { a } from './enterprise/a';\nimport b from '../enterprise/b';\n"),
    apart("addresses and ranges that have both words", "web/prism/a.ts",
          "// https://example.com/a/../enterprise/b, enterprise.. and ../enterprises/a\nconst a = 'see /enterprise/a';\n"),
    apart("an application that knows the word", "apps/arca/lib/a.ex",
          'defmodule Arca.A do\n  # alias Enterprise.Hosting\n  def zone, do: %{app: :enterprise, root: "Enterprise"}\nend\n'),
    ("the umbrella, which releases it, and the zones themselves",
     {"mix.exs": f'# {APACHE}\n[apps: [:arca, :enterprise]]\n',
      "apps/enterprise/mix.exs": f'# {FSL}\n[app: :enterprise, deps: [{{:sanctum, in_umbrella: true}}]]\n',
      "enterprise/a.go": f'// {FSL}\npackage a\n\nimport "{MODULE}/internal/homes"\n'}, {}, {}, []),
    # What the rule implies besides.
    ("an FSL header in a Markdown file's HTML comment, outside the zone",
     {"docs.md": f"<!-- {FSL} -->\n# Guests\n"}, {}, {},
     [("docs.md", OUTSIDE)]),
    ("an FSL header anywhere in a file outside the zone, after code",
     {"scripts/x.sh": f"echo hi\n# {FSL}\n"}, {}, {},
     [("scripts/x.sh", OUTSIDE)]),
    ("an FSL identifier in an Elixir string outside the zone is no header",
     {"lib/s.ex": f'# {APACHE}\ndefmodule S do\n  @x "{FSL}"\nend\n'}, {}, {}, []),
    ("another FSL licence, FSL-1.1-MIT, outside the zone",
     {"scripts/x.sh": "# SPDX-License-Identifier: FSL-1.1-MIT\n"}, {}, {},
     [("scripts/x.sh", OUTSIDE)]),
    ("an FSL header after a Go build constraint, outside the zone",
     {"apps/codex/c.go": f"//go:build linux\n\n// {FSL}\npackage c\n"}, {}, {},
     [("apps/codex/c.go", REQUIRED), ("apps/codex/c.go", OUTSIDE)]),
    ("an FSL header in an XML comment after the declaration",
     {"menu.xml": f'<?xml version="1.0"?>\n<!-- {FSL} -->\n<menu/>\n'}, {}, {},
     [("menu.xml", OUTSIDE)]),
    ("an FSL header in a ;; comment of WebAssembly text",
     {"tests/wasm/a.wat": f";; {FSL}\n(module)\n"}, {}, {},
     [("tests/wasm/a.wat", OUTSIDE)]),
    ("a file of each checked type in the zone with the FSL header",
     {"apps/enterprise/a.go": f"// {FSL}\npackage a\n", "apps/enterprise/a.js": f"/* {FSL} */\n",
      "apps/enterprise/a.py": f"#!/usr/bin/env python3\n# {FSL}\n", "apps/enterprise/a.mjs": f"// {FSL}\n",
      "apps/enterprise/a.wit": f"// {FSL}\n", "apps/enterprise/a.exs": f"# {FSL}\n"}, {}, {}, []),
    ("an unchecked type in the zone with no header, and one with the FSL header",
     {"apps/enterprise/README.md": "# Hosting\n", "apps/enterprise/run.sh": f"#!/bin/sh\n# {FSL}\n"}, {}, {}, []),
    ("an unchecked type in the zone with an Apache header",
     {"apps/enterprise/README.md": f"<!-- {APACHE} -->\n# Hosting\n"}, {}, {},
     [("apps/enterprise/README.md", INSIDE)]),
    ("an Elixir file in the zone with the FSL header twice",
     {"apps/enterprise/twice.ex": f"# {FSL}\n# {FSL}\n"}, {}, {},
     [("apps/enterprise/twice.ex", REQUIRED)]),
    ("a checked file outside the zone declaring Apache-2.0 OR MIT",
     {"apps/codex/b.go": f"// {APACHE} OR MIT\npackage a\n"}, {}, {},
     [("apps/codex/b.go", REQUIRED)]),
    ("a checked file outside the zone with two Apache headers",
     {"apps/codex/b.go": f"// {APACHE}\n// {APACHE}\npackage a\n"}, {}, {},
     [("apps/codex/b.go", REQUIRED)]),
    ("a checked file outside the zone whose header follows code",
     {"lib/late.ex": f"defmodule Late do\nend\n# {APACHE}\n"}, {}, {},
     [("lib/late.ex", REQUIRED)]),
    ("a header on line six, after five comment lines, is missing",
     {"lib/banner.ex": "#\n" * 5 + f"# {APACHE}\n"}, {}, {},
     [("lib/banner.ex", REQUIRED)]),
    ("a header after a 400-line banner is missing",
     {"apps/enterprise/long.ex": "# license-free banner\n" * 400 + f"# {FSL}\ndefmodule M do\nend\n"}, {}, {},
     [("apps/enterprise/long.ex", REQUIRED)]),
    ("a bare whole-line header with no opener, outside the zone and in it",
     {"apps/codex/b.go": f"{APACHE}\npackage a\n", "apps/enterprise/bare.ex": f"{FSL}\ndefmodule Bare do\nend\n"}, {}, {}, []),
    ("an Apache header with CRLF line ends",
     {"apps/codex/b.go": f"// {APACHE}\r\n// {COPY}\r\npackage a\r\n"}, {}, {}, []),
    ("a label inherited from an earlier stage does not count",
     {"Dockerfile": f"FROM debian AS base\n{LABEL}\n\nFROM base\nRUN true\n"}, {}, {},
     [("Dockerfile", LABEL_FROM)]),
    ("an earlier stage's old label, the right one on the last",
     {"Dockerfile": f"FROM debian AS b\n{OLD_LABEL}\n\nFROM debian\n{LABEL}\n"}, {}, {},
     [("Dockerfile", LABEL_VALUE)]),
    ("no licence label at all",
     {"Dockerfile": "FROM debian\nRUN true\n"}, {}, {},
     [("Dockerfile", LABEL_NONE)]),
    ("the old label among other pairs of a continued LABEL",
     {"Dockerfile": DOCKERFILE + f'LABEL a="b" \\\n    {KEY}="Apache-2.0 AND FSL-1.1-Apache-2.0"\n'}, {}, {},
     [("Dockerfile", LABEL_VALUE)]),
    ("the right label among other pairs of a continued LABEL",
     {"Dockerfile": f'FROM debian\nLABEL a="b" \\\n    {KEY}="Apache-2.0"\n'}, {}, {}, []),
    ("the label in LABEL's space-separated form",
     {"Dockerfile": f"FROM debian\nLABEL {KEY} Apache-2.0\n"}, {}, {}, []),
    ("the label taken from a build argument",
     {"Dockerfile": f'FROM debian\nARG LICENSES=Apache-2.0\nLABEL {KEY}="${{LICENSES}}"\n'}, {}, {},
     [("Dockerfile", LABEL_VALUE)]),
    ("a comment naming the label key before the right LABEL",
     {"Dockerfile": f"FROM debian\n# {KEY} is set below\n{LABEL}\n"}, {}, {}, []),
    ("the right LABEL followed by a comment naming the key",
     {"Dockerfile": f"FROM debian\n{LABEL}\n  # {KEY}: see above\n"}, {}, {}, []),
    ("FROM scratch and only a comment setting the label",
     {"Dockerfile": f"FROM scratch\n# {LABEL}\n"}, {}, {},
     [("Dockerfile", LABEL_NONE)]),
    ("a longer key ending in the label key does not set it",
     {"Dockerfile": f'FROM debian\nLABEL example.{KEY}="Apache-2.0"\n'}, {}, {},
     [("Dockerfile", LABEL_NONE)]),
    ("a lower-case from line after the label",
     {"Dockerfile": f"FROM debian AS a\n{LABEL}\nfrom a\n"}, {}, {},
     [("Dockerfile", LABEL_FROM)]),
    ("the locus image's label replaced by the old one",
     {"Dockerfile.locus": f"FROM debian\n{OLD_LABEL}\n"}, {}, {},
     [("Dockerfile.locus", LABEL_VALUE)]),
    ("the CYFR daemon's image without a licence label",
     {"Dockerfile.cyfrd": "FROM debian\nRUN true\n"}, {}, {},
     [("Dockerfile.cyfrd", LABEL_NONE)]),
    ("the CYFR daemon's image with the wrong licence label",
     {"Dockerfile.cyfrd": f"FROM debian\n{OLD_LABEL}\n"}, {}, {},
     [("Dockerfile.cyfrd", LABEL_VALUE)]),
    ("the CYFR daemon's licence set only in ENV",
     {"Dockerfile.cyfrd": f'FROM debian\nENV {KEY}="Apache-2.0"\n'}, {}, {},
     [("Dockerfile.cyfrd", LABEL_NONE)]),
    ("the CYFR daemon's licence in the text of another label",
     {"Dockerfile.cyfrd": f"FROM debian\nLABEL example='example {KEY}=Apache-2.0'\n"}, {}, {},
     [("Dockerfile.cyfrd", LABEL_NONE)]),
    ("the CYFR daemon's licence label in a Docker heredoc",
     {"Dockerfile.cyfrd": f"FROM debian\nCOPY <<'EOF' /example\n{LABEL}\nEOF\n"}, {}, {},
     [("Dockerfile.cyfrd", LABEL_NONE)]),
    # The image that carries the hosting application: its own stage, chosen
    # by the release selector, says both licences, and nothing else may.
    ("the app image's last stage chosen by CYFR_RELEASE, each choice labelled",
     {"Dockerfile": SELECTED}, {}, {}, []),
    ("the hosting application's stage labelled Apache-2.0 alone",
     {"Dockerfile": SELECTED.replace(OLD_LABEL, LABEL)}, {}, {},
     [("Dockerfile", LABEL_FAIR)]),
    ("the hosting application's stage labelled from a build argument",
     {"Dockerfile": SELECTED.replace(OLD_LABEL, f'LABEL {KEY}="${{LICENSES}}"')}, {}, {},
     [("Dockerfile", LABEL_FAIR)]),
    ("the ordinary image's stage labelled with both licences",
     {"Dockerfile": SELECTED.replace(f"final-cyfr\n{LABEL}", f"final-cyfr\n{OLD_LABEL}")}, {}, {},
     [("Dockerfile", LABEL_VALUE)]),
    ("both licences on a stage the selector does not choose",
     {"Dockerfile": SELECTED.replace('source=\"s\"\n', f'source=\"s\"\n{OLD_LABEL}\n')}, {}, {},
     [("Dockerfile", LABEL_VALUE)]),
    ("a label after the release selector",
     {"Dockerfile": SELECTED + LABEL + "\n"}, {}, {},
     [("Dockerfile", LABEL_SELECTOR)]),
    ("a third final stage the selector could choose",
     {"Dockerfile": SELECTED.replace(SELECTOR_LAST, f"FROM runner AS final-other\n{LABEL}\n\n" + SELECTOR_LAST)}, {}, {},
     [("Dockerfile", LABEL_SELECTOR)]),
    ("the hosting application's stage missing",
     {"Dockerfile": SELECTED.replace(f"FROM runner AS final-cyfr_enterprise\n{OLD_LABEL}\n\n", "")}, {}, {},
     [("Dockerfile", LABEL_SELECTOR)]),
    ("the ordinary image's stage unlabelled",
     {"Dockerfile": SELECTED.replace(f"final-cyfr\n{LABEL}", "final-cyfr\nRUN true")}, {}, {},
     [("Dockerfile", LABEL_SELECTOR)]),
    ("the selector defaulting to the hosting application's image",
     {"Dockerfile": SELECTED.replace(SELECTOR_ARG, "ARG CYFR_RELEASE=cyfr_enterprise\n")}, {}, {},
     [("Dockerfile", LABEL_SELECTOR)]),
    ("a second default for CYFR_RELEASE before the first FROM",
     {"Dockerfile": SELECTED.replace(SELECTOR_ARG, SELECTOR_ARG + "ARG CYFR_RELEASE=cyfr_enterprise\n")}, {}, {},
     [("Dockerfile", LABEL_SELECTOR)]),
    ("a stage giving CYFR_RELEASE a default of its own",
     {"Dockerfile": SELECTED.replace("AS builder\nRUN true\n", "AS builder\nARG CYFR_RELEASE=cyfr_enterprise\nRUN true\n")}, {}, {},
     [("Dockerfile", LABEL_SELECTOR)]),
    ("a second default on an ARG's continuation line",
     {"Dockerfile": SELECTED.replace(SELECTOR_ARG, SELECTOR_ARG + "ARG BUILD_NOTE=x \\\n    CYFR_RELEASE=cyfr_enterprise\n")}, {}, {},
     [("Dockerfile", LABEL_SELECTOR)]),
    ("the stages reading CYFR_RELEASE by a bare ARG",
     {"Dockerfile": SELECTED.replace("AS builder\nRUN true\n", "AS builder\nARG CYFR_RELEASE\nRUN true\n")
                    .replace('source=\"s\"\n', 'source=\"s\"\nARG CYFR_RELEASE\n')}, {}, {}, []),
    ("the hosting application's stage last, chosen by no selector",
     {"Dockerfile": SELECTED.replace(SELECTOR_LAST, "")}, {}, {},
     [("Dockerfile", LABEL_VALUE)]),
    ("the selector's shape in the Locus image's Dockerfile",
     {"Dockerfile.locus": SELECTED}, {}, {},
     [("Dockerfile.locus", LABEL_VALUE), ("Dockerfile.locus", LABEL_FROM)]),
    ("a third party's checked file with its own licence, not excluded",
     VENDOR, {}, {},
     [("apps/cyfr/assets/vendor/lib.js", REQUIRED)]),
    ("a third party's checked file under a NOT_CHECKED path",
     VENDOR, {"apps/cyfr/assets/vendor/": "third parties"}, {}, []),
    ("a NOT_CHECKED path whose files all carry their header",
     {}, {"apps/codex/": "stale"}, {},
     [("apps/codex/", NOT_CHECKED_STALE)]),
    ("a NOT_CHECKED path that holds nothing",
     {}, {"apps/gone/": "removed"}, {},
     [("apps/gone/", NOT_CHECKED_STALE)]),
    ("a document showing an FSL header line, not named",
     {"GUIDE.md": f"# Guide\n\nA new file opens with:\n\n# {FSL}\n"}, {}, {},
     [("GUIDE.md", OUTSIDE)]),
    ("a document showing an FSL header line, named in EXAMPLES",
     {"GUIDE.md": f"# Guide\n\nA new file opens with:\n\n# {FSL}\n"}, {}, {"GUIDE.md": "shows the zone's header"}, []),
    ("an EXAMPLES entry whose file shows no forbidden header",
     {}, {}, {"README.md": "stale"},
     [("README.md", EXAMPLE_STALE)]),
]

# A file that has a path into a zone to show, and what else it may have. As
# above, but for SHOWS: (case, changes, SHOWS, the refusals expected).
SHOWING = "crates/x/src/lib.rs"
SHOWN = f'// {APACHE}\nconst CASE: &str = "../../../enterprise/a.rs";\n'
SHOW_CASES = [
    ("a path into the zone that is named in SHOWS", {SHOWING: SHOWN}, {(SHOWING, "../../../enterprise/a.rs"): "a case"}, []),
    ("the same path in another file", {SHOWING: SHOWN, "crates/y/src/lib.rs": SHOWN}, {(SHOWING, "../../../enterprise/a.rs"): "a case"},
     [("crates/y/src/lib.rs", DEPENDS)]),
    ("another path in the file that is named", {SHOWING: SHOWN + 'include!("../../../enterprise/b.rs");\n'},
     {(SHOWING, "../../../enterprise/a.rs"): "a case"}, [(SHOWING, DEPENDS)]),
    ("a SHOWS entry whose file no longer shows it", {SHOWING: f'// {APACHE}\nconst CASE: &str = "";\n'},
     {(SHOWING, "../../../enterprise/a.rs"): "a case"}, [(SHOWING, SHOWS_STALE)]),
    ("a SHOWS entry whose file is gone", {}, {("crates/gone.rs", "../../enterprise/a.rs"): "a case"}, [("crates/gone.rs", SHOWS_STALE)]),
]

FAILED = []


def report(what, ok, said=""):
    print(("ok: " if ok else "FAIL: ") + what + ("" if ok else f"\n  {said}"))
    if not ok:
        FAILED.append(what)


def checkout(scratch, changes):
    root = tempfile.mkdtemp(dir=scratch)
    for path, fixture in {**BASE, **changes}.items():
        if fixture is None:
            continue
        full = os.path.join(root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        if isinstance(fixture, Path):
            os.symlink(fixture, full)
        else:
            with open(full, "w", newline="") as f:
                f.write(fixture)
    subprocess.run(["git", "init", "-q", root], check=True, env=GIT_ENV)
    subprocess.run(["git", "-C", root, "add", "-A"], check=True, env=GIT_ENV)
    return root


def reason(message):
    named = [r for r in REASONS if r in message]
    return named[0] if len(named) == 1 else f"unnamed: {message}"


def main():
    scratch = tempfile.mkdtemp(prefix="cyfr-license-boundary-test.")
    try:
        found = lb.check(checkout(scratch, {}), not_checked={}, examples={}, shows={})
        report("the small checkout passes", found == [], found)
        cases = [(*case[:4], {}, case[4]) for case in CASES]
        cases += [(name, changes, {}, {}, shows, expected) for name, changes, shows, expected in SHOW_CASES]
        for name, changes, not_checked, examples, shows, expected in cases:
            root = checkout(scratch, changes)
            found = sorted((path, reason(message)) for path, message in lb.check(root, not_checked=not_checked, examples=examples, shows=shows))
            outcome = "passes" if not expected else "refused: " + "; ".join(f"{p}: {r}" for p, r in expected)
            report(f"{name}: {outcome}", found == sorted(expected), f"found {found}")
        root = checkout(scratch, {"apps/locus/line4.css": f"\n\n\n/* {FSL} */\n"})
        run = subprocess.run([sys.executable, "-I", SCRIPT, root], capture_output=True, text=True)
        report("the command exits 1 with an error line naming the file",
               run.returncode == 1 and f"::error file=apps/locus/line4.css::{OUTSIDE}" in run.stdout, run.stdout)
        run = subprocess.run([sys.executable, "-I", SCRIPT], capture_output=True, text=True, cwd=ROOT)
        report("the real checkout passes, NOT_CHECKED, EXAMPLES and SHOWS exact", run.returncode == 0 and run.stdout == "", run.stdout)
    finally:
        shutil.rmtree(scratch)
    print(f"{len(FAILED)} failed" if FAILED else "all passed")
    return 1 if FAILED else 0


if __name__ == "__main__":
    sys.exit(main())
