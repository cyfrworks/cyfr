#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Build the embedding fixtures from their sources, as CYFR's builder builds
# a reagent that embeds libraries: indicators.wasm and stats.wasm, two
# libraries, each plain Cargo for wasm32-wasip2, --locked; then embedder,
# with each library's WIT laid at wit/deps/embeds-1/ and wit/deps/embeds-2/
# in the order its embeds name them, built the same way and composed with
# both by wac plug, into embedder.wasm. Each crate builds in a scratch
# directory whose path and the Cargo home's are remapped out of what rustc
# embeds, so the bytes carry nothing of where they were built.
#
# Usage, from anywhere in the repository:
#   build.sh            build and write the three binaries, and print their digests
#   build.sh --check    build and compare with the checked-in binaries
#
# Requires rustc 1.100.1 with its wasm32-wasip2 target, the toolchain the
# suites' Rust fixtures are built with, and _tools/wac at the version
# scripts/wac.sh pins; refuses a missing or other one by name. Exit 0
# built or identical; 1 a binary differs; 2 usage; 69 a tool is missing.
set -euo pipefail

rustc_version=1.100.1
target=wasm32-wasip2
case "$#:${1:-}" in
  0: | 1:--check) ;;
  *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac

refuse() { echo "build.sh needs $1" >&2; exit 69; }
here="$(cd "$(dirname "$0")" && pwd -P)"
root="$(cd "$here/../../.." && pwd -P)"
export RUSTUP_TOOLCHAIN="$rustc_version"
case "$(rustc --version 2>/dev/null)" in
  "rustc $rustc_version "*) ;;
  *) refuse "rustc $rustc_version" ;;
esac
[ -d "$(rustc --print sysroot)/lib/rustlib/$target" ] || refuse "rustc's $target target"
# std's sources, named by their path in the sysroot when rust-src is
# installed, are mapped back to the /rustc/<commit> path std was built
# under, as build-fixture.sh does.
rust_src="$(rustc --print sysroot)/lib/rustlib/src/rust"
rust_commit="$(rustc -vV | sed -n 's/^commit-hash: //p')"
cargo_home="$(cd "${CARGO_HOME:-$HOME/.cargo}" 2>/dev/null && pwd -P)" ||
  refuse "a Cargo home at ${CARGO_HOME:-$HOME/.cargo}"
wac="$root/_tools/wac"
wac_version="$("$root/scripts/wac.sh" version)"
"$wac" --version 2>/dev/null | grep -qx "wac-cli $wac_version" ||
  refuse "_tools/wac at wac-cli $wac_version (scripts/wac.sh install _tools)"

work=""
trap '[ -z "$work" ] || rm -rf "$work"' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"

# build CRATE: the crate's sources, as they are laid out in $work/CRATE,
# built to $work/CRATE.wasm.
build() {
  (cd "$work/$1" && RUSTFLAGS="--remap-path-prefix=$work/$1=/$1 --remap-path-prefix=$cargo_home=/cargo --remap-path-prefix=$rust_src=/rustc/$rust_commit" \
    cargo build --release --target "$target" --locked >&2)
  cp "$work/$1/target/$target/release/$1.wasm" "$work/$1.wasm"
}

for crate in indicators stats embedder; do
  mkdir -p "$work/$crate"
  cp -R "$here/$crate/src" "$here/$crate/wit" "$here/$crate/Cargo.toml" "$here/$crate/Cargo.lock" \
    "$work/$crate/"
done
build indicators
build stats
mkdir -p "$work/embedder/wit/deps/embeds-1" "$work/embedder/wit/deps/embeds-2"
cp "$here/indicators/wit/"*.wit "$work/embedder/wit/deps/embeds-1/"
cp "$here/stats/wit/"*.wit "$work/embedder/wit/deps/embeds-2/"
build embedder
"$wac" plug "$work/embedder.wasm" --plug "$work/indicators.wasm" --plug "$work/stats.wasm" \
  -o "$work/embedder.composed.wasm"
mv "$work/embedder.composed.wasm" "$work/embedder.wasm"

status=0
for name in indicators stats embedder; do
  if [ "${1:-}" = --check ]; then
    if cmp -s "$work/$name.wasm" "$here/$name.wasm"; then
      echo "$name.wasm is what its sources build"
    else
      echo "$name.wasm differs from what its sources build" >&2
      status=1
    fi
  else
    cp "$work/$name.wasm" "$here/$name.wasm"
    echo "$name.wasm $(sha256sum "$here/$name.wasm" | cut -d' ' -f1)"
  fi
done
exit "$status"
