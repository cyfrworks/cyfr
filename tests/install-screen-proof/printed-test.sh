#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# printed.sh over made-up text: the setup link of `cyfr up` is read where it
# is said once, in its own sentence and for its own address, and nothing else
# is; a transcript keeps every word but the token; an image is the one its
# compose file names by a version and a digest; and of an uninstall's printed
# commands the product's own pass (the folder's, ~/.cyfr's where it is still
# there, the volumes' and the profile's), and any other printed removal,
# however written, a command twice, one missing, one printed of a folder that
# is gone, or a profile of another shape fails; and a text has none of some words
# only where the program could have said each of them. Exits 0 when every case is
# read as it should be.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=printed.sh
. "$HERE/printed.sh"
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
said() { printf '%s\n' "CYFR is running." "" "$@" "" "Once CYFR is set up:" "  Open on this computer: $HOME_AT/"; }
token_of() { said "$@" | setup_token "$HOME_AT"; }
OPEN="Open $HOME_AT/setup#$TOKEN to set up its first administrator."
expect "$TOKEN" "the link cyfr up gives" token_of "$OPEN"
expect "" "no link" token_of
expect "" "a link at another address" token_of "Open http://h-abcdefghijklmnop.localhost:4000/setup#$TOKEN to set up its first administrator."
expect "" "a link in another sentence" token_of "The link is made, and it opens once CYFR runs: $HOME_AT/setup#$TOKEN"
expect "" "two links" token_of "$OPEN" "Open $HOME_AT/setup#$OTHER to set up its first administrator."
expect "" "the one link twice" token_of "$OPEN" "$OPEN"
expect "$TOKEN" "the link, whatever comes before it" token_of "  Open on this computer: $HOME_AT/" "$OPEN"
first() { said "$@" | link_first "$HOME_AT" && echo first; }
expect first "the link before CYFR's address" first "$OPEN"
expect "" "an address before the link" first "  Open on this computer: $HOME_AT/" "$OPEN"
expect "" "an address and no link" first
expect "" "a token cut short" token_of "Open $HOME_AT/setup#${TOKEN:1} to set up its first administrator."
expect "" "a token too long" token_of "Open $HOME_AT/setup#0$TOKEN to set up its first administrator."

redacted() { printf '%s\n' "$1" | links_redacted; }
expect "Open $HOME_AT/setup#<the token> to set up its first administrator." "a transcript without its token" redacted "$OPEN"
expect "a $HOME_AT/setup#<the token>, b https://cyfr.test/setup#<the token>." "every link of a line" \
  redacted "a $HOME_AT/setup#$TOKEN, b https://cyfr.test/setup#$OTHER."
expect "at $HOME_AT/setup#<the token>" "a token the screen cut" redacted "at $HOME_AT/setup#${TOKEN:0:20}"
expect "Open on this computer: $HOME_AT/" "a line with no link" redacted "Open on this computer: $HOME_AT/"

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

P=cyfr-locus-0123456789ab
F=/home/proof/cyfr
O=/home/proof/.cyfr
FOLDER="    sudo rm -rf -- '$F'"
OWN="    rm -rf -- '$O'"
VOL="    docker volume rm 'cyfr_guard-control' 'cyfr_guest' 'cyfr_homes'"
AA="    sudo sh -c 'apparmor_parser -R /etc/apparmor.d/$P && rm /etc/apparmor.d/$P'"
# removals pass|fail NAME PROFILE OWN LINE...: the transcript is uninstall's
# words around LINE..., each printed command among them, read for the
# folder F and this program's folder for the account OWN.
removals() {
  local want=$1 name=$2 profile=$3 own=$4 got
  shift 4
  printf '%s\n' "cyfr uninstall removes:" "  the cyfr command, /home/proof/.local/bin/cyfr" "CYFR is uninstalled. These stay as they were:" \
    "  CYFR's Docker volumes, which this command removes:" "$@" >"$dir/transcript"
  if printed_removals "$dir/transcript" "$profile" "$F" "$own"; then got=pass; else got=fail; fi
  if [ "$got" = "$want" ]; then echo "ok: $name ($got)"; else echo "FAIL: $name: read $got, want $want"; failed=1; fi
}
removals pass "the product's four lines" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA"
removals pass "the product's three lines, ~/.cyfr gone" "$P" "" "$FOLDER" "$VOL" "$AA"
removals fail "~/.cyfr's line where it is gone" "$P" "" "$FOLDER" "$OWN" "$VOL" "$AA"
removals fail "no ~/.cyfr line where it is there" "$P" "$O" "$FOLDER" "$VOL" "$AA"
removals fail "no folder line" "$P" "$O" "$OWN" "$VOL" "$AA"
removals fail "the folder's line without sudo" "$P" "$O" "    rm -rf -- '$F'" "$OWN" "$VOL" "$AA"
removals fail "the folder's line for another folder" "$P" "$O" "    sudo rm -rf -- '/home/proof'" "$OWN" "$VOL" "$AA"
removals fail "~/.cyfr's line for the device key alone" "$P" "$O" "$FOLDER" "    rm -rf -- '$O/device'" "$VOL" "$AA"
removals fail "the folder's line twice" "$P" "$O" "$FOLDER" "$FOLDER" "$OWN" "$VOL" "$AA"
removals fail "~/.cyfr's line twice" "$P" "$O" "$FOLDER" "$OWN" "$OWN" "$VOL" "$AA"
removals fail "+ sudo rm of the device key in a variable" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" '    sudo rm -r "$HOME/.cyfr/device"'
removals fail "+ find -delete of the folder" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "    find /home/proof/cyfr -delete"
removals fail "+ unlink the settings" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "    unlink /home/proof/.cyfr/config.json"
removals fail "+ shred -u the device key" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "    shred -u /home/proof/.cyfr/device/key"
removals fail "+ rm -rf appended to the volumes' line" "$P" "$O" "$FOLDER" "$OWN" "$VOL && rm -rf /home/proof" "$AA"
removals fail "+ rm -rf appended to the profile's line" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA; rm -rf /home/proof"
removals fail "+ a sentence: To remove the rest, run rm -rf ~" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "  To remove the rest, run rm -rf /home/proof"
removals fail "+ rm -rf at no indent" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "rm -rf /home/proof"
removals fail "+ rm -rf indented six spaces" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "      rm -rf /home/proof"
removals fail "+ a tab-indented rm -rf" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "	rm -rf /home/proof"
removals fail "the volumes' line twice" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$VOL" "$AA"
removals fail "the profile's line twice" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "$AA"
removals fail "no profile line" "$P" "$O" "$FOLDER" "$OWN" "$VOL"
removals fail "no volumes' line" "$P" "$O" "$FOLDER" "$OWN" "$AA"
removals fail "a profile .env names outside the product's shape" "../../home/proof" "$O" "$FOLDER" "$OWN" "$VOL" \
  "    sudo sh -c 'apparmor_parser -R /etc/apparmor.d/../../home/proof && rm /etc/apparmor.d/../../home/proof'"
removals fail "an empty profile" "" "$O" "$FOLDER" "$OWN" "$VOL" "$AA"

printf 'one\0CYFR is running.\0Join it? (yes/no)\0two' >"$dir/program"
# none pass|fail NAME TEXT WORDS...: what says_none reads of TEXT for a program
# that says "CYFR is running." and asks "Join it? (yes/no)".
none() {
  local want=$1 name=$2 got
  printf '%s' "$3" >"$dir/text"
  shift 3
  if says_none "$dir/program" "$dir/text" "$@"; then got=pass; else got=fail; fi
  if [ "$got" = "$want" ]; then echo "ok: $name ($got)"; else echo "FAIL: $name: read $got, want $want"; failed=1; fi
}
none pass "words the program has, and the text has not" "CYFR is stopped." "CYFR is running." "(yes/no)"
none fail "the last of the words in the text" "Join it? (yes/no) [no]: " "CYFR is running." "(yes/no)"
none fail "words the program says no more" "CYFR is stopped." "(yes/no)" "Shall it join?"
none fail "a text that is empty" "" "(yes/no)"
none fail "no words at all" "CYFR is stopped."
if says_none "$dir/program" "$dir/no-text" "(yes/no)" 2>/dev/null; then echo "FAIL: a text that is not there: read pass"; failed=1; else echo "ok: a text that is not there (fail)"; fi
exit "$failed"
