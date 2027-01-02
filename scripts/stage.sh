#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Runs the checks for a change, or the host's own of a night:
#   scripts/stage.sh [-l LOGDIR] [-n] save|handoff [-- PATHS]
#   scripts/stage.sh [-l LOGDIR] [-n] nightly
#
# save is for after an edit, handoff for before a change is reported ready, and
# nightly is the janitor and the proofs only this host can run, of the checkout
# as it is. What each runs is scripts/stages.tsv, whose header says how a
# row is read.
#
# A night asks of no change: it runs every row it has, one after another and
# each on a ticket of its own. It has no base and builds nothing before its rows,
# so it needs no Cargo itself. A systemd unit's PATH has no folder of Cargo's,
# and a row may build with it: rustup's own, where it is there, is put at the end
# of PATH for them, before nothing that is there.
#
# The change is what differs between the working tree and a base, the files
# Git does not track yet among it: HEAD for save, and for handoff the commit
# the branch left origin/main at. STAGE_BASE names another. PATHS name the
# changed files instead.
#
# The two programs the rows are chosen by, contracts-gen and workspace-check,
# are built first, on a quarter of the machine, when a source of theirs has
# changed since they last were. Then every ticket queues at once, and the
# rows on none run beside them. Every row runs whatever another ends with.
#
# Stdout is `_START=<pid>` first and `_EXIT=<pid> <status>` last, as
# scripts/await-task.sh reads them, and between them one line per row:
#   <check>: ok|failed <status> <seconds>s
#   <check>: skipped (<reason>)
# -n prints `would run <check> (<ticket>): <command>` or `would skip
# <check>: <reason>` for each row and runs none. A row's output is in
# LOGDIR/<check>.log, a ticket's queue in LOGDIR/<ticket>.queue.log, and
# LOGDIR/times.tsv holds `<check> <start> <end>` for each row that ran, and
# for the programs' build as `tools`, in seconds with their fraction. Without -l LOGDIR is a new folder of
# scripts/lib/run-names.sh's run_names_root, which scripts/janitor.sh
# sweeps; it is named on stderr. A handoff ends with one line on stderr that
# says which commit and tree it was of.
#
# Exits 0 when every row that ran passed, 1 when one did not or the programs
# did not build, 64 on usage or inside a heavy-check, 65 for a table that
# cannot be read, 69 without a base, and 130, 143 and 129 on INT, TERM and
# HUP once every row has stopped. A save or a handoff of nothing is 1. It
# needs Bash 5.1 or later.
set -uo pipefail

finished=false
children=()
on_exit() {
  local status=$?
  trap - EXIT
  trap '' INT TERM HUP
  if [ "$status" = 0 ] && ! $finished; then status=1; fi
  printf '_EXIT=%s %s\n' "$$" "$status"
  exit "$status"
}
on_signal() {
  trap '' INT TERM HUP
  [ "${#children[@]}" = 0 ] || kill -TERM "${children[@]}" 2>/dev/null
  wait
  exit "$1"
}
printf '_START=%s\n' "$$"
trap on_exit EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP

usage="usage: $0 [-l LOGDIR] [-n] save|handoff [-- PATHS] | $0 [-l LOGDIR] [-n] nightly"
refuse() { echo "$2" >&2; exit "$1"; }

stage='' logdir='' dry=false paths=()
while [ "$#" -gt 0 ]; do
  case $1 in
    -l) [ "$#" -ge 2 ] || refuse 64 "$usage"; logdir=$2; shift 2 ;;
    -n) dry=true; shift ;;
    --) shift; [ "$#" -gt 0 ] || refuse 64 "$usage"; paths=("$@"); break ;;
    save | handoff | nightly) [ -z "$stage" ] || refuse 64 "$usage"; stage=$1; shift ;;
    *) refuse 64 "$usage" ;;
  esac
done
[ -n "$stage" ] || refuse 64 "$usage"
[ "$stage" != nightly ] || [ "${#paths[@]}" = 0 ] || refuse 64 "$usage"
[ -z "${HEAVY_CHECK_HELD:-}" ] || refuse 64 'the stage queues its own tickets: run this outside scripts/heavy-check.sh'
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$root" || exit 1

if [ "$stage" != nightly ]; then
  base=${STAGE_BASE:-}
  if [ -z "$base" ]; then
    if [ "$stage" = save ]; then base=HEAD; else base=$(git merge-base HEAD origin/main 2>/dev/null); fi
  fi
  base=$(git rev-parse --verify --quiet --end-of-options "$base^{commit}") || refuse 69 "$stage has no base: STAGE_BASE names one"
fi

if [ -n "$logdir" ]; then
  mkdir -p "$logdir" && logdir=$(cd "$logdir" && pwd -P) || refuse 64 "$logdir cannot hold the logs"
else
  # shellcheck source=../lib/run-names.sh
  logdir=$(. scripts/lib/run-names.sh && folder=$(run_names_root) && mktemp -d "$folder/cyfr-stage.$stage.XXXXXX") ||
    refuse 1 'there is no folder for the logs'
fi
echo "stage: $stage logs in $logdir" >&2
: >"$logdir/times.tsv"

# tree: the tree a commit of the working files would have, made in a copy
# of the index, so that the index stays as it is.
tree() {
  local index=$logdir/index
  cp "$(git rev-parse --path-format=absolute --git-path index)" "$index" &&
    GIT_INDEX_FILE=$index git add --all && GIT_INDEX_FILE=$index git write-tree
  rm -f "$index"
}
# Before the table and the change are read: an edit made between them and the
# rows would else be in the tree that passes, and in none of its checks.
if [ "$stage" = handoff ] && ! $dry; then
  before=$(tree 2>/dev/null)
  export STAGE_TREE=$before
fi

# --- the table -------------------------------------------------------------

table=scripts/stages.tsv
checks=() tickets=() holds=() whens=() commands=()
while IFS= read -r line; do
  case $line in '' | '#'*) continue ;; esac
  IFS=$'\t' read -r of check ticket hold when command <<<"$line"
  [[ $of =~ ^(save|handoff|nightly)$ && $check =~ ^[a-z0-9-]+$ && $ticket =~ ^(-|[a-z]+)$ && $hold =~ ^[1-9][0-9]*$ && -n $when && -n $command ]] ||
    refuse 65 "$table: not a row: $line"
  [[ ,$when, != *,,* ]] || refuse 65 "$table: a word of when is empty: $line"
  [ "$of" != nightly ] || [ "$when" = always ] || refuse 65 "$table: a night's row runs always: $line"
  [ "$of" = "$stage" ] || continue
  [[ " ${checks[*]-} " != *" $check "* ]] || refuse 65 "$table: $stage has two rows named $check"
  checks+=("$check") tickets+=("$ticket") holds+=("$hold") whens+=("$when") commands+=("$command")
done <"$table" || refuse 65 "$table cannot be read"
[ "${#checks[@]}" -gt 0 ] || refuse 65 "$table has no row for $stage"

# --- what the change needs -------------------------------------------------

# reads_change: what the change is and affects, in `paths` and `of`, by the two
# programs, built where a source of theirs is newer.
declare -A of=()
reads_change() {
  local tools built sources began affected name value
  tools=${CARGO_TARGET_DIR:-$root/target}/debug
  built=$tools/.stage-tools
  sources=(contracts/gen contracts/authority.json crates/workspace-check Cargo.toml Cargo.lock rust-toolchain.toml)
  if [ ! -x "$tools/contracts-gen" ] || [ ! -x "$tools/workspace-check" ] || [ ! -e "$built" ] ||
    [ -n "$(find "${sources[@]}" -newer "$built" -print -quit)" ]; then
    # Marked with when the build began, so an edit made meanwhile is newer.
    touch "$logdir/began"
    began=$EPOCHREALTIME
    scripts/heavy-check.sh -- cargo build --quiet --locked -p contracts-gen -p workspace-check >"$logdir/tools.log" 2>&1 &
    children=("$!")
    wait "$!" || { cat "$logdir/tools.log" >&2; refuse 1 'contracts-gen and workspace-check do not build'; }
    children=()
    touch -r "$logdir/began" "$built"
    printf 'tools\t%s\t%s\n' "$began" "$EPOCHREALTIME" >>"$logdir/times.tsv"
  fi

  # The one change set: what selects the rows is what the lane is of.
  if [ "${#paths[@]}" = 0 ]; then
    mapfile -d '' -t paths < <(
      git diff --name-only --no-renames -z "$base" --
      git ls-files --others --exclude-standard -z
    )
  fi
  [ "${#paths[@]}" -gt 0 ] || refuse 1 "nothing differs from $base"
  printf '%s\0' "${paths[@]}" >"$logdir/paths"
  affected=$("$tools/workspace-check" affected --contracts-gen "$tools/contracts-gen" --base "$base" --files-from "$logdir/paths") || exit 1
  while IFS='=' read -r name value; do of[$name]=$value; done <<<"$affected"
  export STAGE_BASE=$base STAGE_TOOLS=$tools
  STAGE_CHANGED=$(as_options "${of[changed]}") STAGE_PACKAGES=$(as_options "${of[packages]}")
  export STAGE_CHANGED STAGE_PACKAGES
}
as_options() { local name; for name in $1; do printf -- '-p %s ' "$name"; done; }
export STAGE_LOGDIR=$logdir
if [ "$stage" != nightly ]; then
  reads_change
elif [ -d "${CARGO_HOME:-$HOME/.cargo}/bin" ]; then
  export PATH="$PATH:${CARGO_HOME:-$HOME/.cargo}/bin"
fi

# selected WHEN: whether the change selects a row.
selected() {
  local words word path
  IFS=, read -r -a words <<<"$1"
  for word in "${words[@]}"; do
    case $word in
      always) return 0 ;;
      crates) [ -z "${of[packages]}" ] || return 0 ;;
      *)
        [[ " ${of[suites]} " != *" $word "* ]] || return 0
        for path in "${paths[@]}"; do
          # shellcheck disable=SC2053 # the word is a pattern
          [[ $path != $word ]] || return 0
        done ;;
    esac
  done
  return 1
}

runs=()
for i in "${!checks[@]}"; do
  if selected "${whens[i]}"; then runs+=("$i"); fi
done
if $dry; then
  for i in "${!checks[@]}"; do
    if [[ " ${runs[*]} " = *" $i "* ]]; then
      quarter="ticket ${tickets[i]}"
      [ "${tickets[i]}" != - ] || quarter='no quarter'
      echo "would run ${checks[i]} ($quarter): ${commands[i]}"
    else
      echo "would skip ${checks[i]}: the change needs no ${whens[i]}"
    fi
  done
  finished=true
  exit 0
fi

# --- the run ---------------------------------------------------------------

failed=0
declare -A groups=()
order=()
for i in "${runs[@]}"; do
  # A row on no quarter is a group of its own, and so is each of a night's.
  group=${tickets[i]}
  [ "$group" != - ] || group=-${checks[i]}
  [ "$stage" != nightly ] || group+=.${checks[i]}
  [ -n "${groups[$group]+set}" ] || order+=("$group")
  groups[$group]+="$i "
done
for group in "${order[@]}"; do
  rows=() total=0
  for i in ${groups[$group]}; do
    # The row's own Bash notes when it began and ended, and ends as it did.
    noted="trap 'printf \"%s\\t%s\\t%s\\n\" ${checks[i]} \$began \$EPOCHREALTIME >>\"\$STAGE_LOGDIR/times.tsv\"' EXIT; began=\$EPOCHREALTIME; "
    rows+=("$i" "${checks[i]}" "${holds[i]}" "$noted${commands[i]}")
    total=$((total + holds[i] + 60))
  done
  results=$logdir/$group.results
  : >"$results"
  chain=(bash scripts/lib/stage-chain.sh "$$" "$results" "${rows[@]}")
  case $group in
    -*) "${chain[@]}" >"$logdir/$group.queue.log" 2>&1 & ;;
    *) scripts/heavy-check.sh -t "$total" -- "${chain[@]}" >"$logdir/$group.queue.log" 2>&1 & ;;
  esac
  children+=("$!")
  if [ "$stage" = nightly ]; then
    wait "$!" || failed=1
    children=()
  fi
done

for pid in "${children[@]}"; do wait "$pid" || failed=1; done
children=()

declare -A status=() took=()
for group in "${order[@]}"; do
  while read -r i ended; do status[$i]=$ended; done <"$logdir/$group.results"
done
while IFS=$'\t' read -r check start end; do
  took[$check]=$(((${end/./} - ${start/./}) / 1000000))
done <"$logdir/times.tsv"
for i in "${!checks[@]}"; do
  check=${checks[i]}
  if [[ " ${runs[*]} " != *" $i "* ]]; then
    echo "$check: skipped (the change needs no ${whens[i]})"
  elif [ "${status[$i]:-}" = 0 ]; then
    echo "$check: ok ${took[$check]:-0}s"
  else
    # A row its ticket left with no status did not run.
    failed=1
    echo "$check: failed ${status[$i]:-1} ${took[$check]:-0}s"
    tail -n 40 "$logdir/$check.log" >&2 2>/dev/null
  fi
done

if [ "$stage" = handoff ]; then
  after=$(tree 2>/dev/null) state=uncommitted
  if [ -z "$before" ] || [ "$before" != "$after" ]; then
    state='moved: the files changed while it ran' failed=1
  elif [ "$after" = "$(git rev-parse 'HEAD^{tree}')" ]; then
    state=committed
  fi
  result=passed
  [ "$failed" = 0 ] || result=failed
  echo "stage: receipt: handoff $result, commit $(git rev-parse HEAD), tree ${after:-unknown}, $state, base $base, logs $logdir" >&2
fi
finished=true
exit "$failed"
