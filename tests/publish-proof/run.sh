#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The publish proof (README.md).
# https://a.test and https://b.test are two homes of `cyfrd` that nobody was put
# in. Their account directory, the pages accounts and publishing keys are made
# at, and the registry they publish to and get from are those of the real
# cyfr.run at https://run.test and https://registry.run.test, built from a
# commit of the checkout CYFR_RUN_DIR names, before a real Zot and on a
# database of the run's own.
#
# Usage: CYFR_RUN_DIR=<cyfr.run checkout> [CYFR_RUN_COMMIT=<commit>] tests/publish-proof/run.sh
# The commit is the one the checkout is at, unless CYFR_RUN_COMMIT names another.
# Without CYFR_RUN_DIR it says it did not run and exits 69, which counts as not
# passed: GitHub has no such checkout, so the host's nightly runs it. PROOF_OUT
# keeps the pictures it takes, in `pictures/`.
set -euo pipefail

if [ -z "${CYFR_RUN_DIR:-}" ]; then
  echo "publish proof: not run: CYFR_RUN_DIR names no cyfr.run checkout, and the registry is built from one" >&2
  exit 69
fi

PROOF=publish
# shellcheck source=../identity-proof/lib.sh
source "$(cd "$(dirname "$0")" && pwd)/../identity-proof/lib.sh"
commit="$(git -C "$CYFR_RUN_DIR" rev-parse --verify "${CYFR_RUN_COMMIT:-HEAD}^{commit}" 2>/dev/null)" ||
  fail "CYFR_RUN_DIR ($CYFR_RUN_DIR) is no cyfr.run checkout, or has no commit ${CYFR_RUN_COMMIT:-HEAD}"
RUN="${PROOF_RUN_PREFIX:-}cyfr-publish-proof-$$"
NET="$RUN-net" PG="$RUN-pg" ZOT="$RUN-zot" REGISTRY="$RUN-registry" FRONT="$RUN-front" REGISTRY_IMAGE="$RUN-registry:proof"
ACCOUNTS_HOST=run.test REGISTRY_HOST=registry.run.test
# cosign as it is released, by its digest: v3.1.7.
COSIGN_IMAGE="ghcr.io/sigstore/cosign/cosign@sha256:14c59b6bf8c81a92558aef3628978860e0ca4997797cff8d1bb363d61266134d"

proof_leaves() {
  # What cyfr.run and its front wrote, for whoever keeps the run's output.
  if [ -n "${PROOF_OUT:-}" ]; then
    docker logs "$REGISTRY" >"$PROOF_OUT/cyfr.run.log" 2>&1 || true
    docker logs "$FRONT" >"$PROOF_OUT/front.log" 2>&1 || true
  fi
  docker rm --force --volumes "$RUN-cosign" "$FRONT" "$REGISTRY" "$ZOT" "$PG" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  docker image rm --force "$REGISTRY_IMAGE" >/dev/null 2>&1 || true
}

# The one account service of the run is cyfr.run: no stand-in is declared, and
# none is started with a home or stopped with the last.
browser_directory() { :; }
directory_shared_start() { :; }
directory_shared_stop() { :; }

# Waits until `$2...` holds, for at most `$1` seconds, and otherwise shows the
# last of the container `$3`'s log and fails with `$4`.
serves() {
  local closes=$((SECONDS + $1)) check="$2" container="$3" otherwise="$4"
  until eval "$check" >/dev/null 2>&1; do
    if [ "$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null)" != true ] || [ "$SECONDS" -ge "$closes" ]; then
      docker logs "$container" 2>&1 | tail -n 40 >&2
      fail "$otherwise"
    fi
    sleep 0.2
  done
}

release_build

step "cyfr.run's image, from $CYFR_RUN_DIR at $commit"
mkdir -p "$WORK/registry-src"
git -C "$CYFR_RUN_DIR" archive "$commit" | tar -x -C "$WORK/registry-src"
docker build --quiet --tag "$REGISTRY_IMAGE" "$WORK/registry-src" >"$WORK/registry-build.log" 2>&1 || {
  tail -n 40 "$WORK/registry-build.log" >&2
  fail "cyfr.run's image did not build"
}
# The Zot it stands before is the one its own stack names, with that stack's
# local configuration.
zot_image="$(sed -n 's/^ *image: *\(ghcr\.io\/project-zot\/[^ ]*\) *$/\1/p' "$WORK/registry-src/docker-compose.prod.yml" | head -n 1)"
[ -n "$zot_image" ] && [ -f "$WORK/registry-src/zot-config.json" ] || fail "cyfr.run's checkout names no Zot, or has no local configuration for one"

step "cyfr.run at https://$ACCOUNTS_HOST and https://$REGISTRY_HOST, before $zot_image, on a database of its own"
browser_authority
cell_pick_port REGISTRY_PORT
docker network create "$NET" >/dev/null || fail "the run has no network of its own"
subnet="$(docker network inspect --format '{{(index .IPAM.Config 0).Subnet}}' "$NET")"
password="$(openssl rand -hex 16)" admin="$(openssl rand -hex 32)"
LOG_SECRETS+=("$password" "$admin")
(umask 077 && printf 'POSTGRES_USER=cyfrrun\nPOSTGRES_DB=cyfrrun\nPOSTGRES_PASSWORD=%s\n' "$password" >"$WORK/pg.env" &&
  printf '%s\n' PORT=8080 "DATABASE_URL=postgres://cyfrrun:$password@$PG:5432/cyfrrun?sslmode=disable" \
    "ZOT_INTERNAL_URL=http://$ZOT:5000" "DOMAIN=$ACCOUNTS_HOST" "ADMIN_TOKEN=$admin" "TRUSTED_PROXIES=$subnet" LOG_LEVEL=info >"$WORK/registry.env")
docker run --detach --name "$PG" --network "$NET" --env-file "$WORK/pg.env" "$REGISTRY_DATABASE_IMAGE" >/dev/null ||
  fail "cyfr.run's database did not start"
docker run --detach --name "$ZOT" --network "$NET" --volume "$WORK/registry-src/zot-config.json:/etc/zot/config.json:ro" "$zot_image" >/dev/null ||
  fail "Zot did not start"
# Over TCP: what answers on its socket at first is a server about to stop.
serves 60 "docker exec $PG pg_isready -h 127.0.0.1 -p 5432 -U cyfrrun -d cyfrrun" "$PG" "cyfr.run's database does not answer"
docker run --detach --name "$REGISTRY" --network "$NET" --publish "127.0.0.1:$REGISTRY_PORT:8080" --env-file "$WORK/registry.env" "$REGISTRY_IMAGE" >/dev/null ||
  fail "cyfr.run did not start"
serves 90 "curl -fsS -m 2 -o /dev/null http://127.0.0.1:$REGISTRY_PORT/ready" "$REGISTRY" "cyfr.run does not serve"
# The browsers reach its pages through the harness's proxy. The homes reach it
# over TLS themselves, at the front: a container of the run's network, whose
# address is no loopback's, so that a home's teller sends a credential there.
browser_routed directory "$ACCOUNTS_HOST" "$REGISTRY_PORT"
browser_certificate "$REGISTRY_HOST"
browser_image || fail "the Playwright image could not be pulled"
docker run --detach --name "$FRONT" --network "$NET" --user "$(id -u):$(id -g)" --sysctl net.ipv4.ip_unprivileged_port_start=0 \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --volume "$BROWSER_AUTHORITY:/authority:ro" --volume "$ROOT/tests/publish-proof/front.mjs:/front.mjs:ro" \
  "$PLAYWRIGHT_IMAGE" node /front.mjs "http://$REGISTRY:8080" "$ACCOUNTS_HOST" "$REGISTRY_HOST" >/dev/null ||
  fail "the front of cyfr.run did not start"
FRONT_ADDRESS="$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$FRONT")"
[[ "$FRONT_ADDRESS" =~ ^[0-9.]+$ ]] || fail "the front of cyfr.run has no address"
for host in "$ACCOUNTS_HOST" "$REGISTRY_HOST"; do
  serves 60 "curl -fsS -m 2 -o /dev/null --cacert $BROWSER_AUTHORITY/authority.pem --resolve $host:443:$FRONT_ADDRESS https://$host/ready" "$FRONT" "the front does not answer as $host"
done

step "two homes nobody was put in, which find the registry at the front"
DIRECTORY_URL="https://$ACCOUNTS_HOST" DIRECTORY_PORT="$REGISTRY_PORT" CELL_DIRECTORY_ADDRESS="$FRONT_ADDRESS"
for name in a b; do
  browser_home "$WORK/$name" "$name.test"
  cell_outside "$WORK/$name" "$BROWSER_AUTHORITY/authority.pem" "$REGISTRY_HOST=$FRONT_ADDRESS"
done
for name in a b; do server_start "$WORK/$name"; done

# cosign, as its release has it, in the folder a person signs in: `cosign` in a
# line the page printed is this.
SIGNING="$WORK/signing"
mkdir -p "$SIGNING"
cosign_in() {
  local folder="$1"
  shift
  docker run --rm --name "$RUN-cosign" --network none --user "$(id -u):$(id -g)" --env COSIGN_PASSWORD= --env HOME=/tmp \
    --volume "$folder:/signing" --workdir /signing "$COSIGN_IMAGE" "$@"
}
cosign() { cosign_in "$SIGNING" "$@"; }

answer_ask() {
  local op cell lines folder
  op="$(asked "$1" op)"
  case "$op" in
    setup_token)
      cell="$(asked "$1" cell)"
      [[ "$cell" =~ ^[ab]$ ]] || fail "the proof asked for a setup link of no home here"
      proof_setup_token "$WORK/$cell"
      ;;
    # A key pair made outside CYFR: the publisher's own, whose public half is
    # what whoever pulls holds the namespace to, or somebody else's, which
    # signs nothing here.
    signing_key)
      case "$(asked "$1" whose)" in
        publisher) folder="$SIGNING" ;;
        another) folder="$WORK/another-key" ;;
        *) fail "the proof asked for a key of nobody here" ;;
      esac
      mkdir -p "$folder"
      cosign_in "$folder" generate-key-pair >"$WORK/cosign-key.log" 2>&1 || fail "cosign made no key pair: $(tail -n 3 "$WORK/cosign-key.log")"
      ANSWER="$(python3 -I -c 'import json, sys; print(json.dumps({"public": open(sys.argv[1]).read()}))' "$folder/cosign.pub")"
      ;;
    # The lines the page printed, run as they are.
    sign)
      lines="$(asked "$1" lines)"
      (cd "$SIGNING" && rm -f release.json release.sigstore.json && eval "$lines" >"$WORK/cosign-sign.log" 2>&1) ||
        fail "the printed lines signed nothing: $(tail -n 5 "$WORK/cosign-sign.log")"
      ANSWER="$(python3 -I -c 'import json, sys; print(json.dumps({"bundle": open(sys.argv[1]).read()}))' "$SIGNING/release.sigstore.json")"
      ;;
    *) fail "the proof asked for what nobody here does: $op" ;;
  esac
}
step "the publish proof in Chromium, in $PLAYWRIGHT_IMAGE"
started=$SECONDS
proof_in_browser answer_ask "$commit"
proof_ends
step "a person publishes under their name at cyfr.run, signed and unsigned, and another home gets what they published ($((SECONDS - started)) s in the browser)"
