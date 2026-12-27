# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The V2 install proof's readings of what `cyfr` prints and lays down
# (run-v2.sh; printed-v2-test.sh holds each to made-up text):
#
#   setup_token ADDRESS
#       The token of the setup link that the text on standard input gives for
#       the CYFR at ADDRESS, by `cyfr up`'s sentence for whoever sits at this
#       machine (setupNext, apps/codex/cmd/lifecycle.go). Exits 1, printing
#       nothing, unless the text has exactly one setup link and it is there.
#   links_redacted
#       Standard input with the token of every setup link in it taken out,
#       whatever stands around the link: what a kept transcript has of it.
#   stack_image REPOSITORY COMPOSE
#       The one reference by which the services of the compose file COMPOSE
#       name REPOSITORY, which has a version and a digest. Exits 1 where they
#       name none, one without either, or two.

setup_token() {
  local text links
  text=$(cat)
  links=$(printf '%s\n' "$text" | grep -oE '/setup#[0-9a-f]*') || return 1
  [[ "$links" =~ ^/setup#([0-9a-f]{64})$ ]] || return 1
  printf '%s\n' "$text" | grep -qxF "Open $1$links to set up its first person." || return 1
  printf '%s\n' "${links#/setup#}"
}

links_redacted() { sed -E 's|(/setup#)[0-9a-f]+|\1<the token>|g'; }

stack_image() {
  local named
  named=$(sed -nE "s|^[[:space:]]*image:[[:space:]]*($1[:@][^[:space:]]*)[[:space:]]*\$|\1|p" "$2" | sort -u)
  [[ "$named" =~ ^[^[:space:]@]+:[^[:space:]@:]+@sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$named"
}
