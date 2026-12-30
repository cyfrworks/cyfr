#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/github-check.sh from a repository in a folder of this machine: `gh`
# is a stand-in for GitHub, which runs here, by one-check.yml's own last step,
# the command it is asked to start, on the branch that was pushed; `sleep` is
# over at once; and the places are kept in that folder too. Then what scripts/ci/command-needs.sh finds a command needs.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-github-check-test.XXXXXX")
S=$(cd "$S" && pwd -P)
started=()
trap 'kill -KILL "${started[@]}" 2>/dev/null || :; rm -rf "$S"' EXIT
trap 'exit 1' HUP INT TERM
case_name=
begin() { case_name=$1; echo "case $1"; }
fail() { echo "FAIL: $case_name: $*" >&2; exit 1; }

export GH=$S/gh GITHUB_CHECK_LOCK=$S/places
mkdir "$S/bin" "$GH"
# The step's script, as the workflow has it.
awk '/^      - name: Test by the command$/ { step = 1 } step && body { print substr($0, 11) } step && /^        run: \|$/ { body = 1 }' \
  "$root/.github/workflows/one-check.yml" >"$GH/step"
grep -q '_COMMAND_EXIT' "$GH/step" || { echo 'one-check.yml has no such step' >&2; exit 1; }
cat >"$S/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Each run is a folder by its number: its branch, how often it was asked for,
# and its log. One told HOLD goes on until that file is there.
printf '%s\n' "$*" >>"$GH/calls"
[ "$1" = repo ] && { echo https://github.invalid/home; exit; }
for word; do case $word in repos/*) path=${word#*/actions/} ;; esac; done
case $path in
  workflows/one-check.yml/dispatches)
    for word; do case $word in ref=*) branch=${word#ref=} ;; 'inputs[command]='*) command=${word#*]=} ;; esac; done
    [ -z "${REFUSED:-}" ] || { echo 'gh: refused' >&2; exit 1; }
    run=1$(tr -dc 0-9 <<<"${branch##*/}" | tail -c 9)
    mkdir "$GH/$run"
    printf '%s' "$branch" >"$GH/$run/branch"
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
    [ -z "${LOST:-}" ] || { echo 'gh: the answer was lost' >&2; exit 1; }
    echo "$run" ;;
  workflows/one-check.yml/runs\?branch=*)
    branch=${path#*branch=} branch=${branch%%&*}
    for run in "$GH"/[0-9]*; do [ "$(cat "$run/branch")" != "$branch" ] || echo "${run##*/}"; done ;;
  runs/*/cancel) echo "$path" >>"$GH/stopped" ;;
  runs/*/jobs) path=${path%/jobs}; echo "9${path#runs/}" ;;
  jobs/*/logs) path=${path%/logs}; cat "$GH/${path#jobs/9}/log" ;;
  runs/*)
    at=$GH/${path#runs/}/asked
    echo >>"$at"
    now=$(wc -l <"$at")
    [ -z "${HOLD:-}" ] || [ -e "$HOLD" ] || now=goes-on
    case $now in
      goes-on) printf 'HTTP/2.0 200 OK\r\nEtag: W/"on"\r\n\r\nrun in_progress null\n' ;;
      1) printf 'HTTP/2.0 200 OK\r\nEtag: W/"one"\r\n\r\nrun queued null\n' ;;
      2) [[ $* == *'If-None-Match: W/"one"'* ]] || exit 1
        printf 'HTTP/2.0 304 Not Modified\r\nEtag: "one"\r\n\r\n'; exit 1 ;;
      3) echo 'gh: 502' >&2; exit 1 ;;
      *) printf 'HTTP/2.0 200 OK\r\nEtag: W/"two"\r\n\r\nrun completed %s\n' "${NOT_ENDED:+timed_out}" ;;
    esac ;;
  *) echo "gh: $path is not asked for" >&2; exit 2 ;;
esac
STUB
printf '#!/bin/sh\nexec %s 0.01\n' "$(command -v sleep)" >"$S/bin/sleep"
chmod +x "$S"/bin/*
export PATH=$S/bin:$PATH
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
echo here >.github/workflows/one-check.yml
echo committed >file
git add . && git commit --quiet -m now
mine=$(git rev-parse HEAD)

check() { bash "$root/scripts/github-check.sh" "$@" >"$S/out" 2>"$S/err"; }
# What it says between its first line and its last, which name one process.
ends() { # STATUS SAID
  local pid
  pid=$(sed -n '1s/^_START=//p' "$S/out")
  [ "$(cat "$S/out")" = "_START=$pid${2:+$'\n'$2}"$'\n'"_EXIT=$pid $1" ] || fail "it said: $(cat "$S/out" "$S/err")"
  [ -z "$(git ls-remote origin)" ] || fail "a branch is left: $(git ls-remote origin)"
}
exits() { # STATUS COMMAND...
  local want=$1 got=0
  shift
  "$@" || got=$?
  [ "$got" = "$want" ] || fail "exit $got, not $want: $*: $(cat "$S/err" "$S/said.${2:-}" 2>/dev/null)"
}

begin 'the command gets its words whole, and what it says and how it ends come back'
said=$'two  words|$HOME|a\'b\n::error::no order\nto stderr\n\nno last newline'
exits 7 check -- bash -c 'printf "%s|%s|%s\n::error::no order\n" "$@"; echo to stderr >&2; printf "\nno last newline"; exit 7' - 'two  words' '$HOME' "a'b"
ends 7 "$said"
exits 0 check true
ends 0 ''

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
exits 64 check
exits 64 check -x true
[ ! -s "$GH/calls" ] && [ -z "$(git ls-remote origin)" ] || fail 'GitHub is asked'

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
[ "$(grep -c dispatches "$GH/calls")" = 1 ] || fail 'it is started again'

begin 'a command that did not run or did not end is 125, with what the log has'
REFUSED=1 exits 125 check -- true
ends 125 ''
grep -q refused "$S/err" || fail 'it does not say why'
NOT_SET_UP=1 exits 125 check -- true
ends 125 $'Set up, and what is said there\n  COMMAND: true\nPost job cleanup.'
NOT_ENDED=1 exits 125 check -- echo begun
grep -qx begun "$S/out" && grep -q 'ended as timed_out' "$S/err" || fail "$(cat "$S/out" "$S/err")"

# Starts one that goes on until the file FILE is there, from the folder it is
# called in, and leaves its number in $last and what it says in $S/said.<number>.
held() { # FILE
  HOLD=$1 bash -c 'exec bash "$0" -- true >"$1.$$" 2>&1' "$root/scripts/github-check.sh" "$S/said" &
  last=$!; started+=("$last")
}
runs() { grep -qsx '==> github-check: running' "$S/said.$1"; }
waits() { grep -qsF "==> github-check: queued here, $2 waiting: $3 of 24 run, $4 of 3 from this worktree" "$S/said.$1"; }
soon() { # COMMAND...
  for _ in $(seq 2000); do ! "$@" || return 0; sleep 1; done
  fail "never: $* ($(cat "$S"/said.* 2>/dev/null | tail -n 5))"
}

begin 'TERM stops the run and takes the branch away'
HOLD=$S/never bash "$root/scripts/github-check.sh" -- true >"$S/out" 2>"$S/err" & one=$!
soon grep -qx '==> github-check: running' "$S/err"
kill -TERM "$one"
exits 143 wait "$one"
ends 143 ''
[ -s "$GH/stopped" ] || fail 'the run goes on'

begin 'a fourth from one worktree waits and is pushed nowhere, holds back no other, and has the place of one that is killed'
held "$S/never" && one=$last && soon runs "$one"
held "$S/open" && two=$last && soon runs "$two"
held "$S/open" && three=$last && soon runs "$three"
held "$S/open" && four=$last && soon waits "$four" '1 of 1' 3 3
[ "$(git ls-remote origin | wc -l)" = 3 ] || fail 'the fourth is pushed'
git worktree add --quiet --detach "$S/tree0"
(cd "$S/tree0" && exits 6 timeout 60 bash "$root/scripts/github-check.sh" -- bash -c 'exit 6' 2>"$S/err" >"$S/out") || fail "one of another worktree does not run: $(tail -n 1 "$S/err")"
if runs "$four"; then fail 'the fourth runs beside the three'; fi
kill -KILL "$one"
soon runs "$four"
touch "$S/open"
for each in "$two" "$three" "$four"; do exits 0 wait "$each"; done
git push --quiet origin ":$(git ls-remote origin | cut -f2)"
[ -z "$(git ls-remote origin)" ] || fail 'one that ended left its branch'

begin 'twenty-four run at once, and the rest in the order they came'
rm "$S/open"
all=()
for tree in 1 2 3 4 5 6 7 8; do
  git worktree add --quiet --detach "$S/tree$tree"
  for _ in 1 2 3; do cd "$S/tree$tree" && held "$S/open" && all+=("$last"); done
done
for each in "${all[@]}"; do soon runs "$each"; done
cd "$S/home"
held "$S/open" && one=$last && soon waits "$one" '1 of 1' 24 0
held "$S/open" && two=$last && soon waits "$two" '2 of 2' 24 0
kill -TERM "${all[5]}"
exits 143 wait "${all[5]}"
soon runs "$one"
if runs "$two"; then fail 'both have the one place'; fi
touch "$S/open"
for each in "$one" "$two" "${all[@]:0:5}" "${all[@]:6}"; do exits 0 wait "$each"; done
[ -z "$(git ls-remote origin)" ] || fail 'a branch is left'
[ -z "$(find "$S" -maxdepth 1 -name 'places*')" ] || fail 'a ticket is left'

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
