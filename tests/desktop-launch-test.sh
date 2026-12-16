#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# tests/desktop-proof/launch.sh judges a launch by the app's own status,
# recorded as the app ends, and not by xvfb-run's after its housekeeping;
# a launch its timeout ended fails whatever the app recorded. The launch
# runs as written, with stand-ins: on PATH, dbus-run-session and xvfb-run
# run the command they are given, and xvfb-run then ends as its clean_up
# does when its directory's removal fails (exit 5), or outlasts the
# timeout, when a case says so; timeout ends the launch after 3 s for the
# launch's 900; and the app writes its RESULT, then ends as the case says:
# by its own kill, by ignoring its end, or with 3. Through BASH_ENV, shell
# functions stand in for the client's preflight: no docker program, no
# Docker socket, and no earlier launch's cyfr to wait for.
#
# It needs bash, coreutils and python3 (3.9 or later), and no network.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-desktop-launch-test.XXXXXX")
export S ROOT
trap 'rm -rf "$S"' EXIT

case_name=
fail() { echo "FAIL: $case_name: $*" >&2; exit 1; }
begin() { case_name=$1; echo "case $case_name"; }

mkdir -p "$S/bin" "$S/out"
cat >"$S/preflight" <<'EOF'
function command {
  if [[ $# == 2 && $1 == -v && $2 == docker ]]; then return 1; fi
  builtin command "$@"
}
function [ {
  if [[ $# == 3 && $1 == -e && $2 == /var/run/docker.sock ]]; then return 1; fi
  builtin [ "$@"
}
function seq {
  if [[ $# == 1 && $1 == 100 ]]; then return 0; fi
  builtin command seq "$@"
}
EOF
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
case "$(cat "$FIXTURE/xvfb-end")" in
  5) echo "xvfb-run: error: problem while cleaning up temporary directory" >&2; exit 5 ;;
  held) sleep 10 ;;
esac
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
# One launch of one phase: CASE END XVFB_END. An app left ignoring its end
# is killed, by a pidfd once its command line is the stand-in's; the
# app's output is then read from the launch's pipe to its end.
cat >"$S/bin/case" <<'EOF'
#!/bin/bash
f=$(mktemp -d "$S/fixture.XXXXXX")
mkdir "$f/out"
echo '{"home": "https://x.test", "directory": "https://dir.test"}' >"$f/inputs.json"
echo "$2" >"$f/end"
echo "$3" >"$f/xvfb-end"
mkfifo "$f/app-output"
cat "$f/app-output" >"$S/out/$1.app" &
reader=$!
code=0
BASH_ENV="$S/preflight" PATH="$S/bin:$PATH" bash "$ROOT/tests/desktop-proof/launch.sh" proof "$S/bin/app" \
  https://x.test "$f" p >"$S/out/$1.run" 2>"$S/out/$1.err" || code=$?
if [ "$2" = ignore ]; then
  python3 -I - "$S/bin/app" "$f/app.pid" <<'KILL'
import os, signal, sys
from pathlib import Path
pid = int(Path(sys.argv[2]).read_text())
try:
    fd = os.pidfd_open(pid)
    if os.fsencode(sys.argv[1]) in Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0"):
        signal.pidfd_send_signal(fd, signal.SIGKILL)
except ProcessLookupError:
    pass
KILL
fi
wait "$reader"
echo "$code" >"$S/out/$1.exit"
EOF
chmod +x "$S/bin/"*

"$S/bin/case" kill kill 0
"$S/bin/case" housekeeping kill 5
"$S/bin/case" held kill held
"$S/bin/case" ignored ignore 0
"$S/bin/case" three three 0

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

begin "the app ends by its own kill and its display is still held at the timeout: the launch fails"
[ "$(got held)" = 1 ] || fail "launch.sh exited $(got held): $(cat "$S/out/held.run")"
says held "FAIL proof: the p launch passed and did not end by itself (the app ended with 137 and its display and bus were still held at the timeout)" ||
  fail "it said $(cat "$S/out/held.run")"

begin "the app ignores its end and the timeout ends the launch: it fails, its status unrecorded"
[ "$(got ignored)" = 1 ] || fail "launch.sh exited $(got ignored)"
says ignored "FAIL proof: the p launch passed and did not end by itself (the app's status unrecorded, ended by the timeout)" ||
  fail "it said $(cat "$S/out/ignored.run")"

begin "the app exits 3: the launch fails"
[ "$(got three)" = 1 ] || fail "launch.sh exited $(got three)"
says three "FAIL proof: the p launch passed and did not end by itself (the app exited 3)" || fail "it said $(cat "$S/out/three.run")"

echo "PASS: tests/desktop-launch-test.sh"
