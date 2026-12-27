#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The identity proof on V2 (README.md): RELEASE_BOOT_STACK=v2 run.sh runs it.
# A home of `cyfrd`, https://a.test, reads its people's accounts at the
# directory every POLL_MS and believes them for FRESHNESS_MS while that answers
# nobody, both short here, so that each is seen. proof-v2.mjs drives the
# account's pages in Chromium and asks the home at its doors; the account
# service's operator's part is done here.
set -euo pipefail

PROOF=identity
# shellcheck source=run-v2-lib.sh
source "$(cd "$(dirname "$0")" && pwd)/run-v2-lib.sh"
POLL_MS=5000
FRESHNESS_MS=15000

release_build
step "the run's authority, the account service and a home nobody was put in"
browser_authority
A="$WORK/a"
browser_home "$A" a.test
cell_describe "$A" "{\"account_poll_ms\": $POLL_MS, \"account_freshness_ms\": $FRESHNESS_MS}"
server_start "$A"

answer_ask() {
  case "$(asked "$1" op)" in
    setup_token) proof_setup_token "$A" ;;
    *) browser_account_service "$1" || fail "the proof asked for what nobody here does" ;;
  esac
}
step "the identity proof in Chromium, in $PLAYWRIGHT_IMAGE"
proof_in_browser answer_ask "$POLL_MS" "$FRESHNESS_MS"
proof_ends
step "a home follows its people's accounts: a key that is gone, one that is replaced, a directory that is down and an account that is closed"
