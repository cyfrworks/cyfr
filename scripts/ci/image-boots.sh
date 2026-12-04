#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Proves that an image a release build loaded starts on this runner's
# architecture and answers its own health probe, before release.yml hands
# its digest to the merge: the arm64 build runs on an arm64 runner, so an
# arm64 image nothing could start never reaches a version tag.
#
# Usage: scripts/ci/image-boots.sh cyfr|cyfr-enterprise|cyfr-locus LOADED
#
#   cyfr        the app image with only what a boot needs (CYFR_BROWSER, a
#               fresh tunnel key's public half, CYFR_LINK_PUBLIC, which names
#               its private address, and a fresh CYFR_SECRET_KEY_BASE,
#               CYFR_CRYPTO_KEYRING and CYFR_INSTANCE_ID),
#               healthy by the image's own
#               HEALTHCHECK (readiness: database, cache and registries up);
#               then the cosign on its PATH, the one `Compendium.Cosign`
#               runs, run through the image's entrypoint as its user, is the
#               pinned version, and Compendium.Cosign verifies with it keyed
#               and keyless and refuses another signer (scripts/cosign.sh
#               check)
#   cyfr-enterprise  the hosting application's image as a hosting machine
#               starts it, naming no CYFR: CYFR_BROWSER and a fresh
#               CYFR_SECRET_KEY_BASE alone, healthy by the image's own
#               HEALTHCHECK (readiness: the host's index loaded, with no
#               CYFR open); then its cosign, as cyfr's
#   cyfr-locus  the Locus image as docker-compose.yml's locus service runs
#               it (its capabilities, options, the keeper's seccomp profile
#               and the AppArmor profile cyfr-locus, which
#               scripts/ci/apparmor-profile.sh loads, its tmpfs mounts and
#               the kept homes' volume) with a fresh builds key alone, so
#               the keeper starts the builds role, behind its egress guard
#               as compose starts it (locus-guard: the same image as
#               `cyfr-locus guard-control`, NET_ADMIN alone, on a network of the script's
#               own, its control on a volume the service reads), healthy by
#               the image's own HEALTHCHECK (apps/locus/health.sh: the
#               builds wire's health operation at the guard's address) once
#               the guard is healthy by its own
#
# The container is the script's own and is removed however it ends; on a
# failure its log's last lines are printed. Exit status: 0 healthy, 1 not
# healthy within the bound or the check after it failed, 64 usage.
set -euo pipefail

if [ "$#" -ne 2 ] || [ -z "$2" ]; then
  echo "usage: $0 cyfr|cyfr-enterprise|cyfr-locus LOADED" >&2
  exit 64
fi
kind=$1
image=$2
root="$(cd "$(dirname "$0")/../.." && pwd)"
name="${PROOF_RUN_PREFIX:-}image-boots-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
trap 'docker rm -f "$name" "$name-guard" >/dev/null 2>&1 || true
docker volume rm "$name-control" "$name-homes" >/dev/null 2>&1 || true
docker network rm "$name-net" >/dev/null 2>&1 || true' EXIT

case "$kind" in
  cyfr)
    docker run --detach --name "$name" \
      -e CYFR_BROWSER=none -e "CYFR_LINK_PUBLIC=$(openssl rand -hex 32)" \
      -e "CYFR_SECRET_KEY_BASE=$(openssl rand -hex 48)" \
      -e "CYFR_CRYPTO_KEYRING={\"primary\":\"k1\",\"keys\":{\"k1\":\"$(openssl rand -base64 32)\"}}" \
      -e "CYFR_INSTANCE_ID=$(openssl rand 10 | base32 | tr A-Z a-z)" \
      "$image" >/dev/null
    ;;
  cyfr-enterprise)
    # The key base reaches docker through its environment, never its
    # arguments.
    CYFR_SECRET_KEY_BASE="$(openssl rand -hex 48)" docker run --detach --name "$name" \
      -e CYFR_BROWSER=none -e CYFR_SECRET_KEY_BASE "$image" >/dev/null
    ;;
  cyfr-locus)
    # The guard, as compose starts locus-guard: each role process listens
    # in a space the guard routes, and the keeper refuses to start a role
    # until the guard makes its route.
    docker network create "$name-net" >/dev/null
    docker volume create "$name-control" >/dev/null
    docker volume create "$name-homes" >/dev/null
    gateway="$(docker network inspect "$name-net" --format '{{(index .IPAM.Config 0).Gateway}}')"
    docker run --detach --name "$name-guard" --init --cap-drop ALL --cap-add NET_ADMIN \
      --security-opt no-new-privileges:true --read-only --ipc none \
      --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.icmp_ratelimit=0 \
      --tmpfs /run/cyfr-guard:mode=0755,size=1m \
      -e "CYFR_GUARD_CONTROL_PLANE=$gateway" -e CYFR_PRIVATE_EGRESS_TARGETS= \
      -e CYFR_GUARD_CONTROL=/run/cyfr-guard-control/guard.sock \
      -v "$name-control:/run/cyfr-guard-control" --network "$name-net" \
      --health-cmd "cyfr-locus guard-check" --health-interval 2s --health-timeout 3s --health-retries 3 \
      --entrypoint cyfr-locus "$image" guard-control >/dev/null
    closes=$((SECONDS + 60))
    until [ "$(docker inspect --format '{{.State.Health.Status}}' "$name-guard")" = healthy ]; do
      [ "$(docker inspect --format '{{.State.Status}}' "$name-guard")" = running ] && [ "$SECONDS" -lt "$closes" ] || {
        echo "::error::$image ($kind)'s egress guard was not healthy within 60 s" >&2
        docker logs --tail 40 "$name-guard" >&2 2>&1 || true
        exit 1
      }
      sleep 1
    done
    docker run --detach --name "$name" --init --network "container:$name-guard" \
      -v "$name-control:/run/cyfr-guard-control:ro" -v "$name-homes:/var/lib/locus/kept" \
      --cap-drop ALL --cap-add SETUID --cap-add SETGID --cap-add KILL \
      --security-opt no-new-privileges:true --security-opt writable-cgroups=true \
      --security-opt "seccomp=$root/apps/locus/keeper/seccomp/keeper.json" \
      --security-opt "apparmor=$(cat "$root/apps/codex/internal/apparmor/name")" --security-opt systempaths=unconfined \
      --read-only --ipc none \
      --tmpfs /var/lib/locus/homes/runtime:mode=1733,exec,size=256m \
      --tmpfs /var/lib/locus/homes/builds:mode=1733,exec,size=2g \
      --tmpfs /var/lib/locus/homes/backends:mode=1733,exec,size=2g \
      --tmpfs /run/locus:mode=0711,size=1m \
      --tmpfs /run/locus/runtime:uid=10011,gid=10011,mode=0700,size=16m \
      --tmpfs /run/locus/builds:uid=10012,gid=10012,mode=0700,size=16m \
      --tmpfs /run/locus/backends:uid=10013,gid=10013,mode=0700,size=16m \
      -e "LOCUS_BUILDS_KEY=$(openssl rand -hex 32)" \
      "$image" >/dev/null
    ;;
  *)
    echo "usage: $0 cyfr|cyfr-enterprise|cyfr-locus LOADED" >&2
    exit 64
    ;;
esac

failed() {
  echo "::error::$image ($kind) $*" >&2
  docker logs --tail 40 "$name" >&2 2>&1 || true
  exit 1
}

# The app image's start period is 60 s with a 10 s interval: healthy comes
# within a minute of a good boot; three minutes bound a slow runner.
health="" closes=$((SECONDS + 180))
while [ "$SECONDS" -lt "$closes" ]; do
  read -r state health <<<"$(docker inspect --format '{{.State.Status}} {{.State.Health.Status}}' "$name")"
  [ "$state" = running ] || failed "stopped ($state) before it was healthy"
  [ "$health" = healthy ] && break
  sleep 2
done
[ "$health" = healthy ] || failed "is ${health:-without health} after 180 s"
echo "$image ($kind) started on $(uname -m) and is healthy"

if [ "$kind" = cyfr ] || [ "$kind" = cyfr-enterprise ]; then
  "$root/scripts/cosign.sh" check image "$image" || failed "does not verify with its cosign"
fi
