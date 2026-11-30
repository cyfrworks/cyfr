#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Test the model reagents: scripts/test-catalysts.sh
#
# The model crate (every seed/entries/local/r/*/*/src/src/chat.rs; today
# the one under openai's entry, which openrouter's build shares) runs
# `cargo test --lib` on the host target once for each provider feature
# its Cargo.toml declares, with the toolchain cargo picks there
# (rust-toolchain.toml); the shipped binaries are not rebuilt. Its tests
# read the shared vector tests/fixtures/model_chat.json. test.yml's
# static job and handoff's catalysts row (scripts/stages.tsv) run this.
# Every build goes into one cargo target directory the script makes under
# TMPDIR and removes at exit.
#
# It stops at the first build that fails, with cargo's status, naming the
# crate and feature. Exit 0 every build passed, 1 when no crate or no
# feature matched (a glob that matches nothing would test nothing), 64 on
# usage, 69 without cargo.
set -uo pipefail

[ "$#" -eq 0 ] || { echo "usage: $0" >&2; exit 64; }
cd "$(dirname "$0")/.." || exit 1
command -v cargo >/dev/null || { echo "test-catalysts: no cargo on PATH (CONTRIBUTING.md names the Rust toolchain)" >&2; exit 69; }

shopt -s nullglob
chats=(seed/entries/local/r/*/*/src/src/chat.rs)
if [ "${#chats[@]}" -eq 0 ]; then
  echo "test-catalysts: no model crate matched, so nothing would be tested" >&2
  exit 1
fi
target=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-catalysts.XXXXXX") || exit 1
trap 'rm -rf "$target"' EXIT
for chat in "${chats[@]}"; do
  src=$(dirname "$(dirname "$chat")")
  # The provider features: each name in the [features] table.
  features=$(sed -n '/^\[features\]/,/^\[/{s/^\([a-z0-9_-]*\) *=.*/\1/p;}' "$src/Cargo.toml")
  if [ -z "$features" ]; then
    echo "test-catalysts: $src declares no provider feature, so nothing would be tested" >&2
    exit 1
  fi
  for feature in $features; do
    status=0
    (cd "$src" && cargo test --lib --locked --quiet --features "$feature" --target-dir "$target") || status=$?
    if [ "$status" -ne 0 ]; then
      echo "test-catalysts: $src with $feature failed" >&2
      exit "$status"
    fi
  done
done
