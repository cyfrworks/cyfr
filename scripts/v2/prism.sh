#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Check Prism: scripts/v2/prism.sh
#
# Its packages are installed from its lockfile when they are not the
# lockfile's, and then its types are checked, each part's tests run, and the
# build and the tests of the three rings together. It is one check, whichever
# part changed: a part is held to the others by the last of them, and all of
# it takes seconds.
#
# Exit 0 when all passed, the first failure's status otherwise.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../../web/prism"
[ node_modules/.package-lock.json -nt package-lock.json ] || npm ci --ignore-scripts --no-audit --no-fund
npm run check
npm test
