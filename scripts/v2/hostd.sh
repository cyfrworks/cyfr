#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Check the hosting daemon's stand-in, which the scorecard's homes are
# opened and weighed by: scripts/v2/hostd.sh
#
# Exit 0 when it is formatted, vetted and its tests pass with the race
# detector on, which needs cgo and a C compiler.
set -euo pipefail

# A home of the stand-in's refuses to start with a pipe nobody gave it, which
# would be another home's. A runner of GitHub's leaves one of its own open to
# each step, so what this was started with is closed here. 255 is Bash's own,
# which no program it runs has.
for open in /proc/self/fd/*; do
  open=${open##*/}
  if [ "$open" -gt 2 ] && [ "$open" != 255 ]; then exec {open}>&-; fi
done

cd "$(dirname "${BASH_SOURCE[0]}")/measure/hosting/hostd"
unformatted=$(gofmt -l .)
[ -z "$unformatted" ] || { printf 'gofmt would change:\n%s\n' "$unformatted" >&2; exit 1; }
go vet ./...
CGO_ENABLED=1 go test -race -count=1 ./...
