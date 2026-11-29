#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The link proof: the shipped docker-compose.yml with the link on, from the
# app image built from this tree, as a compose project of its own, and what
# the link promises held from outside its two containers. tailcat.dev is
# stood in for from outside the product (compose.yml beside this file): on
# the link's own network the proof's server answers as tailcat.dev, serving
# https://tailcat.dev/derpmap.json, a relay map of one region, and as that
# region's relay, tailscale.com's DERP server and STUN (`link-proof relay`,
# main.go), under an authority it makes at its start, which the link trusts
# alone (SSL_CERT_FILE and SSL_CERT_DIR); the link is given no setting of
# its own, and its network is internal, so nothing of the run reaches the
# real tailcat.dev or Tailscale's relays. The installations of the CYFR
# application are tailcat clients of the link's own address (`link-proof
# hold`), in a container of the run's on the link network. The person is
# the release proofs' fixture's (tests/release-boot/fixture.exs), whose
# device confirms the person's changes. The steps, each asserting on what
# it made:
#
#   relay        the link fetched its map from the stand-in as a server
#                (Tailcat-Mode: server) and serves on the stand-in's region,
#                and the link it sent the endpoint names that relay
#   socket       the tunnel listener's socket opens to the image's user in
#                cyfr, where a request naming no peer answers 400, and a
#                process of another user, in a container that mounts the
#                socket's volume, is refused it for permission: the
#                directory's owner and mode keep out every user but the
#                image's, which root on the host is not kept from
#   provisional  while no person is set up, a new installation is let
#                through and served /setup, its live socket opens, and the
#                ready path, which exists, and a path that does not answer
#                the same 403
#   setup        the first person set up by the product's own setup
#                admission, a device's hello under the setup token
#                (Sanctum.DeviceUnlock, the fixture's `person`, run in the
#                server by `bin/cyfr rpc`; it asks no account service): the
#                provisional installation's live socket ends, its next
#                request is not served, and the endpoint answers that peer
#                403 from then on
#   unlisted     an installation on no list gets no connection, and the
#                endpoint holds its key as a pending request: the link's
#                admission hook asked, and was refused
#   listed       an installation the person allows onto the device list
#                (the pairing tool's approve, Sanctum.Pairing.approve/2,
#                confirmed by the person's device: the fixture's
#                `confirmed`) is served whatever peer headers it sends; the
#                endpoint answers two headers 400 and another key 403, so
#                each answer it served carried exactly one header, the
#                installation's own
#   removed      once the person removes it (the pairing tool's remove,
#                Sanctum.Pairing.remove/2, confirmed the same way), its open
#                connection stalls or closes, a new one is refused, a new
#                client under its key gets no connection, and the endpoint
#                answers it 403
#
# The project is the run's own: its name, its directory under TMPDIR and
# each container the run starts beside it are named for the run, under
# PROOF_RUN_PREFIX, and cyfr's loopback port is one Docker picks. The
# shipped file fixes the subnets of cyfr's networks, so two runs on one
# Docker daemon meet there, as two Compose proofs do. The project goes
# whole, its volumes with it, with the run's containers and its directory,
# however the run ends; a removal that fails three times fails the run.
#
# Usage: tests/link-proof/run.sh
# LINK_PROOF_IMAGE names the app image (default cyfr:link-proof), which the
# run does not build. Needs docker and go: the command line and the proof's
# program are built here. test.yml's link-proof job runs it on the app
# image its app-image job builds.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
IMAGE="${LINK_PROOF_IMAGE:-cyfr:link-proof}"
# The run's compose calls read no COMPOSE_* setting of the caller's.
for name in $(compgen -e); do
  case "$name" in COMPOSE_*) unset "$name" ;; esac
done
RUN="${PROOF_RUN_PREFIX:-}cyfr-link-proof-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
WORK="${TMPDIR:-/tmp}/$RUN"
CYFR="$WORK/bin/cyfr"
CLIENT="$RUN-client"
OTHER="$RUN-other"
# The stand-in's relay region and its relay's name, as compose.yml gives
# them to `link-proof relay`.
REGION=974
RELAY_HOST=relay.link-proof.test
SOCKET=/run/cyfr-link/endpoint.sock
READY=/api/health/ready
# Learned as the run goes: the endpoint's private address, the first
# person, their session's token, the listed installation's row.
HOSTPORT="" PERSON="" TOKEN="" INSTALL=""

step() { echo; echo "==> $*"; }
ok() { echo "ok: $*"; }
fail() {
  echo "::error::$*" >&2
  exit 1
}

compose() {
  PROOF_APP_IMAGE="$IMAGE" docker compose --project-name "$RUN" --project-directory "$WORK" \
    -f "$WORK/docker-compose.yml" -f "$WORK/docker-compose.override.yml" --profile link "$@"
}

# Runs the command after `$1`, the step's description, until it succeeds,
# at most three times, five seconds apart; answers 1 after the third
# failure, naming it with the project it leaves behind.
cleanup_step() {
  local what="$1" attempt err=""
  shift
  for attempt in 1 2 3; do
    if err="$("$@" 2>&1 >/dev/null)"; then
      return 0
    fi
    [ "$attempt" = 3 ] || sleep 5
  done
  echo "::error::link proof cleanup: $what failed three times, leaving the project $RUN on this host: ${err:0:600}" >&2
  return 1
}

container_gone() {
  docker container inspect "$1" >/dev/null 2>&1 || return 0
  docker rm --force "$1"
}

# The run's containers, the project with its volumes and networks, and
# the run's directory go, however the run ends; a failed run prints the
# containers' last lines first.
cleanup() {
  local code=$? failed="" c
  set +e
  if [ "$code" -ne 0 ] && [ -f "$WORK/docker-compose.override.yml" ]; then
    echo "----- the last lines of the project's and the client's logs -----" >&2
    compose logs --no-color --tail 80 cyfr link standin >&2 2>/dev/null
    docker logs --tail 40 "$CLIENT" >&2 2>/dev/null
  fi
  for c in "$CLIENT" "$OTHER"; do
    cleanup_step "docker rm --force $c" container_gone "$c" || failed=1
  done
  # Nothing of the project exists before its files do.
  if [ -f "$WORK/docker-compose.override.yml" ]; then
    cleanup_step "docker compose down --volumes" compose down --volumes --remove-orphans --timeout 30 || failed=1
  fi
  if [ -d "$WORK" ] && ! rm -rf "$WORK" 2>/dev/null; then
    # The entrypoint gave data/ to the image's user, and the stand-in
    # wrote its authority as root: both are taken back first.
    cleanup_step "taking $WORK back from the containers' users" \
      docker run --rm --name "$RUN-chown" --volume "$WORK:/work" --entrypoint chown "$IMAGE" -R "$(id -u):$(id -g)" /work || failed=1
    cleanup_step "removing $WORK" rm -rf "$WORK" || failed=1
  fi
  if [ -n "$failed" ] && [ "$code" -eq 0 ]; then
    code=1
  fi
  exit "$code"
}

# Waits up to `$2` seconds for `$3...` to succeed, failing the run, naming
# `$1`, when it has not.
await() {
  local what="$1" limit="$2" closes
  shift 2
  closes=$((SECONDS + limit))
  until "$@"; do
    [ "$SECONDS" -lt "$closes" ] || fail "waited $limit s for $what"
    sleep 1
  done
}

# The value of the last `$1=` line of `$2`.
field() { printf '%s\n' "$2" | sed -n "s/^$1=//p" | tail -1; }

# The value .env's last assignment of `$1` holds, or nothing.
env_value() {
  NAME="$1" awk 'index($0, ENVIRON["NAME"] "=") == 1 { value = substr($0, length(ENVIRON["NAME"]) + 2) } END { print value }' "$WORK/.env"
}

# Sets `$1` to `$2` in .env: the first assignment rewritten in place and
# any later one removed, or the line added at the end.
env_set() {
  NAME="$1" VALUE="$2" awk '
    BEGIN { name = ENVIRON["NAME"]; line = name "=" ENVIRON["VALUE"] }
    index($0, name "=") == 1 { if (!done) print line; done = 1; next }
    { print }
    END { if (!done) print line }
  ' "$WORK/.env" >"$WORK/.env.part"
  # Written over the file, not renamed onto it, so .env keeps its mode.
  cat "$WORK/.env.part" >"$WORK/.env"
  rm -f "$WORK/.env.part"
}

# The command line in the project directory, as a person runs it there:
# HOME the run's own, nothing of the caller's environment but PATH and how
# Docker is reached.
cyfr_cli() {
  (
    cd "$WORK" || exit 1
    umask 022
    exec env -i HOME="$WORK/home" PATH="$PATH" LANG=C.UTF-8 TERM=dumb \
      DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}" \
      ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} ${DOCKER_CONTEXT:+DOCKER_CONTEXT="$DOCKER_CONTEXT"} \
      "$CYFR" "$@"
  )
}

# `bin/cyfr rpc` of `$1` in the running cyfr, as the image's user.
# Its error, when it raises, is in its output.
rpc() { compose exec -T -u app cyfr /app/bin/cyfr rpc "$1" </dev/null 2>&1; }

# One command of the release proofs' fixture (tests/release-boot/fixture.exs)
# in the running cyfr, each argument an Elixir string with `\`, `"` and `#`
# escaped: its one JSON answer, or nothing when it raised.
fixture() {
  local args="" arg
  docker cp "$ROOT/tests/release-boot/fixture.exs" "$(compose ps -q cyfr):/tmp/fixture.exs" >/dev/null || return 1
  for arg in "$@"; do
    args="$args\"$(printf '%s' "$arg" | sed 's/[\\"#]/\\&/g')\","
  done
  { rpc "{answer, _} = Code.eval_file(\"/tmp/fixture.exs\"); IO.puts(answer.([${args%,}]))" || true; } |
    sed -n 's/^FIXTURE=//p' | tail -1
}

# The value at the path `$2...` of the JSON document `$1`, or nothing.
json() { python3 -I -c 'import json, sys
v = json.loads(sys.argv[1] or "null")
for k in sys.argv[2:]: v = v.get(k) if isinstance(v, dict) else None
print("" if v is None else v)' "$@"; }

# The status the tunnel listener answers GET `$1` with, asked on its
# socket inside cyfr as the image's user, as the link service asks it,
# with one x-cyfr-link-peer header for each of `$2...`.
through_socket() {
  local path="$1" peer headers=()
  shift
  for peer in "$@"; do headers+=(-H "x-cyfr-link-peer: $peer"); done
  compose exec -T -u app cyfr curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    --unix-socket "$SOCKET" ${headers[@]+"${headers[@]}"} "http://$HOSTPORT$path" </dev/null
}

# One step of the client's hold, its lines printed; a failed step fails the
# run with its last line.
ask() {
  local out status=0
  out="$(docker exec "$CLIENT" /link-proof ask "$@" 2>&1)" || status=$?
  printf '%s\n' "$out" | sed '/^FAIL: /d; s/^/ok: /'
  [ "$status" -eq 0 ] || fail "$(printf '%s\n' "$out" | tail -1)"
}

# A new installation of the client's, named `$1`: its tunnel key in hex.
new_key() {
  local key
  key="$(docker exec "$CLIENT" /link-proof ask key "name=$1")" || fail "the client made no installation $1: $key"
  [[ $key =~ ^[0-9a-f]{64}$ ]] || fail "the client's installation $1 has no key: $key"
  printf '%s\n' "$key"
}

served() { [[ $1 =~ ^[23][0-9][0-9]$ ]]; }

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -m 700 "$WORK"

# ---------------------------------------------------------------------------

step "the proof's program is built from the tailcat and tailscale.com apps/codex pins"
pinned() { awk -v m="$1" '($1 == m && $2 ~ /^v/) { print $2 } ($1 == "require" && $2 == m) { print $3 }' "$2"; }
for module in github.com/tailscale/tailcat tailscale.com; do
  want="$(pinned "$module" "$ROOT/apps/codex/go.mod")"
  got="$(pinned "$module" "$HERE/go.mod")"
  [ -n "$want" ] || fail "apps/codex/go.mod requires no $module"
  [ "$got" = "$want" ] || fail "tests/link-proof/go.mod requires $module ${got:-not at all}, apps/codex/go.mod $want: set it to $want"
  ok "$module $want"
done

step "the command line and the proof's program, built from this tree"
mkdir -p "$WORK/bin" "$WORK/home" "$WORK/relay"
chmod 755 "$WORK/relay"
(cd "$ROOT/apps/codex" && CGO_ENABLED=0 go build -mod=readonly -o "$CYFR" .) || fail "the command line did not build"
case "$(docker version --format '{{.Server.Arch}}')" in
  amd64 | x86_64) goarch=amd64 ;;
  arm64 | aarch64) goarch=arm64 ;;
  *) fail "the proof's program is not built for this Docker host's architecture" ;;
esac
# With the build tags the image builds cyfr-link with (Dockerfile).
(cd "$HERE" && go mod download github.com/tailscale/tailcat) || fail "tailcat did not download"
tags="$(cat "$(cd "$HERE" && go list -m -f '{{.Dir}}' github.com/tailscale/tailcat)/build-tags.txt")"
(cd "$HERE" && CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" go build -mod=readonly -trimpath -tags "$tags" -o "$WORK/bin/link-proof" .) ||
  fail "the proof's program did not build"
chmod 755 "$WORK/bin/link-proof"
ok "built $CYFR and $WORK/bin/link-proof"

step "the project's directory: the shipped file, the overlay, and the .env cyfr init writes, the link on"
cp "$ROOT/docker-compose.yml" "$WORK/docker-compose.yml"
cp "$HERE/compose.yml" "$WORK/docker-compose.override.yml"
# The person's, as the scaffold's: a folder the compose file binds that is
# not there is made by Docker as root at the first start.
cp -R "$ROOT/seed/aqua" "$WORK/aqua"
cp "$ROOT/apps/locus/keeper/seccomp/keeper.json" "$WORK/keeper.seccomp.json"
cp "$ROOT/apps/locus/keeper/seccomp/container.json" "$WORK/container.seccomp.json"
cp "$ROOT/.env.example" "$WORK/.env.example"
cyfr_cli init --no-interactive --no-pull </dev/null >"$WORK/init.log" 2>&1 || fail "cyfr init failed: $(tail -n 30 "$WORK/init.log")"
[ -f "$WORK/.env" ] || fail "cyfr init wrote no .env"
# The link on, and a registry, its OCI host and a directory at an address
# this deployment's egress refuses, so nothing of the run reaches cyfr.run.
env_set CYFR_LINK on
env_set CYFR_REGISTRY_URL 127.0.0.1:9
env_set CYFR_OCI_REGISTRY_URL 127.0.0.1:9
env_set CYFR_DIRECTORY_URL http://127.0.0.1:9
env_set CYFR_AUTO_MIGRATE on
env_set CYFR_LOCUS_BUILDS_KEY ""
env_set PROOF_APP_IMAGE "$IMAGE"
PORT="$(env_value CYFR_PORT)"
PORT="${PORT:-4000}"
[ -n "$(env_value CYFR_LINK_KEY)" ] && [ -n "$(env_value CYFR_LINK_SECRET)" ] || fail "cyfr init minted no tunnel key or control secret"
ok "wrote $WORK/.env: CYFR_BROWSER=$(env_value CYFR_BROWSER), CYFR_LINK=on, the tunnel key and control secret minted"

step "the stand-in for tailcat.dev, then cyfr and the link, started by cyfr up"
compose up -d standin >"$WORK/up.log" 2>&1 || fail "the stand-in did not start: $(tail -n 20 "$WORK/up.log")"
# Each reads a container's log whole before it matches, so no early exit
# of the match fails the pipe.
logged() { local logs; logs="$("$@" 2>/dev/null)" && grep -q "$LOGGED" <<<"$logs"; }
standin_serves() { LOGGED='^serving$' logged compose logs --no-log-prefix standin && [ -s "$WORK/relay/ca.pem" ]; }
await "the stand-in to serve" 60 standin_serves
# cyfr up starts the rest, waits for the link and prints it, the setup
# link while no one is set up. Its output holds the link and its QR code,
# which carry the pre-shared key: a failure prints neither.
cyfr_cli up </dev/null >"$WORK/up.log" 2>&1 ||
  fail "cyfr up failed: $(grep -v -e 'cyfr://' -e '[█▀▄]' "$WORK/up.log" | tail -n 20)"
grep -q "paste this setup link: cyfr://link/1/$PORT/tc" "$WORK/up.log" ||
  fail "cyfr up printed no setup link: $(grep -v -e 'cyfr://' -e '[█▀▄]' "$WORK/up.log" | tail -n 20)"
link_serves() { LOGGED='^CYFR_LINK_REGION=' logged compose logs --no-log-prefix link; }
await "the link to serve" 90 link_serves
link_held() { [ -n "$(field LINK "$(rpc 'IO.puts("LINK=" <> (Sanctum.Link.link() || ""))' 2>/dev/null)")" ]; }
await "the endpoint to hold the link the link service sent" 90 link_held
ok "cyfr up started the project and printed the setup link, the link serves, and its control channel is open"

step "region: the relay region the link chose is kept in .env and held by the link's container"
kept="$(env_value CYFR_LINK_REGION)"
[ "$kept" = "$REGION" ] || fail ".env keeps the relay region ${kept:-none}, not the stand-in's $REGION"
# Docker restarts a container with the environment it was made with, so
# the container itself must hold the region for no restart to probe again.
held="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$(compose ps -q link)" | sed -n 's/^CYFR_LINK_REGION=//p')" ||
  fail "the link's container does not read"
[ "$held" = "$REGION" ] || fail "the link's container was made with CYFR_LINK_REGION=${held:-}, not the region .env keeps, $REGION"
ok ".env keeps CYFR_LINK_REGION=$REGION, and the link's container was made with it"

step "relay: the link's map and relay are the stand-in's"
maps="$(compose logs --no-log-prefix standin | grep '^map ' || true)"
asked="$(printf '%s\n' "$maps" | grep -cx 'map GET tailcat.dev Tailcat-Mode="server"' || true)"
[ "$asked" -ge 1 ] || fail "the stand-in served no map to a GET of https://tailcat.dev/derpmap.json with Tailcat-Mode: server: ${maps:-none}"
[ "$(printf '%s\n' "$maps" | grep -c . || true)" = "$asked" ] || fail "the stand-in served a map asked otherwise: $maps"
ok "the stand-in served https://tailcat.dev/derpmap.json $asked time(s), each a GET with Tailcat-Mode: server"
region="$(compose logs --no-log-prefix link | sed -n 's/^CYFR_LINK_REGION=//p' | tail -1)"
[ "$region" = "$REGION" ] || fail "the link serves on relay region ${region:-none}, not the stand-in's $REGION"
ok "the link serves on the stand-in's relay region, CYFR_LINK_REGION=$region"
out="$(rpc 'IO.puts("LINK=" <> (Sanctum.Link.link() || "")); IO.puts("ADDRESS=" <> Sanctum.private_address())')" ||
  fail "the endpoint named no link or private address: $out"
link="$(field LINK "$out")"
address="$(field ADDRESS "$out")"
HOSTPORT="${address#http://}"
[[ $link == "cyfr://link/1/$PORT/tc"* ]] || fail "the link the endpoint holds is not a link to port $PORT"
[[ $address == http://* ]] && [ -n "$HOSTPORT" ] || fail "the endpoint has no private address: $out"
# The link carries the pre-shared key: it goes to the client's file alone.
(umask 077 && printf '%s\n' "$link" >"$WORK/link.txt")
docker run -d --name "$CLIENT" --network "${RUN}_link" \
  -v "$WORK/bin/link-proof:/link-proof:ro" -v "$WORK/relay/ca.pem:/run/link-proof/ca.pem:ro" \
  -v "$WORK/link.txt:/link.txt:ro" -e SSL_CERT_FILE=/run/link-proof/ca.pem -e SSL_CERT_DIR=/run/link-proof \
  --entrypoint /link-proof "$IMAGE" hold --link /link.txt --host "$HOSTPORT" >/dev/null ||
  fail "the client did not start"
client_holds() { LOGGED='^holding$' logged docker logs "$CLIENT"; }
await "the client to hold" 30 client_holds
relay="$(docker exec "$CLIENT" /link-proof ask relay)" || fail "the client read no relay from the link: $relay"
[ "$relay" = "region=$REGION host=$RELAY_HOST port=443" ] || fail "the link's address names the relay $relay, not the stand-in's"
ok "the link names the stand-in's relay, $RELAY_HOST:443 in region $REGION, in its own address"

step "socket: the tunnel listener's socket opens to the two containers' user alone"
status="$(through_socket "$READY")" || fail "the image's user in cyfr could not ask the tunnel listener's socket: $status"
[ "$status" = 400 ] || fail "the tunnel listener answered a request naming no peer $status, not 400"
ok "the image's user in cyfr opens $SOCKET, and a request naming no peer answers 400"
# The project's own volume, so the run makes none in its place.
docker volume inspect "${RUN}_link-socket" >/dev/null 2>&1 || fail "the project has no volume ${RUN}_link-socket"
app_uid="$(docker run --rm --name "$RUN-uid" --entrypoint id "$IMAGE" -u app)" || fail "the image has no user app"
other_uid=4242
[ "$app_uid" != "$other_uid" ] || other_uid=4243
status=0
out="$(docker run --rm --name "$OTHER" --network none --user "$other_uid:$other_uid" \
  -v "${RUN}_link-socket:/run/cyfr-link" -v "$WORK/bin/link-proof:/link-proof:ro" \
  --entrypoint /link-proof "$IMAGE" dial "$SOCKET" 2>&1)" || status=$?
[ "$status" = 3 ] || fail "a container of user $other_uid with the socket's volume mounted was not refused for permission (exit $status): $out"
ok "a container of user $other_uid, not the image's user ($app_uid), with the socket's volume mounted: $out"

step "provisional: while no person is set up, a new installation is served the setup surface alone"
claim="$(field SETUP "$(rpc 'IO.puts("SETUP=" <> inspect(Arca.InstallationClaims.setup(Prima.Actor.system())))')")"
[ "$claim" = "{:ok, :first}" ] || fail "the installation is not waiting for its first person: ${claim:-no answer}"
P="$(new_key provisional)"
ask provisional name=provisional
status="$(through_socket /setup "$P")" || fail "the tunnel listener's socket did not answer: $status"
served "$status" || fail "the endpoint answered the provisional key's GET /setup $status"
ok "the endpoint answers the provisional key's GET /setup $status on its socket"

step "setup: the first person, set up by a device's hello under the setup token, ends what was provisional"
ask open name=provisional
out="$(fixture person link-proof)"
PERSON="$(json "$out" user_id)"
TOKEN="$(json "$out" token)"
# The answer holds the session's token: a failure does not print it.
[ -n "$PERSON" ] && [ -n "$TOKEN" ] || fail "the setup admission made no person and session: the fixture answered ${out:+what has neither}${out:-nothing}"
ok "the first person $PERSON is set up under the setup token, with a session of theirs"
ask ended name=provisional
status="$(through_socket /setup "$P")" || fail "the tunnel listener's socket did not answer: $status"
[ "$status" = 403 ] || fail "the endpoint answered the once provisional key's GET /setup $status after setup, not 403"
ok "the endpoint answers the once provisional key's GET /setup 403 on its socket"

step "unlisted: an installation on no list gets no connection"
U="$(new_key unlisted)"
ask unlisted name=unlisted
pending="$(field PENDING "$(rpc "
case Sanctum.Link.resolve(Sanctum.Link.code(\"$U\").code) do
  {:ok, \"$U\"} -> IO.puts(\"PENDING=yes\")
  other -> IO.puts(\"PENDING=\" <> inspect(other))
end")")"
[ "$pending" = yes ] || fail "the endpoint holds no pending request for the unlisted key: ${pending:-no answer}"
ok "the endpoint holds the unlisted key as a pending request: the link's admission hook asked, and was refused"

step "listed: an installation on the device list is served, under exactly one peer header, its own"
L="$(new_key listed)"
out="$(fixture confirmed "$TOKEN" pairing "{\"action\":\"approve\",\"request\":\"cyfr-join/1/$L\"}")"
INSTALL="$(json "$out" ok client_id)"
[ -n "$INSTALL" ] && [ "$(json "$out" ok standing)" = active ] || fail "the listed key was not allowed onto the device list: ${out:-the fixture raised}"
ok "the person allowed the listed key onto their device list, confirmed by their device: the install row $INSTALL"
ask listed name=listed "forged=$U"
for peers in "$L $L" "$U"; do
  # shellcheck disable=SC2086 # each word is one header's key
  status="$(through_socket "$READY" $peers)" || fail "the tunnel listener's socket did not answer: $status"
  case "$peers" in
    "$U") want=403 what="the unlisted key's one header" ;;
    *) want=400 what="two headers of the listed key" ;;
  esac
  [ "$status" = "$want" ] || fail "the endpoint answered $what $status on its socket, not $want"
  ok "the endpoint answers $what $want on its socket, so the link sent each request above exactly the listed key's"
done

step "removed: the removed installation is cut off"
out="$(fixture confirmed "$TOKEN" pairing "{\"action\":\"remove\",\"client_id\":\"$INSTALL\"}")"
[ "$(json "$out" ok client_id)" = "$INSTALL" ] && [ "$(json "$out" ok standing)" = removed ] ||
  fail "the install row $INSTALL was not removed: ${out:-the fixture raised}"
ok "the person removed the install row $INSTALL, confirmed by their device"
ask removed name=listed
status="$(through_socket "$READY" "$L")" || fail "the tunnel listener's socket did not answer: $status"
[ "$status" = 403 ] || fail "the endpoint answered the removed key $status, not 403"
ok "the endpoint answers the removed key 403 on its socket"

step "every step held"
