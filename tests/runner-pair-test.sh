#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/runner.sh pair and scripts/locus-bins.sh pair, the real scripts
# over this checkout's sources, against pairs in scratch folders
# (CARGO_TARGET_DIR and LOCUS_BINS_DIR, which they honour), never the
# checkout's own: a binary that is not there is refused as not built, one
# whose stamp is not the checkout's is refused as stale, and only binaries
# whose stamps are the checkout's are named. It needs sha256sum and no
# build: each binary is a stand-in, since the guards read its mode and its
# stamp alone.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-runner-pair-test.XXXXXX") || exit 1
S=$(cd "$S" && pwd -P)
trap 'rm -rf "$S"' EXIT

release="$S/runner-release"
mkdir -p "$release"

case_name=
fail() { echo "FAIL: $case_name: $*" >&2; exit 1; }
begin() { case_name=$1; echo "case $case_name"; }

# The script's answer for the scratch pair: its status, what it printed
# and what it said.
pair() {
  status=0
  out=$(CARGO_TARGET_DIR="$S" "$root/scripts/runner.sh" pair 2>"$S/said") || status=$?
  said=$(cat "$S/said")
}

want=$("$root/scripts/runner.sh" stamp) || { echo "FAIL: the checkout's stamp: $?" >&2; exit 1; }
[ "${#want}" = 64 ] || { echo "FAIL: the checkout's stamp is not a SHA-256: $want" >&2; exit 1; }

begin "a binary that is not there is not built"
pair
[ "$status" = 1 ] && [ -z "$out" ] || fail "status $status, printed '$out'"
[ "$said" = "runner: $release/cyfr-runner is not built (scripts/runner.sh build)" ] || fail "said: $said"

printf '#!/bin/sh\nexit 0\n' >"$release/cyfr-runner"
chmod 0755 "$release/cyfr-runner"

begin "a binary without its stamp is stale"
pair
[ "$status" = 1 ] && [ -z "$out" ] || fail "status $status, printed '$out'"
[ "$said" = "runner: $release/cyfr-runner is stale: its stamp is not the checkout's (scripts/runner.sh build)" ] ||
  fail "said: $said"

begin "a stamp one digit off the checkout's is stale"
printf '%s\n' "${want%?}$( [ "${want: -1}" = 0 ] && echo 1 || echo 0)" >"$release/cyfr-runner.stamp"
pair
[ "$status" = 1 ] && [ -z "$out" ] || fail "status $status, printed '$out'"
grep -qF "is stale: its stamp is not the checkout's" <<<"$said" || fail "said: $said"

begin "the checkout's stamp names the pair"
printf '%s\n' "$want" >"$release/cyfr-runner.stamp"
pair
[ "$status" = 0 ] && [ "$out" = "$release/cyfr-runner" ] && [ -z "$said" ] ||
  fail "status $status, printed '$out', said '$said'"

begin "a binary that is not executable is not built"
chmod 0644 "$release/cyfr-runner"
pair
[ "$status" = 1 ] && [ -z "$out" ] || fail "status $status, printed '$out'"
grep -qF "is not built" <<<"$said" || fail "said: $said"

# locus-bins.sh pair: the runner's pair as runner.sh pair reads it, then
# the test build of the runtime role beside its own stamp.
chmod 0755 "$release/cyfr-runner"
bins="$S/bins"
mkdir -p "$bins"
role="$bins/cyfr-locus-test"
bins_pair() {
  status=0
  out=$(CARGO_TARGET_DIR="$S" LOCUS_BINS_DIR="$bins" "$root/scripts/locus-bins.sh" pair 2>"$S/said") || status=$?
  said=$(cat "$S/said")
}
role_want=$("$root/scripts/locus-bins.sh" stamp) || { echo "FAIL: the role's stamp: $?" >&2; exit 1; }
[ "${#role_want}" = 64 ] && [ "$role_want" != "$want" ] || { echo "FAIL: the role's stamp: $role_want" >&2; exit 1; }

begin "a role that is not there is not built"
bins_pair
[ "$status" = 1 ] && [ -z "$out" ] || fail "status $status, printed '$out'"
[ "$said" = "locus-bins: $role is not built (scripts/locus-bins.sh build)" ] || fail "said: $said"

begin "a role whose stamp is the runner's is stale"
printf '#!/bin/sh\nexit 0\n' >"$role"
chmod 0755 "$role"
printf '%s\n' "$want" >"$role.stamp"
bins_pair
[ "$status" = 1 ] && [ -z "$out" ] || fail "status $status, printed '$out'"
[ "$said" = "locus-bins: $role is stale: its stamp is not the checkout's (scripts/locus-bins.sh build)" ] ||
  fail "said: $said"

begin "the checkout's stamps name the runner, then the role"
printf '%s\n' "$role_want" >"$role.stamp"
bins_pair
[ "$status" = 0 ] && [ "$out" = "$release/cyfr-runner"$'\n'"$role" ] && [ -z "$said" ] ||
  fail "status $status, printed '$out', said '$said'"

begin "a stale runner refuses the bins whatever the role"
printf '%s\n' "$role_want" >"$release/cyfr-runner.stamp"
bins_pair
[ "$status" = 1 ] && [ -z "$out" ] || fail "status $status, printed '$out'"
grep -qF "runner: $release/cyfr-runner is stale" <<<"$said" || fail "said: $said"

echo "runner-pair-test: every case passed"
