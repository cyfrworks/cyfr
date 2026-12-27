#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The share proof on V2 (README.md): RELEASE_BOOT_STACK=v2 run.sh runs it.
# A home of `cyfrd` with a Locus beside it, and https://api.openai.com outside,
# which is this run's own (../approval-proof/world-v2.mjs). proof-v2.mjs has one
# person share a key of theirs with others, who run what uses it.
set -euo pipefail

PROOF=share
# shellcheck source=../identity-proof/run-v2-lib.sh
source "$(cd "$(dirname "$0")" && pwd)/../identity-proof/run-v2-lib.sh"

release_build
step "a world outside, and a home with a Locus beside it"
proof_model_world
CELL="$WORK/cell"
cell_new "$CELL"
proof_reaches_world "$CELL"
cell_seed "$CELL" '{"administrator":"admin"}' >/dev/null
server_start "$CELL"

step "the share proof"
proof_at_home "$CELL" "$WORK/world/asked"
proof_ends
step "a key is used by whom its owner shares it with, as often as they said and for as long, and is seen by nobody"
