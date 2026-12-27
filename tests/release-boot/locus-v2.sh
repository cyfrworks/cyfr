#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A home of V2 with a Locus beside it and a world outside, as release-v2.sh
# gives a proof both (`cell_locus`, `cell_outside`):
#
#   tests/release-boot/locus-v2.sh
#
# A person signs in and runs a shipped reagent, which Locus runs. It is let to
# one host outside by a card its person answers, and is answered there; another,
# which would answer as well, is not asked once they say no; and what it says of itself comes
# over the one socket the proof holds. Then the home closes and opens again with
# its Locus, and nothing of either is left when it ends (locus-v2.mjs).
#
# It needs what boot-v2.sh does, and Go and Rust for Locus's runner and role.
# Built, it takes seconds. RELEASE_BOOT_SKIP_BUILD=1 reuses a release of the same
# tree, RELEASE_BOOT_IMAGE takes it out of an image, and RELEASE_BOOT_KEEP=1
# keeps the scratch folder.
set -euo pipefail

export RELEASE_BOOT_STACK=v2
WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-locus-v2-XXXXXX")"
# shellcheck source=release.sh
source "$(cd "$(dirname "$0")" && pwd)/release.sh"
WORLD_PID=""

cleanup() {
  local code=$? log
  if [ "$code" -ne 0 ]; then
    (server_stop) || true
    for log in "$WORK"/cell/{boot,locus}.log; do
      [ -f "$log" ] || continue
      echo "----- the last lines of $log -----" >&2
      tail -n 30 "$log" | redact_log "$WORK/cell" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
    done
  fi
  [ -z "$WORLD_PID" ] || kill "$WORLD_PID" 2>/dev/null || true
  (server_stop) || [ "$code" -ne 0 ] || code=1
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then echo "kept $WORK"; else rm -rf "${WORK:?}"; fi
  exit "$code"
}
trap cleanup EXIT

release_build

step "a world outside, at an address of this machine's that is not its loopback"
# Docker's own bridge has one, which its containers call their gateway.
ADDRESS="$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')"
[[ "$ADDRESS" =~ ^[0-9.]+$ ]] || fail "Docker's bridge has no address"
cell_pick_port WORLD_PORT
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=world.test \
  -addext subjectAltName=DNS:world.test,DNS:nowhere.test -keyout "$WORK/world.key" -out "$WORK/world.pem" 2>/dev/null
node "$ROOT/tests/release-boot/locus-v2.mjs" world "$ADDRESS" "$WORLD_PORT" "$WORK/world.key" "$WORK/world.pem" "$WORK/world.ready" >"$WORK/world.log" &
WORLD_PID=$!
closes=$((SECONDS + 15))
until [ -e "$WORK/world.ready" ]; do
  kill -0 "$WORLD_PID" 2>/dev/null && [ "$SECONDS" -lt "$closes" ] || fail "the world outside did not begin at $ADDRESS:$WORLD_PORT"
  sleep 0.1
done

step "a home with a Locus beside it"
CELL="$WORK/cell"
cell_new "$CELL"
cell_outside "$CELL" "$WORK/world.pem" "world.test=$ADDRESS" "nowhere.test=$ADDRESS"
cell_locus "$CELL"
cell_seed "$CELL" '{"administrator":"alice"}' >/dev/null
server_start "$CELL"
alice="$(field "$(server_fixture "$CELL" person alice)" token)"
LOG_SECRETS+=("$alice")
runs() { CELL_ACCOUNTS="$(cell_accounts_file "$CELL")" node "$ROOT/tests/release-boot/locus-v2.mjs" runs "$CELL" "$WORLD_PORT" <<<"$alice"; }
runs

step "the home closes and opens again with its Locus"
server_stop "$CELL"
[ "$(cat "$CELL/exit")" = 0 ] || fail "the home closed with $(cat "$CELL/exit"), not 0"
[ -z "$(docker ps -aq --filter "name=$V2_RUN-")" ] || fail "a container of the cell's is left"
server_start "$CELL"
runs
server_stop "$CELL"
asked="$(sort "$WORK/world.log" | uniq -c | xargs)"
[ "$asked" = '2 {path:/let-in}' ] || fail "the world outside was not asked once by each run that was let there, and by no other: $asked"
for secret in "${LOG_SECRETS[@]}"; do
  ! grep -qF -- "$secret" "$CELL/boot.log" "$CELL/locus.log" || fail "a log of the cell has a secret of the run's"
done
step "a reagent runs in the Locus beside a home, is let to the host its person says and is answered there, and to none it is not"
