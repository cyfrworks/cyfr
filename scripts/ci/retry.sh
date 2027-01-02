#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Run a request to a network service, up to three times:
# scripts/ci/retry.sh CMD [ARGS...]
#
# A registry that answers 500 or 503, or a transparency log too slow to
# answer a signing, usually answers again within the minute. Only for a
# command that is safe to repeat.
#
# One that hangs is ended, with all that it started, and counts as failed: some do for
# as long as they are let, and apt has with a limit of its own for a silent server. A
# try has five minutes, several times what the longest here takes. Past that it goes on
# for as long as this machine still receives something, so a slow download comes to its
# end; where that cannot be read, as on a Mac, the five minutes are all it has. What
# is asked of `sudo` is ended by root, as nobody else may.
#
# Exit status is CMD's last, 143 where that one was ended and 137 where it did not heed
# that, 64 with no command.
set -uo pipefail

[ "$#" -gt 0 ] || { echo "usage: $0 CMD [ARGS...]" >&2; exit 64; }
if [ "$1" = sudo ]; then shift; exec sudo "$0" "$@"; fi

# What this machine has received so far, in bytes, but from itself.
received() {
  local all=0 name bytes rest
  while read -r name bytes rest; do
    case "$name" in lo:) ;; *:) all=$((all + bytes)) ;; esac
  done < <(cat /proc/net/dev 2>/dev/null)
  echo "$all"
}

# Ends the process group of CMD once it hangs: $1 is its number, $2 what it is called.
# Nothing comes where it is less than 100 kB in 20 seconds: a machine of GitHub's that
# does nothing at all receives up to half of that.
watches() {
  local before
  sleep 300
  while before=$(received); sleep 20; [ $(($(received) - before)) -ge 100000 ]; do :; done
  echo "==> $2 hangs, and is ended" >&2
  kill -TERM -- "-$1"
  sleep 10
  kill -KILL -- "-$1"
}

# Runs CMD, and whoever watches it, each in a process group of its own.
try() {
  local it watch code
  set -m
  "$@" & it=$!
  watches "$it" "$1" >/dev/null & watch=$!
  set +m
  trap 'kill -TERM -- "-$it" "-$watch"; exit 143' INT TERM
  { wait "$it"; code=$?; kill -KILL -- "-$watch"; wait "$watch"; } 2>/dev/null
  trap - INT TERM
  return "$code"
}

for attempt in 1 2; do
  try "$@" && exit 0
  echo "==> $1 failed (attempt $attempt of 3), trying again in 30 s" >&2
  sleep 30
done
try "$@"
