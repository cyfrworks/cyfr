#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
set -euo pipefail
cd "$(dirname "$0")/../.."
# shellcheck source=tests/teller-proof/cell.sh
source tests/teller-proof/cell.sh
prove shared-thread
