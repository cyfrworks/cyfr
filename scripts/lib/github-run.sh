#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Follow one run of scripts/github-check.sh, which starts it in a session of
# its own, in the repository, and says what the folder is:
#   scripts/lib/github-run.sh FOLDER
#
# It waits for a place, starts the run, waits for its end and leaves in FOLDER
#   said     how it goes, a line each time
#   branch, own, run   what it pushed and GitHub started
#   out      what the command said, or what there is of the log
#   status   how it ended, last of all
# One that is started on a folder whose run was started already goes on with
# that run. A file `stop` in FOLDER stops it.
set -uo pipefail

at=$1
# How many run at once from this machine. GitHub gives the account 180 jobs at
# once, arm64's not among them, and in a busy quarter of an hour (2026-12-30)
# ran as few as 80 with over 500 waiting: this is under a third of those, so
# that the pull requests keep more than half on a worse day too.
MACHINE_RUNS=24
# And from one worktree: a mend, the same without it, and one thing more. With
# all it may have, a worktree leaves room for seven others.
WORKTREE_RUNS=3
# Where the places are kept.
LOCK=${GITHUB_CHECK_LOCK:-/tmp/cyfr-github-check.lock}

exec {held}<>"$at/follower" && flock -n -x "$held" && [ ! -e "$at/status" ] || exit 0
workflow=one-check.yml
actions='repos/{owner}/{repo}/actions'
export GIT_TERMINAL_PROMPT=0
command=$(cat "$at/command") commit=$(cat "$at/commit") tree=$(cat "$at/tree") ref=$(cat "$at/ref") arch=$(cat "$at/arch")
ticket='' run=$(cat "$at/run" 2>/dev/null) branch=$(cat "$at/branch" 2>/dev/null)

# Without the locks, which it would hold for as long as it outlives this.
pause() { sleep "$1" {held}>&- {held_ticket}>&-; }
tell() { echo "==> github-check: $*" >>"$at/said"; }
# Leaves how it ended, with nothing of it left at GitHub or in the order.
end() { # STATUS [WHY]
  [ -z "${2:-}" ] || tell "$2"
  if [ -n "$branch" ]; then
    git push --quiet origin ":refs/heads/$branch" 2>"$at/heard" ||
      git push --quiet origin ":refs/heads/$branch" 2>"$at/heard" ||
      grep -q 'remote ref does not exist' "$at/heard" ||
      tell "the branch $branch is still there: $(cat "$at/heard")"
  fi
  rm -f "$ticket"
  echo "$1" >"$at/status.new" && mv "$at/status.new" "$at/status"
  exit 0
}
stopped() {
  [ -e "$at/stop" ] || return 0
  [ -z "$run" ] || gh api --silent -X POST "$actions/runs/$run/cancel" 2>/dev/null
  end 125 'the run is stopped'
}

# The order, one for each kind of machine. What follows a check publishes a
# ticket, $LOCK.<arch>.<time>.<pid>.<tree>, and holds its lock until the run
# ends. The turn is read from the tickets'
# names alone: in the order they came, each has a place while there is one for
# this machine and one for its worktree. One that ends makes room for one more,
# and takes nobody's place away. Two that come in the same instant may each
# miss the other, and one more than there are places runs for as long as they
# do.
exec {held_ticket}>"$LOCK.ticket.$$" && flock -n -x "$held_ticket" && echo "$commit" >&"$held_ticket" ||
  end 125 "no ticket could be written beside $LOCK"
now=${EPOCHREALTIME:-$(date +%s).000000}
ticket=$LOCK.$arch.${now/[.,]/}.$$.$tree
mv -f "$LOCK.ticket.$$" "$ticket" || end 125 "no ticket could be written beside $LOCK"

# Whether it is this check's turn; and how many run ($running, and $ours of
# this worktree), how many wait ($waiting), and which of those this one is
# ($place). A ticket whose owner is gone is removed. Whether an owner's number
# is by now another process's is asked of the ticket's lock, once in every
# minute's `closely`: it takes a process for each.
turn() {
  local file key pid of closely=$1
  local -A has=()
  running=0 waiting=0 place=0
  for file in "$LOCK.$arch".*; do
    key=${file#"$LOCK.$arch".} pid=${key#*.} of=${key##*.} pid=${pid%.*}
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
while [ -z "$branch" ]; do
  stopped
  closely=false
  [ -n "$said_at" ] && [ $((SECONDS - said_at)) -lt 60 ] || closely=true
  mine=false
  ! turn "$closely" || mine=true
  # Asked after the turn, so that one nobody waits for any more never takes
  # it. Nothing of it is at GitHub yet.
  if exec {asker}<>"$at/asker" && flock -n -x "$asker"; then
    rm -rf "$at" "$ticket"
    exit 0
  fi
  exec {asker}>&-
  ! $mine || break
  if $closely; then
    said_at=$SECONDS
    tell "queued here, $place of $waiting waiting: $running of $MACHINE_RUNS run, $ours of $WORKTREE_RUNS from this worktree"
  fi
  # Two hundred that ask every ten seconds take a third of one processor.
  pause 10
done

if [ -z "$branch" ]; then
  branch=try/$(date -u +%Y%m%dT%H%M%SZ)-${commit:0:10}-$$-$RANDOM
  parents=()
  for parent in $(git rev-parse "$commit^@"); do parents+=(-p "$parent"); done
  own=$(git commit-tree "$commit^{tree}" ${parents[@]+"${parents[@]}"} -m "Try $commit as $branch") ||
    end 125 'no commit could be made of it'
  echo "$own" >"$at/own"
  echo "$branch" >"$at/branch.new" && mv "$at/branch.new" "$at/branch" || end 125 "$at could not be written"
fi

# GitHub answers with the run it started. A start whose answer was lost, to
# this or to what followed the run before it, is found among this workflow's
# by the branch, which no other of them is of.
own=$(cat "$at/own")
# A workflow from before there was a choice takes no word of it.
machine=()
[ "$arch" = x64 ] || machine=(-F "inputs[arm64]=true")
for wait in 0 2 5 10; do
  [ -z "$run" ] || break
  pause "$wait"
  stopped
  run=$(gh api "$actions/workflows/$workflow/runs?branch=$branch&event=workflow_dispatch" \
    -q '.workflow_runs[0]|select(.)|"\(.id) \(.html_url)"' 2>"$at/heard") || run=''
  [ -n "$run" ] || run=$({ git push --quiet origin "$own:refs/heads/$branch" &&
    gh api -X POST "$actions/workflows/$workflow/dispatches" -f "ref=$branch" -f "inputs[command]=$command" ${machine[@]+"${machine[@]}"} \
      -F return_run_details=true -q '"\(.workflow_run_id) \(.html_url)"'; } 2>"$at/heard") || run=''
  [[ $run =~ ^[0-9]+\ http ]] || { run=''; continue; }
  tell "$ref ($commit) runs at ${run#* }"
  run=${run%% *}
  echo "$run" >"$at/run.new" && mv "$at/run.new" "$at/run"
done
[ -n "$run" ] || end 125 "the run could not be started: $(cat "$at/heard")"

# An answer that has not changed since the last one is a 304, which GitHub
# does not count against the hourly limit all the callers of one account share.
etag='' last='' unread=0
while :; do
  stopped
  gh api -i ${etag:+-H "If-None-Match: $etag"} "$actions/runs/$run" -q '"run \(.status) \(.conclusion)"' \
    >"$at/answer" 2>"$at/heard"
  case $(head -n 1 "$at/answer") in
    *' 304 '*) unread=0 ;;
    *' 200 '*)
      unread=0
      etag=$(sed -n 's/^[Ee][Tt]ag: //p' "$at/answer" | tr -d '\r')
      read -r _ now conclusion < <(grep '^run ' "$at/answer")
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
      [ "$unread" -lt 60 ] || end 125 "the run could not be read: $(cat "$at/heard")"
      ;;
  esac
  pause 10
done

# A log is there a moment after its job has ended.
for wait in 2 5 10 20 0; do
  job=$(gh api "$actions/runs/$run/jobs" -q '.jobs[0].id // empty' 2>"$at/heard") && [ -n "$job" ] &&
    gh api --allow-escape-sequences "$actions/jobs/$job/logs" >"$at/log" 2>"$at/heard" && [ -s "$at/log" ] && break
  : >"$at/log"
  pause "$wait"
done
[ -s "$at/log" ] || end 125 "the run ended as $conclusion, and its log could not be read: $(cat "$at/heard")"

# Each line without its time; and of them the command's, which stand between
# the two one-check.yml writes. The empty line before the second is its own
# where the command ended its last line itself.
LC_ALL=C sed -E $'1s/^\xef\xbb\xbf//; s/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z ?//' "$at/log" >"$at/lines"
rm -f "$at/ended"
awk -v exit_in="$at/ended" '
  word == "" { if ($0 ~ /^_COMMAND=[0-9a-f-]+$/) word = substr($0, 10); next }
  index($0, "_COMMAND_EXIT=" word " ") == 1 { print $2 >exit_in; if (held && line != "") print line; held = 0; exit }
  { if (held) print line; line = $0; held = 1 }
  END { if (held) print line; exit word == "" }
' "$at/lines" >"$at/out" || cp "$at/lines" "$at/out"
status=$(cat "$at/ended" 2>/dev/null)
[[ $status =~ ^[0-9]+$ ]] || end 125 "the command did not end: the run ended as $conclusion"
end "$status"
