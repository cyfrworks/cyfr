#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Check what the release proofs of V2 stand on, against stand-ins, with no
# home, no container and nothing built, side by side: scripts/v2/harness.sh
#
# It needs Node, Python, OpenSSL and pgrep. Exit 0 when each passed, 1 naming
# those that did not, with what they said.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
tests=(
  'bash tests/release-boot/release-v2-test.sh'
  'python3 -I tests/release-boot/test_seams_test.py'
  'node --test tests/release-boot/fixture-test.mjs'
  'node --test tests/lib/home-test.mjs'
  'node --test tests/lib/accounts-test.mjs'
  'python3 -I tests/registry-stand-in/standin_test.py'
  'bash tests/install-screen-proof/printed-v2-test.sh'
)
said=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-v2-harness.XXXXXX") || exit 1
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
