#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Tags the commit that is checked out as a release, whose tag starts
# .github/workflows/release.yml:
#   scripts/release.sh VERSION --notes FILE [--push]
#
# It checks and tags, and changes nothing else. The commit is one of main's,
# which full.yml has passed, and declares VERSION: a version is written by
# scripts/release/bump.sh and reaches main by a pull request, as any other
# change does. FILE holds the release's written note, at most 64 KiB: what the
# release changes for a running CYFR, and what a person must do before they
# update. The tag carries it. With --push the tag is pushed to origin, and
# without it the command that does is printed.
#
# Exit 0 tagged, 1 a check did not hold and nothing was made, or the push
# failed; 64 on usage.
set -euo pipefail

usage() { echo "usage: $0 VERSION --notes FILE [--push]" >&2; exit 64; }
VERSION='' NOTES='' PUSH=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    --push) PUSH=yes; shift ;;
    --notes) [ "$#" -ge 2 ] || usage; NOTES=$2; shift 2 ;;
    -*) usage ;;
    *) [ -z "$VERSION" ] || usage; VERSION=$1; shift ;;
  esac
done
[ -n "$VERSION" ] && [ -n "$NOTES" ] || usage

# The release's written note goes into the annotated tag's message beneath
# its subject, which the tag's workflow publishes as the release's notes
# (scripts/ci/release-note.sh). It is read and held to NOTE_LIMIT bytes now,
# before anything is made, and reaches git by a file, never as an argument.
NOTE_LIMIT=65536
if ! NOTE="$(cat -- "$NOTES" 2>/dev/null)" || ! grep -q '[^[:space:]]' <<<"$NOTE"; then
  echo "Error: the notes file '$NOTES' cannot be read or holds no note; it is the release's written note, published with the release"
  exit 1
fi
if [ "$(wc -c <"$NOTES")" -gt "$NOTE_LIMIT" ]; then
  echo "Error: the notes file '$NOTES' holds $(wc -c <"$NOTES") bytes, more than a release note's $NOTE_LIMIT; nothing was made"
  exit 1
fi
TAG_MESSAGE="$(mktemp)"
trap 'rm -f "$TAG_MESSAGE"' EXIT
printf 'Release %s\n\n%s\n' "$VERSION" "$NOTE" >"$TAG_MESSAGE"

cd "$(dirname "$0")/.."

# What is read below is the commit's only where nothing git tracks differs
# from it.
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "Error: the checkout is not as HEAD has it, and a release is of a commit:"
  git status --short --untracked-files=no
  exit 1
fi
HEAD_SHA="$(git rev-parse HEAD)"

# The version is a release's by the one rule version.sh holds, and VERSION is
# exactly it.
DECLARED="$(scripts/release/version.sh)" || exit 1
if [ "$DECLARED" != "$VERSION" ]; then
  echo "Error: HEAD $HEAD_SHA declares $DECLARED, not $VERSION."
  echo "Write it with scripts/release/bump.sh, propose that by a pull request, and release the commit that merged it."
  exit 1
fi
if git rev-parse --verify --quiet "refs/tags/$VERSION" >/dev/null; then
  echo "Error: tag $VERSION already exists"
  exit 1
fi

# What the tag's own workflow asks of the commit before it makes anything: that
# it has the desktop app for one system at the least, and a key of its own for
# the app's updates, and that it is on main and proved.
if ! FOR_RELEASE=true python3 -I scripts/release/app.py systems >/dev/null; then
  echo "Error: HEAD has no desktop app to release (above), and the tag's own run would make nothing."
  exit 1
fi
if ! command -v gh >/dev/null 2>&1; then
  echo "Error: gh is not installed, and the proof that HEAD is green is its run on GitHub, read through gh."
  echo "Install gh and sign in."
  exit 1
fi
scripts/ci/release-commit.sh "$HEAD_SHA" || exit 1

# A release tag never points at a tree that is not proved green, by any
# workflow and not only by full.yml: the latest run of every check GitHub ran
# for HEAD has completed and none failed, read through `gh`. A check is a
# workflow file, its event and a job's name, so a workflow run again on HEAD
# (a night stopped and run again) or a run's later attempt is a later verdict
# of the same check: of each check the verdict that completed last counts, and
# a check with a run not yet completed has no verdict and refuses. The event
# is in the key because one file can hold checks told apart by it:
# host-nightly.yml's watchdog, by schedule, lands on main's head after a night
# that reported red there by workflow_dispatch. A check run that no workflow
# run of HEAD made (another app's) is a check of its own. Another workflow whose
# path filter kept it from running for HEAD is not among them; it runs at the
# tag, if it gates one.
echo "Reading HEAD's check runs on GitHub ($HEAD_SHA)..."
if ! RUNS="$(gh api "repos/{owner}/{repo}/commits/$HEAD_SHA/check-runs?per_page=100" --paginate \
    -q '.check_runs[] | "\(.id) \(.check_suite.id) \(.completed_at // "-") \(.status) \(.conclusion // "-") \(.name)"' 2>&1)"; then
  echo "Error: HEAD's check runs could not be read: $RUNS"
  echo "Sign gh in."
  exit 1
fi
if [ -z "$RUNS" ]; then
  echo "Error: GitHub holds no check run for HEAD $HEAD_SHA: it is unchecked."
  echo "Let its run finish."
  exit 1
fi
# Each check run's check: its suite's workflow run, by file and event, and
# its own name. Printed: every run of a check not yet completed, or else
# the one completed last (by completed_at, then id), as "status conclusion
# name".
if ! SUITES="$(gh api "repos/{owner}/{repo}/actions/runs?head_sha=$HEAD_SHA&per_page=100" --paginate \
    -q '.workflow_runs[] | "\(.check_suite_id) \(.event) \(.path)"' 2>&1)"; then
  echo "Error: HEAD's workflow runs could not be read: $SUITES"
  echo "Sign gh in."
  exit 1
fi
VERDICTS="$(awk -v suites="$SUITES" '
  BEGIN {
    n = split(suites, s, "\n")
    for (i = 1; i <= n; i++) { w = s[i]; id = w; sub(/ .*/, "", id); sub(/^[^ ]+ /, "", w); workflow[id] = w }
  }
  NF >= 6 {
    name = $0; for (i = 0; i < 5; i++) sub(/^[^ ]+ /, "", name)
    check = ($2 in workflow) ? workflow[$2] " " name : "run " $1
    line = $4 " " $5 " " name
    if ($4 != "completed") { running[check] = running[check] line "\n"; next }
    if (!(check in last) || $3 > at[check] || ($3 == at[check] && $1 + 0 > id_of[check])) {
      at[check] = $3; id_of[check] = $1 + 0; last[check] = line
    }
  }
  END {
    for (c in running) printf "%s", running[c]
    for (c in last) if (!(c in running)) print last[c]
  }' <<< "$RUNS")"
NOT_GREEN="$(grep -v -E '^completed (success|skipped|neutral) ' <<< "$VERDICTS" || true)"
if [ -n "$NOT_GREEN" ]; then
  echo "Error: HEAD $HEAD_SHA is not proved green on GitHub; a release tag never points at a red, running or unchecked commit:"
  sed 's/^/  /' <<< "$NOT_GREEN"
  echo "Wait for green, run again what was cancelled (gh run rerun), or fix what is red."
  exit 1
fi
echo "HEAD's tree is proved green on GitHub: $(wc -l <<< "$VERDICTS") checks completed, and the last verdict of each is green."

# An advisory against a crate the release is built of is published whenever
# it is, and not when the tree changes, so what HEAD's run said of them can be
# stale by the time the tag is cut: one published in between fails the tag's
# own run (security.yml), which then publishes nothing, and the tag names a
# version that never shipped. The same two checks run here again, right
# before the tag.
echo "Reading the advisories published against the release's crates since HEAD's run..."
if ! cargo deny --locked check advisories ||
  ! cargo deny --manifest-path apps/prism/Cargo.toml --locked check advisories; then
  echo "Error: the advisories could not be read, or name a crate the release is built of (above); the tag's own run would fail the same way and publish nothing."
  echo "Where cargo has no deny, install the one security.yml names. Else update the crate, prove the change by its pull request, and cut the release from that."
  exit 1
fi

# By its hash: what is tagged is the commit that was proved, wherever the
# checkout's HEAD is by now.
git tag -a --cleanup=verbatim "$VERSION" "$HEAD_SHA" -F "$TAG_MESSAGE"
echo "$VERSION is tagged at $HEAD_SHA."

# This tag and no other: with push.followTags git takes along each annotated one
# that is here, on a commit before it, and was never pushed, and every tag that
# arrives starts a release.
PUBLISH=(git push --no-follow-tags origin "refs/tags/$VERSION:refs/tags/$VERSION")
if [ -z "$PUSH" ]; then
  echo "To publish it: ${PUBLISH[*]}"
elif "${PUBLISH[@]}"; then
  echo "Pushed: release.yml makes the release."
else
  echo "Error: the push failed (above), so the tag $VERSION is here alone; once its cause is fixed, push it with:"
  echo "  ${PUBLISH[*]}"
  exit 1
fi
