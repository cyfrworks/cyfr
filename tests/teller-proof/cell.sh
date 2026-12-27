# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# One real release cell per proof. The disposable relay has port 443 on its
# own internal network, with no published port. TLS terminates at the test
# driver, over a socket in a private directory. No name needs public DNS.
export RELEASE_BOOT_STACK=v2
WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-backend-XXXXXX")"
# shellcheck source=tests/release-boot/release.sh
source tests/release-boot/release.sh
CELL="$WORK/cell"
EDGE="$V2_RUN-outside"
SOCKET="$(mktemp -d /tmp/cyfr-world-XXXXXXXX)"

cleanup() {
  local status=$? log
  (server_stop) || status=1
  if [ "$status" -ne 0 ]; then
    if [ -s "$WORK/redactions" ]; then
      mapfile -t -O "${#LOG_SECRETS[@]}" LOG_SECRETS <"$WORK/redactions"
    fi
    for log in boot.log locus.log; do
      [ -s "$CELL/$log" ] || continue
      echo "----- $log -----" >&2
      tail -n 80 "$CELL/$log" | redact_log "$CELL" >&2 || echo "could not redact $log" >&2
    done
  fi
  docker rm -f "$EDGE" >/dev/null 2>&1 || true
  docker network rm "$EDGE" >/dev/null 2>&1 || true
  rm -rf "${SOCKET:?}" "${WORK:?}"
  exit "$status"
}
trap cleanup EXIT

outside() {
  local ip name deadline subnet attempt
  local -a hosts=() names=()
  # Like the slice, take a private subnet of our own. Docker's default
  # pools can be full when several stacks run on this machine.
  for attempt in {1..10}; do
    subnet="10.$((RANDOM % 256)).$((RANDOM % 256)).0/29"
    docker network create --internal --subnet "$subnet" "$EDGE" >/dev/null && break
    [ "$attempt" -lt 10 ] || fail "the outside relay has no network"
  done
  docker run -d --name "$EDGE" --network "$EDGE" --read-only --cap-drop ALL \
    --user "$(id -u):$(id -g)" --security-opt no-new-privileges \
    --sysctl net.ipv4.ip_unprivileged_port_start=0 -v "$SOCKET:/outside:ro" node:22-slim \
    node -e 'const net = require("node:net"); net.createServer(client => {
      const peer = net.connect("/outside/tls");
      client.on("error", () => peer.destroy()).on("close", () => peer.destroy());
      peer.on("error", () => client.destroy()).on("close", () => client.destroy());
      client.pipe(peer).pipe(client);
    }).listen(443, () => console.log("listening"))' >/dev/null
  deadline=$((SECONDS + 30))
  until docker logs "$EDGE" 2>&1 | grep -Fx listening >/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ] || [ "$(docker inspect -f '{{.State.Running}}' "$EDGE")" != true ]; then
      docker logs "$EDGE" >&2 || true
      fail "the outside relay did not start"
    fi
    sleep 0.1
  done
  ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$EDGE")"
  [[ "$ip" =~ ^[0-9.]+$ ]] || fail "the outside has no address"
  for name in "$@"; do
    names+=("DNS:$name")
    hosts+=("$name=$ip")
  done
  local key=(-newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes)
  openssl req -x509 "${key[@]}" -days 1 -subj /CN=Proof -keyout "$WORK/ca.key" -out "$WORK/ca.pem" 2>/dev/null
  openssl req "${key[@]}" -subj "/CN=$1" -keyout "$WORK/world.key" -out "$WORK/world.csr" 2>/dev/null
  (IFS=,; echo "subjectAltName=${names[*]}") >"$WORK/names"
  openssl x509 -req -in "$WORK/world.csr" -CA "$WORK/ca.pem" -CAkey "$WORK/ca.key" -CAcreateserial \
    -days 1 -extfile "$WORK/names" -out "$WORK/world.pem"
  cell_outside "$CELL" "$WORK/ca.pem" "${hosts[@]}"
  if [[ " $* " == *" wss.slack.com "* ]]; then
    cell_describe "$CELL" "$(node -p 'JSON.stringify({chat_socket_roots:[require("fs").readFileSync(process.argv[1],"utf8")]})' "$WORK/ca.pem")"
  fi
}

prove() {
  local suite=$1 pass
  release_build
  # The account log reader reaches the cell at this address.
  if [ "$suite" = card ]; then CELL_DIRECTORY_ADDRESS=127.0.0.1; fi
  cell_new "$CELL"
  cell_hostname "$CELL" home.test
  cell_locus "$CELL"
  # The two public binaries must be traversable by the Locus UID even under umask 077.
  chmod 0755 "$V2_LOCUS_BINS"
  case "$suite" in
    teller) outside registry.test recipient.test ;;
    shared-thread) outside api.openai.com ;;
    chat) outside api.openai.com api.telegram.org discord.com gateway.discord.gg gateway-slice.discord.gg graph.facebook.com slack.com wss.slack.com ;;
    card) outside registry.test recipient.test api.telegram.org ;;
    *) fail "unknown proof" ;;
  esac
  cell_seed "$CELL" '{"administrator":"admin","people":["alice","bob","cara"]}' >/dev/null
  export CELL_ACCOUNTS
  CELL_ACCOUNTS="$(cell_accounts_file "$CELL")"
  for pass in first second; do
    server_start "$CELL"
    node "tests/$suite-proof/proof.mjs" "$WORK" "$SOCKET/tls" "$pass" \
      "$(v2_container "$CELL" cyfrd)" "$(v2_container "$CELL" teller)"
    server_stop "$CELL"
    [ "$(cat "$CELL/exit")" = 0 ] || fail "home did not close cleanly"
    case "$suite:$pass" in
      card:first) cell_admin "$CELL" restore-declare >/dev/null ;;
      teller:first) ;;
      *) break ;;
    esac
  done
  if [ "$suite" = teller ]; then node tests/teller-proof/closed.mjs "$WORK"; fi
  step "$suite passed"
}
