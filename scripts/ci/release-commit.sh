#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Whether a release may be made of a commit: scripts/ci/release-commit.sh COMMIT
#
#   on main   origin's main holds it
#   proved    the run of full.yml that its push to main started completed
#             green, in its last attempt. No other run of it proves anything
#             here: a pull request's is of its merge with main, and one that is
#             started by hand may be before the merge, and leaves out what only
#             a merge has
#   seed      no version of a seed entry that the release before it shipped is
#             changed (scripts/ci/seed-guard.sh). That release is the nearest
#             of those that are published (scripts/ci/published-releases.sh)
#             whose commit this one comes after; the first has none
#
# It reads origin through git, and the runs and the releases through gh, and
# needs the whole history with its tags.
#
# Exit status: 0 it may, 1 it may not or it could not be told, 64 usage.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 COMMIT" >&2; exit 64; }
refuse() { echo "::error::$*" >&2; exit 1; }
commit=$(git rev-parse --verify --quiet --end-of-options "$1^{commit}") || { echo "$0: $1 is not a commit" >&2; exit 64; }
[ "$(git rev-parse --is-shallow-repository)" = false ] || refuse "this checkout has not the whole history, where the release before is found"

git fetch --quiet origin refs/heads/main || refuse "origin's main could not be read"
git merge-base --is-ancestor "$commit" FETCH_HEAD || refuse "$commit is not on main, and a release is of a commit of main's"

run=$(gh api "repos/{owner}/{repo}/actions/workflows/full.yml/runs?event=push&branch=main&head_sha=$commit&per_page=100" \
  -q '[.workflow_runs[] | select(.event == "push" and .head_branch == "main")] | max_by(.run_number)
      | if . == null then "none" else "\(.status) \(.conclusion // "-") \(.html_url)" end') ||
  refuse "the runs of full.yml could not be read"
case "$run" in
  'completed success '*) ;;
  none) refuse "no push of $commit to main has a run of full.yml, so nothing proves it" ;;
  *) refuse "the run of full.yml that $commit's push to main started is $run, not completed success" ;;
esac

published=$("$(dirname "$0")/published-releases.sh") || refuse "the published releases could not be read, and one of them is the release before"
before='' least=''
for version in $published; do
  its=$(git rev-parse --verify --quiet "refs/tags/$version^{commit}") || refuse "release $version is published, and its tag is not in this checkout (git fetch --tags)"
  [ "$its" != "$commit" ] && git merge-base --is-ancestor "$its" "$commit" || continue
  behind=$(git rev-list --count "$its..$commit")
  if [ -z "$least" ] || [ "$behind" -lt "$least" ]; then before=$version least=$behind; fi
done
[ -z "$before" ] || "$(dirname "$0")/seed-guard.sh" "$before" || refuse "a version of the seed that $before shipped is changed (above): ship a new one"

echo "$commit is on main, and proved by ${run##* }${before:+; no version of the seed that $before shipped is changed}"
