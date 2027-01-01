#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A cap on the memory of what a script runs, so that one test gone wrong does
# not take the machine down with it. Source it (Bash 3.2 or later):
#
#   cap_start MB
#       From then on looks twice a second at every process under this shell
#       and kills one that holds more than MB megabytes (its resident
#       memory, as ps says it), naming it by how its command begins and
#       ends, what it held and the cap on stderr. The others go on. It ends with this shell.
#   cap_end
#       Ends that, and returns 1 after saying once more what was killed, or 0
#       where nothing was. What is said last is what a reader of a long log
#       sees first.
#
# A runtime's own limit does not do for this: V8's is on its heap, and what
# node compares two large objects with lies outside of it.

CAP_MB="" CAP_SAID="" CAP_WATCH=""

cap_start() {
  CAP_MB=$1
  CAP_SAID=$(mktemp "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-cap.XXXXXX") || return 1
  cap_watch "$$" "$CAP_MB" "$CAP_SAID" &
  CAP_WATCH=$!
}

cap_end() {
  kill "$CAP_WATCH" 2>/dev/null
  wait "$CAP_WATCH" 2>/dev/null
  local said
  said=$(cat "$CAP_SAID")
  rm -f "$CAP_SAID"
  [ -n "$said" ] || return 0
  printf '%s\n' "$said" >&2
  return 1
}

# `cap_watch ROOT MB SAID`: the looks, until ROOT is gone or cap_end ends them.
# A look that has begun is finished first: what it killed is said in both
# places before cap_end reads them.
cap_watch() {
  local root=$1 mb=$2 said=$3 pid held what ended=""
  trap 'ended=1' TERM
  while [ -z "$ended" ] && kill -0 "$root" 2>/dev/null; do
    while read -r pid held what; do
      kill -KILL "$pid" 2>/dev/null || continue
      echo "==> memory cap: $what held $held MB and was killed by this cap (scripts/lib/cap.sh), not by a fault of what it ran: $mb MB is the most that one process of this run may hold. A test that compares whole objects does this on the day it fails, as what node prints of two that differ has no end: compare what is meant of them." | tee -a "$said" >&2
    done < <(ps -axo pid=,ppid=,rss=,command= | awk -v root="$root" -v most="$((mb * 1024))" '
      { up[$1] = $2; if ($3 > most) { held[$1] = int($3 / 1024); pid = $1; $1 = $2 = $3 = ""; sub(/^ +/, ""); sub(/^[^ ]*\//, ""); what[pid] = length($0) <= 160 ? $0 : substr($0, 1, 40) " … " substr($0, length($0) - 117) } }
      END { for (pid in held) { at = pid; while (at in up && at != root && at > 1) at = up[at]; if (at == root && pid != root) print pid, held[pid], what[pid] } }')
    [ -n "$ended" ] || { sleep 0.5 & wait "$!"; }
  done
  [ -n "$ended" ] || rm -f "$said"
}
