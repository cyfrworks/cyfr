#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The one pin of wac-cli, the tool a reagent's build composes the libraries
# it embeds with (Prima.Manifest.Embeds), and the one installer every site
# runs: the Locus image, CI and a checkout's own _tools.
#
#   scripts/wac.sh install DIR   install DIR/wac: upstream's prebuilt
#                                release binary for this machine's
#                                architecture, checked against the pinned
#                                sha256; a DIR/wac already at the pinned
#                                version is kept
#   scripts/wac.sh version       print the pinned version
#
# The checksums are the sha256 GitHub records for upstream's release
# assets on the release page the download below names, which the binaries
# downloaded from it hash to. Linux on x86_64 and aarch64, and macOS on
# Apple silicon: any other machine has no pinned release and is refused.
# Exit 0 installed or kept; 1 refused or failed; 64 usage.
set -euo pipefail

VERSION=0.12.0
SHA256_X86_64=7cd490edbd452221ef89e6750fc43eacc9b71b1242095eb577cb9a3bf0d3beda
SHA256_AARCH64=80fe01c4cbf1e59526069d46f51a8a396be6f8df09ecc060d949181a317c08f5
SHA256_DARWIN_AARCH64=891af0e6d591481daed3a7c52a3dc20fd34cc326e6e955d4c8fd85c4b1835e3d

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

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64 | Linux-amd64) target=x86_64-unknown-linux-musl; sha=$SHA256_X86_64 ;;
  Linux-aarch64 | Linux-arm64) target=aarch64-unknown-linux-musl; sha=$SHA256_AARCH64 ;;
  Darwin-arm64 | Darwin-aarch64) target=aarch64-apple-darwin; sha=$SHA256_DARWIN_AARCH64 ;;
  *) echo "wac: no pinned release for $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac

if [ -x "$dir/wac" ] && "$dir/wac" --version 2>/dev/null | grep -qx "wac-cli $VERSION"; then
  exit 0
fi

name="wac-cli-$target"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# A download refused or cut off is asked for again (scripts/ci/retry.sh,
# three tries); the digest is checked once, on what the last try wrote.
"$(dirname "$0")/ci/retry.sh" curl --proto '=https' --tlsv1.2 -sSfL --max-time 120 --connect-timeout 20 -o "$work/$name" \
  "https://github.com/bytecodealliance/wac/releases/download/v$VERSION/$name"
# macOS has shasum where Linux has sha256sum.
if command -v sha256sum >/dev/null; then
  got=$(sha256sum "$work/$name")
else
  got=$(shasum -a 256 "$work/$name")
fi
[ "${got%% *}" = "$sha" ] || { echo "wac: $name does not match its pinned sha256" >&2; exit 1; }
mkdir -p "$dir"
# Into place by a rename: two installs into one DIR at once, or a build
# running the tool meanwhile, never see a file half written.
trap 'rm -rf "$work" "$dir/.wac.$$"' EXIT
install -m 0755 "$work/$name" "$dir/.wac.$$"
mv -f "$dir/.wac.$$" "$dir/wac"
"$dir/wac" --version
