#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Build a Rust test fixture, NAME.wasm in OUT_DIR, from OUT_DIR's
# src/lib.rs, Cargo.lock and wit/ (the fixture's own WIT folder, with its
# copy of CYFR's under wit/deps/cyfr-host/, which a test publishes beside
# the binary): the crate is laid out in a scratch directory with OUT_DIR's
# own Cargo.toml, or, as the builder does for a crate that carries none,
# the canonical one (`Prima.CargoToml`, written by Prima alone, which
# compiles without the rest of the umbrella), built with plain Cargo
# `--locked`, and the scratch directory, the Cargo home and the sysroot's
# rust-src are remapped out of the paths rustc embeds, so the bytes carry
# nothing of where they were built.
#
# Usage, from anywhere in the repository; each fixture's build.sh calls it
# with its own NAME and directory:
#   build-fixture.sh NAME OUT_DIR            build, write NAME.wasm, print the
#                                            digests the fixture's README.md
#                                            records
#   build-fixture.sh NAME OUT_DIR --check    build and compare with the
#                                            checked-in binary
#
# Requires the toolchain below, the one pin of it, and mix for a fixture
# without a Cargo.toml, and refuses a missing or other one by name. Exit 0 built or identical; 1 the
# binary differs; 2 usage; 69 the toolchain is missing or not the pinned
# one.
set -euo pipefail

rustc_version=1.100.1
target=wasm32-wasip2

usage() { echo "usage: $0 NAME OUT_DIR [--check]" >&2; exit 2; }

[ "$#" -eq 2 ] || [ "$#" -eq 3 ] || usage
name=$1
# The name is spliced into paths, so it is a bare word.
[[ "$name" =~ ^[a-z_]+$ ]] || usage
case "${3:-}" in
  --check | "") ;;
  *) usage ;;
esac

refuse() { echo "build-fixture.sh needs $1" >&2; exit 69; }
case "$(rustc --version 2>/dev/null)" in
  "rustc $rustc_version "*) ;;
  *) refuse "rustc $rustc_version" ;;
esac
command -v cargo >/dev/null || refuse "cargo"
[ -d "$(rustc --print sysroot)/lib/rustlib/$target" ] || refuse "rustc's $target target"

cargo_home="$(cd "${CARGO_HOME:-$HOME/.cargo}" 2>/dev/null && pwd -P)" ||
  refuse "a Cargo home at ${CARGO_HOME:-$HOME/.cargo}"

out="$(cd "$2" && pwd -P)"
root="$(cd "$(dirname "$0")/../../../../.." && pwd -P)"
# The trap is in place before the scratch directory exists, so no exit
# after mktemp leaves it behind.
work=""
trap '[ -z "$work" ] || rm -rf "$work"' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"

mkdir -p "$work/src"
cp "$out/src/lib.rs" "$work/src/lib.rs"
cp "$out/Cargo.lock" "$work/Cargo.lock"
cp -R "$out/wit" "$work/wit"

if [ -f "$out/Cargo.toml" ]; then
  cp "$out/Cargo.toml" "$work/Cargo.toml"
else
  command -v mix >/dev/null || refuse "mix, with which Prima writes the canonical Cargo.toml"
  (cd "$root/apps/prima" && CARGO_TOML="$work/Cargo.toml" MIX_ENV=test mix run --no-start -e \
    "File.write!(System.fetch_env!(\"CARGO_TOML\"), Prima.CargoToml.template())" >&2)
fi

# With the rust-src component installed, rustc names std's sources by
# their path inside the sysroot, which is where rustup put it, in place of
# the /rustc/<commit> path std was built under; mapping the one back to the
# other keeps a toolchain with rust-src building what one without it builds.
rust_src="$(rustc --print sysroot)/lib/rustlib/src/rust"
rust_commit="$(rustc -vV | sed -n 's/^commit-hash: //p')"
(cd "$work" && RUSTFLAGS="--remap-path-prefix=$work=/${name//_/-} --remap-path-prefix=$cargo_home=/cargo --remap-path-prefix=$rust_src=/rustc/$rust_commit" \
  cargo build --release --target "$target" --locked >&2)

# The one component the crate's package builds, whatever its name.
built=("$work/target/$target/release/"*.wasm)
[ "${#built[@]}" -eq 1 ] && [ -f "${built[0]}" ] || { echo "the build made no one component" >&2; exit 1; }
built="${built[0]}"
digest() { shasum -a 256 "$1" | cut -d' ' -f1; }

if [ "${3:-}" = --check ]; then
  if cmp -s "$built" "$out/$name.wasm"; then
    echo "$name.wasm is byte-identical to a fresh build ($(digest "$built"))"
  else
    echo "$name.wasm ($(digest "$out/$name.wasm")) differs from a fresh build ($(digest "$built"))" >&2
    exit 1
  fi
  exit 0
fi

cp "$built" "$out/$name.wasm"
width=$((${#name} + 5))
printf '%-*s sha256:%s\n' "$width" src/lib.rs "$(digest "$out/src/lib.rs")"
printf '%-*s sha256:%s\n' "$width" Cargo.lock "$(digest "$out/Cargo.lock")"
printf '%-*s sha256:%s\n' "$width" "$name.wasm" "$(digest "$out/$name.wasm")"
