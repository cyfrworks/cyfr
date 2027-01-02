#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The link proof: docker-compose.yml with the link on, from the image built
# from this tree, as a compose project of its own, and what the link promises
# held from outside its two containers, cyfrd's and the link's. Everybody is
# in a house of their own (compose.yml and street.yml beside this file): the
# server with its link in one, a computer with the CYFR app in the same one
# and another in another, each house behind a router that lets in nothing its
# computers did not ask for and, until a last step, draws a port for each
# connection out, so that between two houses no direct path opens and
# everything goes by the relay. On the street between them is the relay alone:
# the proof's server, which answers as tailcat.dev, serving
# https://tailcat.dev/derpmap.json, a relay map of one region (and, at the
# last steps, of a second beside it), and as that region's relay,
# tailscale.com's DERP server and STUN (`link-proof relay`, main.go), under an
# authority it makes at its start, which the link and the computers trust
# alone (SSL_CERT_FILE and SSL_CERT_DIR); the link is given no setting of its
# own, and the street is internal, so nothing of the run reaches the real
# tailcat.dev or Tailscale's relays. On each computer runs the real cyfr-dial
# of this tree, spoken to over its pipe as the app does (`link-proof hold`).
# The people's accounts are at a stand-in directory of the run's
# (tests/registry-stand-in), and what they do is person.mjs's.
# The steps, each asserting on what it made:
#
#   region       the relay region the link chose, the stand-in's, is kept
#                in the link service's own volume
#   relay        the link fetched its map from the stand-in as a server
#                (Tailcat-Mode: server), and the link it sent cyfrd names
#                the stand-in's relay
#   names        whoever is let in is told where the link is as the relay sees
#                it, at its house's router, and no address of its own networks
#   socket       the tunnel listener's socket opens to cyfrd's user, where a
#                request naming no peer answers 400, and a process of another
#                user, in a container that mounts the socket's volume, is
#                refused it for permission: the directory's owner, group and
#                mode keep out every user but cyfrd's and the link's, which
#                root on the host is not kept from
#   provisional  while no person is set up, a new installation is let
#                through and served /login, which says where accounts live, and
#                its live socket opens; /setup and the ready path, which exist,
#                and a path that does not answer the same 403
#   setup        the first person sets the home up with the setup link's
#                token: the provisional installation's live socket ends, its
#                next request is not served, and cyfrd answers that peer 403
#                from then on
#   unlisted     an installation on no list gets no connection: cyfr-dial
#                answers it 504, and cyfrd answers its key 403
#   added        on each computer, the one in another house and the one in the
#                server's: once it is expected, the first by the server's command
#                (cyfr access link expect) and the second by its person's page
#                (pairing.expect), the home shows by the link which one it is, and
#                a device that says hello by its installation, and that its
#                person lets in there, is served whatever
#                peer headers it sends; cyfrd answers two headers 400 and another
#                key 403, so each answer it served carried exactly one header,
#                the installation's own
#   removed      on each computer: once the person removes it (pairing.remove),
#                its live socket is ended, though nothing is asked on it, and the
#                connection it holds and a new one are answered 403, as a
#                stranger's are; its device, which says hello, is told that it
#                is no longer let in, and how it comes back; and the tunnel is cut
#                within a minute or so, and opens again as far as that hello
#   back         on each computer: its person lets it back in there, and the device
#                stands as it says hello by the same installation, with no
#                invitation open; the installation reaches the CYFR from then on
#   restarted    cyfrd, the teller and the link started again: cyfrd holds the
#                link it held before, and both computers reach it by themselves
#   relay gone   the relay is taken from the street: the computer in the other
#                house is told 503, that it is the relay it does not reach, and
#                the one in the server's goes on, by the path that is direct
#                inside one network; once the relay is back both reach the CYFR
#                by themselves, and the connection that had gone by the relay
#                goes on or is closed, and does not stall
#   changed      cyfr access link rotate: the computer that is connected hears the
#                new link before the old one ends and says that it has it, and the
#                command says how many do and how many were off, the one among them
#                that stopped a moment before and that the home still has a channel
#                of; the old link leads nowhere, and by the
#                new one each computer is let in as it was, by the same name of the
#                home and the same key of its own, and nobody has to answer for it
#   direct       the routers changed for ones that keep a port, as most at home
#                do: a direct path opens between the two houses, and a
#                connection by it goes on while the relay is gone
#   replaced     alice replaces everything of her account: what her computer had
#                open ends, and it is told that it is no longer let in. It says
#                hello at the same installation, with no door open, and comes in
#                by her new passkey
#   returned     by a setup link that is made anew (cyfr setup-link), which the
#                link is open to though two people are there, somebody whose
#                account is new comes in from the other house and administers the
#                home; once it is used the link is closed again
#   kept         once the stand-in's map offers a second region, which a
#                start that chooses its region takes and whose node the
#                link would then name, the link service started again, and
#                then made again with its volume kept, serves on its kept
#                region, and cyfrd holds the link it held before; and while
#                tailcat.dev gives no map, by the one it was last given
#   restored     cyfr backup's snapshot holds the kept region; with cyfrd, the
#                teller and the link stopped, the link's container gone and its
#                volume removed, as on another machine, cyfr restore puts
#                the region back through a one-off run of the link service
#                (its user, its seccomp profile, its read-only root, a
#                volume compose makes anew), and the link service, which
#                would now choose the second region, serves on the kept
#                one: cyfrd holds the link it held before
#
# The project is the run's own: its name, its directory under TMPDIR and
# each container the run starts beside it are named for the run, under
# PROOF_RUN_PREFIX, and its ports and its network are ones no one has. The
# project goes whole, its volumes with it, with the run's containers and its
# directory, however the run ends; a removal that fails three times fails the
# run.
#
# Usage: tests/link-proof/run.sh
# LINK_PROOF_IMAGE names the home's image (default cyfr:ci), which the run does
# not build, and LINK_PROOF_LOCUS_IMAGE the idle helper's in Locus's place.
# Needs docker, go, node and python3: the command line, cyfr-dial and the
# proof's program are built here.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
IMAGE="${LINK_PROOF_IMAGE:-cyfr:ci}"
LOCUS_IMAGE="${LINK_PROOF_LOCUS_IMAGE:-debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0}"
# The run's compose calls read no COMPOSE_* setting of the caller's.
for name in $(compgen -e); do
  case "$name" in COMPOSE_*) unset "$name" ;; esac
done
RUN="${PROOF_RUN_PREFIX:-}cyfr-link-proof-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
WORK="${TMPDIR:-/tmp}/$RUN"
CYFR="$WORK/bin/cyfr"
# The computers, by where they are: in another house, and in the server's.
FAR="$RUN-far"
NEAR="$RUN-near"
OTHER="$RUN-other"
# The stand-in's relay region, the region its map adds at the last step,
# and its relay's name, as compose.yml gives them to `link-proof relay`.
REGION=974
NEXT=975
RELAY_HOST=relay.link-proof.test
SOCKET=/run/cyfr-link/endpoint.sock
READY=/api/health/ready
# Learned as the run goes: the tunnel listener's host, and the sessions' tokens
# of the first person, alice, whose computer is the far one, and of bob, whose
# is the near one.
HOSTPORT="" HOME_KEY="" TOKEN="" BOB=""
DIR_PID="" DIR_PORT="" GATEWAY="" HOUSES="" STREET="" RELAY="" SETUP_TOKEN="" AGAIN_TOKEN=""
# How the routers give ports to what goes out (router.go).
PORTS=anew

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
' "${TOKEN:-}" "${BOB:-}" "${SETUP_TOKEN:-}" "${AGAIN_TOKEN:-}"
}

step() { echo; echo "==> $*"; }
ok() { echo "ok: $*"; }
fail() {
  echo "::error::$(printf '%s' "$*" | redact_text)" >&2
  exit 1
}

compose() {
  PROOF_APP_IMAGE="$IMAGE" PROOF_LOCUS_IMAGE="$LOCUS_IMAGE" PROOF_GATEWAY="$GATEWAY" PROOF_HOUSES="$HOUSES" PROOF_RELAY="$RELAY" \
    docker compose --project-name "$RUN" --project-directory "$WORK" \
    -f "$WORK/docker-compose.yml" -f "$WORK/docker-compose.override.yml" --profile link "$@"
}

# The same of the street and its routers, a project beside it (street.yml).
street() {
  PROOF_APP_IMAGE="$IMAGE" PROOF_HOUSES="$HOUSES" PROOF_STREET="$STREET" PROOF_RELAY="$RELAY" PROOF_PORTS="$PORTS" PROOF_NEAR="${RUN}_link" \
    docker compose --project-name "$RUN-street" --project-directory "$WORK" -f "$HERE/street.yml" "$@"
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
  err="$(printf '%s' "$err" | redact_text)"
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
    echo "----- the last lines of the project's and the computers' logs -----" >&2
    compose logs --no-color --tail 80 cyfrd teller link 2>/dev/null | redact_text >&2 || true
    street logs --no-color --tail 20 2>/dev/null | redact_text >&2 || true
    for c in "$FAR" "$NEAR"; do docker logs --tail 40 "$c" 2>/dev/null | redact_text >&2 || true; done
  fi
  if [ -n "$DIR_PID" ]; then
    kill "$DIR_PID" 2>/dev/null || true
    wait "$DIR_PID" 2>/dev/null || true
  fi
  for c in "$FAR" "$NEAR" "$OTHER"; do
    cleanup_step "docker rm --force $c" container_gone "$c" || failed=1
  done
  # Nothing of the project exists before its files do.
  if [ -f "$WORK/docker-compose.override.yml" ]; then
    cleanup_step "docker compose down of the street" street down --volumes --timeout 10 || failed=1
    cleanup_step "docker compose down --volumes" compose down --volumes --remove-orphans --timeout 30 || failed=1
    # What says whose folder the project is of is cyfr's own, outside the file.
    cleanup_step "docker volume rm ${RUN}_cyfr-folder" docker volume rm --force "${RUN}_cyfr-folder" || failed=1
  fi
  if [ -d "$WORK" ] && ! rm -rf "$WORK" 2>/dev/null; then
    # data/ is the programs' own users', and the stand-in wrote its
    # authority as root: both are taken back first.
    cleanup_step "taking $WORK back from the containers' users" \
      docker run --rm --name "$RUN-chown" --volume "$WORK:/work" --entrypoint chown "$LOCUS_IMAGE" -R "$(id -u):$(id -g)" /work || failed=1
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
      PROOF_APP_IMAGE="$IMAGE" PROOF_LOCUS_IMAGE="$LOCUS_IMAGE" PROOF_GATEWAY="$GATEWAY" PROOF_HOUSES="$HOUSES" PROOF_RELAY="$RELAY" \
      DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}" \
      ${OVER_SSH:+SSH_CONNECTION="$OVER_SSH"} \
      ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} ${DOCKER_CONTEXT:+DOCKER_CONTEXT="$DOCKER_CONTEXT"} \
      "$CYFR" "$@"
  )
}

# The link cyfrd holds, or nothing.
held_link() {
  field CYFR_LINK_TEXT "$(compose exec -T cyfrd /usr/local/bin/cyfrd admin link-text --description /srv/cyfr/home/home.json </dev/null 2>/dev/null || true)"
}

# Learns from the link `$1` HOME_KEY, the key the home is known by, and HOSTPORT,
# its name by the link, which that key gives (contracts/vectors/link.json).
tunnel_host() {
  local host
  HOME_KEY="${1##*/}"
  [[ $HOME_KEY =~ ^[A-Za-z0-9_-]{43}$ ]] || fail "the link names no key of the home's"
  host="$(python3 -I -c 'import base64, hashlib, sys
key = base64.urlsafe_b64decode(sys.argv[1] + "=")
print("h-" + base64.b32encode(hashlib.sha256(key).digest()).decode().lower()[:26] + ".localhost")' "$HOME_KEY")"
  HOSTPORT="$host:$PORT"
}

one_off_name() {
  printf '%s-%s-%s\n' "$RUN" "$1" "$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
}

# `$@` beside the link service's own volume, in the helper's image: the home's
# has no shell.
region_exec() {
  docker run --rm --name "$(one_off_name region)" --network none -v "${RUN}_link-state:/var/lib/cyfr-link:ro" "$LOCUS_IMAGE" "$@"
}

# What a person does (person.mjs): `$1`, the action, and the rest its words,
# name=value, with what every action is told.
person() {
  python3 -I - "$1" "http://localhost:$PORT" "http://127.0.0.1:$PORT" "$WORK/accounts.json" "${@:2}" <<'PY' | node "$HERE/person.mjs"
import json, sys
action, origin, at, accounts, *words = sys.argv[1:]
said = {"action": action, "origin": origin, "at": at, "accounts_file": accounts}
for word in words:
    name, value = word.split("=", 1)
    at, within = name.split("."), said
    for part in at[:-1]:
        within = within.setdefault(part, {})
    within[at[-1]] = value
print(json.dumps(said))
PY
}

# The value at the path `$2...` of the JSON document `$1`, or nothing.
json() { python3 -I -c 'import json, sys
v = json.loads(sys.argv[1] or "null")
for k in sys.argv[2:]: v = v.get(k) if isinstance(v, dict) else None
print("" if v is None else v)' "$@"; }

# The status the tunnel listener answers GET `$1` with, asked on its
# socket as cyfrd's user, as the link service asks it, with one
# x-cyfr-link-peer header for each of `$2...`.
through_socket() {
  local path="$1" peer peer_args=()
  shift
  for peer in "$@"; do peer_args+=(--peer "$peer"); done
  docker run --rm --name "$(one_off_name probe)" --network none --user 10001:10001 \
    -v "${RUN}_link-socket:/run/cyfr-link" -v "$WORK/bin/link-proof:/link-proof:ro" \
    --entrypoint /link-proof "$IMAGE" probe --socket "$SOCKET" --host "$HOSTPORT" --path "$path" \
    ${peer_args[@]+"${peer_args[@]}"}
}

# One step on the computer `$1`, its lines printed; a failed step fails the
# run with its last line.
ask() {
  local out status=0
  out="$(docker exec "$1" /link-proof ask "${@:2}" 2>&1)" || status=$?
  printf '%s\n' "$out" | sed '/^FAIL: /d; s/^/ok: /'
  [ "$status" -eq 0 ] || fail "$(printf '%s\n' "$out" | tail -1)"
}

# A new installation on the computer `$1`, named `$2`: its tunnel key in hex.
new_key() {
  local key
  key="$(docker exec "$1" /link-proof ask key "name=$2" "host=$HOSTPORT")" || fail "no installation $2 was made: $key"
  [[ $key =~ ^[0-9a-f]{64}$ ]] || fail "the installation $2 has no key: $key"
  printf '%s\n' "$key" | tee "$WORK/$2.key"
}

# A computer with the CYFR app, the container `$1` in the house `$2`, a network
# whose router is its way out.
computer() {
  docker run --detach --name "$1" --user "$(id -u):$(id -g)" --cap-drop ALL --network "$2" --add-host "$RELAY_HOST:$RELAY" \
    -v "$WORK/bin/link-proof:/link-proof:ro" -v "$WORK/bin/cyfr-dial:/cyfr-dial:ro" -v "$WORK/relay/ca.pem:/run/link-proof/ca.pem:ro" \
    -v "$WORK/link.txt:/link.txt:ro" -e SSL_CERT_FILE=/run/link-proof/ca.pem -e SSL_CERT_DIR=/run/link-proof \
    --entrypoint /link-proof "$IMAGE" hold --link /link.txt >/dev/null || fail "the computer on $2 did not start"
}

# What the person `$2` does by their installation on the computer `$1`, which has
# their name: the action `$3`, whose lines are printed.
does() {
  local token="$TOKEN"
  [ "$2" = alice ] || token="$BOB"
  person "$3" "who=$2" "cookie=$token" "computer.container=$1" "computer.installation=$2" "computer.key=$(cat "$WORK/$2.key")" \
    "computer.origin=http://$HOSTPORT" "computer.home_key=$HOME_KEY"
}
theirs() {
  local out
  out="$(does "$@")" || fail "$2's computer: $3 failed"
  [ -n "$(json "$out" device)" ] || fail "$2's computer: $3 answered $out"
}

# Has a computer of the person `$2`, the computer `$1`, be expected: alice's by
# whoever runs the server, bob's by himself.
is_expected() {
  if [ "$2" = alice ]; then
    cyfr_cli access link expect "$PERSON" </dev/null >"$WORK/expect.log" 2>&1 || fail "cyfr access link expect failed: $(grep -v 'cyfr://' "$WORK/expect.log" | tail -n 20)"
    grep -qxF -- "http://dir.test:$DIR_PORT/open#${link#cyfr://link/}" "$WORK/expect.log" || fail "cyfr access link expect does not hand out the link by the directory's page"
    grep -qE "^Until [0-9:]{8} a computer of .* can ask to be let in" "$WORK/expect.log" || fail "cyfr access link expect does not say what it did"
  else
    theirs "$1" "$2" expect
  fi
}

# Holds that the computer `$1` of the person `$2` is served under exactly one peer
# header, its own installation's.
its_own() {
  local key peers status want what
  key="$(cat "$WORK/$2.key")"
  ask "$1" listed "name=$2" "forged=$U"
  for peers in "$key $key" "$U"; do
    # shellcheck disable=SC2086 # each word is one header's key
    status="$(through_socket "$READY" $peers)" || fail "the tunnel listener's socket did not answer: $status"
    case "$peers" in
      "$U") want=403 what="the unlisted key's one header" ;;
      *) want=400 what="two headers of $2's key" ;;
    esac
    [ "$status" = "$want" ] || fail "cyfrd answered $what $status on its socket, not $want"
    ok "cyfrd answers $what $want on its socket, so the link sent each request above exactly $2's own"
  done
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

step "the command line, cyfr-dial and the proof's program, built from this tree"
mkdir -p "$WORK/bin" "$WORK/home" "$WORK/relay"
chmod 755 "$WORK/relay"
docker image inspect "$LOCUS_IMAGE" >/dev/null 2>&1 || "$ROOT/scripts/ci/retry.sh" docker pull --quiet "$LOCUS_IMAGE" >/dev/null
(cd "$ROOT/apps/codex" && CGO_ENABLED=0 go build -mod=readonly -o "$CYFR" .) || fail "the command line did not build"
case "$(docker version --format '{{.Server.Arch}}')" in
  amd64 | x86_64) goarch=amd64 ;;
  arm64 | aarch64) goarch=arm64 ;;
  *) fail "the proof's program is not built for this Docker host's architecture" ;;
esac
# With the build tags the image builds cyfr-link with (Dockerfile), and a
# package cyfr-dial.
(cd "$HERE" && go mod download github.com/tailscale/tailcat) || fail "tailcat did not download"
tags="$(cat "$(cd "$HERE" && go list -m -f '{{.Dir}}' github.com/tailscale/tailcat)/build-tags.txt")"
(cd "$ROOT/apps/codex" && CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" go build -mod=readonly -trimpath -tags "$tags" -o "$WORK/bin/cyfr-dial" ./cmd/cyfr-dial) ||
  fail "cyfr-dial did not build"
(cd "$HERE" && CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" go build -mod=readonly -trimpath -tags "$tags" -o "$WORK/bin/link-proof" .) ||
  fail "the proof's program did not build"
chmod 755 "$WORK/bin/link-proof" "$WORK/bin/cyfr-dial"
ok "built $CYFR, $WORK/bin/cyfr-dial and $WORK/bin/link-proof"

step "the project's directory: the .env cyfr up's first run writes, the shipped file and the overlay, the link on"
read -r PROOF_NET HOUSES STREET RELAY < <(python3 -I - <<'PY'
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
free = []
for octet in range(241, 255):
    cand = ipaddress.ip_network(f"172.16.{octet}.0/24")
    if not any(net.version == 4 and net.overlaps(cand) for net in used_nets):
        free.append(f"172.16.{octet}")
streets = [cand for block in ("192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24") for cand in ipaddress.ip_network(block).subnets(new_prefix=26)
           if not any(net.version == 4 and net.overlaps(cand) for net in used_nets)]
if len(free) < 2 or not streets:
    raise SystemExit("no two free 172.16.241-254 subnets and a street")
print(*free[:2], streets[0], streets[0][10])
PY
) || fail "there is no room for the run's networks"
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
cp "$ROOT/.env.example" "$WORK/.env.example"
# The first run before the compose file is there writes .env with fresh keys.
cyfr_cli up --no-interactive --no-pull </dev/null >"$WORK/init.log" 2>&1 || fail "cyfr up's first run failed: $(tail -n 30 "$WORK/init.log")"
[ -f "$WORK/.env" ] || fail "cyfr up's first run wrote no .env"
[ -z "$(env_value CYFR_LINK)" ] || fail "cyfr up's first run turned the link on: CYFR_LINK=$(env_value CYFR_LINK)"
[ -n "$(env_value COMPOSE_PROJECT_NAME)" ] || fail "cyfr up's first run wrote no COMPOSE_PROJECT_NAME"
# The first run took the name it wrote; the project is the run's own instead.
docker volume rm "$(env_value COMPOSE_PROJECT_NAME)_cyfr-folder" >/dev/null || fail "cyfr up's first run did not mark its project as the folder's"
env_set COMPOSE_PROJECT_NAME "$RUN"
# docker-compose.yml as scripts/release/scaffold.sh lays it down: the seccomp
# profiles beside it, no project name of a checkout's, Locus in no profile.
python3 -I - "$ROOT/docker-compose.yml" "$WORK/docker-compose.yml" "$PROOF_NET" <<'PY'
import sys
text = open(sys.argv[1]).read()
for old, new, times in [
    ("seccomp=./apps/locus/keeper/seccomp/container.json", "seccomp=./container.seccomp.json", 1),
    ("seccomp=./apps/locus/keeper/seccomp/keeper.json", "seccomp=./keeper.seccomp.json", 1),
    ("name: cyfr-checkout\n\n", "", 1),
    ('    profiles: ["locus"]\n', "", 2),
    ("${CYFR_NET:-172.16.241}", sys.argv[3], 9),
    ("${CYFRD_IMAGE:?names the image, which docker build -f Dockerfile makes}", "${PROOF_APP_IMAGE:?set PROOF_APP_IMAGE}", 1),
]:
    assert text.count(old) == times, (old, text.count(old), times)
    text = text.replace(old, new)
open(sys.argv[2], "w").write(text)
PY
cp "$HERE/compose.yml" "$WORK/docker-compose.override.yml"
env_set CYFR_PORT "$PORT"
env_set CYFR_LINK on
env_set CYFR_DIRECTORY_URL "http://dir.test:$DIR_PORT"
env_set CYFR_PRIVATE_EGRESS_TARGETS "dir.test"
env_set PROOF_APP_IMAGE "$IMAGE"
env_set PROOF_LOCUS_IMAGE "$LOCUS_IMAGE"
env_set PROOF_GATEWAY "$GATEWAY"
env_set PROOF_HOUSES "$HOUSES"
env_set PROOF_RELAY "$RELAY"
[ -n "$(env_value CYFR_LINK_KEY)" ] && [ -n "$(env_value CYFR_LINK_SECRET)" ] || fail "cyfr up's first run minted no tunnel key or control secret"
ok "wrote $WORK/.env: CYFR_PORT=$PORT, CYFR_BROWSER=$(env_value CYFR_BROWSER), CYFR_LINK=on, the tunnel key and control secret minted"

step "the street with tailcat.dev's stand-in and two routers, then cyfrd, teller and link, started by cyfr up"
street up -d standin >"$WORK/up.log" 2>&1 || fail "the stand-in did not start: $(tail -n 20 "$WORK/up.log")"
# Reads a container's log whole before it matches, so that no early exit of the
# match fails the pipe.
logged() { local logs; logs="$("$@" 2>/dev/null)" && grep -q "$LOGGED" <<<"$logs"; }
standin_serves() { LOGGED='^serving$' logged street logs --no-log-prefix standin && [ -s "$WORK/relay/ca.pem" ]; }
await "the stand-in to serve" 60 standin_serves
# The server's house has its cable before its router is there, and the link, which
# trusts the stand-in's authority, starts with both.
compose up --no-start link >"$WORK/up.log" 2>&1 || fail "the server's house was not made: $(tail -n 20 "$WORK/up.log")"
street up -d >"$WORK/up.log" 2>&1 || fail "the routers did not start: $(tail -n 20 "$WORK/up.log")"
routes() { LOGGED='^routing$' logged street logs --no-log-prefix "$1"; }
await "the router of the server's house" 30 routes near-router
await "the router of the other house" 30 routes far-router
# cyfr up prints the setup link and the link, which carry the
# setup token and the pre-shared key: a failure prints none of them.
# It runs as over SSH, so the setup link has to come with what brings this
# machine's address to the person's own computer.
OVER_SSH="198.51.100.4 50000 203.0.113.7 22" cyfr_cli up --no-pull </dev/null >"$WORK/up.log" 2>&1 ||
  fail "cyfr up failed: $(grep -v -e 'cyfr://' -e '[█▀▄]' -e '/setup#' "$WORK/up.log" | tail -n 30)"
setup_line="$(grep -m1 -oE "http://localhost:${PORT}/setup#[0-9a-f]{64}" "$WORK/up.log" || true)"
[ -n "$setup_line" ] || fail "cyfr up printed no setup link for http://localhost:${PORT}/setup#<64-hex>: $(grep -v -e 'cyfr://' -e '[█▀▄]' -e '/setup#' "$WORK/up.log" | tail -n 20)"
grep -qF "  ssh -L $PORT:127.0.0.1:$PORT " "$WORK/up.log" || fail "cyfr up over SSH printed no ssh -L $PORT:127.0.0.1:$PORT line"
SETUP_TOKEN="${setup_line##*/setup#}"
[[ "$SETUP_TOKEN" =~ ^[0-9a-f]{64}$ ]] || fail "the setup link carried no 64-hex token"
link_held() { [ -n "$(held_link)" ]; }
await "cyfrd to hold the link the link service sent" 90 link_held
ok "cyfr up started the project and printed the setup link with its ssh -L line, the link serves, and its control channel is open"

step "region: the relay region the link chose is kept in the link service's own volume"
# The link service's starts, by the line each logs once it serves, and the
# region the last serves on.
starts() { compose logs --no-log-prefix link 2>/dev/null | grep -c 'serving tunnel port [0-9]* on relay region ' || true; }
last_region() { compose logs --no-log-prefix link 2>/dev/null | sed -n 's/.*serving tunnel port [0-9]* on relay region \([0-9]*\)$/\1/p' | tail -1; }
[ "$(last_region)" = "$REGION" ] || fail "the link serves on relay region $(last_region), not the stand-in's $REGION"
kept="$(region_exec cat /var/lib/cyfr-link/region)" || fail "the link service's region file does not read: $kept"
[ "$kept" = "$REGION" ] || fail "the link service keeps the relay region ${kept:-none}, not the one it serves on, $REGION"
ok "the link serves on the stand-in's relay region $REGION and keeps it in /var/lib/cyfr-link/region, its own volume"

step "relay: the link's map and relay are the stand-in's"
maps="$(street logs --no-log-prefix standin | grep '^map ' || true)"
asked="$(printf '%s\n' "$maps" | grep -cx 'map GET tailcat.dev Tailcat-Mode="server"' || true)"
[ "$asked" -ge 1 ] || fail "the stand-in served no map to a GET of https://tailcat.dev/derpmap.json with Tailcat-Mode: server: ${maps:-none}"
[ "$(printf '%s\n' "$maps" | grep -c . || true)" = "$asked" ] || fail "the stand-in served a map asked otherwise: $maps"
ok "the stand-in served https://tailcat.dev/derpmap.json $asked time(s), each a GET with Tailcat-Mode: server"
link="$(held_link)"
[[ $link == "cyfr://link/1/$PORT/tc"* ]] || fail "the link cyfrd holds is not a link to port $PORT"
tunnel_host "$link"
# The link carries the pre-shared key: it goes to the computers' file alone.
(umask 077 && printf '%s\n' "$link" >"$WORK/link.txt")
computer "$FAR" "$RUN-street_far"
computer "$NEAR" "${RUN}_link"
holds() { LOGGED='^holding$' logged docker logs "$1"; }
await "the computer in the other house" 30 holds "$FAR"
await "the computer in the server's house" 30 holds "$NEAR"
relay="$(docker exec "$FAR" /link-proof ask relay)" || fail "the computer read no relay from the link: $relay"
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

step "provisional: while no person is set up, a new installation is served /login and /device/websocket alone"
P="$(new_key "$FAR" provisional)"
ask "$FAR" provisional name=provisional
status="$(through_socket /login "$P")" || fail "the tunnel listener's socket did not answer: $status"
served "$status" || fail "cyfrd answered the provisional key's GET /login $status"
ok "cyfrd answers the provisional key's GET /login $status on its socket"

step "names: the link tells whoever is let in where the relay sees it, and no address of its own networks"
# Any key is let in while no person is set up, this one and no other step's.
near="$(docker inspect --format "{{(index .NetworkSettings.Networks \"${RUN}-street_street\").IPAddress}}" "$(street ps -q near-router)")"
[ -n "$near" ] || fail "the router of the server's house has no address on the street"
ask "$FAR" names "at=$near"

step "setup: the first person set up under the setup token ends what was provisional"
ask "$FAR" open name=provisional
out="$(person setup "directory=http://dir.test:$DIR_PORT" "stand_in=http://127.0.0.1:$DIR_PORT" "setup_token=$SETUP_TOKEN")"
PERSON="$(json "$out" identifier)"
TOKEN="$(json "$out" cookie)"
[ -n "$PERSON" ] && [ -n "$TOKEN" ] || fail "setup made no person and session"
ok "the first person $PERSON is set up under the setup token, with a session of theirs"
ask "$FAR" ended name=provisional
status="$(through_socket /login "$P")" || fail "the tunnel listener's socket did not answer: $status"
[ "$status" = 403 ] || fail "cyfrd answered the once provisional key's GET /login $status after setup, not 403"
ok "cyfrd answers the once provisional key's GET /login 403 on its socket"

step "unlisted: an installation on no list gets no connection"
U="$(new_key "$FAR" unlisted)"
ask "$FAR" unlisted name=unlisted
status="$(through_socket "$READY" "$U")" || fail "the tunnel listener's socket did not answer: $status"
[ "$status" = 403 ] || fail "cyfrd answered the unlisted key $status on its socket, not 403"
ok "the unlisted key gets no connection and cyfrd answers it 403 on its socket"

out="$(person join who=bob "owner_cookie=$TOKEN")"
BOB="$(json "$out" cookie)"
[ -n "$BOB" ] || fail "bob did not join: $out"

# The far computer is alice's, the near one bob's, and the installation on each
# has its person's name.
while read -r who at where; do
  step "added: $who's computer $where is let in by its link, and is served under its own key alone"
  L="$(new_key "$at" "$who")"
  ask "$at" unlisted "name=$who"
  is_expected "$at" "$who"
  ok "a computer of $who's is expected"
  theirs "$at" "$who" add
  ok "the home showed $who's device which one it is, and it said hello by their cyfr-dial and stands once they let it in"
  its_own "$at" "$who"

  step "removed: $who's device, once removed, hears so by the link, waits there, and hears nothing else"
  ask "$at" open "name=$who"
  theirs "$at" "$who" remove
  ok "$who removed the device via pairing.remove"
  ask "$at" removed "name=$who"
  theirs "$at" "$who" told
  ok "$who's device says hello and is told that it is no longer let in, and how it comes back"
  status="$(through_socket "$READY" "$L")" || fail "the tunnel listener's socket did not answer: $status"
  [ "$status" = 403 ] || fail "cyfrd answered the removed key $status, not 403"
  ok "cyfrd answers the removed key 403 on its socket"
  ask "$at" cut "name=$who" within=90
  theirs "$at" "$who" told
  ok "$who's device is told so as it comes again"

  step "back: let in again, $who's computer reaches the CYFR by the same installation, with no invitation open"
  theirs "$at" "$who" back
  theirs "$at" "$who" use
  ok "$who's device stands again, and nobody had to answer for it"
  ask "$at" reaches "name=$who" within=30
done <<EOF
alice $FAR in another house
bob $NEAR in the server's house
EOF

# Both computers do the step `$1` by their installation, with the words `$2...`.
both() {
  ask "$FAR" "$1" name=alice "${@:2}"
  ask "$NEAR" "$1" name=bob "${@:2}"
}
both_used() {
  theirs "$FAR" alice use
  theirs "$NEAR" bob use
  ok "both devices stand, and nobody had to answer for them"
}

step "restarted: the server started again, both computers reach it by themselves"
both holds
compose restart cyfrd teller link >"$WORK/again.log" 2>&1 || fail "the server did not start again: $(tail -n 20 "$WORK/again.log")"
both reaches within=90
both held
both_used
[ "$(held_link)" = "$link" ] || fail "after a restart cyfrd holds another link than the one it held before"
ok "cyfrd holds the link it held before"

step "relay gone: the far computer is told that it is the relay, the near one goes on without, and both do once it is back"
# A computer whose key was cut off has its direct path back only once the link has
# started again, as it has by now: until then what the CYFR sends it goes by the
# relay.
ask "$FAR" holds name=alice
ask "$NEAR" holds name=bob for=10
standin="$(street ps -q standin)"
docker network disconnect "${RUN}-street_street" "$standin" || fail "the relay was not taken from the street"
ask "$FAR" cutoff name=alice
ask "$NEAR" held name=bob goes=on
ask "$NEAR" reaches name=bob within=30
docker network connect --ip "$RELAY" "${RUN}-street_street" "$standin" || fail "the relay was not put back"
both reaches within=60
ask "$FAR" held name=alice
both_used

step "changed: whoever is connected hears the new link first, each computer stays let in by it, and the old one leads nowhere"
does "$NEAR" bob follow >"$WORK/follow.out" &
follows=$!
does "$FAR" alice follow >"$WORK/stops.out" 2>&1 &
stops=$!
is_following() { grep -q follows "$WORK/follow.out" || ! kill -0 "$follows" 2>/dev/null; }
await "bob's device to stand and hear how the home is reached" 60 is_following
is_standing() { grep -q follows "$WORK/stops.out" || ! kill -0 "$stops" 2>/dev/null; }
await "alice's device to stand and hear it" 60 is_standing
kill -0 "$stops" 2>/dev/null || fail "alice's device does not stand: $(tail -n 5 "$WORK/stops.out")"
# Her computer stops as if it was switched off, and its channel is not closed.
docker pause "$FAR" >/dev/null || fail "alice's computer was not stopped"
cyfr_cli access link rotate --yes </dev/null >"$WORK/rotate.log" 2>&1 || fail "cyfr access link rotate failed: $(grep -v -e 'cyfr://' -e '[█▀▄]' "$WORK/rotate.log" | tail -n 30)"
another_link() { local now; now="$(held_link)" && [ -n "$now" ] && [ "$now" != "$link" ]; }
await "cyfrd to hold another link" 90 another_link
link="$(held_link)"
docker unpause "$FAR" >/dev/null || fail "alice's computer did not go on"
wait "$stops" || true
wait "$follows" || fail "bob's device was told no new link"
[ "$(json "$(tail -n 1 "$WORK/follow.out")" link)" = "$link" ] || fail "bob's device was told another link than the one the home has now"
for says in "1 computer has the new link." "1 computer was off or locked and has no other way to CYFR. Open the new link in the CYFR app there."; do
  grep -qxF -- "$says" "$WORK/rotate.log" || fail "cyfr access link rotate does not say: $says"
done
ok "bob's device, which was connected, has the new link before the old one ended, and the command says so, and that alice's, which stopped a moment before, was off"
both unlisted
was="$HOSTPORT"
tunnel_host "$link"
[ "$HOSTPORT" = "$was" ] || fail "by its new link the CYFR has another name than it had"
printf '%s\n' "$link" >"$WORK/link.txt"
both again
both reaches within=60
both_used
its_own "$FAR" alice
its_own "$NEAR" bob

step "direct: between routers that keep a port a direct path opens, and a connection outlives the relay"
PORTS=kept
street up -d --no-deps --force-recreate near-router far-router >"$WORK/routers.log" 2>&1 || fail "the routers were not changed: $(tail -n 20 "$WORK/routers.log")"
await "the router of the server's house" 30 routes near-router
await "the router of the other house" 30 routes far-router
# A new router knows nothing of the link's connection to the relay, which the
# link's library gives up once nothing came by it for two minutes at the most.
ask "$FAR" reaches name=alice within=150
ask "$FAR" holds name=alice for=20
docker network disconnect "${RUN}-street_street" "$standin" || fail "the relay was not taken from the street"
ask "$FAR" held name=alice goes=on
docker network connect --ip "$RELAY" "${RUN}-street_street" "$standin" || fail "the relay was not put back"
ask "$FAR" reaches name=alice within=60

# `$1`'s person, at the computer `$2`, replaces everything of their account.
replaces() {
  local out
  its_own "$2" "$1"
  out="$(person replace "who=$1" "stand_in=http://127.0.0.1:$DIR_PORT" "computer.container=$2" "computer.installation=$1" \
    "computer.key=$(cat "$WORK/$1.key")" "computer.origin=http://$HOSTPORT" "computer.home_key=$HOME_KEY")" || fail "$1 did not replace everything"
  [ -n "$(json "$out" device)" ] || fail "$1's computer answered $out"
  ok "$1 replaced everything of their account, and their computer is told that it is no longer let in"
  ask "$2" removed "name=$1"
  theirs "$2" "$1" back
  ok "$1's computer is let back in by $1's new passkey, and nobody had to open the door"
  ask "$2" reaches "name=$1" within=30
}

step "replaced: alice replaced everything of her account, and her only computer keeps its place at the link"
replaces alice "$FAR"

step "returned: a setup link lets somebody new in by the private link, where people are there already"
R="$(new_key "$FAR" carol)"
ask "$FAR" unlisted name=carol
cyfr_cli setup-link --yes </dev/null >"$WORK/setup-again.log" 2>&1 || fail "cyfr setup-link failed: $(grep -v -e 'cyfr://' -e '/setup#' "$WORK/setup-again.log" | tail -n 20)"
AGAIN_TOKEN="$(sed -nE 's|.*/setup#([0-9a-f]{64}).*|\1|p' "$WORK/setup-again.log" | tail -1)"
[ -n "$AGAIN_TOKEN" ] || fail "cyfr setup-link printed no setup link"
await "cyfrd to hold a link again after cyfr setup-link" 90 link_held
out="$(person returns who=carol "directory=http://dir.test:$DIR_PORT" "stand_in=http://127.0.0.1:$DIR_PORT" "setup_token=$AGAIN_TOKEN" \
  "computer.container=$FAR" "computer.installation=carol" "computer.key=$R" "computer.origin=http://$HOSTPORT" "computer.home_key=$HOME_KEY")" || fail "carol does not come in by the setup link"
[ -n "$(json "$out" device)" ] || fail "carol's computer answered $out"
ok "carol's computer, which was on no list, came by the private link with the setup link, and she administers the CYFR"
its_own "$FAR" carol
status="$(through_socket /login "$U")" || fail "the tunnel listener's socket did not answer: $status"
[ "$status" = 403 ] || fail "cyfrd answered an unlisted key $status once the setup link was used, not 403"
ok "once it is used, nobody else comes by it"

step "kept: with a second region on offer, the link service started again, then made again, keeps its region and its link"
: >"$WORK/relay/next"
maps="$(street logs --no-log-prefix standin | grep -c ' next$' || true)"
same_link() {
  await "cyfrd to hold a link again after $1" 90 link_held
  [ "$(held_link)" = "$link" ] || fail "after $1 cyfrd holds another link than the one it held before"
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
offered="$(street logs --no-log-prefix standin | grep -c ' next$' || true)"
[ "$offered" -ge $((maps + 2)) ] || fail "the stand-in served its second map to $((offered - maps)) start(s) of the link, not both"
ok "both starts were served the map a start that chooses its region would have taken region $NEXT from"
before="$(starts)"
: >"$WORK/relay/away"
compose restart link >"$WORK/away.log" 2>&1 || fail "the link service did not start again: $(tail -n 20 "$WORK/away.log")"
await "the link service to serve while tailcat.dev gives no map" 90 started_again
same_link "a start that was given no map"
rm "$WORK/relay/away"
street logs --no-log-prefix standin | grep -qx away || fail "the stand-in was asked for no map while it gave none"
LOGGED='the service runs by the one kept in /var/lib/cyfr-link/relays.json$' logged compose logs --no-log-prefix link || fail "the link service does not say that it runs by the map it kept"
ok "given no map, the link service serves by the one it kept, on relay region $REGION, and cyfrd holds the link it held before"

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
grep -q "Restoring the private link's relay region" "$WORK/restore.log" || fail "cyfr restore put no region back: $(tail -n 40 "$WORK/restore.log")"
same_link "cyfr restore with the link's volume gone"
kept="$(region_exec stat -c '%u:%g %a %s' /var/lib/cyfr-link/region)" || fail "the restored region file does not read: $kept"
[ "$kept" = "10003:10001 600 $((${#REGION} + 1))" ] || fail "the restored region file is '$kept' (owner, mode, size), not 10003:10001 600"
[ "$(region_exec cat /var/lib/cyfr-link/region)" = "$REGION" ] || fail "the restored region file does not hold $REGION"
left="$(docker ps -a --filter "label=com.docker.compose.project=$RUN" --filter "label=com.docker.compose.oneoff=True" --format '{{.Names}}')"
[ -z "$left" ] || fail "the restore left a one-off container: $left"
ok "restored into a volume compose made anew, the region file is 10003:10001 600, the link serves on relay region $REGION, and cyfrd holds the link it held before"

step "every step held"
