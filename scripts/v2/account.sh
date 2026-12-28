#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Check the account pages: scripts/v2/account.sh
#
# Their packages are installed from their lockfile when they are not the
# lockfile's, and then web/account/dist, which is tracked, is held to what
# the source builds to, and the pages' tests run, with those of how a time is
# told, which the pages share.
#
# Exit 0 when all passed, the first failure's status otherwise.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../../web/account"
[ node_modules/.package-lock.json -nt package-lock.json ] || npm ci --ignore-scripts --no-audit --no-fund
npm test
node --test ../../apps/cyfr/assets/test/time/local_time.test.mjs
