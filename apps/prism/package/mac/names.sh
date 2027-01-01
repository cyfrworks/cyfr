#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Has the log of a run at GitHub say nothing of whose a signed app is, before any
# of Apple's tools speaks of it: each of them says it at every turn.
#   apps/prism/package/mac/names.sh IMAGE.dmg|CYFR.app ...
#
# Every signature in each of them is asked, and the profile in each app. What is
# signed by nobody, or does not say whose it is, is refused: then nobody knows what
# the run must not say. This says nothing of it itself (passkeys.py, `hides`).
#
# Exit 0, 1 when one of them is not so, 64 on usage.
set -euo pipefail

[ "$#" -ge 1 ] || { echo "usage: $0 IMAGE.dmg|CYFR.app ..." >&2; exit 64; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
refuse() { echo "refused: $*" >&2; exit 1; }

work=$(mktemp -d)
clean() {
  [ -z "$(ls -A "$work/image")" ] || hdiutil detach -quiet "$work/image" || hdiutil detach -quiet -force "$work/image" || true
  rm -rf "$work/found"
  rmdir "$work/image" "$work" || true
}
mkdir "$work/image" "$work/found"
trap clean EXIT

said=()
# signer THING: sets aside the certificate that signed it
signer() {
  local to=$work/found/${#said[@]}
  codesign -d --extract-certificates="$to." "$1" 2>/dev/null && [ -s "$to.0" ] || refuse "${1##*/} is signed by nobody"
  said+=("$to.0")
}
app() {
  signer "$1"
  while IFS= read -r -d '' file; do
    [[ $(file -b "$file") != Mach-O* ]] || signer "$file"
  done < <(find "$1" -type f -print0)
  [ ! -e "$1/Contents/embedded.provisionprofile" ] || said+=("$1/Contents/embedded.provisionprofile")
}

for thing in "$@"; do
  said=()
  if [ -d "$thing" ]; then
    app "$thing"
  else
    signer "$thing"
    hdiutil attach -quiet -nobrowse -readonly -mountpoint "$work/image" "$thing" || refuse "${thing##*/} does not open"
    app "$work/image/CYFR.app"
  fi
  python3 -I "$here/passkeys.py" hides "${said[@]}"
  [ -d "$thing" ] || hdiutil detach -quiet "$work/image"
done
