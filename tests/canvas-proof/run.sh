#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The canvas proof (README.md), on SQLite: a `cyfr` release started as the
# browser harness starts one (tests/browser/harness.sh), holding the shipped
# canvas and the proof's tinctures (tinctures/), the canvases written for it
# with `canvas.write` and the feeds bound for them, a signed-in person's
# layout naming their daily thread's canvas, and the workspace threads that
# name the others, driven in every browser of the harness's matrix at one
# viewport (proof.mjs).
#
# What the person does goes through the console's own path and the gate
# (the release fixture's `console`): the layout, a workspace thread's
# arrangement and its archive, `canvas.write`, `feed.bind` and
# `feed.remove`. The feed's source, each fixed result the
# feeds show, each workspace thread Aqua would open and name a canvas
# for, and the cards Aqua would put in a shared thread are the
# proof's own fixture (fixture.exs): no run executes, and no model or
# execution worker is started. A second person, signed in in a browser
# context of their own, sits with the first in the shared threads.
#
# The proof asks for its fixture actions mid-run through the output
# directory (`ask-N.json`, each the command and its non-secret arguments),
# and this script, which holds both session tokens, answers `answer-N.json`.
# Once the proof has written its record, this script looks for every
# credential the run held in it and removes a record that carries one. The
# scan runs, and then the asks and the answers go, on every exit path, an
# early one included.
#
# Usage: CANVAS_PROOF_VIEWPORT=desktop|720x720 \
#          [CANVAS_PROOF_HOST_CLASS=reference|github-hosted] tests/canvas-proof/run.sh
# `desktop` is the PC (1280x900, posture desk) and `720x720` the phone
# (posture hand). The host class chooses the budget the measurement is held
# to (proof.mjs BUDGET_MS); unset, it is `reference`, and any value but the
# two, an empty one included, fails before the cell starts. Writes
# canvas-proof.json and canvas-proof.md into PROOF_OUT (default: the scratch
# directory, kept with RELEASE_BOOT_KEEP=1) and prints the table. Set
# RELEASE_BOOT_SKIP_BUILD=1 to reuse a release a previous run built.
set -euo pipefail

VIEWPORT="${CANVAS_PROOF_VIEWPORT:-}"
case "$VIEWPORT" in
  desktop | 720x720) ;;
  *)
    echo "::error::CANVAS_PROOF_VIEWPORT is desktop or 720x720, not '$VIEWPORT'" >&2
    exit 64
    ;;
esac

HOST_CLASS="${CANVAS_PROOF_HOST_CLASS-reference}"
case "$HOST_CLASS" in
  reference | github-hosted) ;;
  *)
    echo "::error::CANVAS_PROOF_HOST_CLASS is reference or github-hosted, not '$HOST_CLASS'" >&2
    exit 64
    ;;
esac

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-canvas-proof-XXXXXX")"
# shellcheck source=../release-boot/release.sh
source "$(cd "$(dirname "$0")" && pwd)/../release-boot/release.sh"
# shellcheck source=../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"
HERE="$ROOT/tests/canvas-proof"
OUT="${PROOF_OUT:-$WORK/out}"
PROOF_PID=""

# The asks and answers this run wrote into the output directory. An answer
# may hold a bearer the fixture minted, so they go on every exit path, a
# kept output directory's included.
remove_asks() {
  rm -f "$OUT"/ask-* "$OUT"/answer-*
}

# The record carries no credential this run held: either person's session
# token or browser cookie, or a bearer the fixture minted, read from the answers,
# so this runs before they go. A record that carries one is removed, so
# no kept or uploaded output directory holds it, and so is every record
# when an answer cannot be read or parsed, since its bearer is then
# unknown; the answer is 1 if any was removed.
RECORDS_SCANNED=0
scan_records() {
  local record secret bearers found=0
  if ! bearers="$(python3 -c '
import glob, json, sys
for path in glob.glob(sys.argv[1] + "/answer-*.json"):
    answer = json.load(open(path))
    if isinstance(answer, dict) and isinstance(answer.get("bearer"), str):
        print(answer["bearer"])' "$OUT")"; then
    echo "::error::an answer could not be read or parsed, so its bearer is unknown; the records are removed" >&2
    rm -f "$OUT/canvas-proof.json" "$OUT/canvas-proof.md"
    RECORDS_SCANNED=1
    return 1
  fi
  for record in "$OUT/canvas-proof.json" "$OUT/canvas-proof.md"; do
    [ -s "$record" ] || continue
    while IFS= read -r secret; do
      if [ -n "$secret" ] && grep -qF -- "$secret" "$record"; then
        echo "::error::$record carries a credential this run held; it is removed" >&2
        rm -f "$record"
        found=1
        break
      fi
    done <<<"${TOKEN:-}
${cookie:-}
${MEMBER_TOKEN:-}
${member_cookie:-}
$bearers"
  done
  RECORDS_SCANNED=1
  return "$found"
}

# The scratch directory holds the cell's keys and its database, so it goes
# even when a stop fails. `server_stop` ends in `fail`, an `exit`, when a
# listener outlives its stop, and an exit inside this trap would end it
# before the removal, so the stop runs in a subshell, whose exit ends only
# that subshell; the stop's failure still fails the run. Once the proof's
# container is stopped and can write no more, a record an early exit left
# unscanned is scanned, and then the asks and answers go.
cleanup() {
  local code=$?
  [ -n "$PROOF_PID" ] && kill "$PROOF_PID" 2>/dev/null || true
  stop_proof_container
  if [ "$RECORDS_SCANNED" = 0 ] && ! scan_records; then
    [ "$code" -ne 0 ] || code=1
  fi
  remove_asks
  ( server_stop ) || [ "$code" -ne 0 ] || code=1
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then
    echo "kept $WORK"
  else
    rm -rf "$WORK"
  fi
  exit "$code"
}
trap cleanup EXIT
# An interrupt or a stop (heavy-check's deadline among them) ends the run
# through the same cleanup.
trap 'exit 130' INT
trap 'exit 143' TERM

# The proof's own fixture (fixture.exs) inside the server running on CELL,
# as `bin/cyfr rpc`: `$@` are its arguments, and its one JSON line is the
# answer.
# A fixture rpc that never fails the script: a raise answers nothing, and
# the caller sees an empty answer rather than the run exiting (set -e).
canvas_fixture() {
  cell_fixture "$CELL" "$HERE/fixture.exs" CANVAS "$@" 2>>"$CELL/fixture.log" || :
}

# A console call for the person, its answer as the release fixture gives it.
console() { server_fixture "$CELL" console "$TOKEN" "$1" "$2"; }

release_build
CELL="$WORK/cell"
browser_cell "$CELL"

step "starting the release on a fresh SQLite cell, as https://cyfr.test"
server_start "$CELL"

step "the person, the proof's tinctures and the feed's source"
person="$(server_fixture "$CELL" person canvas-proof)"
[ -n "$person" ] || fail "the fixture signed nobody in"
user_id="$(field "$person" user_id)"
segment="$(field "$person" segment)"
TOKEN="$(field "$person" token)"
cookie="$(browser_cookie "$CELL" "$TOKEN")"

# The second person, who sits with the first in the shared threads the
# `kanban_members` and `state_board` steps make, and their own session.
# They install nothing: they hold only what the seed ships every person,
# and nothing of the state board. The first person, the administrator,
# opens the door to them first.
opened="$(console door.switch '{"open":true}')"
printf '%s' "$opened" | grep -q '"ok"' || fail "the door was not opened to the second person: $opened"
member="$(server_fixture "$CELL" person canvas-proof-member)"
[ -n "$member" ] || fail "the fixture signed the second person in for nobody"
member_id="$(field "$member" user_id)"
member_segment="$(field "$member" segment)"
MEMBER_TOKEN="$(field "$member" token)"
member_cookie="$(browser_cookie "$CELL" "$MEMBER_TOKEN")"

# The proof's tinctures: the full-frame tincture and the two canvases the
# proof publishes as pages. The written canvases (markets, measure) go through
# canvas.write below.
for published in \
  "$HERE/tinctures/canvas-full canvas-full" \
  "$HERE/tinctures/canvas-broken canvas-broken" \
  "$HERE/tinctures/canvas-probe canvas-probe" \
  "$HERE/tinctures/state-board state-board"; do
  read -r dir name <<<"$published"
  answer="$(server_fixture "$CELL" tincture "$user_id" "$dir" "$name")"
  printf '%s' "$answer" | grep -q '"entry":"' || fail "$name was not published: $answer"
done

source_answer="$(canvas_fixture source "$TOKEN" candles)"
[ -n "$source_answer" ] || fail "the feed's source was not published"
SOURCE="$(field "$source_answer" reference)"

# The person's feeds, by name: name -> binding id. Binding ids name no
# credential; the proof names a feed by its name, or a binding the fixture
# answered it.
declare -A FEEDS=()

# Bind feed `$1` of the source's function `api#run` at interval `$2` with
# args `$3` and actions `$4`, through the console. Answers the console's
# answer.
bind_feed() {
  console feed.bind "{\"name\":\"$1\",\"label\":\"$5\",\"reference\":\"$SOURCE\",\"function\":\"api#run\",\"args\":$3,\"interval_minutes\":$2,\"actions\":$4}"
}

CANDLE_ACTIONS='[{"name":"buy","label":"Buy","kind":"run","function":"api#run","args":{"trap":false}},{"name":"refresh","label":"Refresh","kind":"refresh"}]'

bound() {
  local answer="$1" name="$2"
  printf '%s' "$answer" | grep -q '"ok"' || fail "feed $name was not bound: $answer"
  printf '%s' "$answer" | python3 -c 'import json, sys; print(json.load(sys.stdin)["ok"]["binding"])'
}

mkdir -p "$OUT"
rm -f "$OUT"/ask-* "$OUT"/answer-* "$OUT/canvas-proof.json" "$OUT/canvas-proof.md"

step "the feed the canvases read, bound through the console"
FEEDS[candles]="$(bound "$(bind_feed candles 60 '{"symbol":"BTC"}' "$CANDLE_ACTIONS" Candles)" candles)"

# A fixed result as the proof gives one: `$1` a feed's name, `$2` its data.
accept_fixed() {
  canvas_fixture accept "$TOKEN" "${FEEDS[$1]}" "$2"
}

candles() {
  python3 - "$1" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
symbol = sys.argv[1]
now = datetime.now(timezone.utc).replace(microsecond=0)
candles = []
price = 42000.0
for i in range(6):
    o = price
    c = price + (35.5 if i % 2 == 0 else -20.25)
    candles.append({"t": (now - timedelta(hours=6 - i)).isoformat().replace("+00:00", "Z"),
                    "o": o, "h": max(o, c) + 12.0, "l": min(o, c) - 9.5, "c": c})
    price = c
print(json.dumps({"symbol": symbol, "price": price, "change": None,
                  "at": now.isoformat().replace("+00:00", "Z"), "candles": candles}))
PY
}

accepted="$(accept_fixed candles "$(candles BTC)")"
printf '%s' "$accepted" | grep -q '"revision"' || fail "no fixed result was accepted for candles: $accepted"

step "the written canvases, through canvas.write"
READS_CANDLES='{"feeds":["candles"]}'
for written in "markets $READS_CANDLES" "measure {}"; do
  read -r canvas desktop <<<"$written"
  answer="$(canvas_fixture write "$TOKEN" "$canvas" "$canvas" "$desktop")"
  printf '%s' "$answer" | grep -q '"ok"' || fail "canvas $canvas was not written: $answer"
done

# The person's layout, version 4, published through the console at the
# revision the layout holds now, read just before: the shell writes the
# layout too, once the daily thread's canvas opens a tincture, so no count
# kept here could know it. The console's answer is left in LAYOUT_ANSWER.
# The proof chooses each layout.
LAYOUT_ANSWER=""
publish_layout() {
  local revision
  revision="$(field "$(console layout.get '{}')" ok revision)"
  LAYOUT_ANSWER="$(console layout.edit "{\"document\":$1,\"revision\":${revision:-0}}")"
}

# Workspace thread `$1`'s arrangement `$2`, written through the console at
# the revision the thread's arrangement holds now, read just before, as the
# layout is: the shell writes it too. The console's answer is left in
# ARRANGE_ANSWER.
ARRANGE_ANSWER=""
arrange_thread() {
  local revision
  revision="$(field "$(console layout.get "{\"thread\":\"$1\"}")" ok revision)"
  ARRANGE_ANSWER="$(console layout.arrange "{\"thread\":\"$1\",\"arrangement\":$2,\"revision\":${revision:-0}}")"
}

binding_of() { python3 -c 'import json, sys; print(json.load(sys.stdin)["ok"]["binding"])'; }

# Each step the proof asks for (harness.sh `answer_asks`, with `null` for
# an answer the fixture left empty). A request carries the command and its
# non-secret arguments; the answer is the fixture's or the console's, which
# name no credential but the bearer `bearer` mints for the policy step,
# which the proof keeps out of its record.
# Answering an ask never fails the run: errexit is off for the body, so a
# refused console call or a parse error leaves an error answer, not an exit.
answer_ask() {
  local ask="$1" op arg binding removed rebound fired restore
  case $- in *e*) restore=1 ;; *) restore=0 ;; esac
  set +e
  op="$(asked "$ask" op)"
  case "$op" in
    write)
      arg="$(asked "$ask" canvas)"
      ANSWER="$(canvas_fixture write "$TOKEN" "$arg" "$(asked "$ask" kind)" "$(asked "$ask" desktop)")"
      ;;
    versions)
      # The proof's canvases are the person's own, asked by name as write
      # takes them; canvas.versions names a canvas by its reference.
      ANSWER="$(console canvas.versions "{\"canvas\":\"t:local.$(asked "$ask" canvas)\"}")"
      ;;
    layout)
      publish_layout "$(asked "$ask" document)"
      ANSWER="$LAYOUT_ANSWER"
      ;;
    thread)
      ANSWER="$(canvas_fixture thread "$TOKEN" "$(asked "$ask" title)" "$(asked "$ask" canvas)")"
      ;;
    arrange)
      arrange_thread "$(asked "$ask" thread)" "$(asked "$ask" arrangement)"
      ANSWER="$ARRANGE_ANSWER"
      ;;
    arrangement)
      ANSWER="$(console layout.get "{\"thread\":\"$(asked "$ask" thread)\"}")"
      ;;
    archive)
      ANSWER="$(console thread.archive "{\"thread\":\"$(asked "$ask" thread)\"}")"
      ;;
    playground)
      ANSWER="$(canvas_fixture playground "$TOKEN" "$(asked "$ask" thread)")"
      ;;
    accept)
      ANSWER="$(accept_fixed "$(asked "$ask" feed)" "$(asked "$ask" data)")"
      ;;
    state)
      ANSWER="$(canvas_fixture state "$TOKEN" "${FEEDS[$(asked "$ask" feed)]}")"
      ;;
    state_of)
      ANSWER="$(canvas_fixture state "$TOKEN" "$(asked "$ask" binding)")"
      ;;
    bearer)
      ANSWER="$(canvas_fixture bearer "$TOKEN" "$(asked "$ask" reference)")"
      ;;
    schedule)
      ANSWER="$(canvas_fixture schedule "$TOKEN" "$(asked "$ask" name)")"
      ;;
    schedule_name)
      ANSWER="$(canvas_fixture schedule_name "$TOKEN" "$(asked "$ask" id)")"
      ;;
    expire)
      ANSWER="$(canvas_fixture expire "$TOKEN")"
      ;;
    questions)
      ANSWER="$(canvas_fixture questions "$TOKEN" "$(asked "$ask" name)")"
      ;;
    question_state)
      ANSWER="$(canvas_fixture question_state "$TOKEN" "$(asked "$ask" refs)")"
      ;;
    questions_end)
      ANSWER="$(canvas_fixture questions_end "$TOKEN" "$(asked "$ask" runs)")"
      ;;
    say)
      ANSWER="$(canvas_fixture say "$TOKEN" "$(asked "$ask" thread)" "$(asked "$ask" text)")"
      ;;
    tags)
      # A workspace thread's tags as the person gives them (`thread.tags`).
      ANSWER="$(console thread.tags "$(asked "$ask" arguments)")"
      ;;
    models)
      ANSWER="$(canvas_fixture models "$TOKEN" "$(asked "$ask" models)")"
      ;;
    asked_models)
      ANSWER="$(canvas_fixture asked_models "$TOKEN" "$(asked "$ask" thread)")"
      ;;
    stop)
      ANSWER="$(canvas_fixture stop "$TOKEN" "$(asked "$ask" thread)")"
      ;;
    shared)
      # A shared thread of the person's made, posted to or archived, as the
      # chat does each (the console's `shared_thread`).
      ANSWER="$(console "shared_thread.$(asked "$ask" action)" "$(asked "$ask" arguments)")"
      ;;
    seat)
      # The second person seated in a shared thread of the first's, as the
      # first adds a person there (`shared_thread.add`).
      ANSWER="$(console shared_thread.add "{\"thread\":\"$(asked "$ask" thread)\",\"user_id\":\"$member_id\"}")"
      ;;
    cards)
      ANSWER="$(canvas_fixture cards "$TOKEN" "$(asked "$ask" thread)" "$(asked "$ask" cards)")"
      ;;
    member_holds)
      # What the second person's registry holds of a tincture version.
      ANSWER="$(server_fixture "$CELL" console "$MEMBER_TOKEN" entry.inspect "{\"reference\":\"$(asked "$ask" reference)\"}")"
      ;;
    failed_fire)
      rebound="$(bind_feed fire-check 1 '{"symbol":"FIRE"}' '[]' 'Fire check')"
      if printf '%s' "$rebound" | grep -q '"ok"'; then
        binding="$(printf '%s' "$rebound" | binding_of)"
        fired="$(canvas_fixture failed_fire "$TOKEN" "$binding")"
        removed="$(console feed.remove "{\"binding\":\"$binding\"}")"
        ANSWER="{\"bound\":$rebound,\"fire\":${fired:-null},\"removed\":${removed:-null}}"
      else
        ANSWER="{\"bound\":${rebound:-null}}"
      fi
      ;;
    *) ANSWER="{\"error\":\"run.sh does not do $op\"}" ;;
  esac
  [ "$restore" = 1 ] && set -e
  return 0
}

step "the canvas proof at $VIEWPORT on the $HOST_CLASS host class in $PLAYWRIGHT_IMAGE"
# CANVAS_PROOF_DEV narrows a local run (browsers=…;steps=…;measure=0); its
# record says it is narrowed and never passes. A full run leaves it unset.
playwright_run canvas-proof proof.mjs "$segment" "$cookie" /out "$VIEWPORT" "${CANVAS_PROOF_DEV:-}" "$HOST_CLASS" \
  "$member_segment" "$member_cookie" &
PROOF_PID=$!
proof_await answer_ask null
status="$PROOF_STATUS"

# Once the record is checked the answers, the one place a minted bearer
# was kept, go.
step "the record's credentials"
for record in "$OUT/canvas-proof.json" "$OUT/canvas-proof.md"; do
  if [ ! -s "$record" ]; then
    echo "::error::the proof wrote no $record" >&2
    status=1
  fi
done
scan_records || status=1
remove_asks

echo "the record: $OUT/canvas-proof.json and $OUT/canvas-proof.md"
exit "$status"
