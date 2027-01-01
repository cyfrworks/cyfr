#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Check Prism: scripts/prism.sh
#
# Its packages are installed from its lockfile when they are not the
# lockfile's, and then its types are checked, each part's tests run, and the
# build and the tests of the kernel and application together. No process of
# that may hold more than MOST_MB (scripts/lib/cap.sh): the largest holds about
# a quarter of it.
#
# Exit 0 when all passed, the first failure's status otherwise.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../web/prism"
# shellcheck source=lib/cap.sh
source ../../scripts/lib/cap.sh
MOST_MB=2048
[ node_modules/.package-lock.json -nt package-lock.json ] || npm ci --ignore-scripts --no-audit --no-fund
cap_start "$MOST_MB"
status=0
{ npm run check && npm test; } || status=$?
cap_end || [ "$status" != 0 ] || status=1
exit "$status"
