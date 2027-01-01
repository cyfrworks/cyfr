#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/github-check.sh from a repository in a folder of this machine: `gh`
# is a stand-in for GitHub, which runs here, by one-check.yml's own last step,
# the command it is asked to start, on the branch that was pushed; `sleep` is
# over at once; and the runs and their places are kept in that folder too. Then what scripts/ci/command-needs.sh finds a command needs.
set -euo pipefail

# None of its waits is for ever: after ten minutes it says where it stands.
# HUP ends what it ends by default, also where whoever started this ignores it,
# as under nohup: a shell cannot take that back.
[ -n "${GITHUB_CHECK_TEST_BOUND:-}" ] || GITHUB_CHECK_TEST_BOUND=yes exec env --default-signal=HUP timeout --foreground 600 bash "${BASH_SOURCE[0]}"

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-github-check-test.XXXXXX")
S=$(cd "$S" && pwd -P)
# What follows the runs, by what each is told.
followers() { pgrep -f "^bash $root/scripts/lib/github-run.sh $S/kept/"; }
started=()
trap 'kill -KILL "${started[@]}" $(followers) 2>/dev/null || :; rm -rf "$S" || :' EXIT
trap 'fail "it was ended, or took ten minutes, in: $BASH_COMMAND; still going are $(grep -L "^_EXIT=" "$S"/said.* 2>/dev/null | xargs -r tail -vn 2)
$(ps -eo pid,ppid,stat,etime,args | grep -F "$S" | grep -v grep)"' HUP INT TERM
case_name=
begin() { case_name=$1; echo "case $1"; }
fail() { echo "FAIL: $case_name: $*" >&2; exit 1; }
trap 'fail "exit $? of: $BASH_COMMAND"' ERR

export GH=$S/gh GITHUB_CHECK_LOCK=$S/places GITHUB_CHECK_LOOK_SECONDS=0
mkdir "$S/bin" "$GH" "$S/kept"
# The step's script, as the workflow has it.
awk '/^      - name: Test by the command$/ { step = 1 } step && body { print substr($0, 11) } step && /^        run: \|$/ { body = 1 }' \
  "$root/.github/workflows/one-check.yml" >"$GH/step"
grep -q '_COMMAND_EXIT' "$GH/step" || { echo 'one-check.yml has no such step' >&2; exit 1; }
cat >"$S/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Each run is a folder by its number: its branch, how often it was seen, its log
# and what it was told: HOLD, the file it goes on until, UNLISTED, that newer
# runs push it out of the list, and NOT_ENDED. It is queued when it is first
# seen, then in progress, and then over.
state() { # RUN
  local seen=0 hold=''
  read -r seen 2>/dev/null <"$GH/$1/seen"
  echo "$((seen + 1))" >"$GH/$1/seen"
  read -r hold 2>/dev/null <"$GH/$1/hold"
  case $seen in
    0) state='queued null' ;;
    1) state='in_progress null' ;;
    *) state='completed success'
      [ ! -e "$GH/$1/not-ended" ] || state='completed timed_out'
      [ -z "$hold" ] || [ -e "$hold" ] || state='in_progress null' ;;
  esac
}
# Answers what stdin says, or that it is what the caller has already.
answer() {
  local said tag
  said=$(cat)
  tag=W/\"$(cksum <<<"$said" | cut -d' ' -f1)\"
  if [[ $asked == *"If-None-Match: $tag"* ]]; then printf 'HTTP/2.0 304 Not Modified\r\nEtag: %s\r\n\r\n' "$tag"; exit 1; fi
  printf 'HTTP/2.0 200 OK\r\nEtag: %s\r\n\r\n%s\n' "$tag" "$said"
}
asked=$*
# Whether the list does not have run $1 yet, as often as it was told.
late() {
  local left
  read -r left 2>/dev/null <"$1/late" && [ "$left" -gt 0 ] && echo "$((left - 1))" >"$1/late"
}
# GitHub takes no calls until the time that is in the file, if there is one.
if read -r until 2>/dev/null <"$GH/closed" && [ "$(date +%s)" -lt "$until" ]; then
  echo "$*" >>"$GH/refused"
  printf 'HTTP/2.0 403 Forbidden\r\nX-Ratelimit-Remaining: 0\r\nX-Ratelimit-Reset: %s\r\n\r\n{}' "$until"
  echo 'gh: API rate limit exceeded' >&2
  exit 1
fi
headers() { printf 'HTTP/2.0 200 OK\r\n\r\n'; }
printf '%s\n' "$*" >>"$GH/calls"
for word; do case $word in repos/*) path=${word#*/actions/} ;; esac; done
case $path in
  workflows/one-check.yml/dispatches)
    for word; do case $word in ref=*) branch=${word#ref=} ;; 'inputs[command]='*) command=${word#*]=} ;; esac; done
    [ -z "${REFUSED:-}" ] || { printf 'HTTP/2.0 422 Unprocessable Entity\r\n\r\n{}'; echo 'gh: refused' >&2; exit 1; }
    run=1$(tr -dc 0-9 <<<"${branch##*/}" | tail -c 9)
    mkdir "$GH/$run"
    printf '%s' "$branch" >"$GH/$run/branch"
    [ -z "${HOLD:-}" ] || echo "$HOLD" >"$GH/$run/hold"
    [ -z "${UNLISTED:-}" ] || touch "$GH/$run/unlisted"
    [ -z "${NOT_ENDED:-}" ] || touch "$GH/$run/not-ended"
    # A clone by copying fails when another's push ends beside it.
    git clone --quiet --no-local --branch "$branch" "$(git remote get-url origin)" "$GH/$run/tree"
    { echo 'Set up, and what is said there'
      echo "  COMMAND: $command"
      if [ -z "${NOT_SET_UP:-}" ]; then
        (cd "$GH/$run/tree" && COMMAND=$command bash -e "$GH/step") || true
      fi
      echo 'Post job cleanup.'; } >"$GH/$run/said"
    [ -z "${NOT_ENDED:-}" ] || sed -i '/^_COMMAND_EXIT=/,$d' "$GH/$run/said"
    { printf '\xef\xbb\xbf'; sed 's/^/2026-12-30T06:00:00.1234567Z /' "$GH/$run/said"; } >"$GH/$run/log"
    [ -z "${LATE:-}" ] || echo "$LATE" >"$GH/$run/late"
    [ -z "${LOST:-}" ] || { echo 'gh: the answer was lost' >&2; exit 1; }
    headers
    echo "run $run https://github.invalid/runs/$run" ;;
  workflows/one-check.yml/runs\?branch=*)
    branch=${path#*branch=} branch=${branch%%&*}
    headers
    while [ -e "$GH/list-waits" ]; do sleep 1; done
    # An answer that breaks off says nothing, though it began well.
    if read -r broken 2>/dev/null <"$GH/broken" && [ "$broken" -gt 0 ]; then echo "$((broken - 1))" >"$GH/broken"; exit 1; fi
    for run in "$GH"/[0-9]*; do [ "$(cat "$run/branch" 2>/dev/null)" != "$branch" ] || late "$run" || echo "run ${run##*/} https://github.invalid/runs/${run##*/}"; done ;;
  runs/*/cancel)
    if [ -e "$GH/no-cancel" ]; then printf 'HTTP/2.0 500 Internal Server Error\r\n\r\n{}'; echo 'gh: it cannot' >&2; exit 1; fi
    path=${path%/cancel}; touch "$GH/${path#runs/}/stopped" ;;
  runs/*/logs) headers; path=${path%/logs}; python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.stdout.buffer, "w") as archive:
    archive.write(sys.argv[1], "0_The command.txt")
    archive.writestr("The command/1_Set up job.txt", "a step\n")' "$GH/${path#runs/}/log" ;;
  'workflows/one-check.yml/runs?event=workflow_dispatch&per_page=100')
    # GitHub does not answer now and then, and once, if there is that file, for
    # longer than anybody waits.
    if rm "$GH/hangs" 2>/dev/null; then exec tail -f /dev/null; fi
    read -r looks 2>/dev/null <"$GH/looks"
    echo "$((looks + 1))" >"$GH/looks"
    [ "$((looks % 7))" != 5 ] || { echo 'gh: 502' >&2; exit 1; }
    for run in "$GH"/[0-9]*; do
      [ -e "$run/log" ] && [ ! -e "$run/unlisted" ] || continue
      state "${run##*/}"
      echo "run ${run##*/} $state"
    done | answer ;;
  runs/*) state "${path#runs/}"; answer <<<"run $state" ;;
  *) echo "gh: $path is not asked for" >&2; exit 2 ;;
esac
STUB
printf '#!/bin/sh\nexec %s 0.03\n' "$(command -v sleep)" >"$S/bin/sleep"
chmod +x "$S"/bin/*
export PATH=$S/bin:$PATH TMPDIR=$S/kept
export GIT_CONFIG_GLOBAL=$S/gitconfig GIT_CONFIG_NOSYSTEM=1
git config --file "$S/gitconfig" user.name test
git config --file "$S/gitconfig" user.email test@test.invalid
git config --file "$S/gitconfig" init.defaultBranch main

git init --quiet --bare "$S/origin"
git init --quiet "$S/home"
cd "$S/home"
git remote add origin "$S/origin"
echo before >file
git add . && git commit --quiet -m before
mkdir -p .github/workflows
echo '      arm64:' >.github/workflows/one-check.yml
echo committed >file
git add . && git commit --quiet -m now
mine=$(git rev-parse HEAD)

check() { timeout 60 bash "$root/scripts/github-check.sh" "$@" >"$S/out" 2>"$S/err"; }
# What it says between its first line and its last, which name one process.
ends() { # STATUS SAID
  local pid
  pid=$(sed -n '1s/^_START=//p' "$S/out")
  [ "$(cat "$S/out")" = "_START=$pid${2:+$'\n'$2}"$'\n'"_EXIT=$pid $1" ] || fail "it said: $(cat "$S/out" "$S/err")"
  [ -z "$(git ls-remote origin)" ] || fail "a branch is left: $(git ls-remote origin)"
}
# Whether nothing of any run is left, here or at GitHub.
gone() { [ -z "$(git ls-remote origin)" ] && [ -z "$(find "$S" -maxdepth 1 -name 'places.line*')$(ls "$S/kept")" ]; }
exits() { # STATUS COMMAND...
  local want=$1 got=0
  shift
  "$@" || got=$?
  [ "$got" = "$want" ] || fail "exit $got, not $want: $*: $(cat "$S/err" "$S/said.${2:-}" 2>/dev/null)"
}

# Starts one that goes on until the file FILE is there, from the folder it is
# called in, and leaves its number in $last and what it says in $S/said.<number>.
# Its command is `echo N`, N counted up in $n, and its options are those of $with.
n=0 with=()
held() { # FILE [COMMAND...]
  local file=$1
  shift
  [ "$#" -gt 0 ] || { n=$((n + 1)); set -- echo "$n"; }
  HOLD=$file bash -c 'said=$1; shift; exec bash "$0" "$@" >"$said.$$" 2>&1' "$root/scripts/github-check.sh" "$S/said" ${with[@]+"${with[@]}"} -- "$@" &
  last=$!; started+=("$last")
}
runs() { grep -qsx '==> github-check: running' "$S/said.$1"; }
waits() { grep -qsF "==> github-check: queued here, $2 waiting: $3 of ${5:-24} run, $4 of 3 from this worktree" "$S/said.$1"; }
left_with() { ls "$S"/kept/*/"$1" >/dev/null 2>&1; }
dispatched() { grep -c dispatches "$GH/calls"; }
soon() { # COMMAND...
  for _ in $(seq 2000); do ! "$@" || return 0; sleep 1; done
  fail "never: $*: there is $(git ls-remote origin | cut -f2 | xargs) $(cd "$S" && ls -d places.line* kept/*/* 2>/dev/null | xargs), and last was said $(cat "$S"/said.* 2>/dev/null | tail -n 5)"
}

begin 'the command gets its words whole, and what it says and how it ends come back'
said=$'two  words|$HOME|a\'b\n::error::no order\nto stderr\n\nno last newline'
exits 7 check -- bash -c 'printf "%s|%s|%s\n::error::no order\n" "$@"; echo to stderr >&2; printf "\nno last newline"; exit 7' - 'two  words' '$HOME' "a'b"
ends 7 "$said"
exits 0 check true
ends 0 ''

begin 'a run is two calls to GitHub, its start and its log, and what it does is read from the list of all'
: >"$GH/calls"
exits 0 check true
[ "$(grep -cv 'runs?event=workflow_dispatch&per_page=100' "$GH/calls")" = 2 ] || fail "$(grep -v per_page=100 "$GH/calls")"
UNLISTED=1 exits 3 check -- bash -c 'echo pushed out; exit 3'
ends 3 'pushed out'

begin 'a look that GitHub leaves without an answer ends, and the next one is had'
touch "$GH/hangs"
GITHUB_CHECK_ANSWER_SECONDS=2 exits 3 check -- bash -c 'exit 3'
[ ! -e "$GH/hangs" ] || fail 'no look was left without an answer'

begin 'while GitHub takes no calls nothing is asked of it, and a check is started, followed and read after it'
echo "$(($(date +%s) + 11))" >"$GH/closed"
: >"$GH/refused"
exits 3 check -- bash -c 'echo late; exit 3'
ends 3 late
grep -q 'takes no more calls of this account until' "$S/err" || fail 'it does not say so'
[ "$(wc -l <"$GH/refused")" = 1 ] || fail "it goes on asking: $(cat "$GH/refused")"
rm -f "$S/open"
HOLD=$S/open bash "$root/scripts/github-check.sh" -- bash -c 'echo late; exit 3' >"$S/out" 2>"$S/err" & one=$!
for _ in $(seq 2000); do ! grep -qx '==> github-check: running' "$S/err" || break; sleep 1; done
echo "$(($(date +%s) + 11))" >"$GH/closed"
: >"$GH/refused"
touch "$S/open"
exits 3 wait "$one"
ends 3 late
[ "$(wc -l <"$GH/refused")" -le 1 ] || fail "it goes on asking: $(cat "$GH/refused")"
echo 0 >"$GH/closed"

# What starts a follower waits, each time, until the test has let it go, or
# starts none while the file `broken` is there.
mkdir "$S/hold"
export HELD=$S/held
cat >"$S/hold/setsid" <<STUB
#!/usr/bin/env bash
[ ! -e "\$HELD/broken" ] || exit 1
echo >>"\$HELD/starting"
for _ in \$(seq 3000); do [ ! -e "\$HELD/go" ] || exec $(command -v setsid) "\$@"; sleep 1; done
exit 1
STUB
chmod +x "$S/hold/setsid"
hold() { rm -rf "$HELD"; mkdir "$HELD"; }

begin 'no look has the lock of a run at any time while what follows it starts'
hold
: >"$GH/calls"
PATH=$S/hold:$PATH held "$S/none" bash -c 'exit 3' && one=$last
soon test -e "$HELD/starting"
if flock -n -x "$S"/kept/*/follower true; then fail 'a look has it, and what starts then does not'; fi
exits 0 check -- true
[ "$(dispatched)" = 1 ] || fail 'another check starts it as well'
touch "$HELD/go" "$S/none"
exits 3 wait "$one"
rm "$S/none"
[ "$(dispatched)" = 2 ] || fail "it is started $(($(dispatched) - 1)) times"
soon gone

begin 'a check that nothing could be started for is started once when it is asked again, and goes when another is asked'
for again in 'exits 3 check -- bash -c "exit 3"' 'exits 0 check -- true'; do
  hold
  touch "$HELD/go"
  touch "$HELD/broken"
  : >"$GH/calls"
  PATH=$S/hold:$PATH exits 125 check -- bash -c 'exit 3'
  grep -q 'nothing follows the run for long' "$S/err" || fail 'it does not say why'
  [ -n "$(ls "$S/kept")" ] && [ "$(dispatched)" = 0 ] || fail 'this is no check that was left before it started'
  rm "$HELD/broken"
  PATH=$S/hold:$PATH eval "$again"
  # What follows it is started for the one that is asked for, and for no other.
  [ "$(wc -l <"$HELD/starting")" = 1 ] || fail "after $again: something is started for the one that was left"
  [ "$(dispatched)" = 1 ] || fail "after $again: $(dispatched) are started"
  soon gone
done

begin 'who passes a check that waits here does not hold it as one who waits for it'
# Notes each file whose lock is tried.
mkdir "$S/noted"
cat >"$S/noted/flock" <<STUB
#!/usr/bin/env bash
file=\${*: -1}
if [ "\$file" = true ]; then echo "\${*: -2:1}"; else readlink "/proc/\$\$/fd/\$file"; fi >>"$S/tried"
exec $(command -v flock) "\$@"
STUB
chmod +x "$S/noted/flock"
rm -f "$S/open"
for _ in 1 2 3; do held "$S/open" && soon runs "$last"; done
held "$S/open" && four=$last && soon waits "$four" '1 of 1' 3 3
git worktree add --quiet --detach "$S/passer"
(cd "$S/passer" && PATH=$S/noted:$PATH exits 0 check -- true) || exit 1
waiting=$(ls -d "$S"/kept/*."$four")
if grep -qxF "$waiting/asker" "$S/tried"; then fail 'it takes the lock of who waits'; fi
grep -qxF "$waiting/follower" "$S/tried" || fail 'it does not pass it'
touch "$S/open"
for each in "${started[@]}"; do wait "$each" 2>/dev/null || :; done
started=()
soon gone

begin 'a folder whose result is taken is there whole or not at all'
# A folder that is removed is held when half of it is gone.
mkdir "$S/half"
cat >"$S/half/rm" <<STUB
#!/usr/bin/env bash
last=\${*: -1}
if [ -e "\$last/status" ]; then
  $(command -v rm) -f "\$last"/{status,branch,run,own}
  touch "\$HELD/half"
  for _ in \$(seq 3000); do [ ! -e "\$HELD/go" ] || break; sleep 1; done
fi
exec $(command -v rm) "\$@"
STUB
chmod +x "$S/half/rm"
hold
: >"$GH/calls"
PATH=$S/half:$PATH held "$S/none" bash -c 'exit 3' && one=$last && soon runs "$one"
touch "$S/none"
soon test -e "$HELD/half"
rm "$S/none"
found=$(ls -d "$S"/kept/cyfr-github-check.[0-9a-f]* 2>/dev/null || :)
[ -z "$found" ] || fail "half of it is found: $(ls "$found")"
exits 3 check -- bash -c 'exit 3'
[ "$(dispatched)" = 2 ] || fail "$(dispatched) are started for two that are asked for"
touch "$HELD/go"
exits 3 wait "$one"
soon gone

begin 'it runs on the files and the parents of the commit it is asked of, and on a commit of its own'
echo 'not committed' >file
exits 0 check -- bash -c 'cat file; git rev-parse HEAD^; git rev-parse HEAD'
grep -q 'not committed here' "$S/err" || fail 'it does not say that a change is not in it'
mapfile -t lines <"$S/out"
[ "${lines[1]} ${lines[2]}" = "committed $(git rev-parse HEAD^)" ] || fail "${lines[*]}"
[ "${lines[3]}" != "$mine" ] || fail 'it is written on the commit itself'
[ "$(git rev-parse HEAD)" = "$mine" ] && [ "$(cat file)" = 'not committed' ] || fail 'the checkout is changed'
git checkout --quiet file

begin 'a commit without the workflow, one that is none, and no command are refused before anything is pushed'
: >"$GH/calls"
exits 64 check -r HEAD^ -- true
exits 64 check -r nothing -- true
git checkout --quiet --detach
echo 'from before there was a choice' >.github/workflows/one-check.yml
git commit --quiet --all -m older
exits 64 check -a -- true
exits 64 check
exits 64 check -x true
[ ! -s "$GH/calls" ] && [ -z "$(git ls-remote origin)" ] || fail 'GitHub is asked'
exits 0 check -- true
if grep -q arm64 "$GH/calls"; then fail 'a workflow that has no choice is given one'; fi
git checkout --quiet main

begin 'two at once on one commit each get their own'
bash "$root/scripts/github-check.sh" -- bash -c 'echo one; exit 3' >"$S/one" 2>&1 & one=$!
bash "$root/scripts/github-check.sh" -- bash -c 'echo two; exit 4' >"$S/two" 2>&1 & two=$!
exits 3 wait "$one"
exits 4 wait "$two"
grep -qx one "$S/one" && ! grep -qx two "$S/one" && grep -qx two "$S/two" || fail 'they met'

begin 'a run whose start was answered to nobody is found by its branch, and started once'
: >"$GH/calls"
LOST=1 exits 5 check -- bash -c 'exit 5'
ends 5 ''
[ "$(dispatched)" = 1 ] || fail 'it is started again'
: >"$GH/calls"
LOST=1 LATE=4 exits 5 check -- bash -c 'exit 5'
ends 5 ''
[ "$(dispatched)" = 1 ] || fail 'one that GitHub does not list at once is started again'

begin 'a start that GitHub never answered for is not made again, and it is said that it may be running'
for late in 5 6 1000; do
  : >"$GH/calls"
  want=125
  [ "$late" -ge 6 ] || want=5
  LOST=1 LATE=$late exits "$want" check -- bash -c 'exit 5'
  [ "$(dispatched)" = 1 ] || fail "with $late answers that do not list it: $(dispatched) starts"
done
branch=$(sed -n 's/.*it may be running, or start yet.* the branch \([^ ,]*\),.*/\1/p' "$S/err")
[ -n "$branch" ] || fail "it says: $(cat "$S/err")"
[ -n "$(git ls-remote origin "refs/heads/$branch")" ] || fail 'the branch it would be of is taken away'
git ls-remote origin | cut -f2 | xargs git push --quiet --delete origin
soon gone
# Who asks for the same after that is told so asks for another.
: >"$GH/calls"
exits 5 check -- bash -c 'exit 5'
[ "$(dispatched)" = 1 ] || fail 'it is not started when it is asked for again'
soon gone

begin 'an answer that breaks off does not say that there is no run'
echo 9 >"$GH/broken"
: >"$GH/calls"
LOST=1 exits 5 check -- bash -c 'exit 5'
[ "$(cat "$GH/broken")" = 0 ] && [ "$(dispatched)" = 1 ] || fail "$(dispatched) starts, with $(cat "$GH/broken") answers left to break off"
soon gone

begin 'one that was not found while nobody waited is looked for again when the same is asked'
rm -f "$S/open"
: >"$GH/calls"
touch "$GH/list-waits"
LOST=1 LATE=1000 held "$S/open" bash -c 'exit 5' && one=$last
soon left_with starting
kill -TERM "$one"
exits 143 wait "$one"
rm "$GH/list-waits"
soon left_with status
# A check of anything else leaves it.
exits 0 check -- true
left_with starting || fail 'another check took it away'
echo 0 | tee "$GH"/[0-9]*/late >/dev/null
touch "$S/open"
exits 5 check -- bash -c 'exit 5'
[ "$(dispatched)" = 2 ] || fail 'it is started again'
soon gone

begin 'a start that is not answered for is found before it is stopped, or it is said that it was not'
rm -f "$S/open" "$GH"/*/stopped
: >"$GH/calls"
touch "$GH/list-waits"
LOST=1 LATE=2 held "$S/open" bash -c 'exit 5' && one=$last
soon grep -q 'runs?branch=' "$GH/calls"
exits 0 check --stop & stops=$!
soon left_with stop
rm "$GH/list-waits"
exits 125 wait "$one"
exits 0 wait "$stops"
grep -qx '==> github-check: the run is stopped' "$S/said.$one" || fail "it says: $(cat "$S/said.$one")"
[ "$(find "$GH" -name stopped | wc -l)" = 1 ] && [ "$(dispatched)" = 1 ] || fail 'the run it started goes on'
soon gone
# Never found, and nobody but who stops it hears of it.
touch "$GH/list-waits"
LOST=1 LATE=1000 held "$S/open" bash -c 'exit 5' && one=$last
soon left_with starting
kill -TERM "$one"
exits 143 wait "$one"
(exits 1 check --stop) & stops=$!
soon left_with stop
rm "$GH/list-waits"
exits 0 wait "$stops"
grep -q 'so it could not be stopped: it may be running' "$S/err" || fail "--stop says: $(cat "$S/err")"
[ -n "$(git ls-remote origin)" ] || fail 'the branch it would be of is taken away'
git ls-remote origin | cut -f2 | xargs git push --quiet --delete origin
rm -rf "$S"/kept/*
# Found, and GitHub does not stop it.
touch "$GH/no-cancel"
held "$S/open" bash -c 'exit 5' && one=$last && soon runs "$one"
# Who waits is told, and --stop where it is there first.
check --stop || :
exits 125 wait "$one"
grep -q 'could not be stopped, and may go on: gh: it cannot' "$S/said.$one" || fail "it says: $(cat "$S/said.$one")"
rm "$GH/no-cancel"
soon gone

begin 'a command that did not run or did not end is 125, with what the log has'
REFUSED=1 exits 125 check -- true
ends 125 ''
grep -q refused "$S/err" || fail 'it does not say why'
NOT_SET_UP=1 exits 125 check -- true
ends 125 $'Set up, and what is said there\n  COMMAND: true\nPost job cleanup.'
NOT_ENDED=1 exits 125 check -- echo begun
grep -qx begun "$S/out" && grep -q 'ended as timed_out' "$S/err" || fail "$(cat "$S/out" "$S/err")"

for signal in TERM HUP KILL; do
  begin "a run goes on when $signal ends who waits for it, and the same command on the same commit takes it over"
  rm -f "$S/open"
  : >"$GH/calls"
  held "$S/open" bash -c 'echo once; exit 6' && one=$last && soon runs "$one"
  kill -"$signal" "$one"
  wait "$one" 2>/dev/null || :
  [ -n "$(git ls-remote origin)" ] || fail 'the branch is taken away under the run'
  [ "$signal" = KILL ] || grep -q 'the run goes on' "$S/said.$one" || fail 'it does not say that the run goes on'
  held "$S/open" bash -c 'echo once; exit 6' && two=$last
  soon grep -q 'which nobody waits for' "$S/said.$two"
  touch "$S/open"
  exits 6 wait "$two"
  grep -qx once "$S/said.$two" && [ "$(dispatched)" = 1 ] || fail "it was started $(dispatched) times: $(cat "$S/said.$two")"
  soon gone
done

begin 'its result is there when nobody waited for the end, once'
rm -f "$S/open"
: >"$GH/calls"
held "$S/open" bash -c 'exit 6' && one=$last && soon runs "$one"
kill -TERM "$one"
touch "$S/open"
soon left_with status
[ -z "$(git ls-remote origin)" ] || fail 'the branch is left until somebody asks'
exits 6 check -- bash -c 'exit 6'
[ "$(dispatched)" = 1 ] || fail 'it was started again'
exits 6 check -- bash -c 'exit 6'
[ "$(dispatched)" = 2 ] || fail 'a result that was taken is taken again'
exits 5 check -- bash -c 'exit 5'
[ "$(dispatched)" = 3 ] || fail 'another command takes it'
soon gone

# Leaves the run of `exit 6` with nobody who waited for its end.
left() {
  rm -f "$S/open"
  : >"$GH/calls"
  held "$S/open" bash -c 'exit 6' && one=$last && soon runs "$one"
  kill -TERM "$one"
  exits 143 wait "$one"
}

begin 'a result of two days ago is not given, nor that of a run that was stopped or did not end: each is run again'
left
touch "$S/open"
soon left_with status
touch -d '2 days ago' "$S"/kept/*/status
exits 6 check -- bash -c 'exit 6'
[ "$(dispatched)" = 2 ] || fail 'the old result is given'
NOT_ENDED=1 left
touch "$S/open"
soon left_with status
[ "$(cat "$S"/kept/*/status)" = 125 ] || fail "it ended as $(cat "$S"/kept/*/status)"
exits 6 check -- bash -c 'exit 6'
[ "$(dispatched)" = 2 ] || fail 'a 125 is given as its result'
left
touch "$S/open"
soon left_with status
touch "$(ls -d "$S"/kept/*)/stop"
exits 6 check -- bash -c 'exit 6'
[ "$(dispatched)" = 2 ] || fail 'what was told to stop as it ended is given'
soon gone

begin 'a run is taken over from its own worktree alone, and --stop in the one ends none of the other'
git worktree add --quiet --detach "$S/tree0"
left
cd "$S/tree0" && held "$S/open" bash -c 'exit 6' && two=$last && soon runs "$two"
[ "$(dispatched)" = 2 ] || fail "another worktree's is taken over"
cd "$S/home"
exits 0 check --stop
soon left_with stop
kill -0 "$two" || fail 'who waits in another worktree is ended'
touch "$S/open"
exits 6 wait "$two"
soon left_with status
exits 6 check -- bash -c 'exit 6'
soon gone

begin 'the same command twice at once is two runs'
rm -f "$S/open"
: >"$GH/calls"
held "$S/open" echo same && one=$last && soon runs "$one"
held "$S/open" echo same && two=$last && soon runs "$two"
[ "$(dispatched)" = 2 ] || fail 'they share one'
touch "$S/open"
for each in "$one" "$two"; do exits 0 wait "$each"; done
soon gone

begin 'a run is followed on after everything of it here was killed'
rm -f "$S/open"
: >"$GH/calls"
held "$S/open" echo again && one=$last && soon runs "$one"
kill -KILL "$one" $(followers)
wait "$one" 2>/dev/null || :
touch "$S/open"
exits 0 check -- echo again
grep -qx again "$S/out" && [ "$(dispatched)" = 1 ] || fail 'it is started again'
# The next one takes the ticket of the killed away.
exits 0 check true
soon gone

begin '--stop stops the one it names, or all of this worktree, and no other'
rm -f "$S/open" "$GH"/*/stopped
held "$S/open" echo a && one=$last && soon runs "$one"
held "$S/open" echo b && two=$last && soon runs "$two"
held "$S/open" echo c && three=$last && soon runs "$three"
cd "$S/tree0" && held "$S/open" echo a && four=$last && soon runs "$four"
cd "$S/home"
exits 0 check --stop -- echo a
exits 125 wait "$one"
grep -q 'the run is stopped' "$S/said.$one" || fail 'it does not say so'
[ "$(find "$GH" -name stopped | wc -l)" = 1 ] || fail 'GitHub is not told, or of more than one'
runs "$two" && kill -0 "$two" "$three" "$four" || fail 'another is stopped'
git checkout --quiet HEAD^
exits 0 check --stop
git checkout --quiet main
for each in "$two" "$three"; do exits 125 wait "$each"; done
kill -0 "$four" || fail "another worktree's is stopped"
touch "$S/open"
exits 0 wait "$four"
soon gone

begin 'a fourth from one worktree waits and is pushed nowhere, holds back no other nor one for arm64, and has the place of one that ends'
: >"$GH/calls"
rm -f "$S/open"
held "$S/open" && one=$last && soon runs "$one"
held "$S/open" && soon runs "$last" && two=$last
held "$S/open" && soon runs "$last" && three=$last
held "$S/open" && four=$last && soon waits "$four" '1 of 1' 3 3
[ "$(git ls-remote origin | wc -l)" = 3 ] || fail 'the fourth is pushed'
fourth=$n
(cd "$S/tree0" && exits 6 timeout 60 bash "$root/scripts/github-check.sh" -- bash -c 'exit 6' 2>"$S/err" >"$S/out") || fail "one of another worktree does not run: $(tail -n 1 "$S/err")"
if runs "$four"; then fail 'the fourth runs beside the three'; fi
kill -TERM "$one"
exits 143 wait "$one"
grep -q 'inputs\[arm64\]=true' "$GH/calls" && fail 'an arm64 machine is asked for unasked'
with=(-a)
arm=()
for _ in 1 2 3; do held "$S/open" && soon runs "$last" && arm+=("$last"); done
held "$S/open" && soon waits "$last" '1 of 1' 3 3 40 && arm+=("$last")
with=()
grep -q 'inputs\[arm64\]=true' "$GH/calls" || fail 'no arm64 machine is asked for'
(cd "$S/tree0" && exits 0 check true) || exit 1
if runs "$four"; then fail 'a run that goes on has lost its place'; fi
exits 0 check --stop -- echo "$((fourth - 3))"
soon runs "$four"
touch "$S/open"
for each in "$two" "$three" "$four" "${arm[@]}"; do exits 0 wait "$each"; done
rm -rf "$S"/kept/*
soon gone

begin 'one that waits here is over with who asked for it, and one whose follower is killed gives its place on'
rm -f "$S/open"
held "$S/open" && one=$last && soon runs "$one"
follower=$(followers)
held "$S/open" && two=$last && soon runs "$two"
held "$S/open" && three=$last && soon runs "$three"
held "$S/open" && four=$last && soon waits "$four" '1 of 1' 3 3
held "$S/open" && five=$last && soon waits "$five" '2 of 2' 3 3
kill -TERM "$four"
exits 143 wait "$four"
# TERM lets an in-flight attempt to follow the run finish before we kill its
# follower. With KILL that attempt could outlive the asker and start another.
kill -TERM "$one"
exits 143 wait "$one"
kill -KILL "$follower"
soon runs "$five"
if runs "$four"; then fail 'the one that is over runs'; fi
[ "$(git ls-remote origin | wc -l)" = 4 ] || fail 'the one that is over is pushed'
touch "$S/open"
for each in "$two" "$three" "$five"; do exits 0 wait "$each"; done
# The next check, of whatever it is, has the first followed to its end.
exits 0 check true
soon left_with status
rm -rf "$S"/kept/*
soon gone

begin 'twenty-four run at once, and the rest in the order they came, but a train goes before them'
rm -f "$S/open"
all=()
for tree in 1 2 3 4 5 6 7 8; do
  git worktree add --quiet --detach "$S/tree$tree"
  for _ in 1 2 3; do cd "$S/tree$tree" && held "$S/open" && all+=("$last"); done
done
for each in "${all[@]}"; do soon runs "$each"; done
cd "$S/home"
held "$S/open" && one=$last && soon waits "$one" '1 of 1' 24 0
held "$S/open" && two=$last && soon waits "$two" '2 of 2' 24 0
git branch ga/train-7 "$(git commit-tree HEAD^{tree} -p HEAD -m train)"
with=(-r ga/train-7)
held "$S/open" && train=$last && soon waits "$train" '1 of 3' 24 0
with=()
(cd "$S/tree2" && exits 0 check --stop -- echo "$((n - 21))") || exit 1
exits 125 wait "${all[5]}"
soon runs "$train"
if runs "$one" || runs "$two"; then fail 'another has the one place too'; fi
(cd "$S/tree2" && exits 0 check --stop -- echo "$((n - 22))") || exit 1
exits 125 wait "${all[4]}"
soon runs "$one"
if runs "$two"; then fail 'both have the one place'; fi
touch "$S/open"
for each in "$train" "$one" "$two" "${all[@]:0:4}" "${all[@]:6}"; do exits 0 wait "$each"; done
soon gone

begin 'what a command needs is read from it and from the scripts it names'
cd "$root"
needs() { # WANT COMMAND
  local got
  got=$(COMMAND=$2 scripts/ci/command-needs.sh | paste -sd ' ')
  [ "$got" = "$1" ] || fail "$2 needs $got, not $1"
}
needs 'rust=true runner=false go= node=false' 'cargo test --locked -p sanctum'
needs 'rust=true runner=true go= node=false' 'scripts/runner.sh test'
needs 'rust=false runner=false go=apps/locus/keeper node=false' 'bash -c cd\ apps/locus/keeper\ \&\&\ go\ test\ ./...'
needs 'rust=false runner=false go=apps/codex node=false' 'gofmt -l .'
needs 'rust=false runner=false go= node=true' './scripts/account.sh'
needs 'rust=false runner=false go= node=false' 'cat Cargo.toml rust-toolchain.toml'
needs 'rust=true runner=false go= node=false' 'bash -c :\ cargo\;\ python3\ -I\ tests/ci-release-graph.py'

echo 'every case passed'
