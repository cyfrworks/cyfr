#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Whether the release published last is still the one that the suites of the
# release VERSION were proved against:
#   scripts/ci/proved-against.sh VERSION RECORD
#
# RECORD is what the update proof wrote down of it (tests/update-proof/archived.sh).
# When only the failed jobs of a release's run are run again, GitHub keeps the
# suites that passed, and another release may have been published since: this one
# would then follow a schema that nothing opened with it. The suites are run
# again for that.
#
# It needs what last-schema.sh beside it needs. Exit 0 it is, 1 it is not or it
# could not be told, 64 usage.
set -euo pipefail

[ "$#" -eq 2 ] && [ -n "$1" ] && [ -s "$2" ] || { echo "usage: $0 VERSION RECORD" >&2; exit 64; }
work=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-proved-against.XXXXXX")
trap 'rm -rf "$work"' EXIT
proved=$(cat "$2")
last=$("$(dirname "$0")/last-schema.sh" "$work/schema.tar.gz") || exit 1
if [ "$last" = "$proved" ]; then
  echo "the last published release is what it was when the suites of $1 ran: $last"
  exit 0
fi
if [ "${last% *}" = "$1" ]; then
  echo "::error::$1 is published already, by a try before this one" >&2
  exit 1
fi
echo "::error::the last published release was $proved when the suites of $1 ran, and is $last now: run every job of this run again (gh run rerun), and not the failed ones alone" >&2
exit 1
