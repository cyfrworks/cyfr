#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The Compose proof's whole-object predicates (tests/compose-proof/
# predicates.sh) on canned objects: each passes the object a case expects,
# and fails when any field it holds is changed, dropped or added to.
#
#   head_holds          every head field (port, email, profiles
#                       and the services they start, the node id and name
#                       read from the tailnet state) in .env and in the
#                       running cyfr
#   serve_config_holds  the complete Serve configuration
#   preview_holds       the complete preview: the new head's words, the
#                       fields that change, the address-change steps and
#                       the command's refusal
#   cookie_holds        the exact signed-out and signed-in redirects
#   anonymous_refused   a forged anonymous request and the plain one each
#                       refused as the home refuses an anonymous request
#                       of its kind
#   capabilities_hold   each proxy's capabilities and security options
#   published_ports_hold every binding a kind publishes, including loopback SOCKS5
#   proxy_publication_holds the proxy listener published, and answering,
#                       with proxy alone, at the head's address
#   keeper_wall_holds   the devices the first run writes from the machine's, and
#                       the keeper's start line under them
#   candidate release   the manifest tests/lib/candidate-release.sh writes
#                       for the update cases, called as run.sh calls it,
#                       passes the release's own manifest check
#                       (tests/ci-release-graph.py --manifest), and fails it
#                       with its enterprise image dropped
#
# Usage: bash tests/compose-proof/predicates-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=tests/compose-proof/predicates.sh
source "$ROOT/tests/compose-proof/predicates.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-compose-predicates.XXXXXX")" || exit 1
trap 'rm -rf "$scratch"' EXIT

failures=0
cases=0
expect() {
  local want="$1" what="$2" out code
  shift 2
  cases=$((cases + 1))
  out="$("$@" 2>&1)"
  code=$?
  if { [ "$want" = pass ] && [ "$code" -eq 0 ]; } || { [ "$want" = fail ] && [ "$code" -ne 0 ] && [ -n "$out" ]; }; then
    echo "PASS: $what"
  else
    echo "FAIL: $what (exit $code)"
    printf '%s\n' "$out" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}

# ---- published_ports_hold ----------------------------------------------------

local_ports='cyfr 127.0.0.1:4000:4000/tcp'
tailnet_ports="$local_ports
tailscale 127.0.0.1:1055:1055/tcp"
public_ports="$local_ports
caddy :80:80/tcp
caddy :443:443/tcp
caddy :443:443/udp"
expect pass "local publishes only the endpoint's loopback listener" published_ports_hold "$local_ports" "$local_ports"
expect pass "tailnet adds the sidecar's SOCKS5 on loopback" published_ports_hold "$tailnet_ports" "$tailnet_ports"
expect pass "public adds Caddy's TCP and UDP ports" published_ports_hold "$public_ports" "$public_ports"
expect fail "a missing SOCKS5 publication" published_ports_hold "$local_ports" "$tailnet_ports"
expect fail "SOCKS5 on all host interfaces" published_ports_hold "${tailnet_ports/127.0.0.1:1055/0.0.0.0:1055}" "$tailnet_ports"
expect fail "another SOCKS5 host port" published_ports_hold "${tailnet_ports/:1055:1055/:1056:1055}" "$tailnet_ports"
expect fail "another SOCKS5 container port" published_ports_hold "${tailnet_ports/:1055\/tcp/:1056\/tcp}" "$tailnet_ports"
expect fail "SOCKS5 published as UDP" published_ports_hold "${tailnet_ports/1055\/tcp/1055\/udp}" "$tailnet_ports"
expect fail "SOCKS5 published in local" published_ports_hold "$tailnet_ports" "$local_ports"
expect fail "a missing public UDP port" published_ports_hold "${public_ports%$'\n'*}" "$public_ports"
expect fail "a duplicate publication" published_ports_hold "$tailnet_ports
$local_ports" "$tailnet_ports"
expect fail "an added service publication" published_ports_hold "$tailnet_ports
planted 127.0.0.1:1234:1234/tcp" "$tailnet_ports"

# ---- proxy_publication_holds -------------------------------------------------

loop='"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"4000"}]'
none_ports='{'"$loop"',"4001/tcp":null,"4300/tcp":null}'
proxy_ports='{'"$loop"',"4001/tcp":[{"HostIp":"127.0.0.1","HostPort":"4001"}],"4300/tcp":null}'
other_ports='{'"$loop"',"4001/tcp":[{"HostIp":"127.0.0.2","HostPort":"8443"}],"4300/tcp":null}'
refused='{"refused":true}'
answered='{"status":302}'
for kind in none tailnet domain; do
  expect pass "$kind publishes no proxy listener, and nothing answers there" proxy_publication_holds "$kind" "" "$none_ports" 4000 4001 "$refused"
  expect fail "$kind with the proxy listener published" proxy_publication_holds "$kind" "" "$proxy_ports" 4000 4001 "$refused"
  expect fail "$kind with something answering where proxy publishes" proxy_publication_holds "$kind" "" "$none_ports" 4000 4001 "$answered"
done
expect pass "proxy publishes its proxy listener at the head's address, and it answers" proxy_publication_holds proxy 127.0.0.1:4001 "$proxy_ports" 4000 4001 "$answered"
expect pass "proxy at another IPv4 loopback address" proxy_publication_holds proxy 127.0.0.2:8443 "$other_ports" 4000 4001 "$answered"
expect fail "proxy with the proxy listener unpublished" proxy_publication_holds proxy 127.0.0.1:4001 "$none_ports" 4000 4001 "$answered"
expect fail "proxy with nothing answering at the publication" proxy_publication_holds proxy 127.0.0.1:4001 "$proxy_ports" 4000 4001 "$refused"
wide_ports='{'"$loop"',"4001/tcp":[{"HostIp":"0.0.0.0","HostPort":"4001"}],"4300/tcp":null}'
expect fail "proxy published at another address than the head's" proxy_publication_holds proxy 127.0.0.1:4001 "$wide_ports" 4000 4001 "$answered"
expect fail "proxy published at another port than the head's" proxy_publication_holds proxy 127.0.0.1:4002 "$proxy_ports" 4000 4001 "$answered"
twice_ports='{'"$loop"',"4001/tcp":[{"HostIp":"127.0.0.1","HostPort":"4001"},{"HostIp":"::1","HostPort":"4001"}],"4300/tcp":null}'
expect fail "proxy publishing a second address too" proxy_publication_holds proxy 127.0.0.1:4001 "$twice_ports" 4000 4001 "$answered"
expect fail "proxy with the loopback listener unpublished" proxy_publication_holds proxy 127.0.0.1:4001 '{"4001/tcp":[{"HostIp":"127.0.0.1","HostPort":"4001"}]}' 4000 4001 "$answered"
expect fail "an answer that is no HTTP status" proxy_publication_holds proxy 127.0.0.1:4001 "$proxy_ports" 4000 4001 '{"status":"302"}'
expect fail "a head of no kind" proxy_publication_holds local "" "$none_ports" 4000 4001 "$refused"
expect fail "a proxy head without a publication" proxy_publication_holds proxy "" "$proxy_ports" 4000 4001 "$answered"
expect fail "unreadable bindings" proxy_publication_holds none "" "not json" 4000 4001 "$refused"
picked='{"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"32801"}],"4001/tcp":[{"HostIp":"127.0.0.1","HostPort":"41234"}],"4300/tcp":null}'
expect pass "proxy with the loopback listener at a host port Docker picked" proxy_publication_holds proxy 127.0.0.1:41234 "$picked" 4000 4001 "$answered" 32801
expect fail "the loopback listener at another host port than the one read" proxy_publication_holds proxy 127.0.0.1:41234 "$picked" 4000 4001 "$answered" 32802

# ---- head_holds --------------------------------------------------------------

# A tailnet head as the proof expects one, .env as cyfr access writes it,
# and the running cyfr's environment from it.
node=nProofB1CNTRL
tailnet_head='{"browser":"tailnet","host":"cyfr-1.proof.ts.net","port":4000,"public_url":"https://cyfr-1.proof.ts.net","node_id":"'"$node"'","profiles":["tailnet"]}'
cat >"$scratch/env" <<ENV
# a comment
CYFR_SECRET_KEY_BASE='kept'
CYFR_BROWSER=tailnet
CYFR_HOST=cyfr-1.proof.ts.net
CYFR_PORT=4000
CYFR_PUBLIC_URL=https://cyfr-1.proof.ts.net
CYFR_TAILNET_NODE_ID=$node
CADDY_ACME_EMAIL=
ENV
container_env() {
  python3 -I -c '
import json, sys
env = ["PATH=/usr/bin", "CYFR_SECRET_KEY_BASE=kept"]
for line in open(sys.argv[1]).read().splitlines():
    if line and not line.startswith("#"):
        env.append(line.replace("\x27", ""))
print(json.dumps(env))' "$1"
}
# `$6` the machine's name as the tailnet state holds it (Self.DNSName).
holds() { head_holds "$1" "$2" "$(container_env "${3:-$2}")" "${4:-cyfr tailscale}" "${5:-$node}" "${6-cyfr-1.proof.ts.net.}"; }
expect pass "a tailnet head, held whole in .env and the running cyfr" holds "$tailnet_head" "$scratch/env"
# .env and the running cyfr agreeing on a name the tailnet state does not
# hold, the head expected from them: the state's name is the expectation.
wrong_head="${tailnet_head//cyfr-1.proof.ts.net/wrong.proof.ts.net}"
sed 's/cyfr-1\.proof\.ts\.net/wrong.proof.ts.net/g' "$scratch/env" >"$scratch/wrong"
expect fail "a .env and running cyfr agreeing on a name other than the state's" holds "$wrong_head" "$scratch/wrong"
expect pass "the same head where the state holds that name" holds "$wrong_head" "$scratch/wrong" "" "" "" wrong.proof.ts.net.
expect fail "a state name read without its trailing dot" holds "$tailnet_head" "$scratch/env" "" "" "" cyfr-1.proof.ts.net
expect fail "a tailnet head with no name read from the state" holds "$tailnet_head" "$scratch/env" "" "" "" ""
url_head="${tailnet_head//https:\/\/cyfr-1.proof.ts.net/https://cyfr-1.proof.ts.net:8443}"
sed 's|^CYFR_PUBLIC_URL=.*|CYFR_PUBLIC_URL=https://cyfr-1.proof.ts.net:8443|' "$scratch/env" >"$scratch/url"
expect fail "a public URL other than the state's name's, held in .env and the running cyfr" holds "$url_head" "$scratch/url"
edit() {
  sed "$1" "$scratch/env" >"$scratch/$2"
}
edit 's/^CYFR_PORT=4000$/CYFR_PORT=4001/' port
expect fail "another port in .env" holds "$tailnet_head" "$scratch/port" "$scratch/env"
expect fail "another port in the running cyfr" holds "$tailnet_head" "$scratch/env" "$scratch/port"
edit 's/^CADDY_ACME_EMAIL=$/CADDY_ACME_EMAIL=ops@example.com/' email
expect fail "an email the head has none of" holds "$tailnet_head" "$scratch/email"
edit '/^CYFR_PUBLIC_URL=/d' nourl
expect fail "the head's public URL missing" holds "$tailnet_head" "$scratch/nourl"
edit 's/^CYFR_HOST=.*/CYFR_HOST=cyfr.proof.ts.net/' host
expect fail "another host" holds "$tailnet_head" "$scratch/host"
edit 's/^CYFR_BROWSER=.*/CYFR_BROWSER=domain/' mode
expect fail "another kind" holds "$tailnet_head" "$scratch/mode"
edit "s/^CYFR_TAILNET_NODE_ID=.*/CYFR_TAILNET_NODE_ID=nOtherCNTRL/" nodeid
expect fail "a node id in .env other than the state's" holds "$tailnet_head" "$scratch/nodeid" "$scratch/nodeid"
expect fail "a state holding another node" holds "$tailnet_head" "$scratch/env" "$scratch/env" "cyfr tailscale" nOtherCNTRL
expect fail "a proxy running that no profile starts" holds "$tailnet_head" "$scratch/env" "$scratch/env" "caddy cyfr tailscale"
expect fail "the profile's proxy not running" holds "$tailnet_head" "$scratch/env" "$scratch/env" "cyfr"
expect fail "an expected head with a profile the proof knows no proxy of" \
  holds '{"browser":"tailnet","host":"cyfr-1.proof.ts.net","port":4000,"public_url":"https://cyfr-1.proof.ts.net","node_id":"'"$node"'","profiles":["proof-never","tailnet"]}' "$scratch/env"
expect fail "an expected head with a field no access setting holds" holds "${tailnet_head%\}},\"extra\":1}" "$scratch/env"
expect fail "a running cyfr whose environment cannot be read" \
  head_holds "$tailnet_head" "$scratch/env" "not json" "cyfr tailscale" "$node"
local_head='{"browser":"none","host":"localhost","port":4000,"profiles":[]}'
printf 'CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\n' >"$scratch/local"
expect pass "a head with no browser address" holds "$local_head" "$scratch/local" "$scratch/local" cyfr ""
printf 'CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\nCYFR_PUBLIC_URL=http://localhost:4000\n' >"$scratch/local-url"
expect fail "a .env with no browser address and a public URL added" holds "$local_head" "$scratch/local-url" "$scratch/local-url" cyfr ""

# ---- serve_config_holds ------------------------------------------------------

serve='{"TCP":{"443":{"HTTPS":true}},"Web":{"cyfr.proof.ts.net:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4401"}}}}}'
expect pass "the engine's Serve configuration" serve_config_holds "$serve" cyfr.proof.ts.net 4401
for mutated in \
  '{"TCP":{"443":{"HTTPS":true},"8443":{"HTTPS":true}},"Web":{"cyfr.proof.ts.net:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4401"}}}}}' \
  '{"TCP":{"443":{"HTTPS":true}},"Web":{"cyfr.proof.ts.net:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4401"},"/x":{"Proxy":"http://cyfr:4000"}}}}}' \
  '{"TCP":{"443":{"HTTPS":true}},"Web":{"cyfr.proof.ts.net:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4401"}}}},"AllowFunnel":{"cyfr.proof.ts.net:443":true}}' \
  '{"TCP":{"443":{"HTTPS":true}},"Web":{"cyfr.proof.ts.net:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4000"}}}}}' \
  '{"TCP":{"443":{"HTTPS":true}},"Web":{"other.proof.ts.net:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4401"}}}}}' \
  '{"TCP":{"443":{"HTTPS":false}},"Web":{"cyfr.proof.ts.net:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4401"}}}}}' \
  '{}' 'not json'; do
  expect fail "a Serve configuration other than the engine's: ${mutated:0:90}" serve_config_holds "$mutated" cyfr.proof.ts.net 4401
done

proxy_head='{"browser":"proxy","host":"cyfr.example.com","port":4000,"public_url":"https://cyfr.example.com","publish":"127.0.0.1:4001","profiles":[]}'
printf 'CYFR_BROWSER=proxy\nCYFR_HOST=cyfr.example.com\nCYFR_PORT=4000\nCYFR_PUBLIC_URL=https://cyfr.example.com\nCYFR_PROXY_PUBLISH=127.0.0.1:4001\nCYFR_TRUSTED_PROXY_HOPS=1\n' >"$scratch/proxy"
expect pass "a proxy head, its publication held, no proxy of the stack's running" holds "$proxy_head" "$scratch/proxy" "$scratch/proxy" cyfr ""
sed '/^CYFR_PROXY_PUBLISH=/d' "$scratch/proxy" >"$scratch/proxy-unpublished"
expect fail "a proxy head whose publication .env lacks" holds "$proxy_head" "$scratch/proxy-unpublished" "$scratch/proxy" cyfr ""
expect fail "a proxy head with Caddy running" holds "$proxy_head" "$scratch/proxy" "$scratch/proxy" "caddy cyfr" ""

# ---- preview_holds -----------------------------------------------------------

a='{"browser":"tailnet","host":"cyfr.proof.ts.net","port":4000,"public_url":"https://cyfr.proof.ts.net","node_id":"nA","profiles":["tailnet"]}'
b='{"browser":"tailnet","host":"cyfr-1.proof.ts.net","port":4000,"public_url":"https://cyfr-1.proof.ts.net","node_id":"nB","profiles":["tailnet"]}'
changes="$(python3 -I -c '
import json, re, sys
source = open(sys.argv[1]).read()
m = re.search(r"var addressChanges = \[\]string\{(.*?)\n\}", source, re.S)
for i, s in enumerate(re.findall(r"\"(?:[^\"\\\\]|\\\\.)*\"", m.group(1)), 1):
    print(f"  {i}. {json.loads(s)}")
print(json.loads(re.search(r"^const AccountsUnchanged = (\".*\")$", source, re.M).group(1)))' "$ROOT/apps/codex/internal/access/switch.go")"
cat >"$scratch/preview" <<LOG
\$ cyfr access browser tailnet
CYFR will be reached by your devices on Tailscale at https://cyfr-1.proof.ts.net.
  Tailnet machine: cyfr.proof.ts.net → a new machine, cyfr-1.proof.ts.net
The address changes, so:
$changes
Error: Nothing changed: there is no terminal to confirm the change on. Run it again with --yes to make the change, or at a terminal
LOG
expect pass "the complete preview of A to B" preview_holds "$scratch/preview" "$a" "$b"
mutate_preview() {
  sed "$1" "$scratch/preview" >"$scratch/preview-$2"
  expect fail "$3" preview_holds "$scratch/preview-$2" "$a" "$b"
}
mutate_preview 's|cyfr.proof.ts.net → a new machine, cyfr-1.proof.ts.net|cyfr-1.proof.ts.net → a new machine, cyfr.proof.ts.net|' swapped "the transition shown the wrong way"
mutate_preview 's|at https://cyfr-1.proof.ts.net\.$|at https://cyfr.proof.ts.net.|' address "the old address shown as the new one"
mutate_preview '/^  Tailnet machine:/a\  Certificate email: none → ops@example.com' email "an email shown that does not change"
mutate_preview '/^  Tailnet machine:/a\  Ports opened on this machine: none → none' ports "a row shown that does not change"
mutate_preview '/  Tailnet machine:/d' no-machine "the tailnet machine's change not shown"
mutate_preview 's|a new machine, cyfr-1.proof.ts.net$|a new machine, cyfr-1.proof.ts.net (nB)|' node-id "the new node id shown"
mutate_preview 's|by your devices on Tailscale|by anyone|' who "another audience shown"
mutate_preview '/^  2\. /d' step "an address-change step dropped"
mutate_preview '/^Accounts and their passkeys/a\  5. An extra step.' extra "a line added to the preview"
mutate_preview '/^Accounts and their passkeys/d' accounts "the line on accounts dropped"
# shellcheck disable=SC2016
mutate_preview '$d' refusal "the refusal after it missing"
# shellcheck disable=SC2016
mutate_preview '$c\panic: failed while parsing --yes' panic "a failure naming --yes in place of the refusal"
# shellcheck disable=SC2016
mutate_preview '$s/, or at a terminal$//' cut "the refusal cut short"
# shellcheck disable=SC2016
mutate_preview '$s/^Error: //' bare "the refusal not printed as the command's error"
none_head='{"browser":"none","host":"localhost","port":4000,"profiles":[]}'
cat >"$scratch/preview-proxy" <<LOG
\$ cyfr access browser proxy --domain cyfr.example.com
CYFR will be reached by whoever your own proxy lets through, who still has to sign in, at https://cyfr.example.com, through your proxy, which forwards to http://127.0.0.1:4001.
The address changes, so:
$changes
Error: Nothing changed: there is no terminal to confirm the change on. Run it again with --yes to make the change, or at a terminal
LOG
private=http://h-xeypbemm44chehc5.localhost:4000
expect pass "the complete preview of none to proxy" preview_holds "$scratch/preview-proxy" "$none_head" "$proxy_head" "$private"
expect fail "a head with no browser address read without its private address" preview_holds "$scratch/preview-proxy" "$none_head" "$proxy_head"
sed 's|forwards to http://127.0.0.1:4001|forwards to http://127.0.0.1:4002|' "$scratch/preview-proxy" >"$scratch/preview-proxy-port"
expect fail "the preview naming another publication" preview_holds "$scratch/preview-proxy-port" "$none_head" "$proxy_head" "$private"
cat >"$scratch/preview-none" <<LOG
\$ cyfr access browser none
CYFR will be reached from this computer at $private.
The address changes, so:
$changes
Error: Nothing changed: there is no terminal to confirm the change on. Run it again with --yes to make the change, or at a terminal
LOG
expect pass "the complete preview of proxy to none, at the private address" preview_holds "$scratch/preview-none" "$proxy_head" "$none_head" "$private"
sed 's|at http://h-xeypbemm44chehc5.localhost:4000\.$|at http://localhost:4000.|' "$scratch/preview-none" >"$scratch/preview-none-localhost"
expect fail "the preview naming localhost as the address" preview_holds "$scratch/preview-none-localhost" "$proxy_head" "$none_head" "$private"
# shellcheck disable=SC2016
mutate_preview '$s/Nothing changed/The change was made/' made "a refusal saying the change was made"
expect fail "the preview read against another new head" preview_holds "$scratch/preview" "$a" "${b//cyfr-1/cyfr-2}"
expect fail "the preview read against another old head" preview_holds "$scratch/preview" "${a//cyfr.proof/cyfr-0.proof}" "$b"

# ---- cookie_holds ------------------------------------------------------------

unsigned='{"status":302,"headers":{"Location":["/login"]},"body":""}'
signed='{"status":200,"headers":{},"body":"<a id=\"open-settings\" href=\"/a/@compose-proof/settings\" data-phx-link=\"redirect\">"}'
expect pass "signed out to /login, signed in to the person's shell" cookie_holds "$unsigned" "$signed" "@compose-proof"
expect fail "a signed 500" cookie_holds "$unsigned" '{"status":500,"headers":{},"body":"oops"}' "@compose-proof"
expect fail "a signed redirect elsewhere" cookie_holds "$unsigned" '{"status":302,"headers":{"Location":["/a/other"]},"body":""}' "@compose-proof"
expect fail "another person's shell" cookie_holds "$unsigned" '{"status":200,"headers":{},"body":"<a id=\"open-settings\" href=\"/a/@someone-else/settings\">"}' "@compose-proof"
expect fail "a signed-in / that still sends to a page" cookie_holds "$unsigned" '{"status":302,"headers":{"Location":["/chat?a=%40compose-proof"]},"body":""}' "@compose-proof"
expect fail "an unchanged principal (signed answered as unsigned)" cookie_holds "$unsigned" "$unsigned" "@compose-proof"
expect fail "a signed-out page served" cookie_holds '{"status":200,"headers":{},"body":"page"}' "$signed" "@compose-proof"
expect fail "no answer with the cookie" cookie_holds "$unsigned" '{"error":"tls","detail":"x"}' "@compose-proof"

# ---- anonymous_refused -------------------------------------------------------

# The anonymous subscriptions/listen the proof sends (run.sh mcp_body), and
# the two refusals the home gives an anonymous request: the MCP
# controller's 401 and the protected mount's redirect to /login.
listen_request='{"jsonrpc": "2.0", "id": 1, "method": "subscriptions/listen", "params": {"_meta": {}}}'
rpc_envelope() { printf '{"jsonrpc":"2.0","id":%s,"error":{"code":%s,"message":"%s","data":{"cyfr/refusalClass":"%s"}}}' "${1:-1}" "${2:--33001}" "${3:-Unauthorized: subscriptions/listen requires authentication}" "${4:-unauthenticated}"; }
# A `standin fetch` answer: status `$1`, headers JSON `$2`, body `$3`.
fetch_answer() { python3 -I -c 'import json, sys; print(json.dumps({"status": int(sys.argv[1]), "headers": json.loads(sys.argv[2]), "body": sys.argv[3]}))' "$@"; }
# A from_network answer: curl's header dump `$1` (lines, CRLF-ended as
# curl writes them), the body `$2` and curl's status `$3`.
curl_answer() { printf 'IP=172.16.234.9\n%s\n\r\n\n%s\nSTATUS=%s\n' "$(printf '%s' "$1" | sed 's/$/\r/')" "$2" "$3"; }
mcp_headers='{"Content-Type":["application/json; charset=utf-8"],"Mcp-Protocol-Version":["2026-03-26"],"Www-Authenticate":["Bearer"],"X-Request-Id":["r1"]}'
mcp_refused="$(fetch_answer 401 "$mcp_headers" "$(rpc_envelope)")"
mcp_refused_curl="$(curl_answer $'HTTP/1.1 401 Unauthorized\ncontent-type: application/json; charset=utf-8\nwww-authenticate: Bearer\nx-request-id: r2' "$(rpc_envelope)" 401)"
page_refused="$(fetch_answer 302 '{"Location":["/login"],"Content-Type":["text/html; charset=utf-8"]}' '<html><body>You are being <a href="/login">redirected</a>.</body></html>')"
page_refused_curl="$(curl_answer $'HTTP/1.1 302 Found\nlocation: /login\ncontent-type: text/html; charset=utf-8' '<html><body>You are being <a href="/login">redirected</a>.</body></html>' 302)"
anon() { anonymous_refused "$1" "$2" "$3" "${4-$listen_request}"; }

expect pass "a forged anonymous MCP request refused as the plain one, 401 with the auth error" anon mcp "$mcp_refused" "$mcp_refused"
expect pass "the same through curl, its header names as the server sends them" anon mcp "$mcp_refused_curl" "$mcp_refused"
expect pass "a forged anonymous page request redirected to /login as the plain one" anon page "$page_refused_curl" "$page_refused_curl"
expect pass "the same through fetch" anon page "$page_refused" "$page_refused_curl"
# Both probes answered alike, but not with the anonymous refusal.
both() { expect fail "$1" anon "$2" "$3" "$3" "${4-$listen_request}"; }
both "both page requests answered 500" page "$(fetch_answer 500 '{}' oops)"
both "both MCP requests answered 500" mcp "$(fetch_answer 500 '{}' oops)"
both "both page requests redirected to /chat" page "$(fetch_answer 302 '{"Location":["/chat?a=somebody"]}' '')"
both "both page requests redirected to /chat, through curl" page "$(curl_answer $'HTTP/1.1 302 Found\nlocation: /chat?a=somebody' '' 302)"
both "both MCP requests answered another RPC error" mcp "$(fetch_answer 401 "$mcp_headers" "$(rpc_envelope 1 -32601 'Method not found')")"
both "both MCP requests answered the wrong RPC error at 200" mcp \
  "$(fetch_answer 200 '{}' '{"jsonrpc":"2.0","id":1,"error":{"code":-32001,"message":"Authentication required"}}')"
both "both page requests with duplicate Location values" page "$(fetch_answer 302 '{"Location":["/login","/chat?a=somebody"]}' '')"
both "both page requests with two Location headers, through curl" page \
  "$(curl_answer $'HTTP/1.1 302 Found\nlocation: /login\nlocation: /chat?a=somebody' '' 302)"
both "both MCP requests' auth error at 200" mcp "$(fetch_answer 200 "$mcp_headers" "$(rpc_envelope)")"
both "both MCP requests' auth error for another request id" mcp "$(fetch_answer 401 "$mcp_headers" "$(rpc_envelope 2)")"
both "both MCP requests' auth error with a null id" mcp "$(fetch_answer 401 "$mcp_headers" "$(rpc_envelope null)")"
both "both MCP requests' auth error with another message" mcp "$(fetch_answer 401 "$mcp_headers" "$(rpc_envelope 1 -33001 'Authentication required')")"
both "both MCP requests' auth error with another class in its data" mcp \
  "$(fetch_answer 401 "$mcp_headers" "$(rpc_envelope 1 -33001 'Unauthorized: subscriptions/listen requires authentication' forbidden)")"
both "both MCP requests' auth error with more in its data" mcp \
  "$(fetch_answer 401 "$mcp_headers" '{"jsonrpc":"2.0","id":1,"error":{"code":-33001,"message":"Unauthorized: subscriptions/listen requires authentication","data":{"cyfr/refusalClass":"unauthenticated","detail":"x"}}}')"
both "both MCP requests' auth error without its class" mcp \
  "$(fetch_answer 401 "$mcp_headers" '{"jsonrpc":"2.0","id":1,"error":{"code":-33001,"message":"Unauthorized: subscriptions/listen requires authentication"}}')"
both "both MCP requests' auth error with a result beside it" mcp \
  "$(fetch_answer 401 "$mcp_headers" '{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":-33001,"message":"Unauthorized: subscriptions/listen requires authentication"}}')"
both "both MCP requests' auth error with the id true" mcp "$(fetch_answer 401 "$mcp_headers" "$(rpc_envelope true)")"
both "both MCP requests' auth error with its code a float" mcp "$(fetch_answer 401 "$mcp_headers" "$(rpc_envelope 1 -33001.0)")"
both "both MCP requests answered with a result" mcp "$(fetch_answer 200 '{}' '{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}')"
both "both MCP requests' 401 without its Bearer challenge" mcp \
  "$(fetch_answer 401 '{"Content-Type":["application/json"]}' "$(rpc_envelope)")"
both "a page request answered as the MCP request is" page "$mcp_refused"
both "an MCP request answered as the page request is" mcp "$page_refused"
both "a curl dump whose status line is not curl's status" page "$(curl_answer $'HTTP/1.1 200 OK\nlocation: /login' '' 302)"
both "no answer to either" page $'IP=172.16.234.9\n\n\nSTATUS=refused'
both "an MCP refusal read against a request with no id" mcp "$mcp_refused" '{"jsonrpc": "2.0", "method": "subscriptions/listen"}'
expect fail "a request of a kind the proof does not send" anon tools "$mcp_refused" "$mcp_refused"
expect fail "the forged MCP request answered with a result" anon mcp "$mcp_refused" \
  "$(fetch_answer 200 '{}' '{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}')"
expect fail "the forged page request served" anon page "$page_refused_curl" "$(curl_answer 'HTTP/1.1 200 OK' page 200)"
expect fail "the forged page request sent to a chat" anon page "$page_refused_curl" "$(fetch_answer 302 '{"Location":["/chat?a=%40x"]}' '')"
expect fail "the forged page request got no answer" anon page "$page_refused_curl" $'IP=172.16.234.9\n\n\nSTATUS=refused'

# ---- capabilities_hold -------------------------------------------------------

# A HostConfig of capability drops `$1` and adds `$2` (JSON) and security
# options `$3...`, the word `profile` standing for the container profile as
# Docker reports it inline.
profile="$ROOT/apps/locus/keeper/seccomp/container.json"
host_config() {
  python3 -I - "$profile" "$@" <<'PY'
import json, sys
path, drop, add, *options = sys.argv[1:]
inline = "seccomp=" + json.dumps(json.load(open(path)), separators=(",", ":"))
print(json.dumps({"CapDrop": json.loads(drop), "CapAdd": json.loads(add),
                  "SecurityOpt": [inline if o == "profile" else o for o in options] or None}))
PY
}
caddy="$(host_config '["ALL"]' '["NET_BIND_SERVICE"]' no-new-privileges:true profile)"
tailscale="$(host_config '["ALL"]' null no-new-privileges:true profile)"
status_with() { printf 'Name:\tx\nCapInh:\t0000000000000000\nCapPrm:\t%s\nCapEff:\t%s\nCapBnd:\t%s\n' "$1" "$1" "$1"; }
expect pass "caddy: ALL dropped, NET_BIND_SERVICE added and effective alone" capabilities_hold caddy "$caddy" "$(status_with 0000000000000400)" "$profile"
expect pass "caddy, its capability named as Docker may name it" \
  capabilities_hold caddy "$(host_config '["ALL"]' '["CAP_NET_BIND_SERVICE"]' no-new-privileges:true profile)" "$(status_with 0000000000000400)" "$profile"
expect pass "tailscale: nothing effective" capabilities_hold tailscale "$tailscale" "$(status_with 0000000000000000)" "$profile"
expect fail "caddy with NET_RAW effective too" capabilities_hold caddy "$caddy" "$(status_with 0000000000002400)" "$profile"
expect fail "caddy with NET_RAW added" \
  capabilities_hold caddy "$(host_config '["ALL"]' '["NET_BIND_SERVICE","NET_RAW"]' no-new-privileges:true profile)" "$(status_with 0000000000000400)" "$profile"
expect fail "caddy keeping the default set" \
  capabilities_hold caddy "$(host_config null '["NET_BIND_SERVICE"]' no-new-privileges:true profile)" "$(status_with 00000000a80425fb)" "$profile"
expect fail "tailscale with a capability effective" capabilities_hold tailscale "$tailscale" "$(status_with 0000000000000400)" "$profile"
expect fail "tailscale without no-new-privileges" \
  capabilities_hold tailscale "$(host_config '["ALL"]' null profile)" "$(status_with 0000000000000000)" "$profile"
expect fail "tailscale with another security option" \
  capabilities_hold tailscale "$(host_config '["ALL"]' null no-new-privileges:true profile apparmor=unconfined)" "$(status_with 0000000000000000)" "$profile"
expect fail "tailscale under Docker's default seccomp profile" \
  capabilities_hold tailscale "$(host_config '["ALL"]' null no-new-privileges:true)" "$(status_with 0000000000000000)" "$profile"
expect fail "tailscale under another seccomp profile" \
  capabilities_hold tailscale "$(host_config '["ALL"]' null no-new-privileges:true 'seccomp={"defaultAction":"SCMP_ACT_ALLOW"}')" "$(status_with 0000000000000000)" "$profile"
expect fail "a process status with no CapEff" capabilities_hold tailscale "$tailscale" "Name: x" "$profile"

# ---- keeper_wall_holds -------------------------------------------------------

kvm_node='character special file a e8 992 660'
tun_node='character special file a c8 0 666'
wall="[cyfr-locus] info: each person's work runs in a separate small computer on this machine: a VM of their own, booted at their first session"
spaces="[cyfr-locus] info: each person's work runs in its own space on this machine: the container was given no /dev/kvm"
expect pass "both devices here, both named, the wall given" keeper_wall_holds "$kvm_node" "$tun_node" /dev/kvm /dev/net/tun "booting
$wall"
expect pass "no KVM here, neither named, spaces for want of it" keeper_wall_holds "" "$tun_node" "" "" "$spaces"
expect pass "KVM here and no tun, neither named" keeper_wall_holds "$kvm_node" "" "" "" "$spaces"
expect fail "both here, neither named" keeper_wall_holds "$kvm_node" "$tun_node" "" "" "$spaces"
expect fail "none here, both named" keeper_wall_holds "" "" /dev/kvm /dev/net/tun "$spaces"
expect fail "KVM here and no tun, KVM named" keeper_wall_holds "$kvm_node" "" /dev/kvm "" "$spaces"
expect fail "KVM's group root's, both named" keeper_wall_holds "${kvm_node/ 992 / 0 }" "$tun_node" /dev/kvm /dev/net/tun "$wall"
expect fail "KVM read and written by its owner alone, both named" keeper_wall_holds "${kvm_node/ 660/ 600}" "$tun_node" /dev/kvm /dev/net/tun "$wall"
expect fail "tun not read and written by everyone, both named" keeper_wall_holds "$kvm_node" "${tun_node/ 666/ 660}" /dev/kvm /dev/net/tun "$wall"
expect fail "another misc device at /dev/kvm" keeper_wall_holds "${kvm_node/ e8 / e9 }" "$tun_node" /dev/kvm /dev/net/tun "$wall"
expect fail "both named, the keeper giving spaces" keeper_wall_holds "$kvm_node" "$tun_node" /dev/kvm /dev/net/tun "$spaces"
expect fail "both named, the keeper giving spaces for want of room" keeper_wall_holds "$kvm_node" "$tun_node" /dev/kvm /dev/net/tun \
  "[cyfr-locus] info: each person's work runs in its own space on this machine: a first session in a VM, 1 GiB, does not fit the work pool's 512 MiB beside the floor"
expect fail "neither named, the keeper giving the wall" keeper_wall_holds "" "" "" "" "$wall"
expect fail "the keeper said no start line" keeper_wall_holds "$kvm_node" "$tun_node" /dev/kvm /dev/net/tun "booting"
expect fail "a later start line other than the first" keeper_wall_holds "$kvm_node" "$tun_node" /dev/kvm /dev/net/tun "$wall
$spaces"

# ---- candidate release -------------------------------------------------------

# A candidate release's folder as the update cases make it (run.sh
# update_releases): a scaffold at the candidate's version and digests, then
# release.json through release_manifest, with the arguments run.sh passes.
# Prints the folder and the new version, each on a line.
candidate_release() {
  (
    fail() { echo "$*" >&2; exit 1; }
    # shellcheck source=tests/lib/candidate-release.sh
    . "$ROOT/tests/lib/candidate-release.sh"
    local folder="$scratch/candidate" tree versions old new cyfr locus caddy tailscale schema
    rm -rf "$folder" && mkdir -p "$folder"
    tree="$(sed -n 's/^ *version: "\([^"]*\)",$/\1/p' "$ROOT/apps/prima/mix.exs" | head -n 1)"
    versions="$(candidate_versions "$tree" predicates)" || exit 1
    read -r old new <<<"$versions"
    cyfr="sha256:$(printf cyfr | sha256sum | cut -c1-64)"
    locus="sha256:$(printf locus | sha256sum | cut -c1-64)"
    schema="$(printf schema | sha256sum | cut -c1-64)"
    "$ROOT/scripts/scaffold-tarball.sh" "$folder/cyfr-scaffold.tar.gz" "$new" "$cyfr" "$locus" >/dev/null || fail "the scaffold of $new did not build"
    caddy="$(pinned_digest caddy "$ROOT/docker-compose.yml")"
    tailscale="$(pinned_digest tailscale/tailscale "$ROOT/docker-compose.yml")"
    release_manifest "$folder" "$new" "$cyfr" "$NO_ENTERPRISE_IMAGE" "$locus" "$caddy" "$tailscale" "$schema"
    printf '%s\n%s\n' "$folder" "$new"
  )
}

# The release's own check of FOLDER's release.json at VERSION; with a third
# argument, of that manifest with the image of that key dropped.
manifest_accepted() {
  local folder="$1" version="$2" manifest="$1/release.json"
  if [ -n "${3:-}" ]; then
    manifest="$folder/dropped.json"
    python3 -I -c 'import json, sys; m = json.load(open(sys.argv[1])); del m["images"][sys.argv[3]]; json.dump(m, open(sys.argv[2], "w"))' \
      "$folder/release.json" "$manifest" "$3"
  fi
  python3 -I "$ROOT/tests/ci-release-graph.py" --manifest "$manifest" --version "$version" --scaffold "$folder/cyfr-scaffold.tar.gz"
}

if candidate="$(candidate_release 2>&1)"; then
  { read -r candidate_folder; read -r candidate_version; } <<<"$candidate"
  expect pass "the candidate's manifest, as the update cases write it" manifest_accepted "$candidate_folder" "$candidate_version"
  expect fail "the candidate's manifest without its enterprise image" manifest_accepted "$candidate_folder" "$candidate_version" cyfr_enterprise
else
  cases=$((cases + 1)) failures=$((failures + 1))
  echo "FAIL: the candidate release was not made"
  printf '%s\n' "$candidate" | sed 's/^/  /'
fi

# ---- V2 predicates -----------------------------------------------------------

v2_tailnet_head='{"browser":"tailnet","host":"cyfr-1.proof.ts.net","port":4123,"public_url":"https://cyfr-1.proof.ts.net","node_id":"'"$node"'","profiles":["tailnet"]}'
cat >"$scratch/v2-tailnet.env" <<ENV
CYFR_BROWSER=tailnet
CYFR_HOST=cyfr-1.proof.ts.net
CYFR_PORT=4123
CYFR_PUBLIC_URL=https://cyfr-1.proof.ts.net
CYFR_TAILNET_NODE_ID=$node
ENV
v2_tailnet_desc='{"version":1,"listeners":{"proxy":{"bind":"172.16.241.130:4123","hosts":["localhost","127.0.0.1"]},"home":{"socket":"/run/cyfr-edge/http.sock","hosts":["cyfr-1.proof.ts.net"]}}}'
v2_tailnet_run="cyfrd locus locus-guard tailscale teller"
expect pass "v2 tailnet head holds across .env, home.json, services and tailnet state" \
  head_holds_v2 "$v2_tailnet_head" "$scratch/v2-tailnet.env" "$v2_tailnet_desc" "$v2_tailnet_run" "$node" "cyfr-1.proof.ts.net."
expect fail "v2 tailnet head rejects wrong home listener socket" \
  head_holds_v2 "$v2_tailnet_head" "$scratch/v2-tailnet.env" "${v2_tailnet_desc/http.sock/other.sock}" "$v2_tailnet_run" "$node" "cyfr-1.proof.ts.net."
expect fail "v2 tailnet head rejects missing teller service" \
  head_holds_v2 "$v2_tailnet_head" "$scratch/v2-tailnet.env" "$v2_tailnet_desc" "cyfrd locus locus-guard tailscale" "$node" "cyfr-1.proof.ts.net."
expect fail "v2 tailnet head rejects wrong port in home.json" \
  head_holds_v2 "$v2_tailnet_head" "$scratch/v2-tailnet.env" "${v2_tailnet_desc/4123/4000}" "$v2_tailnet_run" "$node" "cyfr-1.proof.ts.net."
expect fail "v2 tailnet head rejects unexpected tunnel listener" \
  head_holds_v2 "$v2_tailnet_head" "$scratch/v2-tailnet.env" '{"version":1,"listeners":{"proxy":{"bind":"172.16.241.130:4123","hosts":["localhost","127.0.0.1"]},"home":{"socket":"/run/cyfr-edge/http.sock","hosts":["cyfr-1.proof.ts.net"]},"tunnel":{"socket":"/run/cyfr-link/endpoint.sock","hosts":["h-a.localhost"]}}}' "$v2_tailnet_run" "$node" "cyfr-1.proof.ts.net."

v2_proxy_head='{"browser":"proxy","host":"proof-home.example","port":4123,"public_url":"https://proof-home.example","publish":"127.0.0.1:4124","profiles":[]}'
cat >"$scratch/v2-proxy.env" <<ENV
CYFR_BROWSER=proxy
CYFR_HOST=proof-home.example
CYFR_PORT=4123
CYFR_PUBLIC_URL=https://proof-home.example
CYFR_PROXY_PUBLISH=127.0.0.1:4124
CYFR_TRUSTED_PROXY_HOPS=1
ENV
v2_proxy_desc='{"version":1,"listeners":{"proxy":{"bind":"172.16.241.130:4123","hosts":["localhost","127.0.0.1","proof-home.example"]}}}'
expect pass "v2 proxy head holds with host on proxy listener and no home socket" \
  head_holds_v2 "$v2_proxy_head" "$scratch/v2-proxy.env" "$v2_proxy_desc" "cyfrd locus locus-guard teller" ""
expect fail "v2 proxy head rejects home listener present" \
  head_holds_v2 "$v2_proxy_head" "$scratch/v2-proxy.env" '{"version":1,"listeners":{"proxy":{"bind":"172.16.241.130:4123","hosts":["localhost","127.0.0.1","proof-home.example"]},"home":{"socket":"/run/cyfr-edge/http.sock","hosts":["proof-home.example"]}}}' "cyfrd locus locus-guard teller" ""

v2_serve='{"TCP":{"443":{"HTTPS":true}},"Web":{"cyfr.proof.ts.net:443":{"Handlers":{"/":{"Proxy":"unix:/run/cyfr-edge/http.sock"}}}}}'
expect pass "v2 Serve config forwards to unix:/run/cyfr-edge/http.sock" serve_config_holds_v2 "$v2_serve" cyfr.proof.ts.net
expect fail "v2 Serve config rejects a TCP proxy target" serve_config_holds_v2 "$serve" cyfr.proof.ts.net
expect fail "v2 Serve config rejects wrong unix path" serve_config_holds_v2 "${v2_serve/http.sock/wrong.sock}" cyfr.proof.ts.net

v2_none_ports='{"4123/tcp":[{"HostIp":"127.0.0.1","HostPort":"4123"}]}'
v2_proxy_ports='{"4123/tcp":[{"HostIp":"127.0.0.1","HostPort":"4123"},{"HostIp":"127.0.0.1","HostPort":"4124"}]}'
expect pass "v2 none publishes CYFR_PORT alone and proxy target refuses" v2_proxy_publication_holds none "" "$v2_none_ports" 4123 '{"refused":true}' 127.0.0.1:4124
expect fail "v2 none rejects second binding on CYFR_PORT" v2_proxy_publication_holds none "" "$v2_proxy_ports" 4123 '{"refused":true}' 127.0.0.1:4124
expect pass "v2 proxy publishes both loopback and proxy bindings and answers HTTP" v2_proxy_publication_holds proxy 127.0.0.1:4124 "$v2_proxy_ports" 4123 '{"status":200}' 127.0.0.1:4124
expect fail "v2 proxy rejects missing proxy binding" v2_proxy_publication_holds proxy 127.0.0.1:4124 "$v2_none_ports" 4123 '{"status":200}' 127.0.0.1:4124
expect fail "v2 proxy rejects 0.0.0.0 binding" v2_proxy_publication_holds proxy 127.0.0.1:4124 '{"4123/tcp":[{"HostIp":"127.0.0.1","HostPort":"4123"},{"HostIp":"0.0.0.0","HostPort":"4124"}]}' 4123 '{"status":200}' 127.0.0.1:4124

v2_unauth="$(fetch_answer 401 '{"Content-Type":["application/json"]}' '{"class":"unauthenticated","reason":"no_session","message":"Sign in first.","stage":"who"}')"
v2_ok_ath="$(fetch_answer 200 '{"Content-Type":["application/json"]}' '{"athanor":{"person":"usr_1","administrator":true,"athanor":"ath_abc","state":"live","bytes":0}}')"
expect pass "v2 cookie holds: unsigned 401 unauthenticated, signed 200 with athanor" v2_cookie_holds "$v2_unauth" "$v2_ok_ath" ath_abc
expect fail "v2 cookie rejects wrong athanor" v2_cookie_holds "$v2_unauth" "$v2_ok_ath" ath_other
expect fail "v2 cookie rejects unsigned 200" v2_cookie_holds "$v2_ok_ath" "$v2_ok_ath" ath_abc
expect pass "v2 anonymous refused holds for plain and forged 401 GateRejection" v2_anonymous_refused "$v2_unauth" "$v2_unauth"
expect fail "v2 anonymous refused rejects 200 on forged" v2_anonymous_refused "$v2_unauth" "$v2_ok_ath"
expect fail "v2 anonymous refused rejects non-unauthenticated class" v2_anonymous_refused "$v2_unauth" "$(fetch_answer 401 '{}' '{"class":"forbidden","reason":"x","message":"y","stage":"who"}')"

v2_candidate_release() {
  (
    fail() { echo "$*" >&2; exit 1; }
    export RELEASE_BOOT_STACK=v2
    # shellcheck source=tests/lib/candidate-release.sh
    . "$ROOT/tests/lib/candidate-release.sh"
    local folder="$scratch/candidate-v2" tree versions old new cyfr locus caddy tailscale schema
    rm -rf "$folder" && mkdir -p "$folder"
    tree="$("$ROOT/scripts/v2/release/version.sh")"
    versions="$(candidate_versions "$tree" predicatesv2)" || exit 1
    read -r old new <<<"$versions"
    cyfr="sha256:$(printf cyfrv2 | sha256sum | cut -c1-64)"
    locus="sha256:$(printf locusv2 | sha256sum | cut -c1-64)"
    schema="$(printf schemav2 | sha256sum | cut -c1-64)"
    "$ROOT/scripts/v2/release/scaffold.sh" "$folder/cyfr-scaffold.tar.gz" "$new" "$cyfr" "$locus" >/dev/null || fail "the V2 scaffold did not build"
    caddy="$(pinned_digest caddy "$ROOT/deploy/v2/docker-compose.yml")"
    tailscale="$(pinned_digest tailscale/tailscale "$ROOT/deploy/v2/docker-compose.yml")"
    release_manifest "$folder" "$new" "$cyfr" "$NO_ENTERPRISE_IMAGE" "$locus" "$caddy" "$tailscale" "$schema"
    printf '%s\n%s\n' "$folder" "$new"
  )
}
if candidate="$(v2_candidate_release 2>&1)"; then
  { read -r candidate_folder; read -r candidate_version; } <<<"$candidate"
  expect pass "the V2 candidate's manifest passes ci-release-graph.py --manifest" manifest_accepted "$candidate_folder" "$candidate_version"
  expect fail "the V2 candidate's manifest without its enterprise image fails" manifest_accepted "$candidate_folder" "$candidate_version" cyfr_enterprise
else
  cases=$((cases + 1)) failures=$((failures + 1))
  echo "FAIL: the V2 candidate release was not made"
  printf '%s\n' "$candidate" | sed 's/^/  /'
fi

echo "$cases cases, $failures failed"
[ "$failures" -eq 0 ]
