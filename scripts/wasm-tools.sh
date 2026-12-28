#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The one pin of wasm-tools, the validator every reagent passes before it
# is stored or compiled (contracts/vectors/reagent_features.json), and the one installer
# every site runs: both images, CI and a checkout's own `_tools`.
#
#   scripts/wasm-tools.sh install DIR   install DIR/wasm-tools: the pinned
#                                       release for this machine's
#                                       architecture, its archive checked
#                                       against the pinned sha256; a
#                                       DIR/wasm-tools already at the pinned
#                                       version is kept
#   scripts/wasm-tools.sh version       print the pinned version
#
# The checksums are the sha256 GitHub records for upstream's release
# archives on the release page the download below names,
# which the archives downloaded from it hash to.
set -euo pipefail

VERSION=1.263.0
SHA256_X86_64=21c036c1740a0552124c79c6e2170cb61c5b016005671a6d5bc06cf642165431
SHA256_AARCH64=773b5e6bf957f0d93a9a337c9c5fc4c35509706301a80799f57a76fa367fd1ca

usage() { echo "usage: $0 install DIR | version" >&2; exit 64; }

case "${1:-}" in
  version)
    echo "$VERSION"
    exit 0
    ;;
  install)
    [ "$#" -eq 2 ] || usage
    dir=$2
    ;;
  *) usage ;;
esac

case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64; sha=$SHA256_X86_64 ;;
  aarch64 | arm64) arch=aarch64; sha=$SHA256_AARCH64 ;;
  *) echo "wasm-tools: no pinned release for $(uname -m)" >&2; exit 1 ;;
esac

if [ -x "$dir/wasm-tools" ] &&
  "$dir/wasm-tools" --version 2>/dev/null | grep -q "^wasm-tools $VERSION "; then
  exit 0
fi

name="wasm-tools-$VERSION-$arch-linux"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# A download refused or cut off is asked for again (scripts/ci/retry.sh,
# three tries); the digest is checked once, on what the last try wrote.
"$(dirname "$0")/ci/retry.sh" curl --proto '=https' --tlsv1.2 -sSfL --max-time 120 --connect-timeout 20 -o "$work/$name.tar.gz" \
  "https://github.com/bytecodealliance/wasm-tools/releases/download/v$VERSION/$name.tar.gz"
echo "$sha  $work/$name.tar.gz" | sha256sum -c --quiet -
tar -xzf "$work/$name.tar.gz" -C "$work"
mkdir -p "$dir"
# Into place by a rename: two installs into one DIR at once, or a reader
# running the tool meanwhile, never see a file half written.
trap 'rm -rf "$work" "$dir/.wasm-tools.$$"' EXIT
install -m 0755 "$work/$name/wasm-tools" "$dir/.wasm-tools.$$"
mv -f "$dir/.wasm-tools.$$" "$dir/wasm-tools"
"$dir/wasm-tools" --version
