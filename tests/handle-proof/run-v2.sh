#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The handle proof on V2 (README.md): RELEASE_BOOT_STACK=v2 run.sh runs it.
# https://a.test and https://b.test are two homes of `cyfrd` that nobody was put
# in. Their account directory, and the pages accounts are made at, are those of
# the real cyfr.run at https://registry.test, built from the checkout
# CYFR_RUN_DIR names, on a database of the run's own.
#
# Usage: CYFR_RUN_DIR=<cyfr.run checkout> RELEASE_BOOT_STACK=v2 tests/handle-proof/run.sh
# Without CYFR_RUN_DIR it says it did not run and exits 69, which counts as not
# passed: GitHub has no such checkout, so the host's nightly runs it.
set -euo pipefail

if [ -z "${CYFR_RUN_DIR:-}" ]; then
  echo "handle proof: not run: CYFR_RUN_DIR names no cyfr.run checkout, and the registry is built from one" >&2
  exit 69
fi

PROOF=handle
# shellcheck source=../identity-proof/run-v2-lib.sh
source "$(cd "$(dirname "$0")" && pwd)/../identity-proof/run-v2-lib.sh"
# shellcheck source=../identity-proof/front.sh
source "$ROOT/tests/identity-proof/front.sh"
git -C "$CYFR_RUN_DIR" rev-parse --verify HEAD >/dev/null 2>&1 || fail "CYFR_RUN_DIR ($CYFR_RUN_DIR) is no cyfr.run checkout"
RUN="${PROOF_RUN_PREFIX:-}cyfr-handle-proof-v2-$$"
PG="$RUN-pg" REGISTRY="$RUN-registry" REGISTRY_IMAGE="$RUN-registry:proof"
REGISTRY_HOST=registry.test

proof_leaves() {
  identity_front_stop
  docker rm --force --volumes "$REGISTRY" "$PG" >/dev/null 2>&1 || true
  docker image rm --force "$REGISTRY_IMAGE" >/dev/null 2>&1 || true
}

# The one account service of the run is cyfr.run: no stand-in is declared, and
# none is started with a home or stopped with the last.
browser_directory() { :; }
directory_shared_start() { :; }
directory_shared_stop() { :; }

release_build

step "cyfr.run's image, from $CYFR_RUN_DIR ($(git -C "$CYFR_RUN_DIR" rev-parse --short HEAD))"
mkdir -p "$WORK/registry-src"
git -C "$CYFR_RUN_DIR" archive HEAD | tar -x -C "$WORK/registry-src"
docker build --quiet --tag "$REGISTRY_IMAGE" "$WORK/registry-src" >"$WORK/registry-build.log" 2>&1 || {
  tail -n 40 "$WORK/registry-build.log" >&2
  fail "cyfr.run's image did not build"
}

step "cyfr.run at https://$REGISTRY_HOST, on a database of its own"
browser_authority
cell_pick_port PG_PORT
cell_pick_port REGISTRY_PORT
password="$(openssl rand -hex 16)" admin="$(openssl rand -hex 32)"
LOG_SECRETS+=("$password" "$admin")
(umask 077 && printf 'POSTGRES_USER=cyfrrun\nPOSTGRES_DB=cyfrrun\nPOSTGRES_PASSWORD=%s\n' "$password" >"$WORK/pg.env" &&
  printf '%s\n' "PORT=$REGISTRY_PORT" "DATABASE_URL=postgres://cyfrrun:$password@127.0.0.1:$PG_PORT/cyfrrun?sslmode=disable" \
    ZOT_INTERNAL_URL=http://127.0.0.1:9 "DOMAIN=$REGISTRY_HOST" "ADMIN_TOKEN=$admin" LOG_LEVEL=info >"$WORK/registry.env")
docker run --detach --name "$PG" --publish "127.0.0.1:$PG_PORT:5432" --env-file "$WORK/pg.env" postgres:16-alpine >/dev/null ||
  fail "cyfr.run's database did not start"
# Over TCP: what answers on its socket at first is a server about to stop.
closes=$((SECONDS + 60))
until docker exec "$PG" pg_isready -h 127.0.0.1 -p 5432 -U cyfrrun -d cyfrrun >/dev/null 2>&1; do
  [ "$SECONDS" -lt "$closes" ] || fail "cyfr.run's database does not answer"
  sleep 0.2
done
docker run --detach --name "$REGISTRY" --network host --env-file "$WORK/registry.env" "$REGISTRY_IMAGE" >/dev/null ||
  fail "cyfr.run did not start"
closes=$((SECONDS + 90))
until curl -fsS -m 2 -o /dev/null "http://127.0.0.1:$REGISTRY_PORT/health" 2>/dev/null; do
  if [ "$(docker inspect --format '{{.State.Running}}' "$REGISTRY" 2>/dev/null)" != true ] || [ "$SECONDS" -ge "$closes" ]; then
    docker logs "$REGISTRY" 2>&1 | tail -n 40 >&2
    fail "cyfr.run does not serve"
  fi
  sleep 0.2
done
browser_routed directory "$REGISTRY_HOST" "$REGISTRY_PORT"
identity_directory "$REGISTRY_HOST"
identity_front_start "$REGISTRY_HOST" "$REGISTRY_PORT"

step "two homes nobody was put in"
DIRECTORY_URL="https://$REGISTRY_HOST" DIRECTORY_PORT="$REGISTRY_PORT" CELL_DIRECTORY_ADDRESS="${IDENTITY_FRONTS[$REGISTRY_HOST]}"
for name in a b; do browser_home "$WORK/$name" "$name.test"; done
for name in a b; do server_start "$WORK/$name"; done

answer_ask() {
  local cell
  cell="$(asked "$1" cell)"
  [[ "$(asked "$1" op) $cell" =~ ^setup_token\ [ab]$ ]] || fail "the proof asked for what nobody here does"
  proof_setup_token "$WORK/$cell"
}
step "the handle proof in Chromium, in $PLAYWRIGHT_IMAGE"
proof_in_browser answer_ask
proof_ends
step "an account made at cyfr.run under a name of its person's is who they are at every home that lets them in"
