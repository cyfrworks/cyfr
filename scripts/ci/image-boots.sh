#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Proves that an image Docker has here starts on this runner's architecture and
# answers. release.yml asks it of each image it pushed, as that image is pulled,
# before its digest is handed to the merge: arm64's on an arm64 runner, so that
# one nothing could start never reaches a version tag.
#
# Usage: scripts/ci/image-boots.sh cyfr|cyfr-enterprise|cyfr-locus IMAGE
#
#   cyfr        the home's image, its two programs each in a container of its
#               own and under its own user, confined as docker-compose.yml
#               confines them: cyfr-teller, with 128 MiB and no network, and
#               cyfrd, whose description names one listener, on this
#               machine's loopback. The home answers readiness
#               (/api/health/ready) and serves Prism's page, and closes with
#               0 when it is stopped
#   cyfr-enterprise  the hosting machine's image as such a machine runs it:
#               cyfr-hostd as root in a cgroup of its own to share out, at an
#               address of this machine's loopback, as behind a proxy. It
#               serves; its operator makes a home; a request for that home's
#               name opens it, by the image's own cyfrd and cyfr-teller, and
#               is answered with Prism's page; and the daemon ends with 0
#               once it is told to
#   cyfr-locus  the Locus image as docker-compose.yml's locus service runs
#               it (its capabilities, options, the keeper's seccomp profile
#               and the AppArmor profile cyfr-locus, which
#               scripts/ci/apparmor-profile.sh loads, its tmpfs mounts and
#               the kept homes' volume) with a folder of homes that none has
#               its file in yet, so the keeper starts its three roles, behind
#               its egress guard as compose starts it (locus-guard: the same image as
#               `cyfr-locus guard-control`, NET_ADMIN alone, on a network of
#               the script's own, its control on a volume the service reads),
#               healthy by the image's own HEALTHCHECK (apps/locus/health.sh:
#               every role answers at the guard's address) once the guard is
#               healthy by its own
#
# The containers, their volumes and their network are the script's own and
# are removed however it ends; on a failure the last lines of each container
# are printed. Needs docker, curl and python3. Exit status: 0 it started and
# answered, 1 it did not within the bound, 64 usage.
set -euo pipefail

usage() { echo "usage: $0 cyfr|cyfr-enterprise|cyfr-locus IMAGE" >&2; exit 64; }
[ "$#" -eq 2 ] && [ -n "$2" ] || usage
kind=$1
image=$2
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I "$root/tests/release-boot/test_seams.py" --image-programs "$kind" "$image"
name="${PROOF_RUN_PREFIX:-}image-boots-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
# Every container and volume a kind may make.
containers=("$name" "$name-guard" "$name-teller" "$name-stop")
volumes=("$name-control" "$name-homes" "$name-home" "$name-keys" "$name-run" "$name-hosted")
trap 'docker rm -f "${containers[@]}" >/dev/null 2>&1 || true
docker volume rm "${volumes[@]}" >/dev/null 2>&1 || true
docker network rm "$name-net" >/dev/null 2>&1 || true' EXIT

failed() {
  echo "::error::$image ($kind) $*" >&2
  for one in "${containers[@]}"; do
    docker inspect "$one" >/dev/null 2>&1 || continue
    echo "----- $one -----" >&2
    docker logs --tail 40 "$one" >&2 2>&1 || true
  done
  exit 1
}
free_port() { python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
healthy() { [ "$(docker inspect --format '{{.State.Health.Status}}' "$1")" = healthy ]; }
# within SECONDS WHAT COMMAND...: waits until COMMAND holds, while each
# container there is by now runs.
within() {
  local bound=$1 closes=$((SECONDS + $1)) what=$2 state
  shift 2
  until "$@"; do
    for one in "${containers[@]}"; do
      state=$(docker inspect --format '{{.State.Status}}' "$one" 2>/dev/null) || continue
      [ "$state" = running ] || failed "stopped ($state) before $what"
    done
    [ "$SECONDS" -lt "$closes" ] || failed "started $bound s ago, and still it is not so that $what"
    sleep 1
  done
}
# Whether Prism's page, which names the script that starts it, is what the
# address `$2` answers for the name `$1`.
serves_prism() { curl --silent --fail --max-time 20 --header "Host: $1" "$2/" 2>/dev/null | grep -q '/_k/[0-9a-f]*\.js'; }
ended_well() {
  local status
  status=$(docker wait "$name")
  [ "$status" = 0 ] || failed "ended with $status, not 0"
}

case "$kind" in
  cyfr)
    port=$(free_port)
    confined=(--read-only --cap-drop ALL --ipc none --ulimit core=1:1 --security-opt no-new-privileges:true
      --security-opt "seccomp=$root/apps/locus/keeper/seccomp/container.json" --volume "$name-run:/run/cyfr")
    # A new volume takes its folder's owner and mode from the image.
    docker create --name "$name" --network host "${confined[@]}" --stop-timeout 40 \
      --volume "$name-home:/srv/cyfr/home" "$image" >/dev/null
    kinds=$(docker cp "$name:/usr/share/cyfr/seed/entries/local" - | tar -t | sed -n 's|^local/\([^/]*\)/$|\1|p' | sort | tr '\n' ' ')
    [ "$kinds" = 'r s ' ] || failed "holds other kinds of entry than a home begins with: $kinds"
    python3 -I - "$port" <<'PY' | docker cp --archive - "$name:/srv/cyfr/home" >/dev/null || failed "takes no description"
import base64, io, json, os, sys, tarfile

told = json.dumps({
    "version": 1,
    "home_id": base64.b32encode(os.urandom(10)).decode().lower(),
    "folder": "/srv/cyfr/home",
    "teller": "/run/cyfr/teller.sock",
    "directory": "https://cyfr.run",
    "listeners": {"loopback": {"bind": f"127.0.0.1:{sys.argv[1]}", "hosts": ["localhost", "127.0.0.1"]}},
    "prism": "/usr/share/cyfr/prism",
    "seed": "/usr/share/cyfr/seed",
}).encode()
with tarfile.open(fileobj=sys.stdout.buffer, mode="w|") as packed:
    its = tarfile.TarInfo("home.json")
    its.uid = its.gid = 10001
    its.mode, its.size = 0o400, len(told)
    packed.addfile(its, io.BytesIO(told))
PY
    docker run --detach --name "$name-teller" --network none "${confined[@]}" --user 10002:10001 \
      --memory 128m --memory-swap 128m --restart unless-stopped --volume "$name-keys:/srv/cyfr/teller" \
      --entrypoint /usr/local/bin/cyfr-teller "$image" \
      --dir /srv/cyfr/teller --socket /run/cyfr/teller.sock --home-uid 10001 >/dev/null
    docker start "$name" >/dev/null
    ready() { curl --silent --fail --max-time 5 --output /dev/null "http://localhost:$port/api/health/ready"; }
    within 60 "the home is ready" ready
    serves_prism "localhost:$port" "http://127.0.0.1:$port" || failed "is ready and does not serve Prism's page"
    docker stop "$name" >/dev/null
    ended_well
    ;;
  cyfr-enterprise)
    port=$(free_port)
    # What a home's program asks for (pidfd_getfd) and the daemon starts it
    # by (clone3) are denied by the engine's own seccomp profile.
    docker run --detach --init --name "$name" --network host --read-only --volume "$name-hosted:/var/lib/cyfr-hostd" \
      --cgroupns private --memory 4g --memory-swap 4g --pids-limit 4096 \
      --security-opt writable-cgroups=true --security-opt seccomp=unconfined --cap-add SYS_PTRACE \
      "$image" serve --listen "127.0.0.1:$port" --directory https://cyfr.run \
      --prism /usr/share/cyfr/prism --seed /usr/share/cyfr/seed >/dev/null
    serving() { docker logs "$name" 2>&1 | grep -F '"msg":"serving"' >/dev/null; }
    within 60 "cyfr-hostd serves" serving
    # The setup link it prints is a credential, and is told to nobody.
    docker exec "$name" /usr/local/bin/cyfr-hostd home create --address https://boots.test >/dev/null || failed "makes no home"
    opened() { serves_prism boots.test "http://127.0.0.1:$port"; }
    within 60 "the home it made opens" opened
    docker run --rm --name "$name-stop" --network none --volumes-from "$name" "$image" node stop >/dev/null ||
      failed "does not end when it is told to"
    ended_well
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
    within 60 "its egress guard is healthy" healthy "$name-guard"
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
      --tmpfs /srv/locus:mode=0711,size=1m --tmpfs /srv/locus/homes:mode=0700,size=1m \
      --env LOCUS_RUNTIME_BIND=0.0.0.0 \
      "$image" >/dev/null
    # The image's probe runs every 10 s from its start: healthy comes within
    # a minute of a good boot; three minutes bound a slow runner.
    within 180 "it is healthy" healthy "$name"
    ;;
  *) usage ;;
esac
echo "$image ($kind) started on $(uname -m) and answered"
