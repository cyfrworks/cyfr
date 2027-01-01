# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The install proof's readings of what `cyfr` prints and lays down (run.sh;
# printed-test.sh holds each to made-up text):
#
#   setup_token ADDRESS
#       The token of the setup link that the text on standard input gives for
#       the CYFR at ADDRESS, by `cyfr up`'s sentence for whoever sits at this
#       machine (setupNext, apps/codex/cmd/lifecycle.go). Exits 1, printing
#       nothing, unless the text has exactly one setup link and it is there.
#   link_first ADDRESS
#       Whether the first thing that the text on standard input gives to open at
#       ADDRESS is its setup link: nothing else there lets anybody in before.
#   links_redacted
#       Standard input with the token of every setup link in it taken out,
#       whatever stands around the link: what a kept transcript has of it.
#   stack_image REPOSITORY COMPOSE
#       The one reference by which the services of the compose file COMPOSE
#       name REPOSITORY, which has a version and a digest. Exits 1 where they
#       name none, one without either, or two.
#   printed_removals TRANSCRIPT PROFILE FOLDER OWN
#       Whether the commands TRANSCRIPT, `cyfr uninstall`'s, prints for a
#       person to run, its only lines indented four spaces, are exactly these,
#       each once: the removal of CYFR's folder FOLDER as root (its data is the
#       containers' users'); the removal of this program's folder for the
#       account OWN where it is not empty, which the run passes when that
#       folder is still there; the removal of the stack's volumes, every name
#       quoted alone; and the removal of the AppArmor profile PROFILE, whose
#       name is the product's shape (cyfr-locus- and twelve hex digits), which
#       the first run installed as root under /etc/apparmor.d. The
#       transcript's lines holding the word rm are those alone, so no removal
#       is said in a sentence or at another indent either, and no printed
#       command removes anything else of the person's, however it is written
#       (rm, find -delete, unlink, shred) or wherever it is printed.
#   says_none PROGRAM TEXT WORDS...
#       Whether the file TEXT has none of the WORDS, each of which the program
#       PROGRAM has in it to say. Words that it says no more fail too: that a
#       text lacks those shows nothing.

setup_token() {
  local text links
  text=$(cat)
  links=$(printf '%s\n' "$text" | grep -oE '/setup#[0-9a-f]*') || return 1
  [[ "$links" =~ ^/setup#([0-9a-f]{64})$ ]] || return 1
  grep -qxF "Open $1$links to set up its first administrator." <<<"$text" || return 1
  printf '%s\n' "${links#/setup#}"
}

link_first() {
  [[ "$(grep -m1 -oE "$1/[^ ]*")" == "$1/setup#"* ]]
}

links_redacted() { sed -E 's|(/setup#)[0-9a-f]+|\1<the token>|g'; }

stack_image() {
  local named
  named=$(sed -nE "s|^[[:space:]]*image:[[:space:]]*($1[:@][^[:space:]]*)[[:space:]]*\$|\1|p" "$2" | sort -u)
  [[ "$named" =~ ^[^[:space:]@]+:[^[:space:]@:]+@sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$named"
}

printed_removals() {
  local transcript=$1 profile=$2 folder=$3 own=$4 printed removing target count=3
  [[ "$profile" =~ ^cyfr-locus-[0-9a-f]{12}$ ]] || return 1
  [[ "$folder" = /* && "$folder" != *"'"* ]] || return 1
  target="/etc/apparmor.d/$profile"
  printed=$(grep -E '^    [^ ]' "$transcript") || return 1
  removing=$(grep -w rm "$transcript")
  printed_once() { [ "$(printf '%s\n' "$printed" | grep -cxF -- "$1")" = 1 ]; }
  if [ -n "$own" ]; then
    [[ "$own" = /* && "$own" != *"'"* ]] || return 1
    count=$((count + 1))
    printed_once "    rm -rf -- '$own'" || return 1
  fi
  [ "$removing" = "$printed" ] &&
    [ "$(printf '%s\n' "$printed" | wc -l)" = "$count" ] &&
    printed_once "    sudo rm -rf -- '$folder'" &&
    [ "$(printf '%s\n' "$printed" | grep -cE "^    docker volume rm '[A-Za-z0-9_.-]+'( '[A-Za-z0-9_.-]+')*$")" = 1 ] &&
    printed_once "    sudo sh -c 'apparmor_parser -R $target && rm $target'"
}

says_none() {
  local program=$1 text words
  text=$(cat "$2") || return 1
  shift 2
  [ -n "$text" ] && [ "$#" -gt 0 ] || return 1
  for words in "$@"; do
    grep -qaF -- "$words" "$program" && ! grep -qF -- "$words" <<<"$text" || return 1
  done
}
