#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The browser harness: the `cyfr` release started as tests/release-boot/
# starts one (tests/release-boot/release.sh), on SQLite, with the domain
# address https://cyfr.test (tests/browser/harness.sh), with the two tinctures of
# tests/browser/tinctures/ published in a signed-in person's athanor, and the
# frame-facts experiment (frame-facts.mjs) run against it in every browser the
# official Playwright image ships: the person opens frame-probe from the Prism
# shell, which creates its frame.
#
# Usage: tests/browser/run.sh
# Writes frame-facts.json and frame-facts.md into BROWSER_OUT (default: the
# scratch directory, kept with RELEASE_BOOT_KEEP=1) and prints the table.
# Set RELEASE_BOOT_SKIP_BUILD=1 to reuse a release a previous run built.
# With RELEASE_BOOT_STACK=v2 it is run-v2.sh, whose header says what it shows.
set -euo pipefail

if [ "${RELEASE_BOOT_STACK:-v1}" = v2 ]; then
  exec bash "$(cd "$(dirname "$0")" && pwd)/run-v2.sh" "$@"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-browser-XXXXXX")"
# shellcheck source=../release-boot/release.sh
source "$(cd "$(dirname "$0")" && pwd)/../release-boot/release.sh"
# shellcheck source=harness.sh
source "$ROOT/tests/browser/harness.sh"
HERE="$ROOT/tests/browser"
OUT="${BROWSER_OUT:-$WORK/out}"

# The scratch directory holds the run's keys, so it goes even when a stop
# fails. `server_stop` ends in `fail`, an `exit`, when a listener outlives
# its stop, and an exit inside this trap would end it before the removal,
# so the stop runs in a subshell, whose exit ends only that subshell; the
# stop's failure still fails the run.
cleanup() {
  local code=$?
  ( server_stop ) || [ "$code" -ne 0 ] || code=1
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then
    echo "kept $WORK"
  else
    rm -rf "$WORK"
  fi
  exit "$code"
}
trap cleanup EXIT

release_build
CELL="$WORK/cell"
browser_cell "$CELL"

step "starting the release on a fresh SQLite cell, as https://cyfr.test"
server_start "$CELL"

step "publishing frame-probe and frame-neighbour in a signed-in person's athanor"
person="$(server_fixture "$CELL" person browser-harness)"
[ -n "$person" ] || fail "the fixture signed nobody in"
user_id="$(field "$person" user_id)"
segment="$(field "$person" segment)"
token="$(field "$person" token)"
cookie="$(browser_cookie "$CELL" "$token")"
browser_picker_layout "$CELL" "$token"
server_fixture "$CELL" tincture "$user_id" "$HERE/tinctures/frame-neighbour" frame-neighbour >/dev/null
probe="$(server_fixture "$CELL" tincture "$user_id" "$HERE/tinctures/frame-probe" frame-probe)"
[ -n "$probe" ] || fail "frame-probe was not published"

step "the frame-facts experiment in $PLAYWRIGHT_IMAGE"
playwright_run browser frame-facts.mjs "$segment" "$cookie" /out

echo "the record: $OUT/frame-facts.json and $OUT/frame-facts.md"
