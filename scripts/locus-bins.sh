#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Build or name Locus's test binaries, which the core's suite runs the
# runtime role as (apps/cyfr/test/support/runtime_service.ex):
#   scripts/locus-bins.sh build   the runner's pair (scripts/runner.sh build)
#                                 where it is missing or stale, then the test
#                                 build of cyfr-locus, its runtime role with
#                                 the direct launcher (the directlaunch build
#                                 tag, which no shipped binary carries), and
#                                 its stamp beside it, where they are missing
#                                 or stale; prints both binaries' paths
#   scripts/locus-bins.sh stamp   prints the stamp of the role's sources
#   scripts/locus-bins.sh pair    prints the runner's path, then the role's,
#                                 when both are there and each stamp is the
#                                 checkout's; exit 1, saying which is missing
#                                 or stale and why, otherwise
#
# The role's stamp is the one hash of everything it is built from: the
# SHA-256 of the list of SHA-256 sums of every file under apps/locus/keeper
# but its tests (*_test.go), sorted by path from the checkout's root.
# `build` writes it, as it stood when the build began, to
# cyfr-locus-test.stamp beside the binary, so a source changed during the
# build leaves the pair stale. The role is built into _build/locus-bins
# unless LOCUS_BINS_DIR names another folder; the runner's pair is
# scripts/runner.sh's. stage-deps.sh builds what is missing or stale before
# a test row, the core's test helper refuses a stale pair, and test.yml's
# locus-bins job runs build and uploads the four files.
#
# Exit 0 when every step passed, cargo's or go's status at the first that
# failed, 1 for a binary missing or stale, 64 on usage, 69 without go (for
# build) or sha256sum.
set -uo pipefail
usage() { echo "usage: $0 build|stamp|pair" >&2; exit 64; }
[ "$#" -eq 1 ] || usage
root=$(cd "$(dirname "$0")/.." && pwd -P) || exit 1
dir=${LOCUS_BINS_DIR:-$root/_build/locus-bins}
role=$dir/cyfr-locus-test
stamp() {
  command -v sha256sum >/dev/null || { echo "locus-bins: no sha256sum on PATH (coreutils)" >&2; return 69; }
  (cd "$root" && find apps/locus/keeper -type f ! -name '*_test.go' -print0 |
    LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
}
# The role's pair: 0 when it is there and its stamp is $1, else 1, saying why.
role_pair() {
  [ -x "$role" ] || { echo "locus-bins: $role is not built (scripts/locus-bins.sh build)" >&2; return 1; }
  [ "$(cat "$role.stamp" 2>/dev/null)" = "$1" ] ||
    { echo "locus-bins: $role is stale: its stamp is not the checkout's (scripts/locus-bins.sh build)" >&2; return 1; }
}
case "$1" in
  stamp) stamp ;;
  pair)
    runner=$("$root/scripts/runner.sh" pair) || exit
    want=$(stamp) || exit
    role_pair "$want" || exit
    printf '%s\n%s\n' "$runner" "$role"
    ;;
  build)
    runner=$("$root/scripts/runner.sh" pair 2>/dev/null) || runner=$("$root/scripts/runner.sh" build) || exit
    built=$(stamp) || exit
    if ! role_pair "$built" 2>/dev/null; then
      command -v go >/dev/null || { echo "locus-bins: no go on PATH (CONTRIBUTING.md names the Go toolchain)" >&2; exit 69; }
      mkdir -p "$dir" || exit
      (cd "$root/apps/locus/keeper" && go build -tags directlaunch -trimpath -o "$role.new" .) || exit
      mv -f "$role.new" "$role" || exit
      printf '%s\n' "$built" >"$role.stamp" || exit
    fi
    printf '%s\n%s\n' "$runner" "$role"
    ;;
  *) usage ;;
esac
