#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Writes to FILE the archive of its schema that the release published last has
# (scripts/release/schema-archive.py), and prints which that is:
#   scripts/ci/last-schema.sh FILE
#
# The archive is the one that release's checksums.txt names, and that file is
# signed by the release workflow for that very tag: nothing of the archive is
# written before both hold (apps/codex/internal/release). Printed is a line of
# the version and the archive's SHA-256, or `none` where no release is published,
# and then there is no FILE.
#
# It needs gh, signed in, and Go. Exit 0, 1 when it cannot be told, 64 usage.
set -euo pipefail

[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: $0 FILE" >&2; exit 64; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
file=$(realpath -m -- "$1")
rm -f -- "$file"
published=$("$root/scripts/ci/published-releases.sh") || { echo '::error::the published releases could not be read' >&2; exit 1; }
if [ -z "$published" ]; then
  echo none
  exit 0
fi
last=$(head -n 1 <<<"$published")
(cd "$root/apps/codex" && "$root/scripts/ci/retry.sh" go run ./internal/release/fetch "$last" cyfr-schema.tar.gz "$file" >&2) ||
  { echo "::error::release $last has no archive of its schema that is signed for it" >&2; exit 1; }
echo "$last $(sha256sum <"$file" | cut -d ' ' -f 1)"
