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
#   seed      each version of a seed entry has the bytes it had in every
#             published release that shipped it (scripts/ci/published-releases.sh,
#             scripts/ci/seed-guard.sh), and not in the last one alone: a home
#             keeps what it was given, so a version that was taken out for a
#             release comes back as it was or not at all
#   new       no published release is of this commit: a run of a release that is
#             out, begun again from the start, would build and prove another. What
#             its images are called is given again by names.yml
#
# The answer is of now: a run may go again, and a release may be published. It
# reads origin through git, and the runs and the releases through gh. COMMIT is
# what is checked out, with the whole history and its tags.
#
# Exit status: 0 it may, 1 it may not or it could not be told, 64 usage.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 COMMIT" >&2; exit 64; }
refuse() { echo "::error::$*" >&2; exit 1; }
commit=$(git rev-parse --verify --quiet --end-of-options "$1^{commit}") || { echo "$0: $1 is not a commit" >&2; exit 64; }
[ "$(git rev-parse HEAD)" = "$commit" ] || refuse "$commit is not what is checked out, whose seed is compared"
[ "$(git rev-parse --is-shallow-repository)" = false ] || refuse "this checkout has not the whole history, where the releases before are"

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

published=$("$(dirname "$0")/published-releases.sh") || refuse "the published releases could not be read, and each has shipped a seed"
for version in $published; do
  its=$(git rev-parse --verify --quiet "refs/tags/$version^{commit}") || refuse "release $version is published, and its tag is not in this checkout (git fetch --tags)"
  [ "$its" != "$commit" ] || refuse "release $version is of this commit and is published, and is not made again. What its images are called, and :latest, is given again by: gh workflow run names.yml -f version=$version"
  "$(dirname "$0")/seed-guard.sh" "$its" || refuse "a version of the seed that $version shipped is changed (above): ship a new one"
done

echo "$commit is on main, and proved by ${run##* }; published releases its seed is held to: $(wc -w <<<"$published")"
