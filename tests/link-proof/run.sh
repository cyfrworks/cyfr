#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The link proof: the shipped docker-compose.yml with the link on, from the
# app image built from this tree, as a compose project of its own, and what
# the link promises held from outside its two containers. tailcat.dev is
# stood in for from outside the product (compose.yml beside this file): on
# the link's own network the proof's server answers as tailcat.dev, serving
# https://tailcat.dev/derpmap.json, a relay map of one region (and, at
# the last step, of a second beside it), and as that region's relay, tailscale.com's DERP server and STUN (`link-proof relay`,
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
#   region       the relay region the link chose, the stand-in's, is kept
#                in the link service's own volume
#   relay        the link fetched its map from the stand-in as a server
#                (Tailcat-Mode: server), and the link it sent the endpoint
#                names the stand-in's relay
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
#                connection closes and never stalls, a new one carries
#                nothing and, within seconds, is refused, a new client under
#                its key gets no connection from then on, and the endpoint
#                answers it 403
#   kept         once the stand-in's map offers a second region, which a
#                start that chooses its region takes and whose node the
#                link would then name, the link service started again, and
#                then made again with its volume kept, serves on its kept
#                region, and the endpoint holds the link it held before
#   restored     cyfr backup's snapshot holds the kept region; with cyfr
#                and the link stopped, the link's container gone and its
#                volume removed, as on another machine, cyfr restore puts
#                the region back through a one-off run of the link service
#                (its user, its seccomp profile, its read-only root, a
#                volume compose makes anew), and the link service, which
#                would now choose the second region, serves on the kept
#                one: the endpoint holds the link it held before
#
# The project is the run's own: its name, its directory under TMPDIR and
# each container the run starts beside it are named for the run, under
# PROOF_RUN_PREFIX, and cyfr's loopback port is one Docker picks. The
# shipped file fixes the subnets of cyfr's networks, so two runs on one
# Docker daemon meet there, as two Compose proofs do. The project goes
# whole, its volumes with it, with the run's containers and its directory,
# however the run ends; a removal that fails three times fails the run.
#
# Usage: [RELEASE_BOOT_STACK=v2] tests/link-proof/run.sh
# LINK_PROOF_IMAGE names the app image (default cyfrd:ci under
# RELEASE_BOOT_STACK=v2, cyfr:link-proof otherwise), which the run does not
# build. Needs docker and go (and node + python3 on V2): the command line and
# the proof's program are built here.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
STACK="${RELEASE_BOOT_STACK:-v1}"
case "$STACK" in
  v1 | v2) ;;
  *)
    echo "::error::RELEASE_BOOT_STACK must be unset, 'v1', or 'v2' (got '$STACK')" >&2
    exit 2
    ;;
esac
if [ "$STACK" = v2 ]; then
  IMAGE="${LINK_PROOF_IMAGE:-cyfrd:ci}"
  LOCUS_IMAGE="${LINK_PROOF_LOCUS_IMAGE:-debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0}"
else
  IMAGE="${LINK_PROOF_IMAGE:-cyfr:link-proof}"
  LOCUS_IMAGE=""
fi
# The run's compose calls read no COMPOSE_* setting of the caller's.
for name in $(compgen -e); do
  case "$name" in COMPOSE_*) unset "$name" ;; esac
done
RUN="${PROOF_RUN_PREFIX:-}cyfr-link-proof-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
WORK="${TMPDIR:-/tmp}/$RUN"
CYFR="$WORK/bin/cyfr"
CLIENT="$RUN-client"
OTHER="$RUN-other"
# The stand-in's relay region, the region its map adds at the last step,
# and its relay's name, as compose.yml gives them to `link-proof relay`.
REGION=974
NEXT=975
RELAY_HOST=relay.link-proof.test
SOCKET=/run/cyfr-link/endpoint.sock
READY=/api/health/ready
# Learned as the run goes: the endpoint's private address, the first
# person, their session's token, the listed installation's row.
HOSTPORT="" PERSON="" TOKEN="" INSTALL=""
DIR_PID="" DIR_PORT="" GATEWAY="" SETUP_TOKEN=""

redact_text() {
  python3 -I -c '
import re, sys
text = sys.stdin.buffer.read().decode("utf-8", "replace")
text = re.sub(r"/setup#[0-9a-f]{64}", "/setup#<redacted>", text)
text = re.sub(r"cyfr://\S+", "cyfr://<redacted>", text)
text = re.sub(r"(?im)^([ \t]*(?:set-cookie|cookie)[ \t]*:).*$", r"\1 <redacted>", text)
text = re.sub(r"((?:__Host-)?cyfr_session=)[^;\s\"\x27&,}]+", r"\1<redacted>", text)
for secret in sys.argv[1:]:
    if secret:
        text = text.replace(secret, "<redacted>")
lines = [line for line in text.splitlines(True) if not any(ch in line for ch in "█▀▄")]
sys.stdout.write("".join(lines))
' "${TOKEN:-}" "${SETUP_TOKEN:-}"
}

step() { echo; echo "==> $*"; }
ok() { echo "ok: $*"; }
fail() {
  echo "::error::$(printf '%s' "$*" | redact_text)" >&2
  exit 1
}

compose() {
  PROOF_APP_IMAGE="$IMAGE" PROOF_LOCUS_IMAGE="$LOCUS_IMAGE" PROOF_GATEWAY="$GATEWAY" \
    docker compose --project-name "$RUN" --project-directory "$WORK" \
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
  local shown="$err"
  [ "$STACK" != v2 ] || shown="$(printf '%s' "$shown" | redact_text)"
  echo "::error::link proof cleanup: $what failed three times, leaving the project $RUN on this host: ${shown:0:600}" >&2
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
  local code=$? failed="" c helper
  set +e
  if [ "$code" -ne 0 ] && [ -f "$WORK/docker-compose.override.yml" ]; then
    echo "----- the last lines of the project's and the client's logs -----" >&2
    if [ "$STACK" = v2 ]; then
      compose logs --no-color --tail 80 cyfrd teller link standin 2>/dev/null | redact_text >&2 || true
      docker logs --tail 40 "$CLIENT" 2>/dev/null | redact_text >&2 || true
    else
      compose logs --no-color --tail 80 cyfr link standin >&2 2>/dev/null
      docker logs --tail 40 "$CLIENT" >&2 2>/dev/null
    fi
  fi
  if [ -n "$DIR_PID" ]; then
    kill "$DIR_PID" 2>/dev/null || true
    wait "$DIR_PID" 2>/dev/null || true
  fi
  for c in "$CLIENT" "$OTHER"; do
    cleanup_step "docker rm --force $c" container_gone "$c" || failed=1
  done
  # Nothing of the project exists before its files do.
  if [ -f "$WORK/docker-compose.override.yml" ]; then
    cleanup_step "docker compose down --volumes" compose down --volumes --remove-orphans --timeout 30 || failed=1
  fi
  if [ -d "$WORK" ] && ! rm -rf "$WORK" 2>/dev/null; then
    helper="$IMAGE"
    [ "$STACK" != v2 ] || helper="$LOCUS_IMAGE"
    # The entrypoint gave data/ to the image's user, and the stand-in
    # wrote its authority as root: both are taken back first.
    cleanup_step "taking $WORK back from the containers' users" \
      docker run --rm --name "$RUN-chown" --volume "$WORK:/work" --entrypoint chown "$helper" -R "$(id -u):$(id -g)" /work || failed=1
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

# The command line as a person runs it, CYFR's folder the project's
# (CYFR_FOLDER): HOME the run's own, nothing of the caller's environment
# but PATH and how Docker is reached.
cyfr_cli() {
  (
    umask 022
    exec env -i CYFR_FOLDER="$WORK" HOME="$WORK/home" PATH="$PATH" LANG=C.UTF-8 TERM=dumb \
      PROOF_APP_IMAGE="$IMAGE" PROOF_LOCUS_IMAGE="$LOCUS_IMAGE" PROOF_GATEWAY="$GATEWAY" \
      DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}" \
      ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} ${DOCKER_CONTEXT:+DOCKER_CONTEXT="$DOCKER_CONTEXT"} \
      "$CYFR" "$@"
  )
}

# V2 helpers: reading the link text via `cyfrd admin`, probing the tunnel
# socket through link-proof's static Go client, and inspecting the link-state
# volume through the helper image (cyfrd and link are FROM scratch).
v2_held_link() {
  field CYFR_LINK_TEXT "$(compose exec -T cyfrd /usr/local/bin/cyfrd admin link-text --description /srv/cyfr/home/home.json </dev/null 2>/dev/null || true)"
}

v2_one_off_name() {
  printf '%s-%s-%s\n' "$RUN" "$1" "$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
}

v2_region_exec() {
  docker run --rm --name "$(v2_one_off_name region)" --network none -v "${RUN}_link-state:/var/lib/cyfr-link:ro" "$LOCUS_IMAGE" "$@"
}

v2_person() {
  node "$HERE/v2_person.mjs"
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
  local path="$1" peer headers=() peer_args=()
  shift
  if [ "$STACK" = v2 ]; then
    for peer in "$@"; do peer_args+=(--peer "$peer"); done
    docker run --rm --name "$(v2_one_off_name probe)" --network none --user 10001:10001 \
      -v "${RUN}_link-socket:/run/cyfr-link" -v "$WORK/bin/link-proof:/link-proof:ro" \
      --entrypoint /link-proof "$IMAGE" probe --socket "$SOCKET" --host "$HOSTPORT" --path "$path" \
      ${peer_args[@]+"${peer_args[@]}"}
    return
  fi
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
if [ "$STACK" = v2 ]; then
  docker image inspect "$LOCUS_IMAGE" >/dev/null 2>&1 || "$ROOT/scripts/ci/retry.sh" docker pull --quiet "$LOCUS_IMAGE" >/dev/null
  (cd "$ROOT/apps/codex" && CGO_ENABLED=0 go build -mod=readonly -tags cyfr_v2 -o "$CYFR" .) || fail "the V2 command line did not build"
else
  (cd "$ROOT/apps/codex" && CGO_ENABLED=0 go build -mod=readonly -o "$CYFR" .) || fail "the command line did not build"
fi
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

step "the project's directory: the .env cyfr up's first run writes, the shipped file and the overlay, the link on"
if [ "$STACK" = v2 ]; then
  PROOF_NET="$(python3 -I - <<'PY'
import ipaddress, subprocess
ids = subprocess.check_output(["docker", "network", "ls", "-q"], text=True).split()
used_nets = []
if ids:
    raw = subprocess.check_output(
        ["docker", "network", "inspect", *ids, "--format", "{{range .IPAM.Config}}{{.Subnet}} {{end}}"],
        text=True, stderr=subprocess.DEVNULL,
    )
    for token in raw.split():
        try:
            used_nets.append(ipaddress.ip_network(token, strict=False))
        except ValueError:
            pass
for octet in range(241, 255):
    cand = ipaddress.ip_network(f"172.16.{octet}.0/24")
    if not any(net.version == 4 and net.overlaps(cand) for net in used_nets):
        print(f"172.16.{octet}")
        raise SystemExit(0)
raise SystemExit("no free 172.16.241-254 subnet")
PY
)"
  GATEWAY="${PROOF_NET}.129"
  DIR_PORT="$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  PORT="$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  # Bind 0.0.0.0 so both the host helper (127.0.0.1, required by accounts.mjs)
  # and cyfrd (via the compose network gateway ${PROOF_NET}.129) reach dir.test.
  python3 -I "$ROOT/tests/registry-stand-in/standin.py" \
    --address 0.0.0.0 --port "$DIR_PORT" --origin "http://dir.test:$DIR_PORT" \
    --state "$WORK/dir.state.json" --ready-file "$WORK/dir.ready" >"$WORK/dir.log" 2>&1 &
  DIR_PID=$!
  dir_ready() { [ -s "$WORK/dir.ready" ]; }
  await "the local directory stand-in to listen" 30 dir_ready

  cp "$ROOT/apps/locus/keeper/seccomp/keeper.json" "$WORK/keeper.seccomp.json"
  cp "$ROOT/apps/locus/keeper/seccomp/container.json" "$WORK/container.seccomp.json"
  cp "$ROOT/deploy/v2/.env.example" "$WORK/.env.example"
  # The first run before the compose file is there writes .env with fresh keys.
  cyfr_cli up --no-interactive --no-pull </dev/null >"$WORK/init.log" 2>&1 || fail "cyfr up's first run failed: $(tail -n 30 "$WORK/init.log")"
  [ -f "$WORK/.env" ] || fail "cyfr up's first run wrote no .env"
  # Materialize deploy/v2/docker-compose.yml as scaffold.sh does (seccomp paths,
  # no dev-only project name, no locus profile gate).
  python3 -I - "$ROOT/deploy/v2/docker-compose.yml" "$WORK/docker-compose.yml" "$PROOF_NET" <<'PY'
import sys
with open(sys.argv[1], encoding="utf-8") as src, open(sys.argv[2], "w", encoding="utf-8") as dst:
    for line in src:
        if line in ("name: cyfr-v2\n", '    profiles: ["locus"]\n'):
            continue
        line = line.replace("seccomp=../../apps/locus/keeper/seccomp/container.json", "seccomp=./container.seccomp.json")
        line = line.replace("seccomp=../../apps/locus/keeper/seccomp/keeper.json", "seccomp=./keeper.seccomp.json")
        line = line.replace("${CYFR_NET:-172.16.241}", sys.argv[3])
        line = line.replace("${CYFRD_IMAGE:?names the image, which docker build -f Dockerfile.cyfrd makes}", "${PROOF_APP_IMAGE:?set PROOF_APP_IMAGE}")
        dst.write(line)
PY
  cp "$HERE/compose.v2.yml" "$WORK/docker-compose.override.yml"
  env_set CYFR_PORT "$PORT"
  env_set CYFR_LINK on
  env_set CYFR_DIRECTORY_URL "http://dir.test:$DIR_PORT"
  env_set CYFR_PRIVATE_EGRESS_TARGETS "dir.test"
  env_set CYFR_LOCUS_BUILDS_KEY ""
  env_set CYFR_LOCUS_BACKENDS_KEY ""
  env_set PROOF_APP_IMAGE "$IMAGE"
  env_set PROOF_LOCUS_IMAGE "$LOCUS_IMAGE"
  env_set PROOF_GATEWAY "$GATEWAY"
  [ -n "$(env_value CYFR_LINK_KEY)" ] && [ -n "$(env_value CYFR_LINK_SECRET)" ] || fail "cyfr up's first run minted no tunnel key or control secret"
  ok "wrote $WORK/.env (V2): CYFR_PORT=$PORT, CYFR_BROWSER=$(env_value CYFR_BROWSER), CYFR_LINK=on, the tunnel key and control secret minted"

  step "the stand-in for tailcat.dev, then cyfrd, teller and link, started by cyfr up"
  compose up -d standin >"$WORK/up.log" 2>&1 || fail "the stand-in did not start: $(tail -n 20 "$WORK/up.log")"
  logged() { local logs; logs="$("$@" 2>/dev/null)" && grep -q "$LOGGED" <<<"$logs"; }
  standin_serves() { LOGGED='^serving$' logged compose logs --no-log-prefix standin && [ -s "$WORK/relay/ca.pem" ]; }
  await "the stand-in to serve" 60 standin_serves
  cyfr_cli up --no-pull </dev/null >"$WORK/up.log" 2>&1 ||
    fail "cyfr up failed: $(grep -v -e 'cyfr://' -e '[█▀▄]' -e '/setup#' "$WORK/up.log" | tail -n 30)"
  setup_line="$(grep -m1 -oE "http://localhost:${PORT}/setup#[0-9a-f]{64}" "$WORK/up.log" || true)"
  [ -n "$setup_line" ] || fail "cyfr up printed no V2 setup link for http://localhost:${PORT}/setup#<64-hex>: $(grep -v -e 'cyfr://' -e '[█▀▄]' -e '/setup#' "$WORK/up.log" | tail -n 20)"
  SETUP_TOKEN="${setup_line##*/setup#}"
  [[ "$SETUP_TOKEN" =~ ^[0-9a-f]{64}$ ]] || fail "the setup link carried no 64-hex token"
  link_held() { [ -n "$(v2_held_link)" ]; }
  await "cyfrd to hold the link the link service sent" 90 link_held
  ok "cyfr up started the V2 project and printed the setup link, the link serves, and its control channel is open"

  step "region: the relay region the link chose is kept in the link service's own volume"
  starts() { compose logs --no-log-prefix link 2>/dev/null | grep -c 'serving tunnel port [0-9]* on relay region ' || true; }
  last_region() { compose logs --no-log-prefix link 2>/dev/null | sed -n 's/.*serving tunnel port [0-9]* on relay region \([0-9]*\)$/\1/p' | tail -1; }
  [ "$(last_region)" = "$REGION" ] || fail "the link serves on relay region $(last_region), not the stand-in's $REGION"
  kept="$(v2_region_exec cat /var/lib/cyfr-link/region)" || fail "the link service's region file does not read: $kept"
  [ "$kept" = "$REGION" ] || fail "the link service keeps the relay region ${kept:-none}, not the one it serves on, $REGION"
  ok "the link serves on the stand-in's relay region $REGION and keeps it in /var/lib/cyfr-link/region, its own volume"

  step "relay: the link's map and relay are the stand-in's"
  maps="$(compose logs --no-log-prefix standin | grep '^map ' || true)"
  asked="$(printf '%s\n' "$maps" | grep -cx 'map GET tailcat.dev Tailcat-Mode="server"' || true)"
  [ "$asked" -ge 1 ] || fail "the stand-in served no map to a GET of https://tailcat.dev/derpmap.json with Tailcat-Mode: server: ${maps:-none}"
  [ "$(printf '%s\n' "$maps" | grep -c . || true)" = "$asked" ] || fail "the stand-in served a map asked otherwise: $maps"
  ok "the stand-in served https://tailcat.dev/derpmap.json $asked time(s), each a GET with Tailcat-Mode: server"
  link="$(v2_held_link)"
  [[ $link == "cyfr://link/1/$PORT/tc"* ]] || fail "the link cyfrd holds is not a link to port $PORT"
  tunnel_host="$(docker run --rm --name "$(v2_one_off_name home-json)" --network none -v "$WORK/data/home:/home:ro" "$LOCUS_IMAGE" sh -c 'cat /home/home.json' |
    python3 -I -c 'import json, sys; print(json.load(sys.stdin)["listeners"]["tunnel"]["hosts"][0])')"
  [ -n "$tunnel_host" ] || fail "home.json names no tunnel listener host"
  HOSTPORT="$tunnel_host:$PORT"
  (umask 077 && printf '%s\n' "$link" >"$WORK/link.txt")
  docker create --name "$CLIENT" --user 0:0 --tmpfs /tmp:mode=1777 --network "${RUN}_default" -p 127.0.0.1::7001 \
    -v "$WORK/bin/link-proof:/link-proof:ro" -v "$WORK/relay/ca.pem:/run/link-proof/ca.pem:ro" \
    -v "$WORK/link.txt:/link.txt:ro" -e SSL_CERT_FILE=/run/link-proof/ca.pem -e SSL_CERT_DIR=/run/link-proof \
    --entrypoint /link-proof "$IMAGE" hold --link /link.txt --host "$HOSTPORT" --live-path /device/websocket >/dev/null &&
    docker network connect "${RUN}_link" "$CLIENT" &&
    docker start "$CLIENT" >/dev/null ||
    fail "the client did not start"
  client_holds() { LOGGED='^holding$' logged docker logs "$CLIENT"; }
  await "the client to hold" 30 client_holds
  CLIENT_PROXY_PORT="$(docker port "$CLIENT" 7001/tcp | sed -n '1s/.*://p')"
  [ -n "$CLIENT_PROXY_PORT" ] || fail "the client published no proxy port"
  relay="$(docker exec "$CLIENT" /link-proof ask relay)" || fail "the client read no relay from the link: $relay"
  [ "$relay" = "host=$RELAY_HOST port=443" ] || fail "the link's address names the relay $relay, not the stand-in's"
  ok "the link names the stand-in's relay, $RELAY_HOST:443, as its address's one relay (tunnel host $HOSTPORT)"

  step "socket: the tunnel listener's socket opens to cyfrd (10001) and link (10003) alone"
  status="$(through_socket "$READY")" || fail "user 10001 could not ask the tunnel listener's socket: $status"
  [ "$status" = 400 ] || fail "the tunnel listener answered a request naming no peer $status, not 400"
  ok "user 10001 opens $SOCKET, and a request naming no peer answers 400"
  docker volume inspect "${RUN}_link-socket" >/dev/null 2>&1 || fail "the project has no volume ${RUN}_link-socket"
  other_uid=4242
  status=0
  out="$(docker run --rm --name "$OTHER" --network none --user "$other_uid:$other_uid" \
    -v "${RUN}_link-socket:/run/cyfr-link" -v "$WORK/bin/link-proof:/link-proof:ro" \
    --entrypoint /link-proof "$IMAGE" dial "$SOCKET" 2>&1)" || status=$?
  [ "$status" = 3 ] || fail "a container of user $other_uid with the socket's volume mounted was not refused for permission (exit $status): $out"
  ok "a container of user $other_uid, not 10001/10003, with the socket's volume mounted: $out"

  step "provisional: while no person is set up, a new installation is served the setup surface and /device/websocket alone"
  P="$(new_key provisional)"
  ask provisional name=provisional
  status="$(through_socket /setup "$P")" || fail "the tunnel listener's socket did not answer: $status"
  served "$status" || fail "cyfrd answered the provisional key's GET /setup $status"
  ok "cyfrd answers the provisional key's GET /setup $status on its socket"

  step "setup: the first person set up under the setup token ends what was provisional"
  ask open name=provisional
  out="$(python3 -I -c 'import json, sys; print(json.dumps({
    "action": "setup", "origin": sys.argv[1], "at": sys.argv[2], "directory": sys.argv[3],
    "stand_in": sys.argv[4], "accounts_file": sys.argv[5], "setup_token": sys.argv[6],
  }))' "http://localhost:$PORT" "http://127.0.0.1:$PORT" "http://dir.test:$DIR_PORT" "http://127.0.0.1:$DIR_PORT" "$WORK/accounts.json" "$SETUP_TOKEN" | v2_person)"
  PERSON="$(json "$out" identifier)"
  TOKEN="$(json "$out" cookie)"
  [ -n "$PERSON" ] && [ -n "$TOKEN" ] || fail "setup made no person and session"
  ok "the first person $PERSON is set up under the setup token, with a session of theirs"
  ask ended name=provisional
  status="$(through_socket /setup "$P")" || fail "the tunnel listener's socket did not answer: $status"
  [ "$status" = 403 ] || fail "cyfrd answered the once provisional key's GET /setup $status after setup, not 403"
  ok "cyfrd answers the once provisional key's GET /setup 403 on its socket"

  step "unlisted: an installation on no list gets no connection"
  U="$(new_key unlisted)"
  ask unlisted name=unlisted
  status="$(through_socket "$READY" "$U")" || fail "the tunnel listener's socket did not answer: $status"
  [ "$status" = 403 ] || fail "cyfrd answered the unlisted key $status on its socket, not 403"
  ok "the unlisted key gets no connection and cyfrd answers it 403 on its socket"

  step "listed: a device admitted through the tunnel stands, and is served under exactly one peer header, its own"
  L="$(new_key listed)"
  # Open the tunnel proxy, then have v2_person open an invitation so peer L
  # reaches Joining, complete Alice's real /device/websocket handshake through
  # peer L's tunnel, settle via pairing.settle, and revoke the invitation.
  ask proxy name=listed
  out="$(python3 -I -c 'import json, sys; print(json.dumps({
    "action": "admit", "origin": sys.argv[1], "at": sys.argv[2], "accounts_file": sys.argv[3],
    "cookie": sys.argv[4], "tunnel_origin": sys.argv[5], "tunnel_at": sys.argv[6],
  }))' "http://localhost:$PORT" "http://127.0.0.1:$PORT" "$WORK/accounts.json" "$TOKEN" "http://$HOSTPORT" "http://127.0.0.1:$CLIENT_PROXY_PORT" | v2_person)"
  INSTALL="$(json "$out" device)"
  [ -n "$INSTALL" ] || fail "the listed device was not admitted: $out"
  ask unproxy
  ok "the person admitted device $INSTALL through peer L's tunnel via pairing.settle"
  ask listed name=listed "forged=$U"
  for peers in "$L $L" "$U"; do
    # shellcheck disable=SC2086 # each word is one header's key
    status="$(through_socket "$READY" $peers)" || fail "the tunnel listener's socket did not answer: $status"
    case "$peers" in
      "$U") want=403 what="the unlisted key's one header" ;;
      *) want=400 what="two headers of the listed key" ;;
    esac
    [ "$status" = "$want" ] || fail "cyfrd answered $what $status on its socket, not $want"
    ok "cyfrd answers $what $want on its socket, so the link sent each request above exactly the listed key's"
  done

  step "removed: removing the device cuts off its link installation"
  out="$(python3 -I -c 'import json, sys; print(json.dumps({
    "action": "remove", "origin": sys.argv[1], "at": sys.argv[2], "accounts_file": sys.argv[3],
    "cookie": sys.argv[4], "device": sys.argv[5],
  }))' "http://localhost:$PORT" "http://127.0.0.1:$PORT" "$WORK/accounts.json" "$TOKEN" "$INSTALL" | v2_person)"
  [ "$(json "$out" removed)" = "$INSTALL" ] || fail "the device $INSTALL was not removed: $out"
  ok "the person removed device $INSTALL via pairing.remove"
  ask removed name=listed
  status="$(through_socket "$READY" "$L")" || fail "the tunnel listener's socket did not answer: $status"
  [ "$status" = 403 ] || fail "cyfrd answered the removed key $status, not 403"
  ok "cyfrd answers the removed key 403 on its socket"

  step "kept: with a second region on offer, the link service started again, then made again, keeps its region and its link"
  : >"$WORK/relay/next"
  maps="$(compose logs --no-log-prefix standin | grep -c ' next$' || true)"
  same_link() {
    await "cyfrd to hold a link again after $1" 90 link_held
    [ "$(v2_held_link)" = "$link" ] || fail "after $1 cyfrd holds another link than the one it held before"
    [ "$(last_region)" = "$REGION" ] || fail "after $1 the link serves on relay region $(last_region), not its kept $REGION"
  }
  before="$(starts)"
  compose restart link >"$WORK/restart.log" 2>&1 || fail "the link service did not start again: $(tail -n 20 "$WORK/restart.log")"
  started_again() { [ "$(starts)" -gt "$before" ]; }
  await "the link service to serve again" 90 started_again
  same_link "a restart of the link service"
  ok "started again, the link service serves on relay region $REGION, and cyfrd holds the link it held before"
  id="$(compose ps -q link)"
  compose up -d --no-deps --force-recreate link >"$WORK/remade.log" 2>&1 || fail "the link service was not made again: $(tail -n 20 "$WORK/remade.log")"
  [ "$(compose ps -q link)" != "$id" ] || fail "the link service's container was not made again"
  serves_anew() { [ "$(starts)" -ge 1 ]; }
  await "the new link container to serve" 90 serves_anew
  same_link "a new container of the link service"
  ok "made again with its volume kept, the link service serves on relay region $REGION, and cyfrd holds the link it held before"
  offered="$(compose logs --no-log-prefix standin | grep -c ' next$' || true)"
  [ "$offered" -ge $((maps + 2)) ] || fail "the stand-in served its second map to $((offered - maps)) start(s) of the link, not both"
  ok "both starts were served the map a start that chooses its region would have taken region $NEXT from"

  step "restored: a snapshot carries the region, and a restore where the link's volume is gone keeps the link"
  cyfr_cli backup </dev/null >"$WORK/backup.log" 2>&1 || fail "cyfr backup failed: $(tail -n 30 "$WORK/backup.log")"
  snapshot="$(find "$WORK/backups" -mindepth 1 -maxdepth 1 -type d | sort | tail -1)"
  [ -f "$snapshot/snapshot.json" ] || fail "cyfr backup left no complete snapshot: $(tail -n 30 "$WORK/backup.log")"
  [ "$(cat "$snapshot/link-region" 2>/dev/null)" = "$REGION" ] ||
    fail "the snapshot's link-region holds $(cat "$snapshot/link-region" 2>/dev/null || echo nothing), not the kept region $REGION"
  same_link "cyfr backup"
  ok "cyfr backup's snapshot holds the kept relay region $REGION, and the stack it started again holds the link it held before"
  compose stop cyfrd teller link >"$WORK/stop.log" 2>&1 || fail "cyfrd, teller and link did not stop: $(tail -n 20 "$WORK/stop.log")"
  compose rm --force link >>"$WORK/stop.log" 2>&1 || fail "the link's container was not removed: $(tail -n 20 "$WORK/stop.log")"
  docker volume rm "${RUN}_link-state" >/dev/null || fail "the volume ${RUN}_link-state was not removed"
  cyfr_cli restore "$snapshot" </dev/null >"$WORK/restore.log" 2>&1 || fail "cyfr restore failed: $(tail -n 40 "$WORK/restore.log")"
  grep -q "Putting the link's relay region back" "$WORK/restore.log" || fail "cyfr restore put no region back: $(tail -n 40 "$WORK/restore.log")"
  same_link "cyfr restore with the link's volume gone"
  kept="$(v2_region_exec stat -c '%u:%g %a %s' /var/lib/cyfr-link/region)" || fail "the restored region file does not read: $kept"
  [ "$kept" = "10003:10001 600 $((${#REGION} + 1))" ] || fail "the restored region file is '$kept' (owner, mode, size), not 10003:10001 600"
  [ "$(v2_region_exec cat /var/lib/cyfr-link/region)" = "$REGION" ] || fail "the restored region file does not hold $REGION"
  left="$(docker ps -a --filter "label=com.docker.compose.project=$RUN" --filter "label=com.docker.compose.oneoff=True" --format '{{.Names}}')"
  [ -z "$left" ] || fail "the restore left a one-off container: $left"
  ok "restored into a volume compose made anew, the region file is 10003:10001 600, the link serves on relay region $REGION, and cyfrd holds the link it held before"

  step "every step held"
  exit 0
fi

# The person's, as the scaffold's: a folder the compose file binds that is
# not there is made by Docker as root at the first start.
cp -R "$ROOT/seed/aqua" "$WORK/aqua"
cp "$ROOT/apps/locus/keeper/seccomp/keeper.json" "$WORK/keeper.seccomp.json"
cp "$ROOT/apps/locus/keeper/seccomp/container.json" "$WORK/container.seccomp.json"
cp "$ROOT/.env.example" "$WORK/.env.example"
# The first run before the compose file is there: this development build
# then writes the files and keys and starts nothing, so the proof's
# settings are in .env before the first start.
cyfr_cli up --no-interactive --no-pull </dev/null >"$WORK/init.log" 2>&1 || fail "cyfr up's first run failed: $(tail -n 30 "$WORK/init.log")"
[ -f "$WORK/.env" ] || fail "cyfr up's first run wrote no .env"
cp "$ROOT/docker-compose.yml" "$WORK/docker-compose.yml"
cp "$HERE/compose.yml" "$WORK/docker-compose.override.yml"
# The link on, and a registry, its OCI host and a directory at an address
# this deployment's egress refuses, so nothing of the run reaches cyfr.run.
env_set CYFR_LINK on
env_set CYFR_REGISTRY_URL 127.0.0.1:9
env_set CYFR_OCI_REGISTRY_URL 127.0.0.1:9
env_set CYFR_DIRECTORY_URL http://127.0.0.1:9
env_set CYFR_LOCUS_BUILDS_KEY ""
env_set PROOF_APP_IMAGE "$IMAGE"
PORT="$(env_value CYFR_PORT)"
PORT="${PORT:-4000}"
[ -n "$(env_value CYFR_LINK_KEY)" ] && [ -n "$(env_value CYFR_LINK_SECRET)" ] || fail "cyfr up's first run minted no tunnel key or control secret"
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
grep -A1 -xF "  2. In the CYFR app, under Connect to CYFR Server, paste the link:" "$WORK/up.log" | grep -q "^cyfr://link/1/$PORT/tc[^ ]*/setup#" ||
  fail "cyfr up printed no setup link: $(grep -v -e 'cyfr://' -e '[█▀▄]' "$WORK/up.log" | tail -n 20)"
link_held() { [ -n "$(field LINK "$(rpc 'IO.puts("LINK=" <> (case Cyfr.Instances.open_instances() do [instance] -> Sanctum.Link.link(instance); _ -> nil end || ""))' 2>/dev/null)")" ]; }
await "the endpoint to hold the link the link service sent" 90 link_held
ok "cyfr up started the project and printed the setup link, the link serves, and its control channel is open"

step "region: the relay region the link chose is kept in the link service's own volume"
# The link service's starts, by the line each logs once it serves, and the
# region the last serves on.
starts() { compose logs --no-log-prefix link 2>/dev/null | grep -c 'serving tunnel port [0-9]* on relay region ' || true; }
last_region() { compose logs --no-log-prefix link 2>/dev/null | sed -n 's/.*serving tunnel port [0-9]* on relay region \([0-9]*\)$/\1/p' | tail -1; }
[ "$(last_region)" = "$REGION" ] || fail "the link serves on relay region $(last_region), not the stand-in's $REGION"
kept="$(compose exec -T link cat /var/lib/cyfr-link/region </dev/null)" || fail "the link service's region file does not read: $kept"
[ "$kept" = "$REGION" ] || fail "the link service keeps the relay region ${kept:-none}, not the one it serves on, $REGION"
ok "the link serves on the stand-in's relay region $REGION and keeps it in /var/lib/cyfr-link/region, its own volume"

step "relay: the link's map and relay are the stand-in's"
maps="$(compose logs --no-log-prefix standin | grep '^map ' || true)"
asked="$(printf '%s\n' "$maps" | grep -cx 'map GET tailcat.dev Tailcat-Mode="server"' || true)"
[ "$asked" -ge 1 ] || fail "the stand-in served no map to a GET of https://tailcat.dev/derpmap.json with Tailcat-Mode: server: ${maps:-none}"
[ "$(printf '%s\n' "$maps" | grep -c . || true)" = "$asked" ] || fail "the stand-in served a map asked otherwise: $maps"
ok "the stand-in served https://tailcat.dev/derpmap.json $asked time(s), each a GET with Tailcat-Mode: server"
out="$(rpc '[instance] = Cyfr.Instances.open_instances(); IO.puts("LINK=" <> (Sanctum.Link.link(instance) || "")); IO.puts("ADDRESS=" <> Sanctum.private_address(instance))')" ||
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
# The address carries the region's one node, not its number: the region
# the link serves on is the service's line's and its volume's, above.
[ "$relay" = "host=$RELAY_HOST port=443" ] || fail "the link's address names the relay $relay, not the stand-in's"
ok "the link names the stand-in's relay, $RELAY_HOST:443, as its address's one relay"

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
claim="$(field SETUP "$(rpc '[instance] = Cyfr.Instances.open_instances(); IO.puts("SETUP=" <> inspect(Sanctum.Tenancy.Users.list_by_id(instance, limit: 1)))')")"
[ "$claim" = "{:ok, []}" ] || fail "the installation is not waiting for its first person: ${claim:-no answer}"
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
[instance] = Cyfr.Instances.open_instances()
case Sanctum.Link.resolve(instance, Sanctum.Link.code(\"$U\").code) do
  {:ok, \"$U\"} -> IO.puts(\"PENDING=yes\")
  other -> IO.puts(\"PENDING=\" <> inspect(other))
end")")"
[ "$pending" = yes ] || fail "the endpoint holds no pending request for the unlisted key: ${pending:-no answer}"
ok "the endpoint holds the unlisted key as a pending request: the link's admission hook asked, and was refused"

step "listed: an installation on the device list is served, under exactly one peer header, its own"
L="$(new_key listed)"
out="$(fixture confirmed "$TOKEN" pairing.approve "{\"request\":\"cyfr-join/1/$L\"}")"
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
out="$(fixture confirmed "$TOKEN" pairing.remove "{\"client_id\":\"$INSTALL\"}")"
[ "$(json "$out" ok client_id)" = "$INSTALL" ] && [ "$(json "$out" ok standing)" = removed ] ||
  fail "the install row $INSTALL was not removed: ${out:-the fixture raised}"
ok "the person removed the install row $INSTALL, confirmed by their device"
ask removed name=listed
status="$(through_socket "$READY" "$L")" || fail "the tunnel listener's socket did not answer: $status"
[ "$status" = 403 ] || fail "the endpoint answered the removed key $status, not 403"
ok "the endpoint answers the removed key 403 on its socket"

step "kept: with a second region on offer, the link service started again, then made again, keeps its region and its link"
# From here the stand-in's map also holds region $NEXT, whose node is
# another name, and no longer measures $REGION: a start that chooses its
# region takes $NEXT, and the link it sends names that node; one that
# keeps $REGION serves on it still.
: >"$WORK/relay/next"
maps="$(compose logs --no-log-prefix standin | grep -c ' next$' || true)"
held_link() { field LINK "$(rpc 'IO.puts("LINK=" <> (case Cyfr.Instances.open_instances() do [instance] -> Sanctum.Link.link(instance); _ -> nil end || ""))')"; }
# The endpoint holds a link again, the one it held before, and the link
# serves on the kept region, after `$1`.
same_link() {
  await "the endpoint to hold a link again after $1" 90 link_held
  [ "$(held_link)" = "$link" ] || fail "after $1 the endpoint holds another link than the one it held before"
  [ "$(last_region)" = "$REGION" ] || fail "after $1 the link serves on relay region $(last_region), not its kept $REGION"
}
before="$(starts)"
compose restart link >"$WORK/restart.log" 2>&1 || fail "the link service did not start again: $(tail -n 20 "$WORK/restart.log")"
started_again() { [ "$(starts)" -gt "$before" ]; }
await "the link service to serve again" 90 started_again
same_link "a restart of the link service"
ok "started again, the link service serves on relay region $REGION, and the endpoint holds the link it held before"
id="$(compose ps -q link)"
compose up -d --no-deps --force-recreate link >"$WORK/remade.log" 2>&1 || fail "the link service was not made again: $(tail -n 20 "$WORK/remade.log")"
[ "$(compose ps -q link)" != "$id" ] || fail "the link service's container was not made again"
serves_anew() { [ "$(starts)" -ge 1 ]; }
await "the new link container to serve" 90 serves_anew
same_link "a new container of the link service"
ok "made again with its volume kept, the link service serves on relay region $REGION, and the endpoint holds the link it held before"
offered="$(compose logs --no-log-prefix standin | grep -c ' next$' || true)"
[ "$offered" -ge $((maps + 2)) ] || fail "the stand-in served its second map to $((offered - maps)) start(s) of the link, not both"
ok "both starts were served the map a start that chooses its region would have taken region $NEXT from"

step "restored: a snapshot carries the region, and a restore where the link's volume is gone keeps the link"
cyfr_cli backup </dev/null >"$WORK/backup.log" 2>&1 || fail "cyfr backup failed: $(tail -n 30 "$WORK/backup.log")"
snapshot="$(find "$WORK/backups" -mindepth 1 -maxdepth 1 -type d | sort | tail -1)"
[ -f "$snapshot/snapshot.json" ] || fail "cyfr backup left no complete snapshot: $(tail -n 30 "$WORK/backup.log")"
[ "$(cat "$snapshot/link-region" 2>/dev/null)" = "$REGION" ] ||
  fail "the snapshot's link-region holds $(cat "$snapshot/link-region" 2>/dev/null || echo nothing), not the kept region $REGION"
same_link "cyfr backup"
ok "cyfr backup's snapshot holds the kept relay region $REGION, and the stack it started again holds the link it held before"
# As on another machine: no link container and no link-state volume. The
# stand-in still offers region $NEXT to a start that chooses.
compose stop cyfr link >"$WORK/stop.log" 2>&1 || fail "cyfr and the link did not stop: $(tail -n 20 "$WORK/stop.log")"
compose rm --force link >>"$WORK/stop.log" 2>&1 || fail "the link's container was not removed: $(tail -n 20 "$WORK/stop.log")"
docker volume rm "${RUN}_link-state" >/dev/null || fail "the volume ${RUN}_link-state was not removed"
cyfr_cli restore "$snapshot" </dev/null >"$WORK/restore.log" 2>&1 || fail "cyfr restore failed: $(tail -n 40 "$WORK/restore.log")"
grep -q "Putting the link's relay region back" "$WORK/restore.log" || fail "cyfr restore put no region back: $(tail -n 40 "$WORK/restore.log")"
same_link "cyfr restore with the link's volume gone"
kept="$(compose exec -T link stat -c '%U %a %s' /var/lib/cyfr-link/region </dev/null)" || fail "the restored region file does not read: $kept"
[ "$kept" = "app 600 $((${#REGION} + 1))" ] || fail "the restored region file is '$kept' (owner, mode, size), not the link service's user's own"
[ "$(compose exec -T link cat /var/lib/cyfr-link/region </dev/null)" = "$REGION" ] || fail "the restored region file does not hold $REGION"
left="$(docker ps -a --filter "label=com.docker.compose.project=$RUN" --filter "label=com.docker.compose.oneoff=True" --format '{{.Names}}')"
[ -z "$left" ] || fail "the restore left a one-off container: $left"
ok "restored into a volume compose made anew, the region file is the link service's user's, the link serves on relay region $REGION, and the endpoint holds the link it held before"

step "every step held"
