#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# printed-v2.sh over made-up text: the setup link of `cyfr up` is read where it
# is said once, in its own sentence and for its own address, and nothing else
# is; a transcript keeps every word but the token; and an image is the one its
# compose file names by a version and a digest. Exits 0 when every case is read
# as it should be.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=printed-v2.sh
. "$HERE/printed-v2.sh"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
failed=0
# expect WANT NAME COMMAND...: COMMAND prints WANT and exits 0, or for an empty
# WANT prints nothing and exits another way.
expect() {
  local want=$1 name=$2 got status=0
  shift 2
  got=$("$@") || status=$?
  if [ "$got" = "$want" ] && { [ -n "$want" ] || [ "$status" != 0 ]; } && { [ -z "$want" ] || [ "$status" = 0 ]; }; then
    echo "ok: $name"
  else
    echo "FAIL: $name: read '$got' ($status), want '$want'"
    failed=1
  fi
}

HOME_AT=http://localhost:4000
TOKEN=$(printf '%064d' 7)
OTHER=$(printf '%064d' 8)
said() { printf '%s\n' "CYFR is running." "" "  Prism on this computer: $HOME_AT/" "$@" "" "Do you want another way in?"; }
token_of() { said "$@" | setup_token "$HOME_AT"; }
OPEN="Open $HOME_AT/setup#$TOKEN to set up its first person."
expect "$TOKEN" "the link cyfr up gives" token_of "$OPEN"
expect "" "no link" token_of
expect "" "a link at another address" token_of "Open http://h-abcdefghijklmnop.localhost:4000/setup#$TOKEN to set up its first person."
expect "" "a link in another sentence" token_of "The link is made, for once CYFR runs: $HOME_AT/setup#$TOKEN"
expect "" "two links" token_of "$OPEN" "Open $HOME_AT/setup#$OTHER to set up its first person."
expect "" "the one link twice" token_of "$OPEN" "$OPEN"
expect "" "a token cut short" token_of "Open $HOME_AT/setup#${TOKEN:1} to set up its first person."
expect "" "a token too long" token_of "Open $HOME_AT/setup#0$TOKEN to set up its first person."

redacted() { printf '%s\n' "$1" | links_redacted; }
expect "Open $HOME_AT/setup#<the token> to set up its first person." "a transcript without its token" redacted "$OPEN"
expect "a $HOME_AT/setup#<the token>, b https://cyfr.test/setup#<the token>." "every link of a line" \
  redacted "a $HOME_AT/setup#$TOKEN, b https://cyfr.test/setup#$OTHER."
expect "at $HOME_AT/setup#<the token>" "a token the screen cut" redacted "at $HOME_AT/setup#${TOKEN:0:20}"
expect "Prism on this computer: $HOME_AT/" "a line with no link" redacted "Prism on this computer: $HOME_AT/"

A=ghcr.io/cyfrworks/cyfr
D=sha256:$TOKEN
image_of() {
  local repository=$1
  shift
  printf 'services:\n' >"$dir/compose"
  printf '    image: %s\n' "$@" >>"$dir/compose"
  stack_image "$repository" "$dir/compose"
}
expect "$A:1.2.3-a.1@$D" "the image of a release" image_of "$A" "$A:1.2.3-a.1@$D" "$A-locus:1.2.3-a.1@$D"
expect "$A-locus:1.2.3@$D" "the one two services run" image_of "$A-locus" "$A:1.2.3@$D" "$A-locus:1.2.3@$D" "$A-locus:1.2.3@$D"
expect "" "an image by no digest" image_of "$A" "$A:latest"
expect "" "an image by no version" image_of "$A" "$A@$D"
expect "" "two images of one repository" image_of "$A" "$A:1.2.3@$D" "$A:1.2.4@$D"
expect "" "none of that repository" image_of "$A" "$A-locus:1.2.3@$D"
exit "$failed"
