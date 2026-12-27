#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The share proof (README.md): a `cyfr` release started as the browser
# harness starts homes (tests/browser/harness.sh), home.test behind the
# harness's HTTPS front, reading accounts at the account service dir.test,
# the cyfr.run stand-in serving this tree's account pages, through the
# identity proof's front (tests/identity-proof/front.sh `identity_standin`,
# and cells.sh). In Chromium (proof.mjs) the administrator makes their
# account at the account service's pages and sets
# home.test up by signing in with it, then makes two keys on the Vault page
# and shares each with everyone through the system layer's sharing sheet,
# Ana signs in for the first time and is offered both, the credential line
# her run of the model reagent raises offers her the model key's share on a
# card and her "Always" lets her runs use it, her claims meet the person
# cap, a narrowing to a thread and a revocation refuse her, Bea is denied
# at the door, and the administrator cannot enter Ana's athanor.
#
# The proof asks the server for its part through the output directory
# (`ask-N.json`), and this script answers each (`answer-N.json`): the
# setup token, the administrator's session read from their browser's
# cookie (harness.sh `browser_session`), a person's sign-in through the
# release fixture's door
# (tests/release-boot/fixture.exs `person`), and the claims and reads of
# the proof's own fixture (tests/share-proof/fixture.exs), which
# answers bounded facts and never material, and seeds the shared thread
# the narrowing names.
#
# The harness runs no execution engine and no model, so no run is started:
# an admission is the root's authority built without running it, a line is
# asked for a root execution the fixture admits, and a claim is the attach
# path's decision, not a request sent anywhere (README.md).
#
# Usage: tests/share-proof/run.sh
# VAULT_PROOF_VIEWPORT is desktop (1280x900, the default) or 720x720.
# Writes share-proof.json and share-proof.md into
# PROOF_OUT (default: the scratch directory, kept with RELEASE_BOOT_KEEP=1).
# The release is the one a previous build left (RELEASE_BOOT_SKIP_BUILD=1,
# which this proof requires).
#
# With RELEASE_BOOT_STACK=v2 it is run-v2.sh, whose header says what it shows.
set -euo pipefail

if [ "${RELEASE_BOOT_STACK:-v1}" = v2 ]; then
  exec bash "$(cd "$(dirname "$0")" && pwd)/run-v2.sh" "$@"
fi

# Every argument and environment check runs before WORK is made, so a
# refused start leaves nothing behind.
VIEWPORT="${VAULT_PROOF_VIEWPORT:-desktop}"
case "$VIEWPORT" in
  desktop | 720x720) ;;
  *)
    echo "::error::VAULT_PROOF_VIEWPORT is desktop or 720x720, not '$VIEWPORT'" >&2
    exit 1
    ;;
esac
[ "${RELEASE_BOOT_SKIP_BUILD:-}" = 1 ] || {
  echo "::error::build the release first and run with RELEASE_BOOT_SKIP_BUILD=1 (README.md)" >&2
  exit 1
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-share-proof-XXXXXX")"
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../release-boot/release.sh
source "$HERE/../release-boot/release.sh"
# shellcheck source=../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"
# shellcheck source=../identity-proof/front.sh
source "$ROOT/tests/identity-proof/front.sh"
# shellcheck source=../identity-proof/cells.sh
source "$ROOT/tests/identity-proof/cells.sh"
OUT="${PROOF_OUT:-$WORK/out}"
PROOF_PID=""

# The scratch directory holds the run's authority key, the cells' keys
# and their databases, the setup token and each person's session token, so
# it goes even when
# a stop fails. `server_stop` ends in `fail`, an `exit`, when a listener
# outlives its stop, and an exit inside this trap would end it before the
# removal, so the stop runs in a subshell, whose exit ends only that
# subshell; the stop's failure still fails the run. The questions and
# answers carry the run's session cookies, so they go first; the record
# stays.
cleanup() {
  local code=$?
  [ -n "$PROOF_PID" ] && kill "$PROOF_PID" 2>/dev/null || true
  stop_proof_container
  identity_front_stop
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

# The proof's fixture inside the running server, as `bin/cyfr rpc`. A
# command that raises answers nothing, which the proof reads as a failed
# step; what it raised is kept in the scratch directory, not the record.
share_fixture() {
  cell_fixture "$CELL" "$HERE/fixture.exs" SHARE "$@" 2>>"$WORK/fixture.err" || :
}

# A person signed in through the release fixture's door, and the browser
# cookie of their session: what the proof opens their pages with. The
# session's token stays in the scratch directory, where the fixture's
# commands for that person take it from (`token_of`).
sign_in() {
  local sub="$1" person token cookie raised="$WORK/sign-in.err"
  person="$(server_fixture "$CELL" person "$sub" 2>"$raised")" || person=""
  cat "$raised" >>"$WORK/fixture.err"
  # A sign-in that fails says where the fixture raised, with none of the
  # values it printed (`fixture_raised`).
  [ -n "$person" ] || {
    echo "::error::the release fixture did not sign $sub in: $(fixture_raised "$raised")" >&2
    printf '{"error":"%s was not signed in"}\n' "$sub"
    return
  }
  token="$(field "$person" token)"
  (umask 077 && printf '%s' "$token" >"$WORK/token-$(field "$person" user_id)")
  cookie="$(browser_cookie "$CELL" "$token")"
  python3 -c "import json, sys; p = json.loads(sys.argv[1]); print(json.dumps({'user_id': p['user_id'], 'athanor_id': p['athanor_id'], 'segment': p['segment'], 'cookie': sys.argv[2]}))" \
    "$person" "$cookie"
}

# The session token of the person the proof names by `user_id`.
token_of() {
  token_of_user "$(asked "$1" user_id)"
}

# The session token of the person whose id is `$1`.
token_of_user() {
  local user_id="$1"
  [[ "$user_id" =~ ^[A-Za-z0-9_-]+$ ]] && [ -f "$WORK/token-$user_id" ] || {
    printf 'no-session'
    return
  }
  cat "$WORK/token-$user_id"
}

release_build

step "the run's authority and the home home.test"
browser_authority
CELL="$WORK/home"
browser_home "$CELL" home.test
openssl rand -hex 32 | tr -d '\n' >"$WORK/setup-token"
identity_directory dir.test
identity_reaches_directory "$CELL" dir.test
identity_env "$CELL" CYFR_REGISTRY_URL dir.test
identity_env "$CELL" CYFR_SETUP_TOKEN "$(cat "$WORK/setup-token")"

step "starting the account service dir.test, its front, and home.test on a fresh SQLite cell"
identity_standin dir.test
identity_start "$CELL"

# The administrator, once they signed in in the browser (`admin_session`).
admin=""
admin_token=""

# Each step the proof asks for (harness.sh `answer_asks`, which removes an
# ask once answered, before its answer appears: a state ask carries the
# digests of the payloads the forms typed, and none may outlive the read it
# was for).
answer_ask() {
  local ask="$1" op ana_token ana_id bea_id
  op="$(asked "$ask" op)"
  case "$op" in
    sign_in) ANSWER="$(sign_in "share-proof-$(asked "$ask" name)")" ;;
    clock) ANSWER="$(share_fixture clock)" ;;
    setup_token)
      ANSWER="$(python3 -c "import json, sys; print(json.dumps({'token': open(sys.argv[1]).read().strip()}))" "$WORK/setup-token")"
      ;;
    admin_session)
      (umask 077 && python3 -c "import json, sys; open(sys.argv[2], 'w').write(json.load(open(sys.argv[1]))['cookie'])" "$ask" "$WORK/admin-cookie")
      admin="$(browser_session "$CELL" "$WORK/admin-cookie")"
      rm -f "$WORK/admin-cookie"
      admin_token="$(field "$admin" token)"
      (umask 077 && printf '%s' "$admin_token" >"$WORK/token-$(field "$admin" user_id)")
      ANSWER="$(python3 -c "import json, sys; p = json.loads(sys.argv[1]); print(json.dumps({'user_id': p['user_id'], 'athanor_id': p['athanor_id'], 'segment': p['segment']}))" "$admin")"
      ;;
    admin)
      ANSWER="$(python3 -c "import json, sys; p = json.loads(sys.argv[1]); print(json.dumps({'user_id': p['user_id'], 'athanor_id': p['athanor_id']}))" "$admin")"
      ;;
    state)
      # A person not yet signed in is asked for as "".
      ana_token=-
      ana_id="$(asked "$ask" ana)"
      [ -n "$ana_id" ] && ana_token="$(token_of_user "$ana_id")"
      bea_id="$(asked "$ask" bea)"
      [ -n "$bea_id" ] || bea_id=-
      ANSWER="$(share_fixture state "$ana_token" "$bea_id" \
        "$(python3 -c "import json, sys; print(json.dumps(json.load(open(sys.argv[1]))['payloads']))" "$ask")")"
      ;;
    requested_digest)
      ANSWER="$(share_fixture requested_digest "$(asked "$ask" provider)" "$(asked "$ask" field)" \
        "$(python3 -c "import json, sys; print(json.dumps(json.load(open(sys.argv[1]))['destination']))" "$ask")")"
      ;;
    thread)
      ANSWER="$(share_fixture thread "$admin_token" "$(asked "$ask" member)" "$(asked "$ask" name)")"
      ;;
    admit) ANSWER="$(share_fixture admit "$(token_of "$ask")")" ;;
    ask) ANSWER="$(share_fixture ask "$(token_of "$ask")" "$(asked "$ask" ask_no)")" ;;
    decision)
      ANSWER="$(share_fixture decision "$(token_of "$ask")" "$(asked "$ask" attempt_id)" "$(asked "$ask" ask_no)")"
      ;;
    claim)
      # A claim names the need the proof states, or `-` for the one the
      # model reagent's root carries.
      ANSWER="$(share_fixture claim "$(token_of "$ask")" "$(asked "$ask" id)" \
        "$(asked "$ask" count)" "$(asked "$ask" url)" "$(asked "$ask" method)" \
        "$(python3 -c "import json, sys; n = json.load(open(sys.argv[1])).get('need'); print('-' if n is None else json.dumps(n))" "$ask")")"
      ;;
    held_claim)
      ANSWER="$(share_fixture held_claim "$(asked "$ask" user_id)" "$(asked "$ask" id)" "$(asked "$ask" count)" \
        "$(asked "$ask" url)" "$(asked "$ask" method)")"
      ;;
    focus) ANSWER="$(share_fixture focus "$admin_token" "$(asked "$ask" athanor_id)")" ;;
    *) fail "the proof asked for '$op', which this script does not do" ;;
  esac
}

step "the share proof in Chromium at $VIEWPORT, in $PLAYWRIGHT_IMAGE"
mkdir -p "$OUT"
rm -f "$OUT"/ask-* "$OUT"/answer-*
playwright_run share-proof proof.mjs /authority/homes.json /out "$VIEWPORT" &
PROOF_PID=$!
proof_await answer_ask

echo "the record: $OUT/share-proof.json and $OUT/share-proof.md"
exit "$PROOF_STATUS"
