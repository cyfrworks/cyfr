#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Follow one run of scripts/github-check.sh, which starts it in a session of
# its own, in the repository, and says what the folder is:
#   scripts/lib/github-run.sh FOLDER LOCK
#
# LOCK is the descriptor of FOLDER's `follower`, whose lock it is started with
# and has until it ends.
#
# It waits for a place, starts the run, waits for its end and leaves in FOLDER
#   said     how it goes, a line each time
#   branch, own, run   what it pushed and GitHub started
#   starting           that GitHub was asked to, and what it answered is not known
#   goes-on            that it was to be stopped, and could not be
#   out      what the command said, or what there is of the log
#   status   how it ended, last of all
# One that is started on a folder whose run was started already goes on with
# that run. A file `stop` in FOLDER stops it.
set -uo pipefail

at=$1 held=$2
# How many run at once from this machine. GitHub gives the account 180 jobs at
# once, of every kind together, and in a busy quarter of an hour (2026-12-30)
# ran as few as 80 on standard machines with over 500 waiting: this is under a
# third of those, so that the pull requests keep more than half on a worse day
# too.
MACHINE_RUNS=24
# And with -a. They are among the 180: when 88 of that kind ran (2026-12-30) the
# others had what was left, and the pull requests' lanes and verdicts need arm64
# too, so this is under half of those. What bounds it besides is GitHub's API,
# which takes 5,000 calls an hour of the account. A run costs two of them, its
# start and its log, and holds its place for about 150 seconds: forty places
# that are never empty take 1,920, and with the look and the other machines'
# runs that is under half of what everybody shares.
ARM_RUNS=40
# And from one worktree: a mend, the same without it, and one thing more. With
# all it may have, a worktree leaves room for seven others.
WORKTREE_RUNS=3
# Where the places are kept, and what the last look at GitHub's runs saw.
LOCK=${GITHUB_CHECK_LOCK:-/tmp/cyfr-github-check.lock}
# How many seconds one look serves.
LOOK=${GITHUB_CHECK_LOOK_SECONDS:-15}
# How many seconds GitHub has for an answer. While one looks for all no other
# does, so none may wait for ever.
ANSWER=${GITHUB_CHECK_ANSWER_SECONDS:-120}

workflow=one-check.yml
actions='repos/{owner}/{repo}/actions'
export GIT_TERMINAL_PROMPT=0
command=$(cat "$at/command") commit=$(cat "$at/commit") tree=$(cat "$at/tree") ref=$(cat "$at/ref") arch=$(cat "$at/arch")
[ "$arch" = x64 ] || MACHINE_RUNS=$ARM_RUNS
ticket='' run=$(cat "$at/run" 2>/dev/null) branch=$(cat "$at/branch" 2>/dev/null)

# Without the locks, which it would hold for as long as it outlives this.
pause() { sleep "$1" {held}>&- {held_ticket}>&-; }
tell() { echo "==> github-check: $*" >>"$at/said"; }
within=()
! command -v timeout >/dev/null 2>&1 || within=(timeout "$ANSWER")
gh() { ${within[@]+"${within[@]}"} "$(type -P gh)" "$@"; }
push() { ${within[@]+"${within[@]}"} git push --quiet origin "$1"; }
# Leaves how it ended, with nothing of it left at GitHub or in the order, but the
# branch of a start of which it is not known whether there is a run.
end() { # STATUS [WHY]
  [ -z "${2:-}" ] || tell "$2"
  if [ -n "$branch" ] && [ ! -e "$at/starting" ]; then
    push ":refs/heads/$branch" 2>"$at/heard" ||
      push ":refs/heads/$branch" 2>"$at/heard" ||
      grep -q 'remote ref does not exist' "$at/heard" ||
      tell "the branch $branch is still there: $(cat "$at/heard")"
  fi
  rm -f "$ticket"
  echo "$1" >"$at/status.new" && mv "$at/status.new" "$at/status"
  exit 0
}
# GitHub takes no more calls of an account that has used up its hour's, and says
# until when. Every run of this machine then waits for that, $LOCK.closed, and
# asks nothing before.
#
# Whether the answer in $at/answer is such a refusal, which it notes.
refused() {
  local until
  until=$(head -n 60 "$at/answer" | tr -d '\r' | LC_ALL=C awk -v now="${EPOCHSECONDS:-$(date +%s)}" '
    NR == 1 && $2 != 403 && $2 != 429 { exit }
    NF == 0 { exit }
    { name = tolower($1) }
    name == "retry-after:" { after = now + $2 }
    name == "x-ratelimit-remaining:" { used_up = $2 == 0 }
    name == "x-ratelimit-reset:" { reset = $2 }
    END {
      until = after ? after : used_up ? reset : 0
      # Never at once, whatever the two clocks say.
      if (until) print until < now + 10 ? now + 10 : until
    }')
  [ -n "$until" ] && echo "$until" >"$LOCK.closed.$$" && mv -f "$LOCK.closed.$$" "$LOCK.closed"
}
opened() {
  local until said=false
  while read -r until 2>/dev/null <"$LOCK.closed" && [ "${EPOCHSECONDS:-$(date +%s)}" -lt "$until" ]; do
    $said || tell "GitHub takes no more calls of this account until $(date -d "@$until" +%H:%M:%S 2>/dev/null || date -r "$until" +%H:%M:%S)"
    said=true
    pause 10
  done
  ! $said || waited=true
}
waited=false
# Whether there is a run is known before it is stopped: one that may have been
# started is found first.
stopped() {
  [ -e "$at/stop" ] && [ ! -e "$at/starting" ] || return 0
  local tries=0
  while [ -n "$run" ] && [ "$tries" -lt 3 ]; do
    pause $((tries * 4))
    opened
    if gh api -i -X POST "$actions/runs/$run/cancel" >"$at/answer" 2>"$at/heard"; then break; fi
    # It has ended.
    [[ $(head -n 1 "$at/answer") != *' 409 '* ]] || break
    refused || tries=$((tries + 1))
  done
  if [ "$tries" = 3 ]; then
    : >"$at/goes-on"
    end 125 "the run $run could not be stopped, and may go on: $(cat "$at/heard")"
  fi
  end 125 'the run is stopped'
}

# The order, one for each kind of machine. What follows a check publishes a
# ticket, $LOCK.line.<arch>.<rank>.<time>.<pid>.<tree>, and holds its lock until
# the run ends. The rank is 0 for one that has its place, 1 for the head of a
# branch ga/train-*, since everybody waits for that one, and 2 for any other.
# The turn is read from the tickets' names alone: by rank, and in the order
# they came, each has a place while there is one for this kind of machine and
# one for its worktree. One that ends makes room for one more, and nobody who
# has a place loses it. Two that look in the same instant may each miss the
# other, and one more than there are places runs for as long as they do.
exec {held_ticket}>"$LOCK.ticket.$$" && flock -n -x "$held_ticket" && echo "$commit" >&"$held_ticket" ||
  end 125 "no ticket could be written beside $LOCK"
now=${EPOCHREALTIME:-$(date +%s).000000}
came=${now/[.,]/}.$$.$tree rank=2
[ -z "$(git for-each-ref --points-at "$commit" 'refs/heads/ga/train-*' 'refs/remotes/*/ga/train-*')" ] || rank=1
[ -z "$branch" ] || rank=0
ticket=$LOCK.line.$arch.$rank.$came
mv -f "$LOCK.ticket.$$" "$ticket" || end 125 "no ticket could be written beside $LOCK"

# Whether it is this check's turn; and how many run ($running, and $ours of
# this worktree), how many wait ($waiting), and which of those this one is
# ($place). A ticket whose owner is gone is removed. Whether an owner's number
# is by now another process's is asked of the ticket's lock, once in every
# minute's `closely`: it takes a process for each.
turn() {
  local file pid of closely=$1
  local -A has=()
  running=0 waiting=0 place=0
  for file in "$LOCK.line.$arch".*; do
    of=${file##*.} pid=${file%.*} pid=${pid##*.}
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
    mv "$at" "${at%.*.*}.new.$$" && rm -rf "${at%.*.*}.new.$$"
    rm -f "$ticket"
    exit 0
  fi
  exec {asker}>&-
  if $mine; then
    mv -f "$ticket" "$LOCK.line.$arch.0.$came" && ticket=$LOCK.line.$arch.0.$came
    break
  fi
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

# GitHub answers with the run it started. That it is asked to is noted before,
# and the note goes when it says no. While it stands, by a lost answer or because
# what followed the run before this was killed, there may be a run: it is looked
# for by the branch, which no other of this workflow's is of, and never asked for
# again. Where GitHub lists none for a minute, that is said, and it is over.
own=$(cat "$at/own")
# A workflow from before there was a choice takes no word of it.
machine=()
[ "$arch" = x64 ] || machine=(-F "inputs[arm64]=true")
# Notes the run that $at/answer names, if it does.
started() {
  local id url
  read -r _ id url < <(grep '^run [0-9]* http' "$at/answer") || return 1
  tell "$ref ($commit) runs at $url"
  echo "$id" >"$at/run.new" && mv "$at/run.new" "$at/run"
  run=$id
  rm -f "$at/starting"
}
unknown() {
  local stop=''
  [ ! -e "$at/stop" ] || { stop=', so it could not be stopped'; : >"$at/goes-on"; }
  end 125 "GitHub did not say whether it started the run, and lists none$stop: it may be running, or start yet. It would be of the branch $branch, which is left there for it: gh run list --branch $branch"
}
asked=0 absent=0 since=$SECONDS why=''
while [ -z "$run" ]; do
  stopped
  opened
  if [ -e "$at/starting" ]; then
    [ "$absent" -lt 6 ] && [ $((SECONDS - since)) -lt 3600 ] || unknown
    pause $((absent * 4))
    if gh api -i "$actions/workflows/$workflow/runs?branch=$branch&event=workflow_dispatch" \
      -q '.workflow_runs[0]|select(.)|"run \(.id) \(.html_url)"' >"$at/answer" 2>"$at/heard"; then
      started || absent=$((absent + 1))
    elif ! refused; then
      # No answer says nothing of the run.
      pause 10
    fi
    continue
  fi
  [ "$asked" -lt 3 ] || end 125 "the run could not be started: $why"
  pause $((asked * 4))
  asked=$((asked + 1))
  if ! push "$own:refs/heads/$branch" 2>"$at/heard"; then
    why=$(cat "$at/heard")
    continue
  fi
  : >"$at/starting"
  gh api -i -X POST "$actions/workflows/$workflow/dispatches" -f "ref=$branch" -f "inputs[command]=$command" ${machine[@]+"${machine[@]}"} \
    -F return_run_details=true -q '"run \(.workflow_run_id) \(.html_url)"' >"$at/answer" 2>"$at/heard"
  ! started || break
  why=$(cat "$at/heard")
  if refused; then
    asked=0
    rm -f "$at/starting"
  # Its own no, and not that it waited too long for what it was asked.
  elif [[ $(head -n 1 "$at/answer") =~ ^HTTP/[0-9.]+\ 4(0[0-79]|[1-9][0-9]) ]]; then
    rm -f "$at/starting"
  fi
done

# Asks GitHub, with what it answered last ($etag) so that an answer that has not
# changed is a 304, which it does not count against the hourly limit all the
# callers of one account share. What it answers is in $at/answer.
ask() { # PATH FIELDS
  gh api -i ${etag:+-H "If-None-Match: $etag"} "$actions/$1" -q "$2" >"$at/answer" 2>"$at/heard"
  case $(head -n 1 "$at/answer") in
    *' 304 '*) return 1 ;;
    *' 200 '*) etag=$(sed -n 's/^[Ee][Tt]ag: //p' "$at/answer" | tr -d '\r') ;;
    *) refused; return 2 ;;
  esac
}
# One look serves every run of this machine: $LOCK.look has the hundred newest,
# `<run> <status> <conclusion>` each, below a line of when it was asked for,
# when GitHub last answered, and with what etag. Whoever finds it old looks
# again, one at a time.
look() {
  local asked=0 heard=0 etag='' new=$LOCK.look.$$
  read -r asked heard etag 2>/dev/null <"$LOCK.look"
  [ $((clock - ${asked:-0})) -ge "$LOOK" ] || return 0
  exec {looking}>"$LOCK.looking"
  if flock -n -x "$looking"; then
    read -r asked heard etag 2>/dev/null <"$LOCK.look"
    if [ $((clock - ${asked:-0})) -ge "$LOOK" ]; then
      ask "workflows/$workflow/runs?event=workflow_dispatch&per_page=100" \
        '.workflow_runs[]|"run \(.id) \(.status) \(.conclusion)"'
      case $? in
        0) { echo "$clock $clock $etag"; sed -n 's/^run //p' "$at/answer"; } >"$new" ;;
        1) { echo "$clock $clock $etag"; tail -n +2 "$LOCK.look"; } >"$new" ;;
        *) { echo "$clock ${heard:-0} $etag"; tail -n +2 "$LOCK.look" 2>/dev/null; } >"$new" ;;
      esac
      mv -f "$new" "$LOCK.look"
    fi
  fi
  exec {looking}>&-
}

# A run that a hundred newer ones have pushed out of the look is asked for by
# itself, each time four looks have passed.
etag='' last='' clock=${EPOCHSECONDS:-$(date +%s)}
seen=$clock heard=$clock
waited=false
while :; do
  stopped
  opened
  clock=${EPOCHSECONDS:-$(date +%s)}
  look
  {
    read -r _ answered _
    while read -r of now conclusion && [ "$of" != "$run" ]; do :; done
  } 2>/dev/null <"$LOCK.look"
  if [ -n "${now:-}" ]; then
    seen=$clock heard=$answered
  elif [ $((clock - seen)) -ge $((LOOK * 4)) ]; then
    seen=$clock now=$last
    ask "runs/$run" '"run \(.status) \(.conclusion)"'
    case $? in
      0) heard=$clock; read -r _ now conclusion < <(grep '^run ' "$at/answer") ;;
      1) heard=$clock ;;
    esac
  fi
  [ -z "${now:-}" ] || [ "$now" = "$last" ] || case $now in
    in_progress) tell running ;;
    completed) ;;
    *) tell 'queued at GitHub' ;;
  esac
  last=${now:-$last}
  [ "$last" != completed ] || break
  # A refusal is no silence.
  ! $waited || heard=$clock
  waited=false
  [ $((clock - heard)) -lt 3600 ] || end 125 "GitHub said nothing of the run for an hour: $(cat "$at/heard")"
  pause 5
done

# The whole log in one call, a moment after the run has ended: an archive that
# holds each job's as a file at its root, and each step's below.
: >"$at/log"
tries=0
while [ ! -s "$at/log" ] && [ "$tries" -lt 5 ]; do
  tries=$((tries + 1))
  pause $((tries * tries * 3))
  opened
  # The headers before it are no part of the archive, and its reader knows.
  if ! gh api -i "$actions/runs/$run/logs" >"$at/answer" 2>"$at/heard"; then
    ! refused || tries=0
    continue
  fi
  python3 -I - "$at/answer" >"$at/log" 2>>"$at/heard" <<'PY' || : >"$at/log"
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    for name in archive.namelist():
        if "/" not in name:
            sys.stdout.buffer.write(archive.read(name))
PY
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
