#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Check the command line's generated table: scripts/v2/cli-table.sh
#
# apps/codex/internal/ops/v2 is behind the `cyfr_v2` build tag, which no
# other check of the module sets. Exit 0 when it is formatted, vetted and
# its tests pass.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../../apps/codex"
unformatted=$(gofmt -l internal/ops/v2)
[ -z "$unformatted" ] || { printf 'gofmt would change:\n%s\n' "$unformatted" >&2; exit 1; }
go vet -tags cyfr_v2 ./internal/ops/v2/
go test -tags cyfr_v2 -count=1 ./internal/ops/v2/
