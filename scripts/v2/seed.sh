#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Check what is shipped as seed, side by side: scripts/v2/seed.sh
#
#   reagents   each one's library tests pass (scripts/test-reagents.sh)
#   builds     each one's reagent.wasm is the build of the source beside it, by
#              the stamp the build left (scripts/build-seed-guest.sh), and its
#              crate's version is its folder's
#   canvases   the dist/ of each tincture that is built is what its sources
#              build to (scripts/check-seed-canvas.sh)
#   clean      seed/ is copied whole, so it is folders and files and nothing
#              else, with tracked files where each is looked for, and no
#              folder a build makes
#   tracked    each tincture's entry, what the entry loads beside it, and all
#              of its dist/ are tracked
#
# A check that finds nothing to read fails. It needs Cargo, the Node of
# Dockerfile.locus and its npm, the npm registry, git and jq.
#
# Exit 0 when each passed, 1 naming those that did not, with what they said.
set -uo pipefail
shopt -s nullglob

cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1

# A file of its own, since git also knows a folder by what is tracked in it, and
# a link whatever it leads to. Its path is read as it is written, never as one of
# git's patterns.
is_tracked() { [ -f "$1" ] && [ ! -L "$1" ] && git ls-files --error-unmatch -- ":(literal)$1" >/dev/null 2>&1; }

reagents() { scripts/test-reagents.sh; }

builds() {
  local version crate read=0 bad=0
  for version in seed/entries/*/r/*/*/; do
    version=${version%/} read=1
    scripts/build-seed-guest.sh "$version" --check || bad=1
    [ -f "$version/src/Cargo.toml" ] || continue
    crate=$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' "$version/src/Cargo.toml" | head -n 1)
    [ "$crate" = "${version##*/}" ] || { echo "$version: its Cargo.toml says $crate"; bad=1; }
  done
  [ "$read" = 1 ] || { echo 'there is no reagent under seed/entries'; return 1; }
  return "$bad"
}

canvases() { scripts/check-seed-canvas.sh; }

clean() {
  local folder left
  for folder in seed/entries seed/aqua seed/aqua-v2; do
    { [ -d "$folder" ] && [ ! -L "$folder" ] && [ -n "$(git ls-files -- "$folder/" | head -n 1)" ]; } ||
      { echo "$folder is no folder with a tracked file"; return 1; }
  done
  left=$(find seed ! -type d ! -type f -print)
  [ -z "$left" ] || { echo "these are neither files nor folders:"$'\n'"$left"; return 1; }
  left=$(find seed -type d \( -name target -o -name node_modules -o -name .git \) -print)
  [ -z "$left" ] || { echo "a build made these, and they are not to be shipped:"$'\n'"$left"; return 1; }
}

tracked() {
  local manifest version entry base text loaded untracked read=0 bad=0
  for manifest in seed/entries/local/t/*/*/cyfr-manifest.json; do
    version=${manifest%/*} read=1
    # Its entry is the one it declares, or index.html for none or an empty
    # one. One that is no text stays what it is, and is then tracked nowhere.
    entry=$(jq -r '.tincture.entry | if . == null or . == "" then "index.html" else . end' "$manifest") ||
      { echo "$manifest is not read"; bad=1; continue; }
    case "/$entry/" in
      */../* | */./* | //*) echo "$manifest: its entry, '$entry', is not in its folder"; bad=1; continue ;;
    esac
    is_tracked "$version/$entry" || { echo "$version/$entry is an entry, and is no tracked file"; bad=1; continue; }
    if jq -e '.tincture.build' "$manifest" >/dev/null; then
      [[ $entry == dist/* ]] || { echo "$manifest: it is built, and its entry is '$entry', not one in dist/"; bad=1; }
      untracked=$(git ls-files --others -- "$version/dist")
      [ -z "$untracked" ] || { echo "of what is built, these are not tracked:"$'\n'"$untracked"; bad=1; }
    fi
    # Each script, stylesheet and link of its own the entry names.
    base=$(dirname "$version/$entry")
    text=$(cat "$version/$entry") || { echo "$version/$entry is not read"; bad=1; continue; }
    while IFS= read -r loaded; do
      case $loaded in '' | '#'* | /* | *:*) continue ;; esac
      is_tracked "$base/${loaded#./}" || { echo "$base/${loaded#./}, which $version/$entry loads, is no tracked file"; bad=1; }
    done < <(grep -oE '(src|href)="[^"]+"' <<<"$text" | sed -E 's/^(src|href)="([^"?#]*).*/\2/')
  done
  [ "$read" = 1 ] || { echo 'there is no tincture under seed/entries'; return 1; }
  return "$bad"
}

checks=(reagents builds canvases clean tracked)
said=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-v2-seed.XXXXXX") || exit 1
trap 'rm -rf "$said"' EXIT
running=()
for check in "${checks[@]}"; do
  "$check" >"$said/$check" 2>&1 &
  running+=("$!")
done
status=0
for at in "${!checks[@]}"; do
  if wait "${running[at]}"; then
    echo "${checks[at]}: ok"
  else
    echo "${checks[at]}: failed"
    cat "$said/${checks[at]}"
    status=1
  fi
done
exit "$status"
