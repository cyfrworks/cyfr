#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The backends image runs an MCP program end to end, as docker-compose.yml's locus service serving its backends role.

First driven only by requests signed as CYFR signs them (harness.py), the
MCP client speaking JSON-RPC over a session's lines as CYFR's does:

- `hello` learns the service's lifetime and pool, and `reconcile` of
  nothing keeps nothing.
- A synced owner runs at once and starts nothing; the first open starts
  the probe program, which answers MCP's handshake and its own tools/list
  over the session, and a line read again by its number is the same line.
- The program's sealed credential reaches its environment and never leaves
  the service: a result, a tool's error, a command's output, the stderr tail
  a status reports and the service's own log carry `[REDACTED]` where it
  was; a literal variable is not masked.
- A session with no line sent or read within the owner's idle period is
  ended: its process and uid gone, the program reported `idle`; the next
  call finds the session ended, opens it again (`resumed: false`) and
  initializes the program afresh under a new process.
- A released owner runs nothing, and an open for it is `unknown_owner`.

Then driven by `cyfr` itself: docker-compose.yml's cyfr service, from the
app image (CYFR_IMAGE, `cyfr:push` as the workflow builds it), beside the
same locus service, both with every setting compose gives them.
A person signed in on the server (tests/release-boot/fixture.exs) has a
canary credential, a random token, in the vault under a name this suite
owns, seeded by the release's fixture (`vault`), defines an mcp program
whose probe program reads it from the vault, under the confirmation of its
whole definition the person's own device gives (the fixture's `confirmed`),
and calls the program's tools as the console calls them (`/mcp`
dispatches declared tools only); cyfr's MCP client drives the program over
the session routes:

- entering a credential is a sensitive change: `vault.create` on the
  console, typing the canary, answers the consent signal
  `confirmation_required` and enters nothing; the scans below cover what
  it typed;
- the person's own MCP client reads the program's definition over `/mcp`
  under the API key they made (the fixture's `key`), and it carries no
  canary;
- the probe's environment holds the canary; every answer the person sees
  carries it masked;
- a session cyfr opened that no line used within the idle period
  (CYFR_LOCUS_BACKENDS_IDLE_MS, set short here) is ended, its process gone,
  and the person's next call is answered all the same: cyfr opens the
  session again and initializes the program afresh under a new process;
- after that round trip the canary appears in no call row
  (`call_logs`), no decision row (`decision_logs`, `policy_logs`) and
  neither container's log;
- the controller (`cyfr`) is killed while the service holds its owner: a
  session message signed under that owner is still served until the
  owner's lease runs out, and within the lease
  (CYFR_LOCUS_BACKENDS_LEASE_MS, set short here) the service releases it —
  no process of its program is left — and serves nothing under it again: an
  open is refused `lapsed`, or `unknown_owner` once the service has
  forgotten the owner, and still refused a lease later.

Prerequisites: harness.py's, and the app image. Usage: tests/locus-backends-image/e2e.py IMAGE
"""

import base64
import http.server
import io
import json
import os
import secrets
import socket
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.request

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import (  # noqa: E402
    ENDPOINT_ADDRESS, HERE, HOST_API_ADDRESS, MCP_VERSION, POOL_FIRST, POOL_LAST, PORT, PROBE, ROOT, ROUTES,
    RUNTIME_PORT, SERVICE, STATUSES, VERSION, Controller, Stack, eventually, expect, backend_environ, owner_of,
    post, probe, require_docker, run, wire_json,
)
import imagesuite  # noqa: E402

SECRET = "e2e-backend-secret-0123456789"
LITERAL = "debug-literal-kept"
IDLE_MS = 3_000
OWNER = owner_of("e2e")

# The idle period cyfr asks the service for: short, so an idle session
# ends within the suite's patience (V1).
CYFR_IDLE_MS = 4_000

# The app image the second half runs, as the workflow's job builds it.
CYFR_IMAGE = os.environ.get("CYFR_IMAGE") or (os.environ.get("CYFRD_IMAGE", "cyfrd:ci") if imagesuite.is_v2() else "cyfr:push")
# The lease cyfr asks for each owner (V1), and V2's fixed 30 s lease
# (crates/opus/src/programs/environment.rs LEASE_MS).
LEASE_MS = 6_000
V2_LEASE_MS = 30_000
CYFR_PORT = 4000
FIXTURE = os.path.join(ROOT, "tests", "release-boot", "fixture.exs")
V2_HELPER = os.path.join(HERE, "e2e_v2.mjs")
STANDIN = os.path.join(ROOT, "tests", "registry-stand-in", "standin.py")


def text_of(answer):
    return json.dumps(answer)


def scripted_controller(image):
    stack = Stack("locus-backends-e2e", image)
    stack.redact_in_logs(SECRET)
    try:
        stack.up()
        c = stack.controller()

        status, hello, boot = c.hello()
        expect(status == 200 and hello["boot"] == boot and hello["pool"] == {"size": POOL_LAST - POOL_FIRST + 1,
                                                                            "free": POOL_LAST - POOL_FIRST + 1},
               "hello names the service's lifetime and its whole pool free", hello)
        status, reconciled, _ = c.reconcile([])
        expect(status == 200 and reconciled["released"] == [], "a reconcile of nothing keeps nothing", reconciled)

        env = {"PROBE_SECRET": SECRET, "LOG_LEVEL": LITERAL}
        status, synced, _ = c.sync(OWNER, [probe(env=env)], idle_ms=IDLE_MS)
        expect(status == 200 and synced == {"version": VERSION, "status": "running",
                                            "programs": [{"name": "probe", "status": "idle"}]},
               "a sync of one probe program is admitted at once and starts nothing", synced)
        c.running(OWNER)
        expect(not stack.pool_processes(), "a synced program runs nothing until it is opened")

        client = c.mcp(OWNER, "probe")
        names = sorted(tool["name"] for tool in client.list_tools())
        expect("whoami" in names and "echo_env" in names and client.initializations == 1 and client.resumed is False,
               "the first open starts the program, which answers the handshake and its own tools/list", names)
        report = c.report(OWNER)
        expect(report["programs"][0]["status"] == "running" and report["programs"][0]["sessions"] == 1
               and report["e"] == OWNER["e"], "the owner runs at its version, its program running in one session",
               report)

        # A recv is idempotent: the same `after` answers the same lines.
        status, opened = c.open(OWNER, "probe", key="mcp", lifetime=c.lifetime(client.session))
        expect(status == 200 and opened["resumed"] is True and opened["session"] == client.session,
               "an open of a running session's lifetime answers it", opened)
        line = json.dumps({"jsonrpc": "2.0", "id": 900, "method": "tools/list"}, separators=(",", ":"))
        expect(c.send(OWNER, client.session, [line]) == (200, {"version": VERSION, "status": "running"}),
               "a line is sent to the running session")
        first, _after, _running = c.lines_until(OWNER, client.session, lambda lines: any('"id":900' in x for x in lines),
                                                after=client.after)
        again = c.recv(OWNER, client.session, client.after, 0)
        expect([x["text"] for x in again[1]["lines"]] == first and again[1]["dropped"] == 0,
               "a recv answers the same lines again for the same after", [first, again])
        client.after = again[1]["lines"][-1]["seq"]

        who = c.tool(OWNER, "probe__whoami")
        # The program's pid is its space's own: the container finds the
        # process by the space.
        environ = backend_environ(stack, stack.outside(who)["pid"], who["uid"])
        expect(f"PROBE_SECRET={SECRET}" in environ, "the sealed credential reaches the program's environment")

        # Every way out of the service masks it.
        echoed = c.tool(OWNER, "probe__echo_env", {"name": "PROBE_SECRET", "stderr": True})
        expect(echoed == {"value": "[REDACTED]"}, "a result carries the credential masked", echoed)
        literal = c.tool(OWNER, "probe__echo_env", {"name": "LOG_LEVEL"})
        expect(literal == {"value": LITERAL}, "a literal variable is not masked", literal)

        status, failed = c.call(OWNER, "probe__fail", {"name": "PROBE_SECRET"})
        expect(status == 200 and "error" in failed and SECRET not in text_of(failed) and "[REDACTED]" in text_of(failed),
               "a tool's error carries the credential masked", failed)

        ran = c.tool(OWNER, "probe__run", {"argv": ["/bin/sh", "-c",
                                                    'echo "$PROBE_SECRET"; echo "Bearer $PROBE_SECRET" >&2']})
        expect(SECRET not in text_of(ran) and ran["stdout"].strip() == "[REDACTED]"
               and ran["stderr"].strip() == "Bearer [REDACTED]",
               "a command's output carries the credential masked, whole and after a scheme", ran)

        program = eventually(lambda: (lambda p: p if "[REDACTED]" in p["stderr_tail"] else None)(
            c.program(OWNER)), "the stderr tail to hold the masked credential")
        expect(SECRET not in text_of(program), "a status's stderr tail carries the credential masked",
               program["stderr_tail"][-400:])

        # Idle: no line sent or read for the idle period ends the session.
        uid = who["uid"]
        idle = eventually(lambda: (lambda p: p if p["status"] == "idle" and p["sessions"] == 0 else None)(
            c.program(OWNER)), "the session to be ended idle", timeout_s=IDLE_MS / 1000 + 20)
        expect(idle["restarts"] == 0, "an idle end is no crash", idle)
        eventually(lambda: not stack.under_uid(uid), f"no process of uid {uid} once idle")
        ended = c.recv(OWNER, client.session, client.after, 0)
        expect(ended[0] == 200 and ended[1]["running"] is False, "the ended session answers running: false", ended)

        woken = c.tool(OWNER, "probe__whoami")
        # Every process of the uid ended above, so the program that answers
        # is a new one, whatever number its space gives it.
        expect(POOL_FIRST <= woken["uid"] <= POOL_LAST and client.initializations == 2 and client.resumed is False,
               "the next call opens the session again and initializes the program afresh under a new process", woken)
        expect(c.program(OWNER)["status"] == "running", "a woken program runs", c.report(OWNER))

        status, released, _ = c.release([OWNER])
        expect(status == 200 and [(o["server"], o["e"]) for o in released["released"]] == [(OWNER["server"],
                                                                                          OWNER["e"])],
               "a release names the version it released", released)
        eventually(lambda: not stack.pool_processes(), "no pooled process once released")
        status, refused = c.open(OWNER, "probe", key="after-release")
        expect(status == STATUSES["unknown_owner"] and refused == {"version": VERSION, "error": "unknown_owner"},
               "an open for a released owner is unknown_owner", refused)

        time.sleep(1)
        expect(SECRET not in stack.logs(), "the credential never reaches the service's log")
    finally:
        stack.down()


# ————— cyfr as the controller —————

# Layered over docker-compose.yml and compose.backends.yml: the cyfr
# service keeps every setting compose gives it but its image, a loopback
# port of the system's choosing, a volume of this run's own for its data
# (so nothing lands in the checkout) and the backends lease this suite
# waits out. Written here, beside the project's .env, per run.
CYFR_OVERRIDE = f"""
services:
  cyfr:
    image: ${{CYFR_IMAGE:?set CYFR_IMAGE}}
    container_name: !reset null
    pull_policy: never
    ports: !override
      - "127.0.0.1::{CYFR_PORT}"
    volumes: !override
      - cyfr-data:/app/data
    environment:
      - CYFR_LOCUS_BACKENDS_LEASE_MS={LEASE_MS}
      - CYFR_LOCUS_BACKENDS_IDLE_MS={CYFR_IDLE_MS}
volumes:
  cyfr-data: {{}}
"""


class CyfrStack(Stack):
    """Locus serving its backends role as the Stack runs it, and cyfr beside it as its controller."""

    def __init__(self, image, cyfr_image):
        super().__init__("locus-backends-cyfr", image)
        self.cyfr_image = cyfr_image
        self.override = os.path.join(self.project_dir, "compose.cyfr.yml")
        with open(self.override, "w", encoding="utf-8") as handle:
            handle.write(CYFR_OVERRIDE)
        # The deployment file `cyfr up` writes, minted for this run: cyfr
        # reads it (env_file), and compose hands the backends key to
        # Locus from it as well as from the Stack's environment.
        # A registry, its OCI host and a directory at an address this
        # deployment's egress refuses (loopback, which no private egress
        # target lists), so nothing of the run reaches cyfr.run: the
        # fixture's people are cached here alone and have no name
        # (tests/release-boot/fixture.exs `person`).
        with open(os.path.join(self.project_dir, ".env"), "w", encoding="utf-8") as handle:
            handle.write("\n".join([
                "CYFR_BROWSER=none",
                # The tunnel key's public half the first run mints, which names
                # cyfr's private address; any 32 bytes are an X25519 key.
                f"CYFR_LINK_PUBLIC={secrets.token_hex(32)}",
                f"CYFR_SECRET_KEY_BASE={secrets.token_urlsafe(48)}",
                # The keyring the first run mints: one key of 32 random bytes.
                "CYFR_CRYPTO_KEYRING=" + json.dumps(
                    {"primary": "k1", "keys": {"k1": base64.b64encode(secrets.token_bytes(32)).decode()}},
                    separators=(",", ":"),
                ),
                # The CYFR's id the first run mints: 10 random bytes in
                # lowercase base32, which the server's boot requires.
                "CYFR_INSTANCE_ID=" + base64.b32encode(secrets.token_bytes(10)).decode().lower(),
                f"CYFR_LOCUS_BACKENDS_KEY={self.key.hex()}",
                f"CYFR_LOCUS_RUNTIME_ROOT={secrets.token_hex(32)}",
                "CYFR_LOCUS_BUILDS_KEY=",
                "CYFR_CORS_ALLOWED_ORIGINS=",
                "CYFR_REGISTRY_URL=127.0.0.1:9",
                "CYFR_OCI_REGISTRY_URL=127.0.0.1:9",
                "CYFR_DIRECTORY_URL=http://127.0.0.1:9",
                "",
            ]))
        self.cyfr = None
        self.cyfr_base = None

    def env(self, **extra):
        return super().env(CYFR_IMAGE=self.cyfr_image, **extra)

    def compose(self, *args, check=True, env=None):
        files = [os.path.join(ROOT, "docker-compose.yml"), os.path.join(HERE, "compose.backends.yml"),
                 self.override]
        return run(
            "docker", "compose", "--project-name", self.project, "--project-directory", self.project_dir,
            *[arg for file in files for arg in ("-f", file)], *args,
            env=env or self.env(), check=check,
        )

    def up_both(self):
        self.up()
        self.compose("up", "--detach", "--no-build", "--no-deps", "cyfr")
        self.cyfr = self.compose("ps", "--quiet", "cyfr").stdout.strip()
        expect(self.cyfr, "compose started the cyfr container")
        address = self.compose("port", "cyfr", str(CYFR_PORT)).stdout.strip().splitlines()[0]
        self.cyfr_base = f"http://{address}"
        eventually(lambda: http_status(self.cyfr_base + "/api/health/ready") == 200,
                   "cyfr to answer /api/health/ready", timeout_s=180)

    def cyfr_logs(self):
        return imagesuite.read_output(self.compose("logs", "--no-color", "cyfr", check=False), "the cyfr app's log")

    def rpc(self, expression):
        """Evaluates `expression` in the running cyfr release (`bin/cyfr rpc`) and answers its output."""
        result = run("docker", "exec", "-u", "app", self.cyfr, "/app/bin/cyfr", "rpc", expression, check=False)
        expect(result.returncode == 0, "the release answers an rpc", result.stdout + result.stderr)
        return result.stdout

    def fixture(self, *args):
        """One command of tests/release-boot/fixture.exs, evaluated inside cyfr: its JSON answer."""
        quoted = ", ".join(json.dumps(arg) for arg in args)
        out = self.rpc(f'{{answer, _}} = Code.eval_file("/tmp/fixture.exs"); IO.puts(answer.([{quoted}]))')
        line = [x for x in out.splitlines() if x.startswith("FIXTURE=")]
        expect(line, f"the fixture answers {args[0]}", out)
        return json.loads(line[-1][len("FIXTURE="):])

    def down(self):
        if os.environ.get("CI"):
            print(self._scrub(self.cyfr_logs()))
        super().down()


def http_status(url, host=None):
    try:
        headers = {"host": host} if host else {}
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=3) as response:
            return response.status
    except urllib.error.HTTPError as error:
        return error.code
    except OSError:
        return None


class Person:
    """A person's MCP client, as the CLI speaks /mcp: stateless, their API key as its bearer, the routing headers."""

    def __init__(self, base, key):
        self.base, self.key, self.id = base, key, 0

    def call(self, tool, arguments):
        self.id += 1
        body = json.dumps({
            "jsonrpc": "2.0", "id": self.id, "method": "tools/call",
            "params": {"name": tool, "arguments": arguments, "_meta": {
                "io.modelcontextprotocol/protocolVersion": MCP_VERSION,
                "io.modelcontextprotocol/clientInfo": {"name": "locus-backends-e2e", "version": "0"},
                "io.modelcontextprotocol/clientCapabilities": {},
            }},
        }).encode()
        request = urllib.request.Request(self.base + "/mcp", data=body, method="POST", headers={
            "authorization": f"Bearer {self.key}", "content-type": "application/json",
            "accept": "application/json, text/event-stream", "mcp-protocol-version": MCP_VERSION,
            "mcp-method": "tools/call", "mcp-name": tool,
        })
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                return response.status, json.loads(response.read())
        except urllib.error.HTTPError as error:
            return error.code, json.loads(error.read() or b"null")

    def tool(self, tool, arguments):
        """A tool's answer, parsed; the suite fails on a refusal."""
        status, answer = self.call(tool, arguments)
        result = (answer or {}).get("result") if isinstance(answer, dict) else None
        if status != 200 or not result or result.get("isError"):
            sys.exit(f"FAIL: {tool} {arguments.get('action', '')}: {status} {json.dumps(answer)[:3000]}")
        text = result["content"][0]["text"]
        try:
            return json.loads(text)
        except ValueError:
            return text


def cyfr_controller(image):
    canary = f"canary-{secrets.token_hex(24)}"
    entry = f"e2e-canary-{secrets.token_hex(4)}"
    stack = CyfrStack(image, CYFR_IMAGE)
    stack.redact_in_logs(canary)
    try:
        stack.up_both()
        run("docker", "cp", FIXTURE, f"{stack.cyfr}:/tmp/fixture.exs")
        signed_in = stack.fixture("person", "locus-backends-e2e")
        expect(signed_in["athanor_id"], "a person is signed in on cyfr, in an athanor of their own", signed_in)
        made = stack.fixture("key", signed_in["token"], "locus-backends-e2e")
        expect(str(made.get("key", "")).startswith("cyfr_"), "the person makes an API key for their MCP client",
               {"name": made.get("name")})
        person = Person(stack.cyfr_base, made["key"])

        # A proxied tool is `<row>:<tool>`, which the console calls for
        # the person through the gate (/mcp dispatches declared tools only);
        # the server opted into that plane with `console`.
        def console(tool, arguments):
            return stack.fixture("console", signed_in["token"], tool, json.dumps(arguments))

        # Entering a credential needs a fresh confirmation, which the
        # console's call alone cannot give: the request is held as a pending
        # confirmation and answered with the consent signal. It types the
        # canary itself, so the scans below (the call-log and decision
        # rows, and both containers' logs) also show that a typed credential
        # held for confirmation is kept nowhere.
        held = console("vault.create", {"name": entry, "kind": "api_key",
                                 "fields": {"api_key": canary}, "destination": {"hosts": ["fixture.test"]}})
        expect("confirmation_required" in str(held.get("error", "")) and "vault.create" in str(held.get("error", ""))
               and canary not in json.dumps(held),
               "vault.create on the console alone is held for the person's confirmation", held)
        seeded = stack.fixture("vault", signed_in["token"], entry, "api_key", canary)
        expect(seeded.get("name") == entry, "the release's fixture seeds the canary's entry", seeded)
        # Adding a program asks the confirmation of its whole definition
        # (`program_definition`), which the person's own device gives.
        created = stack.fixture("confirmed", signed_in["token"], "programs.create", json.dumps({
            "name": "e2e-probe", "config": {
                "talk": "mcp",
                "console": True,
                "command": "node /probe/probe-backend.mjs",
                "env": {"PROBE_SECRET": f"vault:{entry}", "LOG_LEVEL": LITERAL},
            }}))
        print(f"created: {json.dumps(created)[:400]}", flush=True)
        expect("ok" in created, "the person adds the program under their device's confirmation", created)

        echoed = console("e2e-probe:echo_env", {"name": "PROBE_SECRET", "stderr": True})
        expect("ok" in echoed and canary not in text_of(echoed) and "[REDACTED]" in text_of(echoed),
               "the person sees the canary masked in the tool's answer", echoed)

        # The program runs on the service in the session cyfr opened.
        # A space's processes are its waiter, its init and the program, which
        # its command line names.
        def programs():
            return [p for p in stack.pool_processes() if p["cmd"].strip() == PROBE]
        processes = eventually(programs, "cyfr's session to run its program", timeout_s=60)
        environ = backend_environ(stack, processes[0]["pid"], processes[0]["uids"][0])
        expect(f"PROBE_SECRET={canary}" in environ,
               "the canary reaches the program's environment from the vault, through cyfr's seal")

        # Idle: the session cyfr opened ends when no line uses it, and the
        # person's next call wakes it: cyfr opens it again and initializes
        # the program afresh.
        eventually(lambda: not stack.pool_processes(), "cyfr's session to end idle",
                   timeout_s=CYFR_IDLE_MS / 1000 + 20)
        woken = console("e2e-probe:whoami", {})
        expect("ok" in woken and canary not in text_of(woken), "the next call through cyfr is answered after the idle "
               "end", woken)
        # No process of the pool ran once the session ended idle, so the
        # program that runs now is a new process.
        eventually(programs, "cyfr woke the program under a new process", timeout_s=60)
        failed = console("e2e-probe:fail", {"name": "PROBE_SECRET"})
        expect("[REDACTED]" in text_of(failed) and canary not in text_of(failed),
               "a tool's error through cyfr carries the masked value and no canary", failed)
        ran = console("e2e-probe:run", {"argv": ["/bin/sh", "-c", 'echo "$PROBE_SECRET"; echo "$PROBE_SECRET" >&2']})
        expect("ok" in ran and canary not in text_of(ran), "a command's output through cyfr carries no canary", ran)
        # And the person's own client over /mcp: the program's definition, read back.
        got = person.tool("programs", {"action": "get", "name": "e2e-probe"})
        expect(canary not in text_of(got), "the program's definition over /mcp carries no canary", got)

        time.sleep(1)
        rows = stack.rpc(
            '[instance] = Cyfr.Instances.open_instances(); '
            'Arca.Instance.bind(instance, fn -> '
            'for t <- ~w(call_logs decision_logs policy_logs) do '
            '%{rows: rows} = Arca.Repo.query!("SELECT * FROM #{t}"); '
            'IO.puts("TABLE #{t} #{length(rows)} " <> inspect(rows, limit: :infinity, printable_limit: :infinity)) '
            'end '
            'end)')
        counts = {line.split()[1]: int(line.split()[2]) for line in rows.splitlines() if line.startswith("TABLE ")}
        expect(counts.get("call_logs", 0) > 0 and counts.get("decision_logs", 0) > 0,
               "the round trip wrote call and decision rows", counts)
        expect(canary not in rows, "the canary is in no call row and no decision row", counts)
        expect(canary not in stack.logs(), "the canary is not in Locus's log")
        expect(canary not in stack.cyfr_logs(), "the canary is not in cyfr's log")

        # The owner as the service holds it (its athanor named under its
        # CYFR, as cyfr sends it, at the boot's generation, which the box
        # holds every owner at), read before the controller dies.
        server = json.loads([x for x in stack.rpc(
            '[instance] = Cyfr.Instances.open_instances(); '
            '%{rows: [[id, athanor, epoch]]} = Arca.Instance.bind(instance, fn -> Arca.Repo.query!('
            '"SELECT id, athanor_id, epoch FROM programs WHERE name = \'e2e-probe\'") end); '
            'g = Cyfr.HostState.generation(); '
            'IO.puts("OWNER=" <> Jason.encode!(%{server: id, athanor: Prima.Instance.Wire.encode(instance, athanor), '
            'e: epoch, g: g}))'
        ).splitlines() if x.startswith("OWNER=")][-1][len("OWNER="):])
        owner = {"athanor": server["athanor"], "server": server["server"], "e": server["e"]}
        _status, _health, boot = post(stack.base + ROUTES["health"], {"content-type": "application/json"},
                                      wire_json({"version": VERSION}))
        controller = Controller(stack.base, stack.key, generation=server["g"])
        controller.boot = boot

        # A row is one program, which cyfr names `program` on the wire
        # (`Opus.Programs.Definition.program_name/0`).
        def served():
            return controller.open(owner, "program", key=f"e2e-{secrets.token_hex(4)}")

        status, answer = served()
        expect(status == 200 and answer["resumed"] is False,
               "an open signed under cyfr's owner is served while cyfr holds it", answer)

        # The controller dies with its owner held.
        killed_at = time.monotonic()
        run("docker", "kill", stack.cyfr)
        status, answer = served()
        expect(status == 200, "the dead controller's owner is still served inside its lease", answer)

        # Released is the service's word, never an emptied pool: the open just
        # served ends at cyfr's idle period (CYFR_IDLE_MS), which can come
        # before the lease runs out. The test's controller asks the status
        # above every sequence the dead controller used.
        controller.seq = 10**12

        def released():
            report = controller.report(owner)
            return report is None or report["state"] == "draining"

        eventually(released, "the service to release the dead controller's owner",
                   timeout_s=LEASE_MS / 1000 + 10)
        released_after = time.monotonic() - killed_at
        eventually(lambda: not stack.pool_processes(), "no process of the released owner left", timeout_s=10)
        # The lease runs from the last renewal, before the kill; the
        # service's sweep ticks every second and retires the backend after.
        expect(released_after <= LEASE_MS / 1000 + 3,
               f"the owner is released once its lease runs out ({released_after:.1f}s after the kill, lease "
               f"{LEASE_MS / 1000:.0f}s, bound {LEASE_MS / 1000 + 3:.0f}s)")
        # Refused as the lease's lapse, or once the service has forgotten
        # the owner, as an owner it does not know: either way, not served.
        status, answer = served()
        expect(isinstance(answer, dict) and answer.get("error") in ("lapsed", "unknown_owner")
               and status == STATUSES[answer["error"]] and answer == {"version": VERSION, "error": answer["error"]},
               "nothing is served under the dead controller's owner once released", answer)
        time.sleep(LEASE_MS / 1000)
        status, answer = served()
        expect(isinstance(answer, dict) and answer.get("error") in ("lapsed", "unknown_owner")
               and status == STATUSES[answer["error"]] and answer == {"version": VERSION, "error": answer["error"]},
               "nor a lease later", answer)
        expect(canary not in stack.logs(), "the canary is not in Locus's log after the release")
    finally:
        stack.down()


# ————— cyfrd (V2) as the controller —————

V2_CYFRD_OVERRIDE = f"""
services:
  cyfrd:
    pull_policy: never
    restart: "no"
    ports: !override
      - "127.0.0.1::{CYFR_PORT}"
    extra_hosts:
      - "dir.test:${{GATEWAY:?set GATEWAY}}"
  teller:
    pull_policy: never
  cyfr-stand-in:
    profiles: ["never"]
"""


def pick_port(bind_addr):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind((bind_addr, 0))
        return sock.getsockname()[1]


def redact_diagnostics(value, *masked):
    text = value if isinstance(value, str) else json.dumps(value, indent=2, default=str)
    return imagesuite.redact_diagnostics(text, [item for item in masked if item])


def start_loopback_relay(target_host, target_port):
    """Forwards 127.0.0.1 HTTP requests to the bridge-bound directory stand-in."""
    upstream = f"http://{target_host}:{target_port}"

    class Relay(http.server.BaseHTTPRequestHandler):
        def _forward(self):
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length) if length else None
            headers = {}
            if "Content-Type" in self.headers:
                headers["Content-Type"] = self.headers["Content-Type"]
            req = urllib.request.Request(f"{upstream}{self.path}", data=body, headers=headers, method=self.command)
            try:
                with urllib.request.urlopen(req, timeout=15) as resp:
                    data = resp.read()
                    status = resp.status
                    ctype = resp.headers.get("Content-Type")
            except urllib.error.HTTPError as err:
                data = err.read()
                status = err.code
                ctype = err.headers.get("Content-Type")
            self.send_response(status)
            if ctype:
                self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        do_GET = _forward
        do_POST = _forward

        def log_message(self, *_args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Relay)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


class CyfrdStack(Stack):
    """V2 deploy/v2/docker-compose.yml running teller, locus-guard, locus and cyfrd beside a local directory stand-in."""

    def __init__(self, image, cyfrd_image):
        super().__init__("locus-backends-cyfrd", image)
        self.cyfrd_image = cyfrd_image
        self.gateway = imagesuite.bridge_gateway()
        self.dir_port = pick_port(self.gateway)
        self.directory = f"http://dir.test:{self.dir_port}"
        self.dir_proxy = None
        self.stand_in = None
        self.dir_proc = None
        self.cyfrd = None
        self.cyfrd_base = None
        self.cyfrd_port = None
        self.override = os.path.join(self.project_dir, "compose.cyfrd.yml")
        with open(self.override, "w", encoding="utf-8") as handle:
            handle.write(V2_CYFRD_OVERRIDE)

        # Prepare data/{home,teller,run} with V2's exact uids and modes using the Locus image.
        self.data_dir = os.path.join(self.project_dir, "data")
        os.makedirs(self.data_dir, mode=0o755)
        self.runtime_secret = secrets.token_bytes(32)
        home_desc = {
            "version": 1,
            "home_id": base64.b32encode(secrets.token_bytes(10)).decode().lower(),
            "folder": "/srv/cyfr/home",
            "teller": "/run/cyfr/teller.sock",
            "directory": self.directory,
            "private_hosts": ["dir.test"],
            "listeners": {
                "proxy": {
                    "bind": f"{ENDPOINT_ADDRESS}:{CYFR_PORT}",
                    "hosts": ["localhost", "127.0.0.1"],
                },
            },
            "trusted_proxies": [f"{imagesuite.v2_net()}.129"],
            "prism": "/usr/share/cyfr/prism",
            "seed": "/usr/share/cyfr/seed",
            SERVICE: {
                "worker": f"http://{SERVICE}:{RUNTIME_PORT}",
                "service": "wrk_locus",
                "host_api": f"http://{HOST_API_ADDRESS}:4300",
                "host_bind": f"{HOST_API_ADDRESS}:4300",
                "secret": self.runtime_secret.hex(),
                "backends": {
                    "url": f"http://{SERVICE}:{PORT}",
                    "secret": self.key.hex(),
                },
            },
        }
        prep = subprocess.run(
            ["docker", "run", "--rm", "--interactive", *imagesuite.run_name(f"{self.project}-prep"),
             "--network", "none", "--user", "0:0", "--cap-drop", "ALL",
             "--cap-add", "CHOWN", "--cap-add", "DAC_OVERRIDE", "--cap-add", "FOWNER", "--cap-add", "FSETID",
             "--volume", f"{self.data_dir}:/data", "--entrypoint", "sh", self.image, "-euc",
             "umask 077\n"
             "install -d -m 0700 -o 10001 -g 10001 /data/home\n"
             "install -d -m 0700 -o 10002 -g 10001 /data/teller\n"
             "install -d -m 1770 -o 0 -g 10001 /data/run\n"
             "cat >/data/home/home.json\n"
             "chown 10001:10001 /data/home/home.json\n"
             "chmod 0400 /data/home/home.json\n"
             "chown 0:0 /data\n"
             "chmod 0711 /data\n"],
            input=json.dumps(home_desc), text=True, capture_output=True, check=False,
        )
        expect(prep.returncode == 0, "prepared V2 data folders for cyfrd and teller", prep.stdout + prep.stderr)

    def env(self, **extra):
        return super().env(CYFRD_IMAGE=self.cyfrd_image, GATEWAY=self.gateway, **extra)

    def compose(self, *args, check=True, env=None):
        files = [self.base_compose(), os.path.join(HERE, "compose.backends.yml"), self.override]
        return run(
            "docker", "compose", "--project-name", self.project, "--project-directory", self.project_dir,
            *[arg for file in files for arg in ("-f", file)], *args,
            env=env or self.env(), check=check,
        )

    def start_directory(self):
        ready = os.path.join(self.project_dir, "dir.ready")
        state = os.path.join(self.project_dir, "dir.state.json")
        self.dir_log = os.path.join(self.project_dir, "dir.log")
        self._dir_log_fh = open(self.dir_log, "w", encoding="utf-8")
        self.dir_proc = subprocess.Popen(
            [sys.executable, "-I", STANDIN, "--address", self.gateway, "--port", str(self.dir_port),
             "--origin", self.directory, "--state", state, "--ready-file", ready],
            stdout=self._dir_log_fh, stderr=subprocess.STDOUT,
        )
        eventually(lambda: os.path.isfile(ready) and os.path.getsize(ready) > 0,
                   "the local directory stand-in to listen", timeout_s=30)
        self.dir_proxy = start_loopback_relay(self.gateway, self.dir_port)
        self.stand_in = f"http://127.0.0.1:{self.dir_proxy.server_address[1]}"

    def up_all(self):
        self.start_directory()
        self.up()
        self.compose("up", "--detach", "--no-build", "teller", "cyfrd")
        self.cyfrd = self.compose("ps", "--quiet", "cyfrd").stdout.strip()
        expect(self.cyfrd, "compose started the cyfrd container")
        self.cyfrd_port = CYFR_PORT
        self.cyfrd_base = f"http://{ENDPOINT_ADDRESS}:{CYFR_PORT}"
        eventually(lambda: http_status(self.cyfrd_base + "/api/health/ready", host=f"localhost:{CYFR_PORT}") == 200,
                   "cyfrd to answer /api/health/ready", timeout_s=120)

    def setup_token(self):
        out = imagesuite.read_output(
            run("docker", "run", "--rm", *imagesuite.run_name(f"{self.project}-setup"),
                "--network", "none", "--user", "10001:10001", "--cap-drop", "ALL",
                "--volume", f"{self.data_dir}/home:/srv/cyfr/home",
                "--volume", f"{self.data_dir}/run:/run/cyfr",
                self.cyfrd_image, "admin", "setup-link", "--description", "/srv/cyfr/home/home.json",
                check=False),
            "cyfrd admin setup-link",
        ).strip()
        expect("/setup#" in out, "cyfrd admin setup-link printed a setup link", self._scrub(out))
        token = out.split("/setup#", 1)[1].strip()
        self.redact_in_logs(token)
        return token

    def cyfrd_logs(self):
        return imagesuite.read_output(self.compose("logs", "--no-color", "cyfrd", check=False), "cyfrd's log")

    def teller_logs(self):
        return imagesuite.read_output(self.compose("logs", "--no-color", "teller", check=False), "teller's log")

    def inspect_home_db(self, needles):
        """Scans every table of home.db for each needle in `needles` and reads the e2e-probe program owner and generation."""
        done = subprocess.run(
            ["docker", "run", "--rm", *imagesuite.run_name(f"{self.project}-db"),
             "--network", "none", "--user", "10001:10001", "--cap-drop", "ALL",
             "--volume", f"{self.data_dir}/home:/home:ro", "--entrypoint", "sh",
             self.image, "-c",
             "cd /home && set -- home.db; for f in home.db-wal home.db-shm; do [ -e \"$f\" ] && set -- \"$@\" \"$f\"; done; exec tar -cf - \"$@\""],
            capture_output=True, check=False,
        )
        expect(done.returncode == 0, "copied home.db snapshot for scanning", done.stderr.decode(errors="replace"))
        with tempfile.TemporaryDirectory() as tmp:
            with tarfile.open(fileobj=io.BytesIO(done.stdout), mode="r:") as archive:
                archive.extractall(tmp)
            conn = sqlite3.connect(os.path.join(tmp, "home.db"))
            try:
                tables = [r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
                counts = {}
                hits = {needle: [] for needle in needles}
                for table in tables:
                    rows = conn.execute(f'SELECT * FROM "{table}"').fetchall()
                    counts[table] = len(rows)
                    seen_in_table = set()
                    for row in rows:
                        for cell in row:
                            if cell is None:
                                continue
                            text = cell.decode("utf-8", errors="ignore") if isinstance(cell, (bytes, bytearray)) else str(cell)
                            for needle in needles:
                                if needle not in seen_in_table and needle in text:
                                    hits[needle].append(table)
                                    seen_in_table.add(needle)
                prog = conn.execute("SELECT athanor_id, server_id, epoch FROM opus_programs WHERE name = 'e2e-probe'").fetchone()
                att = conn.execute("SELECT opening FROM opus_attached ORDER BY rowid DESC LIMIT 1").fetchone()
                return {"counts": counts, "hits": hits, "program": list(prog) if prog else None, "opening": att[0] if att else None}
            finally:
                conn.close()

    def before_remove_dir(self):
        """Reclaim and remove root/cyfrd/teller-owned data/ after compose down stops every container."""
        if os.path.isdir(self.data_dir):
            reclaim = run(
                "docker", "run", "--rm", *imagesuite.run_name(f"{self.project}-clean"),
                "--network", "none", "--user", "0:0", "--volume", f"{self.project_dir}:/work",
                "--entrypoint", "sh", self.image, "-c",
                f"chown -R {os.getuid()}:{os.getgid()} /work/data && rm -rf /work/data",
                check=False,
            )
            expect(reclaim.returncode == 0, "reclaimed V2 data directory after compose down",
                   reclaim.stdout + reclaim.stderr)

    def down(self):
        if os.environ.get("CI"):
            for fn in (self.cyfrd_logs, self.teller_logs):
                try:
                    print(self._scrub(fn()))
                except SystemExit as err:
                    print(self._scrub(err), file=sys.stderr, flush=True)
        if self.dir_proxy is not None:
            self.dir_proxy.shutdown()
            self.dir_proxy.server_close()
            self.dir_proxy = None
        if self.dir_proc is not None:
            self.dir_proc.terminate()
            try:
                self.dir_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.dir_proc.kill()
                self.dir_proc.wait(timeout=5)
            self.dir_proc = None
            if hasattr(self, "_dir_log_fh"):
                self._dir_log_fh.close()
        super().down()


def run_v2_helper(payload, masked=()):
    done = subprocess.run(
        ["node", V2_HELPER],
        input=json.dumps(payload), text=True, capture_output=True, check=False, timeout=120,
    )
    expect(done.returncode == 0, f"V2 helper ({payload['action']}) succeeded",
           redact_diagnostics(done.stdout + done.stderr, *masked))
    return json.loads(done.stdout)


def cyfrd_controller(image):
    canary = f"canary-{secrets.token_hex(24)}"
    entry = f"e2e-canary-{secrets.token_hex(4)}"
    stack = CyfrdStack(image, CYFR_IMAGE)
    stack.redact_in_logs(canary)
    try:
        token = stack.setup_token()
        stack.up_all()
        accounts_file = os.path.join(stack.project_dir, "accounts.json")
        origin = f"http://localhost:{stack.cyfrd_port}"

        setup = run_v2_helper({
            "action": "setup",
            "origin": origin,
            "at": stack.cyfrd_base,
            "directory": stack.directory,
            "stand_in": stack.stand_in,
            "accounts_file": accounts_file,
            "setup_token": token,
            "entry_name": entry,
            "canary": canary,
            "command": PROBE,
            "literal": LITERAL,
        }, masked=(canary, token))
        cookie = setup.get("cookie", "")
        stack.redact_in_logs(cookie)
        masked = (canary, token, cookie)
        expect(canary not in text_of(setup["echoed"]) and "[REDACTED]" in text_of(setup["echoed"]),
               "the person sees the canary masked in toolserver.call echo_env", redact_diagnostics(setup["echoed"], *masked))
        expect(LITERAL in text_of(setup["literal"]),
               "a literal environment variable passes through unmasked", redact_diagnostics(setup["literal"], *masked))
        expect(all(name in setup["tools"] for name in ("echo_env", "fail", "run", "whoami")),
               "toolserver.list discovers the probe program's tools", redact_diagnostics(setup["tools"], *masked))

        def programs():
            return [p for p in stack.pool_processes() if p["cmd"].strip() == PROBE]

        processes = eventually(programs, "cyfrd's session to run its program", timeout_s=60)
        environ = backend_environ(stack, processes[0]["pid"], processes[0]["uids"][0])
        expect(f"PROBE_SECRET={canary}" in environ,
               "the canary reaches the program's environment from the vault, through teller's seal")

        calls = run_v2_helper({
            "action": "calls",
            "origin": origin,
            "at": stack.cyfrd_base,
            "accounts_file": accounts_file,
            "cookie": cookie,
        }, masked=masked)
        expect("[REDACTED]" in text_of(calls["failed"]) and canary not in text_of(calls["failed"]),
               "a tool's error through cyfrd carries the masked value and no canary", redact_diagnostics(calls["failed"], *masked))
        expect("[REDACTED]" in text_of(calls["ran"]) and canary not in text_of(calls["ran"]),
               "a command's output through cyfrd carries the masked value and no canary", redact_diagnostics(calls["ran"], *masked))
        expect(canary not in text_of(calls["who"]), "whoami carries no canary", redact_diagnostics(calls["who"], *masked))
        expect(canary not in text_of(calls["programs"]), "program.list carries no canary", redact_diagnostics(calls["programs"], *masked))

        time.sleep(1)
        db = stack.inspect_home_db([canary, "e2e-probe"])
        expect(db["counts"].get("opus_programs", 0) > 0 and db["counts"].get("opus_sessions", 0) > 0
               and db["counts"].get("sanctum_decisions", 0) > 0,
               "the round trip wrote program, session and decision rows in home.db", db["counts"])
        expect("opus_programs" in db["hits"]["e2e-probe"],
               "positive control: home.db scan detects known program name 'e2e-probe'", db["hits"]["e2e-probe"])
        expect(db["hits"][canary] == [], "the canary is in no table of home.db", db["hits"][canary])
        expect(canary not in stack.logs(), "the canary is not in Locus's log")
        expect(canary not in stack.cyfrd_logs(), "the canary is not in cyfrd's log")
        expect(canary not in stack.teller_logs(), "the canary is not in teller's log")

        expect(db["program"] is not None and db["opening"] is not None,
               "home.db names the e2e-probe owner and opening generation", db["counts"])
        athanor_id, server_id, epoch = db["program"]
        owner = {"athanor": athanor_id, "server": server_id, "e": epoch}
        _status, _health, boot = post(stack.base + ROUTES["health"], {"content-type": "application/json"},
                                      wire_json({"version": VERSION}))
        controller = Controller(stack.base, stack.key, generation=db["opening"])
        controller.boot = boot

        def served():
            return controller.open(owner, "program", key=f"e2e-{secrets.token_hex(4)}")

        status, answer = served()
        expect(status == 200 and answer["resumed"] is False,
               "an open signed under cyfrd's owner is served while cyfrd holds it", answer)

        # The controller dies with its owner held; wait out V2's real 30 s lease
        # (cyfrd renews every LEASE_MS / 3 = 10 s, so at least ~20 s remain at kill).
        killed_at = time.monotonic()
        run("docker", "kill", stack.cyfrd)
        status, answer = served()
        expect(status == 200, "the dead controller's owner is still served inside its 30s lease", answer)

        controller.seq = 10**12

        def released():
            report = controller.report(owner)
            return report is None or report["state"] == "draining"

        eventually(released, "the service to release the dead controller's owner",
                   timeout_s=V2_LEASE_MS / 1000 + 15)
        released_after = time.monotonic() - killed_at
        eventually(lambda: not stack.pool_processes(), "no process of the released owner left", timeout_s=15)
        min_lease_s = V2_LEASE_MS / 1000 / 2
        max_lease_s = V2_LEASE_MS / 1000 + 5
        expect(min_lease_s <= released_after <= max_lease_s,
               f"the owner stays held through its lease and releases once the 30s lease runs out "
               f"({released_after:.1f}s after kill, expected [{min_lease_s:.0f}s, {max_lease_s:.0f}s])")
        status, answer = served()
        expect(isinstance(answer, dict) and answer.get("error") in ("lapsed", "unknown_owner")
               and status == STATUSES[answer["error"]] and answer == {"version": VERSION, "error": answer["error"]},
               "nothing is served under the dead controller's owner once released", answer)
        expect(canary not in stack.logs(), "the canary is not in Locus's log after the release")
    finally:
        stack.down()


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: e2e.py IMAGE")
    require_docker()
    image = run("docker", "image", "inspect", "--format", "{{.Id}}", CYFR_IMAGE, check=False)
    if image.returncode != 0:
        sys.exit(f"FAIL: the app image {CYFR_IMAGE} is not on this host (build it, or set CYFR_IMAGE)")
    scripted_controller(sys.argv[1])
    if imagesuite.is_v2():
        cyfrd_controller(sys.argv[1])
    else:
        cyfr_controller(sys.argv[1])


if __name__ == "__main__":
    main()
