#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Check the parts of Prism a change touches: scripts/v2/prism.sh SUITE...
#
# SUITE is a name `workspace-check affected` gives: prism-kernel, prism-app
# or prism-sdk, and any other is another suite's and is passed over. Prism's
# packages are installed from its lockfile when they are not the lockfile's,
# its types are checked whole, and each part's own tests run. A part with no
# manifest has its tests run by Node itself, and one with neither is said to
# have none.
#
# Exit 0 when all passed, the first failure's status otherwise, 64 when no
# SUITE is one of Prism's.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../../web/prism"
parts=()
for suite in "$@"; do
  case $suite in prism-kernel | prism-app | prism-sdk) parts+=("${suite#prism-}") ;; esac
done
[ "${#parts[@]}" -gt 0 ] || { echo "usage: $0 prism-kernel|prism-app|prism-sdk..." >&2; exit 64; }

if [ -f package-lock.json ]; then
  [ node_modules/.package-lock.json -nt package-lock.json ] || npm ci --ignore-scripts --no-audit --no-fund
  npm run check --if-present
fi
for part in "${parts[@]}"; do
  if [ -f "$part/package.json" ]; then
    npm test --prefix "$part"
  elif compgen -G "$part/test/*.test.ts" >/dev/null; then
    node --test "$part/test/*.test.ts"
  else
    echo "prism: $part has no tests"
  fi
done
