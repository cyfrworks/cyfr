# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The front the proof's homes reach cyfr.run at, sourced by run.sh after
# tests/release-boot/release.sh and tests/browser/harness.sh. It is one
# container of the pinned Playwright image, `cyfr-handle-front-<run>`, running
# front.mjs on the host's network as root, so that it may listen on port 443 of
# a loopback address of the run's own. It presents the certificate the run's
# authority issued for the name and forwards to a listener on 127.0.0.1. The
# homes find the name at that address (`cell_directory`), so no DNS, /etc/hosts
# or other system configuration is read or changed. The browsers never use it:
# they reach every name through the harness's own proxy.

# The front's container, once there is one.
FRONT=""

# The run's front address, in FRONT_ADDRESS: 127, one bit and the 22 bits of the
# run's pid, which no other process alive in the host's pid namespace holds, so
# that runs alive at once never share one and nothing is taken that an ended run
# must give back. Proofs started in containers that share the host's network may
# hold one pid and so one address; the second then fails as its front starts.
# 127.128.0.0/9 lies apart from every other loopback address the checks stand on
# (127.0.0.1, 127.78.0.0/16, 127.79.0.0/16).
[ "$$" -lt 4194303 ] || fail "the run's pid $$ does not fit a front's address"
FRONT_ADDRESS="127.$((128 + ($$ >> 16))).$((($$ >> 8) & 255)).$(($$ & 255))"

# Starts the front of the name `$1`, whose certificate the run's authority
# issued (`browser_routed`), forwarding to port `$2` of 127.0.0.1. Its health
# answer carries a token made for this start, so another front on the same
# address, which answers without it, is never taken for this one: the start
# fails once its own container has stopped (it could not listen) or a minute
# passes.
front_start() {
  local host="$1" port="$2" control token health closes=$((SECONDS + 60))
  [[ "$port" =~ ^[0-9]+$ ]] || fail "the front of $host forwards to no port, but '$port'"
  [ -f "$BROWSER_AUTHORITY/$host.pem" ] || fail "no certificate for $host: issue it first"
  control="http://$FRONT_ADDRESS:9443"
  token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  browser_image || fail "the Playwright image could not be pulled"
  FRONT="${PROOF_RUN_PREFIX:-}cyfr-handle-front-$$"
  docker run -d --name "$FRONT" --network host -u 0 \
    -v "$BROWSER_AUTHORITY:/authority:ro" -v "$ROOT/tests/handle-proof:/front:ro" \
    "$PLAYWRIGHT_IMAGE" \
    node /front/front.mjs "$FRONT_ADDRESS" "/authority/$host.pem" "/authority/$host.key" "$port" "$token" >/dev/null ||
    fail "the front of $host did not start"
  while [ "$SECONDS" -lt "$closes" ]; do
    health="$(curl -fsS -m 2 "$control/health" 2>/dev/null)" || health=""
    [ "$health" != "$token" ] || return 0
    if [ "$(docker inspect -f '{{.State.Running}}' "$FRONT" 2>/dev/null)" != true ]; then
      docker logs "$FRONT" >&2 || true
      fail "the front of $host stopped before it answered on $control${health:+, where another front answers}"
    fi
    sleep 0.2
  done
  docker logs "$FRONT" >&2 || true
  fail "the front of $host did not answer on $control${health:+: another front answers there}"
}

front_stop() {
  [ -z "$FRONT" ] || docker rm -f "$FRONT" >/dev/null 2>&1 || true
}
