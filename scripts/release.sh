#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
set -euo pipefail

VERSION=""
PUSH=""
COMMIT_MSG=""
NOTES=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --push) PUSH="--push"; shift ;;
    --message) COMMIT_MSG="$2"; shift 2 ;;
    --notes) NOTES="$2"; shift 2 ;;
    -*) echo "Unknown flag: $1"; exit 1 ;;
    *) VERSION="$1"; shift ;;
  esac
done

if [ -z "$VERSION" ] || [ -z "$NOTES" ]; then
  echo "Usage: $0 <version> --notes <file> [--push] [--message <msg>]"
  echo "Example: $0 0.9.0 --notes notes.md --push"
  echo "         $0 0.9.0-rc.1 --notes notes.md --push"
  echo "The notes file holds the release's written note, at most 64 KiB: what the release changes for a running CYFR, and what a person must do before they update."
  exit 1
fi

# The one rule for a release version, which the release workflow's version
# job holds the tag to (contracts/vectors/release_manifest.json's versions),
# matched byte by byte in a subshell of its own: under another locale
# [A-Za-z] can admit letters outside ASCII, and the rest of this script runs
# under the caller's locale.
RELEASE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?$'
if ! (LC_ALL=C; [[ "$VERSION" =~ $RELEASE ]]); then
  echo "Error: '$VERSION' is not a release version (MAJOR.MINOR.PATCH, or with a pre-release such as 0.9.0-rc.1)"
  exit 1
fi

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

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

# Pre-flight checks
if git rev-parse "$VERSION" >/dev/null 2>&1; then
  echo "Error: tag $VERSION already exists"
  exit 1
fi

# Shipped seed versions are immutable: the overlay serves unmaterialized
# units straight from seed/, so changed bytes under a version directory an
# earlier release shipped silently repatch every athanor. New bytes mean a
# NEW version directory. Retiring a WHOLE version directory is allowed.
# scripts/ci/seed-guard.sh is the one check, run here against the last tag
# as the CI seed-guards job runs it against each change's base; it names
# every offending path on stderr.
LAST_TAG="$(git describe --tags --abbrev=0 2>/dev/null || true)"
if [ -n "$LAST_TAG" ] && ! scripts/ci/seed-guard.sh "$LAST_TAG"; then
  echo "Error: files changed inside seed/entries version directories shipped by $LAST_TAG (named above)."
  echo "Ship a new version directory instead."
  exit 1
fi

# A release is cut from main's head, as origin holds it now: the tag names
# that commit or the bump on it, and --push moves main to the bump. The
# checkout's branch, or none (a detached HEAD), plays no part, and a HEAD
# behind main, ahead of it or beside it is refused before anything is made.
# The push below is a fast-forward of main or nothing, so a main that moves
# after the second reading, right before the commit, is refused there.
main_is_head() {
  local main
  if ! main="$(git ls-remote --exit-code origin refs/heads/main)"; then
    echo "Error: origin's main could not be read (above), and a release is cut from main's head."
    return 1
  fi
  main="${main%%[[:space:]]*}"
  if [ "$main" != "$(git rev-parse HEAD)" ]; then
    echo "Error: HEAD $(git rev-parse HEAD) is not main's head on origin, $main; a release is cut from main's head."
    echo "Check out origin's main (git fetch origin main && git checkout --detach FETCH_HEAD) and run this again."
    return 1
  fi
}
main_is_head || exit 1

if [ -n "$(git status --porcelain)" ]; then
  echo "Warning: working tree has uncommitted changes:"
  git status --short
  echo ""
  printf "Continue anyway? [y/N] "
  if [ -t 0 ]; then
    read -r REPLY
    if [[ ! "$REPLY" =~ ^[Yy]$ ]]; then
      echo "Aborted."
      exit 1
    fi
  else
    echo "Non-interactive mode — aborting. Commit or stash changes first."
    exit 1
  fi
fi

# What says which release this is: the version the root Cargo.toml gives every
# crate of the workspace, and each lockfile that records it, the workspace's
# own and the three of the workspaces beside it that build one of its crates.
# A lockfile left behind fails every --locked build of the release.
LOCKFILES=(Cargo.lock apps/prism/Cargo.lock crates/prima/fuzz/Cargo.lock crates/teller/fuzz/Cargo.lock)
VERSION_FILES=(Cargo.toml "${LOCKFILES[@]}")

# The version files are HEAD's: the tag names a commit, so a version edited
# and not committed, which the prompt above lets through, would be tagged
# on a commit that declares another. A bump starts from HEAD's versions
# too.
if [ -n "$(git status --porcelain -- "${VERSION_FILES[@]}")" ]; then
  echo "Error: the files that declare the version differ from HEAD:"
  git status --short -- "${VERSION_FILES[@]}"
  echo "Commit or undo those changes first, so the tag names a commit that declares the version it names."
  exit 1
fi

# A release tag never points at a tree that is not proved green. The tag
# names HEAD, or HEAD plus the bump below, whose only change is version
# lines; the proof is of HEAD's tree, and the tag's own workflow runs every
# gating workflow on the tagged commit before it publishes anything
# (release.yml), so a bump that broke a check would publish nothing. The
# proof is HEAD's run on GitHub: the latest run of every check GitHub ran for
# HEAD has completed and none failed, and among them full.yml's latest run on
# HEAD, which is every suite on both architectures, completed green, read
# through `gh`, which refuses a HEAD that is not pushed, still running or
# unchecked. A check is a workflow file, its event and a job's name, so a
# workflow run again on HEAD (a night stopped and run again) or a run's
# later attempt is a later verdict of the same check: of each check the
# verdict that completed last counts, and a check with a run not yet
# completed has no verdict and refuses. The event is in the key because
# one file can hold checks told apart by it: host-nightly.yml's watchdog,
# by schedule, lands on main's head after a night that reported red there
# by workflow_dispatch. A check run that no workflow run of HEAD made
# (another app's) is a check of its own. Another workflow whose path
# filter kept it from running for HEAD is not among them; it runs at the
# tag, if it gates one.
HEAD_SHA="$(git rev-parse HEAD)"
echo "Reading HEAD's check runs on GitHub ($HEAD_SHA)..."
if ! command -v gh >/dev/null 2>&1; then
  echo "Error: gh is not installed, and the proof that HEAD is green is its run on GitHub, read through gh."
  echo "Install gh and sign in."
  exit 1
fi
if ! RUNS="$(gh api "repos/{owner}/{repo}/commits/$HEAD_SHA/check-runs?per_page=100" --paginate \
    -q '.check_runs[] | "\(.id) \(.check_suite.id) \(.completed_at // "-") \(.status) \(.conclusion // "-") \(.name)"' 2>&1)"; then
  echo "Error: HEAD's check runs could not be read: $RUNS"
  echo "Push HEAD and let its run finish, or sign gh in."
  exit 1
fi
if [ -z "$RUNS" ]; then
  echo "Error: GitHub holds no check run for HEAD $HEAD_SHA: it is unchecked."
  echo "Push HEAD and let its run finish."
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
  echo "Wait for green, or fix what is red."
  exit 1
fi
# The suites are full.yml's: its latest run on HEAD, of any event, is the
# one that must be green.
if ! FULL_RUN="$(gh api "repos/{owner}/{repo}/actions/runs?head_sha=$HEAD_SHA&per_page=100" \
    -q '[.workflow_runs[] | select(.path == ".github/workflows/full.yml")] | sort_by(.created_at) | last
        | if . == null then "none" else "\(.status) \(.conclusion // "-")" end' 2>&1)"; then
  echo "Error: HEAD's workflow runs could not be read: $FULL_RUN"
  echo "Sign gh in."
  exit 1
fi
if [ "$FULL_RUN" != "completed success" ]; then
  if [ "$FULL_RUN" = none ]; then
    echo "Error: full.yml has no run on HEAD $HEAD_SHA: HEAD's suites are unproved."
  else
    echo "Error: full.yml's latest run on HEAD $HEAD_SHA is $FULL_RUN, not completed success."
  fi
  echo "Wait for green, or fix what is red."
  exit 1
fi
echo "HEAD's tree is proved green on GitHub: $(wc -l <<< "$VERDICTS") checks completed, the last verdict of each green, full.yml's run among them."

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

# Whether commit $2 is commit $1 with nothing changed but version lines:
# every file it changes is a version file, modified in place with its mode
# kept, every line it removes is a `version = "..."` line and every line it
# adds is the one that says VERSION.
version_only() {
  local raw names lines
  raw=$(git diff-tree -r --no-renames "$1" "$2") || return 1
  [ -z "$(awk '!(substr($1, 2) == $2 && $5 == "M")' <<< "$raw")" ] || return 1
  names=$(git diff --no-ext-diff --name-only "$1" "$2") || return 1
  [ -n "$names" ] || return 1
  [ -z "$(grep -vxF -f <(printf '%s\n' "${VERSION_FILES[@]}") <<< "$names")" ] || return 1
  lines=$(git diff --no-ext-diff --no-color -U0 "$1" "$2" | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) ') || return 1
  ! grep -vxF "+version = \"$VERSION\"" <<< "$lines" | grep -qvE '^-version = "[^"]*"$'
}

# Whether every version file declares VERSION and no other version, in commit
# $1 when one is given, else in the working tree: the root Cargo.toml for its
# workspace, and each lockfile for every crate of that workspace it records,
# one at least. A lockfile's crate of ours has no source, and the workspace's
# own lockfile has them all. What does not is named on stderr.
all_declare() {
  python3 -I - "$VERSION" "${1:-}" "${VERSION_FILES[@]}" <<'PY'
import subprocess, sys, tomllib

version, commit, *paths = sys.argv[1:]


def read(path):
    if commit:
        return tomllib.loads(subprocess.run(["git", "show", f"{commit}:{path}"], check=True, capture_output=True).stdout.decode())
    with open(path, "rb") as file:
        return tomllib.load(file)


def sourceless(lock):
    return [(crate["name"], crate["version"]) for crate in lock["package"] if "source" not in crate]


declared = read(paths[0]).get("workspace", {}).get("package", {}).get("version")
others = [] if declared == version else [f"{paths[0]} declares {declared}"]
ours = {name for name, _ in sourceless(read(paths[1]))}
for path in paths[1:]:
    recorded = [(name, its) for name, its in sourceless(read(path)) if name in ours]
    others += [f"{path} records {name} {its}" for name, its in recorded if its != version]
    others += [] if recorded else [f"{path} records no crate of the workspace"]
print("\n".join(others), end="\n" if others else "", file=sys.stderr)
sys.exit(1 if others else 0)
PY
}

# The tag and the bump go on the proved commit alone: a HEAD that another
# agent sharing this checkout moved during the proof is refused before
# anything is made, whatever the move changed.
if [ "$(git rev-parse HEAD)" != "$HEAD_SHA" ]; then
  echo "Error: HEAD moved from the proved $HEAD_SHA to $(git rev-parse HEAD) during the proof; nothing was committed or tagged."
  exit 1
fi
if ! main_is_head; then
  echo "Main moved during the proof; nothing was committed or tagged."
  exit 1
fi

if all_declare "$HEAD_SHA" 2>/dev/null; then
  # The proved commit already declares it everywhere: the tag names it and
  # no commit is made.
  echo "Cargo.toml and its ${#LOCKFILES[@]} lockfiles declare $VERSION already."
  git tag -a --cleanup=verbatim "$VERSION" "$HEAD_SHA" -F "$TAG_MESSAGE"
  TAGGED="$HEAD_SHA"
  echo ""
  echo "Done! Version $VERSION tagged at $(git rev-parse --short "$HEAD_SHA")."
else
  echo "Bumping version to $VERSION..."

  # The one line of the workspace's version. Each lockfile is then Cargo's to
  # write, of the crates of its own checkout alone: no other crate moves.
  python3 -I - "$VERSION" <<'PY'
import re, sys

with open("Cargo.toml") as file:
    text = file.read()
text, found = re.subn(r'(?m)(^\[workspace\.package\]\n(?:(?!\[).*\n)*?version = ")[^"\n]*(")', lambda it: it[1] + sys.argv[1] + it[2], text)
if found != 1:
    sys.exit(f"Cargo.toml gives the workspace its version in {found} lines, not one")
with open("Cargo.toml", "w") as file:
    file.write(text)
PY
  for lockfile in "${LOCKFILES[@]}"; do
    cargo update --quiet --workspace --manifest-path "$(dirname "$lockfile")/Cargo.toml"
  done
  if ! all_declare; then
    echo "Error: not every version file declares $VERSION alone (above). Check them, and undo what was written: git checkout -- ${VERSION_FILES[*]}"
    exit 1
  fi
  echo "Cargo.toml and its ${#LOCKFILES[@]} lockfiles declare $VERSION."

  # Get commit message
  if [ -z "$COMMIT_MSG" ]; then
    if [ -t 0 ]; then
      echo ""
      printf "Commit message: "
      read -r COMMIT_MSG
    fi
    if [ -z "$COMMIT_MSG" ]; then
      COMMIT_MSG="$VERSION"
    fi
  fi

  # The bump commit holds the version lines and nothing else, so the
  # tagged tree is the proved one plus them: the commit takes the version
  # files from the working tree and disregards whatever else is staged
  # (`git commit --only -- <paths>`), where `git add -A` or a plain
  # `git commit` would have swept other changes, unstaged or staged, into
  # the release. The commit is then held, before the tag, to the proved
  # commit as its parent, to version lines of those files alone (a file
  # already at VERSION is not among them) and to every one declaring
  # VERSION as committed, so a hook cannot change what is tagged; the tag
  # names it.
  git commit --only -m "$COMMIT_MSG" -- "${VERSION_FILES[@]}"
  BUMP="$(git rev-parse HEAD)"
  if [ "$(git rev-parse "$BUMP^")" != "$HEAD_SHA" ] || ! version_only "$HEAD_SHA" "$BUMP" || ! all_declare "$BUMP"; then
    echo "Error: the bump commit $BUMP is not the proved $HEAD_SHA plus version lines declaring $VERSION:"
    git diff --no-ext-diff --stat "$HEAD_SHA" "$BUMP" | sed 's/^/  /'
    if [ "$(git rev-parse "$BUMP^")" = "$HEAD_SHA" ]; then
      git reset --soft HEAD~1
      echo "The commit was undone, its changes left staged; nothing was tagged."
    else
      echo "The commit was left as it is; nothing was tagged."
    fi
    exit 1
  fi
  git tag -a --cleanup=verbatim "$VERSION" "$BUMP" -F "$TAG_MESSAGE"
  TAGGED="$BUMP"

  echo ""
  echo "Done! Version $VERSION committed and tagged at $(git rev-parse --short "$BUMP"): the proved tree $(git rev-parse --short "$HEAD_SHA") plus the version lines; the tag's workflow checks it again before it publishes."
fi

# Main and the tag by full refs, in one atomic push: both land or neither
# does, from a branch or a detached HEAD alike, and main only fast-forwards.
PUBLISH=(git push --atomic origin "$TAGGED:refs/heads/main" "refs/tags/$VERSION:refs/tags/$VERSION")
if [ "$PUSH" = "--push" ]; then
  echo "Pushing main and the tag $VERSION to origin..."
  if ! "${PUBLISH[@]}"; then
    echo "Error: the push failed (above), so neither main nor the tag $VERSION was pushed; once its cause is fixed, push both with:"
    echo "  ${PUBLISH[*]}"
    exit 1
  fi
  echo "Pushed!"
else
  echo ""
  echo "To publish:"
  echo "  ${PUBLISH[*]}"
fi
