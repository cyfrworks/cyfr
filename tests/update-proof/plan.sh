#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What the update proof (run.sh) will update from, told before it runs, so
# that the old side's images are built meanwhile:
#
#   tests/update-proof/plan.sh
#
# It prints two lines, as GITHUB_OUTPUT takes them, and why on stderr:
#   old=COMMIT             the commit the old side is, which its images are
#                          tagged with for run.sh
#   same_locus=true|false  whether its Locus is made of the same as this
#                          tree's, so that one image is both sides'
#
# It needs what choose.sh does, gh, and scripts/image.sh's git, python3 and
# Docker. Exits 0, or 1 where the old side could not be chosen or read.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
# shellcheck source=tests/update-proof/choose.sh
. "$HERE/choose.sh"

[ "$#" -eq 0 ] || { echo "usage: $0" >&2; exit 64; }
work="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-update-plan.XXXXXX")"
trap 'git -C "$ROOT" worktree remove --force "$work/tree" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

published="$("$ROOT/scripts/ci/published-releases.sh")"
# shellcheck disable=SC2086 # one word each
choice="$(old_side "$ROOT" HEAD $published)"
sed -n 2p <<<"$choice" >&2
read -r kind ref <<<"$(head -n 1 <<<"$choice")"
[ "$kind" = base ] || ref="refs/tags/$ref"
old="$(git -C "$ROOT" rev-parse -q --verify "$ref^{commit}")"
git -C "$ROOT" worktree add -q --detach "$work/tree" "$old"
its="$(locus_name "$work/tree")"
this="$(locus_name "$ROOT")"
same_locus=false
[ "$its" != "$this" ] || same_locus=true
printf '%s\n' "old=$old" "same_locus=$same_locus"
