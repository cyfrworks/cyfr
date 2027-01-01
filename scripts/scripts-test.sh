#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Every test of the scripts here, side by side: scripts/scripts-test.sh
#
# Exit 0 when each passed, 1 naming those that did not, with what they said.
# stage-test.sh reads this checkout by its own programs, which are built
# first (cargo build -p contracts-gen -p workspace-check) or by it.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
tests=(
  'bash stage-test.sh'
  'bash cap-test.sh'
  'bash tryout-test.sh'
  'bash github-check-test.sh'
  'bash seed-test.sh'
  'bash world-checks-test.sh'
  'python3 -I ci/app_name_test.py'
  'python3 -I measure/measure_test.py'
  'python3 -I measure/budget_track_test.py'
  'python3 -I release/release_test.py'
  'python3 -I ../tests/release-boot/release_kernel_test.py'
  'python3 -I ../apps/prism/package/licences_test.py'
)
said=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-scripts-test.XXXXXX") || exit 1
trap 'rm -rf "$said"' EXIT
running=()
for at in "${!tests[@]}"; do
  ${tests[at]} >"$said/$at" 2>&1 &
  running+=("$!")
done
status=0
for at in "${!tests[@]}"; do
  if wait "${running[at]}"; then
    echo "${tests[at]}: ok"
  else
    echo "${tests[at]}: failed"
    cat "$said/$at"
    status=1
  fi
done
exit "$status"
