#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What makes the scans of the images block (scripts/ci/world-checks.sh), in a
# repository of its own: on a pull request each lockfile and module list an
# image or a program is built from, each file that says what a scan passes
# over, and none of what is beside them; and every other event, and a history
# that cannot be read, whatever changed.
#
# Exits 0 when each was judged as it is to be, 1 naming those that were not.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-world-test.XXXXXX")
trap 'rm -rf "$S"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
cd "$S"
git init -q -b main .
commit() { git add -A && git -c user.name=test -c user.email=test@invalid commit -q -m "$1"; }
echo base >base && commit base

failed=0
# A pull request's run checks out the merge, whose first parent is the base.
said() { : >said; env "$@" GITHUB_OUTPUT="$S/said" "$root/scripts/ci/world-checks.sh" || echo "exit $?" >>said; cat said; }
# judged WANT PATH: a pull request that changes PATH alone is WANT, where one
# whose checks block says nothing.
judged() {
  local want=$1 path=$2 got
  mkdir -p "$(dirname "$path")" && echo change >"$path" && commit "$path"
  [ -f "$root/$path" ] || [ "$want" != blocks ] || { echo "FAIL: this tree has no $path"; failed=1; }
  got=$(said GITHUB_EVENT_NAME=pull_request)
  [ "${got:-blocks}" = "$want" ] || { echo "FAIL: $path: ${got:-blocks}, not $want"; failed=1; }
}
for path in Cargo.lock apps/prism/Cargo.lock apps/locus/keeper/go.mod apps/locus/keeper/go.sum rust-toolchain.toml \
  seed/entries/local/r/http/2.0.4/src/Cargo.lock apps/codex/go.mod enterprise/go.mod enterprise/go.sum \
  scripts/release/enterprise.Dockerfile web/prism/package-lock.json Dockerfile Dockerfile.locus docker-compose.yml \
  .trivyignore.yaml trivy-secret.yaml; do
  judged blocks "$path"
done
for path in Cargo.toml crates/x/Cargo.lock enterprise/go.sum.bak apps/codex/go.sum scripts/release/enterprise.sh; do
  judged informational=true "$path"
done
# blocks WHAT SETTING...: a run with SETTING says nothing, so its checks block.
blocks() {
  local what=$1 got
  shift
  got=$(said "$@")
  [ -z "$got" ] || { echo "FAIL: $what: $got"; failed=1; }
}
git checkout -q -b change && echo x >change && commit change && git checkout -q main && echo y >moved && commit moved
git merge -q --no-edit change 2>/dev/null || git -c user.name=test -c user.email=test@invalid merge -q --no-ff -m merge change
[ "$(said GITHUB_EVENT_NAME=pull_request)" = informational=true ] || { echo 'FAIL: a merge that brings a file beside them'; failed=1; }
for event in push schedule workflow_dispatch; do blocks "a $event" GITHUB_EVENT_NAME=$event; done
blocks 'no event, as on a host' -u GITHUB_EVENT_NAME
git checkout -q --orphan alone && commit alone
blocks 'a checkout with no parent to compare' GITHUB_EVENT_NAME=pull_request 2>/dev/null
status=0; GITHUB_OUTPUT=$S/none "$root/scripts/ci/world-checks.sh" x 2>/dev/null || status=$?
[ "$status" = 64 ] && [ ! -e none ] || { echo "FAIL: an argument: exit $status"; failed=1; }
[ "$failed" = 0 ] || exit 1
echo 'each was judged as it is to be'
