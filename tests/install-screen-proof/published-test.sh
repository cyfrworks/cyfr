#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# published.sh over made-up listings, a curl of this test's answering for
# GitHub: a listing's newest release is the one, the empty listing is no
# release yet, and a listing that is not read, is not whole, or holds a release
# the install line cannot take is an error and never "none yet". Exits 0 when
# every listing is read as it should be.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=published.sh
. "$HERE/published.sh"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
sed '$d' "$HERE/../../scripts/install.sh" >"$dir/functions.sh" || exit 1
mkdir "$dir/bin"
# It answers the listing in LISTED, or fails as curl -f does where there is none.
printf '%s\n' '#!/bin/sh' '[ -f "$LISTED" ] || exit 22' 'cat "$LISTED"' >"$dir/bin/curl"
chmod +x "$dir/bin/curl"
export PATH="$dir/bin:$PATH" LISTED="$dir/listed"
failed=0
# expect STATUS WANT NAME [LISTING]: over LISTING, or none that is answered.
expect() {
  local got status=0
  rm -f "$LISTED"
  [ "$#" -lt 4 ] || printf '%s' "$4" >"$LISTED"
  got=$(published_release "$dir/functions.sh" 2>/dev/null) || status=$?
  if [ "$status $got" = "$1 $2" ]; then
    echo "ok: $3"
  else
    echo "FAIL: $3: read '$got' ($status), want '$2' ($1)"
    failed=1
  fi
}

expect 0 "" "no release is published yet" '[
]'
expect 0 1.2.3-alpha.2 "the newest of the releases there are" \
  '[{"tag_name": "1.2.3-alpha.1", "draft": false, "prerelease": true}, {"tag_name": "1.2.3-alpha.2", "draft": false, "prerelease": true}]'
expect 1 "" "a listing that is not answered"
expect 1 "" "an answer that is no listing" '{"message": "API rate limit exceeded"}'
expect 1 "" "nothing at all" ''
expect 1 "" "a release whose tag is no version" '[{"tag_name": "first", "draft": false, "prerelease": true}]'
expect 1 "" "a release whose flags are not read" '[{"tag_name": "1.2.3"}]'
exit "$failed"
