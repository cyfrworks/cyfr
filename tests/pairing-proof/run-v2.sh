#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The pairing proof on V2 (README.md): RELEASE_BOOT_STACK=v2 run.sh runs it.
# https://x.test and https://y.test are two homes of `cyfrd` that one person
# sets up, each reading their account every POLL_MS. proof-v2.mjs drives the
# account's pages in Chromium and a device over the channel it speaks to each
# home. That a home was put back from a backup is said here, by its operator.
set -euo pipefail

PROOF=pairing
# shellcheck source=../identity-proof/run-v2-lib.sh
source "$(cd "$(dirname "$0")" && pwd)/../identity-proof/run-v2-lib.sh"
POLL_MS=15000

release_build
step "the run's authority, the account service and two homes nobody was put in"
browser_authority
for name in x y; do
  browser_home "$WORK/$name" "$name.test"
  cell_describe "$WORK/$name" "{\"account_poll_ms\": $POLL_MS}"
done
for name in x y; do server_start "$WORK/$name"; done

answer_ask() {
  local cell="" declared
  cell="$(asked "$1" cell)"
  [[ "$cell" =~ ^[xy]$ ]] || fail "there is no home '$cell'"
  case "$(asked "$1" op)" in
    setup_token) proof_setup_token "$WORK/$cell" ;;
    restore)
      proof_closes "$WORK/$cell"
      declared="$(cell_admin "$WORK/$cell" restore-declare)" || fail "the restore of $cell.test was not declared"
      server_start "$WORK/$cell"
      ANSWER="{\"declared\": \"$(sed -n 's/^CYFR_RESTORE_ID=//p' <<<"$declared")\"}"
      ;;
    *) fail "the proof asked for what nobody here does" ;;
  esac
}
step "the pairing proof in Chromium, in $PLAYWRIGHT_IMAGE"
proof_in_browser answer_ask "$POLL_MS"
proof_ends
step "a person's device is let in at each home by its person, signs for them there, and is out once its key is gone, until they let it back in"
