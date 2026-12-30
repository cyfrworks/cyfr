#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# published.sh over made-up listings, a curl of this test's answering each
# request for GitHub with an answer of its own: a listing's newest release is
# the one; the empty list, as the first page, is no release yet; and a lookup
# that fails on any page, or finds a release the install line cannot take, is
# an error, whatever GitHub would answer when asked again. Exits 0 when every
# listing is read as it should be.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=published.sh
. "$HERE/published.sh"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
sed '$d' "$HERE/../../scripts/install.sh" >"$dir/functions.sh" || exit 1
mkdir "$dir/bin"
# Its Nth request is answered with the file N, and it exits as N.exits says.
cat >"$dir/bin/curl" <<'SH'
#!/bin/sh
n=$(($(cat "$ANSWERS/asked") + 1))
echo "$n" >"$ANSWERS/asked"
[ -f "$ANSWERS/$n" ] || exit 22
cat "$ANSWERS/$n"
exit "$(cat "$ANSWERS/$n.exits")"
SH
chmod +x "$dir/bin/curl"
export PATH="$dir/bin:$PATH" ANSWERS="$dir/answers"
failed=0
# expect STATUS WANT ASKED NAME [EXITS ANSWER]...: the requests answered in turn
# with ANSWER, its escapes read, and the exit EXITS; ASKED of them are made.
expect() {
  local status=0 want="$1 $2, asked $3" name=$4 n=0 got
  shift 4
  rm -rf "$ANSWERS" "$dir/kept"
  mkdir "$ANSWERS" "$dir/kept"
  echo 0 >"$ANSWERS/asked"
  while [ "$#" -gt 0 ]; do
    n=$((n + 1))
    echo "$1" >"$ANSWERS/$n.exits"
    printf '%b' "$2" >"$ANSWERS/$n"
    shift 2
  done
  got=$(published_release "$dir/functions.sh" "$dir/kept" 2>/dev/null) || status=$?
  got="$status $got, asked $(cat "$ANSWERS/asked")"
  if [ "$got" = "$want" ]; then
    echo "ok: $name"
  else
    echo "FAIL: $name: read '$got', want '$want'"
    failed=1
  fi
}
release() { printf '{"tag_name": "%s", "draft": false, "prerelease": true}' "$1"; }
page=$(for n in $(seq 100); do release "1.2.$n-alpha.1"; echo ,; done)
page="[${page%,}]"

expect 0 "" 1 "no release is published yet" 0 '[]'
expect 0 "" 1 "the same, with all the white space JSON has" 0 ' \t[\r\n ]\n'
expect 0 1.2.3-alpha.2 1 "the newest of the releases there are" 0 "[$(release 1.2.3-alpha.1), $(release 1.2.3-alpha.2)]"
expect 0 1.3.0-alpha.1 2 "the newest is on the second page" 0 "$page" 0 "[$(release 1.3.0-alpha.1)]"
# Each of these is followed by an empty list, which nobody may ask for.
expect 1 "" 1 "a listing that is refused" 22 '' 0 '[]'
expect 1 "" 1 "an empty list that did not come whole" 18 '[]' 0 '[]'
expect 1 "" 1 "an answer that is no listing" 0 '{"message": "API rate limit exceeded"}' 0 '[]'
expect 1 "" 1 "nothing at all" 0 '' 0 '[]'
expect 1 "" 1 "an empty list with a byte in it that a shell drops" 0 '[\0000]' 0 '[]'
expect 1 "" 1 "a release whose tag is no version" 0 "[$(release first)]" 0 '[]'
expect 1 "" 1 "a release whose flags are not read" 0 '[{"tag_name": "1.2.3"}]' 0 '[]'
expect 1 "" 2 "a second page that is refused" 0 "$page" 22 '' 0 '[]'
expect 1 "" 2 "a second page that is no listing" 0 "$page" 0 '{}' 0 '[]'
exit "$failed"
