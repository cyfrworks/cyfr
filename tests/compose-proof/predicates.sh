# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The Compose proof's whole-object predicates, sourced by
# tests/compose-proof/run.sh and held to canned answers by
# tests/compose-proof/predicates-test.sh. Each compares the complete object
# a check is about with the complete object the case expects, every field
# exact or bound to an independent read, and on failure says on stdout
# what differs. ROOT is the checkout.

# The head, as the access vectors spell one, that the project runs: `$1` the
# expected head (JSON: browser, host, port, public_url, acme_email,
# node_id, publish, profiles), `$2` .env, `$3` the cyfr container's
# environment (`docker inspect` .Config.Env as JSON), `$4` the project's
# running services, one line, sorted, `$5` the node id the tailnet state
# holds and `$6` the machine's name it holds (Self.DNSName, with the
# trailing dot), both read apart from .env (empty where no node runs; `$5`
# `-` where the state holds another node by design, as a mismatched start
# leaves it, which the case holds apart). Every access setting .env and the
# running cyfr hold is the head's, a field the head lacks unset; the
# services running are cyfr and the proxy each of the head's profiles
# starts; a tailnet head's node id is the state's, and its host and public
# URL are the state's name without the dot and https:// that name, so a
# head expected from what .env holds is no head the machine has. The
# access settings are the ones the access vectors' derivations assign or
# remove, those of a change that states a trust in a proxy's forwarded
# headers aside (its keys are written beside the head, none of its
# fields), and the proof's mapping of them to head fields is held to that
# set.
head_holds() {
  python3 -I - "$ROOT/tests/fixtures/access.json" "$@" <<'PY'
import json, sys
vectors, want, env_path, container_env, running, state_id = sys.argv[1:7]
state_name = sys.argv[7] if len(sys.argv) > 7 else ""
FIELDS = {"browser": "CYFR_BROWSER", "host": "CYFR_HOST", "port": "CYFR_PORT", "public_url": "CYFR_PUBLIC_URL",
          "acme_email": "CADDY_ACME_EMAIL", "node_id": "CYFR_TAILNET_NODE_ID", "publish": "CYFR_PROXY_PUBLISH"}
# The services each profile starts; the link's profile is CYFR_LINK=on,
# which the head holds as that profile alone.
PROXIES = {"domain": "caddy", "tailnet": "tailscale", "link": "link"}
problems = []
derived = set()
for v in json.load(open(vectors))["derive"]:
    if v.get("target", {}).get("hops") or v.get("target", {}).get("cidrs"):
        continue
    derived |= set(v.get("assignments", {})) | set(v.get("removals", []))
if derived != set(FIELDS.values()) | {"CYFR_LINK"}:
    sys.exit(print(f"the access vectors derive {sorted(derived)}, which the proof's head fields do not map: {sorted(FIELDS.values())} and CYFR_LINK") or 1)
head = json.loads(want)
unknown = set(head) - set(FIELDS) - {"profiles"}
if unknown:
    sys.exit(print(f"the expected head has fields no access setting holds: {sorted(unknown)}") or 1)
expected = {key: str(head[field]) for field, key in FIELDS.items() if head.get(field) not in (None, "")}
if "link" in (head.get("profiles") or []):
    expected["CYFR_LINK"] = "on"
def dotenv(path):
    values = {}
    for line in open(path).read().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        name, _, value = line.partition("=")
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        values[name.strip()] = value
    return values
held = {k: v for k, v in dotenv(env_path).items() if k in set(FIELDS.values()) | {"CYFR_LINK"} and v not in ("", "off" if k == "CYFR_LINK" else "")}
if held != expected:
    problems.append(f".env holds the access settings {json.dumps(held, sort_keys=True)}, not the head's {json.dumps(expected, sort_keys=True)}")
try:
    runs = dict(e.split("=", 1) for e in json.loads(container_env) or [])
except ValueError:
    runs = None
if runs is None:
    problems.append(f"cyfr's environment could not be read: {container_env[:200]!r}")
else:
    running_env = {k: v for k, v in runs.items() if k in set(FIELDS.values()) | {"CYFR_LINK"} and v not in ("", "off" if k == "CYFR_LINK" else "")}
    if running_env != expected:
        problems.append(f"the running cyfr holds the access settings {json.dumps(running_env, sort_keys=True)}, not the head's {json.dumps(expected, sort_keys=True)}")
profiles = head.get("profiles")
if not isinstance(profiles, list) or any(p not in PROXIES for p in profiles):
    problems.append(f"the head's profiles {profiles!r} are not the proxies' the proof knows ({sorted(PROXIES)})")
else:
    services = " ".join(sorted(["cyfr"] + [PROXIES[p] for p in profiles]))
    if running != services:
        problems.append(f"the project runs '{running}', not '{services}'")
if head.get("browser") == "tailnet" and state_id != "-":
    if state_id != head.get("node_id"):
        problems.append(f"the tailnet state holds the node {state_id or 'none'!r}, not the head's {head.get('node_id')!r}")
    if len(state_name) < 2 or not state_name.endswith("."):
        problems.append(f"the tailnet state's machine name {state_name!r} is no DNSName (a name with its trailing dot)")
    else:
        name = state_name[:-1]
        if (head.get("host"), head.get("public_url")) != (name, f"https://{name}"):
            problems.append(f"the head's host and public URL are {head.get('host')!r} and {head.get('public_url')!r}, not the tailnet state's {name!r} and 'https://{name}'")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
}

# Serve's applied configuration `$1` (JSON) is exactly the engine's for the
# node `$2` forwarding to cyfr's proxy listener on `$3`: one TCP listener,
# 443, HTTPS, one web server, `$2`:443, with one handler, / proxied to
# http://cyfr:`$3`, and nothing else (no Funnel, no other listener or
# handler).
serve_config_holds() {
  python3 -I - "$@" <<'PY'
import json, sys
text, name, port = sys.argv[1:4]
want = {"TCP": {"443": {"HTTPS": True}}, "Web": {f"{name}:443": {"Handlers": {"/": {"Proxy": f"http://cyfr:{port}"}}}}}
try:
    got = json.loads(text)
except ValueError:
    sys.exit(print(f"Serve's configuration is not JSON: {text[:200]!r}") or 1)
if got != want:
    sys.exit(print(f"Serve's configuration is {json.dumps(got, sort_keys=True)}, not {json.dumps(want, sort_keys=True)}") or 1)
PY
}

# The preview the command line printed in `$1` (a log, its first line the
# command) for the switch from head `$2` to head `$3` (JSON), on a CYFR
# that has booted, so someone may be set up on it, whose private address is
# `$4` (needed only where a head has no browser address): exactly the
# preview block, who will reach CYFR at the new head's address, its browser
# address or with none its private one (the access vectors' words for its
# kind; apps/codex/cmd/access.go reachedBy), a line for each
# other field that changes (a tailnet machine replaced, without its node
# id, the certificate email, the ports unless the new head is a domain's, the
# port on this computer; access.go changedRows), and,
# as the address changes, the engine's address-change steps
# (apps/codex/internal/access/switch.go addressChanges) and the line on
# accounts after them (AccountsUnchanged there); then one line, the
# command's refusal that it made no change: the complete sentence
# apps/codex/cmd/access.go showUnconfirmed returns, as the command line
# prints an error ("Error: ", apps/codex/cmd/root.go).
preview_holds() {
  python3 -I - "$ROOT/tests/fixtures/access.json" "$ROOT/apps/codex/internal/access/switch.go" \
    "$ROOT/apps/codex/cmd/access.go" "$@" <<'PY'
import json, re, sys
vectors, switch_go, access_go, log, old_text, new_text = sys.argv[1:7]
private = sys.argv[7] if len(sys.argv) > 7 else ""
words = json.load(open(vectors))["words"]
def described(head):
    # The words of a head: the vectors' for a head of the same kind and
    # email presence, with its own address, email and publication.
    shaped = [w for w in words if w["head"]["browser"] == head["browser"] and bool(w["head"].get("acme_email")) == bool(head.get("acme_email"))]
    if not shaped:
        sys.exit(print(f"the access vectors hold no words for a {head['browser']} head like {head}") or 1)
    said = dict(s.partition(": ")[::2] for s in shaped[0]["sentences"])
    who, email, ports = said["Who can reach CYFR"], said.get("Certificate email", "none"), said["Ports opened on this machine"]
    if head["browser"] != "none":
        address = head["public_url"]
    elif private:
        address = private
    else:
        sys.exit(print(f"a head with no browser address is read with its private address, and none was given: {head}") or 1)
    return {"who": who, "address": address, "email": head.get("acme_email") or email, "ports": ports,
            "forward": f"http://{head['publish']}" if head.get("publish") else ""}
old, new = json.loads(old_text), json.loads(new_text)
was, now = described(old), described(new)
if new["browser"] == "tailnet":
    lead = f"by your devices on Tailscale at {now['address']}"
elif new["browser"] == "domain":
    lead = f"by {now['who']}, at {now['address']}, through ports {now['ports']} on this machine"
elif new["browser"] == "proxy":
    lead = f"by {now['who']}, at {now['address']}, through your proxy, which forwards to {now['forward']}"
else:
    lead = f"from this computer at {now['address']}"
block = [f"CYFR will be reached {lead}."]
if old.get("node_id") and new.get("node_id") and old["node_id"] != new["node_id"]:
    block.append(f"  Tailnet machine: {old['host']} → a new machine, {new['host']}")
if was["email"] != now["email"]:
    block.append(f"  Certificate email: {was['email']} → {now['email']}")
if was["ports"] != now["ports"] and new["browser"] != "domain":
    block.append(f"  Ports opened on this machine: {was['ports']} → {now['ports']}")
if old["port"] != new["port"]:
    block.append(f"  Port on this computer: {old['port']} → {new['port']}")
source = open(switch_go).read()
listed = re.search(r"var addressChanges = \[\]string\{(.*?)\n\}", source, re.S)
if not listed:
    sys.exit(print("switch.go holds no addressChanges list") or 1)
changes = [json.loads(s) for s in re.findall(r'"(?:[^"\\]|\\.)*"', listed.group(1))]
accounts = re.search(r'^const AccountsUnchanged = ("(?:[^"\\]|\\.)*")$', source, re.M)
if not accounts:
    sys.exit(print("switch.go holds no AccountsUnchanged line") or 1)
if was["address"] != now["address"]:
    block.append("The address changes, so:")
    block += [f"  {i}. {c}" for i, c in enumerate(changes, 1)]
    block.append(json.loads(accounts.group(1)))
GO_STRING = r'"(?:[^"\\]|\\.)*"'
unconfirmed = re.search(r"^func showUnconfirmed\(.*?^\}$", open(access_go).read(), re.S | re.M)
again = unconfirmed and re.search(r"^\tconst again = (" + GO_STRING + r")$", unconfirmed.group(0), re.M)
shown = unconfirmed and re.search(r"^\tprintPreview\(out, p, !neverBooted\(\)\)\n\treturn errors\.New\((" + GO_STRING + r") \+ again\)$", unconfirmed.group(0), re.M)
if not (again and shown):
    sys.exit(print("access.go's showUnconfirmed holds no refusal after the preview to expect") or 1)
refusal = "Error: " + json.loads(shown.group(1)) + json.loads(again.group(1))
lines = open(log).read().splitlines()[1:]
if lines != block + [refusal]:
    sys.exit(print("the preview printed\n  " + "\n  ".join(lines) + "\nnot\n  " + "\n  ".join(block + [refusal])) or 1)
PY
}

# The home's answers at / without the session cookie, `$1`, and with the
# fixture person's, `$2` (`standin fetch` JSON), for the person whose
# athanor's route segment is `$3`: without it, 302 to /login; with it, 302
# to that athanor's chat (PrismWeb.ChatLive.chat_path, ?a=<segment>).
cookie_holds() {
  python3 -I - "$@" <<'PY'
import json, sys, urllib.parse
problems = []
def answer(text, what):
    try:
        value = json.loads(text)
    except ValueError:
        value = {}
    if not isinstance(value.get("status"), int):
        problems.append(f"{what}: no answer: {text[:200]!r}")
        return None, None, ""
    body = value.get("body") if isinstance(value.get("body"), str) else ""
    return value["status"], (value.get("headers") or {}).get("Location"), body
unsigned, signed, segment = sys.argv[1:4]
# Without the cookie / sends to the sign-in page. With it, / is that
# person's desktop: answered 200, its Settings link naming their own athanor's
# settings page.
want_unsigned = (302, ["/login"])
link = f'href="/a/{segment}/settings"'
status, location, _body = answer(unsigned, "without the cookie")
if status is not None and (status, location) != want_unsigned:
    problems.append(f"without the cookie / answered {(status, location)}, not {want_unsigned}")
status, location, body = answer(signed, "with the cookie")
if status is not None and (status != 200 or link not in body):
    problems.append(f"with the person's cookie / answered {status} {location}, not 200 with the shell's {link}")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
}

# Whether an anonymous request with the forged identity headers and the
# same request without them were each refused exactly as the home refuses
# an anonymous request of their kind: `$1` the kind, page or mcp, `$2` and
# `$3` the two answers (`standin fetch` JSON, or curl's dump and STATUS=
# line from `from_network`), and `$4`, for mcp, the JSON-RPC request both
# sent. A page request (GET /) is 302 with the one Location /login, where
# the protected mount sends a caller with no session
# (apps/cyfr/lib/cyfr_web/context_guard.ex, on_mount(:protected) and
# mount_refusal/1). An MCP subscriptions/listen is 401 with the Bearer
# challenge and the whole JSON-RPC error the MCP controller's listen/4
# answers a caller with no credential, through Emissary.Web.MCPError.send/4
# (apps/cyfr/lib/emissary/web/controllers/mcp_controller.ex,
# apps/cyfr/lib/emissary/web/mcp_error.ex): version 2.0, the request's own
# id, code -33001 (:auth_required, apps/prima/lib/prima/mcp/message.ex),
# the message listen/4 gives, read from it, and the refusal's class,
# unauthenticated, in data under cyfr/refusalClass (Emissary.MCP's
# refusal_error/2, apps/cyfr/lib/emissary/mcp.ex), and nothing else.
anonymous_refused() {
  python3 -I - "$ROOT/apps/cyfr/lib/emissary/web/controllers/mcp_controller.ex" "$@" <<'PY'
import json, re, sys
controller, kind, plain, forged = sys.argv[1:5]
request = sys.argv[5] if len(sys.argv) > 5 else ""
def answer(text):
    # (status, headers as [(lowercased name, value)], body), or None.
    text = text.replace("\r", "")
    statuses = re.findall(r"^STATUS=(.*)$", text, re.M)
    if not statuses:
        lines = [l for l in text.splitlines() if l.startswith("{")]
        try:
            value = json.loads(lines[-1])
        except (IndexError, ValueError):
            return None
        if not isinstance(value, dict) or not isinstance(value.get("status"), int):
            return None
        headers = [(name.lower(), v) for name, values in (value.get("headers") or {}).items() for v in values]
        return value["status"], headers, value.get("body") or ""
    first, _, dump = text.partition("\n")
    if len(statuses) != 1 or not re.fullmatch(r"\d{3}", statuses[0]) or not first.startswith("IP="):
        return None
    head, _, rest = dump.partition("\n\n")
    lines = head.splitlines()
    # The one response curl read, its status line curl's own status.
    if not lines or not re.fullmatch(r"HTTP/\S+ " + statuses[0] + r"( .*)?", lines[0]):
        return None
    headers = [(l.split(":", 1)[0].strip().lower(), l.split(":", 1)[1].strip()) for l in lines[1:] if ":" in l]
    body = rest[1:] if rest.startswith("\n") else rest
    body = body[: body.rindex("\nSTATUS=")] if "\nSTATUS=" in body else ""
    return int(statuses[0]), headers, body
def values(headers, name):
    return [v for n, v in headers if n == name]
if kind == "page":
    def problem(got):
        status, headers, _ = got
        if (status, values(headers, "location")) != (302, ["/login"]):
            return f"answered {status} with Location {values(headers, 'location')}, not 302 to ['/login']"
elif kind == "mcp":
    listen = re.search(r"^  defp listen\(conn, context, params, request_id\) do\n(.*?)^  end$", open(controller).read(), re.S | re.M)
    message = listen and re.search(r'^    if not context\.authenticated do\n      listen_error\(\n        conn,\n        request_id,\n'
                                   r'        :unauthenticated,\n        ("(?:[^"\\#]|\\.)*")\n      \)$', listen.group(1), re.M)
    if not message:
        sys.exit(print("mcp_controller.ex's listen/4 holds no refusal of a caller with no credential to expect") or 1)
    try:
        sent = json.loads(request)
    except ValueError:
        sent = None
    if not isinstance(sent, dict) or not isinstance(sent.get("id"), (int, str)) or isinstance(sent.get("id"), bool):
        sys.exit(print(f"the MCP request names no id to expect back: {request[:200]!r}") or 1)
    want = {"jsonrpc": "2.0", "id": sent["id"], "error": {"code": -33001, "message": json.loads(message.group(1)),
                                                          "data": {"cyfr/refusalClass": "unauthenticated"}}}
    def problem(got):
        status, headers, body = got
        try:
            envelope = json.loads(body)
        except ValueError:
            envelope = body
        if (status, values(headers, "www-authenticate"), json.dumps(envelope, sort_keys=True)) != (401, ["Bearer"], json.dumps(want, sort_keys=True)):
            return (f"answered {status} with WWW-Authenticate {values(headers, 'www-authenticate')} and {envelope!r}, "
                    f"not 401 with ['Bearer'] and {json.dumps(want)}")
else:
    sys.exit(print(f"no anonymous request of a kind {kind!r}: page or mcp") or 1)
problems = []
for what, text in (("the plain", plain), ("the forged", forged)):
    got = answer(text)
    why = f"got no answer: {text[:200]!r}" if got is None else problem(got)
    if why:
        problems.append(f"{what} anonymous {kind} request {why}")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
}

# The capability set and security options of a running proxy: `$1` the
# service, `$2` its container's `docker inspect` HostConfig (JSON), `$3`
# its process's /proc/1/status, `$4` the stack's container seccomp profile
# (a file). caddy drops every capability and adds back NET_BIND_SERVICE
# alone, which its binary's file capability needs, and tailscale keeps
# none, each with no-new-privileges and the container profile, which
# Docker reports inline, and nothing else; the effective set is exactly
# that.
capabilities_hold() {
  python3 -I - "$@" <<'PY'
import json, re, sys
service, host_config, proc_status, profile_path = sys.argv[1:5]
with open(profile_path) as f:
    profile = json.load(f)
CAPS = {"NET_BIND_SERVICE": 10}
WANT = {"caddy": (["ALL"], ["NET_BIND_SERVICE"]), "tailscale": (["ALL"], [])}
if service not in WANT:
    sys.exit(print(f"no capability set is expected of {service}") or 1)
drop, add = WANT[service]
try:
    config = json.loads(host_config)
except ValueError:
    sys.exit(print(f"{service}'s HostConfig could not be read") or 1)
norm = lambda caps: sorted(re.sub(r"^CAP_", "", c.upper()) for c in caps or [])
problems = []
if norm(config.get("CapDrop")) != drop:
    problems.append(f"{service} drops {norm(config.get('CapDrop'))}, not {drop}")
if norm(config.get("CapAdd")) != add:
    problems.append(f"{service} adds {norm(config.get('CapAdd'))}, not {add}")
options = config.get("SecurityOpt") or []
seccomp = [o.removeprefix("seccomp=") for o in options if o.startswith("seccomp=")]
others = sorted(o for o in options if not o.startswith("seccomp="))
if others != ["no-new-privileges:true"]:
    problems.append(f"{service}'s security options beside its seccomp profile are {others}, not [no-new-privileges:true]")
try:
    under = [json.loads(s) for s in seccomp]
except ValueError:
    under = None
if under != [profile]:
    under_what = "another seccomp profile" if seccomp else "Docker's default seccomp profile"
    problems.append(f"{service} runs under {under_what}, not {profile_path}")
eff = re.search(r"^CapEff:\s*([0-9a-f]+)$", proc_status, re.M)
want_eff = sum(1 << CAPS[c] for c in add)
if not eff:
    problems.append(f"{service}'s process status names no CapEff")
elif int(eff.group(1), 16) != want_eff:
    problems.append(f"{service}'s effective capabilities are {eff.group(1)}, not {want_eff:016x}")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
}

# Every published binding, normalized by shipped_ports as
# `service host_ip:published:target/protocol`, is exactly the mode's expected
# list. Compare lists rather than sets so a duplicate binding fails too.
published_ports_hold() {
  python3 -I - "$@" <<'PY'
import sys
actual, expected = (sorted(text.splitlines()) for text in sys.argv[1:3])
if actual != expected:
    sys.exit(print(f"the published ports are {actual!r}, not {expected!r}") or 1)
PY
}

# The devices of a person's computer of their own, end to end: `$1` and
# `$2` this machine's /dev/kvm and /dev/net/tun as `stat -L -c '%F %t %T %g
# %a'` reads them (empty where it has none), `$3` and `$4` the
# CYFR_LOCUS_KVM and CYFR_LOCUS_TUN the first run wrote, and `$5` the locus
# service's log. The machine has both as a VM needs them where KVM's is the
# misc character device 10:232, read and written by its group, which is
# not root's, and tun's 10:200, read and written by everyone, read here
# apart from cyfr's own reader; `.env` names both where it has both and
# neither where it lacks either; and every start line of the keeper says
# what that gives: a computer of each person's own where both are named,
# and its own space for want of /dev/kvm where neither is.
keeper_wall_holds() {
  python3 -I - "$@" <<'PY'
import sys
kvm, tun, env_kvm, env_tun, log = sys.argv[1:6]
def device(stat, minor, by_group):
    fields = stat.split()
    if len(fields) != 7 or " ".join(fields[:3]) != "character special file":
        return False
    major, minor_of, gid, mode = int(fields[3], 16), int(fields[4], 16), int(fields[5]), int(fields[6], 8)
    if (major, minor_of) != (10, minor):
        return False
    return gid != 0 and mode & 0o060 == 0o060 if by_group else mode & 0o006 == 0o006
has = device(kvm, 232, True) and device(tun, 200, False)
want_env = ("/dev/kvm", "/dev/net/tun") if has else ("", "")
problems = []
if (env_kvm, env_tun) != want_env:
    problems.append(f"the first run wrote CYFR_LOCUS_KVM={env_kvm!r} and CYFR_LOCUS_TUN={env_tun!r} on a machine whose devices read {kvm!r} and {tun!r}, not {want_env!r}")
said = [line[line.index("each person's work runs in"):] for line in log.splitlines() if "each person's work runs in" in line]
want_line = ("each person's work runs in a separate small computer on this machine: a VM of their own, booted at their first session" if has
             else "each person's work runs in its own space on this machine: the container was given no /dev/kvm")
if not said:
    problems.append("the keeper said no start line")
problems += [f"the keeper said {line!r}, not {want_line!r}" for line in said if line != want_line]
if problems:
    sys.exit(print("; ".join(problems)) or 1)
PY
}

# The proxy listener's publication, both ways: `$1` the head's kind
# (CYFR_BROWSER), `$2` where the head publishes the proxy listener
# (CYFR_PROXY_PUBLISH, `address:port`; empty for any kind
# but proxy), `$3` the cyfr container's published bindings (`docker
# inspect` .NetworkSettings.Ports as JSON), `$4` CYFR_PORT, `$5` the proxy
# listener's container port, `$6` what a request to the publication
# answered (`{"status": <code>}`), or, for any other kind, a connection to
# `$8` (`{"refused": true}` when nothing accepted it), `$7` the host port
# the loopback listener is published at (`$4` unless an overlay lets Docker
# pick it), `$8` where a proxy head would publish (`$2` with proxy). With
# proxy, cyfr publishes exactly its loopback listener at 127.0.0.1:`$7` and
# its proxy listener at `$2`, and the publication answers HTTP; with every
# other kind it publishes the loopback listener alone, and nothing answers
# where the proxy listener would be published.
proxy_publication_holds() {
  python3 -I - "$@" <<'PY'
import json, sys
browser, publish, ports_text, port, pport, answer_text = sys.argv[1:7]
host_port = sys.argv[7] if len(sys.argv) > 7 and sys.argv[7] else port
where = sys.argv[8] if len(sys.argv) > 8 and sys.argv[8] else (publish or f"127.0.0.1:{pport}")
problems = []
if browser not in ("none", "tailnet", "domain", "proxy"):
    sys.exit(print(f"{browser!r} is no browser address kind") or 1)
if (browser == "proxy") != (publish != ""):
    sys.exit(print(f"a {browser} head names the publication {publish!r}") or 1)
try:
    ports = json.loads(ports_text)
    bound = {k: v for k, v in ports.items() if v}
except (ValueError, AttributeError):
    sys.exit(print(f"cyfr's published bindings could not be read: {ports_text[:200]!r}") or 1)
expected = {f"{port}/tcp": [{"HostIp": "127.0.0.1", "HostPort": host_port}]}
if browser == "proxy":
    host, _, published = publish.rpartition(":")
    expected[f"{pport}/tcp"] = [{"HostIp": host, "HostPort": published}]
if bound != expected:
    problems.append(f"cyfr publishes {json.dumps(bound, sort_keys=True)}, not {json.dumps(expected, sort_keys=True)}")
try:
    answer = json.loads(answer_text)
except ValueError:
    answer = None
if browser == "proxy":
    if not (isinstance(answer, dict) and set(answer) == {"status"} and isinstance(answer["status"], int) and 100 <= answer["status"] < 600):
        problems.append(f"the proxy listener's publication {publish} answered {answer_text[:200]!r}, not an HTTP status")
elif answer != {"refused": True}:
    problems.append(f"with {browser}, {where} answered {answer_text[:200]!r}: something is published where only proxy publishes the proxy listener")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
}

# V2 whole-object head predicate: `$1` expected head JSON (browser, host,
# port, public_url, acme_email, node_id, publish, profiles), `$2` .env, `$3`
# data/home/home.json content, `$4` running services (sorted, space-separated),
# `$5` tailnet state Self.ID (empty when not tailnet, `-` for deliberate
# mismatch), `$6` tailnet state Self.DNSName (with trailing dot).
head_holds_v2() {
  python3 -I - "$ROOT/tests/fixtures/access.json" "$@" <<'PY'
import json, sys
vectors, want, env_path, home_json, running, state_id = sys.argv[1:7]
state_name = sys.argv[7] if len(sys.argv) > 7 else ""
FIELDS = {"browser": "CYFR_BROWSER", "host": "CYFR_HOST", "port": "CYFR_PORT", "public_url": "CYFR_PUBLIC_URL",
          "acme_email": "CADDY_ACME_EMAIL", "node_id": "CYFR_TAILNET_NODE_ID", "publish": "CYFR_PROXY_PUBLISH"}
PROXIES = {"domain": "caddy", "tailnet": "tailscale", "link": "link"}
BASE_SERVICES = ["cyfrd", "locus", "locus-guard", "teller"]
problems = []
derived = set()
for v in json.load(open(vectors))["derive"]:
    if v.get("target", {}).get("hops") or v.get("target", {}).get("cidrs"):
        continue
    derived |= set(v.get("assignments", {})) | set(v.get("removals", []))
if derived != set(FIELDS.values()) | {"CYFR_LINK"}:
    sys.exit(print(f"the access vectors derive {sorted(derived)}, which the proof's head fields do not map") or 1)
head = json.loads(want)
unknown = set(head) - set(FIELDS) - {"profiles"}
if unknown:
    sys.exit(print(f"the expected head has fields no access setting holds: {sorted(unknown)}") or 1)
expected = {key: str(head[field]) for field, key in FIELDS.items() if head.get(field) not in (None, "")}
if "link" in (head.get("profiles") or []):
    expected["CYFR_LINK"] = "on"
def dotenv(path):
    values = {}
    for line in open(path).read().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        name, _, value = line.partition("=")
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        values[name.strip()] = value
    return values
held = {k: v for k, v in dotenv(env_path).items() if k in set(FIELDS.values()) | {"CYFR_LINK"} and v not in ("", "off" if k == "CYFR_LINK" else "")}
if held != expected:
    problems.append(f".env holds the access settings {json.dumps(held, sort_keys=True)}, not the head's {json.dumps(expected, sort_keys=True)}")
try:
    desc = json.loads(home_json)
except ValueError:
    desc = None
if not isinstance(desc, dict) or not isinstance(desc.get("listeners"), dict):
    problems.append(f"home.json could not be read: {home_json[:200]!r}")
else:
    listeners = desc["listeners"]
    proxy_l = listeners.get("proxy") or {}
    want_port = str(head["port"])
    if not str(proxy_l.get("bind", "")).endswith(f":{want_port}"):
        problems.append(f"home.json proxy listener binds {proxy_l.get('bind')!r}, not port {want_port}")
    want_proxy_hosts = ["localhost", "127.0.0.1"] + ([head["host"]] if head["browser"] == "proxy" else [])
    if proxy_l.get("hosts") != want_proxy_hosts:
        problems.append(f"home.json proxy listener hosts are {proxy_l.get('hosts')!r}, not {want_proxy_hosts!r}")
    home_l = listeners.get("home")
    if head["browser"] in ("domain", "tailnet"):
        want_home = {"socket": "/run/cyfr-edge/http.sock", "hosts": [head["host"]]}
        if home_l != want_home:
            problems.append(f"home.json home listener is {home_l!r}, not {want_home!r}")
    elif home_l is not None:
        problems.append(f"home.json has home listener {home_l!r} in {head['browser']}")
    want_tunnel = "link" in (head.get("profiles") or [])
    if bool(listeners.get("tunnel")) != want_tunnel:
        problems.append(f"home.json tunnel listener presence is {bool(listeners.get('tunnel'))}, not {want_tunnel}")
profiles = head.get("profiles")
if not isinstance(profiles, list) or any(p not in PROXIES for p in profiles):
    problems.append(f"the head's profiles {profiles!r} are not the proxies' the proof knows ({sorted(PROXIES)})")
else:
    services = " ".join(sorted(BASE_SERVICES + [PROXIES[p] for p in profiles]))
    if running != services:
        problems.append(f"the project runs '{running}', not '{services}'")
if head.get("browser") == "tailnet" and state_id != "-":
    if state_id != head.get("node_id"):
        problems.append(f"the tailnet state holds the node {state_id or 'none'!r}, not the head's {head.get('node_id')!r}")
    if len(state_name) < 2 or not state_name.endswith("."):
        problems.append(f"the tailnet state's machine name {state_name!r} is no DNSName (a name with its trailing dot)")
    else:
        name = state_name[:-1]
        if (head.get("host"), head.get("public_url")) != (name, f"https://{name}"):
            problems.append(f"the head's host and public URL are {head.get('host')!r} and {head.get('public_url')!r}, not the tailnet state's {name!r} and 'https://{name}'")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
}

# V2 Serve configuration: forwards `<name>:443` over HTTPS to
# `unix:/run/cyfr-edge/http.sock` and nothing else.
serve_config_holds_v2() {
  python3 -I - "$@" <<'PY'
import json, sys
text, name = sys.argv[1:3]
want = {"TCP": {"443": {"HTTPS": True}}, "Web": {f"{name}:443": {"Handlers": {"/": {"Proxy": "unix:/run/cyfr-edge/http.sock"}}}}}
try:
    got = json.loads(text)
except ValueError:
    sys.exit(print(f"Serve's configuration is not JSON: {text[:200]!r}") or 1)
if got != want:
    sys.exit(print(f"Serve's configuration is {json.dumps(got, sort_keys=True)}, not {json.dumps(want, sort_keys=True)}") or 1)
PY
}

# V2 proxy publication check: cyfrd publishes `<port>/tcp` on 127.0.0.1:<port>
# alone in none/tailnet/domain, and on both 127.0.0.1:<port> and `<publish>` in
# proxy mode. `$1` browser, `$2` publish (empty unless proxy), `$3` cyfrd
# `.NetworkSettings.Ports` JSON, `$4` CYFR_PORT, `$5` probe answer JSON, `$6`
# probe address.
v2_proxy_publication_holds() {
  python3 -I - "$@" <<'PY'
import json, sys
browser, publish, ports_text, port, answer_text = sys.argv[1:6]
where = sys.argv[6] if len(sys.argv) > 6 and sys.argv[6] else (publish or f"127.0.0.1:{port}")
problems = []
if browser not in ("none", "tailnet", "domain", "proxy"):
    sys.exit(print(f"{browser!r} is no browser address kind") or 1)
if (browser == "proxy") != (publish != ""):
    sys.exit(print(f"a {browser} head names the publication {publish!r}") or 1)
try:
    ports = json.loads(ports_text)
    bound = {k: v for k, v in ports.items() if v}
except (ValueError, AttributeError):
    sys.exit(print(f"cyfrd's published bindings could not be read: {ports_text[:200]!r}") or 1)
want_list = [{"HostIp": "127.0.0.1", "HostPort": port}]
if browser == "proxy":
    host, _, published = publish.rpartition(":")
    want_list.append({"HostIp": host, "HostPort": published})
key = f"{port}/tcp"
key_fn = lambda b: (b.get("HostIp", ""), b.get("HostPort", ""))
if set(bound) != {key} or sorted(bound.get(key) or [], key=key_fn) != sorted(want_list, key=key_fn):
    problems.append(f"cyfrd publishes {json.dumps(bound, sort_keys=True)}, not {json.dumps({key: want_list}, sort_keys=True)}")
try:
    answer = json.loads(answer_text)
except ValueError:
    answer = None
if browser == "proxy":
    if not (isinstance(answer, dict) and set(answer) == {"status"} and isinstance(answer["status"], int) and 100 <= answer["status"] < 600):
        problems.append(f"the proxy listener's publication {publish} answered {answer_text[:200]!r}, not an HTTP status")
elif answer != {"refused": True}:
    problems.append(f"with {browser}, {where} answered {answer_text[:200]!r}: something is published where only proxy publishes")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
}

# V2 cookie check on POST /api/v2/call/athanor.get (`standin fetch` JSON):
# `$1` unsigned answer (401 unauthenticated JSON refusal), `$2` signed answer
# (200 with the person's athanor id `$3`).
v2_cookie_holds() {
  python3 -I - "$@" <<'PY'
import json, sys
unsigned_text, signed_text, athanor_id = sys.argv[1:4]
problems = []
def parse(text, what):
    try:
        v = json.loads(text)
    except ValueError:
        problems.append(f"{what}: not JSON: {text[:200]!r}")
        return None, None
    if not isinstance(v.get("status"), int):
        problems.append(f"{what}: no status: {text[:200]!r}")
        return None, None
    try:
        body = json.loads(v.get("body") or "")
    except ValueError:
        body = v.get("body")
    return v["status"], body
st, body = parse(unsigned_text, "without the cookie")
if st is not None:
    if st != 401 or not isinstance(body, dict) or body.get("class") != "unauthenticated":
        problems.append(f"without the cookie athanor.get answered {st} {body!r}, not 401 unauthenticated")
st, body = parse(signed_text, "with the cookie")
if st is not None:
    got_ath = body.get("athanor", {}).get("athanor") if isinstance(body, dict) else None
    if st != 200 or got_ath != athanor_id:
        problems.append(f"with the cookie athanor.get answered {st} {body!r}, not 200 for {athanor_id}")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
}

# V2 anonymous refusal check: plain (`$1`) and forged (`$2`) answers to
# POST /api/v2/call/athanor.get (`standin fetch` JSON) are both 401 with an
# unauthenticated GateRejection envelope (class, reason, message, stage; no card).
v2_anonymous_refused() {
  python3 -I - "$@" <<'PY'
import json, sys
plain, forged = sys.argv[1:3]
problems = []
for what, text in (("the plain", plain), ("the forged", forged)):
    lines = [l for l in text.splitlines() if l.startswith("{")]
    try:
        v = json.loads(lines[-1])
    except (IndexError, ValueError):
        problems.append(f"{what} anonymous call got no JSON answer: {text[:200]!r}")
        continue
    st = v.get("status")
    try:
        body = json.loads(v.get("body") or "")
    except ValueError:
        body = None
    if st != 401 or not isinstance(body, dict) or set(body) != {"class", "reason", "message", "stage"} or body.get("class") != "unauthenticated":
        problems.append(f"{what} anonymous call answered {st} {body!r}, not 401 unauthenticated GateRejection")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
}
