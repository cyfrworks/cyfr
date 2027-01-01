#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Tests the cap on a run's memory (scripts/lib/cap.sh) with processes that
# hold more and less than it: scripts/cap-test.sh
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-cap-test.XXXXXX")
trap 'rm -rf "$S"' EXIT
fail() {
  echo "cap-test: $1" >&2
  exit 1
}

# One that holds as many megabytes as it is told, for three seconds.
cat >"$S/holds.py" <<'PY'
import sys, time
held = bytearray(int(sys.argv[1]) * 1024 * 1024)
for at in range(0, len(held), 4096): held[at] = 1
time.sleep(3)
print("went on")
PY
# A run as a script's is: what it starts is a child of a child.
cat >"$S/run.sh" <<'SH'
set -uo pipefail
source "$1/lib/cap.sh"
cap_start 200
status=0
bash -c 'python3 -I "$1" "$2"; exit "$?"' _ "$2" "$3" || status=$?
cap_end || echo "capped"
echo "status $status"
SH

began=$SECONDS
TMPDIR=$S bash "$S/run.sh" "$PWD" "$S/holds.py" 400 >"$S/out" 2>"$S/err"
grep -qx 'status 137' "$S/out" || fail "one over the cap was not killed: $(cat "$S/out" "$S/err")"
grep -qx 'capped' "$S/out" || fail "the run was not told that one was killed"
grep -q 'went on' "$S/out" && fail "one over the cap went on"
[ "$(grep -c "^==> memory cap: python3 .*holds.py 400 held [0-9]* MB and was killed by this cap .*: 200 MB is the most" "$S/err")" = 2 ] || fail "it is not said as it is killed and at the end, by its name, with what it held and the cap: $(cat "$S/err")"
[ $((SECONDS - began)) -lt 10 ] || fail "it took $((SECONDS - began)) s"

# A machine too busy to write at once says it whole as well.
mkdir "$S/late"
cat >"$S/late/tee" <<'SH'
#!/usr/bin/env bash
said=$(cat)
sleep 1
printf '%s\n' "$said" >>"$2"
sleep 1
printf '%s\n' "$said"
SH
chmod +x "$S/late/tee"
PATH=$S/late:$PATH TMPDIR=$S bash "$S/run.sh" "$PWD" "$S/holds.py" 400 >"$S/out" 2>"$S/err"
grep -qx 'capped' "$S/out" || fail "a busy machine's run was not told that one was killed"
[ "$(grep -c '^==> memory cap: ' "$S/err")" = 2 ] || fail "a busy machine does not say it twice: $(cat "$S/err")"

# One under it goes on, and so does one over it that is not the run's.
python3 -I "$S/holds.py" 400 >"$S/other" &
other=$!
TMPDIR=$S bash "$S/run.sh" "$PWD" "$S/holds.py" 50 >"$S/out" 2>"$S/err"
[ "$(cat "$S/out")" = $'went on\nstatus 0' ] && [ ! -s "$S/err" ] || fail "one under the cap did not go on by itself: $(cat "$S/out" "$S/err")"
wait "$other" || fail "a process of another run was killed"

[ -z "$(find "$S" -name 'cyfr-cap.*')" ] || fail "it left its file: $(ls "$S")"
echo "cap-test: ok"
