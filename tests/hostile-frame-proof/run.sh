#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The frame sandbox containment proof (README.md): the proof's tinctures
# (tinctures/) published into a signed-in person's athanor of a `cyfr`
# release started as the browser harness starts one
# (tests/browser/harness.sh), and the probe opened from the Prism shell in
# every browser of the harness's matrix (proof.mjs).
#
# The proof's prompt over a malicious fullscreen frame asks the server for
# its part through the output directory (`ask-N.json`): this script has
# another session of the person ask for a sensitive change
# (`confirmation`), and answers `answer-N.json`.
#
# Usage: tests/hostile-frame-proof/run.sh
# Writes containment-proof.json and containment-proof.md into PROOF_OUT
# (default: the scratch directory, kept with RELEASE_BOOT_KEEP=1). Set
# RELEASE_BOOT_SKIP_BUILD=1 to reuse a release a previous run built.
set -euo pipefail

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-containment-proof-XXXXXX")"
# shellcheck source=../release-boot/release.sh
source "$(cd "$(dirname "$0")" && pwd)/../release-boot/release.sh"
# shellcheck source=../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"
HERE="$ROOT/tests/hostile-frame-proof"
OUT="${PROOF_OUT:-$WORK/out}"
PROOF_PID=""

# The scratch directory holds the run's keys, so it goes even when a stop
# fails. `server_stop` ends in `fail`, an `exit`, when a listener outlives
# its stop, and an exit inside this trap would end it before the removal,
# so the stop runs in a subshell, whose exit ends only that subshell; the
# stop's failure still fails the run. The asks and answers go on every
# exit, a kept or outside PROOF_OUT included; the record stays.
cleanup() {
  local code=$?
  [ -n "$PROOF_PID" ] && kill "$PROOF_PID" 2>/dev/null || true
  stop_proof_container
  rm -f "$OUT"/ask-* "$OUT"/answer-*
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

step "publishing the probe and its neighbour"
person="$(server_fixture "$CELL" person containment-proof)"
[ -n "$person" ] || fail "the fixture signed nobody in"
user_id="$(field "$person" user_id)"
segment="$(field "$person" segment)"
token="$(field "$person" token)"
cookie="$(browser_cookie "$CELL" "$token")"
browser_picker_layout "$CELL" "$token"

server_fixture "$CELL" tincture "$user_id" "$HERE/tinctures/containment-probe" containment-probe private >/dev/null
server_fixture "$CELL" tincture "$user_id" "$HERE/tinctures/containment-neighbour" containment-neighbour private >/dev/null

status="$(curl -s -m 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$(cell_port "$CELL")/t/$segment/local/containment-probe")"
[ "$status" = 404 ] || fail "the probe's /t/ address answered $status"

step "a file of the person's at the download route (the session_image attempt)"
# A 1x1 PNG, written as the Files page writes one (`file.write`).
png='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='
written="$(server_fixture "$CELL" console "$token" file/write \
  "{\"path\":\"data/reports/session-image.png\",\"content\":\"$png\",\"encoding\":\"base64\"}")"
printf '%s' "$written" | grep -q '"ok"' || fail "the person's image was not written: $written"

step "a frame that connects to one origin, lists files and sends to it"
server_fixture "$CELL" tincture "$user_id" "$HERE/tinctures/declared-origin-probe" declared-origin-probe private >/dev/null

step "the malicious fullscreen frame"
server_fixture "$CELL" tincture "$user_id" "$HERE/tinctures/fullscreen-probe" fullscreen-probe private >/dev/null
# Another session of the same person: the client that asks for a change.
other="$(server_fixture "$CELL" person containment-proof)"
other_token="$(field "$other" token)"
[ -n "$other_token" ] || fail "the fixture opened no second session"

# Each step the proof asks for (harness.sh `answer_asks`).
answer_ask() {
  local ask="$1" id="$2" op answer
  op="$(asked "$ask" op)"
  case "$op" in
    confirmation)
      answer="$(server_fixture "$CELL" console "$other_token" vault/create \
        "{\"name\":\"asked-over-a-frame-$id\",\"kind\":\"api_key\",\"fields\":{\"API_KEY\":\"not-shown-$id\"},\"destination\":{\"hosts\":[\"fixture.test\"]}}")"
      printf '%s' "$answer" | grep -q confirmation_required ||
        fail "the second session's change did not wait for a confirmation: $answer"
      ANSWER='{"ok":"asked"}'
      ;;
    *) fail "the proof asked for '$op', which this script does not do" ;;
  esac
}

step "the containment proof in $PLAYWRIGHT_IMAGE"
mkdir -p "$OUT"
rm -f "$OUT"/ask-* "$OUT"/answer-*
playwright_run hostile-frame-proof proof.mjs "$segment" "$cookie" /out &
PROOF_PID=$!
proof_await answer_ask

echo "the record: $OUT/containment-proof.json and $OUT/containment-proof.md"
exit "$PROOF_STATUS"
