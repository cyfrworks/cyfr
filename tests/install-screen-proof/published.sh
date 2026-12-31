# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# Which published release the install proof has the guest install, sourced by
# run.sh and published-test.sh.

# published_release FUNCTIONS KEPT: the release the bare install line takes, as
# FUNCTIONS, the install script without its last line, resolves it. The first
# answer it is given, page 1 of GitHub's listing, is kept in the empty folder
# KEPT as it came. Where the installer takes no release, and that answer came
# whole and is the empty list, no release is published yet: it prints nothing
# and answers 0. Every other failure of the installer's is its own, and answers
# 1: GitHub is asked nothing but what the installer asks.
published_release() {
  # The installer's curl is this function, by which the first answer is kept.
  sh -c '. "$1"
    kept=$2
    curl() {
      if [ -e "$kept/first" ]; then command curl "$@"; return; fi
      command curl "$@" >"$kept/first" || return
      : >"$kept/whole"
      cat "$kept/first"
    }
    unset CYFR_VERSION
    resolve_version' sh "$1" "$2" && return 0
  # Read as bytes: a shell variable would lose some.
  [ -e "$2/whole" ] && LC_ALL=C tr -d ' \t\r\n' <"$2/first" | cmp -s - <(printf '[]')
}
