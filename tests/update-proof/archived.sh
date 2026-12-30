#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Whether a home of the last published release opens on this tree:
#   tests/update-proof/archived.sh IMAGE
#
# IMAGE is this tree's home. Each release has an archive of its schema, which is
# in its checksums.txt (scripts/release/schema-archive.py). The last one's says
# which migrations shipped, none of which may change, and has the database that
# release made with them, which IMAGE's cyfrd opens, brings to its own schema and
# finds whole. `cyfr update` goes from no release to one of another schema, and
# the rest of the update proof is between two that share one: this is what holds
# a change of the schema to the homes there are.
#
# It needs gh, signed in, and Docker. Exit 0 it does, or no release is published
# yet, which it says; 1 it does not, or it could not be told; 64 usage.
set -euo pipefail

[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: $0 IMAGE" >&2; exit 64; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
fail() { echo "::error::$*" >&2; exit 1; }

published=$("$root/scripts/ci/published-releases.sh") || fail 'the published releases could not be read'
read -r last <<<"$published" || true
if [ -z "$last" ]; then
  echo 'no release is published, so there is no home of one to open'
  exit 0
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-archived-schema.XXXXXX")
trap 'rm -rf "$work"' EXIT
for asset in checksums.txt cyfr-schema.tar.gz; do
  "$root/scripts/ci/retry.sh" gh release download "$last" --repo cyfrworks/cyfr --pattern "$asset" --dir "$work" --clobber ||
    fail "release $last has no $asset to be had"
done
(cd "$work" && grep -x '[0-9a-f]\{64\}  cyfr-schema\.tar\.gz' checksums.txt | sha256sum --check --status --strict) ||
  fail "the archive of $last's schema is not the one its checksums.txt names"
python3 -I "$root/scripts/release/schema-archive.py" read "$root" "$work/cyfr-schema.tar.gz" "$1"
