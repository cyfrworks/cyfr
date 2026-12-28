#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Which files of V2 make the scans of its images block a pull request
# (scripts/ci/world-checks.sh), in a repository of its own: each lockfile and
# module list an image or a program is built from, and none of what is beside
# them. What else decides it is held by tests/ci-guards-test.sh.
#
# Exits 0 when each was judged as it is to be, 1 naming those that were not.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-v2-world-test.XXXXXX")
trap 'rm -rf "$S"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
cd "$S"
git init -q -b main .
commit() { git add -A && git -c user.name=test -c user.email=test@invalid commit -q -m "$1"; }
echo base >base && commit base

failed=0
# judged WANT PATH: a pull request that changes PATH alone is WANT, where one
# whose checks block says nothing.
judged() {
  local want=$1 path=$2 got
  mkdir -p "$(dirname "$path")" && echo change >"$path" && commit "$path"
  [ -f "$root/$path" ] || [ "$want" != blocks ] || { echo "FAIL: this tree has no $path"; failed=1; }
  : >said
  GITHUB_EVENT_NAME=pull_request GITHUB_OUTPUT=$S/said "$root/scripts/ci/world-checks.sh"
  got=$(cat said)
  [ "${got:-blocks}" = "$want" ] || { echo "FAIL: $path: ${got:-blocks}, not $want"; failed=1; }
}
for path in Cargo.lock apps/prism/Cargo.lock apps/locus/runner/Cargo.lock apps/locus/keeper/go.mod \
  seed/entries/local/r/http/2.0.4/src/Cargo.lock apps/codex/go.mod enterprise/go.mod enterprise/go.sum \
  scripts/v2/release/enterprise.Dockerfile web/prism/package-lock.json Dockerfile.cyfrd deploy/v2/docker-compose.yml; do
  judged blocks "$path"
done
for path in Cargo.toml crates/x/Cargo.lock enterprise/go.sum.bak scripts/v2/release/enterprise.sh; do
  judged informational=true "$path"
done
[ "$failed" = 0 ] || exit 1
echo 'each was judged as it is to be'
