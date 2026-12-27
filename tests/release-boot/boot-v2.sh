#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# `cyfrd` and `cyfr-teller`, built as Dockerfile.cyfrd builds them and started
# as they are deployed, each under a user of its own (release-v2.sh): what
# boot.sh proves of the `cyfr` release, proved of them.
#
#   RELEASE_BOOT_STACK=v2 tests/release-boot/boot.sh
#
# Nothing here asks a home for anything but as its operator does, by `cyfrd
# admin`, or as a person does, at its own addresses, signed in there by their
# account's key (fixture.mjs): no file of its is read. Every cell is made, and
# the seeded one written, before the first home is opened, since cyfr-fixture
# never runs beside one. Seven cases:
#
#   holds     the release is made of what it is known to be made of, with no
#             test double in either program and cyfr-fixture nowhere
#             (test_seams.py).
#   boots     a home nobody was put in: no file of its is there before its
#             operator is given a setup link, which is said once and is in no
#             log. It opens, answers its health and serves its screen, with
#             every file of Prism's. `admin holders` tells one holder while it
#             is open and none once it closed, and none, making nothing, for a
#             home that is not there; `admin roster` tells the opening its
#             status said. Its first person sets it up by the link, which is
#             good once; another is refused until they are invited. It closes
#             with 0, is whole, and its next opening is the next one.
#   seeded    a home cyfr-fixture wrote: it is whole by `cyfrd`'s own reading;
#             then the two shipped programs open it as its first opening, and
#             the teller makes its own keys. Each person signs in by their
#             account alone, with nothing else to let them in, and is who the
#             fixture said, signed in nowhere before and with the seats they
#             were given; so does whom the door allows, and nobody else; each
#             athanor is filled with what ships; and a tincture is served byte
#             for byte.
#   devices   a person's devices over the channel they speak
#             (tests/browser/device.mjs): one whose person has a session here
#             waits until they answer it there; it signs for a change they asked
#             for, by the card's reference, and no other key does; one they
#             refuse, and one they remove, is let in no more until they sign for
#             it.
#   refuses   a home is not opened, exit 78 and by the reason's name, for a
#             description with a member it does not have, for a folder others
#             may read, while a restore was begun and is not declared, and by a
#             teller that is the home's own user.
#   restores  a home's backup is three parts, copied while it is stopped: its
#             folder, its teller's and its description. The copy opens with the
#             authority it had: a session, a credential and a chat app's token
#             go on. Declared restored, it takes each away in the next opening
#             and the people stay; the opening after that takes nothing more.
#             A home put back beside a teller that has served later openings
#             than its file has is refused.
#   reserve   a home on a disk that fills: it says that it is depleted, refuses
#             what would take room, still lets its person in, who reads what
#             they have and takes back a chat app's leave, and takes on more
#             once there is room.
#
# The access vectors of boot.sh's `access` case are of the `cyfr` release's
# environment, of which this one reads nothing: what a description may say of a
# listener is crates/cyfrd's own to test.
#
# It needs Docker, Node, Python and what builds the release. Built, it takes
# about a minute. RELEASE_BOOT_SKIP_BUILD=1 reuses a release of the same tree,
# RELEASE_BOOT_IMAGE takes it out of an image, and RELEASE_BOOT_KEEP=1 keeps
# the scratch folder.
set -euo pipefail

export RELEASE_BOOT_STACK=v2
WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-release-boot-v2-XXXXXX")"
# shellcheck source=release.sh
source "$(cd "$(dirname "$0")" && pwd)/release.sh"
cd "$ROOT"

BEGAN=$SECONDS
say() { printf 'ok %3ss  %s\n' "$((SECONDS - BEGAN))" "$*"; }

RESERVE_CASE=""
cleanup() {
  local code=$? cell
  if [ "$code" -ne 0 ] && [ "${#SERVER_CELLS[@]}" -gt 0 ]; then
    cell="${SERVER_CELLS[-1]}"
    echo "----- the last lines of $cell/boot.log -----" >&2
    tail -n 60 "$cell/boot.log" | redact_log "$cell" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
  fi
  ( server_stop ) || [ "$code" -ne 0 ] || code=1
  # It stops what it started before it ends.
  if [ -n "$RESERVE_CASE" ]; then
    kill "$RESERVE_CASE" 2>/dev/null || true
    wait "$RESERVE_CASE" 2>/dev/null || true
  fi
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then echo "kept $WORK"; else rm -rf "${WORK:?}"; fi
  exit "$code"
}
trap cleanup EXIT

# asks CELL COMMAND...: the fixture's answer, or a failure that names it.
asks() {
  local answer
  answer="$(server_fixture "$@")"
  [ -n "$answer" ] || fail "the fixture's $2 on CYFR ${1##*/} was not done"
  printf '%s' "$answer"
}
# refusal ANSWER: the reason a `console` or `confirmed` answer was refused for.
refusal() { field "$1" error reason 2>/dev/null || true; }
# holds JSON EXPRESSION WHAT: fails unless the Python EXPRESSION holds of `it`.
holds() {
  [ -n "$1" ] && python3 -I -c 'import json, sys; it = json.loads(sys.argv[1]); sys.exit(0 if eval(sys.argv[2]) else 1)' "$1" "$2" ||
    fail "$3: $(outline "$1")"
}
# told CELL COMMAND NAME: the one line `NAME=` that `cyfrd admin COMMAND` prints.
told() {
  local out
  out="$(cell_admin "$1" "$2" | grep "^$3=")" || fail "cyfrd admin $2 said no $3"
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] || fail "cyfrd admin $2 said $3 twice"
  printf '%s' "${out#"$3"=}"
}
stops() {
  server_stop "$1"
  [ "$(cat "$1/exit")" = 0 ] || fail "the home of ${1##*/} closed with $(cat "$1/exit"), not 0"
}
status_of() {
  local url="$1"
  shift
  curl -sS -m 10 -o "$WORK/answer" -w '%{http_code}' "$@" "$url"
}

# app: what the chat app of the token `machine` is answered, as a machine calls
# the home at `base`.
app() {
  status_of "$base/api/v2/call/message.send" --header "Authorization: Bearer $machine" --header 'Content-Type: application/json' \
    --header "Idempotency-Key: proof-$RANDOM$RANDOM" --data '{"body":"from the app"}'
}

release_build

# --- holds -----------------------------------------------------------------

step "the release holds what a release has, and nothing a proof would come in by"
release_zone_free "$REL"
[ -z "${RELEASE_BOOT_IMAGE:-}" ] || python3 -I tests/release-boot/test_seams.py --image "$RELEASE_BOOT_IMAGE"
say "two programs with no test double, Prism and the seed, and no cyfr-fixture"

# --- the cells -------------------------------------------------------------

step "every cell of the run, before a home of it is opened"
CELL="$WORK/cell"
cell_new "$CELL"
SEEDED="$WORK/seeded"
cell_new "$SEEDED"
seeded="$(cell_seed "$SEEDED" "$(python3 -I -c '
import json, sys
print(json.dumps({"administrator": "alice", "people": ["bob", "carol"], "allowed": ["dave", "frank"],
  "shared_threads": [{"title": "Plans", "by": "alice", "with": ["bob"]}], "pairs": [["bob", "carol"]],
  "entries": [{"person": "alice", "entry": "t:local.frame-probe", "from": sys.argv[1]}]}))' "$ROOT/tests/browser/tinctures/frame-probe")")"
[ -n "$seeded" ] || fail "no home was written"
cell_pick_port RESERVE_PORT
PORT="$RESERVE_PORT" CELL_DIRECTORY_ADDRESS=127.78.0.3 cell_new "$WORK/reserve/cell"
[ -z "$(ls -A "$CELL/home")" ] || fail "the home's folder has something in it before anybody opened it"
[ "$(ls -A "$SEEDED/teller")" = policy.json ] || fail "the teller has more than its policy before it started: $(ls -A "$SEEDED/teller" | paste -sd ' ')"
say "one nobody was put in, one cyfr-fixture wrote and one for a disk that fills, and no teller has a key"

# --- reserve ---------------------------------------------------------------

# A home on a disk that fills, beside the cases below: it waits for the disk
# most of the time. Its scratch folder, its port and its directory's address are
# its own, and so are its programs, which its end stops.
reserve_case() {
  set -euo pipefail
  WORK="$WORK/reserve"
  PORT="$RESERVE_PORT" CELL_DIRECTORY_ADDRESS=127.78.0.3
  trap 'code=$?; [ "$code" = 0 ] || tail -n 40 "$WORK/cell/boot.log" | redact_log "$WORK/cell" >&2 || true
    (server_stop) || code=1
    docker rm -f "$V2_RUN-reserve" >/dev/null 2>&1 || true
    docker volume rm "$V2_RUN-reserve" >/dev/null 2>&1 || true
    exit "$code"' EXIT
  base="http://localhost:$PORT"
  step "a home on a disk that fills"
  RESERVE="$WORK/cell"
  RESERVE_VOLUME="$V2_RUN-reserve"
  docker volume create --opt type=tmpfs --opt device=tmpfs --opt "o=size=320m,uid=$(id -u),gid=$(id -g),mode=0700" "$RESERVE_VOLUME" >/dev/null
  # The filesystem is there for as long as somebody has it.
  docker run --detach --name "$RESERVE_VOLUME" --network none --user "$(id -u):$(id -g)" --volume "$RESERVE_VOLUME:/disk" "$V2_RUNS_IN" sleep 3600 >/dev/null
  echo "$RESERVE_VOLUME" >"$RESERVE/home-volume"
  (umask 077 && cell_admin "$RESERVE" setup-link >"$RESERVE/setup")
  server_start "$RESERVE"
  owner="$(field "$(asks "$RESERVE" sets-up owner)" token)"
  LOG_SECRETS+=("$owner")
  writes() { asks "$RESERVE" console "$owner" file.write "{\"path\":\"data/$1\",\"content\":{\"text\":\"$1\"}}"; }
  holds "$(writes before)" '"ok" in it' "a home with room takes no file"
  app="$(field "$(asks "$RESERVE" key "$owner" reserve-app)" key)"
  LOG_SECRETS+=("$app")
  # depleted true|false: waits until the home says so of its disk.
  depleted() {
    local closes=$((SECONDS + 30))
    until [ "$(field "$(cell_admin "$RESERVE" dump)" depleted)" = "$1" ]; do
      [ "$SECONDS" -lt "$closes" ] || fail "the home never said depleted: $1"
      sleep 0.5
    done
  }
  docker exec "$RESERVE_VOLUME" sh -c 'dd if=/dev/zero of=/disk/filler bs=1M 2>/dev/null; true'
  depleted true
  during="$(writes during)"
  [ -n "$(refusal "$during")" ] || fail "a depleted home takes on more: $(outline "$during")"
  holds "$(asks "$RESERVE" person owner)" 'it["administrator"]' "a depleted home does not let its person in"
  holds "$(asks "$RESERVE" console "$owner" file.read '{"path":"data/before"}')" '"ok" in it' "a depleted home is not read"
  channels="$(asks "$RESERVE" console "$owner" channel.list '{}')"
  revoked="$(asks "$RESERVE" console "$owner" channel.revoke "{\"channel\":\"$(field "$channels" ok channels channels 0 channel)\"}")"
  holds "$revoked" '"ok" in it' "a depleted home lets its person take no authority back"
  machine="$app"
  [ "$(app)" = 401 ] || fail "a depleted home answers the chat app whose leave was taken back"
  say "it says that it is depleted, refuses a file as $(refusal "$during"), is read, lets its person in and lets them take a chat app's leave back"
  docker exec "$RESERVE_VOLUME" rm /disk/filler
  depleted false
  holds "$(writes after)" '"ok" in it' "a home that has room again takes no file"
  stops "$RESERVE"
  say "it takes on more once there is room"
}
reserve_case >"$WORK/reserve.log" 2>&1 &
RESERVE_CASE=$!

# --- boots -----------------------------------------------------------------

step "a home nobody was put in"
holds "$(told "$CELL" holders CYFR_LIVE_SLOTS)" 'it["slots"] == []' "a home that is not there has a holder"
[ -z "$(ls -A "$CELL/home")" ] || fail "asking who holds a home made one"
server_start "$CELL"
say "it was given a setup link, opened and answers its readiness: $(cat "$CELL/ready.json")"

link="$(cat "$CELL/setup")"
[[ "$link" =~ ^http://localhost:$PORT/setup#[0-9a-f]{64}$ ]] || fail "the operator's setup link is no address of the home's"
! grep -qF "${link#*#}" "$CELL/boot.log" || fail "the home's log has the setup token"
ready="$(grep '"t":"ready"' "$CELL/boot.log")" || fail "its status never said that it is open"
opening="$(told "$CELL" roster CYFR_ROSTER)"
holds "$opening" 'it["state"] == "open" and it["generation"] == 1 and len(it["slots"]) == 1' "the roster is not of one opening, its first"
[ "$(field "$opening" activation)" = "$(field "$ready" activation)" ] || fail "the roster is of another opening than its status said"
holds "$(told "$CELL" holders CYFR_LIVE_SLOTS)" 'len(it["slots"]) == 1 and it["slots"][0]["generation"] == 1' "it has not one holder"
holds "$(cell_admin "$CELL" dump)" 'it["depleted"] is False' "a new home is depleted"
say "its operator is told of its one opening by admin roster, holders and dump, and no log has the token"

base="http://localhost:$PORT"
[ "$(status_of "$base/api/health")" = 200 ] || fail "GET /api/health is not answered"
for path in / /login /setup /invite; do
  [ "$(status_of "$base$path")" = 200 ] || fail "GET $path is not answered"
done
served=0
while IFS= read -r file; do
  [ "$(status_of "$base/$file")" = 200 ] || fail "GET /$file is not answered: the home was started without it"
  served=$((served + 1))
done < <(cd "$REL/share/cyfr/prism" && find _k _app -type f | sort)
[ "$served" -gt 0 ] || fail "the release has no file of Prism's"
[ "$(status_of "$base/" --header 'Host: elsewhere.test')" = 421 ] || fail "it answers to a name that is not its own"
say "it serves its screen and the $served files of it, and answers to its own names alone"

first="$(asks "$CELL" sets-up first)"
[ ! -e "$CELL/setup" ] || fail "the setup link is kept for another once it is used"
token="$(field "$first" token)"
LOG_SECRETS+=("$token")
holds "$first" 'it["administrator"] is True and it["cookie"] == "cyfr_session"' "the first person does not administer the home they set up"
# Another who has the same link has nothing, and neither does whoever has none.
node --input-type=module - "$ROOT" "$CELL" "${link#*#}" "$(cell_accounts_file "$CELL")" <<'JS' || fail "a stranger came in"
import assert from "node:assert/strict";
const [root, folder, token, accounts] = process.argv.slice(2);
const { Cell } = await import(`${root}/tests/release-boot/fixture.mjs`);
const cell = new Cell(folder, accounts);
const [home, stranger] = [cell.home(), await cell.accountOf("stranger")];
const reason = (asks) => asks.then(() => "nothing", (why) => why.rejection?.reason ?? String(why));
assert.equal(await reason(home.setUp(stranger, token)), "setup_closed");
assert.equal(await reason(home.signIn(stranger)), "not_admitted");
assert.equal(await reason(home.join(stranger, "A".repeat(43))), "not_admitted");
const nobody = home.session("A".repeat(43), stranger);
assert.equal(await reason(nobody.call("athanor.get", {})), "not_signed_in");
JS
second="$(asks "$CELL" joins second "$token")"
holds "$second" 'it["administrator"] is False' "somebody who was invited administers the home"
again="$(asks "$CELL" person first)"
[ "$(field "$again" user_id)" = "$(field "$first" user_id)" ] && [ "$(field "$again" token)" != "$token" ] ||
  fail "whoever signs in again is somebody else, or has the session they had"
say "its first person sets it up by the link, once; a second comes by an invitation, and a stranger by nothing"

stops "$CELL"
holds "$(told "$CELL" holders CYFR_LIVE_SLOTS)" 'it["slots"] == []' "a home that is closed has a holder"
[ "$(cell_admin "$CELL" check)" = "the home is whole" ] || fail "the home that closed is not whole"
server_start "$CELL"
holds "$(told "$CELL" roster CYFR_ROSTER)" 'it["generation"] == 2' "its next opening is not its second"
holds "$(asks "$CELL" console "$token" athanor.get '{}')" '"ok" in it' "a session did not outlast the opening it was begun in"
stops "$CELL"
say "it closes with 0, is whole, and its next opening goes on with it"

# --- seeded ----------------------------------------------------------------

step "a home cyfr-fixture wrote"
[ "$(cell_admin "$SEEDED" check)" = "the home is whole" ] || fail "cyfrd does not find the home whole that was written"
say "it is whole by cyfrd's own reading"

server_start "$SEEDED"
holds "$(told "$SEEDED" roster CYFR_ROSTER)" 'it["generation"] == 1' "the first that serves it is not its first opening"
declare -A session=()
for name in alice bob carol; do
  someone="$(asks "$SEEDED" person "$name")"
  session[$name]="$(field "$someone" token)"
  LOG_SECRETS+=("${session[$name]}")
  [ "$(field "$someone" user_id) $(field "$someone" athanor_id)" = "$(field "$seeded" people "$name" person) $(field "$seeded" people "$name" athanor)" ] ||
    fail "$name is another here than who was written"
  holds "$someone" "it['administrator'] is $([ "$name" = alice ] && echo True || echo False)" "$name does not stand as they were written"
done
# Nobody was signed in before they came: each has the one session they have now,
# and the one device that brought them.
for name in alice bob carol; do
  holds "$(asks "$SEEDED" console "${session[$name]}" session.list '{}')" \
    '[it["ok"]["listed"]["sessions"][0]["here"]] == [one["here"] for one in it["ok"]["listed"]["sessions"]] == [True] and len(it["ok"]["listed"]["devices"]) == 1' \
    "$name was signed in somewhere before they came"
done
session[dave]="$(field "$(asks "$SEEDED" person dave)" token)"
LOG_SECRETS+=("${session[dave]}")
if stranger="$(server_fixture "$SEEDED" person erin 2>"$WORK/refused")" && [ -n "$stranger" ]; then fail "somebody nobody let in signed in"; fi
grep -qF 'not_admitted' "$WORK/refused" || fail "somebody nobody let in is refused for something else"
say "each signs in by their account alone and is who was written, signed in nowhere before; so does whom the door allows, and nobody else"

thread="$(field "$seeded" shared_threads 0)"
people="$(asks "$SEEDED" console "${session[bob]}" shared_thread.people "{\"thread\":\"$thread\"}")"
holds "$people" '"ok" in it' "bob does not sit in the thread he was seated in"
grep -qF "$(field "$seeded" people alice person)" <<<"$people" || fail "alice is not in the thread she began: $(outline "$people")"
[ "$(refusal "$(asks "$SEEDED" console "${session[carol]}" shared_thread.people "{\"thread\":\"$thread\"}")")" = not_found ] ||
  fail "carol reads a thread she does not sit in"
holds "$(asks "$SEEDED" console "${session[carol]}" shared_thread.people "{\"thread\":\"$(field "$seeded" pairs 0)\"}")" '"ok" in it' "carol does not sit in the thread of her and bob"
say "each reads the threads they were seated in, and no other"

# An athanor is filled as the home finds the record it is owed.
filled=""
for _ in $(seq 1 100); do
  found="$(asks "$SEEDED" console "${session[dave]}" entry.search '{"text":"weather"}')"
  if grep -q 'weather-lookup' <<<"$found"; then filled=yes; break; fi
  sleep 0.1
done
[ -n "$filled" ] || fail "dave's athanor was not filled with what ships: $(outline "$found")"
page="$(field "$(asks "$SEEDED" page "${session[alice]}" frame-probe)" path)"
[ "$(status_of "$base$page")" = 200 ] || fail "alice's tincture has no page"
grep -qF 'probe.js' "$WORK/answer" || fail "the page of alice's tincture is not the one written"
[ "$(status_of "$base${page%/*}/probe.js")" = 200 ] && cmp -s "$WORK/answer" tests/browser/tinctures/frame-probe/probe.js ||
  fail "a file of alice's tincture is not the one that was written"
say "each athanor is filled with what ships, and a tincture is served byte for byte"

# --- devices ---------------------------------------------------------------

step "a person's devices, over their own channel"
session[frank]="$(field "$(asks "$SEEDED" person frank)" token)"
LOG_SECRETS+=("${session[frank]}")
CELL_ACCOUNTS="$(cell_accounts_file "$SEEDED")" node "$ROOT/tests/release-boot/devices-v2.mjs" "$SEEDED" dave frank <<<"${session[dave]} ${session[frank]}" ||
  fail "a device is not let in, does not sign, or is not kept out, as its person says"
say "one their person refuses is kept out until they sign for it; one they admit waits for them, signs for what they and it ask for, is let in no more once it is removed, and is once they sign for it"
stops "$SEEDED"
for kept in keyring.json floor; do [ -s "$SEEDED/teller/$kept" ] || fail "the teller made no $kept of its own"; done
say "the teller made its own keys and its own floor"

# --- refuses ---------------------------------------------------------------

step "what a home is not opened with"
# refuses WHAT WORDS: the last program ended with 78 and said WORDS.
refuses() {
  [ "$STATUS" = 78 ] || { redact_log "$SEEDED" <"$WORK/refused" >&2; fail "$1 ended with $STATUS, not 78"; }
  grep -qF -- "$2" "$WORK/refused" || { redact_log "$SEEDED" <"$WORK/refused" >&2; fail "$1 did not say why"; }
  say "$1: 78, $(grep -F -- "$2" "$WORK/refused" | head -1 | cut -c1-140)"
}
serves() { STATUS=0; cell_cyfr "$SEEDED" serve --description "$SEEDED/home.json" >"$WORK/refused" 2>&1 || STATUS=$?; }
cell_describe "$SEEDED" '{"proof":true}'
serves
refuses "a description with a member it does not have" proof
cell_describe "$SEEDED" '{"proof":null}'
chmod 0750 "$SEEDED/home"
serves
refuses "a home whose folder others may read" folder
chmod 0700 "$SEEDED/home"
declare -a V2_RUNS=()
v2_runs_as "$SEEDED" "$(id -u):$(id -g)"
STATUS=0
docker run --rm "${V2_RUNS[@]}" --env CYFR_RESTORE_INCOMPLETE=1 --volume "$SEEDED:$SEEDED" "$V2_RUNS_IN" \
  "$REL/bin/cyfrd" admin setup-link --description "$SEEDED/home.json" >"$WORK/refused" 2>&1 || STATUS=$?
refuses "a home whose restore was begun and is not declared" CYFR_RESTORE_INCOMPLETE
STATUS=0
docker run --rm "${V2_RUNS[@]}" --volume "$SEEDED:$SEEDED" "$V2_RUNS_IN" \
  "$REL/bin/cyfr-teller" --dir "$SEEDED/teller" --socket "$SEEDED/run/teller.sock" --home-uid "$(id -u)" >"$WORK/refused" 2>&1 || STATUS=$?
refuses "a teller that is the home's own user" "it needs a user of its own"

# --- restores --------------------------------------------------------------

step "a home's backup, opened as it was and then declared restored"
server_start "$SEEDED"
alice="${session[alice]}"
secret="sk-proof-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
LOG_SECRETS+=("$secret")
vault="$(asks "$SEEDED" vault "$alice" backup-proof value "$secret")"
machine="$(field "$(asks "$SEEDED" key "$alice" backup-app)" key)"
LOG_SECRETS+=("$machine")
holds "$(asks "$SEEDED" console "$alice" file.write '{"path":"data/notes/kept.txt","content":{"text":"before the backup"}}')" '"written" in it.get("ok", {})' "alice could not write a file"
# A change that is signed for is signed by its own person, for what it says.
wrong="$(asks "$SEEDED" confirmed "$alice" channel.create '{"label":"wrongly signed"}' refused)"
holds "$wrong" 'it["refused"]["other"] and it["refused"]["changed"] and "ok" in it' "a wrong signature was taken"
stops "$SEEDED"
! grep -qF "$secret" "$SEEDED/boot.log" || fail "a log has the credential"
! grep -rqF "$secret" "$SEEDED/home" "$SEEDED/teller" || fail "a folder has the credential as it is"

COPY="$WORK/copy"
mkdir -p "$COPY"
cp -a "$SEEDED/." "$COPY/"
cp -a "$SEEDED/home" "$WORK/older-home"
cell_describe "$COPY" "$(sed "s|$SEEDED|$COPY|g" "$SEEDED/home.json")"
# The one it is a copy of is gone, so that a copy that reached it would fail.
mv "$SEEDED" "$WORK/gone"

# state_of TOKEN: how alice's credential stands, as she is told.
state_of() { field "$(asks "$COPY" console "$1" vault.list "{\"entry\":\"$(field "$vault" id)\"}")" ok entry entry state; }
server_start "$COPY"
holds "$(told "$COPY" roster CYFR_ROSTER)" 'it["generation"] == 3' "the copy does not go on from the opening it was copied after"
read="$(asks "$COPY" console "$alice" file.read '{"path":"data/notes/kept.txt"}')"
grep -qF 'before the backup' <<<"$read" || fail "the copy has not what the home had: $(outline "$read")"
[ "$(app)" = 200 ] || fail "the copy refuses the chat app its person let in: $(outline "$(cat "$WORK/answer")")"
[ "$(state_of "$alice")" = live ] || fail "the copy's credential is $(state_of "$alice")"
stops "$COPY"
say "the copy opens with the authority the backup had: a session, a credential and a chat app's token"

declared="$(cell_admin "$COPY" restore-declare)"
grep -Eqx "CYFR_RESTORE_ID=[a-z2-7]{16}:rst_[0-9a-f-]{36}" <<<"$declared" && grep -qx 'CYFR_RESTORE_DECLARED=1' <<<"$declared" ||
  fail "the restore was not declared: $declared"
server_start "$COPY"
[ "$(refusal "$(asks "$COPY" console "$alice" athanor.get '{}')")" = not_signed_in ] || fail "a session from before the restore goes on"
[ "$(app)" = 401 ] || fail "a chat app from before the restore goes on"
back="$(asks "$COPY" person alice)"
[ "$(field "$back" user_id)" = "$(field "$seeded" people alice person)" ] || fail "alice is another after the restore"
holds "$(asks "$COPY" console "$(field "$back" token)" file.read '{"path":"data/notes/kept.txt"}')" '"ok" in it' "what alice had is gone with the restore"
[ "$(state_of "$(field "$back" token)")" = suspended ] || fail "the credential does not wait for alice after the restore"
stops "$COPY"
say "declared restored, it lets in no session and no chat app, holds the credential back, and alice signs in to what she had"
server_start "$COPY"
holds "$(asks "$COPY" console "$(field "$back" token)" athanor.get '{}')" '"ok" in it' "the opening after a restore took away what was begun since"
stops "$COPY"
say "the opening after that takes nothing more"

mv "$COPY/home" "$WORK/later-home"
cp -a "$WORK/older-home" "$COPY/home"
STATUS=0
cell_refused "$COPY" >"$WORK/refused" 2>&1 || STATUS=$?
refuses "a home put back beside a teller that served later ones" "was already served"

wait "$RESERVE_CASE" || { RESERVE_CASE=""; cat "$WORK/reserve.log" >&2; fail "the case of a disk that fills failed"; }
RESERVE_CASE=""
cat "$WORK/reserve.log"

step "cyfrd and cyfr-teller open a home nobody was put in and one cyfr-fixture wrote, let people in by their own keys alone, refuse what they are not to be started with, keep a declared restore from what a backup's authority would do, and outlast a disk that fills"
