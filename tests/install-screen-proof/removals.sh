# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The install proof's reading of what `cyfr uninstall` prints for a person
# to run (run.sh's uninstall step; removals-test.sh holds it to made-up
# transcripts):
#
#   printed_removals TRANSCRIPT PROFILE FOLDER OWN DATA
#       Whether the commands TRANSCRIPT prints, its only lines indented
#       four spaces, are exactly these, each once: the removal of CYFR's
#       folder FOLDER as root (its data is the containers' user's); the
#       removal of this program's folder for the account OWN and of the CYFR
#       app's own DATA, each where it is not empty, which the run passes when
#       that folder is still there; the removal of the stack's volumes, every name quoted alone; and the
#       removal of the AppArmor profile PROFILE, whose name is the
#       product's shape (cyfr-locus- and twelve hex digits), which the
#       first run installed as root under /etc/apparmor.d. The transcript's
#       lines holding the word rm are those alone, so no removal is said in
#       a sentence or at another indent either, and no printed command
#       removes anything else of the person's, however it is written (rm,
#       find -delete, unlink, shred) or wherever it is printed.

printed_removals() {
  local transcript=$1 profile=$2 folder=$3 own=$4 data=$5 printed removing target kept count=3
  [[ "$profile" =~ ^cyfr-locus-[0-9a-f]{12}$ ]] || return 1
  [[ "$folder" = /* && "$folder" != *"'"* ]] || return 1
  target="/etc/apparmor.d/$profile"
  printed=$(grep -E '^    [^ ]' "$transcript") || return 1
  removing=$(grep -w rm "$transcript")
  printed_once() { [ "$(printf '%s\n' "$printed" | grep -cxF -- "$1")" = 1 ]; }
  for kept in "$own" "$data"; do
    [ -n "$kept" ] || continue
    [[ "$kept" = /* && "$kept" != *"'"* ]] || return 1
    count=$((count + 1))
    printed_once "    rm -rf -- '$kept'" || return 1
  done
  [ "$removing" = "$printed" ] &&
    [ "$(printf '%s\n' "$printed" | wc -l)" = "$count" ] &&
    printed_once "    sudo rm -rf -- '$folder'" &&
    [ "$(printf '%s\n' "$printed" | grep -cE "^    docker volume rm '[A-Za-z0-9_.-]+'( '[A-Za-z0-9_.-]+')*$")" = 1 ] &&
    printed_once "    sudo sh -c 'apparmor_parser -R $target && rm $target'"
}
