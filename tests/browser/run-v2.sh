#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The browser harness on V2 (harness-v2.sh): homes of `cyfrd` on names of their
# own over https, and people signed in to them as people are.
#
#   RELEASE_BOOT_STACK=v2 tests/browser/run.sh
#
# Two homes ask one account directory, the stand-in with this tree's account
# pages. The first, https://cyfr.test, is one nobody was put in: its first
# person sets it up by its setup link in a browser, on the account's own page
# with their passkey, and somebody they invite joins it so. The second,
# https://other.test, is one cyfr-fixture wrote with the same first person in
# it, who signs in there by their account alone. Then every browser the
# Playwright image ships is given each cookie a home set and no other
# (home-facts.mjs): it opens that home's application, a browser without it is
# offered sign-in, no script reads it, and the other home does not know it.
# Last, whoever was invited does what the proofs have the account's pages do
# (account-facts.mjs): a change signed for in its own tab, an account service
# that answers nobody, and their account closed for good.
#
# What a frame may do in these homes is not measured here: Prism's own
# isolation tests and the frame proofs do.
#
# It takes about a minute once the release is built, which
# RELEASE_BOOT_SKIP_BUILD=1 reuses.
set -euo pipefail

export RELEASE_BOOT_STACK=v2
WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-browser-v2-XXXXXX")"
# shellcheck source=../release-boot/release.sh
source "$(cd "$(dirname "$0")" && pwd)/../release-boot/release.sh"
# shellcheck source=harness.sh
source "$ROOT/tests/browser/harness.sh"
OUT="${BROWSER_OUT:-$WORK/out}"

PROOF_PID=""
cleanup() {
  local code=$? cell
  [ -z "$PROOF_PID" ] || kill "$PROOF_PID" 2>/dev/null || true
  stop_proof_container
  if [ "$code" -ne 0 ]; then
    for cell in ${SERVER_CELLS[@]+"${SERVER_CELLS[@]}"}; do
      echo "----- the last lines of $cell/boot.log -----" >&2
      tail -n 30 "$cell/boot.log" | redact_log "$cell" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
    done
  fi
  rm -f "$OUT"/{cookies,sign-in}.json "$OUT"/ask-* "$OUT"/answer-*
  ( server_stop ) || [ "$code" -ne 0 ] || code=1
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then echo "kept $WORK"; else rm -rf "${WORK:?}"; fi
  exit "$code"
}
trap cleanup EXIT

release_build
CELL="$WORK/cell"
OTHER="$WORK/other"
browser_cell "$CELL"
browser_home "$OTHER" other.test

step "https://cyfr.test, which nobody was put in, and https://other.test, which cyfr-fixture wrote"
seeded="$(cell_seed "$OTHER" '{"administrator":"owner"}')"
server_start "$CELL"
server_start "$OTHER"

step "each person signs in on their account's page, with their passkey"
declare -A cookies=()
# signs KEY CELL NAME [DOOR [TOKEN]]: keeps the cookie of the session their
# browser was given.
signs() {
  local answer
  answer="$(browser_sign_in "${@:2}")"
  [ -n "$answer" ] || fail "$3 has no session at ${2##*/}"
  cookies[$1]="$(field "$answer" token)"
  LOG_SECRETS+=("${cookies[$1]}")
  printf '%s' "$answer" >"$WORK/$1.json"
}
signs owner "$CELL" owner setup
signs guest "$CELL" guest invite "${cookies[owner]}"
signs elsewhere "$OTHER" owner
[ "$(field "$(cat "$WORK/owner.json")" administrator)" = true ] || fail "whoever opened the setup link does not administer the home"
[ "$(field "$(cat "$WORK/guest.json")" administrator)" = false ] || fail "whoever was invited administers the home"
[ "$(field "$(cat "$WORK/elsewhere.json")" user_id)" = "$(field "$seeded" people owner person)" ] ||
  fail "whoever signed in at https://other.test is not who was written there"
echo "a setup link, an invitation and an account alone: three sessions, each the home's own"

step "each cookie in $PLAYWRIGHT_IMAGE"
(umask 077 && printf '{"cyfr.test":["%s","%s"],"other.test":["%s"]}' "${cookies[owner]}" "${cookies[guest]}" "${cookies[elsewhere]}" >"$OUT/cookies.json")
playwright_run browser home-facts.mjs /out/cookies.json

step "the account's pages, as the proofs drive them"
(umask 077 && server_fixture "$CELL" account guest sign_in >"$OUT/sign-in.json")
playwright_run browser account-facts.mjs cyfr.test /out/sign-in.json /out &
PROOF_PID=$!
answer_ask() { browser_account_service "$1" || fail "nobody here does what the pages asked for"; }
proof_await answer_ask
[ "$PROOF_STATUS" = 0 ] || fail "the account's pages are not driven as the proofs drive them"

server_stop
for cell in "$CELL" "$OTHER"; do
  [ "$(cat "$cell/exit")" = 0 ] || fail "the home of ${cell##*/} closed with $(cat "$cell/exit"), not 0"
  for cookie in "${cookies[@]}"; do
    ! grep -qF "$cookie" "$cell/boot.log" || fail "the log of ${cell##*/} has a session's cookie"
  done
done
step "people are signed in to V2 homes on their account's pages, and every browser is let in by what a home set and by nothing else"
