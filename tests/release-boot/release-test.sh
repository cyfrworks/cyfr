#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What release.sh starts it stops, however a run ends: each case is a run of
# its own that sources the real release.sh, starts homes and
# leaves by a proof's own cleanup. The account directories are the
# real stand-in, and `docker` is a program of this test that keeps which containers there
# are and whose each teller's folder is. Nothing is built.
#
#   two-homes     two homes of one shared directory, stopped together
#   setup-link    a home whose setup link is not given
#   teller        a home whose teller does not start
#   home          a home whose own program does not start
#   shared-home   the same, of a home that asks the run's shared directory
#   locus         a home with a Locus and a world outside, told of both
#   no-locus      a home whose Locus does not start
#   locus-bins    Locus's programs, put where its user reads them though this
#                 one's umask keeps everyone else out
#   refused       a home that is started to refuse (cell_refused)
#   fixture       cyfr-fixture asked for beside a home that is open
#   sign-in       a sign-in in a browser that fails, whose passkey is in no file
#                 of the output folder after
#   outline       a failed answer's text, which has no session in it
#   hosted        a hosting machine's image that was given, where there is no
#                 BusyBox to be had; and what is seen of a home that is open
#
# After each: no directory runs, no container is left, every teller's folder is
# this user's again and the scratch folder is gone.
#
# Usage: tests/release-boot/release-test.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-release-test.XXXXXX")"
running() { pgrep -f -- "standin.py .*--state $1/" || true; }
cleanup() {
  local pid
  for pid in $(running "$scratch"); do kill "$pid" 2>/dev/null || true; done
  rm -rf "${scratch:?}"
}
trap cleanup EXIT
failed=0
wrong() { echo "FAIL: $*" >&2; failed=$((failed + 1)); }

mkdir "$scratch/bin"
# What release.sh asks cyfr-fixture for a cell, as far as it reads it.
cat >"$scratch/bin/fixture" <<'PY'
#!/usr/bin/env python3
import json, os, sys
asked = json.load(sys.stdin)
for folder in ("home", "teller", "run"): os.makedirs(os.path.join(asked["cell"], folder))
json.dump({"home_id": "abcdefghijklmnop", **asked["description"]}, open(os.path.join(asked["cell"], "home.json"), "w"))
PY
chmod +x "$scratch/bin/fixture"
# Docker, as a program: release.sh has other programs run it (`timeout`), which
# know no function of a shell. The driver says which case it is of.
cat >"$scratch/bin/docker" <<'E1'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$calls"
name="" before="" all="$*"
for word in "$@"; do
  [ "$before" != --name ] || name="$word"
  before="$word"
done
case "$what:$all" in
  setup-link:*'admin setup-link'*) exit 1 ;;
  teller:'run --detach'*'-teller --restart'*) mkdir "$containers/$name"; exit 125 ;;
  no-locus:'run --detach'*'role runtime'*) mkdir "$containers/$name"; exit 125 ;;
  home:'run --detach'*'cyfrd serve'* | shared-home:'run --detach'*'cyfrd serve'*) mkdir "$containers/$name"; exit 125 ;;
  failed-log:'logs --follow '*) exit 1 ;;
  failed-teller-log:logs*'-teller') exit 1 ;;
  failed-locus-log:'logs '*'-locus') if [ -f "$containers/$2/stopped" ]; then exit 1; fi ;;
esac
case "$all" in
  *'chown -R '*) printf '%s\n' "${all#*chown -R }" >"$owners" ;;
  *'admin setup-link'*) printf 'http://localhost:1/setup#%064d\n' 0 ;;
  'run --detach'*) mkdir "$containers/$name" ;;
  'stop '*) [ -d "$containers/$2" ] && touch "$containers/$2/stopped" ;;
  'rm --force'*) shift 2; for word in "$@"; do rm -rf "${containers:?}/${word:?}"; done ;;
  logs*-locus) echo 'runtime ready' ;;
  inspect*Running*) echo true ;;
  inspect*ExitCode*) echo 0 ;;
  'run --rm'*'cyfrd serve'*) exit 78 ;;
esac
E1
chmod +x "$scratch/bin/docker"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=dir.test \
  -addext subjectAltName=DNS:dir.test -keyout "$scratch/key.pem" -out "$scratch/cert.pem" 2>/dev/null

cat >"$scratch/driver.sh" <<'E2'
set -euo pipefail
root="$1" scratch="$2" what="$3" WORK="$2/$3/work"
source "$root/tests/release-boot/release.sh"
FIXTURE="$scratch/bin/fixture"
cleanup() {
  local code=$?
  (server_stop) || [ "$code" -ne 0 ] || code=1
  rm -rf "${WORK:?}"
  exit "$code"
}
trap cleanup EXIT

containers="$scratch/$what/containers" owners="$scratch/$what/owners"
export PATH="$scratch/bin:$PATH" what containers owners calls="$scratch/$what/calls"
# A home that was started answers its readiness.
curl() {
  case "$*" in *health/ready*) return 0 ;; esac
  return 7
}
# Locus's programs are nobody's here to run. What puts them there is kept
# under another name, for the case that is of it.
eval "locus_build_as_released() $(declare -f locus_build | tail -n +2)"
locus_build() { mkdir -p "$LOCUS_BINS"; }
directories() { pgrep -f -- "standin.py .*--state $WORK/" || true; }

cell() {
  cell_new "$WORK/$1"
  if [ "${2:-}" = shared ]; then cell_directory "$WORK/$1" "$DIRECTORY_URL" "http://127.0.0.1:$DIRECTORY_PORT" 127.78.0.2 "$scratch/cert.pem"; fi
}
mkdir -p "$WORK"
case "$what" in
  two-homes)
    directory_shared dir.test "$scratch/cert.pem" "$scratch/key.pem"
    cell one shared
    cell two shared
    server_start "$WORK/one"
    server_start "$WORK/two"
    [ -n "$(directories)" ] || fail "the control: no directory runs beside two homes"
    server_stop "$WORK/one"
    [ -n "$(directories)" ] || fail "the directory was stopped under the home that is left"
    server_start "$WORK/one"
    server_stop
    [ -z "$(directories)" ] || fail "the directory outlives both homes"
    ;;
  shared-home)
    directory_shared dir.test "$scratch/cert.pem" "$scratch/key.pem"
    cell one shared
    server_start "$WORK/one"
    ;;
  locus)
    cell one
    cell_outside "$WORK/one" "$scratch/cert.pem" world.test=172.17.0.1
    cell_locus "$WORK/one"
    cell_hostname "$WORK/one" one.test
    server_start "$WORK/one"
    [ -n "$(ls "$containers" | grep -- '-locus$')" ] || fail "the control: no Locus runs beside its home"
    python3 -I - "$WORK/one" <<'PY' || fail "the cell was not told of its Locus and the world outside"
import json, os, sys
cell = sys.argv[1]
said, policy = json.load(open(f"{cell}/home.json")), json.load(open(f"{cell}/teller/policy.json"))
env = dict(line.rstrip("\n").split("=", 1) for line in open(f"{cell}/locus/env"))
locus = said["locus"]
assert said["private_hosts"] == policy["private_hosts"] == ["world.test"] and len(policy["certificate_roots"]) == 1 and "proxy" in said["listeners"]
assert locus["address"] == f"127.0.0.1:{env['LOCUS_RUNTIME_PORT']}" and locus["service"] == env["LOCUS_RUNTIME_SERVICE_ID"]
found = f"{cell}/locus/found"
known = f"{found}/homes/{said['home_id']}.json"
assert json.load(open(known)) == {"memory_bytes": None, "processors": None, "secret": locus["secret"], "v": 1}
assert os.listdir(f"{found}/homes") == [os.path.basename(known)] and os.stat(known).st_mode & 0o777 == 0o400
assert locus["identities"] == f"{found}/public/locus.json" and locus["secret"] not in open(f"{cell}/locus/env").read()
PY
    # Whoever is outside is there for every part of the home, and the Locus has nothing of the home's.
    [ "$(grep -c -- '--add-host world.test:172.17.0.1' "$calls")" -ge 3 ] || fail "a part of the home does not find the world outside"
    ! grep 'role runtime' "$calls" | grep -qE "$WORK/one/(home|teller|run)|$(sed -E 's/.*"secret": "([0-9a-f]{64})".*/\1/' "$WORK/one/home.json")" || fail "a Locus is given what is the home's, or its secret where every user reads it"
    grep 'cyfrd serve' "$calls" | grep -qF -- "--volume $WORK/one/locus/found/public:$WORK/one/locus/found/public:ro" || fail "the home is not given how it knows its Locus"
    ! grep 'cyfrd serve' "$calls" | grep -qE "$WORK/one/locus(/found)?:" || fail "the home is given what its Locus knows homes by"
    ;;
  locus-bins)
    umask 077
    mkdir -p "$WORK/tree/scripts"
    printf '#!/bin/sh\nprintf "%%s\\n" "%s" "%s"\n' "$WORK/runner" "$WORK/role" >"$WORK/tree/scripts/locus-bins.sh"
    chmod +x "$WORK/tree/scripts/locus-bins.sh"
    echo runner >"$WORK/runner"
    echo role >"$WORK/role"
    # Where another run left them, and where none did.
    for there in no yes; do
      LOCUS_BINS="$WORK/tools-$there/locus"
      [ "$there" = no ] || mkdir -p "$LOCUS_BINS"
      ROOT="$WORK/tree" locus_build_as_released
      modes="$(stat -c '%a %n' "$LOCUS_BINS" "$LOCUS_BINS/runner" "$LOCUS_BINS/role" | sed "s#$LOCUS_BINS#bins#" | paste -sd ' ')"
      [ "$modes" = '755 bins 755 bins/runner 755 bins/role' ] || fail "another user than this one reads: $modes"
    done
    ;;
  refused)
    cell one
    status=0
    cell_refused "$WORK/one" || status=$?
    [ "$status" = 78 ] || fail "what the home ended with is lost: $status"
    [ -z "$(ls -A "$containers")" ] || fail "a container is left beside a home that refused"
    ;;
  fixture)
    cell one
    server_start "$WORK/one"
    cell two
    ;;
  sign-in)
    source "$root/tests/browser/harness.sh"
    OUT="$scratch/$what/out"
    cell one
    server_fixture() { echo '{"credential":"a passkey"}'; }
    playwright_run() { ls "$OUT" >"$scratch/$what/there"; echo a cookie >"$OUT/session.cookie"; return 1; }
    browser_sign_in "$WORK/one" somebody
    ;;
  outline)
    told="$(outline '{"ok":{"token":"a-session","n":[1,true]},"error":{"reason":"not_admitted","message":"a-session"}}')"
    [ "$told" = '{"ok": {"token": "<9 characters>", "n": [1, true]}, "error": {"reason": "not_admitted", "message": "<9 characters>"}}' ] ||
      fail "an answer is told as $told"
    [ "$(outline a-session)" = '<9 characters that are no JSON>' ] || fail "what is no JSON is told as it is"
    ;;
  *)
    cell one
    case "$what" in no-locus|failed-locus-log) cell_locus "$WORK/one" ;; esac
    server_start "$WORK/one"
    ;;
esac
E2

# one WHAT EXIT WORDS: runs a case in a process of its own, and holds it to
# how it ends, what it says and what it leaves.
one() {
  local what="$1" exits="$2" words="$3" status=0 left before="$failed"
  mkdir -p "$scratch/$what/containers"
  timeout -k 5 60 bash "$scratch/driver.sh" "$root" "$scratch" "$what" >"$scratch/$what/said" 2>&1 || status=$?
  [ "$status" = "$exits" ] || { tail -n 20 "$scratch/$what/said" >&2; wrong "$what ended with $status, not $exits"; }
  grep -qF -- "$words" "$scratch/$what/said" || [ -z "$words" ] || { tail -n 20 "$scratch/$what/said" >&2; wrong "$what did not say: $words"; }
  left="$(running "$scratch/$what" | paste -sd ' ')"
  [ -z "$left" ] || wrong "$what leaves its directory running (pid $left)"
  left="$(ls -A "$scratch/$what/containers" | paste -sd ' ')"
  [ -z "$left" ] || wrong "$what leaves containers: $left"
  [ ! -f "$scratch/$what/owners" ] || [ "$(cat "$scratch/$what/owners")" = "$(id -u):$(id -g) /teller" ] ||
    wrong "$what leaves the teller's folder to $(cat "$scratch/$what/owners")"
  [ ! -e "$scratch/$what/work" ] || wrong "$what leaves its scratch folder"
  [ "$failed" != "$before" ] || echo "ok: $what"
}
one two-homes 0 ''
one setup-link 1 'gave its operator no setup link'
one teller 1 'did not start'
one home 1 'did not start'
one shared-home 1 'did not start'
one locus 0 ''
one failed-log 1 'could not follow the log'
one failed-teller-log 1 'could not collect the log'
one failed-locus-log 1 'could not collect the log'
one no-locus 1 'did not start'
one locus-bins 0 ''
one refused 0 ''
grep -q '^run --rm --name [^ ]*-once .*cyfrd serve' "$scratch/refused/calls" ||
  wrong "the control: the home that refuses was run by another docker than this test's"
one fixture 1 'cyfr-fixture runs before'
one sign-in 1 'was not signed in'
[ "$(cat "$scratch/sign-in/there")" = sign-in.json ] || wrong "the control: the browser was given no passkey"
[ -z "$(ls -A "$scratch/sign-in/out")" ] || wrong "sign-in leaves $(ls -A "$scratch/sign-in/out" | paste -sd ' ') in the output folder"
one outline 0 ''

# A quiet Teller still has bookends in each pass's Docker log. The
# closed proof refuses a lost collector or a cut-off read.
mkdir -p "$scratch/closed/cell/home"
touch "$scratch/closed/cell/home/home.db"
printf '{"probe":"synthetic-custody-control"}\n' >"$scratch/closed/canaries"
printf 'synthetic-custody-row' >"$scratch/closed/planted"
for pass in first second; do
  printf '{"t":"ready","activation":"test-%s"}\n{"t":"exit","generation":1}\n' "$pass" >"$scratch/closed/cell/boot-$pass.log"
  printf 'custody %s teller start\ncustody %s teller stop\n' "$pass" "$pass" >"$scratch/closed/cell/teller-$pass.log"
  printf 'custody %s locus start\n[Locus] runtime ready on 127.0.0.1:1\ncustody %s locus stop\n' \
    "$pass" "$pass" >"$scratch/closed/cell/locus-$pass.log"
done
closed() { node "$root/tests/teller-proof/closed.mjs" "$scratch/closed" >"$scratch/closed.said" 2>&1; }
if closed || ! grep -qF 'home holds no planted row' "$scratch/closed.said"; then
  wrong "the closed custody proof did not refuse a home without the planted row"
fi
cp "$scratch/closed/planted" "$scratch/closed/cell/home/home.db"
closed || wrong "complete custody logs were refused: $(cat "$scratch/closed.said")"
cp "$scratch/closed/cell/boot-second.log" "$scratch/boot-second.log"
cp "$scratch/closed/cell/boot-first.log" "$scratch/closed/cell/boot-second.log"
if closed || ! grep -qF 'boot-second.log repeats the first activation' "$scratch/closed.said"; then
  wrong "the closed custody proof did not refuse a replayed home log"
fi
mv "$scratch/boot-second.log" "$scratch/closed/cell/boot-second.log"

sed -i '$d' "$scratch/closed/cell/locus-first.log"
if closed || ! grep -qF 'locus-first.log lacks its stop line' "$scratch/closed.said"; then
  wrong "the closed custody proof did not refuse a cut-off Locus log"
fi
printf 'custody first locus stop\n' >>"$scratch/closed/cell/locus-first.log"
: >"$scratch/closed/cell/teller-second.log"
if closed || ! grep -qF 'teller-second.log lacks its start line' "$scratch/closed.said"; then
  wrong "the closed custody proof did not refuse an empty Teller log"
fi

# Of the proofs of many homes: a docker that has the image it is given, and no
# other to be had.
mkdir "$scratch/hosted" "$scratch/hosted/bin"
cat >"$scratch/hosted/bin/docker" <<'SH'
#!/bin/sh
echo "$*" >>"$HOSTED_CALLS"
[ "$*" = 'image inspect given:image' ]
SH
printf '#!/bin/sh\n' >"$scratch/hosted/bin/sleep"
chmod +x "$scratch/hosted/bin/docker" "$scratch/hosted/bin/sleep"
export HOSTED_CALLS="$scratch/hosted/calls"
# hosted COMMAND...: it, in a run that was given an image.
hosted() (
  set -euo pipefail
  PATH="$scratch/hosted/bin:$PATH" WORK="$scratch/hosted" HOSTED_IMAGE=given:image
  source "$root/tests/release-boot/release.sh"
  source "$root/tests/multi-home-smoke/hosted.sh"
  : >"$HOSTED_CALLS"
  "$@"
) >"$scratch/hosted/said" 2>&1
hosted hosted_build || wrong "an image that was given needs another: $(cat "$scratch/hosted/said")"
! grep -q busybox "$HOSTED_CALLS" || wrong "an image that was given has BusyBox asked for: $(cat "$HOSTED_CALLS")"
if hosted hosted_traces "$scratch/hosted" || ! grep -qF 'could not pull busybox' "$scratch/hosted/said"; then
  wrong "what looks about beside an image does not say that there is no BusyBox: $(cat "$scratch/hosted/said")"
fi
seen=$'/proc/1/root/var/lib/cyfr-hostd/homes/x\n/proc/1/root/sys/fs/cgroup/homes/x'
hosted hosted_untraced "$seen"
[ "$(cat "$scratch/hosted/said")" = process ] || wrong "a home whose processes nobody saw is taken for seen: $(cat "$scratch/hosted/said")"
hosted hosted_untraced "$seen"$'\n/proc/7/cgroup'
[ ! -s "$scratch/hosted/said" ] || wrong "a home that was seen whole is not: $(cat "$scratch/hosted/said")"
hosted hosted_untraced ''
[ "$(paste -sd ' ' "$scratch/hosted/said")" = 'folder group process' ] || wrong "nothing at all is taken for something: $(cat "$scratch/hosted/said")"

[ "$failed" = 0 ] || exit 1
echo "release-test: all cases passed"
