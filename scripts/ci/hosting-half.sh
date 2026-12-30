#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Test one half of the hosting daemon's packages, so that two machines share them:
#   scripts/ci/hosting-half.sh moves|rest race|root
#
# `moves` are the two packages of homes that go from one node to another or are taken over:
# hundreds of cases, each with nodes and homes of its own, which take longer than all others
# together. `rest` is every other package there is, so that none is in neither half.
#
# `race` is as whoever runs it, with the race detector. `root` is as root: only root gives each home
# users of its own, and only there is it seen that none of them reads what is another's. Of the rest
# that is of the packages that start homes.
#
# Exit go's status, 64 on usage.
set -euo pipefail

usage() { echo "usage: $0 moves|rest race|root" >&2; exit 64; }

[ "$#" -eq 2 ] || usage
cd "$(dirname "${BASH_SOURCE[0]}")/../../enterprise"
moves=(./internal/transfer ./internal/standby)
case "$1/$2" in
  moves/race | moves/root) packages=("${moves[@]}") ;;
  rest/race)
    theirs="$(go list "${moves[@]}")"
    mapfile -t packages < <(go list ./... | grep -vxF "$theirs")
    ;;
  rest/root) packages=(./internal/{homes,locusdir,witness,place}/... ./test/...) ;;
  *) usage ;;
esac
# A case of a move waits half of its time for what its nodes do next: more of them run beside each
# other than there are processors. That is all that a machine does, so the two packages come one after
# the other: beside each other both take longer.
at_once=()
[ "$1" = rest ] || at_once=(-p 1 -parallel "$(($(nproc) * 2))")
case "$2" in
  race) exec go test -race -count=1 "${at_once[@]}" "${packages[@]}" ;;
  root) exec sudo env "PATH=$PATH" "GOMODCACHE=$(go env GOMODCACHE)" "GOCACHE=$(go env GOCACHE)" go test -count=1 "${at_once[@]}" "${packages[@]}" ;;
esac
