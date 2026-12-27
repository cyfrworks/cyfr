#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The file-offer proof on V2 (README.md): RELEASE_BOOT_STACK=v2 run.sh runs it.
# A home of `cyfrd` with four people in it, three of whom sit in one thread.
# proof-v2.mjs has one of them offer another copies of files of theirs.
set -euo pipefail

PROOF=file-offer
# shellcheck source=../identity-proof/run-v2-lib.sh
source "$(cd "$(dirname "$0")" && pwd)/../identity-proof/run-v2-lib.sh"

release_build
step "a home, and a thread three of its people sit in"
CELL="$WORK/cell"
cell_new "$CELL"
cell_seed "$CELL" '{"administrator":"sender","people":["recipient","other","outsider"],"shared_threads":[{"title":"Files","by":"sender","with":["recipient","other"]}]}' >/dev/null
server_start "$CELL"

step "the file-offer proof"
proof_at_home "$CELL"

step "the home closes and opens again, and what was given is there"
proof_closes "$CELL"
server_start "$CELL"
proof_at_home "$CELL" again
proof_ends
step "a copy of a file reaches the one person it is offered to, as it was then, once they take it, and nobody else"
