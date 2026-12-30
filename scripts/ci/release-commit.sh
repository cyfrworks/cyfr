#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Whether a release may be made of a commit: scripts/ci/release-commit.sh COMMIT
#
#   on main   origin's main holds it
#   proved    full.yml's latest run of that very commit completed green. A pull
#             request's run is of its merge with main and not of its commit, so
#             it proves nothing here
#   seed      no version of a seed entry that the release before it shipped is
#             changed (scripts/ci/seed-guard.sh). The first release has none
#
# It reads origin through git and the runs through gh, and needs the whole
# history, where the release before is found.
#
# Exit status: 0 it may, 1 it may not or it could not be told, 64 usage.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 COMMIT" >&2; exit 64; }
refuse() { echo "::error::$*" >&2; exit 1; }
commit=$(git rev-parse --verify --quiet --end-of-options "$1^{commit}") || { echo "$0: $1 is not a commit" >&2; exit 64; }
[ "$(git rev-parse --is-shallow-repository)" = false ] || refuse "this checkout has not the whole history, where the release before is found"

git fetch --quiet origin refs/heads/main || refuse "origin's main could not be read"
git merge-base --is-ancestor "$commit" FETCH_HEAD || refuse "$commit is not on main, and a release is of a commit of main's"

run=$(gh api "repos/{owner}/{repo}/actions/workflows/full.yml/runs?head_sha=$commit&per_page=100" \
  -q '[.workflow_runs[] | select(.event != "pull_request")] | max_by(.run_number)
      | if . == null then "none" else "\(.status) \(.conclusion // "-") \(.html_url)" end') ||
  refuse "the runs of full.yml could not be read"
case "$run" in
  'completed success '*) ;;
  none) refuse "full.yml has no run of $commit, so nothing proves it" ;;
  *) refuse "full.yml's latest run of $commit is $run, not completed success" ;;
esac

before=$(git describe --tags --abbrev=0 "$commit^" 2>/dev/null) || before=
[ -z "$before" ] || "$(dirname "$0")/seed-guard.sh" "$before" || refuse "a version of the seed that $before shipped is changed (above): ship a new one"

echo "$commit is on main, and proved by ${run##* }${before:+; no version of the seed that $before shipped is changed}"
