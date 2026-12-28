#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The approval proof (README.md).
# A home of `cyfrd` with a Locus beside it, and https://api.openai.com outside,
# which is this run's own. proof.mjs has a person run a shipped reagent that
# asks for a credential of theirs, and answer.
set -euo pipefail

PROOF=approval
# shellcheck source=../identity-proof/lib.sh
source "$(cd "$(dirname "$0")" && pwd)/../identity-proof/lib.sh"

release_build
step "a world outside, and a home with a Locus beside it"
proof_model_world
CELL="$WORK/cell"
cell_new "$CELL"
proof_reaches_world "$CELL"
cell_seed "$CELL" '{"administrator":"alice","people":["bob"]}' >/dev/null
server_start "$CELL"

step "the approval proof"
proof_at_home "$CELL" "$WORK/world/asked"
proof_ends
step "a run uses a credential when its person says so, the one they were shown, for as long as they said"
