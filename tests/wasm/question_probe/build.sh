#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Build question_probe.wasm from src/lib.rs, wit/, Cargo.toml and
# Cargo.lock: plain Cargo for wasm32-wasip2, --locked, in a scratch
# directory whose path and the Cargo home's are remapped out of what rustc
# embeds, so the bytes carry nothing of where they were built.
#
# Usage, from anywhere in the repository:
#   build.sh            build, write question_probe.wasm, print the digests
#                       README.md records
#   build.sh --check    build and compare with the checked-in binary
#
# Requires rustc 1.100.1 with its wasm32-wasip2 target, the toolchain the
# suites' Rust fixtures are built with; refuses a missing or other one by
# name. Exit 0 built or identical; 1 the binary differs; 2 usage; 69 the
# toolchain is missing.
set -euo pipefail

rustc_version=1.100.1
target=wasm32-wasip2
case "$#:${1:-}" in
  0: | 1:--check) ;;
  *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac

refuse() { echo "build.sh needs $1" >&2; exit 69; }
export RUSTUP_TOOLCHAIN="$rustc_version"
case "$(rustc --version 2>/dev/null)" in
  "rustc $rustc_version "*) ;;
  *) refuse "rustc $rustc_version" ;;
esac
[ -d "$(rustc --print sysroot)/lib/rustlib/$target" ] || refuse "rustc's $target target"
cargo_home="$(cd "${CARGO_HOME:-$HOME/.cargo}" 2>/dev/null && pwd -P)" ||
  refuse "a Cargo home at ${CARGO_HOME:-$HOME/.cargo}"

here="$(cd "$(dirname "$0")" && pwd -P)"
work=""
trap '[ -z "$work" ] || rm -rf "$work"' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
cp -R "$here/src" "$here/wit" "$here/Cargo.toml" "$here/Cargo.lock" "$work/"

(cd "$work" && RUSTFLAGS="--remap-path-prefix=$work=/question-probe --remap-path-prefix=$cargo_home=/cargo" \
  cargo build --release --target "$target" --locked >&2)

built="$work/target/$target/release/cyfr_component.wasm"
digest() { sha256sum "$1" | cut -d' ' -f1; }
if [ "${1:-}" = --check ]; then
  if cmp -s "$built" "$here/question_probe.wasm"; then
    echo "question_probe.wasm is what its sources build ($(digest "$built"))"
    exit 0
  fi
  echo "question_probe.wasm differs from what its sources build ($(digest "$built"))" >&2
  exit 1
fi
cp "$built" "$here/question_probe.wasm"
printf '%-19s sha256:%s\n' src/lib.rs "$(digest "$here/src/lib.rs")"
printf '%-19s sha256:%s\n' Cargo.lock "$(digest "$here/Cargo.lock")"
printf '%-19s sha256:%s\n' question_probe.wasm "$(digest "$here/question_probe.wasm")"
