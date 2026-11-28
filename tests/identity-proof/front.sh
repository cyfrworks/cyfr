# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The directories' fronts for the cells, sourced after tests/release-boot/
# release.sh and tests/browser/harness.sh (by run.sh, and by a proof that
# reuses it, as tests/join-proof/ does). Each directory a proof runs is
# declared once, by its name (`identity_directory`), and its front stands
# on a loopback address of the run's own, which the cells reach it at:
# the run's pid written into 127.128.0.0/9 (`identity_front_address`), so
# runs alive at once, of one proof or of several, never share an address,
# and nothing is taken that an ended run must give back. Each front is
# one container of the pinned Playwright image, `cyfr-identity-front-
# <run>-<name>`, running front.mjs on the host network as root, so it may
# listen on port 443 of that address. It presents the certificate the
# run's authority issued for the directory's name and forwards to a
# listener on 127.0.0.1: a cell's proxy listener, or the account service
# the run stands up (`identity_standin`). Cells reach it by name through
# their ERL_INETRC (cells.sh), so no DNS, /etc/hosts or other system
# configuration is read or changed.
#
# The account service of the proofs that source this file is the cyfr.run
# stand-in (tests/registry-stand-in/standin.py), serving this tree's
# account pages, never a CYFR: a CYFR keeps no accounts. The browsers never use a front:
# they reach every home, and the account service as a routed name
# (harness.sh `browser_routed`), through the harness's own proxy.

# Each declared directory: its front address, and its control port.
declare -A IDENTITY_FRONTS=()
declare -A IDENTITY_FRONT_CONTROLS=()
# Each started front's container, by directory.
declare -A IDENTITY_FRONT_NAMES=()
# Each started account service's pid, by directory.
declare -A IDENTITY_STANDINS=()

# The front address of this run's directory number `$1` (0 or 1): 127,
# then one bit for the directory and the 22 bits of the run's pid, which
# no other process alive in the host's pid namespace holds. Proofs
# started in containers that share the host's network may hold one pid
# and so one address; the second then fails at its front's own step. The
# pid whose second address would be the block's broadcast address,
# 127.255.255.255, is refused. 127.128.0.0/9 lies apart from every other
# loopback address the checks stand on (127.0.0.1, 127.78.0.0/16,
# 127.79.0.0/16).
identity_front_address() {
  local n="$1"
  [ "$n" -lt 2 ] || fail "a run has two front addresses, and both are taken"
  [ "$$" -lt 4194303 ] || fail "the run's pid $$ does not fit a front's address"
  printf '127.%s.%s.%s' $((128 + 64 * n + ($$ >> 16))) $((($$ >> 8) & 255)) $(($$ & 255))
}

# Declare the directory `$1` (its hostname), reached at a front address of
# this run's own, or at the address `$3` when one is given (Docker's
# default bridge gateway, which a CYFR in a container reaches and a run's
# own two addresses do not leave room for: a second run on one machine
# meets the first there, at its front's own step), its control listener
# on port `$2` (9443) of the same address. Every directory is declared
# before any cell that reaches one is configured (cells.sh).
identity_directory() {
  local host="$1" control="${2:-9443}" address="${3:-}"
  [[ "$host" == *.test ]] || fail "a directory's name is a .test name, not '$host'"
  [ -z "${IDENTITY_FRONTS[$host]:-}" ] || fail "the directory $host is declared already"
  [ -n "$address" ] || address="$(identity_front_address "${#IDENTITY_FRONTS[@]}")"
  IDENTITY_FRONTS[$host]="$address"
  IDENTITY_FRONT_CONTROLS[$host]="$control"
}

# The control listener of directory `$1`'s front.
identity_front_control() {
  local host="$1"
  [ -n "${IDENTITY_FRONTS[$host]:-}" ] || fail "no directory $host is declared"
  printf 'http://%s:%s' "${IDENTITY_FRONTS[$host]}" "${IDENTITY_FRONT_CONTROLS[$host]}"
}

# The account service `$1` (a declared directory's hostname): the cyfr.run
# stand-in on 127.0.0.1 at a port it picks, its origin https://$1, serving
# the account pages this tree built (apps/cyfr/priv/static/account), its
# state, ready file and log in `$WORK/standin-$1/`; the browsers' routed
# name `${1%%.*}` (`browser_routed`, which issues its certificate); and
# its front. The cells' inetrc and egress lines are as
# `identity_reaches_directory` writes them (cells.sh). It stops with the
# fronts (`identity_front_stop`). One that ends, or does not serve within
# 30 s, fails the run.
identity_standin() {
  local host="$1" dir pid port closes=$((SECONDS + 30))
  [ -n "${IDENTITY_FRONTS[$host]:-}" ] || fail "no directory $host is declared: identity_directory comes first"
  [ -z "${IDENTITY_STANDINS[$host]:-}" ] || fail "the account service $host is started already"
  dir="$WORK/standin-$host"
  mkdir -p "$dir"
  python3 -I "$ROOT/tests/registry-stand-in/standin.py" --address 127.0.0.1 --port 0 \
    --state "$dir/state.json" --ready-file "$dir/ready" \
    --origin "https://$host" --pages "$ROOT/apps/cyfr/priv/static/account" \
    </dev/null >>"$dir/log" 2>&1 &
  pid=$!
  IDENTITY_STANDINS[$host]="$pid"
  until [ -s "$dir/ready" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      tail -n 20 "$dir/log" >&2 || true
      fail "the account service $host ended before it served"
    fi
    [ "$SECONDS" -lt "$closes" ] || fail "the account service $host did not serve within 30 s"
    sleep 0.1
  done
  port="$(cat "$dir/ready")"
  browser_routed "${host%%.*}" "$host" "$port"
  identity_front_start "$host" "$port"
}

# The listener of the account service `$1` (`identity_standin`), as its
# operator reaches it: http://127.0.0.1:PORT, with no front.
identity_standin_url() {
  local host="$1"
  [ -n "${IDENTITY_STANDINS[$host]:-}" ] || fail "no account service $host is started"
  printf 'http://127.0.0.1:%s' "$(cat "$WORK/standin-$host/ready")"
}

# Start the front of the directory `$1` (its hostname, whose certificate
# the run's authority issued: `browser_home` for a cell, `browser_routed`
# for an account service), forwarding to port `$2` of 127.0.0.1, at the
# address its directory was declared at. The container is named for this
# run and that directory, and removed by `identity_front_stop`. Its health
# answer carries a token made for this start, so a stale or concurrent
# front on the same address, which answers without it, is never taken for
# this one: the start fails once its own container has stopped (it could
# not listen) or a minute passes.
identity_front_start() {
  local host="$1" port="$2" name control token health
  [ -n "${IDENTITY_FRONTS[$host]:-}" ] || fail "no directory $host is declared: identity_directory comes first"
  [[ "$port" =~ ^[0-9]+$ ]] || fail "the front of $host forwards to no port, but '$port'"
  [ -f "$BROWSER_AUTHORITY/$host.pem" ] || fail "no certificate for $host: issue it first"
  name="${PROOF_RUN_PREFIX:-}cyfr-identity-front-$$-${host//./-}"
  control="$(identity_front_control "$host")"
  token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  [[ "$token" =~ ^[0-9a-f]{32}$ ]] || fail "no token for the front of $host"
  docker rm -f "$name" >/dev/null 2>&1 || true
  browser_image || fail "the Playwright image could not be pulled"
  docker run -d --name "$name" --network host -u 0 \
    -v "$BROWSER_AUTHORITY:/authority:ro" -v "$ROOT/tests/identity-proof:/front:ro" \
    "$PLAYWRIGHT_IMAGE" \
    node /front/front.mjs "${IDENTITY_FRONTS[$host]}:443" "${IDENTITY_FRONT_CONTROLS[$host]}" "$host" \
    "/authority/$host.pem" "/authority/$host.key" "$port" "$token" >/dev/null ||
    fail "the front of $host did not start"
  IDENTITY_FRONT_NAMES[$host]="$name"
  local closes=$((SECONDS + 60))
  while [ "$SECONDS" -lt "$closes" ]; do
    health="$(curl -fsS -m 2 "$control/health" 2>/dev/null)" || health=""
    if [ -n "$health" ] && [ "$(field "$health" token 2>/dev/null)" = "$token" ]; then
      return 0
    fi
    if [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" != true ]; then
      docker logs "$name" >&2 || true
      fail "the front of $host stopped before it answered on $control${health:+, where another front answers}"
    fi
    sleep 1
  done
  docker logs "$name" >&2 || true
  fail "the front of $host did not answer on $control${health:+: another front answers there}"
}

# Break directory `$1` on purpose (front.mjs): `$2` is none or down.
identity_front_fault() {
  local host="$1" mode="$2" answer
  answer="$(curl -fsS -m 5 -X POST -H 'content-type: application/json' \
    --data "{\"mode\":\"$mode\"}" "$(identity_front_control "$host")/fault")" ||
    fail "the front of $host took no fault '$mode'"
  printf '%s' "$answer" | grep -q "\"$mode\"" || fail "the front of $host answered '$answer' to '$mode'"
}

# Every request that reached directory `$1`'s front, as JSON.
identity_front_seen() {
  curl -fsS -m 5 "$(identity_front_control "$1")/seen"
}

# Every front this run started, removed, and every account service it
# started stopped, by SIGTERM, which it takes, killed after five seconds.
identity_front_stop() {
  local host pid _
  for host in "${!IDENTITY_FRONT_NAMES[@]}"; do
    docker rm -f "${IDENTITY_FRONT_NAMES[$host]}" >/dev/null 2>&1 || true
    unset "IDENTITY_FRONT_NAMES[$host]"
  done
  for host in "${!IDENTITY_STANDINS[@]}"; do
    pid="${IDENTITY_STANDINS[$host]}"
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 50); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    unset "IDENTITY_STANDINS[$host]"
  done
}
