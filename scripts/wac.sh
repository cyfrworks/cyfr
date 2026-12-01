#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The one pin of wac-cli, the tool a reagent's build composes the libraries
# it embeds with (Prima.Manifest.Embeds), and the one installer every site
# runs: the Locus image, CI and a checkout's own _tools.
#
#   scripts/wac.sh install DIR   install DIR/wac: the pinned release, built
#                                from crates.io with cargo install --locked
#                                to the lockfile it was published with; a
#                                DIR/wac already at the pinned version is
#                                kept
#   scripts/wac.sh version       print the pinned version
#
# Needs cargo on PATH. Exit 0 installed or kept; 64 usage; 69 no cargo.
set -euo pipefail

VERSION=0.12.0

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

if [ -x "$dir/wac" ] && "$dir/wac" --version 2>/dev/null | grep -qx "wac-cli $VERSION"; then
  exit 0
fi

command -v cargo >/dev/null || { echo "wac.sh needs cargo on PATH" >&2; exit 69; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cargo install wac-cli --version "=$VERSION" --locked --root "$work" >&2
mkdir -p "$dir"
# Into place by a rename: two installs into one DIR at once, or a build
# running the tool meanwhile, never see a file half written.
trap 'rm -rf "$work" "$dir/.wac.$$"' EXIT
install -m 0755 "$work/bin/wac" "$dir/.wac.$$"
mv -f "$dir/.wac.$$" "$dir/wac"
"$dir/wac" --version
