# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# What the consent proofs have in common: each one's run.sh names itself in
# PROOF and sources this file, which makes the run's scratch directory, sources
# the release's and the browser's harness and takes away whatever the run
# started when it ends, however it ends. The proofs are identity, join, pairing,
# share, file-offer, approval, handle and publish.
#
# A proof reaches a home by its public doors alone, `/auth/*`,
# `/api/v2/call/*`, `/sync` and `/device/websocket`, and reads none of its rows.
#
# Environment, for each of them: PROOF_OUT is another folder for what a proof in
# a browser asks and is answered, which goes when it ends,
# RELEASE_BOOT_SKIP_BUILD=1 reuses a release of the same tree,
# RELEASE_BOOT_IMAGE takes it out of an image, and RELEASE_BOOT_KEEP=1 keeps the
# scratch directory.

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-${PROOF:?which proof this is}-proof-XXXXXX")"
# shellcheck source=../release-boot/release.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../release-boot/release.sh"
# shellcheck source=../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"
OUT="${PROOF_OUT:-$WORK/out}"
PROOF_PID=""
# What cyfr.run keeps its rows in, where a proof runs its code:
# postgres:16-alpine.
REGISTRY_DATABASE_IMAGE="postgres@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93"
# The container that stands for the world outside, if the proof has one.
WORLD=""

cleanup() {
  local code=$? cell log
  [ -z "$PROOF_PID" ] || kill "$PROOF_PID" 2>/dev/null || true
  stop_proof_container
  if [ "$code" -ne 0 ]; then
    for cell in ${SERVER_CELLS[@]+"${SERVER_CELLS[@]}"}; do
      # A Locus's log is there once it was stopped.
      cell_locus_stop "$cell" || true
      for log in "$cell"/{boot,locus}.log; do
        [ -f "$log" ] || continue
        echo "----- the last lines of $log -----" >&2
        tail -n 30 "$log" | redact_log "$cell" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
      done
    done
  fi
  ( server_stop ) || [ "$code" -ne 0 ] || code=1
  # What a proof started that is its own alone.
  ! declare -F proof_leaves >/dev/null || proof_leaves || true
  [ -z "$WORLD" ] || docker rm --force "$WORLD" >/dev/null 2>&1 || true
  rm -f "$OUT"/ask-* "$OUT"/answer-* 2>/dev/null || true
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then echo "kept $WORK"; else rm -rf "${WORK:?}"; fi
  exit "$code"
}
trap cleanup EXIT

# The token of cell `$1`'s setup link, for an ask's answer. The link is good
# once, and the file that has it goes with its use.
proof_setup_token() {
  local link
  link="$(cat "$1/setup" 2>/dev/null)" || fail "the operator of CYFR $1 has no setup link that is not used"
  LOG_SECRETS+=("${link##*#}")
  ANSWER="{\"token\": \"${link##*#}\"}"
  rm "$1/setup"
}

# Runs this proof's proof.mjs in the Playwright image, answering what it asks
# by the function `$1`. Its arguments are the folder it asks in, the address of
# the account's pages and `$2...`. A step that does not hold fails the run.
proof_in_browser() {
  local answers="$1"
  shift
  mkdir -p "$OUT"
  rm -f "$OUT"/ask-* "$OUT"/answer-*
  playwright_run "$PROOF-proof" proof.mjs /out "$DIRECTORY_URL" "$@" &
  PROOF_PID=$!
  proof_await "$answers"
  [ "$PROOF_STATUS" = 0 ] || fail "a step of the $PROOF proof does not hold"
}

# Runs this proof's proof.mjs on this machine for cell `$1`, whose people it
# signs in by their own keys; `$2...` are its arguments. What it makes that no
# log may have it writes a line each to the file PROOF_SECRETS names, before a
# home is told any of it, and however it ends they are among LOG_SECRETS.
proof_at_home() {
  local cell="$1" secrets="$WORK/proof-secrets" status=0
  local -a made=()
  (umask 077 && : >"$secrets")
  PROOF_SECRETS="$secrets" CELL_ACCOUNTS="$(cell_accounts_file "$cell")" \
    node "$ROOT/tests/$PROOF-proof/proof.mjs" "$@" || status=$?
  mapfile -t made <"$secrets"
  rm "$secrets"
  LOG_SECRETS+=(${made[@]+"${made[@]}"})
  [ "$status" = 0 ] || fail "a step of the $PROOF proof does not hold"
  # A world that is called with keys, and none to look for, is nothing looked at.
  [ -z "$WORLD" ] || [ "${#made[@]}" -gt 0 ] || fail "the $PROOF proof says no key that its logs are held to not having"
}

# Has `node $1 ARGUMENTS...` stand for the world outside, as a container of
# Docker's own network: at a private address, WORLD_ADDRESS, where it may have
# port 443, whichever other run has one. `$2` is the folder it reads, mounted at
# /world, and the rest are its arguments. It serves once /world/ready is there.
proof_world() {
  local script="$1" folder="$2" closes
  shift 2
  # Fetched first, as every image is: it is large, and a start is not.
  browser_image || fail "the Playwright image could not be pulled"
  WORLD="${PROOF_RUN_PREFIX:-}cyfr-$PROOF-world-$$"
  docker run --detach --name "$WORLD" --user "$(id -u):$(id -g)" --sysctl net.ipv4.ip_unprivileged_port_start=0 \
    --read-only --cap-drop ALL --security-opt no-new-privileges --volume "$folder:/world" \
    --volume "$script:/world.mjs:ro" "$PLAYWRIGHT_IMAGE" node /world.mjs "$@" >/dev/null ||
    fail "the world outside did not start"
  closes=$((SECONDS + 30))
  until [ -e "$folder/ready" ]; do
    if [ "$(docker inspect --format '{{.State.Running}}' "$WORLD" 2>/dev/null)" != true ] || [ "$SECONDS" -ge "$closes" ]; then
      docker logs "$WORLD" >&2 || true
      fail "the world outside does not serve"
    fi
    sleep 0.1
  done
  WORLD_ADDRESS="$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$WORLD")"
  [[ "$WORLD_ADDRESS" =~ ^[0-9.]+$ ]] || fail "the world outside has no address"
}

# Stops the home of cell `$1`, which closes by itself.
proof_closes() {
  server_stop "$1"
  [ "$(cat "$1/exit")" = 0 ] || fail "the home of ${1##*/} closed with $(cat "$1/exit"), not 0"
}

# Stops every home of the run, holds each to having closed by itself, and its
# logs to having none of the run's secrets, those of LOG_SECRETS.
proof_ends() {
  local cell log secret
  local -a cells=("${SERVER_CELLS[@]}")
  server_stop
  for cell in "${cells[@]}"; do
    [ "$(cat "$cell/exit")" = 0 ] || fail "the home of ${cell##*/} closed with $(cat "$cell/exit"), not 0"
    for log in "$cell"/{boot,locus}.log; do
      [ -f "$log" ] || continue
      for secret in ${LOG_SECRETS[@]+"${LOG_SECRETS[@]}"}; do
        ! grep -qF -- "$secret" "$log" || fail "a log of ${cell##*/} has a secret of the run's"
      done
    done
  done
}

# The world outside of a proof whose runs use a credential: https://api.openai.com
# (../approval-proof/world.mjs), in `$WORK/world`. `proof_reaches_world` has
# cell `$1`, whose home is not open, find it there, with a Locus of its own.
proof_model_world() {
  local ca="$WORK/world-authority" leaf="$WORK/world/tls"
  mkdir -p "$WORK/world"
  # An authority of its own, which vouches for that name and for no other: the
  # harness's is good for .test alone.
  (umask 077 &&
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj "/CN=CYFR proof world" \
      -addext "nameConstraints=critical,permitted;DNS:api.openai.com" -keyout "$ca.key" -out "$ca.pem" &&
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=api.openai.com -keyout "$leaf.key" -out "$ca.csr" &&
    openssl x509 -req -in "$ca.csr" -CA "$ca.pem" -CAkey "$ca.key" -set_serial "0x$(openssl rand -hex 16)" -days 1 -out "$leaf.crt" \
      -extfile <(printf '%s\n' subjectAltName=DNS:api.openai.com basicConstraints=critical,CA:FALSE extendedKeyUsage=serverAuth)) 2>/dev/null ||
    fail "the world outside has no certificate"
  proof_world "$ROOT/tests/approval-proof/world.mjs" "$WORK/world"
}
proof_reaches_world() {
  cell_outside "$1" "$WORK/world-authority.pem" "api.openai.com=$WORLD_ADDRESS"
  cell_locus "$1"
  # Locus is another user than this one, whose umask may have shut the folder.
  chmod a+rx "$LOCUS_BINS"
}
