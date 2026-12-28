#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Test the shipped reagents: scripts/test-reagents.sh
#
# Every shipped reagent crate (each seed/entries/local/r/*/*/src with a
# Cargo.toml) runs `cargo test --lib --locked` on the host target, once
# for each feature its [features] table declares, or once plain when it
# declares none, with the toolchain cargo picks there (rust-toolchain.toml);
# the shipped binaries are not rebuilt. The model crate under openai's
# entry declares one feature per provider and its tests read the shared
# vector model_chat.json, by the path from the crate that its shipped source
# names: tests/fixtures of the tree the crate is in. So the crates are tested
# in a copy, whose tests/fixtures has the vector from contracts/vectors, or
# from tests/fixtures where it is not there; nothing is written under seed/.
# test.yml's static job, the suite `seed` (scripts/v2/seed.sh) and handoff's
# reagents row (scripts/stages.tsv) run this. The copy and the one cargo target
# directory every build goes into are in a folder the script makes under TMPDIR
# and removes at exit.
#
# It stops at the first build that fails, with cargo's status, naming the
# crate and its feature. Exit 0 every build passed, 1 when no crate
# matched (a glob that matches nothing would test nothing), 64 on usage,
# 69 without cargo.
set -uo pipefail

[ "$#" -eq 0 ] || { echo "usage: $0" >&2; exit 64; }
cd "$(dirname "$0")/.." || exit 1
command -v cargo >/dev/null || { echo "test-reagents: no cargo on PATH (CONTRIBUTING.md names the Rust toolchain)" >&2; exit 69; }

shopt -s nullglob
manifests=(seed/entries/local/r/*/*/src/Cargo.toml)
if [ "${#manifests[@]}" -eq 0 ]; then
  echo "test-reagents: no reagent crate matched, so nothing would be tested" >&2
  exit 1
fi
made=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-reagents.XXXXXX") || exit 1
trap 'rm -rf "$made"' EXIT
target=$made/target tree=$made/tree
for manifest in "${manifests[@]}"; do
  entry=$(dirname "$(dirname "$manifest")")
  mkdir -p "$tree/$(dirname "$entry")" && cp -R "$entry" "$tree/$entry" || exit 1
done
for shared in rust-toolchain.toml contracts/vectors/model_chat.json tests/fixtures/model_chat.json; do
  [ -f "$shared" ] || continue
  as=$tree/$shared
  [ "${shared##*/}" != model_chat.json ] || as=$tree/tests/fixtures/model_chat.json
  if [ ! -e "$as" ]; then mkdir -p "${as%/*}" && cp "$shared" "$as" || exit 1; fi
done
for manifest in "${manifests[@]}"; do
  src=$(dirname "$manifest")
  # Each name in the [features] table, or one plain build when it has none.
  read -ra builds <<< "$(sed -n '/^\[features\]/,/^\[/{s/^\([a-z0-9_-]*\) *=.*/\1/p;}' "$manifest" | tr '\n' ' ')"
  [ "${#builds[@]}" -gt 0 ] || builds=("")
  for feature in "${builds[@]}"; do
    echo "test-reagents: $src${feature:+ with $feature}"
    status=0
    (cd "$tree/$src" && cargo test --lib --locked --quiet ${feature:+--features "$feature"} --target-dir "$target") || status=$?
    if [ "$status" -ne 0 ]; then
      echo "test-reagents: $src${feature:+ with $feature} failed" >&2
      exit "$status"
    fi
  done
done
