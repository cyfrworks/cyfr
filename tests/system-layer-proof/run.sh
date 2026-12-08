#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The system layer's hook in Chromium (tests/system-layer-proof/README.md):
# system_layer.mjs in the browser harness's Playwright image
# (tests/browser/harness.sh `playwright_run`), with the console's assets
# mounted read-only. No release and no server: the page and the hook's
# modules are answered by the experiment itself.
#
# Usage: tests/system-layer-proof/run.sh
# Writes system-layer.json into SYSTEM_LAYER_OUT (default: a scratch
# directory, removed when the run ends).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-system-layer-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
OUT="${SYSTEM_LAYER_OUT:-$WORK/out}"
# shellcheck source=../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"

playwright_run system-layer-proof system_layer.mjs
