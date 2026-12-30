#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Run one check on a machine of GitHub's:
#   scripts/github-check.sh [-a] [-r REF] [--] command [args]
#   scripts/github-check.sh --stop [-a] [-r REF] [--] [command [args]]
#
# The command runs from the root of a checkout of REF (HEAD by default), of the
# repository this is called in. What is not committed is not in it. It is given
# the caches main left, and Rust, Go or Node where it names them
# (scripts/ci/command-needs.sh). A pipe, a list or a variable is a shell's:
#   scripts/github-check.sh -- cargo test --locked -p sanctum
#   scripts/github-check.sh -- bash -c 'cd apps/codex && go test ./...'
#
# With -a the machine is an arm64 one, for which fewer jobs wait than for the
# others. Both kinds share the 180 that GitHub runs at once for the account. It
# is for what does not depend on the processor: Prism's tests, the scripts',
# Go's, the scans. Rust has no cache there and is built from nothing, which for
# one crate's tests is still the shorter way: `cargo test -p sanctum --lib` took
# 97 seconds from the asking to the answer (2026-12-30).
#
# The repository is public, and so are the command and all that it says.
#
# It takes no place in this machine's queue (scripts/heavy-check.sh). GitHub's
# machines are few beside what is asked of them, and the pull requests' own
# checks wait for the same ones, so these keep an order of their own: 24 of
# them run at once from this machine, and 40 with -a, and of each kind 3 from
# one worktree. The rest wait here, first come, first served, but one whose
# worktree has its 3 holds back none of another, and the head of a branch
# ga/train-* goes before the others. Put what belongs together into one command:
# it waits once.
#
# Each pushes a commit of its own to a branch of its own, try/<name>, and the
# branch is taken away when the run ends. That commit has REF's files and
# REF's parents: what a run says is written on its commit, and there it is on
# none that a pull request or a release is judged by.
#
# The run is one-check.yml's, as REF has it, so REF has to hold it.
#
# What the command said is printed when it has ended, on stdout, between
# `_START=<pid>` and `_EXIT=<pid> <status>`, as scripts/await-task.sh reads
# them. How the run goes is told on stderr, and its place while it waits here.
#
# A run that GitHub has goes on when this is ended before it, by a signal or
# outright: scripts/lib/github-run.sh follows it, in a process of its own, and
# keeps its place. The same command, asked again of the same commit from the
# same worktree, takes that run over, or its result for a day; one that did not
# run or did not end has none, and is run again. Where GitHub was asked to start
# a run and its answer was lost, the run is looked for and never asked for again:
# if none is found, that is said, with the branch it would be of, and whoever
# asks for the same after that starts another. A run that somebody still waits
# for is nobody else's, so that the same check can run twice at once. A check
# that still waits here is over with whoever asked for it.
#
# What is kept of a run lies where TMPDIR says, or in /var/tmp: it is found
# again, and stopped, from the same TMPDIR alone.
#
# GitHub takes 5,000 calls an hour from an account and then none until the hour
# is over. A run then goes on, and is read when GitHub answers again.
#
# --stop stops the runs of this worktree: of the command, if one is given, on
# REF, and else all of them. Whoever waits for one gets 125, and is told if it
# could not be stopped; of one that nobody waits for --stop says so itself, and
# ends with 1. Nothing else stops
# a run that GitHub has; and a pattern for pkill(1) finds everybody's checks on
# this machine, not one's own.
#
# It needs Bash 4.1, python3, flock(1) and setsid(1) (util-linux) or perl; on macOS:
# brew install bash flock. Exit statuses:
#   the command's own   once it ended
#   125                 it did not run, or did not end: the run could not be
#                       started or followed, was stopped, or took over 45
#                       minutes. What there is of the log is printed.
#   129, 130, 143       on HUP, INT and TERM
#   64                  usage
#   69                  a program it needs is not here
set -uo pipefail

# Where the runs are kept, each in a folder $KEPT.<key>.<pid>, whose key is the
# worktree's, the commit's, the machine's and the command's. Whoever waits for a
# run holds the lock of the folder's `asker`, and whoever follows it that of its
# `follower`. The places are kept elsewhere (scripts/lib/github-run.sh): this
# machine has one order, whatever TMPDIR says.
KEPT=${TMPDIR:-/var/tmp}/cyfr-github-check

usage() {
  echo "usage: $0 [-a] [-r REF] [--] command [args]" >&2
  echo "       $0 --stop [-a] [-r REF] [--] [command [args]]" >&2
  exit 64
}
tell() { echo "==> github-check: $*" >&2; }

ref=HEAD stop=false arch=x64
while [ "$#" -gt 0 ]; do
  case $1 in
    -r) [ "$#" -ge 2 ] || usage; ref=$2; shift 2 ;;
    -a) arch=arm64; shift ;;
    --stop) stop=true; shift ;;
    --) shift; break ;;
    -*) usage ;;
    *) break ;;
  esac
done
[ "$#" -gt 0 ] || $stop || usage
workflow=one-check.yml
commit=$(git rev-parse --verify --quiet "$ref^{commit}") || { echo "$ref is no commit here" >&2; exit 64; }
$stop || git cat-file -e "$commit:.github/workflows/$workflow" 2>/dev/null ||
  { echo "$ref has no .github/workflows/$workflow: merge main into it first" >&2; exit 64; }
$stop || [ "$arch" = x64 ] || git grep -q '^      arm64:$' "$commit" -- ".github/workflows/$workflow" ||
  { echo "$ref has a .github/workflows/$workflow that knows no arm64 machine: merge main into it first" >&2; exit 64; }
if [ "${BASH_VERSINFO[0]}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" = 4 ] && [ "${BASH_VERSINFO[1]}" -lt 1 ]; }; then
  echo "github-check needs Bash 4.1 or later, this is $BASH_VERSION (on macOS: brew install bash)" >&2
  exit 69
fi
command -v python3 >/dev/null 2>&1 || { echo 'python3 is required' >&2; exit 69; }
command -v flock >/dev/null 2>&1 || { echo 'flock is required (util-linux; on macOS: brew install flock)' >&2; exit 69; }
apart=(setsid --fork)
command -v setsid >/dev/null 2>&1 || apart=(perl -MPOSIX -e 'fork and exit; POSIX::setsid(); exec @ARGV')
command -v "${apart[0]}" >/dev/null 2>&1 || { echo 'setsid (util-linux) or perl is required' >&2; exit 69; }

follow=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/github-run.sh
command=''
[ "$#" = 0 ] || command=$(printf '%q ' "$@")
command=${command% }
# The repository whose worktrees share its commits, which is there after any
# one of them is gone; and this worktree.
home=$(cd "$(git rev-parse --git-common-dir)" && pwd -P) || exit 69
tree=$(git rev-parse --absolute-git-dir | cksum) || exit 69
tree=${tree%% *}
key=$(printf '%s\n' "$home" "$tree" "$commit" "$arch" "$command" | git hash-object --stdin) || exit 69

# Starts what follows the run of folder $1, unless something does. Whoever finds
# the lock of `follower` free has it, and hands it to what it starts: so it is
# never free while a run is followed, or about to be. With `unasked` it is asked
# by somebody who does not wait for that run: one that has nothing at GitHub is
# then over, unless another waits for it.
followed() (
  { exec {led}<>"$1/follower"; } 2>/dev/null &&
    flock -n -x "$led" && [ -e "$1/follower" ] && [ ! -e "$1/status" ] || exit 1
  if [ "${2:-}" = unasked ] && [ ! -e "$1/branch" ]; then
    exec {asker}<>"$1/asker" && flock -n -x "$asker" && gone "$1"
    exit 1
  fi
  [ -z "$asker" ] || exec {asker}>&-
  cd "$(cat "$1/home")" && "${apart[@]}" bash "$follow" "$1" "$led" </dev/null >/dev/null 2>&1
  exit 0
)
asker=''
# Takes the folder $1 away, whole in one step: what comes late to follow its run
# finds all of it or nothing.
gone() { mv "$1" "$KEPT.new.$$" && rm -rf "$KEPT.new.$$"; }

if $stop; then
  told=()
  for run in "$KEPT".[0-9a-f]*; do
    [ "$(cat "$run/tree" 2>/dev/null)" = "$tree" ] && [ ! -e "$run/status" ] || continue
    [ -z "$command" ] || [[ ${run#"$KEPT".} == "$key".* ]] || continue
    : >"$run/stop" && followed "$run"
    told+=("$run")
  done
  tell "${#told[@]} told to stop"
  # How each ended is told to who waits for it, who takes its folder away, or
  # else here. One whose start is looked for takes a minute and more.
  failed=0
  for run in ${told[@]+"${told[@]}"}; do
    for _ in $(seq 180); do [ -d "$run" ] && [ ! -e "$run/status" ] || break; sleep 1; done
    if [ -e "$run/goes-on" ]; then
      tail -n 1 "$run/said" >&2
      failed=1
    elif [ -d "$run" ] && [ ! -e "$run/status" ]; then
      tell "after three minutes this one is not stopped yet, and still will be: $(cat "$run/command" 2>/dev/null)"
      failed=1
    fi
  done
  exit "$failed"
fi

finish() {
  local status=$?
  trap '' HUP INT TERM
  if [ -n "$taken" ]; then
    gone "$run"
  elif [ -e "$run/branch" ]; then
    tell 'the run goes on: the same command on the same commit takes it over from this worktree, and --stop stops it'
  fi
  printf '_EXIT=%s %s\n' "$$" "$status"
}
taken='' run=''
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
printf '_START=%s\n' "$$"

[ "$commit" != "$(git rev-parse HEAD)" ] || [ -z "$(git status --porcelain)" ] ||
  tell 'what is not committed here is not in it'

# Whether folder $1 has nothing to give: its run did not end, or did so a day
# ago, or just when it was told to stop. That there may be a run which was not
# found is kept for a day, for who asks for the same.
spent() {
  [ -e "$1/status" ] || return 1
  [ -z "$(find "$1/status" -mmin +1440)" ] || return 0
  [ ! -e "$1/starting" ] && { [ -e "$1/stop" ] || [ "$(cat "$1/status")" = 125 ]; }
}
# What nobody waits for. This command's on this commit is taken over, however far
# it is. Of the others the lock of `asker` is taken only where nothing follows
# them: to what does it says that somebody waits.
for each in "$KEPT".[0-9a-f]*; do
  own=false
  [[ ${each#"$KEPT".} != "$key".* ]] || { [ -e "$each/stop" ] && [ ! -e "$each/status" ]; } || own=true
  if ! $own && [ ! -e "$each/status" ]; then
    followed "$each" unasked
    continue
  fi
  [ -e "$each/asker" ] && exec {asker}<>"$each/asker" || continue
  if flock -n -x "$asker" && [ -e "$each/asker" ]; then
    if spent "$each"; then
      gone "$each"
    elif $own; then
      run=$each
      tell "$ref ($commit) has a run of this command already, which nobody waits for"
      # One that was not found is looked for again.
      [ ! -e "$each/starting" ] || rm -f "$each/stop" "$each/goes-on" "$each/status"
      break
    fi
  fi
  exec {asker}>&-
  asker=''
done
if [ -z "$run" ]; then
  new=$KEPT.new.$$
  mkdir "$new" && printf '%s' "$command" >"$new/command" && echo "$commit" >"$new/commit" && echo "$tree" >"$new/tree" && echo "$home" >"$new/home" && echo "$arch" >"$new/arch" &&
    echo "$ref" >"$new/ref" && : >"$new/follower" && : >"$new/said" && exec {asker}<>"$new/asker" && flock -n -x "$asker" &&
    mv "$new" "$KEPT.$key.$$" || { tell "no folder could be made at $KEPT"; rm -rf "$new"; exit 125; }
  run=$KEPT.$key.$$
fi

told=0 started=0
while :; do
  ended=false
  [ ! -e "$run/status" ] || ended=true
  # Counted first: a line that comes meanwhile is the next turn's.
  lines=$(wc -l <"$run/said")
  [ "$lines" = "$told" ] || sed -n "$((told + 1)),${lines}p" "$run/said" >&2
  told=$lines
  ! $ended || break
  # What follows it was killed with everything else, or was never there.
  if followed "$run"; then
    started=$((started + 1))
    [ "$started" -le 5 ] || { tell 'nothing follows the run for long'; exit 125; }
  fi
  # Without the lock, which it would hold for as long as it outlives this.
  sleep 5 {asker}>&- & wait "$!"
done
taken=true
[ ! -e "$run/out" ] || cat "$run/out"
exit "$(cat "$run/status")"
