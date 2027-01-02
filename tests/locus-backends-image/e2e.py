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

Then driven by CYFR itself: docker-compose.yml's cyfrd and teller, from the
home's image (CYFR_IMAGE), beside the same locus service, each with every
setting compose gives it. The home is set up through its own routes
(e2e.mjs) by a person whose account a directory stand-in on this machine
holds (tests/registry-stand-in), so nothing of the run reaches cyfr.run.
They keep a canary credential, a random token, in the vault under a name
this suite owns, define a program whose probe reads it from there and a
server of tools at that program, each under the confirmation their passkey
gives, and call the program's tools:

- putting a credential in the vault without a confirmation is refused
  `confirmation_required`, the canary in no part of the refusal;
- the program's tools are listed, and the probe's environment holds the
  canary; every answer the person sees carries it masked, a tool's error and
  a command's output among them, and a literal variable is not masked;
- Teller logs a successful send with the attach-only entry to the test
  HTTPS provider. The provider receives the key and echoes it, and the brain
  receives the echo masked. The brain and its probe child have a disclosed
  control in their initial environments and in native buffers in private
  writable memory that can be read. The control is also in files in the
  kept folder and /tmp. The attach-only key is absent from those scans;
- after that round trip the canary is in no table of the home's file, where
  the program's own name is found, and in no log of Locus's, cyfrd's or the
  teller's;
- the controller (cyfrd) is killed while the service holds its owner: a
  session message signed under that owner is still served until the owner's
  lease runs out (LEASE_MS), and then the service releases it, no process of
  its program left, and serves nothing under it again: an open is refused
  `lapsed`, or `unknown_owner` once the service has forgotten the owner.

Prerequisites: harness.py's, node, openssl, and the home's image. Usage: tests/locus-backends-image/e2e.py IMAGE
"""

import http.server
import io
import json
import os
from pathlib import Path
import secrets
import shlex
import socket
import sqlite3
import ssl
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
    BUILDS_PORT, ENDPOINT_ADDRESS, HERE, POOL_FIRST, POOL_LAST, PORT, PROBE, ROOT, ROUTES,
    RUNTIME_PORT, SERVICE, STATUSES, VERSION, Controller, Stack, eventually, expect, backend_environ, owner_of,
    post, probe, require_docker, run, wire_json,
)
import imagesuite  # noqa: E402

SECRET = "e2e-backend-secret-0123456789"
LITERAL = "debug-literal-kept"
IDLE_MS = 3_000
OWNER = owner_of("e2e")

# The home's image, which the second half runs.
CYFR_IMAGE = os.environ.get("CYFR_IMAGE", "cyfr:ci")
# The lease cyfrd asks for each owner (crates/opus/src/programs/environment.rs).
LEASE_MS = 15_000
CYFR_PORT = 4000
HELPER = os.path.join(HERE, "e2e.mjs")
STANDIN = os.path.join(ROOT, "tests", "registry-stand-in", "standin.py")
PROVIDER_HOST = "provider.test"
PROVIDER_PROGRAM = "node /probe/fake-opencode.mjs"
PROVIDER_CHILD = "/probe/fake-opencode.mjs provider-proof-child"

# Read only the two fixture processes, and report only whether each marker
# occurs in their readable, private writable memory. Retain an overlap
# within each mapping so a marker split across reads is found.
PROVIDER_MEMORY_SCAN = r"""
const fs = require('node:fs');
const {execFileSync} = require('node:child_process');
const page = Number(execFileSync('getconf', ['PAGESIZE'], {encoding: 'utf8'}));
const [pid, control, key] = process.argv.slice(1);
const markers = [
  Buffer.concat([Buffer.from([0, 219]), Buffer.from(control), Buffer.from([157, 0])]),
  Buffer.from(key),
];
const found = [false, false];
const overlap = Math.max(...markers.map(marker => marker.length)) - 1;
const chunk = 1024 * 1024;
const buffer = Buffer.alloc(chunk + overlap);
const root = '/proc/' + pid;
const maps = fs.readFileSync(root + '/maps', 'utf8');
const mem = fs.openSync(root + '/mem', 'r');
for (const line of maps.trim().split('\n')) {
  const [range, mode] = line.split(/\s+/);
  if (mode !== 'rw-p') continue;
  const [start, end] = range.split('-').map(value => parseInt(value, 16));
  let tail = 0;
  for (let at = start; at < end;) {
    let read;
    try {
      read = fs.readSync(mem, buffer, tail, Math.min(chunk, end - at), at);
    } catch (error) {
      // Linux can put inaccessible guard pages inside an rw-p mapping.
      if (error.code !== 'EIO') throw error;
      at += page - at % page;
      tail = 0;
      continue;
    }
    if (read === 0) throw new Error('A fixture mapping could not be read.');
    const data = buffer.subarray(0, tail + read);
    markers.forEach((marker, index) => { found[index] ||= data.includes(marker); });
    at += read;
    tail = Math.min(overlap, data.length);
    data.copy(buffer, 0, data.length - tail);
  }
}
fs.closeSync(mem);
console.log(JSON.stringify(found));
"""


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


# ————— cyfrd as the controller —————

# Layered over docker-compose.yml and compose.backends.yml: cyfrd and the
# teller keep every setting compose gives them, and cyfrd also answers on a
# loopback port of the system's choosing, stays down once it is killed and
# finds the directory stand-in, on this machine, by its name. The stand-in
# for CYFR has cyfrd's addresses, so it never starts beside it. Locus has the
# folder compose gives it, whose public part is cyfrd's too. Written here,
# into the project's directory, per run.
CYFRD_OVERRIDE = f"""
services:
  cyfrd:
    pull_policy: never
    restart: "no"
    ports: !override
      - "127.0.0.1::{CYFR_PORT}"
    extra_hosts:
      - "dir.test:${{GATEWAY:?set GATEWAY}}"
      - "{PROVIDER_HOST}:${{GATEWAY:?set GATEWAY}}"
  teller:
    pull_policy: never
    extra_hosts:
      - "{PROVIDER_HOST}:${{GATEWAY:?set GATEWAY}}"
  {SERVICE}:
    volumes:
      - ./data/locus:{imagesuite.LocusFolder.PATH}
  cyfr-stand-in:
    profiles: ["never"]
"""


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


def pick_port(bind_addr):
    """A port no proof is given by chance: below those the kernel hands out (scripts/lib/run-names.sh)."""
    script = '. "$1" && run_names_free_port "$2"'
    return int(subprocess.run(["bash", "-c", script, "bash", os.path.join(ROOT, "scripts/lib/run-names.sh"), bind_addr],
                              check=True, capture_output=True, text=True).stdout)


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


def provider_tls(folder):
    ca, ca_key, cert, key, csr, ext = (folder / name for name in (
        "authority.pem", "authority.key", "server.pem", "server.key", "server.csr", "server.ext",
    ))
    ext.write_text(f"subjectAltName=DNS:{PROVIDER_HOST}\nbasicConstraints=critical,CA:FALSE\n"
                   "keyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n", encoding="utf-8")
    ec = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-noenc"]
    run("openssl", "req", "-x509", *ec, "-days", "1", "-subj", "/CN=CYFR image proof authority",
        "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign",
        "-keyout", str(ca_key), "-out", str(ca))
    run("openssl", "req", "-new", *ec, "-subj", f"/CN={PROVIDER_HOST}", "-keyout", str(key), "-out", str(csr))
    run("openssl", "x509", "-req", "-in", str(csr), "-CA", str(ca), "-CAkey", str(ca_key), "-set_serial", "1",
        "-days", "1", "-extfile", str(ext), "-out", str(cert))
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_2
    tls.load_cert_chain(cert, key)
    return tls, ca.read_text(encoding="utf-8")


class Provider:
    """A fixture provider that answers a model request only with the planted key."""

    def __init__(self, folder, address, key):
        tls, self.authority = provider_tls(folder)
        received = self.received = threading.Event()

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                if self.path != "/v1/responses":
                    self.send_error(404)
                    return
                if self.headers.get_all("Authorization") != [f"Bearer {key}"]:
                    self.send_error(401)
                    return
                self.rfile.read(int(self.headers["Content-Length"]))
                received.set()
                body = json.dumps({"proof": f"Provider echoed {key}."}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        self.server = http.server.ThreadingHTTPServer((address, 0), Handler)
        self.server.socket = tls.wrap_socket(self.server.socket, server_side=True)
        self.url = f"https://{PROVIDER_HOST}:{self.server.server_port}/v1"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    def start(self):
        self.thread.start()

    def close(self):
        if self.thread.is_alive():
            self.server.shutdown()
            self.thread.join()
        self.server.server_close()


class CyfrdStack(Stack):
    """docker-compose.yml running teller, locus-guard, locus and cyfrd beside a local directory stand-in."""

    def __init__(self, image, cyfrd_image, provider_key):
        super().__init__("locus-backends-cyfrd", image)
        self.cyfrd_image = cyfrd_image
        self.gateway = imagesuite.bridge_gateway()
        self.provider = Provider(Path(self.project_dir), self.gateway, provider_key)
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
            handle.write(CYFRD_OVERRIDE)
        self.overlays = (self.override,)

        # Make data/{home,teller,run,locus} with their owners and modes (scripts/prepare-home.sh), by the Locus image.
        self.data_dir = os.path.join(self.project_dir, "data")
        home_desc = {
            "version": 1,
            "home_id": self.home.id,
            "folder": "/srv/cyfr/home",
            "teller": "/run/cyfr/teller.sock",
            "directory": self.directory,
            "private_hosts": ["dir.test", PROVIDER_HOST],
            "listeners": {
                "proxy": {
                    "bind": f"{ENDPOINT_ADDRESS}:{CYFR_PORT}",
                    "hosts": ["localhost", "127.0.0.1"],
                },
            },
            "trusted_proxies": [f"{imagesuite.network()}.129"],
            "prism": "/usr/share/cyfr/prism",
            "seed": "/usr/share/cyfr/seed",
            SERVICE: {
                "address": f"{SERVICE}:{RUNTIME_PORT}",
                "service": "wrk_locus",
                "identities": "/run/cyfr-locus/locus.json",
                "secret": self.home.secret.hex(),
                "builds": f"{SERVICE}:{BUILDS_PORT}",
                "backends": f"{SERVICE}:{PORT}",
            },
        }
        policy = json.dumps({"private_hosts": [PROVIDER_HOST], "certificate_roots": [self.provider.authority]})
        prep = subprocess.run(
            ["docker", "run", "--rm", "--interactive", *imagesuite.run_name(f"{self.project}-prep"),
             "--network", "none", "--user", "0:0", "--cap-drop", "ALL",
             "--cap-add", "CHOWN", "--cap-add", "DAC_OVERRIDE", "--cap-add", "FOWNER", "--cap-add", "FSETID",
             "--volume", f"{self.data_dir}:/data", "--entrypoint", "sh", self.image, "-euc",
             "umask 077\n"
             "install -d -m 0700 -o 10001 -g 10001 /data/home\n"
             "install -d -m 0700 -o 10002 -g 10001 /data/teller\n"
             "install -d -m 1770 -o 0 -g 10001 /data/run\n"
             "install -d -m 0711 -o 0 -g 0 /data/locus\n"
             "install -d -m 0700 -o 0 -g 0 /data/locus/homes\n"
             "install -d -m 0755 -o 0 -g 0 /data/locus/public\n"
             "read -r home\n"
             "read -r known\n"
             "printf %s \"$known\" >\"/data/locus/homes/$home.json\"\n"
             "chmod 0400 \"/data/locus/homes/$home.json\"\n"
             "read -r policy\n"
             "printf %s \"$policy\" >/data/teller/policy.json\n"
             "chown 10002:10001 /data/teller/policy.json\n"
             "cat >/data/home/home.json\n"
             "chown 10001:10001 /data/home/home.json\n"
             "chmod 0400 /data/home/home.json\n"
             "chown 0:0 /data\n"
             "chmod 0711 /data\n"],
            input=f"{self.home.id}\n{imagesuite.home_file(self.home.secret.hex())}\n{policy}\n{json.dumps(home_desc)}",
            text=True, capture_output=True, check=False,
        )
        expect(prep.returncode == 0, "the data folders of cyfrd and the teller are made", prep.stdout + prep.stderr)

    def env(self, **extra):
        return super().env(CYFRD_IMAGE=self.cyfrd_image, GATEWAY=self.gateway, **extra)

    def known(self):
        """The home's file is in the folder made with the data folders above."""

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
        self.provider.start()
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
            expect(reclaim.returncode == 0, "the data folder is taken back after compose down",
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
        self.provider.close()
        super().down()


def run_helper(payload, masked=()):
    done = subprocess.run(
        ["node", HELPER],
        input=json.dumps(payload), text=True, capture_output=True, check=False, timeout=120,
    )
    expect(done.returncode == 0, f"the person's half ({payload['action']}) succeeded",
           redact_diagnostics(done.stdout + done.stderr, *masked))
    return json.loads(done.stdout)


def check_provider_sandbox(stack, key, control):
    def process():
        return next((p for p in stack.processes() if p["cmd"] == f"{PROVIDER_PROGRAM} acp"), None)

    brain = eventually(process, "the provider proof's program to be running")
    uid = brain["uids"][0]
    child = eventually(
        lambda: next((p for p in stack.under_uid(uid) if p["cmd"].partition(" ")[2] == PROVIDER_CHILD), None),
        "the brain's proof child to be running",
    )
    brain_env = backend_environ(stack, brain["pid"], uid)
    child_env = backend_environ(stack, child["pid"], uid)
    for label, proc, env in [("brain", brain, brain_env), ("proof child", child, child_env)]:
        expect(f"PROBE_SECRET={control}" in env.splitlines(), f"the disclosed control reaches the {label}'s environment")
        expect(key not in env, f"the attached key stays out of the {label}'s environment")
        scan = stack.observe(shlex.join(["node", "-e", PROVIDER_MEMORY_SCAN, str(proc["pid"]), control, key]))
        expect(scan.returncode == 0, f"the {label}'s readable private writable memory can be read",
               redact_diagnostics(scan.stderr, key, control))
        saw_control, saw_key = json.loads(scan.stdout)
        expect(saw_control, f"the disclosed control is visible in the {label}'s native buffer")
        expect(not saw_key, f"the attached key stays out of the {label}'s readable private writable memory")

    home = next(line.removeprefix("HOME=") for line in brain_env.splitlines() if line.startswith("HOME=/"))

    def contains(marker, where):
        scan = stack.observe(shlex.join(["grep", "-laFr", "--", marker, f"/proc/{brain['pid']}/root{where}"]))
        expect(scan.returncode in (0, 1), "the canary scan completed",
               redact_diagnostics(scan.stderr, key, control))
        return scan.returncode == 0

    for place, where in [("kept folder", home), ("temporary files", "/tmp")]:
        expect(contains(control, where), f"the disclosed control is visible in the brain's {place}")
        expect(not contains(key, where), f"the attached key stays out of the brain's {place}")


def provider_send_logged(log, entry):
    wanted = {"job": "send", "entry": entry, "host": PROVIDER_HOST, "outcome": "done", "status": 200}
    for line in log.splitlines():
        payload = line.partition("|")[2].strip()
        try:
            event = json.loads(payload)
        except ValueError:
            continue
        if isinstance(event, dict) and wanted.items() <= event.items():
            return True
    return False


def cyfrd_controller(image):
    canary = f"canary-{secrets.token_hex(24)}"
    provider_key = f"provider-{secrets.token_hex(24)}"
    entry = f"e2e-canary-{secrets.token_hex(4)}"
    stack = CyfrdStack(image, CYFR_IMAGE, provider_key)
    stack.redact_in_logs(canary)
    stack.redact_in_logs(provider_key)
    try:
        token = stack.setup_token()
        stack.up_all()
        accounts_file = os.path.join(stack.project_dir, "accounts.json")
        origin = f"http://localhost:{stack.cyfrd_port}"

        setup = run_helper({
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
        masked = (canary, token, cookie, provider_key)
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

        calls = run_helper({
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

        attachment = run_helper({
            "action": "provider",
            "origin": origin,
            "at": stack.cyfrd_base,
            "accounts_file": accounts_file,
            "cookie": cookie,
            "provider": stack.provider.url,
            "provider_key": provider_key,
            "control_entry": setup["entry"],
            "command": f"cyfr-opencode {PROVIDER_PROGRAM}",
        }, masked=masked)
        expect(stack.provider.received.is_set(), "the TLS provider received the attached key")
        log = stack.teller_logs()
        expect(provider_send_logged(log, attachment["entry"]),
               "Teller logged a successful send to the fixture hostname with the stored entry")
        expect(provider_key not in log, "Teller's send log omits the attached key")
        check_provider_sandbox(stack, provider_key, canary)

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
        controller = Controller(stack.base, stack.home, generation=db["opening"])
        controller.boot = boot

        def served():
            return controller.open(owner, "program", key=f"e2e-{secrets.token_hex(4)}")

        status, answer = served()
        expect(status == 200 and answer["resumed"] is False,
               "an open signed under cyfrd's owner is served while cyfrd holds it", answer)

        # The controller dies with its owner held; wait out its lease (cyfrd
        # renews it each third of it, so at least two thirds remain at the kill).
        killed_at = time.monotonic()
        run("docker", "kill", stack.cyfrd)
        status, answer = served()
        expect(status == 200, "the dead controller's owner is still served inside its lease", answer)

        controller.seq = 10**12

        def released():
            report = controller.report(owner)
            return report is None or report["state"] == "draining"

        eventually(released, "the service to release the dead controller's owner",
                   timeout_s=LEASE_MS / 1000 + 15)
        released_after = time.monotonic() - killed_at
        eventually(lambda: not stack.pool_processes(), "no process of the released owner left", timeout_s=15)
        min_lease_s = LEASE_MS / 1000 / 2
        max_lease_s = LEASE_MS / 1000 + 5
        expect(min_lease_s <= released_after <= max_lease_s,
               f"the owner stays held through its lease and releases once it runs out "
               f"({released_after:.1f}s after kill, expected [{min_lease_s:.1f}s, {max_lease_s:.1f}s])")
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
        sys.exit(f"FAIL: the home's image {CYFR_IMAGE} is not on this host (build it, or set CYFR_IMAGE)")
    scripted_controller(sys.argv[1])
    cyfrd_controller(sys.argv[1])


if __name__ == "__main__":
    main()
