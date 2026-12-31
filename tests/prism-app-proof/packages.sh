#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
#   tests/prism-app-proof/packages.sh FOLDER
#
# Makes both packages proof.mjs takes on Linux, of this checkout: FOLDER/cyfr.deb,
# and FOLDER/taken.deb, whose application was taken over (`taken/`). The app is
# compiled twice, since it holds its documents. It needs what
# apps/prism/package/linux/package.sh does, on the Ubuntu that says.
set -euo pipefail
[ "$#" -eq 1 ] || { echo "usage: $0 FOLDER" >&2; exit 64; }
folder=$(realpath -m "$1")
root="$(cd "$(dirname "$0")/../.." && pwd)"
native="$root/web/prism/native"
work=$(mktemp -d)
cp -a "$native" "$work/ours"
trap 'rm -rf "$native"; cp -a "$work/ours" "$native"; rm -rf "$work"' EXIT
mkdir -p "$folder"
packs() {
  cargo build --manifest-path "$root/apps/prism/Cargo.toml" --locked -p prism
  strip --strip-debug -o "$work/prism" "${CARGO_TARGET_DIR:-$root/apps/prism/target}/debug/prism"
  "$root/apps/prism/package/linux/package.sh" "$work/prism" "$folder/$1.deb" "$work/$1.rpm"
}
packs cyfr
node "$root/tests/prism-app-proof/taken/build.mjs" "$native"
packs taken
