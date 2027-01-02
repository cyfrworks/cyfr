#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Prove that no crate builds for a release with its test doubles:
#   scripts/release-guards.sh [MANIFEST]
#
# MANIFEST is the workspace that is asked, the root's where none is named: the
# desktop app has its own (apps/prism/Cargo.toml).
# Each crate of the workspace that has a `testkit` feature is checked in the
# release profile with it, and has to be refused by its own compile_error!. A
# crate's doubles turn
# on those of the crates below it, whose refusal would come first and hide
# that this one has none: so every other crate has debug assertions here,
# under which its guard is silent, and the one asked is alone. As the
# control, each of them builds with its doubles once its own guard is silent
# too. A program is built only once its crate's library is, so that each root
# has a guard is what `workspace-check deps` reads in the source; this holds
# rustc to them.
#
# Exit 0 when each is refused by its own guard, 1 naming one that is not, or
# when no crate has the feature.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
manifest=${1:-Cargo.toml}
# `<package> <has testkit>` a line.
crates=$(cargo metadata --manifest-path "$manifest" --locked --no-deps --format-version 1 | python3 -I -c '
import json, sys
for package in json.load(sys.stdin)["packages"]:
    print(package["name"], int("testkit" in package["features"]))')

said=$(mktemp "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-release-guards.XXXXXX")
trap 'rm -f "$said"' EXIT
status=0 asked=0
while read -r crate doubles; do
  [ "$doubles" = 1 ] || continue
  asked=$((asked + 1))
  others=()
  while read -r other _; do
    [ "$other" = "$crate" ] || others+=(--config "profile.release.package.$other.debug-assertions=true")
  done <<<"$crates"
  # Not `$crate/testkit`: a crate's tests depend on the crate itself, and that
  # spelling is of the dependency, which a release does not have.
  check=(cargo check --manifest-path "$manifest" --locked --release --keep-going -p "$crate" --features testkit "${others[@]}")
  if "${check[@]}" >"$said" 2>&1; then
    echo "::error::$crate builds for a release with its test doubles"
    status=1
    continue
  fi
  if ! grep -qF "error: $crate's \`testkit\` feature is for tests: a release build must not enable it" "$said"; then
    cat "$said"
    echo "::error::$crate does not build, and not for its guard"
    status=1
    continue
  fi
  if ! "${check[@]}" --config "profile.release.package.$crate.debug-assertions=true" >"$said" 2>&1; then
    cat "$said"
    echo "::error::$crate does not build with its test doubles at all, so its guard was not shown to be why"
    status=1
    continue
  fi
  echo "$crate: a release with its test doubles is refused"
done <<<"$crates"
[ "$asked" -gt 0 ] || { echo '::error::no crate has a testkit feature, so none was asked'; exit 1; }
exit "$status"
