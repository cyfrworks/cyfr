#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Whether a home of the last published release opens on this tree:
#   tests/update-proof/archived.sh IMAGE [RECORD]
#
# IMAGE is this tree's home. Each release has an archive of its schema, which is
# in its signed checksums.txt (scripts/release/schema-archive.py). The last one's
# says which migrations shipped, none of which may change, and has the database
# that release made with them, which IMAGE's cyfrd opens, brings to its own schema
# and finds whole. `cyfr update` goes from no release to one of another schema,
# and the rest of the update proof is between two that share one: this is what
# holds a change of the schema to the homes there are.
#
# Once that holds, RECORD is given the line that says which release it was
# (scripts/ci/last-schema.sh). A release compares it with the last one there is
# when it signs (scripts/ci/proved-against.sh).
#
# It needs gh, signed in, Go and Docker. Exit 0 it does, or no release is
# published yet, which it says; 1 it does not, or it could not be told; 64 usage.
set -euo pipefail

{ [ "$#" -eq 1 ] || [ "$#" -eq 2 ]; } && [ -n "$1" ] || { echo "usage: $0 IMAGE [RECORD]" >&2; exit 64; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-archived-schema.XXXXXX")
trap 'rm -rf "$work"' EXIT
last=$("$root/scripts/ci/last-schema.sh" "$work/schema.tar.gz") || exit 1
if [ "$last" = none ]; then
  echo 'no release is published, so there is no home of one to open'
else
  python3 -I "$root/scripts/release/schema-archive.py" read "$root" "${last% *}" "$work/schema.tar.gz" "$1"
fi
[ -z "${2:-}" ] || printf '%s\n' "$last" >"$2"
