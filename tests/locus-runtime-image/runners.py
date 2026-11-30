#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The Locus image ends its runners as the contract says, run as
docker-compose.yml's locus-runtime service against a scripted control plane.

The service runs with its count of runners (`LOCUS_RUNTIME_RUNNERS`) at
the ceiling, the image's whole range of pooled uids.

Each case is observed three ways, and each is asserted on its own: what
the service detected and when (its status counts, its reports, the
runner's own host calls), what the control plane recorded as settled (the
attempt's close, or its absence), and what the operating system shows
inside the container (the runner's process gone, its uid free, its home
scrubbed, the container's CPU flat).

- A spinning WASM guest assigned with a short deadline is stopped at the
  bound: the runner closes its attempt, the service retires the runner,
  its process gone within the watch's and the release's grace, and CPU
  stays flat afterwards.
- A sibling subtree in another runner completes while the first is
  killed, and its runner survives.
- A runner has the processors the keeper gives each
  (`LOCUS_RUNTIME_RUNNER_PROCESSORS`): at the default of one and with the
  service recreated at two, a formula's two spinning children run in one
  runner whose group's cpu.max and runtime workers are that many, and its
  group's processor time over a window of their run, as a share of one
  processor over the window's own wall time, is at most one processor's at
  one and more than 1.5 at two, which children that never run at once
  cannot reach; a red prints this machine's load and processors.
- Killing the runtime role ends every runner with it (cyfr-locus retires
  every spawn when its role's process dies), the keeper starts the runtime
  role again alone in the same container, and the new boot inherits
  nothing.
- With the control plane cut, a running attempt keeps running to its
  deadline and settles there: the runner stops, is retired, and the
  service tried to report it; nothing of it reaches the control plane
  when it returns.
- A child CYFR admits late, after its parent's runner was killed, never
  runs: nothing under its keys reaches the control plane and the service
  never ran it.
- An abandoned stream (the control plane stops answering `push_deltas`)
  posts each emit once and never again, since CYFR may have pushed it,
  and the runner answers each uncertain; the runner is tainted and ended
  after the attempt closes.
- A tainted runner is counted, never reassigned, and its process is gone
  before the next assignment for its athanor takes a fresh one.
- Taking a fresh runner from the pool is quick: its queue age, from the
  start request to the runner's attach, has a p95 of at most one second.
- Every runner runs in a memory group of its own at a runner's bound, half
  of the pool's work (the service recreated with a work sized for the
  case), and a formula whose children, each within the memory the engine
  lets it have, hold more than the bound together in its runner ends with
  that runner there, the sibling, the runtime role and the container
  untouched; without the `writable-cgroups=true` security option no runner
  starts at all (memory.py, whose cases these are). The runtime's report
  on the pool wire holds its runners alone, under its own pool key alone
  (memory.py's `pool`).
- A runner has no route: from inside its network namespace a connect to
  the host gateway fails as unreachable, while from the container's own
  namespace the same dial finds a route. Every host call and every fetch
  of a runner leaves through its relay (fd 4, the keeper's stream 5), and
  the service verifies, posts and connects for it.
- A guest's outbound request connects only where the control plane pinned
  it (`egress_pin`): the shipped `local.http` catalyst, under an authority
  whose egress edge admits the `.test` hosts below, fetches a URL whose
  host resolves nowhere, pinned to the host gateway, and reaches the
  harness's own listener, the only address there is, through the relay:
  the service took the rate for it (`take_rate`, which the runner never
  calls itself) and opened the one connection; a pin refused as `denied`,
  `metadata` or `resolution` reaches the guest as the engine's refusal
  and opens no connection. A stream and a redirect's next hop across
  origin are not driven here, since no shipped guest makes either to a
  URL a test chooses: the runner's own tests cover them
  (`apps/locus/runner/tests/requests.rs`).
- A guest's request naming a connection is made by the control plane,
  never by the runner or the service: the hostile `attached_header_probe`
  sends its input as its one request, naming the connection `api_key`;
  the service posts it as the `attached_fetch` host call, asking for no
  pin and taking no rate, and relays the plane's sealed frames unopened;
  the harness's listener receives the request with the value attached by
  the plane's rule, and the guest reads the listener's answer. The same
  request adding an `Authorization` header is refused by its shape in the
  runner and never posted. `vault_probe`, under the same authority, whose
  bound vault the plane attaches and projects `PROBE_KEY` with nothing
  handed over, reads `PROBE_KEY` refused, and the plane is told
  `disclosure_refused`. Nothing the plane recorded carries the value.
- The shipped model catalysts name their connection as shipped
  (`shipped_model_attached_request`): each of the five, at the version
  whose `api_key` need CYFR attaches, run as its seed artifact under its
  manifest's egress, lists its models and asks for a chat. Every request
  reaches the plane as one `attached_fetch` naming the connection
  `api_key`, at its provider's URL, with the purpose its reading takes
  (`fetch`, or `stream` for the chat) and no credential header; the plane
  attaches the value by the manifest's own rule and answers sealed frames,
  and the catalyst reads them into its contract's answer: the listing, or
  the provider's refusal. A shipped catalyst names its provider's HTTPS
  origin, whose port no unprivileged listener can take, so the plane
  makes these requests to the harness's provider stand-in over plain
  HTTP, the URL's host kept for `Host`; the request the service posted is
  recorded as it came. The shipped artifact runs against the scripted
  host here; CYFR's own attachment of a shipped artifact's request to a
  provider is not composed in this suite or any other.
- An answer body larger than one credit window of the relay
  (`Prima.RunnerRelay.initial_credit/0`) completes: the catalyst's `links`
  of a page past the window, under an authority whose limits admit it,
  finds the link at its very end. A fetch naming a pin the control plane
  never granted is refused by the service's end of the relay; no process
  but the runner's own holds a runner's relay, so no shipped guest can
  send one, and the Go runtime's `TestAPinServesOneFetch` covers it.
- What the runtime service holds of its runners' answers and fetches is
  held within its count (`service_bound`): a formula's six children, in its
  runner, ask for their artifacts, which the plane holds until all six have
  asked, then answers at once with a refusal of some 4.9 MB each, while a
  sibling runner reads a page past one credit window: together several
  times the count. The service's memory group, read from inside the
  container as fast as a shell reads a file, holds at most
  `service_allowance/0` more after the release than at its most before it,
  computed from the role table as stack.py reads it (`Prima.LocusRoles`)
  and printed beside what it held whether it holds
  or not;
  no out-of-memory event is counted in the group or the container, and
  the runtime role and container are untouched; each refusal reaches its
  runner, which asks once more and is answered; every child, the formula
  and the page's reader complete, the page read to its very end.

Usage: tests/locus-runtime-image/runners.py IMAGE
"""

import http.server
import json
import os
import re
import secrets
import shutil
import sys
import threading
import time
import urllib.parse

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import memory  # noqa: E402
import worker_auth as auth  # noqa: E402
from control_plane import DROP, RESERVED_HEADERS, ZERO_AUTHORITY, ControlPlane, Raw  # noqa: E402
from stack import (  # noqa: E402
    KEEPER_CAPS, POOL_FIRST, POOL_LAST, ROLE, ROOT, SERVICE, SERVICE_UID, SERVICE_USER, Stack, StatusSampler, expect, run,
    runtime_role, wait_until,
)
from imagesuite import FLOOR_RUNNERS, kill_role, read_output, required, run_name  # noqa: E402

FIXTURES = {
    "spin": os.path.join(ROOT, "tests", "wasm", "spin.wasm"),
    "echo": os.path.join(ROOT, "tests", "wasm", "echo.wasm"),
    "stub": os.path.join(ROOT, "apps", "cyfr", "test", "support", "test_wasm", "step_stub", "step_stub.wasm"),
    "probe": os.path.join(ROOT, "apps", "cyfr", "test", "integration", "runtime", "support", "test_wasm", "nested_probe", "nested_probe.wasm"),
    "web": os.path.join(ROOT, "seed", "components", "catalysts", "local", "http", "1.1.5", "catalyst.wasm"),
    "attached": os.path.join(ROOT, "tests", "wasm", "hostile", "attached_header_probe.wasm"),
    "vault": os.path.join(ROOT, "tests", "wasm", "hostile", "vault_probe.wasm"),
}
REFS = {
    "spin": "reagent:local.spin:0.1.0",
    "echo": "reagent:local.echo:0.1.0",
    "stub": "catalyst:local.step-stub:0.1.0",
    "probe": "formula:local.nested-probe:0.1.0",
    "web": "catalyst:local.http:1.1.5",
    "attached": "catalyst:local.attached-header-probe:0.1.0",
    "vault": "catalyst:local.vault-probe:0.1.0",
}
# The hosts the egress case's guest asks for. `.test` names resolve
# nowhere, so a connection to one reaches only the address pinned for it.
EGRESS_HOSTS = {"fetch": "origin.test", "denied": "private.test", "metadata": "metadata.test", "resolution": "nothing.test"}
# The authority of the egress case: the zero authority with an egress edge
# admitting exactly those hosts over plain HTTP GET, so the engine's own
# edge checks pass and every decision left is the pin's.
EGRESS_AUTHORITY = {
    **ZERO_AUTHORITY,
    "resources": {"egress": {"domains": sorted(EGRESS_HOSTS.values()), "methods": ["GET"], "schemes": ["http"]}},
}
# One credit window of the runner's relay (Prima.RunnerRelay.initial_credit/0):
# the service sends no more of a fetch's answer than the runner granted.
WINDOW_BYTES = 5 * 1024 * 1024
# The authority of the window case: the egress edge above, bound at the
# catalyst's node, whose limits admit an answer of three windows.
WINDOW_NODE = "catalyst:local.http"
WINDOW_AUTHORITY = {
    **EGRESS_AUTHORITY,
    "cursor": {"bound": WINDOW_NODE},
    "chain": [WINDOW_NODE],
    "policy": {"canonical": "jcs-1", "nodes": {WINDOW_NODE: {"edges": {}, "limits": {
        "timeout": "30s", "max_memory_bytes": 134_217_728, "max_request_size": 1_048_576,
        "max_response_size": 3 * WINDOW_BYTES, "rate_limit": {"requests": 100, "window": "1m"},
        "max_concurrent_tasks": 1}}}},
}
# The attached case: the connection `api_key`, which the plane attaches as
# a bearer token to requests for the egress case's fetch host, and the
# authority of both its guests: that host's egress, and a vault bound to an
# entry the plane attaches and never hands over, projecting `PROBE_KEY`.
ATTACHED_HOST = EGRESS_HOSTS["fetch"]
ATTACHED_RULE = {"in": "header", "name": "Authorization", "template": "Bearer {value}"}
ATTACHED_AUTHORITY = {
    **ZERO_AUTHORITY,
    "resources": {
        "egress": {"domains": [ATTACHED_HOST], "methods": ["GET"], "schemes": ["http"]},
        "vault": {
            "entry_id": "ent_worker_image_attached",
            "binding_digest": "sha256:" + "0" * 64,
            "scope": "athanor",
            "binding_key": "catalyst:local.attached-header-probe|@ingress|default",
            "destination": {"hosts": [ATTACHED_HOST], "scheme": "http"},
            "attach": ATTACHED_RULE,
            "projection": {"fields": {"PROBE_KEY": "PROBE_KEY"}, "scopes": []},
        },
    },
}
# The shipped model catalysts at the version whose `api_key` need CYFR
# attaches, each run as its seed artifact: the seed refs this suite names.
SHIPPED_MODELS = {name: "1.4.4" for name in ("claude", "gemini", "grok", "openai", "openrouter")}
SHIPPED = {name: os.path.join(ROOT, "seed", "components", "catalysts", "local", name, version)
           for name, version in SHIPPED_MODELS.items()}
SHIPPED_MANIFESTS = {}
# The model a shipped catalyst's chat names, and the paths its `models` and
# its `chat` ask its provider for.
SHIPPED_MODEL = "scripted-model"
SHIPPED_PATHS = {
    "claude": ("/v1/models?limit=1000", "/v1/messages"),
    "gemini": ("/v1beta/models?pageSize=1000", f"/v1beta/models/{SHIPPED_MODEL}:streamGenerateContent?alt=sse"),
    "grok": ("/v1/models", "/v1/responses"),
    "openai": ("/v1/models", "/v1/responses"),
    "openrouter": ("/api/v1/models", "/api/v1/chat/completions"),
}
STUB_KEY = {"STUB_API_KEY": "sk-locus-runtime-image-test"}
# The step stub's events in the order its chat emits them: four text deltas, its usage and its stop.
STUB_EVENTS = ["text.delta"] * 4 + ["usage", "stop"]
# A runner's first attach, bounded for a loaded host.
BOOT_S = 60
# The runtime role's own memory (Prima.LocusRoles), as the Go service reads
# it: the count of what it holds of its runners' answers, and its fetch's
# reads.
MEMORY = ROLE["memory"]
SERVICE_BOUND = MEMORY["answering"]
# The Go service sets no GOGC and no memory limit, so its heap may grow to
# twice what is live before a collection (Go's default, GOGC=100).
GO_HEAP_GROWTH = 2
# The service-bound case's measured slack, 6 MiB: with the count working its
# growth read 25.1 to 48.4 MB on GitHub's runners (34 readings of main's and
# pull requests' last runs, the highest on main's push run 46434590422) and
# 25.6 to 38.4 MB in 30 rounds here, and with the count admitting everything
# 65.5 to 83.3 MB in 12 rounds here (2026-12-01; the readings are kept in
# /var/tmp/cyfr/native/service-bound). The line stands 8.9 MB above the
# first's highest and 8.2 MB below the second's lowest.
SERVICE_SLACK = 6 * 1024 * 1024
# The service-bound case's burst: the children of one formula, in its
# runner, each answered at once for its artifact with REFUSAL_BYTES, most
# of the largest a host call's answer may be (Prima.HostAPI.max_answer_bytes/0).
BURST_CHILDREN = 6
REFUSAL_BYTES = 4_900_000
# cyfr-locus gives every spawn a second when its client dies (lostGrace).
LOST_GRACE_S = 1.0
# The step runs with the count of runners (LOCUS_RUNTIME_RUNNERS) at its
# ceiling, the image's whole range.
RUNNERS = POOL_LAST - POOL_FIRST + 1

WASM = {}


def service_allowance():
    """What the service-bound case may raise the service's group by, over its most before the release.

    What a working count lets the service hold at once is its bound, which the children's answers and the page's
    read ahead are each asked of, and beside it the page's one fetch read and its head. Its heap may grow to
    GO_HEAP_GROWTH times that before a collection, and once the answers are given back a count's worth of freed heap
    stays resident until Go's scavenger returns it; SERVICE_SLACK, measured, stands above that. The runners' own
    frames, their calls and credit, and their relays' queues are small beside it, and the same at any count of runners.

    The red side rests on Go's default collector: with the count admitting everything about 36 MB is live, below the
    line, and the case fails because the heap may double it, so a memory limit or a lower GOGC set in the service
    needs this case measured again. The count admitting everything has been measured on this host alone, not on
    GitHub's runners.
    """
    held = SERVICE_BOUND + MEMORY["fetch_read_bytes"] + MEMORY["fetch_head_bytes"]
    return GO_HEAP_GROWTH * held + SERVICE_BOUND + SERVICE_SLACK


def prerequisites(image):
    for tool in ("docker",):
        if shutil.which(tool) is None:
            sys.exit(f"FAIL: prerequisite missing: {tool} is not on PATH")
    if run("docker", "compose", "version", check=False).returncode != 0:
        sys.exit("FAIL: prerequisite missing: docker compose does not answer")
    if run("docker", "image", "inspect", image, check=False).returncode != 0:
        sys.exit(f"FAIL: prerequisite missing: the image {image} is not built")
    for name, path in FIXTURES.items():
        if not os.path.isfile(path):
            sys.exit(f"FAIL: prerequisite missing: the {name} guest {path}")
        with open(path, "rb") as f:
            WASM[name] = f.read()
    for name, directory in SHIPPED.items():
        for file in ("catalyst.wasm", "cyfr-manifest.json"):
            if not os.path.isfile(os.path.join(directory, file)):
                sys.exit(f"FAIL: prerequisite missing: the shipped {name} {os.path.join(directory, file)}")
        with open(os.path.join(directory, "catalyst.wasm"), "rb") as f:
            WASM["shipped:" + name] = f.read()
        with open(os.path.join(directory, "cyfr-manifest.json")) as f:
            SHIPPED_MANIFESTS[name] = json.load(f)
    memory.prerequisites()
    fixtures = os.path.join(ROOT, "tests", "fixtures")
    for name in ("worker_auth.json", "host_api.json", "worker_api.json"):
        if not os.path.isfile(os.path.join(fixtures, name)):
            sys.exit(f"FAIL: prerequisite missing: {os.path.join(fixtures, name)}")
    auth.check_vectors(os.path.join(fixtures, "worker_auth.json"))
    print("ok: the control plane reproduces every vector of tests/fixtures/worker_auth.json, host_api.json "
          "(its egress_pin_cases and egress_policy_cases) and worker_api.json", flush=True)


def variant(component, n):
    """`component` with a custom section naming `n` appended: bytes of a digest of their own that run as `component` does.

    A runner fetches and compiles a digest once however many of its
    children run it, so children that must each ask for their artifact
    run variants."""
    def leb(value):
        out = bytearray()
        while True:
            byte, value = value & 0x7F, value >> 7
            out.append(byte | (0x80 if value else 0))
            if not value:
                return bytes(out)
    name = b"cyfr-variant"
    payload = leb(len(name)) + name + str(n).encode()
    return component + b"\x00" + leb(len(payload)) + payload


def ms(seconds):
    return round(seconds * 1000, 1)


def percentile(values, p):
    ordered = sorted(values)
    index = max(int(-(-p * len(ordered) // 100)) - 1, 0)
    return ordered[index]


# ---------------------------------------------------------------------------
# Runner observations
# ---------------------------------------------------------------------------


def attached_runner(stack, plane, attempt, timeout=BOOT_S):
    """The runner that attached the attempt: its id, OS pid, uid and home, once its process is found."""
    attach = plane.wait_seen("attach", attempt["execution_id"], timeout)[0]
    process = wait_until(lambda: stack.runner_process(attach["runner"]), 10, f"the process of runner {attach['runner']}")
    return {**process, "attach": attach}


def uid_gone(stack, uid):
    return stack.uid_processes(uid) == []


def wait_gone(stack, runner, timeout, what):
    """When nothing of the runner was left any more (`Stack.runner_left`), as wall-clock seconds."""
    return wait_until(lambda: stack.runner_left(runner) == [] and time.time(), timeout, what)


def home_scrubbed(stack, runner):
    return os.path.basename(runner["home"]) not in stack.homes()


def os_cleanup(stack, runner, label):
    """The OS facts of a retired runner: no process of it is left, its own
    by pid nor anything it started (`Stack.runner_left`), and its home is
    scrubbed."""
    left = stack.runner_left(runner)
    expect(left == [], f"{label}: no process of uid {runner['uid']}'s runner, in {runner['home']}, remains", stack.processes())
    homes = sorted({h for p in stack.uid_processes(runner["uid"]) for h in re.findall(r"-home (\S+)", p["cmd"])})
    if homes:
        print(f"note: uid {runner['uid']} has since been handed to a fresh runner, in {homes}", flush=True)
    expect(home_scrubbed(stack, runner), f"{label}: its home {runner['home']} is scrubbed", stack.homes())


def exit_reports(plane, attempt, timeout):
    """The exit reports naming the attempt, once the first has arrived."""
    named = lambda: [r for r in plane.seen("runner_exited") if attempt["attempt"] in r["attempts"]]
    return plane.wait_for(named, timeout, f"an exit report naming {attempt['attempt']}")


def since(stack, plane, execution_id, t):
    """What reached the control plane after `t` for `execution_id`, and every refusal after `t` recorded with no
    execution, which the header alone decided before the body naming it was read: an absence of the execution's
    calls is no absence while a refusal could be one of them."""
    return [r for r in plane.seen() if r["t"] > t
            and (r.get("execution_id") == execution_id or ("refused" in r and "execution_id" not in r))]


class Origin:
    """The harness's own HTTP listener, the one address a pin names: every
    connection it accepts and every request it answers is recorded, and
    each answer waits while `hold` is clear.

    A runner's pinned request reaches it from the container, so it binds
    `host`, the default bridge's gateway the control plane binds, and no
    other address."""

    def __init__(self, host):
        origin = self
        self.host = host
        self.lock = threading.Lock()
        self.connections = []
        self.requests = []
        self.hold = threading.Event()
        self.hold.set()

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def setup(self):
                super().setup()
                with origin.lock:
                    origin.connections.append(self.client_address[0])

            def do_GET(self):
                with origin.lock:
                    origin.requests.append({"path": self.path, "host": self.headers.get("host"),
                                            "authorization": self.headers.get("authorization")})
                origin.hold.wait(60)
                # A page past one relay window, its one link at its very end.
                body = (b"<html><body>" + b"x" * (WINDOW_BYTES + 1_500_000) + b'<a href="/end">end</a></body></html>'
                        if self.path == "/window" else b"pinned")
                self.send_response(200)
                self.send_header("content-type", "text/html" if self.path == "/window" else "text/plain")
                self.send_header("content-length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True
            allow_reuse_address = True

        self.server = Server((host, 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()

    def seen(self):
        with self.lock:
            return list(self.connections), list(self.requests)

    def stop(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(5)


class Provider:
    """The harness's stand-in for a model provider, on this machine: every
    request it receives is recorded whole; a GET is answered with a model
    listing in every shipped provider's shape at once, and a POST is
    refused 400 with an error each provider's catalyst reads back."""

    LISTING = {"data": [{"id": SHIPPED_MODEL}],
               "models": [{"name": f"models/{SHIPPED_MODEL}", "supportedGenerationMethods": ["generateContent"]}]}
    REFUSAL = {"error": {"message": "the scripted provider refuses the chat", "type": "invalid_request_error"}}

    def __init__(self):
        provider = self
        self.lock = threading.Lock()
        self.requests = []

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def answer(self, status, payload):
                length = int(self.headers.get("content-length") or 0)
                body = self.rfile.read(length) if length else b""
                with provider.lock:
                    provider.requests.append({"method": self.command, "path": self.path, "host": self.headers.get("host"),
                                              "headers": [(k.lower(), v) for k, v in self.headers.items()], "body": body})
                encoded = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

            def do_GET(self):
                self.answer(200, Provider.LISTING)

            def do_POST(self):
                self.answer(400, Provider.REFUSAL)

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True
            allow_reuse_address = True

        # Loopback: only the control plane, on this machine, makes a request
        # to it (`made_at`).
        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()

    def seen(self):
        with self.lock:
            return list(self.requests)

    def stop(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(5)


def made_at(plane, port):
    """Have the plane make each attached request to this machine at `port`
    over plain HTTP, the URL's host kept for `Host`, where it would use the
    URL's own port; the request the service posted is recorded as it came.
    Answers the function that puts the plane back."""
    make = plane.attached_fetch

    def at_port(handler, args, call, seal_key, entry):
        parts = urllib.parse.urlsplit(args.get("url") or "")
        if parts.hostname:
            args = {**args, "url": parts._replace(scheme="http", netloc=f"{parts.hostname}:{port}").geturl()}
        return make(handler, args, call, seal_key, entry)

    plane.attached_fetch = at_port
    return lambda: delattr(plane, "attached_fetch")


def closed_output(plane, attempt, what):
    """The guest's output, once its attempt closed completed."""
    closes = plane.wait_for(
        lambda: [r for r in plane.seen(None, attempt["execution_id"]) if r["op"] in ("complete", "fail") and "answered" in r],
        BOOT_S, f"the {what} attempt to close")
    expect(closes[0]["op"] == "complete", f"{what}: the guest answered, and its attempt closed completed", closes[0])
    return closes[0]["args"]["outcome"]["output"]


# ---------------------------------------------------------------------------
# The cases
# ---------------------------------------------------------------------------


def test_process_model(stack):
    procs = stack.processes()
    keeper = [p for p in procs if p["cmd"].startswith("cyfr-locus serve")]
    service = [p for p in procs if p["uids"][0] == SERVICE_UID and runtime_role(p["cmd"])]
    runners = stack.runner_processes()
    expect(len(keeper) == 1 and keeper[0]["uids"] == [0, 0, 0, 0] and keeper[0]["cap_eff"] == KEEPER_CAPS,
           "cyfr-locus runs as root holding exactly SETUID, SETGID and KILL", procs)
    expect(len(service) == 1 and [p for p in procs if p["pid"] == service[0]["pid"]][0]["cap_eff"] == "0000000000000000",
           f"the service runs as {SERVICE_USER} with no capability", procs)
    expect(len(runners) == FLOOR_RUNNERS and all(POOL_FIRST <= r["uid"] <= POOL_LAST for r in runners)
           and len({r["uid"] for r in runners}) == len(runners) and all(r["runner"] for r in runners),
           f"the warm floor's {FLOOR_RUNNERS} fresh runner(s) run ahead, each a process under a pooled uid of its own", runners)
    homes = stack.homes()
    expect(sorted(homes) == sorted(os.path.basename(r["home"]) for r in runners),
           "the home root holds exactly the fresh runners' homes", {"homes": homes, "runners": runners})
    expect(all(r["cap_eff"] == "0000000000000000" for r in procs if r["uids"][0] in {x["uid"] for x in runners}),
           "a runner holds no capability", procs)


def dial(stack, pid, target):
    """What a connect to `target` meets from runner `pid`'s network
    namespace, or from the container's own when `pid` is None:
    `unreachable`, `refused`, `connected` or `timeout`, and what curl said.
    A runner's namespace is entered from a privileged container of the
    image sharing the service container's processes: the service's own
    seccomp profile denies setns, even to the observer. It is a required
    reading (`imagesuite.required`): curl ran and tried the address, and
    met one of the four, a timeout by curl's own status for it (28);
    anything else, an observer that could not enter the namespace among
    it, fails the proof."""
    if pid:
        ran = run("docker", "run", "--rm", *run_name(f"{stack.project}-nsenter-{secrets.token_hex(4)}"),
                  "--privileged", "--pid", f"container:{stack.container}",
                  "--entrypoint", "nsenter", stack.image, "-t", str(pid), "-n",
                  "curl", "-sv", "--max-time", "3", f"http://{target}/", check=False)
    else:
        ran = stack.observe(f"curl -sv --max-time 3 http://{target}/ 2>&1")
    out = ran.stdout + ran.stderr
    if "Trying " not in out:
        met = ""
    elif "Network is unreachable" in out or "No route to host" in out:
        met = "unreachable"
    elif "Connection refused" in out:
        met = "refused"
    elif "Connected to" in out:
        met = "connected"
    else:
        met = "timeout" if ran.returncode == 28 else ""
    where = f"runner {pid}'s namespace" if pid else "the container's own"
    required(met, "unreachable|refused|connected|timeout",
             f"what a connect to {target} from {where} met (status {ran.returncode}: {out.strip()[-300:]!r})")
    return met, out


def test_runner_has_no_route(stack, plane):
    """A connect from inside a runner fails: its namespace holds no route,
    while the runtime role's namespace has one to the same address. The
    control plane's own address, where the service posts every host call,
    is unreachable from a runner too."""
    gateway = stack.host_gateway()
    expect(gateway is not None, f"the container reaches this machine at {gateway}", plane.host)
    expect(run("docker", "exec", stack.container, "sh", "-c", "command -v nsenter", check=False).returncode == 0,
           "prerequisite: the image has nsenter, to enter a runner's namespace")
    # The runtime's role process is the private role: its route reaches
    # every private address, this machine's among them.
    service = stack.service_pid()
    expect(service is not None, "the runtime role's process is listed, to dial from its namespace", stack.processes())
    own, said = dial(stack, service, f"{gateway}:9")
    expect(own != "unreachable", f"from the runtime role's own namespace {gateway} has a route ({own})", said)
    runners = stack.runner_processes()
    expect(runners != [], "a runner is listed, to dial from its namespace", runners)
    for runner in runners:
        for target in (f"{gateway}:9", "127.0.0.1:9", f"{gateway}:{plane.port}"):
            met, said = dial(stack, runner["pid"], target)
            expect(met == "unreachable", f"from runner uid {runner['uid']}'s namespace a connect to {target} fails: no route ({met})", said)


def test_pinned_egress(stack, plane):
    """A guest's outbound request goes where the control plane pinned it and
    nowhere else, and a refused pin opens no connection."""
    gateway = stack.host_gateway()
    expect(gateway is not None, f"the container reaches this machine at {gateway}", plane.host)
    origin = Origin(plane.host)
    plane.egress(EGRESS_HOSTS["fetch"], gateway)
    plane.egress(EGRESS_HOSTS["denied"], "denied")
    plane.egress(EGRESS_HOSTS["metadata"], "metadata")
    # The resolution case's host is in no row: the plane resolves it to nothing.
    refusals = {
        "denied": "the egress policy refuses it",
        "metadata": "metadata IP blocked",
        "resolution": "DNS resolution failed",
    }
    try:
        outputs = {}
        for case, host in EGRESS_HOSTS.items():
            url = f"http://{host}:{origin.port}/{case}"
            attempt = plane.mint(stack.boot, "catalyst", REFS["web"], WASM["web"], {"operation": "fetch", "params": {"url": url}},
                                 "ath_egress", 30_000, authority=EGRESS_AUTHORITY)
            expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, f"a guest fetching {url} starts")
            closes = plane.wait_for(
                lambda: [r for r in plane.seen(None, attempt["execution_id"]) if r["op"] in ("complete", "fail") and "answered" in r],
                BOOT_S, f"the {case} attempt to close")
            complete = closes[0]
            expect(complete["op"] == "complete", f"{case}: the guest answered, and its attempt closed completed", complete)
            pins = plane.seen("egress_pin", attempt["execution_id"])
            # A granted pin is asked for again by the relay as the request
            # leaves, the send decided on the run as it stands then; a
            # refused one ends the fetch before any send.
            asks = 2 if case == "fetch" else 1
            expect(len(pins) == asks and all(p["args"] == {"url": url, "purpose": "fetch"} for p in pins),
                   f"{case}: the control plane was asked to pin {url} {asks} time(s), runner then relay", pins)
            outputs[case] = complete["args"]["outcome"]["output"]
            if case == "fetch":
                expect(pins[0]["answered"] == "ok", f"fetch: {host} was pinned to {gateway}", plane.pins[-1:])
            else:
                expect(pins[0]["answered"] == case, f"{case}: the control plane refused the pin as {case}", pins)

        connections, requests = origin.seen()
        fetched = outputs["fetch"]
        expect(isinstance(fetched, dict) and fetched.get("status") == 200 and fetched.get("data", {}).get("body") == "pinned",
               "fetch: the guest read the answer of the harness's listener", fetched)
        expect(len(requests) == 1 and requests[0]["path"] == "/fetch" and requests[0]["host"] == f"{EGRESS_HOSTS['fetch']}:{origin.port}",
               f"fetch: the listener answered one request, for {EGRESS_HOSTS['fetch']} as its Host header names it", requests)
        expect(len(connections) == 1,
               "the service opened one connection in all, to the pinned address: no refused pin reached the network", connections)
        fetch_attempt = [r for r in plane.seen("egress_pin") if r["args"]["url"].endswith("/fetch")][0]["execution_id"]
        rates = plane.seen("take_rate", fetch_attempt)
        expect(len(rates) == 1 and rates[0]["args"]["bucket"] == "http:" + REFS["web"],
               "fetch: the service took the request from the attempt's rate before it connected, once", rates)
        expect(all(not plane.seen("take_rate", r["execution_id"]) for r in plane.seen("egress_pin") if r["answered"] != "ok"),
               "a refused pin was never charged: no rate was taken for it", plane.seen("take_rate"))
        for case, sentence in refusals.items():
            output = outputs[case]
            message = (output.get("error") or {}).get("message", "") if isinstance(output, dict) else ""
            expect(sentence in message, f"{case}: the guest was refused ({message})", output)
    finally:
        origin.stop()


def test_attached_fetch(stack, plane):
    """A guest's request naming a connection reaches the harness's listener
    with the value the plane attached, and nothing of the value reaches
    the runner; a credential header beside the connection is refused in the
    runner; a vault read of the attached field is refused as such."""
    origin = Origin(plane.host)
    # The egress case's athanor: its idle runner runs these attempts, so the
    # case holds no runner of its own and leaves the pool's uids as the
    # cases after it find them.
    athanor = "ath_egress"
    value = "sk-attached-" + secrets.token_hex(12)
    attached = {"api_key": {"value": value, "attach": ATTACHED_RULE, "hosts": [ATTACHED_HOST]}}
    url = f"http://{ATTACHED_HOST}:{origin.port}/attached"
    request = {"connection": "api_key", "method": "GET", "url": url, "headers": {"accept": "text/plain"}}

    def closed(attempt, what):
        closes = plane.wait_for(
            lambda: [r for r in plane.seen(None, attempt["execution_id"]) if r["op"] in ("complete", "fail") and "answered" in r],
            BOOT_S, f"the {what} attempt to close")
        expect(closes[0]["op"] == "complete", f"{what}: the guest answered, and its attempt closed completed", closes[0])
        return closes[0]["args"]["outcome"]["output"]

    # The plane makes the attached request at the address the listener binds.
    upstream, plane.upstream_host = plane.upstream_host, origin.host
    try:
        attempt = plane.mint(stack.boot, "catalyst", REFS["attached"], WASM["attached"], request, athanor, 30_000,
                             authority=ATTACHED_AUTHORITY, attached=attached)
        expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, f"a guest naming a connection for {url} starts")
        output = closed(attempt, "attached")
        expect(isinstance(output, dict) and output.get("status") == 200 and output.get("body") == "pinned",
               "attached: the guest read the listener's answer, through the plane's frames", output)
        _connections, requests = origin.seen()
        expect(len(requests) == 1 and requests[0]["path"] == "/attached" and requests[0]["authorization"] == f"Bearer {value}"
               and requests[0]["host"] == f"{ATTACHED_HOST}:{origin.port}",
               "attached: the listener received one request, the value attached by the plane's rule", [
                   {**r, "authorization": r["authorization"] and r["authorization"].replace(value, "<value>")} for r in requests])
        fetches = plane.seen("attached_fetch", attempt["execution_id"])
        expect(len(fetches) == 1 and fetches[0]["answered"] == "frames" and fetches[0]["args"]["connection"] == "api_key"
               and fetches[0]["attached"] == {"connection": "api_key", "url": url, "status": 200}
               and not any(name.lower() == "authorization" for name, _ in fetches[0]["args"]["headers"]),
               "attached: the service posted the request once, as the attached_fetch host call, carrying no credential", fetches)
        expect(plane.seen("egress_pin", attempt["execution_id"]) == [] and plane.seen("take_rate", attempt["execution_id"]) == [],
               "attached: no pin was asked and no rate taken for it: both are the control plane's",
               plane.seen(None, attempt["execution_id"]))

        hostile = plane.mint(stack.boot, "catalyst", REFS["attached"], WASM["attached"],
                             {**request, "headers": {"Authorization": "Bearer guest-supplied"}}, athanor, 30_000,
                             authority=ATTACHED_AUTHORITY, attached=attached)
        expect(stack.start(hostile)[1] == {"v": 4, "ok": True}, "a guest adding an Authorization header to its connection starts")
        output = closed(hostile, "hostile")
        error = (output.get("error") or {}) if isinstance(output, dict) else {}
        expect(error.get("type") == "credential_header_refused" and plane.seen("attached_fetch", hostile["execution_id"]) == []
               and len(origin.seen()[1]) == 1,
               "hostile: the runner refused the request by its shape, and nothing was posted or sent", output)

        probe = plane.mint(stack.boot, "catalyst", REFS["vault"], WASM["vault"], {"operation": "probe"}, athanor, 30_000,
                           authority=ATTACHED_AUTHORITY)
        expect(stack.start(probe)[1] == {"v": 4, "ok": True}, "a vault probe under the same authority starts")
        output = closed(probe, "vault")
        read = ((output.get("data") or {}).get("read")) if isinstance(output, dict) else None
        denials = [(r["args"]["type"], r["args"]["message"]) for r in plane.seen("record_denial", probe["execution_id"])]
        expect(read == "EEEE" and ("disclosure_refused", "PROBE_KEY") in denials and ("secret_denied", "PROBE_HIDDEN") in denials,
               "vault: the attached field was refused as attached, never handed over, and reported as such", {"read": read, "denials": denials})

        logged = json.dumps(plane.requests, default=str)
        expect(value not in logged, "the plane's record names the connection and the URL, and never the value")
    finally:
        plane.upstream_host = upstream
        origin.stop()


def test_shipped_model_attached_request(stack, plane):
    """scenario shipped_model_attached_request: every shipped model catalyst
    names its connection on each request it makes, carries no credential,
    and reads the plane's sealed frames into its contract's answer."""
    provider = Provider()
    restore = made_at(plane, provider.port)
    # The egress case's athanor: its idle runner runs these attempts, as it
    # runs the attached case's.
    athanor = "ath_egress"
    values = []
    try:
        for name, version in SHIPPED_MODELS.items():
            manifest = SHIPPED_MANIFESTS[name]
            need = manifest["needs"]["api_key"]
            hosts = manifest["caps"]["egress"]["domains"]
            expect(need.get("hosts") == hosts and "attach" in need and not need.get("disclose"),
                   f"{name} {version}: its one need is attached by CYFR, to its egress hosts", need)
            host, rule = hosts[0], need["attach"]
            value = f"sk-shipped-{name}-" + secrets.token_hex(12)
            values.append(value)
            attached = {"api_key": {"value": value, "attach": rule, "hosts": hosts}}
            authority = {**ZERO_AUTHORITY,
                         "resources": {"egress": {"domains": hosts, "methods": manifest["caps"]["egress"]["methods"],
                                                  "schemes": ["https"]}}}
            ref = f"catalyst:local.{name}:{version}"
            listing_path, chat_path = SHIPPED_PATHS[name]
            chat = {"model": SHIPPED_MODEL, "messages": [{"role": "user", "content": "hello"}]}

            for operation, params, method, path, purpose in (("models", {}, "GET", listing_path, "fetch"),
                                                              ("chat", chat, "POST", chat_path, "stream")):
                what = f"{name} {operation}"
                before = len(provider.seen())
                attempt = plane.mint(stack.boot, "catalyst", ref, WASM["shipped:" + name],
                                     {"operation": operation, "params": params}, athanor, 30_000,
                                     authority=authority, attached=attached)
                expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, f"{what}: {ref} starts")
                output = closed_output(plane, attempt, what)

                fetches = plane.seen("attached_fetch", attempt["execution_id"])
                expect(len(fetches) == 1 and fetches[0]["answered"] == "frames",
                       f"{what}: the service posted the request once, as the attached_fetch host call, and the plane "
                       "answered it in sealed frames", fetches)
                args = fetches[0]["args"]
                expect(args["connection"] == "api_key" and args["method"] == method and args["purpose"] == purpose
                       and args["url"] == f"https://{host}{path}",
                       f"{what}: the request names the connection, at {method} https://{host}{path}, read as {purpose}",
                       {k: args.get(k) for k in ("connection", "method", "url", "purpose")})
                refused = [header for header, _ in args["headers"] if auth.attached_header_refusal(header, RESERVED_HEADERS)]
                expect(refused == [], f"{what}: the request carries no credential, routing or override header",
                       [header for header, _ in args["headers"]])
                expect(plane.seen("egress_pin", attempt["execution_id"]) == []
                       and plane.seen("take_rate", attempt["execution_id"]) == [],
                       f"{what}: no pin was asked and no rate taken for it: both are the control plane's",
                       plane.seen(None, attempt["execution_id"]))

                received = provider.seen()[before:]
                rendered = rule["template"].replace("{value}", value)
                expect(len(received) == 1 and received[0]["method"] == method and received[0]["path"] == path
                       and (rule["name"].lower(), rendered) in received[0]["headers"],
                       f"{what}: the provider received the request with the value attached by the manifest's rule "
                       f"({rule['name']})",
                       [{**r, "headers": [(k, v.replace(value, "<value>")) for k, v in r["headers"]]} for r in received])

                if operation == "models":
                    models = ((output or {}).get("data") or {}).get("models") if isinstance(output, dict) else None
                    expect(output.get("status") == 200 and [m.get("id") for m in models or []] == [SHIPPED_MODEL],
                           f"{what}: the catalyst read the frames into its contract's listing", output)
                else:
                    error = (output.get("error") or {}) if isinstance(output, dict) else {}
                    expect(output.get("status") == 400 and error.get("type") == "invalid_request"
                           and error.get("message") == Provider.REFUSAL["error"]["message"],
                           f"{what}: the catalyst read the streamed frames into the provider's typed refusal", output)

        logged = json.dumps(plane.requests, default=str)
        expect(not any(value in logged for value in values),
               "the plane's record names each connection and URL, and never a value")
    finally:
        restore()
        provider.stop()


def test_relay_window(stack, plane):
    """An answer past one credit window of the relay reaches the guest whole."""
    gateway = stack.host_gateway()
    origin = Origin(plane.host)
    plane.egress(EGRESS_HOSTS["fetch"], gateway)
    try:
        url = f"http://{EGRESS_HOSTS['fetch']}:{origin.port}/window"
        attempt = plane.mint(stack.boot, "catalyst", REFS["web"], WASM["web"], {"operation": "links", "params": {"url": url}},
                             "ath_window", 30_000, authority=WINDOW_AUTHORITY)
        expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, f"a guest reading the links of {url} starts")
        closes = plane.wait_for(
            lambda: [r for r in plane.seen(None, attempt["execution_id"]) if r["op"] in ("complete", "fail") and "answered" in r],
            BOOT_S, "the window attempt to close")
        expect(closes[0]["op"] == "complete", "window: the attempt closed completed", closes[0])
        output = closes[0]["args"]["outcome"]["output"]
        links = (output.get("data") or {}).get("links", []) if isinstance(output, dict) else []
        expect(output.get("status") == 200 and len(links) == 1 and str(links[0]).find("/end") >= 0,
               f"window: the guest read all {WINDOW_BYTES + 1_500_000} bytes past one window of {WINDOW_BYTES}, to the link at the end", output)
        _connections, requests = origin.seen()
        expect([r["path"] for r in requests] == ["/window"], "window: the page was fetched once", requests)
    finally:
        origin.stop()


def test_service_bound(stack, plane):
    """Runners' host-call answers and a fetch asking at once for several times what the runtime service's count
    holds (`Prima.LocusRoles`' runtime bound) are each held within it: the service's group stays within its
    idle use and the bound's worth, nothing is killed, every answer reaches its runner and the fetch completes."""
    gateway = stack.host_gateway()
    origin = Origin(plane.host)
    origin.hold.clear()
    plane.egress(EGRESS_HOSTS["fetch"], gateway)
    release = threading.Event()
    lock = threading.Lock()
    children, held = [], []
    # Athanors of their own, so each guest runs in a fresh runner, which
    # fetches every artifact it runs.
    athanor = f"ath_service_bound_{secrets.token_hex(4)}"

    # Each child's first ask for its artifact is held until every child has
    # asked, then answered with a refusal of REFUSAL_BYTES, plain, as fast
    # as the plane writes it (a sealed answer that size takes this plane's
    # own cipher longer than the call's timeout): an answer the runner's
    # client reads as lost, and asks again for, and is answered.
    def artifact(args, caller, entry):
        with lock:
            first = entry["execution_id"] not in held
            held.append(entry["execution_id"])
        if not first:
            return plane.default("fetch_artifact", args, caller)
        release.wait(60)
        return Raw(503, os.urandom(REFUSAL_BYTES))

    requests = [{"tool": "execution", "action": "run", "args": {"reference": memory.ECHO_REF.rsplit(":", 1)[0], "input": {"child": n}}}
                for n in range(1, BURST_CHILDREN + 1)]
    formula = plane.mint(stack.boot, "formula", memory.PROBE_REF, memory.wasm(memory.PROBE), {"op": "spawn_await_all", "requests": requests},
                         athanor, 120_000, intercepted=("execution.run",),
                         authority=memory.bound_authority(memory.PROBE_REF, BURST_CHILDREN))

    def admit(args, caller, entry):
        input_ = args.get("input") or {}
        child = plane.mint(stack.boot, "reagent", memory.ECHO_REF, variant(memory.wasm(memory.ECHO), input_.get("child")), input_,
                           formula["athanor_id"], 120_000, parent=formula)
        plane.script("fetch_artifact", artifact, child["execution_id"])
        with lock:
            children.append(child)
        return plane.child_answer(child)(args, caller, entry)

    plane.script("admit_child", admit, formula["execution_id"])
    url = f"http://{EGRESS_HOSTS['fetch']}:{origin.port}/window"
    web = plane.mint(stack.boot, "catalyst", REFS["web"], WASM["web"], {"operation": "links", "params": {"url": url}},
                     f"{athanor}_web", 60_000, authority=WINDOW_AUTHORITY)
    settled = {}
    wait_until(lambda: memory.fresh_runners_booted(stack, settled), BOOT_S, "the pool to settle", interval=0.25)
    sampler = memory.GroupSampler(stack.container, memory.KEEPER_GROUP)
    try:
        container_before = memory.container_memory(stack)
        role_before = memory.role_identity(stack)
        restarts_before = stack.container_state()["restarts"]
        sampler.start()
        expect(stack.start(formula)[1] == {"v": 4, "ok": True},
               f"a formula spawning {BURST_CHILDREN} children in its runner starts")
        expect(stack.start(web)[1] == {"v": 4, "ok": True}, f"a guest reading the links of {url} starts in another runner")
        wait_until(lambda: len(held) == BURST_CHILDREN and origin.seen()[1], BOOT_S,
                   f"the {BURST_CHILDREN} children's artifacts and the page to be asked for and held", interval=0.1)
        time.sleep(1.0)
        released = time.time()
        print(f"service bound: {BURST_CHILDREN} answers of {REFUSAL_BYTES} bytes and a page of {WINDOW_BYTES + 1_500_000} "
              f"bytes released at once, at {plane.elapsed():.3f} s, against a count of {SERVICE_BOUND} bytes", flush=True)
        release.set()
        origin.hold.set()

        closes = {c["execution_id"]: memory.terminal(plane, c["execution_id"], BOOT_S) for c in [formula, web] + children}
        time.sleep(0.5)
    finally:
        release.set()
        origin.hold.set()
        sampler.stop()
        origin.stop()

    # The service's group stands throughout, so every sample of it read: an unread one could hide its peak.
    unread = [s for s in sampler.samples if s["current"] is None]
    expect(not unread, f"every sample of the service's group read ({len(unread)} of {len(sampler.samples)} did not)",
           unread[:5])
    before = [s["current"] for s in sampler.samples if s["t"] < released]
    after = [s["current"] for s in sampler.samples if s["t"] >= released]
    expect(before and after, f"the service's group was read before the release ({len(before)} samples) and after it "
           f"({len(after)})")
    idle, peak = max(before), max(after)
    allowed = service_allowance()
    print(f"service bound: the service's group held {memory.mib(idle)} ({idle} bytes) at its most before the release and "
          f"{memory.mib(peak)} ({peak} bytes) at its most after it: {peak - idle} bytes more, of the {allowed} allowed "
          f"({GO_HEAP_GROWTH} x the count's {SERVICE_BOUND}, the page's read and head, a count's worth freed and "
          f"{SERVICE_SLACK} of measured slack)",
          flush=True)
    expect(all(closes[c["execution_id"]]["op"] == "complete" for c in [formula, web] + children),
           "every child, the formula awaiting them all and the page's reader completed",
           {k: [v["op"], str((v["args"].get("outcome") or {}).get("error"))[:300],
                len(plane.seen("fetch_artifact", k))] for k, v in closes.items()})
    asks = {c["execution_id"]: [r.get("answered") for r in plane.seen("fetch_artifact", c["execution_id"])] for c in children}
    expect(all(answers == ["raw 503", "ok"] for answers in asks.values()),
           "each child's refusal reached its runner, which asked once more, as the call's class says, and was answered: "
           "no answer was lost waiting for the service's room", asks)
    output = closes[web["execution_id"]]["args"]["outcome"]["output"]
    links = (output.get("data") or {}).get("links", []) if isinstance(output, dict) else []
    expect(output.get("status") == 200 and len(links) == 1 and "/end" in str(links[0]),
           "the page's reader read it whole, to the link at its very end", output)
    expect(peak - idle <= allowed,
           f"the service's group stayed within its idle use and its allowance ({peak - idle} bytes more at its most, "
           f"of the {allowed} allowed)",
           {"idle": idle, "peak": peak, "allowance": allowed})
    container_after = memory.container_memory(stack)
    # Every sample's counters read, as every sample's use must: an unread one could hide the kill.
    events = [s["events"] for s in sampler.samples]
    expect(all(events), f"every sample of the service's group read its counters ({sum(1 for e in events if not e)} of "
           f"{len(events)} did not)")
    expect(events[0] == events[-1] and container_after["events_local"] == container_before["events_local"],
           "nothing was killed: neither the service's group nor the container counted an out-of-memory event",
           {"group": [events[0], events[-1]] if events else [], "container": [container_before, container_after]})
    expect(memory.role_identity(stack) == role_before and stack.container_state()["restarts"] == restarts_before,
           "the runtime role and its container were not touched")


def test_spinning_guest_killed_at_bound(stack, plane):
    timeout_ms = 2_000
    attempt = plane.mint(stack.boot, "reagent", REFS["spin"], WASM["spin"], {"spin": True}, "ath_spin", timeout_ms)
    code, answer = stack.start(attempt)
    expect(code == 200 and answer == {"v": 4, "ok": True}, "a spinning guest with a 2 s deadline starts", answer)
    runner = attached_runner(stack, plane, attempt)
    share = stack.cpu_share(1.0)
    expect(share >= 0.5, f"the guest spins: the container uses {share:.2f} of a CPU over 1 s", share)

    # Detection: the attempt's own timeout kills the component call and
    # closes the attempt failed as abandoned, at the deadline.
    fail = plane.wait_seen("fail", attempt["execution_id"], timeout_ms / 1000 + 5)[0]
    outcome = fail["args"]["outcome"]
    offset_ms = fail["at"] * 1000 - attempt["deadline"]
    # The budget is what was left of the deadline when the runner received
    # the assignment, so the sentence names a little under the timeout.
    budget = re.fullmatch(r"Execution timeout after (\d+)ms", outcome["error"])
    expect(outcome["abandoned"] is True and budget and timeout_ms - 1_000 <= int(budget.group(1)) <= timeout_ms
           and -500 <= offset_ms <= 1_500,
           f"detection: the runner closed the attempt failed, abandoned ({outcome['error']}), {offset_ms:+.0f} ms from its deadline", fail)
    gone_at = wait_gone(stack, runner, stack.watchdog_grace_ms / 1000 + stack.release_grace_ms / 1000 + 4,
                        "the spinning runner's process to be gone")
    gone_ms = gone_at * 1000 - attempt["deadline"]
    bound_ms = stack.watchdog_grace_ms + stack.release_grace_ms
    expect(gone_ms <= bound_ms + 4_000,
           f"detection: the runner's process was gone {gone_ms:.0f} ms after the deadline (watchdog grace {stack.watchdog_grace_ms} ms, release grace {stack.release_grace_ms} ms)",
           gone_ms)
    wait_until(lambda: stack.runners()["busy"] == 0 and stack.runners()["tainted"] == 0, 10, "the pool to hold no busy or tainted runner")

    # Durable settlement: the close the control plane recorded is the one
    # failure, answered; nothing else closed or reported the attempt.
    expect(fail["answered"] == "ok" and plane.seen("complete", attempt["execution_id"]) == []
           and [r for r in plane.seen("runner_exited") if attempt["attempt"] in r["attempts"]] == [],
           "settlement: the attempt closed failed once, and no exit report names it", plane.seen(None, attempt["execution_id"]))
    expect(stack.attempts() == [], "settlement: the service holds no attempt", stack.attempts())

    # OS cleanup: the process, its uid, its home and its CPU.
    os_cleanup(stack, runner, "cleanup")
    share = stack.cpu_share(2.0)
    expect(share <= 0.25, f"cleanup: the container's CPU is flat afterwards ({share:.2f} of a CPU over 2 s)", share)
    return runner


def test_sibling_survives(stack, plane):
    # The warm floor holds one fresh runner: the spinner takes it, and the
    # sibling the runner the pool boots behind it, so the spinner's deadline
    # outlasts that boot and the sibling's its wait for it.
    spinner = plane.mint(stack.boot, "reagent", REFS["spin"], WASM["spin"], {"spin": True}, "ath_sib_spin", 15_000)
    sibling = plane.mint(stack.boot, "reagent", REFS["echo"], WASM["echo"], {"sibling": "alive"}, "ath_sib_echo", 30_000)
    expect(stack.start(spinner)[1] == {"v": 4, "ok": True} and stack.start(sibling)[1] == {"v": 4, "ok": True},
           "a spinning guest and a sibling echo start in two runners")
    spin_runner = attached_runner(stack, plane, spinner)
    echo_runner = attached_runner(stack, plane, sibling)
    expect(spin_runner["uid"] != echo_runner["uid"], "the two subtrees run under different uids", [spin_runner, echo_runner])

    complete = plane.wait_seen("complete", sibling["execution_id"], BOOT_S)[0]
    fail = plane.wait_seen("fail", spinner["execution_id"], 20)[0]
    expect(complete["args"]["outcome"]["output"] == {"sibling": "alive"} and complete["t"] < fail["t"] + 1,
           f"detection: the sibling completed {ms(fail['t'] - complete['t'])} ms before the spinner was killed", [complete, fail])
    wait_gone(stack, spin_runner, 10, "the spinner's process to be gone")
    expect(stack.runner_process(echo_runner["runner"]) is not None and not uid_gone(stack, echo_runner["uid"]),
           "cleanup: the sibling's runner survives the spinner's end", stack.runner_processes())
    wait_until(lambda: stack.runners()["idle"] >= 1, 10, "the sibling's runner to be idle for its athanor")
    expect(plane.seen("runner_exited") == [], "settlement: no exit report was needed for either", plane.seen("runner_exited"))
    os_cleanup(stack, spin_runner, "cleanup")


# The processors case: how long its two computing children's processor time
# is read over, the most a runner of one processor may show for it (its
# quota, and the kernel's accounting of a period at either end), and the
# least a runner of two must.
PROCESSORS_WINDOW_S = 3.0
ONE_PROCESSOR_MOST = 1.05
# Two children spinning in one processor's group fill it: main's runs read 1.000 to 1.001 of it. Below three
# quarters of it, as TWO_PROCESSORS_LEAST is of two, they did not both spin.
ONE_PROCESSOR_LEAST = 0.75
TWO_PROCESSORS_LEAST = 1.5


def runner_cpu(stack, uid, window_s):
    """The processor time of the runner group of `uid` over `window_s`, read by one command inside the container: its
    usage between two reads as a share of one processor over the wall time the container's clock measured between
    them, and the group's cpu.max."""
    group = memory.group(uid)
    out = read_output(stack.exec(
        f"g={group}; at() {{ u=$(awk '/^usage_usec/ {{print $2}}' $g/cpu.stat) && [ -n \"$u\" ] && "
        f"printf '%s %s\\n' \"$(date +%s%N)\" \"$u\"; }}; at && sleep {window_s} && at && cat $g/cpu.max"),
        f"the processor time of uid {uid}'s group").split("\n")
    (t0, u0), (t1, u1) = (map(int, line.split()) for line in out[:2])
    return {"share": (u1 - u0) / ((t1 - t0) / 1000), "wall_s": (t1 - t0) / 1e9, "usage_s": (u1 - u0) / 1e6,
            "cpu_max": out[2].strip()}


def runner_workers(stack, pid):
    """How many of the runner's threads are its runtime's workers (the runner names each `runner-worker`)."""
    # A thread gone between the listing and its read is no worker; one still there whose name did not read fails.
    out = read_output(stack.observe(f"ls /proc/{pid}/task >/dev/null && for t in /proc/{pid}/task/*; do "
                                    f'cat $t/comm 2>/dev/null || if [ -e "$t" ]; then exit 1; fi; done'),
                      f"the threads of runner pid {pid}")
    return sum(1 for line in out.splitlines() if line.strip() == "runner-worker")


def host_load():
    """This machine's load averages and processors, for a red read beside it."""
    with open("/proc/loadavg") as f:
        return {"loadavg": " ".join(f.read().split()[:3]), "processors": os.cpu_count()}


def test_runner_processors(stack, plane, processors):
    """A formula's two compute-bound children in one runner of `processors` (LOCUS_RUNTIME_RUNNER_PROCESSORS): its
    group's cpu.max and its runtime's workers are the processors, and its group's processor time over a window while
    both children spin, as a share of one processor over the window's own wall time, is at most one processor's at 1
    and more than TWO_PROCESSORS_LEAST at 2, which children that never run at once cannot reach."""
    label = f"{processors} processor{'s' if processors > 1 else ''}"
    athanor = f"ath_processors_{processors}_{secrets.token_hex(4)}"
    requests = [{"tool": "execution", "action": "run",
                 "args": {"reference": REFS["spin"].rsplit(":", 1)[0], "input": {"spin": True, "child": n}}} for n in (1, 2)]
    formula = plane.mint(stack.boot, "formula", REFS["probe"], WASM["probe"], {"op": "spawn_await_all", "requests": requests},
                         athanor, 120_000, intercepted=("execution.run",),
                         authority=memory.bound_authority(REFS["probe"], len(requests)))
    children = []

    # Each child of a digest of its own, which its runner fetches for it.
    def admit(args, caller, entry):
        input_ = args.get("input") or {}
        child = plane.mint(stack.boot, "reagent", REFS["spin"], variant(WASM["spin"], input_.get("child")), input_,
                           formula["athanor_id"], 120_000, parent=formula)
        children.append(child)
        return plane.child_answer(child)(args, caller, entry)

    plane.script("admit_child", admit, formula["execution_id"])
    settled = {}
    wait_until(lambda: memory.fresh_runners_booted(stack, settled), BOOT_S, "the pool to settle", interval=0.25)
    fresh = {r["uid"]: memory.read_group(stack, r["uid"]) for r in stack.runner_processes()}
    expect(stack.start(formula)[1] == {"v": 4, "ok": True}, f"{label}: a formula spawning two spinning children starts")
    runner = attached_runner(stack, plane, formula)
    before = fresh.get(runner["uid"])
    expect(before is not None, f"{label}: the formula's runner was a fresh one of the pool", {"runner": runner, "fresh": list(fresh)})
    wait_until(lambda: len(children) == 2 and all(
        any("answered" in r for r in plane.seen("fetch_artifact", c["execution_id"])) for c in children),
        BOOT_S, f"{label}: both children's artifacts to be fetched", interval=0.1)
    # Each child computes once its module, of a few bytes, is compiled,
    # which takes milliseconds: a second covers both on a loaded machine.
    time.sleep(1.0)
    workers = runner_workers(stack, runner["pid"])
    cpu = runner_cpu(stack, runner["uid"], PROCESSORS_WINDOW_S)
    during = memory.read_group(stack, runner["uid"])
    print(f"processors: at {label}, the two children's runner used {cpu['share']:.3f} of a processor over "
          f"{cpu['wall_s']:.3f} s ({cpu['usage_s']:.3f} s of processor time), cpu.max {cpu['cpu_max']!r}, {workers} workers; "
          f"its group's memory.peak {before['peak']} bytes fresh ({memory.mib(before['peak'])}) and {during['peak']} "
          f"({memory.mib(during['peak'])}) with both children; {host_load()}", flush=True)
    if processors == 1:
        expect(ONE_PROCESSOR_LEAST < cpu["share"] <= ONE_PROCESSOR_MOST,
               f"{label}: the two children shared one processor ({cpu['share']:.3f} of one over {cpu['wall_s']:.2f} s)",
               {**cpu, **host_load()})
    else:
        expect(cpu["share"] > TWO_PROCESSORS_LEAST,
               f"{label}: the two children ran at once, on more than {TWO_PROCESSORS_LEAST} processors' time "
               f"({cpu['share']:.3f} over {cpu['wall_s']:.2f} s)", {**cpu, **host_load()})
    expect(cpu["cpu_max"] == f"{processors * 100_000} 100000", f"{label}: the runner's group's cpu.max holds its processors", cpu)
    expect(workers == processors, f"{label}: the runner's runtime has a worker for each processor ({workers})", workers)

    code, answer = stack.kill(formula["execution_id"])
    expect(answer == {"v": 4, "ok": True}, f"{label}: the formula is killed while its children spin", answer)
    wait_gone(stack, runner, stack.release_grace_ms / 1000 + 10, f"{label}: the formula's runner process to be gone")
    wait_until(lambda: stack.runners()["busy"] == 0 and stack.runners()["tainted"] == 0, 10,
               f"{label}: the pool to hold no busy or tainted runner")
    os_cleanup(stack, runner, f"{label}: cleanup")


def test_service_death(stack, plane):
    attempt = plane.mint(stack.boot, "reagent", REFS["spin"], WASM["spin"], {"spin": True}, "ath_death", 30_000)
    expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, "a guest with a long deadline starts")
    runner = attached_runner(stack, plane, attempt)

    # The runners checked are every runner the status counts: a listing short of one would leave it unchecked.
    def listed_whole():
        listed, counts = stack.runner_processes(), stack.runners()
        return listed if counts is not None and len(listed) == sum(counts.values()) else None
    listed = wait_until(listed_whole, BOOT_S, "the runner listing to hold every runner the status counts")
    expect(any(r["runner"] == runner["runner"] for r in listed), "the busy runner is listed", listed)
    others = [r for r in listed if r["runner"] != runner["runner"]]
    old_boot, old_homes = stack.boot, stack.homes()
    state = stack.container_state()
    role = stack.service_pid()
    expect(role is not None, f"the runtime role is pid {role}", stack.processes())

    # From the kill until the restarted service answers, the processes are
    # listed from the host (Stack.host_processes).
    def host_gone(uid):
        return not any(uid in p["uids"] for p in stack.host_processes())

    t_kill = time.time()
    kill_role(stack, role, "detection: the runtime role killed")
    t_cut = plane.elapsed()
    # The keeper retires its spawns one after another, so the busy runner
    # being gone does not yet say the others are: the wait is for all.
    uids = [runner["uid"]] + [r["uid"] for r in others]
    gone = wait_until(lambda: all(host_gone(uid) for uid in uids) and time.time(), LOST_GRACE_S + 10,
                      "every runner's process to be gone")
    expect(all(host_gone(uid) for uid in uids),
           f"detection: every runner was retired {ms(gone - t_kill)} ms after the runtime role died (cyfr-locus's lost grace is {LOST_GRACE_S} s)",
           stack.runner_processes())

    # The keeper starts the role again alone, in the same container.
    again = wait_until(lambda: (lambda pid: pid if pid not in (None, role) else None)(stack.service_pid()), 60,
                       "the runtime role to start again")
    stack.wait_listener()
    required(stack.boot, r"boot_[0-9a-f-]+", "the new boot")
    expect(stack.boot != old_boot and stack.container_state()["restarts"] == state["restarts"],
           f"detection: the runtime role started again alone (pid {again}), a new boot ({stack.boot}) in the same container",
           stack.container_state())
    stack.wait_pool()
    expect(stack.attempts() == [], "settlement: the new boot holds no attempt", stack.attempts())
    code, answer = stack.kill(attempt["execution_id"])
    expect(answer == {"v": 4, "error": "not_found"}, "settlement: the new boot never ran the old attempt (its kill is not found)", answer)
    time.sleep(2)
    expect(since(stack, plane, attempt["execution_id"], t_cut) == []
           and [r for r in plane.seen("runner_exited") if r["t"] > t_cut] == [],
           "settlement: nothing of the old boot reached the control plane after it died", plane.seen())
    fresh = stack.runner_processes()
    expect(len(fresh) >= FLOOR_RUNNERS, f"cleanup: the new boot's floor of {FLOOR_RUNNERS} runner(s) is listed", fresh)
    expect(sorted(stack.homes()) == sorted(os.path.basename(r["home"]) for r in fresh) and not set(old_homes) & set(stack.homes()),
           "cleanup: the home root holds only the new boot's fresh homes", {"before": old_homes, "after": stack.homes()})
    expect({r["runner"] for r in fresh}.isdisjoint({runner["runner"]} | {o["runner"] for o in others}),
           "cleanup: the new boot's runners are new", fresh)


def test_control_plane_cut(stack, plane):
    timeout_ms = 6_000
    attempt = plane.mint(stack.boot, "reagent", REFS["spin"], WASM["spin"], {"spin": True}, "ath_cut", timeout_ms)
    expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, "a guest with a 6 s deadline starts")
    runner = attached_runner(stack, plane, attempt)
    plane.stop()
    t_cut = plane.elapsed()
    port = plane.port

    # The runner keeps running while its deadline and lease hold.
    until_deadline = attempt["deadline"] / 1000 - time.time() - 1.0
    if until_deadline > 0:
        time.sleep(until_deadline)
    expect(not uid_gone(stack, runner["uid"]), "detection: the runner kept running with the control plane down, its deadline not yet reached")
    gone = wait_gone(stack, runner, timeout_ms / 1000 + stack.watchdog_grace_ms / 1000 + stack.release_grace_ms / 1000 + 6,
                     "the runner's process to be gone")
    after_deadline_ms = gone * 1000 - attempt["deadline"]
    before_lease_ms = attempt["lease_until"] - gone * 1000
    expect(after_deadline_ms >= -500 and before_lease_ms > 0,
           f"detection: the runner stopped {after_deadline_ms:.0f} ms after its deadline, {before_lease_ms:.0f} ms before its lease expired", {"gone": gone})
    # The report is tried twice, and its failure is logged once both were
    # refused at the socket.
    unreported = f"the exit of runner {runner['runner']}"
    wait_until(lambda: any(unreported in line and "was not reported" in line for line in stack.logs().splitlines()),
               30, "the service to give up reporting the runner's exit", interval=1.0)
    expect(True, f"detection: the service tried to report the runner's exit and gave up {ms(time.time() - gone)} ms after the runner stopped")

    plane.port = port
    plane.serve()
    wait_until(lambda: stack.status()[0] == 200, 10, "the service to be reachable again")
    expect(stack.status()[1]["ok"]["boot"] == stack.boot, "the service survived the cut on the same boot")
    wait_until(lambda: stack.runners()["busy"] == 0 and stack.runners()["tainted"] == 0, 10, "no busy or tainted runner")
    time.sleep(2)
    expect(since(stack, plane, attempt["execution_id"], t_cut) == []
           and [r for r in plane.seen("runner_exited") if r["t"] > t_cut] == [] and stack.attempts() == [],
           "settlement: the attempt's close and the runner's exit report never reached the control plane; the service holds nothing of it",
           plane.seen())
    os_cleanup(stack, runner, "cleanup")


def test_late_child_refused(stack, plane):
    parent = plane.mint(stack.boot, "formula", REFS["probe"], WASM["probe"],
                        {"op": "call", "request": {"tool": "execution", "action": "run", "args": {"reference": REFS["echo"], "input": {"child": 1}}}},
                        "ath_child", 30_000, intercepted=("execution.run",))
    child = plane.mint(stack.boot, "reagent", REFS["echo"], WASM["echo"], {"child": 1}, "ath_child", 30_000, parent=parent)
    release = threading.Event()
    answer_child = plane.child_answer(child)

    def held(args, caller, entry):
        entry["held"] = True
        release.wait(30)
        entry["released_t"] = plane.elapsed()
        return answer_child(args, caller, entry)

    plane.script("admit_child", held, parent["execution_id"])
    expect(stack.start(parent)[1] == {"v": 4, "ok": True}, "a formula that asks for one child starts")
    runner = attached_runner(stack, plane, parent)
    admit = plane.wait_seen("admit_child", parent["execution_id"], BOOT_S)[0]
    expect(admit["args"]["reference"] == REFS["echo"], "the formula asked the control plane to admit its child", admit)

    code, answer = stack.kill(parent["execution_id"])
    expect(answer == {"v": 4, "ok": True}, "the parent is killed while its admission is pending", answer)
    exited = exit_reports(plane, parent, 15)
    wait_gone(stack, runner, stack.release_grace_ms / 1000 + 10, "the parent's runner process to be gone")
    expect(exited and exited[0]["report"]["service"] == SERVICE and exited[0]["args"]["runner"] == runner["runner"],
           "detection: the service reported the parent's runner exited holding the parent's attempt", plane.seen("runner_exited"))

    release.set()
    wait_until(lambda: "released_t" in admit, 5, "the held admission to be answered")
    time.sleep(3)
    expect(plane.seen(None, child["execution_id"]) == [],
           f"settlement: the child admitted late (answer {admit.get('answered')}) made no host call", plane.seen(None, child["execution_id"]))
    code, answer = stack.kill(child["execution_id"])
    expect(answer == {"v": 4, "error": "not_found"}, "settlement: the service never ran the child", answer)
    expect(stack.attempts() == [], "settlement: the service holds no attempt", stack.attempts())
    os_cleanup(stack, runner, "cleanup")


def test_abandoned_stream(stack, plane):
    attempt = plane.mint(stack.boot, "catalyst", REFS["stub"], WASM["stub"], {"operation": "chat", "params": {}}, "ath_stream", 30_000, secrets=STUB_KEY)
    plane.script("push_deltas", DROP, attempt["execution_id"])
    sampler = StatusSampler(stack).start()
    expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, "a streaming catalyst starts, its stream answered nothing")
    runner = attached_runner(stack, plane, attempt)
    complete = plane.wait_seen("complete", attempt["execution_id"], BOOT_S)[0]
    gone = wait_gone(stack, runner, stack.release_grace_ms / 1000 + 10, "the tainted runner's process to be gone")
    samples = sampler.stop()

    # The stub's events in the order it emits them, each its own emit: an
    # emit whose answer is lost is never posted again, so each crosses once.
    pushes = plane.seen("push_deltas", attempt["execution_id"])
    events = [[json.loads(d["event"])["type"] for d in p["args"]["deltas"]] for p in pushes]
    nonces = {p["caller"]["nonce"] for p in pushes}
    expect(events == [[e] for e in STUB_EVENTS] and len(nonces) == len(pushes),
           f"detection: each of the stub's {len(STUB_EVENTS)} events was pushed once, in its own batch under a nonce of its own, "
           f"and never again", events)
    expect(all(p["answered"] == "dropped" for p in pushes), "detection: none of them was answered", pushes)
    # The runner logs the first call of an attempt that ended uncertain and,
    # at its end, how many more did: every emit was answered uncertain.
    logs = stack.logs()
    uncertain = [f"{attempt['execution_id']}'s push_deltas ended uncertain",
                 f"{attempt['execution_id']} logged a call that ended lost or uncertain {len(STUB_EVENTS) - 1} more times"]
    expect(all(any(wanted in line for line in logs.splitlines()) for wanted in uncertain),
           f"detection: the runner answered each of the {len(STUB_EVENTS)} emits uncertain",
           [line for line in logs.splitlines() if attempt["execution_id"] in line][-10:])
    expect(sampler.max_of("tainted") >= 1,
           f"detection: the runner was tainted (at most {sampler.max_of('tainted')} counted at once) and ended {ms(gone - complete['at'])} ms after the attempt closed",
           samples[-5:])
    output = complete["args"]["outcome"]["output"]
    expect(complete["answered"] == "ok" and isinstance(output, dict) and output.get("status") == 200,
           "settlement: the attempt closed completed with the guest's answer, its stream lost", complete)
    expect([r for r in plane.seen("runner_exited") if attempt["attempt"] in r["attempts"]] == [] and stack.attempts() == [],
           "settlement: no exit report names the attempt, and the service holds none", plane.seen("runner_exited"))
    os_cleanup(stack, runner, "cleanup")

    plane.unscript("push_deltas", attempt["execution_id"])
    again = plane.mint(stack.boot, "catalyst", REFS["stub"], WASM["stub"], {"operation": "chat", "params": {}}, "ath_stream", 30_000, secrets=STUB_KEY)
    expect(stack.start(again)[1] == {"v": 4, "ok": True}, "the athanor's next streaming catalyst starts")
    fresh = attached_runner(stack, plane, again)
    complete = plane.wait_seen("complete", again["execution_id"], BOOT_S)[0]
    pushes = plane.wait_seen("push_deltas", again["execution_id"], 5)
    expect(fresh["runner"] != runner["runner"] and all(p["answered"] == "ok" for p in pushes) and complete["answered"] == "ok",
           f"a fresh runner ran it, its {len(pushes)} deltas each answered once", pushes)
    return runner


def test_tainted_never_reassigned(stack, plane, tries=3):
    """A runner is tainted only from its kill to its retirement, which the
    keeper finishes within tens of milliseconds, so the count is looked for
    in up to `tries` kills; every other assertion holds in each."""
    for n in range(1, tries + 1):
        if tainted_runner_case(stack, plane, f"ath_taint_{n}", last=n == tries):
            return
        stack.wait_pool()


def tainted_runner_case(stack, plane, athanor, last):
    attempt = plane.mint(stack.boot, "reagent", REFS["spin"], WASM["spin"], {"spin": True}, athanor, 30_000)
    expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, "a guest starts for an athanor")
    runner = attached_runner(stack, plane, attempt)
    sampler = StatusSampler(stack).start()
    t_kill = time.time()
    code, answer = stack.kill(attempt["execution_id"])
    expect(answer == {"v": 4, "ok": True}, "its root is killed", answer)
    exited = exit_reports(plane, attempt, 15)
    gone = wait_gone(stack, runner, stack.release_grace_ms / 1000 + 10, "the killed runner's process to be gone")
    wait_until(lambda: stack.runners()["tainted"] == 0 and stack.runners()["busy"] == 0, 10, "the tainted runner to leave the pool")
    samples = sampler.stop()
    time.sleep(0.5)
    exited = [r for r in plane.seen("runner_exited") if attempt["attempt"] in r["attempts"]]
    counted = sampler.max_of("tainted") >= 1
    if counted or last:
        expect(counted,
               f"detection: the status counted the runner tainted ({len(samples)} samples over {ms(samples[-1][0] - samples[0][0])} ms), gone {ms(gone - t_kill)} ms after the kill",
               [s[1] for s in samples])
    else:
        print(f"note: the tainted count fell between {len(samples)} status samples; killing another runner", flush=True)
    expect(len(exited) == 1 and exited[0]["args"]["runner"] == runner["runner"] and exited[0]["answered"] == "ok",
           "settlement: the service reported the runner's exit once, holding the attempt", plane.seen("runner_exited"))
    expect(stack.kill(attempt["execution_id"])[1] == {"v": 4, "ok": True} and plane.seen("complete", attempt["execution_id"]) == [],
           "settlement: a second kill is ok again, and the attempt never closed", plane.seen(None, attempt["execution_id"]))

    next_attempt = plane.mint(stack.boot, "reagent", REFS["echo"], WASM["echo"], {"after": "taint"}, athanor, 10_000)
    expect(stack.start(next_attempt)[1] == {"v": 4, "ok": True}, "the athanor's next subtree starts")
    fresh = attached_runner(stack, plane, next_attempt)
    plane.wait_seen("complete", next_attempt["execution_id"], BOOT_S)
    expect(fresh["runner"] != runner["runner"] and fresh["uid"] != runner["uid"] or fresh["pid"] != runner["pid"],
           f"the tainted runner {runner['runner']} was never reassigned: a fresh one ({fresh['runner']}) ran the next subtree", [runner, fresh])
    expect(all(r["runner"] != runner["runner"] for r in plane.seen("attach")[1:] if r["execution_id"] != attempt["execution_id"]),
           "no later attach presented the tainted runner")
    os_cleanup(stack, runner, "cleanup")
    return counted


def fresh_runners_booted(stack, first_seen, settle_s=4.0):
    """Whether the pool holds only its fresh runners, each of whose processes
    has had `settle_s` to start, and nothing idle, busy or ending is left: a
    runner counts as fresh from its spawn, before its process reads its
    first assignment, and the process of a runner still ending is no fresh
    one's."""
    now = time.monotonic()
    live = {r["runner"] for r in stack.runner_processes()}
    for runner in live:
        first_seen.setdefault(runner, now)
    counts = stack.runners()
    booted = [r for r in live if now - first_seen[r] >= settle_s]
    return (counts["idle"] == 0 and counts["busy"] == 0 and counts["tainted"] == 0
            and counts["fresh"] == FLOOR_RUNNERS and len(live) == FLOOR_RUNNERS and len(booted) == FLOOR_RUNNERS)


def measure_acquisition(stack, plane, count=12):
    """Queue age: from the start request to the runner's attach, with the
    pool's fresh runners booted, and with the athanor's own idle runner. The
    service is recreated with a short idle time, so each distinct athanor's
    runner is retired before the next start and the pool's uids are never
    exhausted, yet long enough that the athanor's runner is still idle when
    its next start comes."""
    stack.idle_ttl_ms = 1_500
    stack.up()
    fresh_ages, warm_ages, first_seen = [], [], {}
    for i in range(count):
        wait_until(lambda: fresh_runners_booted(stack, first_seen), BOOT_S, "the pool's fresh runners to have booted", interval=0.25)
        attempt = plane.mint(stack.boot, "reagent", REFS["echo"], WASM["echo"], {"n": i}, f"ath_queue_{i}", 10_000)
        t_send = time.time()
        expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, f"queued start {i + 1}")
        attach = plane.wait_seen("attach", attempt["execution_id"], BOOT_S)[0]
        fresh_ages.append((attach["at"] - t_send) * 1000)
        print(f"queued start {i + 1}: {fresh_ages[-1]:.1f} ms", flush=True)
        plane.wait_seen("complete", attempt["execution_id"], BOOT_S)
    # The warm starts begin as the queued ones did, the last athanor's runner
    # gone and the floor's runner booted: the first takes that fresh runner,
    # and each later one finds the athanor's own idle runner, the only one.
    wait_until(lambda: fresh_runners_booted(stack, first_seen), BOOT_S, "the pool's fresh runners to have booted", interval=0.25)
    for i in range(count):
        attempt = plane.mint(stack.boot, "reagent", REFS["echo"], WASM["echo"], {"n": i}, "ath_queue_warm", 10_000)
        if i:
            wait_until(lambda: stack.runners()["idle"] >= 1, 5, "the athanor's runner to be idle", interval=0.01)
        t_send = time.time()
        expect(stack.start(attempt)[1] == {"v": 4, "ok": True}, f"warm start {i + 1}")
        attach = plane.wait_seen("attach", attempt["execution_id"], BOOT_S)[0]
        warm_ages.append((attach["at"] - t_send) * 1000)
        print(f"warm start {i + 1}: {warm_ages[-1]:.1f} ms", flush=True)
        plane.wait_seen("complete", attempt["execution_id"], BOOT_S)
    report = {
        "fresh": {"p50": round(percentile(fresh_ages, 50), 1), "p95": round(percentile(fresh_ages, 95), 1), "max": round(max(fresh_ages), 1)},
        "warm": {"p50": round(percentile(warm_ages, 50), 1), "p95": round(percentile(warm_ages, 95), 1), "max": round(max(warm_ages), 1)},
    }
    print(f"queue age (ms): fresh runner {report['fresh']}; idle runner of the athanor {report['warm']}", flush=True)
    expect(report["fresh"]["p95"] <= 1_000, f"fresh-runner acquisition p95 is {report['fresh']['p95']} ms (at most 1000)", report)
    return report


def main(image):
    prerequisites(image)
    plane = ControlPlane(secrets.token_bytes(32), SERVICE).serve()
    stack = Stack("cyfr-locus-runtime-runners", image, plane)
    stack.runner_count = RUNNERS
    try:
        stack.up()
        print(f"the service runs boot {stack.boot} with {RUNNERS} runners and a warm floor of {FLOOR_RUNNERS}, watchdog grace {stack.watchdog_grace_ms} ms, release grace {stack.release_grace_ms} ms", flush=True)
        test_process_model(stack)
        memory.test_pool_report(stack, plane)
        test_runner_has_no_route(stack, plane)
        test_pinned_egress(stack, plane)
        test_attached_fetch(stack, plane)
        test_shipped_model_attached_request(stack, plane)
        test_relay_window(stack, plane)
        test_service_bound(stack, plane)
        test_spinning_guest_killed_at_bound(stack, plane)
        test_sibling_survives(stack, plane)
        test_runner_processors(stack, plane, 1)
        test_tainted_never_reassigned(stack, plane)
        test_abandoned_stream(stack, plane)
        test_late_child_refused(stack, plane)
        test_control_plane_cut(stack, plane)
        test_service_death(stack, plane)
        measure_acquisition(stack, plane)
        # The processors case again, the service recreated with two for
        # each runner.
        stack.runner_processors = 2
        stack.up()
        test_runner_processors(stack, plane, 2)
        # The bound case's runner is bounded at half of a pool's work sized
        # for it: the service is recreated with that work, at the default
        # processors.
        stack.runner_processors = None
        stack.work_bytes = memory.WORK
        stack.up()
        memory.test_runner_bound(stack, plane)
        # The runners spawned behind the last starts are processes still starting.
        settled = {}
        wait_until(lambda: fresh_runners_booted(stack, settled, settle_s=6.0), BOOT_S, "the pool to settle", interval=0.5)
        share = stack.cpu_share(2.0)
        expect(share <= 0.25, f"the container's CPU is flat at the end ({share:.2f} of a CPU over 2 s)", share)
    finally:
        stack.down()
    try:
        memory.test_bound_unavailable(image, plane)
    finally:
        plane.stop()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
