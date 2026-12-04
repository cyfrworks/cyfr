#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# tests/desktop-proof/launch.sh judges a launch by the app's own status,
# recorded as the app ends, and not by xvfb-run's after its housekeeping.
# The launch runs as written, in a container of ubuntu:24.04 (the client's
# base), since it refuses a computer that can reach Docker, with stand-ins
# on PATH: dbus-run-session and xvfb-run run the command they are given,
# and xvfb-run then ends as its clean_up does when its directory's removal
# fails (exit 5) when a case says so; timeout ends the launch after 3 s
# for the launch's 900; and the app writes its RESULT, then ends as the
# case says: by its own kill, by ignoring its end, or with 3.
#
# It needs bash, Docker and ubuntu:24.04 (pulled when missing).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-desktop-launch-test.XXXXXX")
NAME="${PROOF_RUN_PREFIX:-}cyfr-desktop-launch-test-$$"
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$S"' EXIT

case_name=
fail() { echo "FAIL: $case_name: $*" >&2; exit 1; }
begin() { case_name=$1; echo "case $case_name"; }

mkdir -p "$S/bin" "$S/out"
cat >"$S/bin/dbus-run-session" <<'EOF'
#!/bin/sh
[ "$1" = -- ] && shift
DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent "$@"
EOF
cat >"$S/bin/xvfb-run" <<'EOF'
#!/bin/sh
while :; do case "$1" in -a) shift ;; -s) shift 2 ;; *) break ;; esac; done
DISPLAY=:99 XAUTHORITY=/tmp/xvfb-run.stand-in/Xauthority "$@" 2>&1
code=$?
if [ "$(cat "$FIXTURE/xvfb-exit")" = 5 ]; then
  echo "xvfb-run: error: problem while cleaning up temporary directory" >&2
  exit 5
fi
exit "$code"
EOF
cat >"$S/bin/timeout" <<'EOF'
#!/bin/sh
shift
exec /usr/bin/timeout 3 "$@"
EOF
cat >"$S/bin/app" <<'EOF'
#!/bin/sh
f="$CYFR_DESKTOP_PROOF_FIXTURE"
echo $$ >"$f/app.pid"
echo "RESULT $CYFR_DESKTOP_PROOF_PHASE passed" >>"$f/out/proof.txt"
case "$(cat "$f/end")" in
  kill) kill -9 $$ ;;
  ignore) trap '' TERM; while :; do sleep 1; done ;;
  three) exit 3 ;;
esac
EOF
# One launch of one phase: CASE END XVFB_EXIT. The app's output is read
# from the launch's pipe to its end, once no app is left to write it.
cat >"$S/bin/case" <<'EOF'
#!/bin/bash
f=$(mktemp -d)
mkdir "$f/out"
echo '{"home": "https://x.test"}' >"$f/inputs.json"
echo "$2" >"$f/end"
echo "$3" >"$f/xvfb-exit"
mkfifo "$f/app-output"
cat "$f/app-output" >"/s/out/$1.app" &
reader=$!
code=0
PATH=/s/bin:$PATH bash /launch.sh proof /s/bin/app https://x.test "$f" p >"/s/out/$1.run" 2>"/s/out/$1.err" || code=$?
kill -9 "$(cat "$f/app.pid")" 2>/dev/null
wait "$reader"
echo "$code" >"/s/out/$1.exit"
EOF
chmod +x "$S/bin/"*

docker image inspect ubuntu:24.04 >/dev/null 2>&1 || "$ROOT/scripts/ci/retry.sh" docker pull -q ubuntu:24.04 >/dev/null
docker run --rm --name "$NAME" --network none --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$ROOT/tests/desktop-proof/launch.sh:/launch.sh:ro" -v "$S:/s" ubuntu:24.04 bash -c '
    /s/bin/case kill kill 0
    /s/bin/case housekeeping kill 5
    /s/bin/case ignored ignore 0
    /s/bin/case three three 0'

# exit, stdout, stderr of one case
got() { cat "$S/out/$1.exit"; }
says() { grep -qxF -- "$2" "$S/out/$1.run"; }
notes() { grep -qxF -- "$2" "$S/out/$1.err"; }

begin "the app ends by its own kill: the launch passes"
[ "$(got kill)" = 0 ] || fail "launch.sh exited $(got kill): $(cat "$S/out/kill.run")"
says kill "RESULT p passed" || fail "no RESULT line"
[ ! -s "$S/out/kill.err" ] || fail "it noted $(cat "$S/out/kill.err")"

begin "the app ends by its own kill and xvfb-run's clean_up exits 5: the launch passes, and xvfb-run's 5 is noted"
[ "$(got housekeeping)" = 0 ] || fail "launch.sh exited $(got housekeeping): $(cat "$S/out/housekeeping.run")"
notes housekeeping "note: the p launch's display and bus ended 5, after the app's 137 status" ||
  fail "the note was $(cat "$S/out/housekeeping.err")"
grep -qxF "xvfb-run: error: problem while cleaning up temporary directory" "$S/out/housekeeping.app" ||
  fail "the stand-in's error is not in the app's output"

begin "the app ignores its end and the timeout ends the launch: it fails, its status unrecorded"
[ "$(got ignored)" = 1 ] || fail "launch.sh exited $(got ignored)"
says ignored "FAIL proof: the p launch passed and did not end by itself (exit unrecorded, ended by the timeout)" ||
  fail "it said $(cat "$S/out/ignored.run")"

begin "the app exits 3: the launch fails"
[ "$(got three)" = 1 ] || fail "launch.sh exited $(got three)"
says three "FAIL proof: the p launch passed and did not end by itself (exit 3)" || fail "it said $(cat "$S/out/three.run")"

echo "PASS: tests/desktop-launch-test.sh"
