#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The CYFR app against a real CYFR (README.md): for each tracked
# tests/desktop-proof/*/run.sh, in sorted order, a fresh CYFR, the release
# of the loaded app image IMAGE, and its account service, the cyfr.run
# stand-in, in the pairing proof's topology (tests/pairing-proof/
# README.md), each behind a TLS front of its own (tests/identity-proof/
# front.sh); then the installed app
# from the DEB in a client container of its own, with no Docker in it, the
# run's authority trusted and nothing else configured; then
#
#   bash SCRIPT APP_PATH HOME_ORIGIN FIXTURE_DIR
#
# inside that container as its own user. A script whose folder holds a
# proof.js runs it as the app's entry: the proof bundle (pack.mjs) takes
# the place of the installed app.asar in that container alone.
#
# What the scripts share is the client image, made once a run before the
# first of them (client.sh): ubuntu:24.04 with the DEB installed by apt and
# the packages a proof runs under, committed from a container that has
# done nothing else, named for this run and the DEB's digest. The fetch
# from the archive is the one step tried again, up to three times
# (scripts/ci/retry.sh), each a fresh index, so that an archive answering
# wrongly for a minute fails no proof; the install from what it fetched
# runs once, in a container with no network, so that it fetches nothing.
# Each script's client is a fresh container of that image: its user, its
# trust of its run's authority, its bundle and everything it writes are
# its own and end with it. The image is removed when the run ends, whether
# it passes or fails, and an image that could not be removed fails the run.
#
# Usage: tests/desktop-proof/home.sh DEB IMAGE
#   DEB    the candidate cyfr-desktop package
#   IMAGE  the app image, loaded, of the same architecture as DEB
# It needs Docker, Go (the cells' command line), node and npm's install of
# apps/codex/desktop (pack.mjs bundles with its esbuild), python3 and
# openssl. Each script's record lands in its FIXTURE_DIR/out, copied to
# PROOF_OUT (default: the run's scratch directory, kept with
# RELEASE_BOOT_KEEP=1). Every home, front, container and the scratch
# directory with the run's authority key and setup token is removed when
# a script ends, whether it passes or fails; no script found fails the
# run, as does any script that fails.
#
# PROOF_SHOTS=1, never set in CI, has a proof that takes pictures write
# them to FIXTURE_DIR/out/shots, kept with the record: they may show a code
# or a request, so they are for a run on one's own machine alone.
# PROOF_PART=N/M runs the scripts whose place in that sorted order, counted
# from 1, is N more than a multiple of M, so that M runs, one for each N,
# run every script once between them. Unset, the run runs every script.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

if [ "${1:-}" != --one ]; then
  [ "$#" -eq 2 ] || { echo "usage: tests/desktop-proof/home.sh DEB IMAGE" >&2; exit 64; }
  if [ -n "${PROOF_PART:-}" ]; then
    if ! [[ "$PROOF_PART" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] || [ "${BASH_REMATCH[1]}" -gt "${BASH_REMATCH[2]}" ]; then
      echo "::error::PROOF_PART is N/M with N from 1 to M, not '$PROOF_PART'" >&2
      exit 64
    fi
    part="${BASH_REMATCH[1]}" parts="${BASH_REMATCH[2]}"
  fi
  deb="$(realpath "$1")"
  image="$2"
  deb_arch="$(dpkg-deb -f "$deb" Architecture)"
  image_arch="$(docker image inspect -f '{{.Architecture}}' "$image")"
  if [ "$deb_arch" != "$image_arch" ]; then
    echo "::error::the package is for $deb_arch and the image $image for $image_arch" >&2
    exit 1
  fi
  mapfile -t scripts < <(git -C "$HERE/../.." ls-files 'tests/desktop-proof/*/run.sh' | LC_ALL=C sort)
  if [ "${#scripts[@]}" -eq 0 ]; then
    echo "::error::no tests/desktop-proof/*/run.sh is tracked" >&2
    exit 1
  fi
  if [ -n "${PROOF_PART:-}" ]; then
    all=("${scripts[@]}") scripts=()
    for i in "${!all[@]}"; do
      [ $((i % parts + 1)) != "$part" ] || scripts+=("${all[$i]}")
    done
    echo "=== part $PROOF_PART: ${scripts[*]:-no script}"
  fi
  digest="$(sha256sum "$deb" | cut -c1-12)"
  client_image="${PROOF_RUN_PREFIX:-}cyfr-desktop-client-$$:$digest"
  prep="${PROOF_RUN_PREFIX:-}cyfr-desktop-client-prep-$$"
  prep_log="$(mktemp "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-desktop-client-XXXXXX.log")"
  committed=""
  # Once committed, an image left behind is the run's failure, after
  # whatever failed before it.
  client_cleanup() {
    local code=$?
    docker rm -f "$prep" >/dev/null 2>&1 || true
    if [ -n "$committed" ] && ! docker image rm -f "$client_image" >/dev/null 2>&1; then
      echo "::error::could not remove the client image $client_image" >&2
      [ "$code" -ne 0 ] || code=1
    fi
    rm -f "$prep_log"
    exit "$code"
  }
  trap client_cleanup EXIT
  # The client's container, from IMAGE on NETWORK, with the package.
  prep_start() {
    docker rm -f "$prep" >/dev/null 2>&1 || true
    docker run -d --name "$prep" --network "$2" -v "$deb:/deb/cyfr-desktop.deb:ro" -v "$HERE:/proof:ro" \
      "$1" sleep infinity >/dev/null
  }
  echo "=== the client image $client_image, for every script"
  prep_start ubuntu:24.04 host
  if ! "$HERE/../../scripts/ci/retry.sh" docker exec "$prep" bash /proof/client.sh fetch >"$prep_log" 2>&1; then
    tail -n 40 "$prep_log" >&2
    echo "::error::the client's packages could not be fetched from the archive in three tries" >&2
    exit 1
  fi
  if grep -q "failed (attempt" "$prep_log"; then
    echo "the archive answered wrongly before the client's packages were fetched; its answers:"
    grep -E "^the archive's answer that failed|^  |failed \(attempt" "$prep_log"
  fi
  committed=1
  docker commit "$prep" "$client_image" >/dev/null
  # The install, from what the fetch left, with no network: a package the
  # fetch did not leave fails it by name, and nothing is fetched.
  prep_start "$client_image" none
  docker exec "$prep" bash /proof/client.sh install >"$prep_log" 2>&1 || {
    tail -n 40 "$prep_log" >&2
    echo "::error::the candidate package could not be installed in the client" >&2
    exit 1
  }
  docker commit "$prep" "$client_image" >/dev/null
  docker rm -f "$prep" >/dev/null
  status=0
  for script in "${scripts[@]}"; do
    echo "=== $script"
    bash "$0" --one "$HERE/../../$script" "$image" "$client_image" || { echo "::error::$script failed" >&2; status=1; }
  done
  exit "$status"
fi

SCRIPT="$(realpath "$2")"
IMAGE="$3"
CLIENT_IMAGE="$4"
NAME="$(basename "$(dirname "$SCRIPT")")"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-desktop-proof-XXXXXX")"
# shellcheck source=../release-boot/release.sh
source "$HERE/../release-boot/release.sh"
# shellcheck source=../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"
# shellcheck source=../identity-proof/front.sh
source "$ROOT/tests/identity-proof/front.sh"
# shellcheck source=../identity-proof/cells.sh
source "$ROOT/tests/identity-proof/cells.sh"
# shellcheck source=refused.sh
source "$HERE/refused.sh"
OUT="${PROOF_OUT:-$WORK/out}"
FIXTURE="$WORK/fixture"
CLIENT="${PROOF_RUN_PREFIX:-}cyfr-desktop-client-$$"
CELLS="${PROOF_RUN_PREFIX:-}cyfr-desktop-cell-$$"
APP_OUTPUT="$FIXTURE/app-output"
APP_LOG="$FIXTURE/out/app-$NAME.log"
SCRUB=""
mkdir -p "$FIXTURE/out" "$OUT"
mkfifo "$APP_OUTPUT"

cleanup() {
  local code=$?
  docker rm -f "$CLIENT" >/dev/null 2>&1 || true
  if [ -n "$SCRUB" ]; then
    # No writer is left. A scrub still waiting for a first one is given an
    # empty one, then read to its end.
    if kill -0 "$SCRUB" 2>/dev/null; then timeout 5 bash -c ': >"$1"' _ "$APP_OUTPUT" 2>/dev/null || true; fi
    wait "$SCRUB" || [ "$code" -ne 0 ] || code=1
    [ "$code" -eq 0 ] || tail -n 30 "$APP_LOG" >&2 2>/dev/null || true
  fi
  identity_front_stop
  # Of a script that failed, what each CYFR refused and the end of its log,
  # each through both redactions: the cell's secrets and every credential the
  # release's names (redact_log), then each address's query, fragment and
  # credential (scrub.mjs). One that does not pass both is not kept.
  if [ "$code" -ne 0 ]; then
    local cell raw="$WORK/raw"
    mkdir -p "$raw"
    printf '%s\n' ${LOG_SECRETS[@]+"${LOG_SECRETS[@]}"} >"$WORK/withheld"
    for cell in ${SERVER_CELLS[@]+"${SERVER_CELLS[@]}"}; do
      refused_by cell_cyfr "$cell" | redact_log "$cell" >"$raw/refused-$(basename "$cell").txt" || rm -f "$raw/refused-$(basename "$cell").txt"
      tail -n 300 "$cell/boot.log" | redact_log "$cell" >"$raw/cyfr-$(basename "$cell").log" || rm -f "$raw/cyfr-$(basename "$cell").log"
    done
    node "$HERE/scrub-kept.mjs" "$WORK/withheld" "$FIXTURE/out" $(find "$raw" -type f) >/dev/null || true
  fi
  ( server_stop ) || [ "$code" -ne 0 ] || code=1
  docker ps -aq --filter "name=^$CELLS-" | xargs -r docker rm -f >/dev/null 2>&1 || true
  docker network rm "$CELLS-relay" >/dev/null 2>&1 || true
  mkdir -p "$OUT/$NAME" && cp -R "$FIXTURE/out/." "$OUT/$NAME/" 2>/dev/null || true
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then
    echo "kept $WORK"
  else
    rm -rf "$WORK"
  fi
  exit "$code"
}
trap cleanup EXIT

# The release the cells run is the image's (image-release.sh).
# shellcheck source=image-release.sh
source "$HERE/image-release.sh"
image_release "$IMAGE" "$CELLS"

# The CYFR a script runs against (README.md), named by its folder's
# `home` file, `separate` without one:
#   separate  x.test, reading accounts at the account service dir.test
#   pair      separate's x.test and a second CYFR, b.test, reading
#             accounts at dir.test as x.test does, set up with a setup
#             token of its own: two CYFRs of one account
#   link      separate's x.test with its link on: the link service beside
#             it and tailcat.dev stood in for (link_start)
SHAPE=separate
if [ -f "$(dirname "$SCRIPT")/home" ]; then SHAPE="$(tr -d '[:space:]' <"$(dirname "$SCRIPT")/home")"; fi
case "$SHAPE" in separate | pair | link) ;; *) fail "$(dirname "$SCRIPT")/home names no shape this driver makes: '$SHAPE'" ;; esac

# The link shape's link (README.md): tailcat.dev stood in for from outside
# the product, as tests/link-proof does, by that proof's own program
# (`link-proof relay`, built here) in a container of the app image on a
# network of the run's own, which serves tailcat.dev's relay map and the
# relay it names under an authority it makes at its start; and the link
# service, the image's cyfr-link, beside the cell on this host's network as
# this user, with the tunnel key and control secret the first run minted for
# the cell and the cell's socket, the
# stand-in's authority alone trusted and its two names answered by the
# stand-in. The cell's tunnel listener is the socket in its own folder of
# mode 0700. RELAY_IP is the stand-in's address, which the client's names
# answer too; the link the service gave the cell is written to LINK_FILE.
RELAY_IP=""
LINK_FILE=""
link_cell() {
  local cell="$1" name
  mkdir -m 0700 "$cell/link" "$cell/link-state"
  for name in CYFR_LINK_KEY CYFR_LINK_SECRET; do
    [ -n "$(cell_value "$cell" "$name")" ] || fail "the first run minted no $name for $cell"
    LOG_SECRETS+=("$(cell_value "$cell" "$name")")
  done
  identity_env "$cell" CYFR_LINK on
  identity_env "$cell" CYFR_LINK_SOCKET "$cell/link/endpoint.sock"
}
# The relay network's interfaces on this host, its bridge and the stand-in's
# port, each holding its IPv6 link-local address, none of them still
# tentative, or with IPv6 off. The kernel gives each its address a second or
# two after the stand-in joins (duplicate address detection), and the
# client runs on this host's network, where Chromium fails a load in flight
# as an address comes (ERR_NETWORK_CHANGED): so nothing of the client
# starts before these have settled.
relay_settled() {
  local bridge dev ports i settled
  bridge="br-$(docker network inspect -f '{{.Id}}' "$CELLS-relay" | cut -c1-12)"
  ip link show dev "$bridge" >/dev/null 2>&1 || fail "the relay network has no bridge $bridge on this host"
  for i in $(seq 300); do
    ports="$(ip -o link show master "$bridge" | awk -F': ' '{sub(/@.*/, "", $2); print $2}')"
    settled="$([ -n "$ports" ] && echo 1)"
    for dev in "$bridge" $ports; do
      [ "$(cat "/proc/sys/net/ipv6/conf/$dev/disable_ipv6" 2>/dev/null)" != 1 ] || continue
      if [ -z "$(ip -6 -o addr show dev "$dev" scope link)" ] || [ -n "$(ip -6 -o addr show dev "$dev" tentative)" ]; then settled=""; fi
    done
    [ -z "$settled" ] || return 0
    [ "$i" -lt 300 ] || fail "the relay network's interfaces held no settled link-local address within 30 s"
    sleep 0.1 # sleep-ok: polls the kernel's address detection, which no event here announces
  done
}
link_start() {
  local cell="$1" i
  mkdir -p "$WORK/relay" "$WORK/bin"
  (cd "$ROOT/tests/link-proof" && CGO_ENABLED=0 go build -o "$WORK/bin/link-proof" .) ||
    fail "the link proof's program could not be built"
  docker network create "$CELLS-relay" >/dev/null
  docker run -d --name "$CELLS-relay-standin" --network "$CELLS-relay" --user "$(id -u):$(id -g)" \
    -v "$WORK/bin/link-proof:/link-proof:ro" -v "$WORK/relay:/relay" --entrypoint /link-proof "$IMAGE" \
    relay --out /relay --names tailcat.dev,relay.link-proof.test --region 974 --next 975 >/dev/null
  for i in $(seq 60); do
    docker logs "$CELLS-relay-standin" 2>&1 | grep -qx serving && break
    [ "$i" -lt 60 ] || fail "the relay stand-in did not serve within 30 s"
    sleep 0.5 # sleep-ok: polls the stand-in's one line, which no event announces
  done
  RELAY_IP="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$CELLS-relay\").IPAddress}}" "$CELLS-relay-standin")"
  [[ "$RELAY_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "the relay stand-in has no address"
  relay_settled
  cp "$WORK/relay/ca.pem" "$FIXTURE/relay.pem"
  docker run -d --name "$CELLS-link" --network host --user "$(id -u):$(id -g)" \
    --add-host "tailcat.dev:$RELAY_IP" --add-host "relay.link-proof.test:$RELAY_IP" \
    -v "$WORK:$WORK" -v "$cell/link-state:/var/lib/cyfr-link" -v "$WORK/relay/ca.pem:/run/link-proof/ca.pem:ro" \
    -e SSL_CERT_FILE=/run/link-proof/ca.pem -e SSL_CERT_DIR=/run/link-proof -e TS_DEBUG_OMIT_LOCAL_ADDRS=true \
    -e "CYFR_LINK_KEY=$(cell_value "$cell" CYFR_LINK_KEY)" -e "CYFR_LINK_SECRET=$(cell_value "$cell" CYFR_LINK_SECRET)" \
    -e "CYFR_LINK_SOCKET=$cell/link/endpoint.sock" -e "CYFR_PORT=$(cell_port "$cell")" \
    --entrypoint /usr/local/bin/cyfr-link "$IMAGE" >/dev/null
  # The link the cell holds for its one open CYFR once the service's
  # control channel is open (Sanctum.Link.link/1), the release's own
  # answer: its one line in the form of a link, as the release's remote
  # shell prints lines of its own before it (a socket library's warning).
  LINK_FILE="$WORK/link.txt"
  local held
  for i in $(seq 60); do
    held="$(cell_cyfr "$cell" rpc 'IO.puts("LINK=" <> (case Cyfr.Instances.open_instances() do [instance] -> Sanctum.Link.link(instance); _ -> nil end || ""))' 2>/dev/null | sed -n 's|^LINK=\(cyfr://link/1/\)|\1|p')" || true
    [ "$(printf '%s' "$held" | grep -c .)" -eq 1 ] && break
    [ "$i" -lt 60 ] || { docker logs "$CELLS-link" 2>&1 | tail -n 20 >&2; fail "the cell held no link within 60 s"; }
    sleep 1 # sleep-ok: polls the release's own answer, which no event announces
  done
  printf '%s\n' "$held" >"$LINK_FILE"
  LOG_SECRETS+=("$held")
  printf '%s %s\n' "$(cell_value "$cell" CYFR_LINK_PUBLIC)" "$(cell_port "$cell")" >"$LINK_FILE.public"
}

step "the run's authority, the account service and the CYFR ($SHAPE), from $IMAGE"
browser_authority
X="$WORK/x"
SETUP_TOKEN="$(openssl rand -hex 32)"
LOG_SECRETS+=("$SETUP_TOKEN")
browser_home "$X" x.test
identity_directory x.test
SECOND_SETUP_TOKEN=""
if [ "$SHAPE" = pair ]; then
  B="$WORK/b"
  browser_home "$B" b.test
  identity_directory b.test
  # The run's two front addresses are x.test's and b.test's, so dir.test's
  # front stands on Docker's default bridge gateway, as box/box.sh's does.
  gateway="$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}')"
  [[ "$gateway" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Docker's default bridge has no IPv4 gateway"
  identity_directory dir.test 9443 "$gateway"
else
  identity_directory dir.test
fi
for cell in "$X" ${B:+"$B"}; do
  identity_reaches_directory "$cell" dir.test
  identity_env "$cell" CYFR_REGISTRY_URL dir.test
done
identity_env "$X" CYFR_SETUP_TOKEN "$SETUP_TOKEN"
if [ "$SHAPE" = link ]; then link_cell "$X"; fi
if [ "$SHAPE" = pair ]; then
  SECOND_SETUP_TOKEN="$(openssl rand -hex 32)"
  LOG_SECRETS+=("$SECOND_SETUP_TOKEN")
  identity_env "$B" CYFR_SETUP_TOKEN "$SECOND_SETUP_TOKEN"
fi
# The CYFR's worker service, at a port of the run's own where nothing
# listens unless a proof answers its status (media/).
cell_pick_port WORKER_PORT
identity_env "$X" CYFR_LOCUS_RUNTIME_WORKERS "wrk_proof=http://127.0.0.1:$WORKER_PORT"

step "starting them and their fronts"
identity_standin dir.test
for cell in "$X" ${B:+"$B"}; do
  identity_start "$cell"
  identity_front_start "$(basename "$cell").test" "$(cell_proxy_port "$cell")"
done
if [ "$SHAPE" = link ]; then link_start "$X"; fi

# What the script and its proof get: the CYFR's address, its account
# service, the run's authority, the setup token, the worker service's
# port and each front's control address, and in pair the second CYFR's
# address and setup token. The app gets the address alone.
cp "$BROWSER_AUTHORITY/authority.pem" "$FIXTURE/authority.pem"
fronts=()
for host in "${!IDENTITY_FRONTS[@]}"; do fronts+=("$host" "$(identity_front_control "$host")"); done
# The link shape's private address, http://h-<name>.localhost:<port>, the
# name the first 16 characters of the lowercase base32 of the SHA-256 of the
# tunnel public key (internal/link Public.Name; tests/fixtures/link.json).
python3 -I -c 'import base64, hashlib, json, sys; a = sys.argv
def private(f):
  pub, port = open(f).read().split()
  return "http://h-%s.localhost:%s" % (base64.b32encode(hashlib.sha256(bytes.fromhex(pub)).digest()).decode().lower()[:16], port)
json.dump({"home": "https://x.test", "directory": "https://dir.test", "setup_token": a[1],
  "worker_port": int(a[3]), "fronts": dict(zip(a[6::2], a[7::2])),
  **({"second": "https://b.test", "second_setup_token": a[4]} if a[4] else {}),
  **({"link": open(a[5]).readline().strip(), "private": private(a[5] + ".public")} if a[5] else {})}, open(a[2], "w"))' \
  "$SETUP_TOKEN" "$FIXTURE/inputs.json" "$WORKER_PORT" "$SECOND_SETUP_TOKEN" "$LINK_FILE" "${fronts[@]}"
if [ -f "$(dirname "$SCRIPT")/proof.js" ]; then
  node "$HERE/pack.mjs" "$(dirname "$SCRIPT")/proof.js" "$FIXTURE/proof.asar"
fi
chmod -R a+rwX "$FIXTURE"

step "the client: the installed app, with no Docker"
hosts=()
for host in "${!IDENTITY_FRONTS[@]}"; do hosts+=(--add-host "$host:${IDENTITY_FRONTS[$host]}"); done
if [ -n "$RELAY_IP" ]; then hosts+=(--add-host "relay.link-proof.test:$RELAY_IP"); fi
docker rm -f "$CLIENT" >/dev/null 2>&1 || true
docker run -d --name "$CLIENT" --network host --security-opt seccomp=unconfined \
  "${hosts[@]}" \
  -v "$HERE:/proof:ro" -v "$FIXTURE:/fixture" \
  "$CLIENT_IMAGE" sleep infinity >/dev/null
docker exec "$CLIENT" bash /proof/client.sh proof >"$WORK/client.log" 2>&1 || {
  tail -n 40 "$WORK/client.log" >&2
  fail "the client container could not be prepared"
}

step "$NAME"
node "$HERE/scrub-lines.mjs" <"$APP_OUTPUT" >"$APP_LOG" &
SCRUB=$!
docker exec -u proof -e HOME=/home/proof -e "PROOF_SHOTS=${PROOF_SHOTS:-}" -w /home/proof "$CLIENT" \
  bash "/proof/$NAME/run.sh" /opt/cyfr/CYFR https://x.test /fixture
