# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# Which published release the install proof has the guest install, sourced by
# run.sh and published-test.sh.

# published_release FUNCTIONS: the release the bare install line takes, as
# FUNCTIONS, the install script without its last line, resolves it. While
# GitHub's listing is the empty list no release is published yet: it prints
# nothing and answers 0. Any other listing it takes none from answers 1: one
# that is not read, or that holds a release the install line cannot take.
published_release() {
  local listed
  sh -c '. "$1"; unset CYFR_VERSION; resolve_version' sh "$1" && return 0
  listed=$(sh -c '. "$1"; release_curl -fsSL "https://api.github.com/repos/$GITHUB_REPO/releases?per_page=1"' sh "$1") || return 1
  [ "$(printf '%s' "$listed" | tr -d ' \t\r\n')" = "[]" ]
}
