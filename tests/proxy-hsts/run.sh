#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The repository's Caddyfile (deploy/v2/Caddyfile under RELEASE_BOOT_STACK=v2,
# root Caddyfile otherwise), unmodified and mounted where the compose file
# mounts it, runs in the Caddy image that compose file's caddy service names,
# in front of a stub upstream (a Unix socket at /run/cyfr-edge/http.sock on V2,
# cyfr:$CYFR_PROXY_PORT on a private Docker network on V1).
# The stub sends a Strict-Transport-Security value of its own, as an
# upstream that set one would. The proof asserts:
#
#   loads     the file loads with CADDY_ACME_EMAIL empty, as compose passes
#             it by default, and unset, registering no email either way, and
#             registers the email when one is given
#   proxied   behind a TLS host, a response over HTTPS carries
#             Strict-Transport-Security once, with the canonical value
#             (contracts/vectors/transport_security.json on V2,
#             CyfrWeb.Plugs.ApiSecurityHeaders on V1); on V2, 404 keeps it,
#             an upstream 421 carries none, and compressible responses encode
#             with zstd/gzip; on V1, the upstream answers on a port other than
#             the proxy listener's default
#   upstream  the upstream's own header (X-Upstream) passes through
#   redirect  plain HTTP on the host answers a redirect to https
#   error     with the upstream gone, Caddy's own 502 over HTTPS carries the
#             same header once
#   loopback  CYFR_HOST=localhost with an empty email:
#             the file loads, serves TLS from Caddy's local CA and redirects
#             plain HTTP, and no response over TLS carries the header, the
#             upstream's own included
#   deep      CYFR_HOST=a.b.localhost, a .localhost name below the first
#             label, gets no header over TLS, asked as itself and in mixed
#             case; on V2, every host and refused host in
#             contracts/vectors/transport_security.json matches the adapted
#             matcher
#
# No host takes its certificate from ACME, and every HTTPS request trusts
# its proxy's local CA root alone. localhost and every .localhost name are
# local CA names of Caddy's own. For the TLS host cyfr.test the proof adds
# the `local_certs` global option without changing the file: Caddy
# substitutes {$CADDY_ACME_EMAIL} into the file's text before it parses it,
# so a value that closes the email's quote, puts `local_certs` on a line of
# its own and opens a comment on the next turns the file's closing quote
# into that comment.
#
# Usage: [RELEASE_BOOT_STACK=v2] tests/proxy-hsts/run.sh
# Needs docker with a daemon it can reach, the compose file's Caddy image
# (pulled when absent), and curl. Without one it names the missing
# prerequisite and exits 77: the proof did not run, which is neither a pass
# nor a failure. A failed assertion exits 1.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
STACK="${RELEASE_BOOT_STACK:-v1}"
case "$STACK" in
  v1 | v2) ;;
  *)
    echo "::error::RELEASE_BOOT_STACK must be unset, 'v1', or 'v2' (got '$STACK')" >&2
    exit 2
    ;;
esac
TLS_HOST=cyfr.test
# Not the proxy listener's default, so the proxy must read CYFR_PROXY_PORT
# to reach it (V1).
TLS_PORT=4123
LOOPBACK_HOST=localhost
DEEP_HOST=a.b.localhost
# The same name as a client may spell it; Caddy matches hosts in any case.
DEEP_HOST_MIXED=A.b.LocalHost
# The upstream's own value, unlike the endpoint's: the proxy must replace it.
STUB_HSTS="max-age=1"
TLS_EMAIL="$(printf 'proxy-hsts@example.com"\n\tlocal_certs\n\t#')"
GIVEN_EMAIL=proxy-hsts@example.com
SKIPPED=77
READY_TIMEOUT=60

if [ "$STACK" = v2 ]; then
  COMPOSE_FILE="$ROOT/deploy/v2/docker-compose.yml"
  CADDYFILE="$ROOT/deploy/v2/Caddyfile"
  VECTOR="$ROOT/contracts/vectors/transport_security.json"
else
  COMPOSE_FILE="$ROOT/docker-compose.yml"
  CADDYFILE="$ROOT/Caddyfile"
fi

step() { printf '\n=== %s\n' "$*"; }
pass() { printf 'ok    %s\n' "$*"; }

fail() {
  echo "::error::$*" >&2
  exit 1
}

missing() {
  echo "missing prerequisite: $*" >&2
  echo "the proxy HSTS proof did not run (exit $SKIPPED); this is not a pass" >&2
  exit "$SKIPPED"
}

[ $# -eq 0 ] || {
  echo "usage: $0" >&2
  exit 2
}

command -v docker >/dev/null 2>&1 || missing "docker (the proof runs Caddy in a container)"
docker info >/dev/null 2>&1 || missing "a Docker daemon this user can reach (docker info failed)"
command -v curl >/dev/null 2>&1 || missing "curl"
if [ "$STACK" = v2 ]; then
  command -v python3 >/dev/null 2>&1 || missing "python3"
fi

# The image the compose file's caddy service names: the first `image:` key
# inside that service.
IMAGE="$(awk '
  /^  caddy:[[:space:]]*$/ { in_caddy = 1; next }
  in_caddy && /^  [^ #]/ { exit }
  in_caddy && /^    image:/ { print $2; exit }
' "$COMPOSE_FILE")"
[ -n "$IMAGE" ] || fail "$COMPOSE_FILE's caddy service names no image"

if [ "$STACK" = v2 ]; then
  EXPECTED="$(python3 -I -c 'import json, sys; v = json.load(open(sys.argv[1]))["value"]; assert isinstance(v, str) and v; print(v)' "$VECTOR")" ||
    fail "no single strict-transport-security value in $VECTOR"
  LOOPBACK_PORT=0
else
  # The proxy listener's port as compose passes it to caddy unset: the
  # default its CYFR_PROXY_PORT line names.
  # shellcheck disable=SC2016
  LOOPBACK_PORT="$(sed -n 's/^ *- CYFR_PROXY_PORT=\${CYFR_PROXY_PORT:-\([0-9][0-9]*\)}$/\1/p' "$COMPOSE_FILE" | head -1)"
  [ -n "$LOOPBACK_PORT" ] || fail "$COMPOSE_FILE passes caddy no CYFR_PROXY_PORT with a default"

  # The endpoint's value, from its one spelling.
  PLUG="$ROOT/apps/cyfr/lib/cyfr_web/plugs/api_security_headers.ex"
  EXPECTED="$(sed -n 's/.*"strict-transport-security", "\([^"]*\)".*/\1/p' "$PLUG")"
  if [ -z "$EXPECTED" ] || [ "$(printf '%s\n' "$EXPECTED" | wc -l)" -ne 1 ]; then
    fail "no single strict-transport-security value in $PLUG"
  fi
fi

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  "$ROOT/scripts/ci/retry.sh" -- docker pull --quiet "$IMAGE" >/dev/null || missing "the image $IMAGE (absent here, and the pull failed)"
fi

RUN="${PROOF_RUN_PREFIX:-}cyfr-proxy-hsts-$$"
NET="$RUN"
EDGE_VOL="$RUN-edge"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-proxy-hsts-XXXXXX")"
CONTAINERS=()

# The containers' anonymous volumes (the image's /data and /config) go with
# them (`-v`).
cleanup() {
  if [ "${#CONTAINERS[@]}" -gt 0 ]; then
    docker rm -f -v "${CONTAINERS[@]}" >/dev/null 2>&1 || true
  fi
  if [ "$STACK" = v2 ]; then
    docker volume rm -f "$EDGE_VOL" >/dev/null 2>&1 || true
  fi
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# The proxy the steps below ask, set by start_proxy: its container, the
# host it serves, its published ports and its local CA root.
PROXY=""
HOST=""
HTTP_PORT=""
HTTPS_PORT=""
CA_ROOT=""

fail_with_logs() {
  if [ -n "$PROXY" ]; then
    echo "--- the proxy's log (last 40 lines)" >&2
    docker logs --tail 40 "$PROXY" >&2 2>&1 || true
  fi
  fail "$*"
}

# The shipped Caddyfile adapted to JSON with the environment `$2…` (each
# NAME=VALUE, or a NAME this shell's environment gives); `$1` names the
# case. Fails when Caddy refuses the file or warns that it is not
# formatted as `caddy fmt` formats it.
adapt() {
  local name="$1" setting
  local -a env=()
  shift
  for setting in "$@"; do env+=(-e "$setting"); done
  if ! docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-adapt-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
    -v "$CADDYFILE:/etc/caddy/Caddyfile:ro" ${env[@]+"${env[@]}"} "$IMAGE" \
    caddy adapt --config /etc/caddy/Caddyfile --adapter caddyfile \
    >"$WORK/$name.json" 2>"$WORK/$name.log"; then
    cat "$WORK/$name.log" >&2
    fail "Caddy refused the shipped Caddyfile ($name)"
  fi
  if grep -q 'not formatted' "$WORK/$name.log"; then
    fail "the shipped Caddyfile is not formatted as caddy fmt formats it"
  fi
}

# A stub upstream, the run's `$1`: on V2 it listens on the shared edge socket
# /run/cyfr-edge/http.sock and answers 200, /404, /421 and /compress; on V1 it
# answers as cyfr:`$2` on its network. Returns once it answers, so a proxy
# started after it that answers anything unexpected does so for a reason of its
# own.
start_stub() {
  local stub="$RUN-$1"
  CONTAINERS+=("$stub")
  if [ "$STACK" = v2 ]; then
    local payload
    payload="$(printf 'cyfr-compress-payload-%.0s' {1..100})"
    cat >"$WORK/stub.Caddyfile" <<EOF
{
	admin off
	auto_https off
}
http:// {
	bind unix//run/cyfr-edge/http.sock|0666
	header X-Upstream stub
	header Strict-Transport-Security "$STUB_HSTS"
	handle /421 {
		respond "another host" 421
	}
	handle /404 {
		respond "not found" 404
	}
	handle /compress {
		header Content-Type text/plain
		respond "$payload" 200
	}
	handle {
		respond "ok" 200
	}
}
EOF
    docker volume rm -f "$EDGE_VOL" >/dev/null 2>&1 || true
    docker volume create "$EDGE_VOL" >/dev/null
    docker run -d --name "$stub" --network "$NET" \
      -v "$EDGE_VOL:/run/cyfr-edge" \
      -v "$WORK/stub.Caddyfile:/etc/caddy/Caddyfile:ro" \
      "$IMAGE" caddy run --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
    local deadline=$((SECONDS + READY_TIMEOUT))
    until docker exec "$stub" test -S /run/cyfr-edge/http.sock 2>/dev/null; do
      [ "$(docker inspect -f '{{.State.Running}}' "$stub" 2>/dev/null)" = true ] ||
        fail "the stub upstream $stub exited before it answered"
      [ "$SECONDS" -lt "$deadline" ] || fail "the stub upstream $stub did not create /run/cyfr-edge/http.sock within ${READY_TIMEOUT}s"
      sleep 0.2
    done
    return
  fi
  docker run -d --name "$stub" --network "$NET" --network-alias cyfr "$IMAGE" \
    caddy respond --listen ":$2" \
    --header "X-Upstream: stub" --header "Strict-Transport-Security: $STUB_HSTS" ok >/dev/null
  local deadline=$((SECONDS + READY_TIMEOUT))
  until docker exec "$stub" wget -q -O /dev/null "http://127.0.0.1:$2/" 2>/dev/null; do
    [ "$(docker inspect -f '{{.State.Running}}' "$stub" 2>/dev/null)" = true ] ||
      fail "the stub upstream $stub exited before it answered"
    [ "$SECONDS" -lt "$deadline" ] || fail "the stub upstream $stub did not answer within ${READY_TIMEOUT}s"
    sleep 0.2
  done
}

# The shipped Caddyfile in the run's proxy `$1` for host `$2`, proxying to
# /run/cyfr-edge/http.sock (V2) or cyfr:`$3` (V1), with CADDY_ACME_EMAIL `$4`;
# returns once it answers over TLS verified against its local CA root,
# whatever the status.
start_proxy() {
  PROXY="$RUN-$1" HOST="$2"
  CONTAINERS+=("$PROXY")
  local -a extra=()
  if [ "$STACK" = v2 ]; then
    extra+=(-v "$EDGE_VOL:/run/cyfr-edge")
  else
    extra+=(-e "CYFR_PROXY_PORT=$3")
  fi
  docker run -d --name "$PROXY" --network "$NET" \
    -p 127.0.0.1::80 -p 127.0.0.1::443 \
    -v "$CADDYFILE:/etc/caddy/Caddyfile:ro" \
    -e "CYFR_HOST=$HOST" \
    -e "CADDY_ACME_EMAIL=$4" \
    "${extra[@]}" \
    "$IMAGE" >/dev/null

  HTTP_PORT="$(docker port "$PROXY" 80/tcp 2>/dev/null | sed -n '1s/.*://p')" || true
  HTTPS_PORT="$(docker port "$PROXY" 443/tcp 2>/dev/null | sed -n '1s/.*://p')" || true
  if [ -z "$HTTP_PORT" ] || [ -z "$HTTPS_PORT" ]; then
    fail_with_logs "the proxy published no ports"
  fi

  CA_ROOT="$WORK/$PROXY-root.crt"
  local deadline=$((SECONDS + READY_TIMEOUT))
  # curl's status is 000 when no TLS answer verified against the root came.
  until docker exec "$PROXY" cat /data/caddy/pki/authorities/local/root.crt >"$CA_ROOT" 2>/dev/null &&
    [ -s "$CA_ROOT" ] &&
    [ "$(https_get "$PROXY-ready" / 2>/dev/null || true)" != 000 ]; do
    [ "$(docker inspect -f '{{.State.Running}}' "$PROXY" 2>/dev/null)" = true ] ||
      fail_with_logs "the proxy exited before it answered"
    [ "$SECONDS" -lt "$deadline" ] ||
      fail_with_logs "no answer over HTTPS from Caddy's local CA within ${READY_TIMEOUT}s"
    sleep 0.5
  done
}

# The values of header `$2` (lowercase) in the headers curl saved as `$1`,
# one per line.
header_values() {
  [ -f "$WORK/$1.headers" ] || return 0
  awk -v name="$2" '
    { sub(/\r$/, "") }
    index(tolower($0), name ":") == 1 {
      value = substr($0, length(name) + 2)
      sub(/^[ \t]+/, "", value)
      print value
    }
  ' "$WORK/$1.headers"
}

# GET path `$2` over HTTPS from the current proxy as its host, trusting only
# its local CA root; saves the headers as `$1` and prints the status. `$3`,
# when given, is the Host header's name, sent as written; `$4...` are extra
# curl arguments.
https_get() {
  local name="$1" path="$2" host_name="${3:-}"
  shift 2
  [ "$#" -eq 0 ] || shift
  local -a host_header=()
  [ -z "$host_name" ] || host_header=(-H "Host: $host_name:$HTTPS_PORT")
  curl -sS --max-time 10 --cacert "$CA_ROOT" \
    --resolve "$HOST:$HTTPS_PORT:127.0.0.1" ${host_header[@]+"${host_header[@]}"} "$@" \
    -D "$WORK/$name.headers" -o "$WORK/$name.body" -w '%{http_code}' \
    "https://$HOST:$HTTPS_PORT$path"
}

# The response saved as `$1`, answered 200 with status `$2`, carries no
# Strict-Transport-Security, and the upstream's own reached it neither. `$3`
# names the response.
assert_no_hsts() {
  local count
  [ "$2" = 200 ] || fail_with_logs "$3 answered ${2:-nothing}, not 200"
  count="$(hsts_count "$1")"
  [ "$count" = 0 ] ||
    fail "$3 carries Strict-Transport-Security $count times: $(header_values "$1" strict-transport-security)"
  pass "$3: no strict-transport-security, the upstream's own dropped too"
}

# GET path `$2` over plain HTTP from the current proxy as its host; saves
# the headers as `$1` and prints the status.
http_get() {
  curl -sS --max-time 10 --resolve "$HOST:$HTTP_PORT:127.0.0.1" \
    -D "$WORK/$1.headers" -o /dev/null -w '%{http_code}' \
    "http://$HOST:$HTTP_PORT$2"
}

# The number of Strict-Transport-Security headers in the response saved as
# `$1`.
hsts_count() { header_values "$1" strict-transport-security | grep -c '' || true; }

# The response saved as `$1` carries Strict-Transport-Security exactly once,
# with the endpoint's value. `$2` names the response.
assert_hsts() {
  local values count
  values="$(header_values "$1" strict-transport-security)"
  count="$(hsts_count "$1")"
  [ "$count" = 1 ] ||
    fail "$2 carries Strict-Transport-Security $count times, not once: ${values:-none}"
  [ "$values" = "$EXPECTED" ] ||
    fail "$2 carries Strict-Transport-Security '$values', not the endpoint's '$EXPECTED'"
  pass "$2: strict-transport-security: $values (once, the endpoint's value)"
}

# The upstream's own X-Upstream reached the response saved as `$1`.
assert_upstream() {
  local upstream
  upstream="$(header_values "$1" x-upstream)"
  [ "$upstream" = stub ] || fail "$2: X-Upstream did not pass through unchanged: ${upstream:-none}"
  pass "$2: x-upstream: $upstream"
}

# Plain HTTP on the current proxy's host answers a redirect to the same
# path over https.
assert_redirect() {
  local status location
  status="$(http_get "$PROXY-http" '/probe?q=1')" || true
  location="$(header_values "$PROXY-http" location)"
  case "$status" in
    301 | 302 | 307 | 308) ;;
    *) fail "plain HTTP on $HOST answered ${status:-nothing}, not a redirect" ;;
  esac
  [ "$location" = "https://$HOST/probe?q=1" ] ||
    fail "plain HTTP on $HOST redirected to '${location:-nowhere}', not https://$HOST/probe?q=1"
  pass "HTTP $status on $HOST to $location"
}

step "loads: the shipped Caddyfile in $IMAGE, CADDY_ACME_EMAIL empty, unset and given"
adapt email-empty "CYFR_HOST=$TLS_HOST" CADDY_ACME_EMAIL=
! grep -q '"email"' "$WORK/email-empty.json" || fail "an empty CADDY_ACME_EMAIL registered an email"
pass "CADDY_ACME_EMAIL empty: the file loads and registers no email"
adapt email-unset "CYFR_HOST=$TLS_HOST"
! grep -q '"email"' "$WORK/email-unset.json" || fail "an unset CADDY_ACME_EMAIL registered an email"
pass "CADDY_ACME_EMAIL unset: the file loads and registers no email"
adapt email-given "CYFR_HOST=$TLS_HOST" "CADDY_ACME_EMAIL=$GIVEN_EMAIL"
grep -q "\"email\":\"$GIVEN_EMAIL\"" "$WORK/email-given.json" ||
  fail "a given CADDY_ACME_EMAIL was not registered"
pass "CADDY_ACME_EMAIL given: the file loads and registers $GIVEN_EMAIL"

docker network create "$NET" >/dev/null

step "the TLS host $TLS_HOST, proxying to a stub answering as cyfr:$TLS_PORT"
start_stub stub-tls "$TLS_PORT"
start_proxy caddy-tls "$TLS_HOST" "$TLS_PORT" "$TLS_EMAIL"
pass "TLS for $TLS_HOST verified against Caddy's local CA root, no ACME"

step "proxied: a response from the upstream over HTTPS"
status="$(https_get proxied '/probe?q=1')" || true
[ "$status" = 200 ] || fail_with_logs "the proxied request answered ${status:-nothing}, not 200"
if [ "$STACK" = v2 ]; then
  pass "the proxied request reached the upstream over /run/cyfr-edge/http.sock"
else
  pass "the proxied request reached the upstream on cyfr:$TLS_PORT, not the proxy listener's default port"
fi
assert_hsts proxied "the proxied 200"

step "upstream: the upstream's own headers"
assert_upstream proxied "the proxied 200"

if [ "$STACK" = v2 ]; then
  step "v2 edge responses: 404 keeps HSTS, 421 drops HSTS, compression encodes zstd/gzip"
  status="$(https_get proxied-404 '/404')" || true
  [ "$status" = 404 ] || fail_with_logs "the upstream 404 answered ${status:-nothing}, not 404"
  assert_hsts proxied-404 "the proxied 404"
  assert_upstream proxied-404 "the proxied 404"

  status="$(https_get proxied-421 '/421')" || true
  [ "$status" = 421 ] || fail_with_logs "the upstream 421 answered ${status:-nothing}, not 421"
  count="$(hsts_count proxied-421)"
  [ "$count" = 0 ] || fail "the proxied 421 carries Strict-Transport-Security $count times: $(header_values proxied-421 strict-transport-security)"
  pass "the proxied 421: no strict-transport-security (dropped for another host)"

  for enc in gzip zstd; do
    status="$(https_get "proxied-$enc" '/compress' "" -H "Accept-Encoding: $enc")" || true
    [ "$status" = 200 ] || fail_with_logs "the compressed ($enc) request answered ${status:-nothing}, not 200"
    got_enc="$(header_values "proxied-$enc" content-encoding)"
    [ "$got_enc" = "$enc" ] || fail "Accept-Encoding: $enc answered Content-Encoding '${got_enc:-none}', not $enc"
    assert_hsts "proxied-$enc" "the compressed ($enc) 200"
    pass "compression: Content-Encoding: $enc"
  done
fi

step "redirect: plain HTTP on $TLS_HOST"
assert_redirect

step "error: Caddy's own response with the upstream gone"
docker rm -f -v "$RUN-stub-tls" >/dev/null
status="$(https_get gone /)" || true
[ "$status" = 502 ] || fail_with_logs "with the upstream gone the proxy answered ${status:-nothing}, not 502"
assert_hsts gone "Caddy's 502"
docker rm -f -v "$RUN-caddy-tls" >/dev/null

step "loopback: CYFR_HOST=$LOOPBACK_HOST, CADDY_ACME_EMAIL empty"
start_stub stub-loopback "$LOOPBACK_PORT"
start_proxy caddy-loopback "$LOOPBACK_HOST" "$LOOPBACK_PORT" ""
pass "the file loads with CADDY_ACME_EMAIL empty, and TLS for $LOOPBACK_HOST is verified against Caddy's local CA root"
status="$(https_get loopback '/probe?q=1')" || true
assert_no_hsts loopback "$status" "$LOOPBACK_HOST over TLS"
assert_upstream loopback "the loopback 200"
assert_redirect
docker rm -f -v "$RUN-caddy-loopback" >/dev/null

step "deep: CYFR_HOST=$DEEP_HOST, the same stub"
start_proxy caddy-deep "$DEEP_HOST" "$LOOPBACK_PORT" ""
pass "TLS for $DEEP_HOST verified against Caddy's local CA root"
status="$(https_get deep '/probe?q=1')" || true
assert_no_hsts deep "$status" "$DEEP_HOST over TLS"
assert_upstream deep "the $DEEP_HOST 200"
status="$(https_get deep-mixed '/probe?q=1' "$DEEP_HOST_MIXED")" || true
assert_no_hsts deep-mixed "$status" "$DEEP_HOST over TLS, asked as Host: $DEEP_HOST_MIXED"

step "ip: CYFR_HOST=127.0.0.1, asked from inside the proxy's container"
# An IP literal carries no server name, so Caddy picks its certificate by
# the address the request arrived on: only a request made inside the
# container reaches it as 127.0.0.1. busybox wget prints the response's
# headers to stderr.
IP_PROXY="$RUN-caddy-ip"
CONTAINERS+=("$IP_PROXY")
IP_EXTRA=()
if [ "$STACK" = v2 ]; then
  IP_EXTRA+=(-v "$EDGE_VOL:/run/cyfr-edge")
else
  IP_EXTRA+=(-e "CYFR_PROXY_PORT=$LOOPBACK_PORT")
fi
docker run -d --name "$IP_PROXY" --network "$NET" \
  -v "$CADDYFILE:/etc/caddy/Caddyfile:ro" \
  -e CYFR_HOST=127.0.0.1 -e CADDY_ACME_EMAIL= \
  "${IP_EXTRA[@]}" \
  "$IMAGE" >/dev/null
deadline=$((SECONDS + READY_TIMEOUT))
until docker exec "$IP_PROXY" wget -S -q --no-check-certificate -O /dev/null \
  "https://127.0.0.1/probe?q=1" 2>"$WORK/ip.headers"; do
  [ "$(docker inspect -f '{{.State.Running}}' "$IP_PROXY" 2>/dev/null)" = true ] ||
    { PROXY="$IP_PROXY" fail_with_logs "the proxy for 127.0.0.1 exited before it answered"; }
  [ "$SECONDS" -lt "$deadline" ] ||
    { PROXY="$IP_PROXY" fail_with_logs "no answer over HTTPS for 127.0.0.1 within ${READY_TIMEOUT}s"; }
  sleep 0.5
done
grep -q ' 200 ' "$WORK/ip.headers" || fail "127.0.0.1 over TLS answered no 200: $(head -1 "$WORK/ip.headers")"
grep -qi '^ *x-upstream: stub' "$WORK/ip.headers" || fail "127.0.0.1 over TLS did not reach the upstream"
! grep -qi '^ *strict-transport-security:' "$WORK/ip.headers" ||
  fail "127.0.0.1 over TLS carries Strict-Transport-Security"
pass "127.0.0.1 over TLS: no strict-transport-security, the upstream's own dropped too"
docker rm -f -v "$IP_PROXY" >/dev/null

# ::1 cannot be asked the same way (busybox's TLS client resets an IPv6
# connection there), so its branch is held in the adapted configuration:
# the HSTS matcher Caddy loaded names it beside 127.0.0.1. On V2 every host
# and refused host in contracts/vectors/transport_security.json is also
# checked against that loaded pattern.
adapt ip-matcher "CYFR_HOST=$TLS_HOST"
grep -qF '127\\.0\\.0\\.1' "$WORK/ip-matcher.json" ||
  fail "the loaded HSTS matcher does not name 127.0.0.1"
grep -q '::1' "$WORK/ip-matcher.json" || fail "the loaded HSTS matcher does not name ::1"
pass "the loaded HSTS matcher names 127.0.0.1 and ::1"
if [ "$STACK" = v2 ]; then
  python3 -I - "$WORK/ip-matcher.json" "$VECTOR" <<'PY' || fail "the loaded HSTS matcher disagrees with $VECTOR"
import json, re, sys

adapted = json.load(open(sys.argv[1]))
vector = json.load(open(sys.argv[2]))

patterns = []
def walk(node):
    if isinstance(node, dict):
        vr = node.get("vars_regexp")
        if isinstance(vr, dict) and "{http.request.host}" in vr:
            patterns.append(vr["{http.request.host}"]["pattern"])
        for value in node.values():
            walk(value)
    elif isinstance(node, list):
        for item in node:
            walk(item)

walk(adapted)
assert len(patterns) == 1, f"expected one HSTS vars_regexp pattern, found {patterns!r}"
pattern = re.compile(patterns[0])

def caddy_request_host(host):
    # Matches Go's net.SplitHostPort as Caddy populates {http.request.host}:
    # strips :port when valid, leaving [::1] bracketed when no port is given
    # and unbracketed ::1 when a port is stripped.
    if host.startswith("["):
        end = host.find("]")
        if end != -1 and end + 1 < len(host) and host[end + 1] == ":":
            return host[1:end]
        return host
    if host.count(":") == 1:
        return host.split(":", 1)[0]
    return host

for host in vector["hosts"]:
    h = caddy_request_host(host)
    assert not pattern.search(h), f"allowed host {host!r} ({h!r}) was excluded by {patterns[0]!r}"
for host in vector["hosts_refused"]:
    h = caddy_request_host(host)
    assert pattern.search(h), f"refused host {host!r} ({h!r}) was not excluded by {patterns[0]!r}"
PY
  pass "the loaded HSTS matcher matches every host and refused host in contracts/vectors/transport_security.json"
fi

step "HSTS behind the shipped proxy: every assertion held"
