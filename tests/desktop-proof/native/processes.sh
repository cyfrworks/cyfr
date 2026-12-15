# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The processes below one, as the system lists them, sourced by the
# home-free smoke (smoke.sh), which sets OS and pipefail, and held by
# apps/codex/desktop/test/smoke-processes.test.mjs.
#
# A process's id alone does not name it on Windows: an ended process's id
# is given out again, and a process keeps the id of the parent that
# started it after that parent has ended. So a new app can be given the id
# the system's own winlogon.exe or services.exe names as its parent. Each
# row below therefore carries when its process started, and is
#
#   PID PARENT STARTED ARGS
#
# STARTED in milliseconds, and 0 on Linux and macOS, where an ended
# parent's children are given another.

# Every running process, a row each; a zombie is none. It fails when the
# system's list does. On Windows ARGS begins with the process's name,
# since the system shows no command line for some of its own.
procs() {
  if [ "$OS" = windows ]; then
    pwsh -NoProfile -NonInteractive -Command \
      '$ErrorActionPreference = "Stop"; Get-CimInstance Win32_Process | ForEach-Object { "{0} {1} {2} {3}: {4}" -f $_.ProcessId, $_.ParentProcessId, $(if ($_.CreationDate) { ([DateTimeOffset]$_.CreationDate).ToUnixTimeMilliseconds() } else { 0 }), $_.Name, $_.CommandLine }' | tr -d '\r'
  else
    ps -A -ww -o pid= -o ppid= -o stat= -o args= | awk '$3 !~ /^Z/ { $3 = 0; print }'
  fi
}

# The rows of the processes below PID: each was started by the one it
# names as its parent, which did not start after it. It fails, with no
# row, when they cannot be listed, as when PID itself is not in the list.
descendants() {
  procs | awk -v root="$1" '
    { parent[$1] = $2; started[$1] = $3; row[$1] = $0 }
    END {
      if (!(root in parent)) exit 1
      for (p in parent) {
        q = p
        for (i = 0; i < 64 && (parent[q] in parent) && started[parent[q]] + 0 <= started[q] + 0; i++) {
          q = parent[q]
          if (q == root) { print row[p]; break }
        }
      }
    }'
}

# The rows of the processes of ROWS, as descendants printed them, that
# still run: the same id, started at the same time. It fails when the
# processes cannot be listed.
still() {
  procs | ROWS=$1 awk '
    BEGIN { n = split(ENVIRON["ROWS"], rows, "\n"); for (i = 1; i <= n; i++) { split(rows[i], f, " "); want[f[1] " " f[3]] } }
    ($1 " " $3) in want
    END { exit !NR }'
}
