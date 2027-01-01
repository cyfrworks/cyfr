#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The Compose proof's whole-object predicates (tests/compose-proof/
# predicates.sh) on canned objects: each passes the object a case expects,
# and fails when any field it holds is changed, dropped or added to.
#
#   head_holds          every head field (host, port, public URL, email,
#                       publication, profiles and the services they start,
#                       the node id and name read from the tailnet state) in
#                       .env, in the home's description and in what runs
#   serve_config_holds  the complete Serve configuration
#   preview_holds       the complete preview: the new head's words, the
#                       fields that change, the address-change steps and
#                       the command's refusal
#   cookie_holds        the exact signed-out and signed-in answers
#   anonymous_refused   a forged anonymous call and the plain one each
#                       refused as the home refuses an anonymous call
#   capabilities_hold   each proxy's capabilities and security options
#   published_ports_hold every binding a kind publishes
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

domain_ports='caddy :443:443/tcp
caddy :443:443/udp
caddy :80:80/tcp'
expect pass "a kind that publishes nothing" published_ports_hold "" ""
expect pass "domain publishes Caddy's TCP and UDP ports" published_ports_hold "$domain_ports" "$domain_ports"
expect fail "a port published by a kind that publishes none" published_ports_hold "tailscale 127.0.0.1:1055:1055/tcp" ""
expect fail "nothing published where domain publishes Caddy's" published_ports_hold "" "$domain_ports"
expect fail "a missing port" published_ports_hold "${domain_ports%$'\n'*}" "$domain_ports"
expect fail "a port on the loopback alone" published_ports_hold "${domain_ports/caddy :80/caddy 127.0.0.1:80}" "$domain_ports"
expect fail "another host port" published_ports_hold "${domain_ports/:80:80/:8080:80}" "$domain_ports"
expect fail "another container port" published_ports_hold "${domain_ports/:80\/tcp/:81\/tcp}" "$domain_ports"
expect fail "TCP published as UDP" published_ports_hold "${domain_ports/80\/tcp/80\/udp}" "$domain_ports"
expect fail "a duplicate publication" published_ports_hold "$domain_ports
caddy :80:80/tcp" "$domain_ports"
expect fail "an added service publication" published_ports_hold "$domain_ports
planted 127.0.0.1:1234:1234/tcp" "$domain_ports"

# ---- proxy_publication_holds -------------------------------------------------

none_ports='{"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"4000"}],"4300/tcp":null}'
proxy_ports='{"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"4000"},{"HostIp":"127.0.0.1","HostPort":"4001"}],"4300/tcp":null}'
swapped_ports='{"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"4001"},{"HostIp":"127.0.0.1","HostPort":"4000"}],"4300/tcp":null}'
other_ports='{"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"4000"},{"HostIp":"127.0.0.2","HostPort":"8443"}],"4300/tcp":null}'
wide_ports='{"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"4000"},{"HostIp":"0.0.0.0","HostPort":"4001"}],"4300/tcp":null}'
thrice_ports='{"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"4000"},{"HostIp":"127.0.0.1","HostPort":"4001"},{"HostIp":"::1","HostPort":"4001"}],"4300/tcp":null}'
alone_ports='{"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"4001"}],"4300/tcp":null}'
second_ports='{"4000/tcp":[{"HostIp":"127.0.0.1","HostPort":"4000"}],"4300/tcp":[{"HostIp":"127.0.0.1","HostPort":"4300"}]}'
refused='{"refused":true}'
answered='{"status":200}'
at=127.0.0.1:4001
for kind in none tailnet domain; do
  expect pass "$kind publishes CYFR_PORT alone, and nothing answers where proxy would" proxy_publication_holds "$kind" "" "$none_ports" 4000 "$refused" "$at"
  expect fail "$kind with a second binding" proxy_publication_holds "$kind" "" "$proxy_ports" 4000 "$refused" "$at"
  expect fail "$kind with something answering where proxy publishes" proxy_publication_holds "$kind" "" "$none_ports" 4000 "$answered" "$at"
  expect fail "$kind with a second port published" proxy_publication_holds "$kind" "" "$second_ports" 4000 "$refused" "$at"
done
expect pass "proxy publishes at the head's address too, and it answers" proxy_publication_holds proxy "$at" "$proxy_ports" 4000 "$answered" "$at"
expect pass "proxy, its bindings read in the other order" proxy_publication_holds proxy "$at" "$swapped_ports" 4000 "$answered" "$at"
expect pass "proxy at another IPv4 loopback address" proxy_publication_holds proxy 127.0.0.2:8443 "$other_ports" 4000 "$answered" 127.0.0.2:8443
expect fail "proxy with its publication missing" proxy_publication_holds proxy "$at" "$none_ports" 4000 "$answered" "$at"
expect fail "proxy with nothing answering at the publication" proxy_publication_holds proxy "$at" "$proxy_ports" 4000 "$refused" "$at"
expect fail "proxy published at every address of the host" proxy_publication_holds proxy "$at" "$wide_ports" 4000 "$answered" "$at"
expect fail "proxy published at another port than the head's" proxy_publication_holds proxy 127.0.0.1:4002 "$proxy_ports" 4000 "$answered" 127.0.0.1:4002
expect fail "proxy publishing a third address too" proxy_publication_holds proxy "$at" "$thrice_ports" 4000 "$answered" "$at"
expect fail "proxy without this machine's own publication" proxy_publication_holds proxy "$at" "$alone_ports" 4000 "$answered" "$at"
expect fail "an answer that is no HTTP status" proxy_publication_holds proxy "$at" "$proxy_ports" 4000 '{"status":"200"}' "$at"
expect fail "a head of no kind" proxy_publication_holds local "" "$none_ports" 4000 "$refused" "$at"
expect fail "a proxy head without a publication" proxy_publication_holds proxy "" "$proxy_ports" 4000 "$answered" "$at"
expect fail "a head with a publication and no proxy" proxy_publication_holds none "$at" "$none_ports" 4000 "$refused" "$at"
expect fail "unreadable bindings" proxy_publication_holds none "" "not json" 4000 "$refused" "$at"

# ---- head_holds --------------------------------------------------------------

# A tailnet head as the proof expects one, .env as cyfr access writes it,
# and the home's description from it.
node=nProofB1CNTRL
tailnet_head='{"browser":"tailnet","host":"cyfr-1.proof.ts.net","port":4123,"public_url":"https://cyfr-1.proof.ts.net","node_id":"'"$node"'","profiles":["tailnet"]}'
cat >"$scratch/env" <<ENV
# a comment
CYFR_LOCUS_RUNTIME_ROOT='kept'
CYFR_BROWSER=tailnet
CYFR_HOST=cyfr-1.proof.ts.net
CYFR_PORT=4123
CYFR_PUBLIC_URL=https://cyfr-1.proof.ts.net
CYFR_TAILNET_NODE_ID=$node
CADDY_ACME_EMAIL=
ENV
local_listener='{"bind":"172.16.241.130:4123","hosts":["localhost","127.0.0.1"]}'
described() { printf '{"version":1,"listeners":{%s}}\n' "$1"; }
edge_listener() { printf '{"socket":"/run/cyfr-edge/http.sock","hosts":["%s"]}' "$1"; }
tailnet_desc="$(described '"proxy":'"$local_listener"',"home":'"$(edge_listener cyfr-1.proof.ts.net)")"
tunnel='"tunnel":{"socket":"/run/cyfr-link/endpoint.sock"}'
none_runs="cyfrd locus locus-guard teller"
tailnet_runs="cyfrd locus locus-guard tailscale teller"
domain_runs="caddy cyfrd locus locus-guard teller"
# `$1` the head, `$2` .env, `$3` the description, `$4` what runs, `$5` the
# state's node id and `$6` its machine's name (Self.DNSName).
holds() { head_holds "$1" "$2" "${3:-$tailnet_desc}" "${4:-$tailnet_runs}" "${5-$node}" "${6-cyfr-1.proof.ts.net.}"; }
expect pass "a tailnet head, held whole in .env, home.json, what runs and the tailnet state" holds "$tailnet_head" "$scratch/env"
# .env and home.json agreeing on a name the tailnet state does not hold, the
# head expected from them: the state's name is the expectation.
wrong_head="${tailnet_head//cyfr-1.proof.ts.net/wrong.proof.ts.net}"
wrong_desc="${tailnet_desc/cyfr-1.proof.ts.net/wrong.proof.ts.net}"
sed 's/cyfr-1\.proof\.ts\.net/wrong.proof.ts.net/g' "$scratch/env" >"$scratch/wrong"
expect fail "a .env and home.json agreeing on a name other than the state's" holds "$wrong_head" "$scratch/wrong" "$wrong_desc"
expect pass "the same head where the state holds that name" holds "$wrong_head" "$scratch/wrong" "$wrong_desc" "" "$node" wrong.proof.ts.net.
expect pass "the same head where the state holds another node by design" holds "$wrong_head" "$scratch/wrong" "$wrong_desc" "" -
expect fail "a state name read without its trailing dot" holds "$tailnet_head" "$scratch/env" "" "" "$node" cyfr-1.proof.ts.net
expect fail "a tailnet head with no name read from the state" holds "$tailnet_head" "$scratch/env" "" "" "$node" ""
url_head="${tailnet_head//https:\/\/cyfr-1.proof.ts.net/https://cyfr-1.proof.ts.net:8443}"
sed 's|^CYFR_PUBLIC_URL=.*|CYFR_PUBLIC_URL=https://cyfr-1.proof.ts.net:8443|' "$scratch/env" >"$scratch/url"
expect fail "a public URL other than the state's name's, held in .env" holds "$url_head" "$scratch/url"
edit() {
  sed "$1" "$scratch/env" >"$scratch/$2"
}
edit 's/^CYFR_PORT=4123$/CYFR_PORT=4001/' port
expect fail "another port in .env" holds "$tailnet_head" "$scratch/port"
expect fail "another port in home.json" holds "$tailnet_head" "$scratch/env" "${tailnet_desc/4123/4000}"
edit 's/^CADDY_ACME_EMAIL=$/CADDY_ACME_EMAIL=ops@example.com/' email
expect fail "an email the head has none of" holds "$tailnet_head" "$scratch/email"
edit '/^CYFR_PUBLIC_URL=/d' nourl
expect fail "the head's public URL missing" holds "$tailnet_head" "$scratch/nourl"
edit 's/^CYFR_HOST=.*/CYFR_HOST=cyfr.proof.ts.net/' host
expect fail "another host in .env" holds "$tailnet_head" "$scratch/host"
edit 's/^CYFR_BROWSER=.*/CYFR_BROWSER=domain/' mode
expect fail "another kind" holds "$tailnet_head" "$scratch/mode"
edit "s/^CYFR_TAILNET_NODE_ID=.*/CYFR_TAILNET_NODE_ID=nOtherCNTRL/" nodeid
expect fail "a node id in .env other than the state's" holds "$tailnet_head" "$scratch/nodeid"
printf 'CYFR_LINK=on\n' | cat "$scratch/env" - >"$scratch/link"
expect fail "the link on in .env and not in the head" holds "$tailnet_head" "$scratch/link"
expect fail "a state holding another node" holds "$tailnet_head" "$scratch/env" "" "" nOtherCNTRL
expect fail "the home listener at another socket" holds "$tailnet_head" "$scratch/env" "${tailnet_desc/http.sock/other.sock}"
expect fail "the home listener for another host" holds "$tailnet_head" "$scratch/env" "${tailnet_desc/cyfr-1.proof/cyfr.proof}"
expect fail "no home listener" holds "$tailnet_head" "$scratch/env" "$(described '"proxy":'"$local_listener")"
expect fail "the proxy listener for the browser address too" holds "$tailnet_head" "$scratch/env" "${tailnet_desc/\"127.0.0.1\"/\"127.0.0.1\",\"cyfr-1.proof.ts.net\"}"
expect fail "no proxy listener" holds "$tailnet_head" "$scratch/env" "$(described '"home":'"$(edge_listener cyfr-1.proof.ts.net)")"
expect fail "a tunnel listener with the link off" holds "$tailnet_head" "$scratch/env" "${tailnet_desc%\}\}},$tunnel}}"
expect fail "a description that cannot be read" holds "$tailnet_head" "$scratch/env" "not json"
expect fail "a proxy running that no profile starts" holds "$tailnet_head" "$scratch/env" "" "caddy $tailnet_runs"
expect fail "the profile's proxy not running" holds "$tailnet_head" "$scratch/env" "" "$none_runs"
expect fail "the teller not running" holds "$tailnet_head" "$scratch/env" "" "cyfrd locus locus-guard tailscale"
expect fail "an expected head with a profile the proof knows no proxy of" \
  holds "${tailnet_head/\[\"tailnet\"\]/[\"proof-never\",\"tailnet\"]}" "$scratch/env"
expect fail "an expected head with a field no access setting holds" holds "${tailnet_head%\}},\"extra\":1}" "$scratch/env"

link_head="${tailnet_head/\[\"tailnet\"\]/[\"link\",\"tailnet\"]}"
expect pass "the same head with the link on, its tunnel listener and its service" \
  holds "$link_head" "$scratch/link" "${tailnet_desc%\}\}},$tunnel}}" "cyfrd link locus locus-guard tailscale teller"
expect fail "the link on with no tunnel listener" \
  holds "$link_head" "$scratch/link" "$tailnet_desc" "cyfrd link locus locus-guard tailscale teller"

local_head='{"browser":"none","host":"localhost","port":4123,"profiles":[]}'
local_desc="$(described '"proxy":'"$local_listener")"
printf 'CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4123\n' >"$scratch/local"
expect pass "a head with no browser address" holds "$local_head" "$scratch/local" "$local_desc" "$none_runs" ""
printf 'CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4123\nCYFR_PUBLIC_URL=http://localhost:4123\n' >"$scratch/local-url"
expect fail "a .env with no browser address and a public URL added" holds "$local_head" "$scratch/local-url" "$local_desc" "$none_runs" ""
expect fail "a home listener with no browser address" \
  holds "$local_head" "$scratch/local" "$(described '"proxy":'"$local_listener"',"home":'"$(edge_listener localhost)")" "$none_runs" ""

domain_head='{"browser":"domain","host":"cyfr.example.com","port":4123,"public_url":"https://cyfr.example.com","acme_email":"ops@example.com","profiles":["domain"]}'
domain_desc="$(described '"proxy":'"$local_listener"',"home":'"$(edge_listener cyfr.example.com)")"
printf 'CYFR_BROWSER=domain\nCYFR_HOST=cyfr.example.com\nCYFR_PORT=4123\nCYFR_PUBLIC_URL=https://cyfr.example.com\nCADDY_ACME_EMAIL=ops@example.com\n' >"$scratch/domain"
expect pass "a domain head with its certificate email" holds "$domain_head" "$scratch/domain" "$domain_desc" "$domain_runs" ""
sed '/^CADDY_ACME_EMAIL=/d' "$scratch/domain" >"$scratch/domain-email"
expect fail "a domain head whose certificate email .env lacks" holds "$domain_head" "$scratch/domain-email" "$domain_desc" "$domain_runs" ""

proxy_head='{"browser":"proxy","host":"cyfr.example.com","port":4123,"public_url":"https://cyfr.example.com","publish":"127.0.0.1:4124","profiles":[]}'
proxy_desc="${local_desc/\"127.0.0.1\"/\"127.0.0.1\",\"cyfr.example.com\"}"
printf 'CYFR_BROWSER=proxy\nCYFR_HOST=cyfr.example.com\nCYFR_PORT=4123\nCYFR_PUBLIC_URL=https://cyfr.example.com\nCYFR_PROXY_PUBLISH=127.0.0.1:4124\nCYFR_TRUSTED_PROXY_HOPS=1\n' >"$scratch/proxy"
expect pass "a proxy head, its host on the proxy listener, no proxy of the stack's running" holds "$proxy_head" "$scratch/proxy" "$proxy_desc" "$none_runs" ""
sed '/^CYFR_PROXY_PUBLISH=/d' "$scratch/proxy" >"$scratch/proxy-unpublished"
expect fail "a proxy head whose publication .env lacks" holds "$proxy_head" "$scratch/proxy-unpublished" "$proxy_desc" "$none_runs" ""
expect fail "a proxy head whose host the proxy listener lacks" holds "$proxy_head" "$scratch/proxy" "$local_desc" "$none_runs" ""
expect fail "a proxy head with a home listener" \
  holds "$proxy_head" "$scratch/proxy" "${proxy_desc%\}\}},\"home\":$(edge_listener cyfr.example.com)}}" "$none_runs" ""
expect fail "a proxy head with Caddy running" holds "$proxy_head" "$scratch/proxy" "$proxy_desc" "$domain_runs" ""

# ---- serve_config_holds ------------------------------------------------------

serve='{"TCP":{"443":{"HTTPS":true}},"Web":{"cyfr.proof.ts.net:443":{"Handlers":{"/":{"Proxy":"unix:/run/cyfr-edge/http.sock"}}}}}'
expect pass "the engine's Serve configuration" serve_config_holds "$serve" cyfr.proof.ts.net
for mutated in \
  "${serve/\"443\":\{\"HTTPS\":true\}/\"443\":{\"HTTPS\":true\},\"8443\":{\"HTTPS\":true\}}" \
  "${serve/\"\/\":\{/\"\/x\":{\"Proxy\":\"http:\/\/cyfrd:4000\"\},\"\/\":{}" \
  "${serve%\}},\"AllowFunnel\":{\"cyfr.proof.ts.net:443\":true}}" \
  "${serve/unix:\/run\/cyfr-edge\/http.sock/http://cyfrd:4000}" \
  "${serve/http.sock/other.sock}" \
  "${serve/cyfr.proof/other.proof}" \
  "${serve/\"HTTPS\":true/\"HTTPS\":false}" \
  '{}' 'not json'; do
  expect fail "a Serve configuration other than the engine's: ${mutated:0:120}" serve_config_holds "$mutated" cyfr.proof.ts.net
done

# ---- preview_holds -----------------------------------------------------------

a='{"browser":"tailnet","host":"cyfr.proof.ts.net","port":4123,"public_url":"https://cyfr.proof.ts.net","node_id":"nA","profiles":["tailnet"]}'
b='{"browser":"tailnet","host":"cyfr-1.proof.ts.net","port":4123,"public_url":"https://cyfr-1.proof.ts.net","node_id":"nB","profiles":["tailnet"]}'
changes_to() {
  python3 -I -c '
import json, re, sys
source = open(sys.argv[1]).read()
STRING = r"\"(?:[^\"\\\\]|\\\\.)*\""
m = re.search(r"var %s = \[\]string\{(.*?)\n\}" % sys.argv[2], source, re.S)
steps = [json.loads(s) for s in re.findall(STRING, m.group(1))]
if sys.argv[2] == "noAddress":
    steps.append(json.loads(re.search(r"^const LinkStaysOff = (%s)$" % STRING, source, re.M).group(1)))
for i, s in enumerate(steps, 1):
    print(f"  {i}. {s}")
print(json.loads(re.search(r"^const AccountsUnchanged = (\".*\")$", source, re.M).group(1)))' "$ROOT/apps/codex/internal/access/switch.go" "$1"
}
changes="$(changes_to otherAddress)"
closed="$(changes_to noAddress)"
cat >"$scratch/preview" <<LOG
\$ cyfr access browser tailnet
CYFR will be reached by your devices on Tailscale at https://cyfr-1.proof.ts.net.
  Tailnet machine: cyfr.proof.ts.net → a new machine, cyfr-1.proof.ts.net
The address changes, so:
$changes
Error: Nothing changed: there is no terminal to ask at. Run it again at a terminal, or with --yes to make the change without asking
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
mutate_preview '/^Accounts and their passkeys stay/a\  5. An extra step.' extra "a line added to the preview"
mutate_preview '/^Accounts and their passkeys stay/d' accounts "the line on accounts dropped"
# shellcheck disable=SC2016
mutate_preview '$d' refusal "the refusal after it missing"
# shellcheck disable=SC2016
mutate_preview '$c\panic: failed while parsing --yes' panic "a failure naming --yes in place of the refusal"
# shellcheck disable=SC2016
mutate_preview '$s/, or with --yes to make the change without asking$//' cut "the refusal cut short"
# shellcheck disable=SC2016
mutate_preview '$s/^Error: //' bare "the refusal not printed as the command's error"
none_head='{"browser":"none","host":"localhost","port":4123,"profiles":[]}'
cat >"$scratch/preview-proxy" <<LOG
\$ cyfr access browser proxy --domain cyfr.example.com
CYFR will be reached by anyone your own proxy lets through, who still has to sign in, at https://cyfr.example.com, through your proxy, which forwards to http://127.0.0.1:4124.
Error: Nothing changed: there is no terminal to ask at. Run it again at a terminal, or with --yes to make the change without asking
LOG
private=http://h-xeypbemm44chehc5.localhost:4123
expect pass "the complete preview of none to proxy" preview_holds "$scratch/preview-proxy" "$none_head" "$proxy_head" "$private"
expect fail "a head with no browser address read without its private address" preview_holds "$scratch/preview-proxy" "$none_head" "$proxy_head"
sed "s|^Error: |The address changes, so:\\
Error: |" "$scratch/preview-proxy" >"$scratch/preview-first-changes"
expect fail "a first address said to take one away" preview_holds "$scratch/preview-first-changes" "$none_head" "$proxy_head" "$private"
sed 's|forwards to http://127.0.0.1:4124|forwards to http://127.0.0.1:4125|' "$scratch/preview-proxy" >"$scratch/preview-proxy-port"
expect fail "the preview naming another publication" preview_holds "$scratch/preview-proxy-port" "$none_head" "$proxy_head" "$private"
cat >"$scratch/preview-none" <<LOG
\$ cyfr access browser none
CYFR will be reached from this computer at $private.
CYFR will no longer be at https://cyfr.example.com, so:
$closed
Error: Nothing changed: there is no terminal to ask at. Run it again at a terminal, or with --yes to make the change without asking
LOG
expect pass "the complete preview of proxy to none, at the private address" preview_holds "$scratch/preview-none" "$proxy_head" "$none_head" "$private"
sed 's|at http://h-xeypbemm44chehc5.localhost:4123\.$|at http://localhost:4123.|' "$scratch/preview-none" >"$scratch/preview-none-localhost"
expect fail "the preview naming localhost as the address" preview_holds "$scratch/preview-none-localhost" "$proxy_head" "$none_head" "$private"
# shellcheck disable=SC2016
mutate_preview '$s/Nothing changed/The change was made/' made "a refusal saying the change was made"
expect fail "the preview read against another new head" preview_holds "$scratch/preview" "$a" "${b//cyfr-1/cyfr-2}"
expect fail "the preview read against another old head" preview_holds "$scratch/preview" "${a//cyfr.proof/cyfr-0.proof}" "$b"

# ---- cookie_holds ------------------------------------------------------------

# A `standin fetch` answer: status `$1`, headers JSON `$2`, body `$3`.
fetch_answer() { python3 -I -c 'import json, sys; print(json.dumps({"status": int(sys.argv[1]), "headers": json.loads(sys.argv[2]), "body": sys.argv[3]}))' "$@"; }
json_headers='{"Content-Type":["application/json"]}'
rejection='{"class":"unauthenticated","reason":"no_session","message":"Sign in first.","stage":"who"}'
unsigned="$(fetch_answer 401 "$json_headers" "$rejection")"
athanor() { printf '{"athanor":{"person":"usr_1","administrator":true,"athanor":"%s","state":"live","bytes":0}}' "$1"; }
signed="$(fetch_answer 200 "$json_headers" "$(athanor ath_abc)")"
expect pass "signed out 401 unauthenticated, signed in 200 with the person's athanor" cookie_holds "$unsigned" "$signed" ath_abc
expect fail "a signed 500" cookie_holds "$unsigned" "$(fetch_answer 500 '{}' oops)" ath_abc
expect fail "another person's athanor" cookie_holds "$unsigned" "$(fetch_answer 200 "$json_headers" "$(athanor ath_other)")" ath_abc
expect fail "a signed-in answer that names no athanor" cookie_holds "$unsigned" "$(fetch_answer 200 "$json_headers" '{}')" ath_abc
expect fail "an unchanged principal (signed answered as unsigned)" cookie_holds "$unsigned" "$unsigned" ath_abc
expect fail "the person's athanor without the cookie" cookie_holds "$signed" "$signed" ath_abc
expect fail "a 401 of another class without the cookie" \
  cookie_holds "$(fetch_answer 401 "$json_headers" "${rejection/unauthenticated/forbidden}")" "$signed" ath_abc
expect fail "no answer with the cookie" cookie_holds "$unsigned" '{"error":"tls","detail":"x"}' ath_abc
expect fail "no answer without the cookie" cookie_holds '{"error":"tls","detail":"x"}' "$signed" ath_abc

# ---- anonymous_refused -------------------------------------------------------

expect pass "a forged anonymous call refused as the plain one, 401 with the gate's rejection" anonymous_refused "$unsigned" "$unsigned"
expect pass "the same, each after the address from_network prints" anonymous_refused "IP=172.16.234.9
$unsigned" "IP=172.16.234.10
$unsigned"
# Both answered alike, but not with the anonymous refusal.
both() { expect fail "$1" anonymous_refused "$2" "$2"; }
both "both calls answered 500" "$(fetch_answer 500 '{}' oops)"
both "both calls answered 200" "$signed"
both "both calls' rejection at 200" "$(fetch_answer 200 "$json_headers" "$rejection")"
both "both calls' rejection at 403" "$(fetch_answer 403 "$json_headers" "$rejection")"
both "both calls rejected with another class" "$(fetch_answer 401 "$json_headers" "${rejection/unauthenticated/forbidden}")"
both "both calls rejected with a card beside it" "$(fetch_answer 401 "$json_headers" "${rejection%\}},\"card\":\"crd_1\"}")"
both "both calls rejected with no stage" "$(fetch_answer 401 "$json_headers" "${rejection/,\"stage\":\"who\"/}")"
both "both calls' 401 with a body that is not JSON" "$(fetch_answer 401 '{}' 'Unauthorized')"
both "no answer to either" 'IP=172.16.234.9'
expect fail "the forged call answered" anonymous_refused "$unsigned" "$signed"
expect fail "the plain call answered" anonymous_refused "$signed" "$unsigned"
expect fail "the forged call got no answer" anonymous_refused "$unsigned" 'IP=172.16.234.9'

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
    tree="$("$ROOT/scripts/release/version.sh")"
    versions="$(candidate_versions predicates "$tree")" || exit 1
    read -r old new <<<"$versions"
    cyfr="sha256:$(printf cyfr | sha256sum | cut -c1-64)"
    locus="sha256:$(printf locus | sha256sum | cut -c1-64)"
    schema="$(printf schema | sha256sum | cut -c1-64)"
    "$ROOT/scripts/release/scaffold.sh" "$folder/cyfr-scaffold.tar.gz" "$new" "$cyfr" "$locus" >/dev/null || fail "the scaffold of $new did not build"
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

echo "$cases cases, $failures failed"
[ "$failures" -eq 0 ]
