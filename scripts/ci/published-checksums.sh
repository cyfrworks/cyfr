#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Writes the checksums.txt of the published release VERSION to FILE, as anybody
# gets it, once it verifies as signed by the release workflow for that very tag
# (apps/codex/internal/release):
#   scripts/ci/published-checksums.sh VERSION FILE
#
# What a release's run does after the publication begins from this, and from
# nothing that the job which published had: so it can be run again alone.
#
# It needs Go. Exit 0, 1 where there is none that verifies, 64 usage.
set -euo pipefail

[ "$#" -eq 2 ] && [ -n "$1" ] && [ -n "$2" ] || { echo "usage: $0 VERSION FILE" >&2; exit 64; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
file=$(realpath -m -- "$2")
rm -f -- "$file"
(cd "$root/apps/codex" && "$root/scripts/ci/retry.sh" go run ./internal/release/fetch "$1" checksums.txt "$file" >&2) ||
  { echo "::error::release $1 is not published, or its checksums.txt is not signed for it" >&2; exit 1; }
echo "the checksums.txt of $1 is signed for it, and names this many files: $(wc -l <"$file" | tr -d ' ')"
