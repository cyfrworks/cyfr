#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# removals.sh's printed_removals over made-up uninstall transcripts: the
# product's printed commands pass (the folder's, ~/.cyfr's where it is still
# there, the volumes' and the profile's), and any other printed removal,
# however written, a command twice, one missing, ~/.cyfr's printed where it
# is gone, or a profile of another shape fails. Exits 0 when every case is
# read as it should be.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=removals.sh
. "$HERE/removals.sh"
P=cyfr-locus-0123456789ab
F=/home/proof/cyfr
O=/home/proof/.cyfr
FOLDER="    sudo rm -rf -- '$F'"
OWN="    rm -rf -- '$O'"
VOL="    docker volume rm 'cyfr_guard-control' 'cyfr_guest' 'cyfr_homes'"
AA="    sudo sh -c 'apparmor_parser -R /etc/apparmor.d/$P && rm /etc/apparmor.d/$P'"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
failed=0
# expect pass|fail NAME PROFILE OWN LINE...: the transcript is uninstall's
# words around LINE..., each printed command among them, read for the
# folder F and this program's folder for the account OWN.
expect() {
  local want=$1 name=$2 profile=$3 own=$4 got
  shift 4
  printf '%s\n' "cyfr uninstall removes:" "  the CYFR app, the package cyfr-desktop" "CYFR is uninstalled. Left as they were:" \
    "  the stack's volumes, which this command removes:" "$@" >"$dir/transcript"
  if printed_removals "$dir/transcript" "$profile" "$F" "$own"; then got=pass; else got=fail; fi
  if [ "$got" = "$want" ]; then echo "ok: $name ($got)"; else echo "FAIL: $name: read $got, want $want"; failed=1; fi
}
expect pass "the product's four lines" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA"
expect pass "the product's three lines, ~/.cyfr gone" "$P" "" "$FOLDER" "$VOL" "$AA"
expect fail "~/.cyfr's line where it is gone" "$P" "" "$FOLDER" "$OWN" "$VOL" "$AA"
expect fail "no ~/.cyfr line where it is there" "$P" "$O" "$FOLDER" "$VOL" "$AA"
expect fail "no folder line" "$P" "$O" "$OWN" "$VOL" "$AA"
expect fail "the folder's line without sudo" "$P" "$O" "    rm -rf -- '$F'" "$OWN" "$VOL" "$AA"
expect fail "the folder's line for another folder" "$P" "$O" "    sudo rm -rf -- '/home/proof'" "$OWN" "$VOL" "$AA"
expect fail "~/.cyfr's line for the device key alone" "$P" "$O" "$FOLDER" "    rm -rf -- '$O/device'" "$VOL" "$AA"
expect fail "the folder's line twice" "$P" "$O" "$FOLDER" "$FOLDER" "$OWN" "$VOL" "$AA"
expect fail "~/.cyfr's line twice" "$P" "$O" "$FOLDER" "$OWN" "$OWN" "$VOL" "$AA"
expect fail "+ sudo rm of the device key in a variable" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" '    sudo rm -r "$HOME/.cyfr/device"'
expect fail "+ find -delete of the folder" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "    find /home/proof/cyfr -delete"
expect fail "+ unlink the settings" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "    unlink /home/proof/.cyfr/config.json"
expect fail "+ shred -u the device key" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "    shred -u /home/proof/.cyfr/device/key"
expect fail "+ rm -rf appended to the volumes' line" "$P" "$O" "$FOLDER" "$OWN" "$VOL && rm -rf /home/proof" "$AA"
expect fail "+ rm -rf appended to the profile's line" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA; rm -rf /home/proof"
expect fail "+ a sentence: To remove the rest, run rm -rf ~" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "  To remove the rest, run rm -rf /home/proof"
expect fail "+ rm -rf at no indent" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "rm -rf /home/proof"
expect fail "+ rm -rf indented six spaces" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "      rm -rf /home/proof"
expect fail "+ a tab-indented rm -rf" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "	rm -rf /home/proof"
expect fail "the volumes' line twice" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$VOL" "$AA"
expect fail "the profile's line twice" "$P" "$O" "$FOLDER" "$OWN" "$VOL" "$AA" "$AA"
expect fail "no profile line" "$P" "$O" "$FOLDER" "$OWN" "$VOL"
expect fail "no volumes' line" "$P" "$O" "$FOLDER" "$OWN" "$AA"
expect fail "a profile .env names outside the product's shape" "../../home/proof" "$O" "$FOLDER" "$OWN" "$VOL" \
  "    sudo sh -c 'apparmor_parser -R /etc/apparmor.d/../../home/proof && rm /etc/apparmor.d/../../home/proof'"
expect fail "an empty profile" "" "$O" "$FOLDER" "$OWN" "$VOL" "$AA"
exit "$failed"
