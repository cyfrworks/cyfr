#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The join proof on V2 (README.md): RELEASE_BOOT_STACK=v2 run.sh runs it.
# https://h.test is a home of `cyfrd` that nobody was put in. proof-v2.mjs has
# its operator set it up and invite somebody who has no account, in Chromium.
set -euo pipefail

PROOF=join
# shellcheck source=../identity-proof/run-v2-lib.sh
source "$(cd "$(dirname "$0")" && pwd)/../identity-proof/run-v2-lib.sh"

release_build
step "the run's authority, the account service and a home nobody was put in"
browser_authority
H="$WORK/h"
browser_home "$H" h.test
server_start "$H"

answer_ask() {
  case "$(asked "$1" op)" in
    setup_token) proof_setup_token "$H" ;;
    *) fail "the proof asked for what nobody here does" ;;
  esac
}
step "the join proof in Chromium, in $PLAYWRIGHT_IMAGE"
proof_in_browser answer_ask
proof_ends
step "somebody with no account joins a home by its operator's invitation, once, and signs for a change with their passkey"
