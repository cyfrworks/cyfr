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

cd "$(dirname "${BASH_SOURCE[0]}")/measure/hosting/hostd"
unformatted=$(gofmt -l .)
[ -z "$unformatted" ] || { printf 'gofmt would change:\n%s\n' "$unformatted" >&2; exit 1; }
go vet ./...
CGO_ENABLED=1 go test -race -count=1 ./...
