#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The Locus image ends its runners as the contract says, run as
docker-compose.yml's locus service against a scripted control plane, which
is a home that keeps a stream to it.

The service runs as compose runs it: it has as many runners at once as
the pool's memory admits, each under one of the image's pooled uids.

Each case is observed three ways, and each is asserted on its own: what
the service detected and when (its status counts, its reports, the
runner's own host calls), what the control plane recorded as settled (the
attempt's close, or its absence), and what the operating system shows
inside the container (the runner's process gone, its uid free, its home
scrubbed, the runtime's CPU flat).

- A spinning reagent assigned with a short deadline is stopped at the
  bound: the runner closes its attempt, the service retires the runner,
  its process gone within the watch's and the release's grace, and CPU
  stays flat afterwards. The runner stopped the guest, so its completion
  is unclean, and the service reports it once, as it reports every
  unclean completion, naming the attempt the runner had already closed.
- A sibling subtree in another runner completes while the first is
  killed, and its runner survives; its clean completion is reported to
  no one.
- Nine runs started at once are each given a runner: every start is
  taken, and the nine hold nine uids together, each held at its attach,
  before each is let complete.
- A runner has the processors the keeper gives each
  (`LOCUS_RUNTIME_RUNNER_PROCESSORS`): at the default of one and with the
  service recreated at two, a run's two spinning children run in one
  runner whose group's cpu.max and runtime workers are that many, and its
  group's processor time over a window of their run, as a share of one
  processor over the window's own wall time, is at most one processor's at
  one and more than 1.5 at two, which children that never run at once
  cannot reach; a red prints this machine's load and processors.
- Killing the runtime role ends every runner with it (cyfr-locus retires
  every spawn when its role's process dies), the keeper starts the runtime
  role again alone in the same container, and the new boot inherits
  nothing.
- With the control plane gone for a few seconds, a run goes on: its stream
  is made again as the same opening, whose welcome names the attempt, and
  the runner's end is reported over it.
- With the control plane gone for good, a running attempt keeps running to
  its deadline and settles there: the runner stops, is retired, and the
  service holds its report for as long as it may wait for its home, then
  gives it up; nothing of it reaches the control plane when it returns.
- The home's file removed from Locus's folder, its stream is ended within
  seconds and everything it runs with it, and its hello is refused as that
  of a home nobody knows, until it has a file again.
- No packet of Locus's reaches the home: a stand-in at the home's address
  on the island (docker-compose.yml's) hears nothing of what the runtime
  role and the container's own processes send it, each refused at once,
  while a container beside it is heard and answered; the stand-in itself
  reaches the runtime's port, where it has a home's connection.
- A child CYFR admits late, after its parent's runner was killed, never
  runs: nothing under its keys reaches the control plane and the service
  never ran it.
- An abandoned stream (the control plane stops answering `push_deltas`)
  posts each emit once and never again, since CYFR may have pushed it,
  and the runner answers each uncertain; the runner is tainted and ended
  after the attempt closes, and its completion, unclean for the calls
  that ended uncertain, is reported once, naming the closed attempt.
- A tainted runner is counted, never reassigned, and its process is gone
  before the next assignment for its athanor takes a fresh one.
- Taking a fresh runner from the pool is quick: its queue age, from the
  start request to the runner's attach, has a p95 of at most one second.
- Every runner runs in a memory group of its own at a runner's bound, half
  of the pool's work (the service recreated with a work sized for the
  case), and a run whose children, each within the memory the engine
  lets it have, hold more than the bound together in its runner ends with
  that runner there, the sibling, the runtime role and the container
  untouched; without the `writable-cgroups=true` security option no runner
  starts at all (memory.py, whose cases these are). The runtime's report
  to its home holds its runners alone (memory.py's `pool`).
- A runner has no route: from inside its network namespace a connect to
  the host gateway fails as unreachable, while from the container's own
  namespace the same dial finds a route. Every host call and every fetch
  of a runner leaves through its relay (fd 4, the keeper's stream 5), and
  the service verifies, posts and connects for it.
- A reagent's outbound request connects only where the control plane
  pinned it (`egress_pin`): the shipped http reagent's `api#fetch`, under
  an authority whose egress edge admits the `.test` hosts below, fetches a
  URL whose
  host resolves nowhere, pinned to the host gateway, and reaches the
  harness's own listener, the only address there is, through the relay:
  the service took the rate for it (`take_rate`, which the runner never
  calls itself) and opened the one connection; a pin refused as `denied`
  or `metadata` reaches the reagent as the runner's refusal, which it
  answers as its `refused` failure, and one answered `resolution` as the
  network's failure, its `failed`; none opens a connection. A
  stream and a redirect's next hop across origin are not driven here,
  since no shipped reagent makes either to a URL a test chooses: the runner's own tests cover them
  (`apps/locus/runner/tests/runner/requests.rs`).
- A reagent's request naming a connection is made by the control plane,
  never by the runner or the service: the test reagent (tests/wasm/probe)
  makes one fetch op naming the connection `api_key`; the service posts it
  as the `attached_fetch` host call, asking for no pin and taking no rate,
  and relays the plane's sealed frames unopened; the harness's listener
  receives the request with the value attached by the plane's rule, and
  the reagent reads the listener's answer. The same request adding an
  `Authorization` header is refused by its shape in the runner and never
  posted. The probe's secret ops, under the same authority, whose need
  declares `PROBE_KEY` for the plane to attach and never hand over, read
  each field through the `secret_get` host call under a number of its own
  and are refused there as CYFR refuses them (`PROBE_KEY`
  `disclosure_refused`, a field no need declares `secret_denied`); a name
  that is no field name is refused by the runner unasked; the runner
  reports no refusal of its own. Nothing the plane recorded carries the
  value.
- The shipped model reagents name their connection as shipped
  (`shipped_model_attached_request`): openai and openrouter, each run as
  its seed artifact under its manifest's egress, list their models and ask
  for a chat (`model:chat/chat@1.0.0#models` and `#chat`). Every request
  reaches the plane as one `attached_fetch` naming the connection
  `api_key`, at its provider's URL, with the purpose `fetch`, the one a
  runner names, and no credential header; the plane attaches the value by
  the manifest's own rule and answers sealed frames, and the reagent reads
  them into its interface's result: the listing, or the provider's refusal
  declined. A shipped reagent names its provider's HTTPS
  origin, whose port no unprivileged listener can take, so the plane
  makes these requests to the harness's provider stand-in over plain
  HTTP, the URL's host kept for `Host`; the request the service posted is
  recorded as it came. The shipped artifact runs against the scripted
  host here; CYFR's own attachment of a shipped artifact's request to a
  provider is not composed in this suite or any other.
- An answer body larger than one credit window of the relay
  (runner_relay.json's `initial_credit`) completes: the http reagent's
  `api#links`
  of a page past the window, under an authority whose limits admit it,
  finds the link at its very end. A fetch naming a pin the control plane
  never granted is refused by the service's end of the relay; no process
  but the runner's own holds a runner's relay, so no reagent can
  send one, and the Go runtime's `TestAPinServesOneFetch` covers it.
- What the runtime service holds of its homes' answers and fetches is a piece
  for each runner and a head for each fetch (`service_bound`), with two homes at
  work: each has four runs at the four fetches a run may have in flight, whose
  answers' heads, HEAD_BYTES long, came and nothing after them; and six children of a run of the probe, in its runner, that
  ask for their artifacts, which its plane holds until all twelve have asked,
  then answers at once with a refusal of some 4.9 MB each, while another runner
  reads a page past one credit window. The service's memory group, read from inside
  the container as fast as a shell reads a file, holds at most
  `service_allowance()` more than before any of it, computed from the role table
  as stack.py reads it and printed beside what it held whether it holds or not.
  Each runner's relay, a process of its own in that group, holds no more than
  the pool is charged for it. All that the role's process holds with every runner
  there can be at every call and every fetch it may have open, each named
  (`at_the_fullest`), fits what Go keeps the process to, and that and the kernel's
  part and what the role has beside its process fit the memory that the other
  roles' counts leave it (`services_leave`); all the services' groups together stay within that memory,
  and the container's own group holds nothing that is in neither theirs nor the
  pool's; no out-of-memory event is counted in any of them, and the
  runtime role and container are untouched; each refusal reaches its runner,
  which asks once more and is answered; every child, their parent and the
  page's reader complete, the page read to its very end.

Usage: tests/locus-runtime-image/runners.py IMAGE
"""

import base64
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
from control_plane import DROP, RESERVED_HEADERS, ZERO_AUTHORITY, ControlPlane, Raw, secret_answer  # noqa: E402
from stack import (  # noqa: E402
    KEEPER_CAPS, POOL_FIRST, POOL_LAST, PORT, RELEASE, ROLE, ROLES, ROOT, SERVICE, SERVICE_UID, SERVICE_USER, Stack,
    StatusSampler, expect, run, wait_until,
)
import imagesuite  # noqa: E402
from imagesuite import FLOOR_RUNNERS, kill_role, read_output, required, run_name, self_role  # noqa: E402

FIXTURES = {
    "spin": os.path.join(ROOT, "tests", "wasm", "spin.wasm"),
    "echo": memory.ECHO,
    "stub": os.path.join(ROOT, "tests", "wasm", "step_stub", "step_stub.wasm"),
    "probe": memory.PROBE,
    "web": os.path.join(ROOT, "seed", "entries", "local", "r", "http", "2.0.4", "reagent.wasm"),
}
REFS = {
    "spin": "r:local.spin:0.1.0",
    "echo": memory.ECHO_REF,
    "stub": "r:local.step-stub:0.1.0",
    "probe": memory.PROBE_REF,
    "web": "r:local.http:2.0.4",
}
# The spinning reagent's call: its `compute` never returns.
SPIN = {"function": "compute", "args": {"input": "spin"}}


def web(function, url):
    """The call document of the http reagent's `api#<function>` of `url`, every other parameter left out."""
    return {"function": f"api#{function}", "args": {"url": url}}


def fetch_op(url, headers=(), method="get", body=b"", connection=None):
    """The probe's fetch op: one request through `cyfr:host/http`, its body read whole and its end awaited
    (tests/wasm/probe/wit/probe.wit's `fetch`, in its JSON form: headers as pairs, the body padded base64)."""
    return {"fetch": {"method": method, "url": url, "headers": [[name, value] for name, value in headers],
                      "body": base64.b64encode(body).decode(), "fill": 0, "connection": connection, "end": True}}


def child_op(reference, call):
    """The probe's child op: a child run of `reference` for the call document `call` (cyfr:host/invoke's `child`,
    its args a JSON text)."""
    return {"child": {"reference": reference, "function": call["function"], "args": json.dumps(call["args"])}}


def in_turn(ops):
    return memory.call("in-turn", {"ops": ops})


def together(ops):
    return memory.call("together", {"ops": ops})


def refused(kind, message):
    """An op's result refused by the runner: cyfr:host/types' `error` in its JSON form, inside the result's err."""
    return {"err": {"refused": {"kind": kind, "message": message, "remediation": None}}}


# The hosts the egress case's reagent asks for. `.test` names resolve
# nowhere, so a connection to one reaches only the address pinned for it.
EGRESS_HOSTS = {"fetch": "origin.test", "denied": "private.test", "metadata": "metadata.test", "resolution": "nothing.test"}
# The authority of the egress case: the zero authority with an egress edge
# admitting exactly those hosts over plain HTTP GET, so the engine's own
# edge checks pass and every decision left is the pin's.
EGRESS_AUTHORITY = {
    **ZERO_AUTHORITY,
    "resources": {"egress": {"domains": sorted(EGRESS_HOSTS.values()), "methods": ["GET"], "schemes": ["http"]}},
}
with open(os.path.join(ROOT, "contracts", "vectors", "runner_relay.json")) as _relay:
    # One credit window of the runner's relay: the service sends no more of a
    # fetch's answer than the runner granted.
    _bounds = json.load(_relay)
    WINDOW_BYTES = _bounds["initial_credit"]
    # The most of an answer that a runner is handed at once.
    PIECE_BYTES = _bounds["max_piece_bytes"]
    # The fetches and the host calls a runner may have open at once, of all its runs.
    MAX_FETCHES = _bounds["max_fetches"]
    # The places of a runner's fetches that have a connection, and what one has over http and over https.
    PLACES, PLAIN, SECURED = (_bounds["connection_places"][_of] for _of in ("all", "plain", "secured"))
    MAX_CALLS = _bounds["max_calls"]
# The fetches one run may have in flight (apps/locus/runner/src/budget.rs, FETCHES).
RUN_FETCHES = 4
# The window case's page: past one window, its one link at its very end,
# within the http reagent's own cap on a body it keeps (5 MiB).
WINDOW_PAGE_BYTES = WINDOW_BYTES + 1_500_000
with open(os.path.join(ROOT, "contracts", "vectors", "authority_wire.json")) as _authority:
    # The zero limits as the vectors read them of the zero
    # authority: a bound node's limits carry exactly their members, which
    # the worker service refuses a start for missing or adding one.
    ZERO_LIMITS = next(case["limits"] for case in json.load(_authority)["read"] if case["authority"] == ZERO_AUTHORITY)
# The authority of the window case: the egress edge above, bound at the
# reagent's node, keyed by its reference, whose limits admit an answer of
# three windows.
WINDOW_NODE = REFS["web"].rsplit(":", 1)[0]
WINDOW_AUTHORITY = {
    **EGRESS_AUTHORITY,
    "cursor": {"bound": WINDOW_NODE},
    "chain": [WINDOW_NODE],
    "policy": {"canonical": "jcs-1", "nodes": {WINDOW_NODE: {"edges": {}, "limits": {
        **ZERO_LIMITS, "max_memory_bytes": 134_217_728, "max_response_size": 3 * WINDOW_BYTES}}}},
}
# The authority of the runs whose fetches wait open: the egress edge above,
# bound at the probe.
OPEN_NODE = REFS["probe"].rsplit(":", 1)[0]
OPEN_AUTHORITY = {
    **EGRESS_AUTHORITY,
    "cursor": {"bound": OPEN_NODE},
    "chain": [OPEN_NODE],
    "policy": {"canonical": "jcs-1", "nodes": {OPEN_NODE: {"edges": {}, "limits": {
        **ZERO_LIMITS, "timeout": "5m", "max_memory_bytes": 67_108_864, "max_response_size": WINDOW_BYTES}}}},
}
# The attached case: the connection `api_key`, which the plane attaches as
# a bearer token to requests for the egress case's fetch host, and the
# authority of its runs: that host's egress, and the need `api_key`
# declaring `PROBE_KEY`, which CYFR attaches and never hands over.
ATTACHED_HOST = EGRESS_HOSTS["fetch"]
ATTACHED_RULE = {"in": "header", "name": "Authorization", "template": "Bearer {value}"}
ATTACHED_AUTHORITY = {
    **ZERO_AUTHORITY,
    "resources": {
        "egress": {"domains": [ATTACHED_HOST], "methods": ["GET"], "schemes": ["http"]},
        "needs": {"api_key": {"provider": ATTACHED_HOST, "fields": ["PROBE_KEY"], "attach": ATTACHED_RULE}},
    },
}
# The runner's refusal of an attached request carrying a credential header
# (apps/locus/runner/src/words.rs, CREDENTIAL_HEADER).
CREDENTIAL_HEADER_REFUSED = refused("credential_header_refused",
                                    "A request that names a connection carries no credential header.")
# The runner's refusal of a secret read by a name that is no field name,
# never posted (its secrets.rs; words.rs, FIELD_NAME).
FIELD_NAME_REFUSED = refused("invalid_request", "A field's name is 1 to 256 bytes with no control character")
# The shipped model reagents, each run as its seed artifact: the seed refs
# this suite names.
SHIPPED_MODELS = {"openai": "2.1.0", "openrouter": "2.1.0"}
SHIPPED = {name: os.path.join(ROOT, "seed", "entries", "local", "r", name, version)
           for name, version in SHIPPED_MODELS.items()}
SHIPPED_MANIFESTS = {}
# The interface both export (seed/entries/local/r/openai/2.1.0/src/wit/chat.wit).
MODEL_CHAT = "model:chat/chat@1.0.0"
# The model a shipped reagent's chat names, and the paths its `models` and
# its `chat` ask its provider for.
SHIPPED_MODEL = "scripted-model"
SHIPPED_PATHS = {
    "openai": ("/v1/models", "/v1/responses"),
    "openrouter": ("/api/v1/models", "/api/v1/chat/completions"),
}


def chat_request(model):
    """The args of model:chat's `chat`: a request of one user message, in its JSON form."""
    return {"request": {"model": model, "messages": [{"role": "user", "content": [{"text": "hello"}]}]}}


# The step stub's chat, and its answer: four text deltas, its usage and its
# stop on its stream, and one text block
# (tests/wasm/step_stub/src/lib.rs).
STUB_CHAT = {"function": f"{MODEL_CHAT}#chat", "args": chat_request("step-stub")}
STUB_ANSWER = {"ok": {"model": "step-stub", "content": [{"text": "The stub answers at once."}], "stop-reason": "end-turn",
                      "usage": {"input-tokens": 1, "output-tokens": 4, "cache-read-tokens": 0, "cache-write-tokens": 0}}}
# The step stub's events in the order its chat emits them: four text deltas, its usage and its stop.
STUB_EVENTS = ["text.delta"] * 4 + ["usage", "stop"]
# A runner's first attach, bounded for a loaded host.
BOOT_S = 60
# The runtime role's own memory, by the role table, as the Go service reads it.
MEMORY = ROLE["memory"]
# Go's heap may grow to twice what is live before a collection (its default, GOGC=100),
# as long as the process is well under what Go keeps it to (MEMORY's go_bytes).
GO_HEAP_GROWTH = 2
# The service-bound case's measured slack, 15 MiB.
SERVICE_SLACK = 15 * 1024 * 1024
# What an open fetch holds of the service: what it reads ahead, its answer's head at the
# most, as it lies in memory once it is read (upstream.go, headConn), and what its connection reads and writes of heads, its request without what it
# sends, and its connection, 22,583 bytes measured; and its goroutines' stacks, 27,136 measured.
FETCH_BYTES = MEMORY["fetch_read_bytes"] + MEMORY["fetch_head_bytes"] + 23 * 1024
FETCH_STACKS = 28 * 1024
# What TLS holds of a fetch over https beside that at the most (secured.go, tlsHolds), and
# what an attached fetch holds, which has no connection here, 14 kB measured.
TLS_BYTES = 96 * 1024
ATTACHED_BYTES = 15 * 1024
# What one of those places stands for, beside what an attached fetch holds (fetch.go, places).
PLACE_BYTES = 24 * 1024
# The room of the handshakes that are under way, of all homes (secured.go, handshakesRoom).
HANDSHAKES = 10 * 1280 * 1024
# What the first of them leaves for all: the certificates of the authorities the role trusts, 216 kB
# measured, and the tables that Go's cryptography makes once, 270 kB.
FIRST_HANDSHAKE = 512 * 1024
# What the piece a runner is handed holds: its bytes, their base64 in its frame, and
# the frame as the keeper's client writes it.
PIECE_HELD = PIECE_BYTES + 2 * (PIECE_BYTES * 4 // 3 + 1024)
# What a call holds, of those a runner may have open: its request while that is small and
# then what the service reads of its answer (apps/locus/keeper/internal/runtime:
# smallRequest, pinAnswer), and what it has beside it, 3 kB and a stack, measured.
CALL_BYTES = 4 * 1024 + 3 * 1024
CALL_STACK = 4 * 1024
# What the documents hold that the service reads at once, each of at most so many values
# (relay.go, readsAtOnce; hostapi's MaxValues), a value 94 to 114 bytes measured.
READING = 2 * 4096 * 128
# What a runner's connection holds: a frame that comes, and one that its owner has not done
# with (frame.go, OwnPayload); and its line that has not ended, at the longest, and what a
# growing buffer has beyond it (handle.go, runnerLine).
CONNECTION_BYTES = 2 * (16 * 1024 + 5)
LINE_BYTES = 64 * 1024 + 20 * 1024
# The places of homes' questions, of all homes together (asks.go): the starts that wait for
# a runner, the kills, and what waits for its room. A start that has its runner is of that
# one's part of the rest, some 3 MB: it has no call and no fetch open before its work.
QUESTION_PLACES = 4 * (1024 + 16) * 1024 + 4 * 96 * 9 * 1024 + 4 * 16 * 16 * 1024
# What the kernel may keep of a fetch's answer that nobody took, twice what it is asked for:
# FAR_AT_ONCE of all fetches have the more (fetch.go: farBytes, nearBytes, farAtOnce).
FAR_BYTES, NEAR_BYTES, FAR_AT_ONCE = 2 * 128 * 1024, 2 * 32 * 1024, 16
# What those few read their answers with, and ahead (fetch.go, farBuffer and farReads).
FAR_READS = (256 + 64) * 1024
# What a home's stream may hold unread for each runner it has here: what every exchange
# has at first, and what is lent beside (opening.go, lentEach).
with open(os.path.join(ROOT, "contracts", "vectors", "locus_stream.json")) as _stream:
    UNREAD_BYTES = (MAX_CALLS + MAX_FETCHES) * json.load(_stream)["bounds"]["exchange_first"] + 192 * 1024
# What the role may have beside what Go counts of its process: the two processes that
# start it (the keeper's stage), the kernel's own of its group, and the program's file.
BESIDE_GO = 11 * 1024 * 1024
# How long the head is of each answer that waits.
HEAD_BYTES = 24 * 1024
# What the pool is charged for each runner's relay, a process of the keeper's program
# with next to nothing to hold, which lives in the group of the role's services.
RELAY_BYTES = imagesuite.RELAY_BYTES
# The runners of each home whose fetches wait open.
WAITING_RUNS = 4
# The service-bound case's burst: the children of one run of each home, in its
# runner, each answered at once for its artifact with REFUSAL_BYTES, most
# of the largest a host call's answer may be (host_api.json's max_answer_bytes).
BURST_CHILDREN = 6
REFUSAL_BYTES = 4_900_000
# cyfr-locus gives every spawn a second when its client dies (lostGrace).
LOST_GRACE_S = 1.0
# What the container's own group may hold that neither its services' nor its pool's has: the
# kernel's own of the groups, and the keeper's first pages.
ROOT_BESIDE = 32 * 1024 * 1024
# The runners the service may have at once, the image's whole range.
RUNNERS = POOL_LAST - POOL_FIRST + 1
# The runs the many-runners case starts at once.
AT_ONCE = 9

WASM = {}


def sockets(fetches):
    """What the kernel may keep for `fetches` fetches of what nobody took of their answers."""
    far = min(fetches, FAR_AT_ONCE)
    return far * FAR_BYTES + (fetches - far) * NEAR_BYTES


def service_allowance(fetches, runners, relays):
    """What the service's group may hold over its idle use with `fetches` fetches open, `runners` runners that ask
    and are answered, and `relays` runners' relays more than it had.

    A service that held the answers whole would hold twelve of them here, over 130 MB alone."""
    live = (MEMORY["bodies"] + runners * (PIECE_HELD + MAX_CALLS * CALL_BYTES + UNREAD_BYTES)
            + fetches * FETCH_BYTES + min(fetches, FAR_AT_ONCE) * FAR_READS)
    return (GO_HEAP_GROWTH * live + fetches * FETCH_STACKS + runners * MAX_CALLS * CALL_STACK + sockets(fetches)
            + SERVICE_SLACK + relays * RELAY_BYTES)


def at_the_fullest(idle):
    """All that Go holds of the role's process with every runner there can be at every call and fetch it may have, each
    at its most and none of it taken, `idle` being what a role that served nobody yet has."""
    plain = FETCH_BYTES + FETCH_STACKS
    expect(plain <= ATTACHED_BYTES + PLAIN * PLACE_BYTES and plain + TLS_BYTES <= ATTACHED_BYTES + SECURED * PLACE_BYTES,
           "a fetch holds no more than its places stand for", {"plain": plain, "tls": TLS_BYTES})
    fetches = PLACES * PLACE_BYTES + MAX_FETCHES * ATTACHED_BYTES
    return {
        "the pieces its runners are handed": RUNNERS * PIECE_HELD,
        "their calls": RUNNERS * MAX_CALLS * (CALL_BYTES + CALL_STACK),
        "their fetches": RUNNERS * fetches + FAR_AT_ONCE * FAR_READS,
        "the handshakes of their servers": HANDSHAKES,
        "what the first of those leaves": FIRST_HANDSHAKE,
        "what they ask, on its way": MEMORY["bodies"],
        "their homes' streams, unread": RUNNERS * UNREAD_BYTES,
        "what comes of them, and their lines that have not ended": RUNNERS * (CONNECTION_BYTES + LINE_BYTES),
        "their homes' questions": QUESTION_PLACES,
        "what is being read": READING,
        "the role idle": idle,
    }


def group_holds(stack):
    """What the service's group holds by whose it is, in bytes: what the role's process and each runner's relay have for
    themselves (RssAnon), and beside them what its other processes have, the kernel's own and the program's file."""
    script = f"""
      while read -r p; do
        c="$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null)"
        case "$c" in *' relay '*) k=relay ;; *) k=beside ;; esac
        [ "$p" = "{stack.service_pid()}" ] && k=role
        awk -v k=$k '/^RssAnon:/ {{print k, $2 * 1024}}' /proc/$p/status 2>/dev/null
      done < {memory.KEEPER_GROUP}/cgroup.procs
      awk '$1 == "file" || $1 == "kernel" {{print "beside", $2}}' {memory.KEEPER_GROUP}/memory.stat"""
    held = {"role": [], "relay": [], "beside": []}
    for line in read_output(stack.exec(script), "the service's processes' own memory").splitlines():
        whose, count = line.split()
        held[whose].append(int(count))
    expect(len(held["role"]) == 1, "the role's process is in its service's group", held)
    return {"role": held["role"][0], "relays": held["relay"], "beside": sum(held["beside"])}


def services_leave():
    """What docker-compose.yml keeps for Locus's own services (LOCUS_SERVICE_BYTES), and what of it is the runtime
    role's: all that the other roles' counts, full at once and their heaps grown to twice that, do not take."""
    with open(imagesuite.COMPOSE_FILE, encoding="utf-8") as compose:
        found = re.findall(r"LOCUS_SERVICE_BYTES=\$\{LOCUS_SERVICE_BYTES:-([0-9]+)\}", compose.read())
    expect(len(found) == 1, f"{imagesuite.COMPOSE_FILE} gives the services' memory one default", found)
    others = [role["memory"] for role in ROLES if role["name"] != ROLE["name"]]
    counted = sum(m[of] or 0 for m in others for of in ("unread", "answering", "bodies"))
    return int(found[0]), int(found[0]) - GO_HEAP_GROWTH * counted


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
        for file in ("reagent.wasm", "cyfr-manifest.json"):
            if not os.path.isfile(os.path.join(directory, file)):
                sys.exit(f"FAIL: prerequisite missing: the shipped {name} {os.path.join(directory, file)}")
        with open(os.path.join(directory, "reagent.wasm"), "rb") as f:
            WASM["shipped:" + name] = f.read()
        with open(os.path.join(directory, "cyfr-manifest.json")) as f:
            SHIPPED_MANIFESTS[name] = json.load(f)
    memory.prerequisites()
    fixtures = os.path.join(ROOT, "contracts", "vectors")
    for name in ("worker_auth.json", "host_api.json", "worker_api.json"):
        if not os.path.isfile(os.path.join(fixtures, name)):
            sys.exit(f"FAIL: prerequisite missing: {os.path.join(fixtures, name)}")
    auth.check_vectors(os.path.join(fixtures, "worker_auth.json"))
    print("ok: the control plane reproduces every vector of contracts/vectors/worker_auth.json, host_api.json "
          "(its egress_pin_cases and egress_policy_cases) and worker_api.json", flush=True)


def variant(reagent, n):
    """`reagent` with a custom section naming `n` appended: bytes of a digest of their own that run as `reagent` does.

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
    return reagent + b"\x00" + leb(len(payload)) + payload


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


def exits_of(plane, attempt):
    """The exit reports naming the attempt."""
    return [r for r in plane.seen("runner_exited") if attempt["attempt"] in r["attempts"]]


def exit_reports(plane, attempt, timeout):
    """The exit reports naming the attempt, once the first has arrived."""
    return plane.wait_for(lambda: exits_of(plane, attempt), timeout, f"an exit report naming {attempt['attempt']}")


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
    `host`, the default bridge's gateway, and no other address."""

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
                if self.path == "/open":
                    # An answer whose head came, and nothing after it yet.
                    self.send_response(200)
                    for n in range(HEAD_BYTES // 4096):
                        self.send_header(f"x-long-{n}", "h" * 4096)
                    self.send_header("content-length", "4")
                    self.end_headers()
                    self.wfile.flush()
                    origin.hold.wait(120)
                    self.wfile.write(b"ends")
                    return
                origin.hold.wait(120)
                # A page past one relay window, its one link at its very end.
                body = (b"<html><body>" + b"x" * WINDOW_PAGE_BYTES + b'<a href="/end">end</a></body></html>'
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
    listing in both shipped providers' shape, and a POST is refused 400
    with an error each provider's reagent reads back."""

    LISTING = {"data": [{"id": SHIPPED_MODEL}]}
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

    def at_port(args, call, seal_key, entry):
        parts = urllib.parse.urlsplit(args.get("url") or "")
        if parts.hostname:
            args = {**args, "url": parts._replace(scheme="http", netloc=f"{parts.hostname}:{port}").geturl()}
        return make(args, call, seal_key, entry)

    plane.attached_fetch = at_port
    return lambda: delattr(plane, "attached_fetch")


def closed_output(plane, attempt, what):
    """The run's output, its function's result in its JSON form, once its attempt closed completed:
    a reagent's own `err` completes its run as its `ok` does."""
    closes = plane.wait_for(
        lambda: [r for r in plane.seen(None, attempt["execution_id"]) if r["op"] in ("complete", "fail") and "answered" in r],
        BOOT_S, f"the {what} attempt to close")
    expect(closes[0]["op"] == "complete", f"{what}: the reagent answered, and its attempt closed completed", closes[0])
    return closes[0]["args"]["outcome"]["output"]


def window_links(url):
    """api#links' result for the window page at `url`: its one link, resolved against the page."""
    parts = urllib.parse.urlsplit(url)
    return {"ok": [{"href": f"{parts.scheme}://{parts.netloc}/end", "text": "end"}]}


def without_headers(fetched):
    """An answer read by a reagent, its headers left out: the listener's own (its date among them) are its server's."""
    return {k: v for k, v in fetched.items() if k != "headers"} if isinstance(fetched, dict) else fetched


def results(ran):
    """The results of the probe's `ran`, each op's in order, or None when the output is no `ran`."""
    return ran.get("results") if isinstance(ran, dict) and set(ran) == {"results", "millis"} else None


# ---------------------------------------------------------------------------
# The cases
# ---------------------------------------------------------------------------


def test_process_model(stack):
    procs = stack.processes()
    keeper = [p for p in procs if p["cmd"].startswith("cyfr-locus serve")]
    service = [p for p in procs if p["uids"][0] == SERVICE_UID and self_role(p["cmd"], "runtime")]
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


def beside(stack, pid, *command):
    """`command` of the image, run in process `pid`'s network namespace, which is entered from a privileged container
    sharing the service container's processes: the service's own seccomp profile denies setns, even to the observer."""
    return run("docker", "run", "--rm", *run_name(f"{stack.project}-nsenter-{secrets.token_hex(4)}"),
               "--privileged", "--pid", f"container:{stack.container}",
               "--entrypoint", "nsenter", stack.image, "-t", str(pid), "-n", *command, check=False)


def dial(stack, pid, target):
    """What a connect to `target` meets from runner `pid`'s network
    namespace, or from the container's own when `pid` is None:
    `unreachable`, `refused`, `connected` or `timeout`, and what curl said.
    It is a required reading (`imagesuite.required`): curl ran and tried the address, and
    met one of the four, a timeout by curl's own status for it (28);
    anything else, an observer that could not enter the namespace among
    it, fails the proof."""
    if pid:
        ran = beside(stack, pid, "curl", "-sv", "--max-time", "3", f"http://{target}/")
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
    runtime's own port, where the home's stream comes in, is unreachable
    from a runner too."""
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
        for target in (f"{gateway}:9", "127.0.0.1:9", f"{stack.address()}:{PORT}"):
            met, said = dial(stack, runner["pid"], target)
            expect(met == "unreachable", f"from runner uid {runner['uid']}'s namespace a connect to {target} fails: no route ({met})", said)


# A home's stand-in: it answers a connection to its port, and takes a datagram there. Before it does, its own rules count
# what it hears, passing all of it: from Locus's address, which everything Locus sends to another network leaves as, from
# an address of no container on the island, as a space's own would be, and in all.
HOME_STAND_IN = ("iptables -A INPUT -s \"$LOCUS\" -m comment --comment locus && "
                 "iptables -A INPUT ! -s \"$ISLAND\" -m comment --comment elsewhere && "
                 "iptables -A INPUT -m comment --comment all && exec node -e \""
                 "require('net').createServer((s) => s.end('home')).listen(4000, '0.0.0.0'); "
                 "require('dgram').createSocket('udp4').bind(4000, '0.0.0.0')\"")
# One datagram to the host the argument names, at the stand-in's port.
DATAGRAM = "const s = require('dgram').createSocket('udp4'); s.send('x', 4000, process.argv[1], () => s.close())"


def test_home_out_of_reach(stack):
    """A stand-in at the home's address on the island hears no packet of Locus's: neither the runtime's role process nor
    the container's own processes get one to it, and each is told so at once. A container beside it is heard, and once
    the stand-in itself dials the runtime's port it hears Locus answer, which is all it hears of it."""
    home, network = RELEASE["home_address"], f"{stack.project}_{RELEASE['network']}"
    stand_in = run("docker", "run", "--detach", *run_name(f"{stack.project}-home"), "--network", network, "--ip", home,
                   "--volume", f"{stack.folder.name}:{stack.folder.PATH}:ro", "--cap-drop", "ALL", "--cap-add", "NET_ADMIN",
                   "--user", "0", "--read-only", "--tmpfs", "/run", "-e", f"LOCUS={stack.address()}", "-e", f"ISLAND={RELEASE['subnet']}",
                   "--entrypoint", "sh", stack.image, "-c", HOME_STAND_IN).stdout.strip()

    def heard():
        """The packets the stand-in took in, by whose they are."""
        out = read_output(run("docker", "exec", stand_in, "iptables", "-nvxL", "INPUT", check=False), "what the home's stand-in heard")
        counts = {name: int(packets) for packets, name in re.findall(r"^\s*(\d+) .*/\* (\w+) \*/", out, re.M)}
        if set(counts) != {"locus", "elsewhere", "all"}:
            sys.exit(f"FAIL: the home's stand-in does not say what it hears\n{out}")
        return counts

    def neighbour(*command):
        return run("docker", "run", "--rm", *run_name(f"{stack.project}-beside-{secrets.token_hex(4)}"), "--network", network,
                   "--entrypoint", command[0], stack.image, *command[1:], check=False)

    try:
        wait_until(lambda: neighbour("curl", "-s", "--http0.9", "--max-time", "3", f"http://{home}:4000/").stdout == "home", 30,
                   "a container beside the home's stand-in to be answered by it", interval=0.5)
        before = heard()
        neighbour("node", "-e", DATAGRAM, home)
        after = heard()
        expect(before["all"] > 0 and after["all"] > before["all"],
               "a container beside the home's stand-in is heard there, by TCP and by UDP", [before, after])
        role = stack.service_pid()
        expect(role is not None, "the runtime role's process is listed, to dial from its namespace", stack.processes())
        for who, pid in (("the runtime role's namespace", role), ("the container's own namespace", None)):
            for port in (4000, 9):
                met, said = dial(stack, pid, f"{home}:{port}")
                expect(met == "unreachable", f"from {who} a connect to the home, at port {port}, is refused at once ({met})", said)
        sent = beside(stack, role, "node", "-e", DATAGRAM, home)
        expect(sent.returncode == 0, "a datagram to the home is sent from the runtime role's namespace", sent.stderr)
        time.sleep(0.5)
        after = heard()
        expect(after["locus"] == 0 and after["elsewhere"] == 0, "no packet of Locus's reached the home", after)
        checked = run("docker", "exec", stand_in, "cyfr-locus", "role-check", "runtime", f"{stack.address()}:{PORT}", check=False)
        after = heard()
        expect(checked.returncode == 0 and after["locus"] > 0 and after["elsewhere"] == 0,
               "and from the home's address the runtime's port takes a home's connection, whose answers are heard as Locus's",
               [after, checked.stdout + checked.stderr])
    finally:
        run("docker", "rm", "--force", stand_in, check=False)


def test_pinned_egress(stack, plane):
    """A reagent's outbound request goes where the control plane pinned it and
    nowhere else, and a refused pin opens no connection."""
    gateway = stack.host_gateway()
    expect(gateway is not None, f"the container reaches this machine at {gateway}", plane.host)
    origin = Origin(plane.host)
    plane.egress(EGRESS_HOSTS["fetch"], gateway)
    plane.egress(EGRESS_HOSTS["denied"], "denied")
    plane.egress(EGRESS_HOSTS["metadata"], "metadata")
    # The resolution case's host is in no row: the plane resolves it to nothing.
    # Each pin not given as the http reagent answers it: its `refused` failure,
    # or for a host that resolves nowhere its `failed` one, the runner's
    # sentence and its kind (seed/entries/local/r/http/2.0.4/src/src/lib.rs's
    # `sentence`; the runner's words.rs pin_denied, pin_metadata and
    # pin_resolution, of the URL's host).
    refusals = {
        "denied": {"refused": f"Address of {EGRESS_HOSTS['denied']} blocked: the egress policy refuses it (private_ip_blocked)"},
        "metadata": {"refused": f"metadata IP blocked (resolved from {EGRESS_HOSTS['metadata']}) (private_ip_blocked)"},
        "resolution": {"failed": f"DNS resolution failed for {EGRESS_HOSTS['resolution']} (dns_error)"},
    }
    try:
        outputs = {}
        for case, host in EGRESS_HOSTS.items():
            url = f"http://{host}:{origin.port}/{case}"
            attempt = plane.mint(stack.boot, REFS["web"], WASM["web"], web("fetch", url), "ath_egress", 30_000,
                                 authority=EGRESS_AUTHORITY)
            expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, f"a reagent fetching {url} starts")
            outputs[case] = closed_output(plane, attempt, case)
            pins = plane.seen("egress_pin", attempt["execution_id"])
            # Each pin names the call's number, the run's first guarded call.
            # A granted pin is asked for again by the relay as the request
            # leaves, a recheck under the same number, the send decided on the
            # run as it stands then; a refused one ends the fetch before any
            # send. Each ask is compared whole, as contracts/vectors/host_api.json
            # carries egress_pin's args.
            asked = {"ask_no": 1, "purpose": "fetch", "url": url}
            expected = [asked, {**asked, "recheck": True}] if case == "fetch" else [asked]
            expect([p["args"] for p in pins] == expected,
                   f"{case}: the control plane was asked to pin {url} {len(expected)} time(s), runner then relay", pins)
            if case == "fetch":
                expect(pins[0]["answered"] == "ok", f"fetch: {host} was pinned to {gateway}", plane.pins[-1:])
            else:
                expect(pins[0]["answered"] == case, f"{case}: the control plane refused the pin as {case}", pins)

        connections, requests = origin.seen()
        # api#fetch's `response`: the body padded base64, uncut.
        fetched = outputs["fetch"]
        expect(isinstance(fetched, dict) and set(fetched) == {"ok"} and without_headers(fetched["ok"]) == {
                   "status": 200, "content-type": "text/plain", "body": base64.b64encode(b"pinned").decode(), "truncated": False},
               "fetch: the reagent read the answer of the harness's listener", fetched)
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
        for case, failure in refusals.items():
            expect(outputs[case] == {"err": failure}, f"{case}: the reagent's failure is {failure}",
                   outputs[case])
    finally:
        origin.stop()


def test_attached_fetch(stack, plane):
    """A reagent's request naming a connection reaches the harness's listener
    with the value the plane attached, and nothing of the value reaches
    the runner; a credential header beside the connection is refused in the
    runner; a read of the attached field is refused as such by the control plane."""
    origin = Origin(plane.host)
    # The egress case's athanor: its idle runner runs these attempts, so the
    # case holds no runner of its own and leaves the pool's uids as the
    # cases after it find them.
    athanor = "ath_egress"
    value = "sk-attached-" + secrets.token_hex(12)
    attached = {"api_key": {"value": value, "attach": ATTACHED_RULE, "hosts": [ATTACHED_HOST]}}
    url = f"http://{ATTACHED_HOST}:{origin.port}/attached"
    # The secret reads, in turn: the field the need attaches, a field no need
    # declares, a name past the 256-byte bound on a field name, and a name
    # carrying a control byte. Each takes the run's next number. The two field
    # names cross as secret_get, each under its own number, and are refused by
    # the plane as CYFR refuses them before any question; the reagent reads
    # each refusal as it was answered. The two others are no field name,
    # refused by the runner unasked and never posted.
    names = ["PROBE_KEY", "PROBE_HIDDEN", "N" * 257, "PROBE\nKEY"]
    host_refusals = [secret_answer("disclosure_refused", "PROBE_KEY"), secret_answer("secret_denied", "PROBE_HIDDEN")]
    vault_gets = [{"args": {"ask_no": number, "field": name}, "answered": "guest_error"}
                  for number, name in enumerate(names[:2], start=1)]
    vault_results = [refused(answer["type"], answer["message"]) for answer in host_refusals] + [FIELD_NAME_REFUSED] * 2

    # The plane makes the attached request at the address the listener binds.
    upstream, plane.upstream_host = plane.upstream_host, origin.host
    try:
        attempt = plane.mint(stack.boot, REFS["probe"], WASM["probe"],
                             in_turn([fetch_op(url, [("accept", "text/plain")], connection="api_key")]), athanor, 30_000,
                             authority=ATTACHED_AUTHORITY, attached=attached)
        expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, f"a reagent naming a connection for {url} starts")
        output = closed_output(plane, attempt, "attached")
        # The probe's `fetched` of one fetch op: the body padded base64, read whole, its end awaited.
        fetched = results(output)
        expect(fetched is not None and len(fetched) == 1 and set(fetched[0]) == {"ok"} and set(fetched[0]["ok"]) == {"fetched"}
               and without_headers(fetched[0]["ok"]["fetched"]) == {
                   "status": 200, "body": base64.b64encode(b"pinned").decode(), "length": 6, "end": "ok"},
               "attached: the reagent read the listener's answer, through the plane's frames", output)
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

        hostile = plane.mint(stack.boot, REFS["probe"], WASM["probe"],
                             in_turn([fetch_op(url, [("Authorization", "Bearer guest-supplied")], connection="api_key")]),
                             athanor, 30_000, authority=ATTACHED_AUTHORITY, attached=attached)
        expect(stack.start(hostile)[1] == {"v": 5, "ok": True}, "a reagent adding an Authorization header to its connection starts")
        output = closed_output(plane, hostile, "hostile")
        expect(results(output) == [CREDENTIAL_HEADER_REFUSED] and plane.seen("attached_fetch", hostile["execution_id"]) == []
               and len(origin.seen()[1]) == 1,
               "hostile: the runner refused the request by its shape, and nothing was posted or sent", output)

        probe = plane.mint(stack.boot, REFS["probe"], WASM["probe"], in_turn([{"secret": name} for name in names]),
                           athanor, 30_000, authority=ATTACHED_AUTHORITY)
        expect(stack.start(probe)[1] == {"v": 5, "ok": True}, "a secret probe under the same authority starts")
        output = closed_output(plane, probe, "vault")
        gets = [{"args": r["args"], "answered": r.get("answered")} for r in plane.seen("secret_get", probe["execution_id"])]
        expect(gets == vault_gets,
               "vault: each field name was asked of the control plane as secret_get under its own number, and refused "
               "there; no other name was posted", gets)
        expect(results(output) == vault_results,
               "vault: the attached field was refused as attached, never handed over, the undeclared one refused, each "
               "as the control plane answered it, and each name that is no field name refused by the runner",
               results(output))
        expect(plane.seen("record_denial", probe["execution_id"]) == [],
               "vault: the runner reported no refusal of its own: CYFR records the refusals it answers",
               plane.seen("record_denial", probe["execution_id"]))

        logged = json.dumps(plane.requests, default=str)
        expect(value not in logged, "the plane's record names the connection and the URL, and never the value")
    finally:
        plane.upstream_host = upstream
        origin.stop()


def test_shipped_model_attached_request(stack, plane):
    """scenario shipped_model_attached_request: every shipped model reagent
    names its connection on each request it makes, carries no credential,
    and reads the plane's sealed frames into its interface's result."""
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
            left = manifest["caps"]["egress"]["domains"]
            # Its host is the one of the address its person may change.
            hosts = [urllib.parse.urlsplit(manifest["defaults"]["base_url"]).hostname]
            expect(left == ["{base_url}"] and need.get("hosts") == left and "attach" in need and not need.get("disclose"),
                   f"{name} {version}: its one need is attached by CYFR, to its egress hosts", need)
            host, rule = hosts[0], need["attach"]
            value = f"sk-shipped-{name}-" + secrets.token_hex(12)
            values.append(value)
            attached = {"api_key": {"value": value, "attach": rule, "hosts": hosts}}
            authority = {**ZERO_AUTHORITY,
                         "resources": {"egress": {"domains": hosts, "methods": manifest["caps"]["egress"]["methods"],
                                                  "schemes": ["https"]}}}
            ref = f"r:local.{name}:{version}"
            listing_path, chat_path = SHIPPED_PATHS[name]

            # A runner names one purpose for every attached request, `fetch`:
            # each answer is read as it arrives (the runner's http.rs, PURPOSE).
            purpose = "fetch"
            for function, call_args, method, path in (("models", {}, "GET", listing_path),
                                                      ("chat", chat_request(SHIPPED_MODEL), "POST", chat_path)):
                what = f"{name} {function}"
                before = len(provider.seen())
                attempt = plane.mint(stack.boot, ref, WASM["shipped:" + name],
                                     {"function": f"{MODEL_CHAT}#{function}", "args": call_args,
                                      "defaults": manifest["defaults"]}, athanor, 30_000,
                                     authority=authority, attached=attached)
                expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, f"{what}: {ref} starts")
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
                forbidden = [header for header, _ in args["headers"] if auth.attached_header_refusal(header, RESERVED_HEADERS)]
                expect(forbidden == [], f"{what}: the request carries no credential, routing or override header",
                       [header for header, _ in args["headers"]])
                expect(plane.seen("egress_pin", attempt["execution_id"]) == []
                       and plane.seen("take_rate", attempt["execution_id"]) == [],
                       f"{what}: no pin was asked and no rate taken for it: both are the control plane's",
                       plane.seen(None, attempt["execution_id"]))

                received = provider.seen()[before:]
                rendered = rule["template"].replace("{value}", value)
                expect(len(received) == 1 and received[0]["method"] == method and received[0]["path"] == path
                       and (rule["name"].lower(), rendered) in received[0]["headers"],
                       f"{what}: the provider received the request with the value attached by the manifest's rule",
                       [{**r, "headers": [(k, v.replace(value, "<value>")) for k, v in r["headers"]]} for r in received])

                # model:chat's results in their JSON form: `models` the listing,
                # each model by its id, its limits none; `chat` the provider's
                # 400 declined invalid-request, its body kept as serde_json
                # writes it, members sorted (the reagent's chat.rs `refusal`).
                if function == "models":
                    expect(output == {"ok": [{"id": SHIPPED_MODEL, "name": SHIPPED_MODEL, "context-window": None,
                                              "max-output-tokens": None}]},
                           f"{what}: the reagent read the frames into its interface's listing", output)
                else:
                    expect(output == {"err": {"kind": "invalid-request", "message": Provider.REFUSAL["error"]["message"],
                                              "provider": json.dumps(Provider.REFUSAL, separators=(",", ":"), sort_keys=True)}},
                           f"{what}: the reagent read the streamed frames into the provider's refusal, declined", output)

        logged = json.dumps(plane.requests, default=str)
        expect(not any(value in logged for value in values),
               "the plane's record names each connection and URL, and never a value")
    finally:
        restore()
        provider.stop()


def test_relay_window(stack, plane):
    """An answer past one credit window of the relay reaches the reagent whole."""
    gateway = stack.host_gateway()
    origin = Origin(plane.host)
    plane.egress(EGRESS_HOSTS["fetch"], gateway)
    try:
        url = f"http://{EGRESS_HOSTS['fetch']}:{origin.port}/window"
        attempt = plane.mint(stack.boot, REFS["web"], WASM["web"], web("links", url), "ath_window", 30_000,
                             authority=WINDOW_AUTHORITY)
        started = stack.start(attempt)
        expect(started[1] == {"v": 5, "ok": True}, f"a reagent reading the links of {url} starts", started)
        output = closed_output(plane, attempt, "window")
        expect(output == window_links(url),
               f"window: the reagent read all {WINDOW_PAGE_BYTES} bytes past one window of {WINDOW_BYTES}, to the link at "
               "the end", output)
        _connections, requests = origin.seen()
        expect([r["path"] for r in requests] == ["/window"], "window: the page was fetched once", requests)
    finally:
        origin.stop()


class Busy:
    """One home of the service-bound case, on its `plane`: its runs, begun a step at a time."""

    def __init__(self, stack, plane, origin, release):
        self.stack, self.plane, self.origin, self.release = stack, plane, origin, release
        self.lock = threading.Lock()
        self.children, self.asked, self.waiting = [], [], []
        # Athanors of their own, so each run's subtree runs in a fresh runner,
        # which fetches every artifact it runs.
        self.athanor = f"ath_service_bound_{secrets.token_hex(4)}"
        plane.egress(EGRESS_HOSTS["fetch"], stack.host_gateway())

    def starts(self, attempt, what):
        started = self.plane.start(attempt)
        expect(started[1] == {"v": 5, "ok": True}, f"{what} starts", started)
        return attempt

    def waits(self):
        """Its runs whose every fetch is open and waits for the rest of its answer."""
        op = fetch_op(f"http://{EGRESS_HOSTS['fetch']}:{self.origin.port}/open")
        for n in range(WAITING_RUNS):
            self.waiting.append(self.starts(self.plane.mint(
                self.stack.boot, REFS["probe"], WASM["probe"], together([op] * RUN_FETCHES), f"{self.athanor}_open_{n}",
                240_000, authority=OPEN_AUTHORITY), f"a run of {RUN_FETCHES} fetches at once"))

    # Each child's first ask for its artifact is held until every child has
    # asked, then answered with a refusal of REFUSAL_BYTES, plain, as fast
    # as the plane writes it (a sealed answer that size takes this plane's
    # own cipher longer than the call's timeout): an answer the runner's
    # client reads as lost, and asks again for, and is answered.
    def artifact(self, args, caller, entry):
        with self.lock:
            first = entry["execution_id"] not in self.asked
            self.asked.append(entry["execution_id"])
        if not first:
            return self.plane.default("fetch_artifact", args, caller)
        self.release.wait(60)
        return Raw(503, os.urandom(REFUSAL_BYTES))

    # Each child of a digest of its own, the variant of its admission's
    # number, run for the call document its admission names.
    def admit(self, args, caller, entry):
        with self.lock:
            child = self.plane.mint(self.stack.boot, REFS["echo"], variant(WASM["echo"], len(self.children) + 1),
                                    {"function": args.get("function"), "args": args.get("args")},
                                    self.parent["athanor_id"], 120_000, parent=self.parent)
            self.children.append(child)
        self.plane.script("fetch_artifact", self.artifact, child["execution_id"])
        return self.plane.child_answer(child)(args, caller, entry)

    def bursts(self):
        """Its run whose children, together, each ask for an artifact, and its reader of the page."""
        # The probe's children, together: each echo's `compute` of its own text.
        ops = [child_op(REFS["echo"], memory.echo(f"child {n}")) for n in range(1, BURST_CHILDREN + 1)]
        self.parent = self.plane.mint(self.stack.boot, REFS["probe"], WASM["probe"], together(ops), self.athanor, 120_000,
                                      authority=memory.bound_authority(REFS["probe"], BURST_CHILDREN))
        self.plane.script("admit_child", self.admit, self.parent["execution_id"])
        self.url = f"http://{EGRESS_HOSTS['fetch']}:{self.origin.port}/window"
        self.starts(self.parent, f"a run spawning {BURST_CHILDREN} children in its runner")
        self.reader = self.starts(self.plane.mint(
            self.stack.boot, REFS["web"], WASM["web"], web("links", self.url), f"{self.athanor}_web", 60_000,
            authority=WINDOW_AUTHORITY), f"a reagent reading the links of {self.url}")

    def closed(self):
        """Every run of its closed as it should."""
        runs = [self.parent, self.reader] + self.children + self.waiting
        closes = {c["execution_id"]: memory.terminal(self.plane, c["execution_id"], BOOT_S) for c in runs}
        expect(all(close["op"] == "complete" for close in closes.values()),
               "every child, the parent awaiting them all, the page's reader and every run whose fetches waited completed",
               {k: [v["op"], str((v["args"].get("outcome") or {}).get("error"))[:300],
                    len(self.plane.seen("fetch_artifact", k))] for k, v in closes.items()})
        asks = {c["execution_id"]: [r.get("answered") for r in self.plane.seen("fetch_artifact", c["execution_id"])]
                for c in self.children}
        expect(all(answers == ["raw 503", "ok"] for answers in asks.values()),
               "each child's refusal reached its runner, which asked once more, as the call's class says, and was "
               "answered: no answer was lost waiting for the service's room", asks)
        output = closes[self.reader["execution_id"]]["args"]["outcome"]["output"]
        expect(output == window_links(self.url), "the page's reader read it whole, to the link at its very end", output)
        for run_ in self.waiting:
            results = closes[run_["execution_id"]]["args"]["outcome"]["output"]["results"]
            expect(len(results) == RUN_FETCHES and all("ok" in result for result in results),
                   "every fetch that waited had the rest of its answer", results[:3])


def test_service_bound(stack, plane):
    """Two homes' host-call answers, twelve of them at once and each most of the largest there is, pass the runtime
    service a piece at a time, beside fetches whose heads came and wait: the service's group stays within
    `service_allowance()`, nothing is killed, every answer reaches its runner and every fetch completes; and the most
    the role may hold is within what the services' memory leaves it.

    The service is recreated: one that has served has freed heap for minutes, which is no part of what it holds."""
    stack.up()
    origin = Origin(plane.host)
    origin.hold.clear()
    release = threading.Event()
    beside = ControlPlane(secrets.token_bytes(32), SERVICE).serve()
    stack.folder.knows(beside.home, beside.root.hex())
    beside.join(*plane.locus)
    wait_until(lambda: beside.up is not None, BOOT_S, "the second home's stream", interval=0.1)
    homes = [Busy(stack, at, origin, release) for at in (plane, beside)]
    fetches = len(homes) * WAITING_RUNS * RUN_FETCHES
    settled = {}
    wait_until(lambda: memory.fresh_runners_booted(stack, settled), BOOT_S, "the pool to settle", interval=0.25)
    sampler = memory.GroupSampler(stack.container, memory.KEEPER_GROUP)
    try:
        container_before = memory.container_memory(stack)
        root_before = memory.root_memory(stack)
        role_before = memory.role_identity(stack)
        restarts_before = stack.container_state()["restarts"]
        fresh = group_holds(stack)
        sampler.start()
        time.sleep(1.0)
        began = time.time()
        for home in homes:
            home.waits()
        wait_until(lambda: sum(r["path"] == "/open" for r in origin.seen()[1]) == fetches, BOOT_S,
                   f"{fetches} fetches to be open", interval=0.1)
        time.sleep(1.0)
        opened = time.time()
        for home in homes:
            home.bursts()
        wait_until(lambda: all(len(home.asked) == BURST_CHILDREN for home in homes)
                   and sum(r["path"] == "/window" for r in origin.seen()[1]) == len(homes), BOOT_S,
                   "every child's artifact and each home's page to be asked for and held", interval=0.1)
        time.sleep(1.0)
        relays = group_holds(stack)["relays"]
        print(f"service bound: {len(homes)} homes' {BURST_CHILDREN} answers each of {REFUSAL_BYTES} bytes and a page of "
              f"{WINDOW_PAGE_BYTES} bytes released at once, at {plane.elapsed():.3f} s, beside {fetches} fetches that "
              f"wait", flush=True)
        release.set()
        time.sleep(3.0)  # the fetches wait while the answers come
        origin.hold.set()
        for home in homes:
            home.closed()
        time.sleep(0.5)
        services = int(imagesuite.read_output(stack.exec(f"cat {imagesuite.CGROUP}/service/memory.peak"),
                                              "the services' most").strip())
    finally:
        release.set()
        origin.hold.set()
        sampler.stop()
        origin.stop()
        beside.stop()
        stack.folder.forgets(beside.home)

    # The service's group stands throughout, so every sample of it read: an unread one could hide its peak.
    unread = [s for s in sampler.samples if s["current"] is None]
    expect(not unread, f"every sample of the service's group read ({len(unread)} of {len(sampler.samples)} did not)",
           unread[:5])
    most = {}
    for name, (since, until) in {"idle": (0, began), "waiting": (opened - 1, opened), "full": (began, float("inf"))}.items():
        uses = [s["current"] for s in sampler.samples if since <= s["t"] < until]
        expect(uses, f"the service's group was read while {name}")
        most[name] = max(uses)
    idle, peak = most["idle"], most["full"]
    expect(relays and max(relays) <= RELAY_BYTES, f"each runner's relay has at most what the pool is charged for it, {RELAY_BYTES} bytes", relays)
    # Every relay there was as the answers came is counted, but those that were there while idle: a runner that
    # was still ending then may be gone since, and only makes the line lower.
    more = max(len(relays) - len(fresh["relays"]), 0)
    allowed = service_allowance(fetches, len(homes) * (WAITING_RUNS + 2), more)
    print(f"service bound: the service's group held {memory.mib(idle)} ({idle} bytes) at its most before any run, "
          f"{most['waiting'] - idle} bytes more with {fetches} fetches open ({(most['waiting'] - idle) // fetches} each) and "
          f"{peak - idle} bytes more at its most, of the {allowed} allowed ({more} relays more among it, which hold "
          f"{max(relays)} at the most); all the services held {services} at their most", flush=True)
    expect(peak - idle <= allowed,
           f"the service's group stayed within its idle use and its allowance ({peak - idle} bytes more at its most, "
           f"of the {allowed} allowed)",
           {"idle": idle, "peak": peak, "allowance": allowed})
    # What this case cannot open, it adds up. Go keeps the process to go_bytes, which all of that fits, so nothing has
    # to grow to twice what is live; the kernel's part and what is beside Go are the role's too.
    room, left = services_leave()
    parts = at_the_fullest(fresh["role"])
    kernel = sockets(RUNNERS * MAX_FETCHES)
    print(f"service bound: with {RUNNERS} runners at {MAX_CALLS} calls and {MAX_FETCHES} fetches each the role holds "
          + ", ".join(f"{held} bytes of {what}" for what, held in parts.items())
          + f": {sum(parts.values())} of the {MEMORY['go_bytes']} that Go keeps it to; and with {kernel} in the kernel and "
          f"{BESIDE_GO} beside ({fresh['beside']} measured), {MEMORY['go_bytes'] + kernel + BESIDE_GO} of the {left} that "
          f"the other roles' counts leave it of the services' {room}. Those runners' {RUNNERS} relays, {RUNNERS * max(relays)} bytes at what they hold here, are of the "
          f"pool, which is charged {RELAY_BYTES} for each", flush=True)
    expect(sum(parts.values()) <= MEMORY["go_bytes"], "all that Go may hold at once fits what Go keeps the role to", parts)
    expect(fresh["beside"] <= BESIDE_GO, f"what the role has beside what Go counts is at most {BESIDE_GO} bytes", fresh)
    expect(MEMORY["go_bytes"] + kernel + BESIDE_GO <= left,
           "the most the role may have fits what the other roles' counts leave it of the services' memory",
           {"go": MEMORY["go_bytes"], "kernel": kernel, "beside": BESIDE_GO, "left": left})
    # The container's own group has the services' and the pool's under it, and nothing beside them.
    root = memory.root_memory(stack)
    print(f"service bound: the container's own group held {root['peak']} bytes at its most, {root['current']} now, of which its "
          f"services {root['service']}, relays among them, and its pool {root['work']}", flush=True)
    beside = root["current"] - root["service"] - root["work"]
    expect(beside <= ROOT_BESIDE, "all that the container holds is in its services' group or its pool's", root)
    expect(root["events"] == root_before["events"], "the kernel ended nothing anywhere in the container",
           {"before": root_before, "after": root})
    most = room + int(container_before["max"]) + ROOT_BESIDE
    expect(root["peak"] <= most, "the container stayed within its services' memory and its pool's at its most", {"root": root, "most": most})
    expect(services <= room, "all the services together stayed within the memory kept for them", {"most": services, "room": room})
    container_after = memory.container_memory(stack)
    # Every sample's counters read, as every sample's use must: an unread one could hide the kill.
    events = [s["events"] for s in sampler.samples]
    expect(all(events), f"every sample of the service's group read its counters ({sum(1 for e in events if not e)} of "
           f"{len(events)} did not)")
    expect(events[0] == events[-1] and container_after["events_local"] == container_before["events_local"],
           "nothing was killed: neither the service's group nor the pool's, work, counted an out-of-memory event",
           {"service": [events[0], events[-1]] if events else [], "work": [container_before, container_after]})
    expect(memory.role_identity(stack) == role_before and stack.container_state()["restarts"] == restarts_before,
           "the runtime role and its container were not touched")


def test_spinning_guest_killed_at_bound(stack, plane):
    timeout_ms = 2_000
    attempt = plane.mint(stack.boot, REFS["spin"], WASM["spin"], SPIN, "ath_spin", timeout_ms)
    code, answer = stack.start(attempt)
    expect(code == 200 and answer == {"v": 5, "ok": True}, "a spinning guest with a 2 s deadline starts", answer)
    runner = attached_runner(stack, plane, attempt)
    share = stack.cpu_share(1.0)
    expect(share >= 0.5, f"the guest spins: the runtime uses {share:.2f} of a CPU over 1 s", share)

    # Detection: the attempt's own timeout kills the reagent's call and
    # closes the attempt failed, at the deadline. It asked for nothing, so
    # what it did is known.
    fail = plane.wait_seen("fail", attempt["execution_id"], timeout_ms / 1000 + 5)[0]
    outcome = fail["args"]["outcome"]
    offset_ms = fail["at"] * 1000 - attempt["deadline"]
    # The budget is what was left of the deadline when the runner received
    # the assignment, so the sentence names a little under the timeout.
    budget = re.fullmatch(r"Execution timeout after (\d+)ms", outcome["error"])
    expect(outcome["abandoned"] is False and budget and timeout_ms - 1_000 <= int(budget.group(1)) <= timeout_ms
           and -500 <= offset_ms <= 1_500,
           f"detection: the runner closed the attempt failed ({outcome['error']}), {offset_ms:+.0f} ms from its deadline", fail)
    gone_at = wait_gone(stack, runner, stack.watchdog_grace_ms / 1000 + stack.release_grace_ms / 1000 + 4,
                        "the spinning runner's process to be gone")
    gone_ms = gone_at * 1000 - attempt["deadline"]
    bound_ms = stack.watchdog_grace_ms + stack.release_grace_ms
    expect(gone_ms <= bound_ms + 4_000,
           f"detection: the runner's process was gone {gone_ms:.0f} ms after the deadline (watchdog grace {stack.watchdog_grace_ms} ms, release grace {stack.release_grace_ms} ms)",
           gone_ms)
    wait_until(lambda: stack.runners()["busy"] == 0 and stack.runners()["tainted"] == 0, 10, "the pool to hold no busy or tainted runner")

    # Durable settlement: the close the control plane recorded is the one
    # failure, answered, and nothing completed the attempt. The runner sends
    # its completion once that failure was answered, unclean since it
    # stopped the guest, and the service reports every unclean completion
    # once (apps/locus/keeper/internal/runtime/service.go, PoolComplete):
    # one report, naming the attempt the runner had already closed.
    exit_reports(plane, attempt, 10)
    time.sleep(0.5)
    exited = [r for r in plane.seen("runner_exited") if attempt["attempt"] in r["attempts"]]
    expect(plane.seen("fail", attempt["execution_id"]) == [fail] and fail["answered"] == "ok"
           and plane.seen("complete", attempt["execution_id"]) == []
           and len(exited) == 1 and exited[0]["attempts"] == [attempt["attempt"]]
           and exited[0]["args"]["runner"] == runner["runner"] and exited[0]["answered"] == "ok"
           and exited[0]["t"] > fail["answered_t"],
           "settlement: the attempt closed failed once, and its runner's unclean completion was reported once, naming it, "
           "after its failure was answered", {"calls": plane.seen(None, attempt["execution_id"]), "reports": plane.seen("runner_exited")})
    expect(stack.attempts() == [], "settlement: the service holds no attempt", stack.attempts())

    # OS cleanup: the process, its uid, its home and its CPU.
    os_cleanup(stack, runner, "cleanup")
    share = stack.cpu_share(2.0)
    expect(share <= 0.25, f"cleanup: the runtime's CPU is flat afterwards ({share:.2f} of a CPU over 2 s)", share)
    return runner


def test_sibling_survives(stack, plane):
    # The warm floor holds one fresh runner: the spinner takes it, and the
    # sibling the runner the pool boots behind it, so the spinner's deadline
    # outlasts that boot and the sibling's its wait for it.
    spinner = plane.mint(stack.boot, REFS["spin"], WASM["spin"], SPIN, "ath_sib_spin", 15_000)
    sibling = plane.mint(stack.boot, REFS["echo"], WASM["echo"], memory.echo("alive"), "ath_sib_echo", 30_000)
    expect(stack.start(spinner)[1] == {"v": 5, "ok": True} and stack.start(sibling)[1] == {"v": 5, "ok": True},
           "a spinning guest and a sibling echo start in two runners")
    spin_runner = attached_runner(stack, plane, spinner)
    echo_runner = attached_runner(stack, plane, sibling)
    expect(spin_runner["uid"] != echo_runner["uid"], "the two subtrees run under different uids", [spin_runner, echo_runner])

    complete = plane.wait_seen("complete", sibling["execution_id"], BOOT_S)[0]
    fail = plane.wait_seen("fail", spinner["execution_id"], 20)[0]
    expect(complete["args"]["outcome"]["output"] == "alive" and complete["t"] < fail["t"] + 1,
           f"detection: the sibling completed {ms(fail['t'] - complete['t'])} ms before the spinner was killed", [complete, fail])
    wait_gone(stack, spin_runner, 10, "the spinner's process to be gone")
    expect(stack.runner_process(echo_runner["runner"]) is not None and not uid_gone(stack, echo_runner["uid"]),
           "cleanup: the sibling's runner survives the spinner's end", stack.runner_processes())
    wait_until(lambda: stack.runners()["idle"] >= 1, 10, "the sibling's runner to be idle for its athanor")
    # The spinner's runner stopped its guest, so its completion is unclean
    # and reported once; the sibling's is clean and reported to no one. The
    # plane is the suite's, holding the reports of the cases before this
    # one, so only reports naming this case's two attempts are counted.
    exit_reports(plane, spinner, 10)
    time.sleep(0.5)
    spun = [r for r in plane.seen("runner_exited") if spinner["attempt"] in r["attempts"]]
    echoed = [r for r in plane.seen("runner_exited") if sibling["attempt"] in r["attempts"]]
    expect(plane.seen("fail", spinner["execution_id"]) == [fail] and fail["answered"] == "ok"
           and plane.seen("complete", spinner["execution_id"]) == []
           and plane.seen("complete", sibling["execution_id"]) == [complete] and complete["answered"] == "ok"
           and plane.seen("fail", sibling["execution_id"]) == [],
           "settlement: the spinner closed failed once and the sibling completed once, and nothing else closed either",
           {"spinner": plane.seen(None, spinner["execution_id"]), "sibling": plane.seen(None, sibling["execution_id"])})
    expect(len(spun) == 1 and spun[0]["attempts"] == [spinner["attempt"]]
           and spun[0]["args"]["runner"] == spin_runner["runner"] and spun[0]["answered"] == "ok"
           and spun[0]["t"] > fail["answered_t"] and echoed == [],
           "settlement: the spinner's unclean completion was reported once, naming its closed attempt, and nothing "
           "reported the sibling", plane.seen("runner_exited"))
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
    """A run's two compute-bound children in one runner of `processors` (LOCUS_RUNTIME_RUNNER_PROCESSORS): its
    group's cpu.max and its runtime's workers are the processors, and its group's processor time over a window while
    both children spin, as a share of one processor over the window's own wall time, is at most one processor's at 1
    and more than TWO_PROCESSORS_LEAST at 2, which children that never run at once cannot reach."""
    label = f"{processors} processor{'s' if processors > 1 else ''}"
    athanor = f"ath_processors_{processors}_{secrets.token_hex(4)}"
    # The probe's two children, together: each the spinning reagent's `compute`.
    ops = [child_op(REFS["spin"], SPIN) for _ in (1, 2)]
    parent = plane.mint(stack.boot, REFS["probe"], WASM["probe"], together(ops), athanor, 120_000,
                        authority=memory.bound_authority(REFS["probe"], len(ops)))
    children = []
    lock = threading.Lock()

    # Each child of a digest of its own, the variant of its admission's
    # number, which its runner fetches for it.
    def admit(args, caller, entry):
        with lock:
            child = plane.mint(stack.boot, REFS["spin"], variant(WASM["spin"], len(children) + 1),
                               {"function": args.get("function"), "args": args.get("args")}, parent["athanor_id"], 120_000,
                               parent=parent)
            children.append(child)
        return plane.child_answer(child)(args, caller, entry)

    plane.script("admit_child", admit, parent["execution_id"])
    settled = {}
    wait_until(lambda: memory.fresh_runners_booted(stack, settled), BOOT_S, "the pool to settle", interval=0.25)
    fresh = {r["uid"]: memory.read_group(stack, r["uid"]) for r in stack.runner_processes()}
    expect(stack.start(parent)[1] == {"v": 5, "ok": True}, f"{label}: a run spawning two spinning children starts")
    runner = attached_runner(stack, plane, parent)
    before = fresh.get(runner["uid"])
    expect(before is not None, f"{label}: the parent's runner was a fresh one of the pool", {"runner": runner, "fresh": list(fresh)})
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

    code, answer = stack.kill(parent["execution_id"])
    expect(answer == {"v": 5, "ok": True}, f"{label}: the parent is killed while its children spin", answer)
    wait_gone(stack, runner, stack.release_grace_ms / 1000 + 10, f"{label}: the parent's runner process to be gone")
    wait_until(lambda: stack.runners()["busy"] == 0 and stack.runners()["tainted"] == 0, 10,
               f"{label}: the pool to hold no busy or tainted runner")
    os_cleanup(stack, runner, f"{label}: cleanup")


def test_runs_at_once(stack, plane):
    """AT_ONCE runs started at once are each given a runner of their own: none is refused for capacity. Each is held at
    its attach, so the AT_ONCE runners hold their uids together without using a processor, then each is let complete
    with its own answer."""
    runs = [plane.mint(stack.boot, REFS["echo"], WASM["echo"], memory.echo(f"run {i}"), f"ath_many_{i}", 30_000)
            for i in range(AT_ONCE)]
    releases = [memory.held(plane, "attach", run["execution_id"]) for run in runs]
    try:
        answers = [stack.start(run) for run in runs]
        expect(answers == [(200, {"v": 5, "ok": True})] * AT_ONCE,
               f"{AT_ONCE} runs started at once are each given a runner, none refused for capacity", answers)
        attached = [attached_runner(stack, plane, run) for run in runs]
        expect(len({runner["uid"] for runner in attached}) == AT_ONCE,
               f"the {AT_ONCE} runs hold {AT_ONCE} uids together, each held at its attach", attached)
    finally:
        for release in releases:
            release.set()
    for i, run in enumerate(runs):
        complete = plane.wait_seen("complete", run["execution_id"], BOOT_S)[0]
        expect(complete["args"]["outcome"]["output"] == f"run {i}" and complete["answered"] == "ok",
               f"run {i + 1} of {AT_ONCE} completed with its own answer once let", complete)


def test_service_death(stack, plane):
    attempt = plane.mint(stack.boot, REFS["spin"], WASM["spin"], SPIN, "ath_death", 30_000)
    expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, "a guest with a long deadline starts")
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
    expect(answer == {"v": 5, "error": "not_found"}, "settlement: the new boot never ran the old attempt (its kill is not found)", answer)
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


def test_stream_again(stack, plane):
    """The plane gone for a few seconds keeps its run, and is told of its end over the stream it makes again."""
    attempt = plane.mint(stack.boot, REFS["spin"], WASM["spin"], SPIN, "ath_again", 60_000)
    expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, "a guest with a 60 s deadline starts")
    runner = attached_runner(stack, plane, attempt)
    plane.stop()
    expect(stack.status()[0] is None, "with the control plane gone, nothing is asked of the service")
    time.sleep(3)
    t_back = plane.elapsed()
    plane.serve()
    up = plane.wait_streamed("up", 10, after=t_back)
    expect(up["said"] == {"service": SERVICE, "boot": stack.boot, "attempts": [attempt["attempt"]]},
           "back within its time, the control plane is welcomed with the attempt the service still holds", up)
    expect((stack.runner_process(runner["runner"]) or {}).get("pid") == runner["pid"], "the attempt's runner is the one that attached it",
           stack.runner_processes())
    expect(stack.kill(attempt["execution_id"])[1] == {"v": 5, "ok": True}, "the run is killed over the stream made again")
    exited = exit_reports(plane, attempt, 15)
    expect(len(exited) == 1 and exited[0]["args"]["runner"] == runner["runner"] and exited[0]["answered"] == "ok",
           "and its runner's exit is reported over it", exited)
    wait_gone(stack, runner, stack.release_grace_ms / 1000 + 10, "the killed runner's process to be gone")
    os_cleanup(stack, runner, "cleanup")


# How long a home whose file is gone may still have a stream: Locus looks for the file every 5 s, and its keeper has 4 s
# to answer.
FORGOTTEN_S = 10


def test_home_forgotten(stack, plane):
    """A home's file removed ends its live stream and all it runs, and nothing of the home is taken until it has one again."""
    attempt = plane.mint(stack.boot, REFS["spin"], WASM["spin"], SPIN, "ath_forgotten", 60_000)
    expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, "a guest with a 60 s deadline starts")
    runner = attached_runner(stack, plane, attempt)
    t_before = plane.elapsed()
    stack.folder.forgets(plane.home)
    t_removed = plane.elapsed()
    down = plane.wait_streamed("down", FORGOTTEN_S, after=t_before)
    expect(True, f"the home's file removed, its live stream was ended within {max(down['t'] - t_removed, 0):.1f} s")
    refused = plane.wait_streamed("refused", 10, after=down["t"])
    expect(refused["said"] == "unknown_home", "and its hello is refused as a home's nobody knows", refused)
    wait_gone(stack, runner, stack.release_grace_ms / 1000 + 10, "the runner of the home's run to be gone")
    os_cleanup(stack, runner, "cleanup")
    expect(exits_of(plane, attempt) == [] and plane.seen("complete", attempt["execution_id"]) == [],
           "nothing of the run reached the home once it was unknown", plane.seen("runner_exited"))
    t_known = plane.elapsed()
    stack.folder.knows(plane.home, plane.root.hex())
    up = plane.wait_streamed("up", 10, after=t_known)
    expect(up["said"] == {"service": SERVICE, "boot": stack.boot, "attempts": []},
           "with its file back, the home is welcomed and holds nothing there", up)
    again = plane.mint(stack.boot, REFS["echo"], WASM["echo"], memory.echo("known again"), "ath_forgotten", 30_000)
    expect(stack.start(again)[1] == {"v": 5, "ok": True}, "and its runs start again")
    complete = plane.wait_seen("complete", again["execution_id"], BOOT_S)[0]
    expect(complete["args"]["outcome"]["output"] == "known again", "and complete", complete)


# Why the service ends the opening of a home that was silent for as long as it may be (internal/runtime/homes.go).
SILENT = "nothing was heard of the home for too long"


def test_control_plane_cut(stack, plane):
    timeout_ms = 6_000
    attempt = plane.mint(stack.boot, REFS["spin"], WASM["spin"], SPIN, "ath_cut", timeout_ms)
    expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, "a guest with a 6 s deadline starts")
    runner = attached_runner(stack, plane, attempt)
    plane.stop()
    t_cut = plane.elapsed()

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
    # The report waits for the home's next stream until the home was silent
    # for as long as it may be: its opening is ended then, and nobody is left
    # to tell.
    ended = f"{plane.home}, opening {plane.generation}, has ended here"
    wait_until(lambda: any(ended in line and SILENT in line for line in stack.logs().splitlines()),
               30, "the service to end the opening of a home it does not hear", interval=0.5)
    expect(True, f"detection: the service held the runner's exit for its home, and ended the home's opening "
                 f"{plane.elapsed() - t_cut:.1f} s after it was last there")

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
    call = memory.echo("child 1")
    parent = plane.mint(stack.boot, REFS["probe"], WASM["probe"], in_turn([child_op(REFS["echo"], call)]), "ath_child", 30_000,
                        authority=memory.bound_authority(REFS["probe"], 1))
    child = plane.mint(stack.boot, REFS["echo"], WASM["echo"], call, "ath_child", 30_000, parent=parent)
    release = threading.Event()
    answer_child = plane.child_answer(child)

    def held(args, caller, entry):
        entry["held"] = True
        release.wait(30)
        entry["released_t"] = plane.elapsed()
        return answer_child(args, caller, entry)

    plane.script("admit_child", held, parent["execution_id"])
    expect(stack.start(parent)[1] == {"v": 5, "ok": True}, "a run that asks for one child starts")
    runner = attached_runner(stack, plane, parent)
    admit = plane.wait_seen("admit_child", parent["execution_id"], BOOT_S)[0]
    expect({k: admit["args"].get(k) for k in ("reference", "function", "args")} == {"reference": REFS["echo"], **call},
           "the parent asked the control plane to admit its child, for the call its child op names", admit)

    code, answer = stack.kill(parent["execution_id"])
    expect(answer == {"v": 5, "ok": True}, "the parent is killed while its admission is pending", answer)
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
    expect(answer == {"v": 5, "error": "not_found"}, "settlement: the service never ran the child", answer)
    expect(stack.attempts() == [], "settlement: the service holds no attempt", stack.attempts())
    os_cleanup(stack, runner, "cleanup")


def test_abandoned_stream(stack, plane):
    attempt = plane.mint(stack.boot, REFS["stub"], WASM["stub"], STUB_CHAT, "ath_stream", 30_000)
    plane.script("push_deltas", DROP, attempt["execution_id"])
    sampler = StatusSampler(stack).start()
    expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, "a streaming reagent starts, its stream answered nothing")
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
    expect(complete["answered"] == "ok" and complete["args"]["outcome"]["output"] == STUB_ANSWER,
           "settlement: the attempt closed completed with the stub's answer, its stream lost", complete)
    # Its emits ended uncertain, so the runner's completion is unclean, sent
    # once its close was answered, and the service reports it once.
    exit_reports(plane, attempt, 10)
    time.sleep(0.5)
    exited = [r for r in plane.seen("runner_exited") if attempt["attempt"] in r["attempts"]]
    expect(len(exited) == 1 and exited[0]["attempts"] == [attempt["attempt"]]
           and exited[0]["args"]["runner"] == runner["runner"] and exited[0]["t"] > complete["answered_t"]
           and stack.attempts() == [],
           "settlement: the runner's unclean completion was reported once, naming the closed attempt, after its close "
           "was answered, and the service holds none", plane.seen("runner_exited"))
    os_cleanup(stack, runner, "cleanup")

    plane.unscript("push_deltas", attempt["execution_id"])
    again = plane.mint(stack.boot, REFS["stub"], WASM["stub"], STUB_CHAT, "ath_stream", 30_000)
    expect(stack.start(again)[1] == {"v": 5, "ok": True}, "the athanor's next streaming reagent starts")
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
    attempt = plane.mint(stack.boot, REFS["spin"], WASM["spin"], SPIN, athanor, 30_000)
    expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, "a guest starts for an athanor")
    runner = attached_runner(stack, plane, attempt)
    sampler = StatusSampler(stack).start()
    t_kill = time.time()
    code, answer = stack.kill(attempt["execution_id"])
    expect(answer == {"v": 5, "ok": True}, "its root is killed", answer)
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
    expect(stack.kill(attempt["execution_id"])[1] == {"v": 5, "ok": True} and plane.seen("complete", attempt["execution_id"]) == [],
           "settlement: a second kill is ok again, and the attempt never closed", plane.seen(None, attempt["execution_id"]))

    next_attempt = plane.mint(stack.boot, REFS["echo"], WASM["echo"], memory.echo("after taint"), athanor, 10_000)
    expect(stack.start(next_attempt)[1] == {"v": 5, "ok": True}, "the athanor's next subtree starts")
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
        attempt = plane.mint(stack.boot, REFS["echo"], WASM["echo"], memory.echo(str(i)), f"ath_queue_{i}", 10_000)
        t_send = time.time()
        expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, f"queued start {i + 1}")
        attach = plane.wait_seen("attach", attempt["execution_id"], BOOT_S)[0]
        fresh_ages.append((attach["at"] - t_send) * 1000)
        print(f"queued start {i + 1}: {fresh_ages[-1]:.1f} ms", flush=True)
        plane.wait_seen("complete", attempt["execution_id"], BOOT_S)
    # The warm starts begin as the queued ones did, the last athanor's runner
    # gone and the floor's runner booted: the first takes that fresh runner,
    # and each later one finds the athanor's own idle runner, the only one.
    wait_until(lambda: fresh_runners_booted(stack, first_seen), BOOT_S, "the pool's fresh runners to have booted", interval=0.25)
    for i in range(count):
        attempt = plane.mint(stack.boot, REFS["echo"], WASM["echo"], memory.echo(str(i)), "ath_queue_warm", 10_000)
        if i:
            wait_until(lambda: stack.runners()["idle"] >= 1, 5, "the athanor's runner to be idle", interval=0.01)
        t_send = time.time()
        expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, f"warm start {i + 1}")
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
    try:
        stack.up()
        print(f"the service runs boot {stack.boot} with the image's {RUNNERS} pooled uids and a warm floor of {FLOOR_RUNNERS}, watchdog grace {stack.watchdog_grace_ms} ms, release grace {stack.release_grace_ms} ms", flush=True)
        test_process_model(stack)
        memory.test_pool_report(stack, plane)
        test_runner_has_no_route(stack, plane)
        test_home_out_of_reach(stack)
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
        test_stream_again(stack, plane)
        test_home_forgotten(stack, plane)
        test_control_plane_cut(stack, plane)
        test_runs_at_once(stack, plane)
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
        expect(share <= 0.25, f"the runtime's CPU is flat at the end ({share:.2f} of a CPU over 2 s)", share)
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
