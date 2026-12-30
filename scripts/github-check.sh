#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Run one check on a machine of GitHub's:
#   scripts/github-check.sh [-r REF] [--] command [args]
#
# The command runs from the root of a checkout of REF (HEAD by default), of the
# repository this is called in. What is not committed is not in it. It is given
# the caches main left, and Rust, Go or Node where it names them
# (scripts/ci/command-needs.sh). A pipe, a list or a variable is a shell's:
#   scripts/github-check.sh -- cargo test --locked -p sanctum
#   scripts/github-check.sh -- bash -c 'cd apps/codex && go test ./...'
#
# The repository is public, and so are the command and all that it says.
#
# It takes no place in this machine's queue (scripts/heavy-check.sh). GitHub's
# machines are few beside what is asked of them, and the pull requests' own
# checks wait for the same ones, so these keep an order of their own: 24 of
# them run at once from this machine, and 3 from one worktree. The rest wait
# here, first come, first served, but one whose worktree has its 3 holds back
# none of another. A place is given back however its holder ends. Put what
# belongs together into one command: it waits once.
#
# Each pushes a commit of its own to a branch of its own, try/<name>, and takes
# the branch away when it ends. That commit has REF's files and REF's parents: what a run says is
# written on its commit, and there it is on none that a pull request or a
# release is judged by.
#
# The run is one-check.yml's, as REF has it, so REF has to hold it.
#
# What the command said is printed when it has ended, on stdout, between
# `_START=<pid>` and `_EXIT=<pid> <status>`, as scripts/await-task.sh reads
# them. How the run goes is told on stderr, and its place while it waits here.
# It needs flock(1) (util-linux; on macOS: brew install flock) and Bash 4.1.
# Exit statuses:
#   the command's own   once it ended
#   125                 it did not run, or did not end: the run could not be
#                       started or followed, was stopped, or took over 45
#                       minutes. What there is of the log is printed.
#   129, 130, 143       on HUP, INT and TERM, which stop the run
#   64                  usage
#   69                  a program it needs is not here
# Killed outright it leaves its branch, and the run goes on.
set -uo pipefail

# How many run at once from this machine. In a busy quarter of an hour
# (2026-12-30) GitHub ran between 80 and 187 of the repository's jobs on
# standard machines at a time, with over 500 waiting: this is under a third of
# the fewest, so that the pull requests keep more than half on a worse day too.
MACHINE_RUNS=24
# And from one worktree: a mend, the same without it, and one thing more. With
# all it may have, a worktree leaves room for seven others.
WORKTREE_RUNS=3
# Where the places are kept.
LOCK=${GITHUB_CHECK_LOCK:-/tmp/cyfr-github-check.lock}

usage() {
  echo "usage: $0 [-r REF] [--] command [args]" >&2
  exit 64
}
tell() { echo "==> github-check: $*" >&2; }

ref=HEAD
while [ "$#" -gt 0 ]; do
  case $1 in
    -r) [ "$#" -ge 2 ] || usage; ref=$2; shift 2 ;;
    --) shift; break ;;
    -*) usage ;;
    *) break ;;
  esac
done
[ "$#" -gt 0 ] || usage
workflow=one-check.yml
commit=$(git rev-parse --verify --quiet "$ref^{commit}") || { echo "$ref is no commit here" >&2; exit 64; }
git cat-file -e "$commit:.github/workflows/$workflow" 2>/dev/null ||
  { echo "$ref has no .github/workflows/$workflow: merge main into it first" >&2; exit 64; }

if [ "${BASH_VERSINFO[0]}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" = 4 ] && [ "${BASH_VERSINFO[1]}" -lt 1 ]; }; then
  echo "github-check needs Bash 4.1 or later, this is $BASH_VERSION (on macOS: brew install bash)" >&2
  exit 69
fi
command -v flock >/dev/null 2>&1 || { echo 'flock is required (util-linux; on macOS: brew install flock)' >&2; exit 69; }

command=$(printf '%q ' "$@")
command=${command% }
branch=try/$(date -u +%Y%m%dT%H%M%SZ)-${commit:0:10}-$$-$RANDOM
actions='repos/{owner}/{repo}/actions'
export GIT_TERMINAL_PROMPT=0
work=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-github-check.XXXXXX") || exit 1
pushed=false run='' ended=false ticket=''

finish() {
  local status=$?
  trap '' HUP INT TERM
  if [ -n "$run" ] && ! $ended; then
    gh api --silent -X POST "$actions/runs/$run/cancel" 2>/dev/null && tell 'the run is stopped'
  fi
  if $pushed; then
    git push --quiet origin ":refs/heads/$branch" 2>"$work/said" ||
      git push --quiet origin ":refs/heads/$branch" 2>"$work/said" ||
      grep -q 'remote ref does not exist' "$work/said" ||
      tell "the branch $branch is still there: $(cat "$work/said")"
  fi
  rm -rf "$work"
  rm -f "$ticket" "$LOCK.new.$$"
  printf '_EXIT=%s %s\n' "$$" "$status"
}
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
printf '_START=%s\n' "$$"

# A signal is answered at once while a sleep is waited for, and not while it
# runs in the foreground.
pause() { sleep "$1" & wait "$!"; }
give_up() { tell "$*"; exit 125; }

[ "$commit" != "$(git rev-parse HEAD)" ] || [ -z "$(git status --porcelain)" ] ||
  tell 'what is not committed here is not in it'

# The order. A check that comes publishes a ticket, $LOCK.<time>.<pid>.<tree>,
# and holds its lock until it ends, waiting or running. The turn is read from
# the tickets' names alone: in the order they came, each has a place while
# there is one for this machine and one for its worktree. One that ends makes
# room for one more, and takes nobody's place away. Two that come in the same
# instant may each miss the other, and one more than there are places runs for
# as long as they do.
tree=$(git rev-parse --absolute-git-dir | cksum) || give_up 'the worktree could not be read'
tree=${tree%% *}
exec {held}>"$LOCK.new.$$" && flock -n -x "$held" && printf '%s from %s\n' "$commit" "$PWD" >&"$held" ||
  give_up "no ticket could be written beside $LOCK"
now=${EPOCHREALTIME:-$(date +%s).000000}
ticket=$LOCK.${now/[.,]/}.$$.$tree
mv -f "$LOCK.new.$$" "$ticket" || give_up "no ticket could be written beside $LOCK"

# Whether it is this check's turn; and how many run ($running, and $ours of
# this worktree), how many wait ($waiting), and which of those this one is
# ($place). A ticket whose owner is gone is removed. Whether an owner's number
# is by now another process's is asked of the ticket's lock, once in every
# minute's `closely`: it takes a process for each.
turn() {
  local file key pid of closely=$1
  local -A has=()
  running=0 waiting=0 place=0
  for file in "$LOCK".[0-9]*.*.*; do
    key=${file#"$LOCK".} pid=${key#*.} of=${key##*.} pid=${pid%.*}
    if [ "$file" != "$ticket" ]; then
      if ! kill -0 "$pid" 2>/dev/null || { $closely && flock -n -s "$file" true 2>/dev/null; }; then
        rm -f "$file"
        continue
      fi
    fi
    if [ "$running" -lt "$MACHINE_RUNS" ] && [ "${has[$of]:-0}" -lt "$WORKTREE_RUNS" ]; then
      running=$((running + 1)) has[$of]=$((${has[$of]:-0} + 1))
      [ "$file" != "$ticket" ] || return 0
    else
      waiting=$((waiting + 1))
      [ "$file" != "$ticket" ] || place=$waiting
    fi
  done
  ours=${has[$tree]:-0}
  return 1
}
said_at=''
while :; do
  closely=false
  [ -n "$said_at" ] && [ $((SECONDS - said_at)) -lt 60 ] || closely=true
  ! turn "$closely" || break
  if $closely; then
    said_at=$SECONDS
    tell "queued here, $place of $waiting waiting: $running of $MACHINE_RUNS run, $ours of $WORKTREE_RUNS from this worktree"
  fi
  # Two hundred that ask every ten seconds take a third of one processor.
  pause 10
done

parents=()
for parent in $(git rev-parse "$commit^@"); do parents+=(-p "$parent"); done
own=$(git commit-tree "$commit^{tree}" ${parents[@]+"${parents[@]}"} -m "Try $commit as $branch") ||
  give_up 'no commit could be made of it'
pushed=true
git push --quiet origin "$own:refs/heads/$branch" 2>"$work/said" ||
  give_up "it could not be pushed: $(cat "$work/said")"

# GitHub answers with the run it started. A start whose answer was lost is
# found among this workflow's by the branch, which no other of them is of.
for wait in 2 5 10 0; do
  run=$(gh api -X POST "$actions/workflows/$workflow/dispatches" -f "ref=$branch" -f "inputs[command]=$command" \
    -F return_run_details=true -q .workflow_run_id 2>"$work/said") || run=''
  [[ $run =~ ^[0-9]+$ ]] && break
  pause "$wait"
  run=$(gh api "$actions/workflows/$workflow/runs?branch=$branch&event=workflow_dispatch" -q '.workflow_runs[0].id // empty' 2>/dev/null) || run=''
  [[ $run =~ ^[0-9]+$ ]] && break
  run=''
done
[ -n "$run" ] || give_up "the run could not be started: $(cat "$work/said")"
tell "$ref ($commit) runs at $(gh repo view --json url -q .url 2>/dev/null)/actions/runs/$run"

# An answer that has not changed since the last one is a 304, which GitHub
# does not count against the hourly limit all the callers of one account share.
etag='' last='' unread=0
while :; do
  gh api -i ${etag:+-H "If-None-Match: $etag"} "$actions/runs/$run" -q '"run \(.status) \(.conclusion)"' \
    >"$work/answer" 2>"$work/said"
  case $(head -n 1 "$work/answer") in
    *' 304 '*) unread=0 ;;
    *' 200 '*)
      unread=0
      etag=$(sed -n 's/^[Ee][Tt]ag: //p' "$work/answer" | tr -d '\r')
      read -r _ now conclusion < <(grep '^run ' "$work/answer")
      [ "$now" = "$last" ] || case $now in
        in_progress) tell running ;;
        completed) ;;
        *) tell 'queued at GitHub' ;;
      esac
      last=$now
      [ "$now" != completed ] || break
      ;;
    *)
      unread=$((unread + 1))
      [ "$unread" -lt 60 ] || give_up "the run could not be read: $(cat "$work/said")"
      ;;
  esac
  pause 10
done
ended=true

# A log is there a moment after its job has ended.
for wait in 2 5 10 20 0; do
  job=$(gh api "$actions/runs/$run/jobs" -q '.jobs[0].id // empty' 2>"$work/said") && [ -n "$job" ] &&
    gh api --allow-escape-sequences "$actions/jobs/$job/logs" >"$work/log" 2>"$work/said" && [ -s "$work/log" ] && break
  : >"$work/log"
  pause "$wait"
done
[ -s "$work/log" ] || give_up "the run ended as $conclusion, and its log could not be read: $(cat "$work/said")"

# Each line without its time; and of them the command's, which stand between
# the two one-check.yml writes. The empty line before the second is its own
# where the command ended its last line itself.
LC_ALL=C sed -E $'1s/^\xef\xbb\xbf//; s/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z ?//' "$work/log" >"$work/lines"
awk -v exit_in="$work/status" '
  word == "" { if ($0 ~ /^_COMMAND=[0-9a-f-]+$/) word = substr($0, 10); next }
  index($0, "_COMMAND_EXIT=" word " ") == 1 { print $2 >exit_in; if (held && line != "") print line; held = 0; exit }
  { if (held) print line; line = $0; held = 1 }
  END { if (held) print line; exit word == "" }
' "$work/lines" || cat "$work/lines"
status=$(cat "$work/status" 2>/dev/null)
[[ $status =~ ^[0-9]+$ ]] || give_up "the command did not end: the run ended as $conclusion"
exit "$status"
