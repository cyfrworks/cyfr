#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# Build a seed reagent from its tracked source with plain Cargo, lay its
# wit/ folder and write its src/build.stamp, which binds the shipped
# reagent.wasm to the source tree it was built from, so a source edit
# without a rebuild fails CI. The version directory then holds what a
# build answers (the builder protocol): reagent.wasm and, in wit/, the
# crate's wit/ .wit files that are regular files, deps included, at their
# paths; registration compares the two.
#
# Usage:
#   scripts/build-seed-guest.sh <version-dir> [--feature F] [--from <source-dir>]
#   scripts/build-seed-guest.sh <version-dir> --check
#
#   <version-dir>: a seed reagent version directory,
#                  seed/entries/local/r/<name>/<version>, whose reagent.wasm
#                  and wit/ are written or checked.
#   --feature F:   the build turns on the source crate's Cargo feature F,
#                  one its [features] table declares.
#   --from DIR:    the reagent is built from another shipped version's
#                  source: DIR is that version directory, given relative to
#                  the repository's root (seed/entries/local/r/<name>/<version>).
#                  The version directory then carries no source of its own:
#                  its src/ holds the stamp alone.
#   --check:       verify the stamp without a toolchain.
#
# The stamp's lines: `from <source-dir>` when the source is another
# version's, `feature <F>` when a feature was turned on, then `source` (the
# source tree's digest), `wasm` (reagent.wasm's digest) and `rustc`. The
# check refuses a stamp whose source directory is missing or carries no
# crate, whose feature the source does not declare, whose source digest or
# binary digest differs, a version directory that both names another's
# source and carries a source of its own, and one whose wit/ is missing or
# is not the source crate's .wit files.
#
# A build keeps nothing of where it was made: what would hold a path below
# the builder's HOME is refused and not laid.
#
# Exit 0 when built or checked, 1 when the check fails or the build is
# refused, 2 on usage.
#
# Requires Rust with wasm32-wasip2 to build:
#   rustup target add wasm32-wasip2
set -euo pipefail

usage() {
  echo "usage: $0 <version-dir> [--feature F] [--from <source-dir>] | $0 <version-dir> --check" >&2
  exit 2
}

[ $# -ge 1 ] || usage
[ -d "$1" ] || { echo "no version directory at $1" >&2; exit 2; }
dir="$(cd "$1" && pwd)"
shift

# A version directory is seed/entries/<publisher>/<kind>/<name>/<version>;
# only a reagent (kind r) ships WebAssembly.
kind="$(basename "$(dirname "$(dirname "$dir")")")"
entries="$(cd "$dir/../../../.." && pwd)"
root="$(cd "$entries/../.." && pwd)"
if [ "$kind" != r ] || [ "$entries" != "$root/seed/entries" ]; then
  echo "$dir is not a reagent version directory (seed/entries/<publisher>/r/<name>/<version>)" >&2
  exit 2
fi

stamp="$dir/src/build.stamp"
shipped="$dir/reagent.wasm"
label="$(basename "$(dirname "$dir")") $(basename "$dir")"

# The source tree's digest: the crate's sources, its WIT, and the manifests
# that pin its dependencies, by relative path, so the digest is the tree's,
# not the machine's.
source_digest() {
  (
    cd "$1"
    find src wit Cargo.toml Cargo.lock -type f | LC_ALL=C sort | while IFS= read -r f; do
      printf '%s  ' "$(shasum -a 256 "$f" | cut -d' ' -f1)"
      printf '%s\n' "$f"
    done | shasum -a 256 | cut -d' ' -f1
  )
}

file_digest() { shasum -a 256 "$1" | cut -d' ' -f1; }

# A WIT folder as digest and path lines, in byte order. Of a crate's wit/
# (`crate`) only the .wit files that are regular files count, as the
# builder answers them; of a version's (`shipped`) every entry counts, so
# a stray file, a link or a folder of no .wit file differs.
wit_listing() {
  (
    cd "$1"
    [ -d wit ] || exit 0
    if [ "$2" = crate ]; then
      find wit -type f -name '*.wit'
    else
      find wit -mindepth 1 \( ! -type d -o -empty \)
    fi | LC_ALL=C sort | while IFS= read -r f; do
      if [ -f "$f" ] && [ ! -L "$f" ]; then
        printf '%s  %s\n' "$(shasum -a 256 "$f" | cut -d' ' -f1)" "$f"
      else
        printf 'not-a-file  %s\n' "$f"
      fi
    done
  )
}

# Lay the version's wit/ from the crate's: its .wit files, at their paths.
lay_wit() {
  local f
  rm -rf "$dir/wit"
  (cd "$1" && find wit -type f -name '*.wit') | while IFS= read -r f; do
    mkdir -p "$dir/$(dirname "$f")"
    cp "$1/$f" "$dir/$f"
  done
}

stamped() { sed -n "s/^$1 //p" "$stamp" | head -1; }

# The names a crate's [features] table declares, one per line.
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
features_of() { python3 -I "$here/lib/crate.py" features "$1/Cargo.toml"; }

fail() { echo "$1" >&2; exit 1; }

# The crate directory a stamp's `from` names, refused unless it is another
# reagent version directory whose src/ holds a crate.
source_crate() {
  local from=$1 fdir
  case "$from" in
    seed/entries/*/r/*/*) ;;
    *) fail "$label's stamp names $from, which is not a reagent version directory (seed/entries/<publisher>/r/<name>/<version>)" ;;
  esac
  case "/$from/" in
    */../* | */./*) fail "$label's stamp names $from, which is not a reagent version directory" ;;
  esac
  fdir="$root/$from"
  [ -f "$fdir/src/Cargo.toml" ] || fail "$label's stamp names the source $from, and no crate is there"
  [ "$(cd "$fdir" && pwd)" != "$dir" ] || fail "$label's stamp names its own directory as another version's source"
  printf '%s' "$fdir/src"
}

check() {
  [ -f "$stamp" ] || fail "no build stamp at $stamp — run $0 with its version directory"
  local from feature crate want_source want_wasm
  from="$(stamped from)"; feature="$(stamped feature)"
  if [ -n "$from" ]; then
    crate="$(source_crate "$from")"
    # The directory's src/ is the stamp's alone: a second source would
    # leave which one built the binary to the reader.
    if [ -n "$(cd "$dir/src" && find . -mindepth 1 ! -name build.stamp -print -quit)" ]; then
      fail "$label is built from $from's source and carries a source of its own in src/"
    fi
  else
    crate="$dir/src"
    [ -f "$crate/Cargo.toml" ] || fail "$label's stamp names no source and src/ holds no crate"
  fi
  if [ -n "$feature" ] && ! features_of "$crate" | grep -qxF -- "$feature"; then
    fail "$label's stamp turns on the feature $feature, which ${from:-its source} does not declare"
  fi
  want_source="$(stamped source)"; want_wasm="$(stamped wasm)"
  [ -f "$shipped" ] || fail "$label ships no reagent.wasm"
  if [ "$want_source" != "$(source_digest "$crate")" ]; then
    fail "the source of $label changed since its reagent.wasm was built — run $0 to rebuild it"
  fi
  if [ "$want_wasm" != "$(file_digest "$shipped")" ]; then
    fail "$label's reagent.wasm is not the binary the build script wrote — run $0 to rebuild it"
  fi
  [ -d "$dir/wit" ] || fail "$label ships no wit/ folder — run $0 to lay it"
  if [ "$(wit_listing "$dir" shipped)" != "$(wit_listing "$crate" crate)" ]; then
    fail "$label's wit/ is not its source's WIT — run $0 to lay it again"
  fi
  echo "reagent.wasm is the reviewed source's build ($label${from:+ from $from}${feature:+ with $feature})"
}

build() {
  local from=$1 feature=$2 crate built=()
  if [ -n "$from" ]; then
    crate="$(source_crate "$from")"
  else
    crate="$dir/src"
    [ -f "$crate/Cargo.toml" ] || { echo "$label has no crate in src/; name another version's with --from" >&2; exit 2; }
  fi
  if [ -n "$feature" ] && ! features_of "$crate" | grep -qxF -- "$feature"; then
    echo "${from:-$label}'s crate declares no feature $feature" >&2
    exit 2
  fi
  echo "building $label from $crate${feature:+ with $feature}"
  # The paths rustc embeds are named apart from where they are here: the
  # crate, the Cargo home, and std's sources, which are its commit's.
  local cargo_home rust_src rust_commit unit=$'\x1f'
  cargo_home="$(cd "${CARGO_HOME:-$HOME/.cargo}" && pwd -P)"
  rust_src="$(cd "$crate" && rustc --print sysroot)/lib/rustlib/src/rust"
  rust_commit="$(cd "$crate" && rustc -vV | sed -n 's/^commit-hash: //p')"
  # A target of this build's own: what it leaves is what is shipped, and no
  # other build's, whatever CARGO_TARGET_DIR the caller has.
  target="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-seed-build.XXXXXX")"
  trap 'rm -rf "$target"' EXIT
  # Each is one argument, whatever is in the path.
  (cd "$crate" && env -u RUSTFLAGS CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$(pwd -P)=/reagent$unit--remap-path-prefix=$cargo_home=/cargo$unit--remap-path-prefix=$rust_src=/rustc/$rust_commit" \
    cargo build --release --target wasm32-wasip2 --target-dir "$target" --quiet ${feature:+--features "$feature"})
  built=("$target"/wasm32-wasip2/release/*.wasm)
  [ "${#built[@]}" = 1 ] && [ -f "${built[0]}" ] || fail "$label's build left ${#built[@]} programs, not one"
  # Everybody gets these bytes, and none of them says who built them.
  if LC_ALL=C grep -qaF -- "$HOME/" "${built[0]}"; then
    fail "$label's build holds a path below $HOME: map it out of what rustc embeds"
  fi
  cp "${built[0]}" "$shipped"
  lay_wit "$crate"
  mkdir -p "$dir/src"
  {
    [ -z "$from" ] || echo "from $from"
    [ -z "$feature" ] || echo "feature $feature"
    echo "source $(source_digest "$crate")"
    echo "wasm $(file_digest "$shipped")"
    echo "rustc $(cd "$crate" && rustc --version | cut -d' ' -f2-)"
  } > "$stamp"
  echo "wrote $shipped ($(wc -c < "$shipped" | tr -d ' ') bytes)"
  echo "laid $dir/wit ($(wit_listing "$dir" shipped | wc -l | tr -d ' ') files)"
  echo "stamped $stamp"
}

if [ "${1:-}" = --check ]; then
  [ $# -eq 1 ] || usage
  check
  exit 0
fi

from=""
feature=""
while [ $# -gt 0 ]; do
  case "$1" in
    --feature) [ $# -ge 2 ] && [ -n "$2" ] || usage; feature=$2; shift 2 ;;
    --from) [ $# -ge 2 ] && [ -n "$2" ] || usage; from=${2%/}; shift 2 ;;
    *) usage ;;
  esac
done
build "$from" "$feature"
