#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/lib/image-pin.sh against Dockerfiles of this test's, and this
# checkout for a second copy of a pin that a Dockerfile of what ships has.
# It needs git and Node, and no Docker.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-image-pin-test.XXXXXX")
trap 'rm -rf "$S"' EXIT

case_name=
fail() { echo "FAIL: $case_name: $*" >&2; exit 1; }
begin() { case_name=$1; echo "case $case_name"; }

mkdir -p "$S/scripts/lib"
cp "$root/scripts/lib/image-pin.sh" "$S/scripts/lib/"
one=$(printf '1%.0s' {1..64}) other=$(printf '2%.0s' {1..64})
# asks NAME LINE...: what it says of that image in a Dockerfile of these lines.
asks() {
  local name=$1
  shift
  printf '%s\n' "$@" >"$S/Dockerfile"
  code=0
  out=$("$S/scripts/lib/image-pin.sh" Dockerfile "$name" 2>"$S/err") || code=$?
}

begin 'an image that one or more stages begin from, whatever else is there'
asks debian "# FROM debian:old@sha256:$other" "FROM debian:trixie-slim@sha256:$one AS runner" "FROM golang:1-alpine@sha256:$other" "FROM debian:trixie-slim@sha256:$one"
[ "$code:$out" = "0:debian:trixie-slim@sha256:$one" ] || fail "$code: $out"

begin 'none, one without a digest and two that differ are refused'
asks node "FROM debian:trixie-slim@sha256:$one"
[ "$code:$out" = 65: ] || fail "none: $code: $out"
asks node 'FROM node:26-slim'
[ "$code:$out" = 65: ] || fail "no digest: $code: $out"
asks node "FROM node:26-slim@sha256:$one" "FROM node:26-slim@sha256:$other"
[ "$code:$out" = 65: ] || fail "two: $code: $out"

begin "the proofs of the app, which run where no Docker is too, ask for no image as they are loaded"
node=$(node -p process.execPath)
PATH=/nowhere "$node" --input-type=module -e 'await import(process.argv[1])' "$root/tests/slice-proof/stack.mjs" 2>"$S/err" ||
  fail "tests/slice-proof/stack.mjs does not load without a shell: $(cat "$S/err")"

begin "no script has a pin of its own of an image that CYFR's Dockerfiles begin from"
cd "$root"
# What gives a new home its folders goes out in the release beside no
# Dockerfile, so its copy is held to the one here.
busybox=$(scripts/lib/image-pin.sh Dockerfile busybox)
grep -qF "  $busybox \\" scripts/prepare-home.sh || fail "scripts/prepare-home.sh does not name $busybox"
copies=$(git grep -nE '(^|[^a-z0-9./-])(busybox|debian|golang|node|rust):([0-9][a-z0-9._-]*-|[a-z]+-slim|latest)' -- \
  'scripts/*.sh' 'tests/*.sh' 'tests/*.py' 'tests/*.mjs' 'crates/*.py' \
  ':!scripts/prepare-home.sh' ':!tests/image-pin-test.sh') || [ "$?" -eq 1 ] || fail 'the checkout could not be read'
# What a comment says is no pin.
copies=$(grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|//)' <<<"$copies") || :
[ -z "$copies" ] || fail "$copies"

echo 'image pin tests passed'
