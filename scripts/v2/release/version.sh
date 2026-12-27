#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Prints the version a release of this tree has: the one the root Cargo.toml
# gives every crate of the workspace.
#   scripts/v2/release/version.sh [CARGO_TOML]
#
# Exit 0, 1 when it is no release's by tests/fixtures/release_manifest.json's
# rule (MAJOR.MINOR.PATCH, or with a pre-release), 64 on usage.
set -euo pipefail

[ "$#" -le 1 ] || { echo "usage: $0 [CARGO_TOML]" >&2; exit 64; }
python3 -I - "${1:-$(dirname "${BASH_SOURCE[0]}")/../../../Cargo.toml}" <<'PY'
import re, sys, tomllib

with open(sys.argv[1], "rb") as f:
    version = tomllib.load(f).get("workspace", {}).get("package", {}).get("version")
number, part = "(?:0|[1-9][0-9]*)", "(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
if not isinstance(version, str) or not re.fullmatch(rf"{number}\.{number}\.{number}(?:-{part}(?:\.{part})*)?", version):
    sys.exit(f"{sys.argv[1]} gives the workspace the version {version!r}, which is no release's")
print(version)
PY
