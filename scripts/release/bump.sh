#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Writes the version of the next release in each file that declares it:
#   scripts/release/bump.sh VERSION
#
# They are the root Cargo.toml, which gives every crate of the workspace its
# version, and each lockfile that records one of those crates: the workspace's
# own, and the three of the workspaces beside it that build one. A lockfile
# left behind fails every --locked build. It writes them and commits nothing:
# a version reaches main by a pull request, as any other change does, and
# scripts/release.sh then tags the commit that has it.
#
# Exit 0 when each declares VERSION alone, 1 when VERSION is no release's
# (scripts/release/version.sh) or one of them does not, 64 on usage.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 VERSION" >&2; exit 64; }
version=$1
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
locks=(Cargo.lock apps/prism/Cargo.lock crates/prima/fuzz/Cargo.lock crates/teller/fuzz/Cargo.lock)

# The one line of the workspace's version, held to the rule before it is put
# in place.
bumped=$(mktemp)
trap 'rm -f "$bumped"' EXIT
python3 -I - "$version" >"$bumped" <<'PY'
import re, sys

with open("Cargo.toml") as file:
    text = file.read()
text, found = re.subn(r'(?m)(^\[workspace\.package\]\n(?:(?!\[).*\n)*?version = ")[^"\n]*(")', lambda it: it[1] + sys.argv[1] + it[2], text)
if found != 1:
    sys.exit(f"Cargo.toml gives the workspace its version in {found} lines, not one")
sys.stdout.write(text)
PY
declared=$(scripts/release/version.sh "$bumped")
[ "$declared" = "$version" ] || { echo "'$version' is no release's version" >&2; exit 1; }
cat "$bumped" >Cargo.toml

# Each lockfile is Cargo's to write, of the crates of its own checkout alone:
# no other crate moves.
for lock in "${locks[@]}"; do
  cargo update --quiet --workspace --manifest-path "$(dirname "$lock")/Cargo.toml"
done

# A crate of ours has no source in a lockfile, and the workspace's own
# lockfile has them all.
python3 -I - "$version" "${locks[@]}" <<'PY'
import sys, tomllib

version, *locks = sys.argv[1:]


def sourceless(lock):
    with open(lock, "rb") as file:
        return [(crate["name"], crate["version"]) for crate in tomllib.load(file)["package"] if "source" not in crate]


ours, wrong = {name for name, _ in sourceless(locks[0])}, []
for lock in locks:
    recorded = [(name, its) for name, its in sourceless(lock) if name in ours]
    wrong += [f"{lock} records {name} {its}, not {version}" for name, its in recorded if its != version]
    wrong += [] if recorded else [f"{lock} records no crate of the workspace"]
sys.exit("\n".join(wrong) or None)
PY
echo "Cargo.toml and its ${#locks[@]} lockfiles declare $version. Propose them by a pull request; once full.yml has passed its merge, scripts/release.sh $version tags it."
