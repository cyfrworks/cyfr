# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""CYFR's host API as the runtime image tests script it: the host routes
`Prima.WorkerWire` names, served on the host machine at the default bridge's gateway alone, which
the runtime's role process reaches by that address (it is a private one,
and the guard lets the private role reach every private address), each
request verified as CYFR
verifies it (`Prima.WorkerAuth`: a runner's call under the attempt's call
key, its sealed body opened and its answer sealed back; a worker service's
plain report under the service's dispatch key) under the tests' own root,
recorded with its time, and answered from a script.

The wire is versioned (`Prima.WorkerWire`): every body and answer this
plane writes carries `"v": 4` first; a header at another version is
answered `401 {"v":4,"error":"unknown_version"}` before its body is read,
on a connection closed with the body unread; and a body that opens without
`v`, or at another version, is answered `400` `unknown_version` before its
`op` is read. Every other header refusal is `401 lost`, as CYFR answers it.

A guest's outbound target is an `egress_pin` host call, answered from a
table the test sets (`egress`): a host pinned to an address, as a
`Prima.PinnedTarget` naming the URL's own scheme, host and port, or
refused by name (`denied`, `metadata`, `resolution`,
`redirect_credentials`); a host the table does not name does not resolve.
A `redirect` names, as `from`, a pin this plane answered the same attempt
within two windows, and keeps its scheme and host, or it is
`redirect_credentials`, as CYFR decides it. Every pin answered is kept
(`pins`).

A guest's request naming a connection is an `attached_fetch` host call,
made by this plane as CYFR makes it: a connection the attempt was minted
with (`mint`'s `attached`) has a value, the rule that attaches it and the
hosts it may go to. A request carrying a credential header, or a header
that routes, frames or overrides it (the rosters of
`tests/fixtures/host_api.json`), a connection the attempt does not hold
and a host outside the connection's are each refused as one sealed
`guest_error` naming the request's `call_id`. Otherwise the rule is
applied, the request is made to the local upstream (this machine, at the
address the upstream's listener binds, `upstream_host`, and the URL's port,
the URL's host kept for `Host`), the value is masked out of
the answer's header values and body, and the answer is streamed back as
`Prima.WorkerAuth` frames sealed for the call id, chunked under
`application/vnd.cyfr.frames`, the `end` last. Its record names the
connection and the URL, never the value.

A guest's read of a credential field is a `secret_get` host call, decided
as CYFR decides it (`Opus.Host`) under the attempt's authority, whose
`needs` declare each need's fields and whether CYFR only attaches it: a
field no need declares is refused `secret_denied`, and one of a need CYFR
only attaches `disclosure_refused`, both before any question; a field a
need discloses is answered the value `mint`'s `secrets` holds for it, as
CYFR answers it once the person's standing answer covers the get. Each
answer is the shape `tests/fixtures/host_api.json`'s guarded secret cases
write (`secret_answer`). An attach discloses nothing: it is answered an
empty object, as CYFR answers it.

`mint` makes an attempt as CYFR would — its keys, a signed assignment, the
keys sealed for the worker service, the artifact the runner fetches by the
assignment's digest, the field values its gets disclose and the
connections its attached requests may name — and `start`,
`kill` and `status` post `Prima.WorkerAPI` requests to the service signed
with its dispatch key. `script` sets what an operation answers for one
execution or for all: a value the runner reads as `{"v": 4, "ok": value}`, a
refusal, `DROP` (a 500 with no body: an answer that never arrives, which
the runner's client counts as lost), a `Raw` status and body written as
given, unsealed, as a listener's refusal is, or a function of the request
that answers any of those. `stop` closes the listener and the connections its
clients keep alive, so the next call is refused at the socket, and `serve`
opens it again on the same port.
"""

import base64
import http.client
import http.server
import json
import os
import secrets as random
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

# tests/, which holds the image suites' shared plumbing.
_TESTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TESTS not in sys.path:
    sys.path.append(_TESTS)

import imagesuite  # noqa: E402
import worker_auth as auth  # noqa: E402

DROP = object()


class Raw:
    """An answer of `status` and `body` written as given, unsealed: a listener's refusal, whose body CYFR's client reads as
    no answer of its own."""

    def __init__(self, status, body):
        self.status = status
        self.body = body
LEASE_MS = 60_000
# The authority every minted assignment carries: `Prima.Authority.zero/0` as
# `tests/fixtures/worker_auth.json` spells it on the wire.
ZERO_AUTHORITY = {
    "activation": {},
    "budget": {"id": "bgt_AAAAAAAAAAHKmY6r"},
    "chain": [],
    "cursor": "unbound",
    "depth": 0,
}
ACTOR = {"authenticated": True, "user_id": "usr_worker_image_test"}
FRAMES_CONTENT_TYPE = "application/vnd.cyfr.frames"
MASK = "[REDACTED]"
# A worker service's reports: plain under its dispatch key, a runner's exit
# and its runners' operator events, each answered plain and recorded.
REPORTS = ("runner_exited", "report_events")
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixtures", "host_api.json")) as _vectors:
    HOST_VECTORS = json.load(_vectors)
# The headers an attached request may not set beyond the credential roster:
# those that route or frame it and those that override it, as
# `tests/fixtures/host_api.json` lists them.
RESERVED_HEADERS = auth.header_rosters(HOST_VECTORS)


def _secret_shapes(vectors):
    """CYFR's answers to a `secret_get` that asks nobody, by what each says, from the guarded secret cases of
    `vectors`: `disclosed`, a field's value, and each refusal's guest_error by its type, which names the field the
    get asked for as its message."""
    shapes = {}
    for case in vectors["guarded_cases"]["secret"]:
        field = json.loads(case["body"])["args"]["field"]
        answer = json.loads(case["answer"])
        if answer.get("error") == "guest_error":
            assert answer["message"] == field, case["name"]
            shapes[answer["type"]] = answer
        elif "ok" in answer:
            shapes.setdefault("disclosed", answer)
    assert set(shapes) == {"disclosed", "secret_denied", "disclosure_refused"}, shapes
    return shapes


SECRET_SHAPES = _secret_shapes(HOST_VECTORS)


def secret_answer(said, field, value=None):
    """CYFR's answer to a `secret_get` of `field` that asks nobody, as the vectors write it: `disclosed` with the
    field's `value`, or the refusal `said` (`secret_denied`, `disclosure_refused`) naming the field."""
    shape = SECRET_SHAPES[said]
    if said == "disclosed":
        return {**shape, "ok": value}
    return {**shape, "message": field}

# The sentences CYFR refuses an attached request with (`Prima.Refusal`).
ATTACHED_REFUSALS = {
    "credential_header_refused": "A request that names a connection carries no credential header.",
    "connection_not_granted": "This connection is none of your own vault entries the reagent can use; name one of them, or none.",
    "destination_mismatch": "The request goes outside the destination its credential is bound to.",
}


class Refused(Exception):
    pass


class ControlPlane:
    def __init__(self, root, service, generation=1, port=0):
        self.root = root
        self.service = service
        self.generation = generation
        self.worker_key = auth.worker_key(root, service)
        self.dispatch_key = auth.dispatch_key(self.worker_key)
        self.dispatch_seal_key = auth.dispatch_seal_key(self.worker_key)
        self.boot = auth.new_id("boot")  # CYFR's own boot, as its requests present it
        # This control plane as a cell member: what every assignment it
        # issues names, what its address is, and what every host call of
        # those attempts must present to be answered here.
        self.member = "cyfr@test#" + self.boot
        # The address the plane listens on, read when it first serves, and
        # the one it makes an attached request to: a listener reached by the
        # plane alone binds the loopback; one a container reaches as well
        # binds the gateway, and its case names that address here.
        self.host = None
        self.upstream_host = "127.0.0.1"
        self.port = port
        self.lock = threading.Condition()
        self.requests = []
        self.scripts = {}
        self.artifacts = {}
        # The field values a get may be disclosed, and the needs the
        # attempt's authority declares, by execution.
        self.secrets = {}
        self.needs = {}
        self.attached = {}
        self.connections = set()
        # What `egress_pin` answers, by (host, execution_id or None): an IP
        # literal, or a refusal name.
        self.egress_table = {}
        # Every pin answered, oldest first, and the pins a redirect may
        # follow, by (attempt, id): (host, scheme, keep_until).
        self.pins = []
        self.pinned = {}
        self.server = None
        self.thread = None
        self.epoch = time.monotonic()

    # ------------------------------------------------------------------
    # Serving
    # ------------------------------------------------------------------

    def serve(self):
        plane = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def setup(self):
                super().setup()
                with plane.lock:
                    plane.connections.add(self.connection)

            def finish(self):
                with plane.lock:
                    plane.connections.discard(self.connection)
                try:
                    super().finish()
                except OSError:
                    pass

            def do_POST(self):
                plane.handle(self)

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True
            allow_reuse_address = True

        if self.host is None:
            self.host = imagesuite.bridge_gateway()
        self.server = Server((self.host, self.port), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()
        return self

    def stop(self):
        """Close the listener and every connection a client keeps alive: every
        later call is refused at the socket, as when CYFR is gone."""
        server, self.server = self.server, None
        if server:
            server.shutdown()
            server.server_close()
            self.thread.join(5)
        with self.lock:
            connections, self.connections = list(self.connections), set()
        for connection in connections:
            try:
                connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    @property
    def container_url(self):
        return f"http://{self.host}:{self.port}"

    def elapsed(self):
        return time.monotonic() - self.epoch

    # ------------------------------------------------------------------
    # Scripting and recording
    # ------------------------------------------------------------------

    def script(self, op, answer, execution_id=None):
        """What `op` answers: for `execution_id`'s calls, or for every call when None."""
        with self.lock:
            self.scripts[(op, execution_id)] = answer

    def unscript(self, op, execution_id=None):
        with self.lock:
            self.scripts.pop((op, execution_id), None)

    def egress(self, host, answer, execution_id=None):
        """What `egress_pin` answers for a URL whose host is `host` (lowercase,
        an IPv6 literal in brackets): an IP literal the URL is pinned to, or
        one of `denied`, `metadata`, `resolution`, `redirect_credentials`;
        for `execution_id`'s calls, or for every call when None."""
        if answer not in auth.PIN_REFUSALS:
            auth.ipaddress.ip_address(answer)
        with self.lock:
            self.egress_table[(host.lower(), execution_id)] = answer

    def seen(self, op=None, execution_id=None):
        """The recorded requests, oldest first, filtered by op and execution."""
        with self.lock:
            out = list(self.requests)
        return [
            r
            for r in out
            if (op is None or r["op"] == op)
            and (execution_id is None or r.get("execution_id") == execution_id)
        ]

    def wait_for(self, predicate, timeout, what):
        deadline = time.monotonic() + timeout
        with self.lock:
            while True:
                value = predicate()
                if value:
                    return value
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f"timed out waiting for {what}")
                self.lock.wait(min(remaining, 0.25))

    def wait_seen(self, op, execution_id, timeout, count=1):
        """At least `count` requests of `op`, each answered (or held by its script): a request is recorded before its answer is."""

        def settled():
            seen = self.seen(op, execution_id)
            return len(seen) >= count and all("answered" in r or "held" in r for r in seen) and seen

        return self.wait_for(settled, timeout, f"{count} {op} of {execution_id}")

    def record(self, entry):
        entry["t"] = self.elapsed()
        entry["at"] = time.time()
        with self.lock:
            self.requests.append(entry)
            self.lock.notify_all()

    # ------------------------------------------------------------------
    # One request
    # ------------------------------------------------------------------

    def handle(self, handler):
        now = auth.now_ms()
        path = handler.path
        op = path[len("/host/v1/") :] if path.startswith("/host/v1/") else None
        if op is None:
            return self.refuse(handler, 404, "not_found")
        headers = handler.headers.get_all("x-cyfr-auth") or []
        header = headers[0] if len(headers) == 1 else None

        # Everything the header alone decides is refused before the body is
        # read, on a connection closed with the body unread.
        if op in REPORTS:
            verified, refusal = auth.verify_report_header(self.root, header, now)
        else:
            verified, refusal = auth.verify_host_call_header(self.root, header, now, self.generation, self.member)
        if refusal:
            self.record({"op": op, "refused": refusal})
            return self.refuse(handler, 401, "unknown_version" if refusal == "unknown_version" else "lost")
        caller, body_hash = verified
        length = int(handler.headers.get("content-length") or 0)
        body = handler.rfile.read(length) if length else b""
        if not auth.verify_body(body_hash, body):
            self.record({"op": op, "refused": "bad_mac"})
            return self.refuse(handler, 401, "lost")

        if op in REPORTS:
            args, refusal = auth.read_body(op, body)
            if refusal:
                self.record({"op": op, "refused": refusal})
                return self.refuse(handler, 400, refusal)
            entry = {"op": op, "report": caller, "args": args, "attempts": args.get("attempts", [])}
            self.record(entry)
            answer = self.encode(self.answer_for(op, args, caller, entry))
            entry["answered"] = "ok" if "ok" in answer else answer.get("error")
            entry["answered_t"] = self.elapsed()
            return self.answer_plain(handler, 200, answer)

        call = caller
        seal_key = auth.attempt_seal_key(self.root, call)
        plain = auth.open_call(seal_key, "body", call, body.decode(errors="replace"))
        if plain is None:
            self.record({"op": op, "refused": "unsealable", "execution_id": call["execution_id"]})
            return self.refuse(handler, 401, "lost")
        # The version is read before the operation.
        args, refusal = auth.read_body(op, plain)
        if refusal:
            self.record({"op": op, "refused": refusal, "execution_id": call["execution_id"]})
            return self.refuse(handler, 400, refusal)
        entry = {"op": op, "caller": call, "args": args, "execution_id": call["execution_id"], "runner": call["runner"]}
        self.record(entry)
        if op == "attached_fetch" and self.scripted(op, entry["execution_id"]) is None:
            answer = self.attached_fetch(handler, args, call, seal_key, entry)
            if answer is None:
                return None
        else:
            answer = self.answer_for(op, args, call, entry)
        if answer is DROP:
            entry["answered"] = "dropped"
            handler.send_response(500)
            handler.send_header("content-length", "0")
            handler.end_headers()
            return None
        if isinstance(answer, Raw):
            entry["answered"] = f"raw {answer.status}"
            entry["answered_t"] = self.elapsed()
            try:
                handler.send_response(answer.status)
                handler.send_header("content-type", "application/octet-stream")
                handler.send_header("content-length", str(len(answer.body)))
                handler.end_headers()
                handler.wfile.write(answer.body)
                handler.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError) as error:
                entry["answered"] = f"unread: {type(error).__name__}"
            return None
        encoded = json.dumps(self.encode(answer), separators=(",", ":")).encode()
        sealed = auth.seal_call(seal_key, "answer", call, encoded).encode()
        entry["answered"] = "ok" if "ok" in self.encode(answer) else self.encode(answer).get("error")
        entry["answered_t"] = self.elapsed()
        try:
            handler.send_response(200)
            handler.send_header("content-type", "application/json")
            handler.send_header("content-length", str(len(sealed)))
            handler.end_headers()
            handler.wfile.write(sealed)
            handler.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError) as error:
            entry["answered"] = f"unread: {type(error).__name__}"
        return None

    def scripted(self, op, execution_id):
        with self.lock:
            return self.scripts.get((op, execution_id), self.scripts.get((op, None)))

    def answer_for(self, op, args, caller, entry):
        scripted = self.scripted(op, entry.get("execution_id"))
        if callable(scripted):
            return scripted(args, caller, entry)
        if scripted is not None:
            return scripted
        return self.default(op, args, caller)

    def default(self, op, args, caller):
        if op == "attach":
            return {"ok": {}}
        if op == "secret_get" and (answer := self.secret_get(args, caller)) is not None:
            return answer
        if op == "renew":
            until = auth.now_ms() + LEASE_MS
            return {"ok": {attempt: {"lease_until": until} for attempt in args.get("attempts", [])}}
        if op == "push_deltas":
            return {"ok": [json.dumps({"ok": True}) for _ in args.get("deltas", [])]}
        if op == "complete":
            return {"ok": args.get("outcome", {}).get("output")}
        if op == "fail":
            return {"ok": args.get("outcome", {}).get("error", "")}
        if op == "fetch_artifact":
            bytes_ = self.artifacts.get(args.get("digest"))
            if bytes_ is None:
                return {"error": "not_found"}
            return {"ok": base64.b64encode(bytes_).decode()}
        if op == "egress_pin":
            return self.pin(args, caller)
        # A report naming a memory limit CYFR does not read is refused as
        # CYFR refuses it (Opus.Host): lost.
        if op == "runner_exited" and "memory" in args and args["memory"] not in ("cap", "machine", "either"):
            return {"error": "lost"}
        if op in ("take_rate", "record_denial", "release_child", *REPORTS):
            return {"ok": True}
        return {"error": "guest_error", "type": "dispatch_error", "message": "The scripted control plane has no answer for this call."}

    def secret_get(self, args, caller):
        """The `secret_get` answer for `args` from the calling attempt, as CYFR decides it (`Opus.Host`): the first
        need, by name, of the attempt's authority that declares the field; none is `secret_denied`, one CYFR only
        attaches `disclosure_refused`, and one it discloses the value minted for the field; None when none was."""
        field = args.get("field")
        execution_id = caller["execution_id"]
        needs = self.needs.get(execution_id, {})
        need = next((needs[name] for name in sorted(needs) if field in needs[name].get("fields", [])), None)
        if need is None:
            return secret_answer("secret_denied", field)
        if need.get("attach") and not need.get("disclose"):
            return secret_answer("disclosure_refused", field)
        value = self.secrets.get(execution_id, {}).get(field)
        return None if value is None else secret_answer("disclosed", field, value)

    def pin(self, args, caller):
        """The `egress_pin` answer for `args` from the calling attempt, as CYFR
        decides it: a redirect follows a pin this attempt was answered, to
        the same scheme and host; then the table's answer for the host, a
        pin naming the request's number."""
        request = auth.read_pin_request(args)
        if request is None:
            return {"error": "malformed"}
        url, purpose, from_, ask_no, _recheck = request
        scheme, host, port = auth.parse_url(url)
        now = auth.now_ms()
        with self.lock:
            if purpose == "redirect":
                held = self.pinned.get((caller["attempt"], from_))
                if held is None or held[2] < now or held[:2] != (host, scheme):
                    return {"error": "redirect_credentials"}
            answer = self.egress_table.get((host, caller["execution_id"]), self.egress_table.get((host, None), "resolution"))
            if answer in auth.PIN_REFUSALS:
                return {"error": answer}
            pin = {
                "ask_no": ask_no,
                "expires_at": now + auth.WINDOW_MS,
                "family": auth.ipaddress.ip_address(answer).version,
                "host": host,
                "id": "pin_" + auth.b64url(random.token_bytes(12)),
                "ip": answer,
                "port": port,
                "scheme": scheme,
            }
            self.pinned[(caller["attempt"], pin["id"])] = (host, scheme, now + 2 * auth.WINDOW_MS)
            self.pins.append({"purpose": purpose, "url": url, "from": from_, "execution_id": caller["execution_id"], **pin})
        return {"ok": pin}

    # ------------------------------------------------------------------
    # Attached requests
    # ------------------------------------------------------------------

    def attached_fetch(self, handler, args, call, seal_key, entry):
        """An attached request made as CYFR makes it: a refusal before
        admission is answered (and returned) as one sealed answer naming the
        call id; an admitted one is answered here as streamed frames, and
        None is returned."""
        call_id = args.get("call_id")
        if not auth.valid_call_id(call_id):
            return {"error": "malformed"}

        def refused(kind, message=None):
            entry["refused"] = kind
            return {"error": "guest_error", "type": kind, "message": message or ATTACHED_REFUSALS[kind], "call_id": call_id}

        for pair in args.get("headers") or []:
            refusal = auth.attached_header_refusal(pair[0], RESERVED_HEADERS)
            if refusal == "credential_header_refused":
                return refused(refusal)
            if refusal:
                return refused(refusal, f"An attached request cannot set the {pair[0]} header.")
        connection = args.get("connection")
        url = args.get("url")
        entry["attached"] = {"connection": connection, "url": url}
        grant = self.attached.get(call["execution_id"], {}).get(connection)
        if grant is None:
            return refused("connection_not_granted")
        parsed = auth.parse_url(url)
        if parsed is None or parsed[1] not in grant["hosts"]:
            return refused("destination_mismatch")

        _scheme, host, port = parsed
        value, rule = grant["value"], grant["attach"]
        rendered = rule["template"].replace("{value}", value)
        parts = urllib.parse.urlsplit(url)
        target = parts.path or "/"
        query = parts.query
        headers = [(name, header_value) for name, header_value in args.get("headers") or []]
        if rule["in"] == "header":
            headers.append((rule["name"], rendered))
        else:
            member = urllib.parse.urlencode({rule["name"]: rendered})
            query = f"{query}&{member}" if query else member
        if query:
            target = f"{target}?{query}"
        body = base64.b64decode(args["body"]) if args.get("body") else None

        frames = []
        seq = 0

        def frame(kind, plaintext):
            nonlocal seq
            frames.append(auth.seal_frame(seal_key, call_id, seq, kind, plaintext))
            seq += 1

        try:
            upstream = http.client.HTTPConnection(self.upstream_host, port, timeout=10)
            upstream.putrequest(args["method"], target, skip_host=True, skip_accept_encoding=True)
            upstream.putheader("Host", f"{host}:{port}")
            for name, header_value in headers:
                upstream.putheader(name, header_value)
            if body is not None:
                upstream.putheader("Content-Length", str(len(body)))
            upstream.endheaders(body)
            response = upstream.getresponse()
            status, answer_headers, answer_body = response.status, response.getheaders(), response.read()
            upstream.close()
        except (OSError, http.client.HTTPException) as error:
            entry["attached"]["failed"] = type(error).__name__
            frame("error", json.dumps({"type": "http_error", "message": "The upstream could not be reached."},
                                      separators=(",", ":")).encode())
        else:
            masked = [[name, header_value.replace(value, MASK)] for name, header_value in answer_headers]
            frame("head", json.dumps({"status": status, "headers": masked}, separators=(",", ":")).encode())
            answer_body = answer_body.replace(value.encode(), MASK.encode())
            for start in range(0, len(answer_body), auth.MAX_CHUNK_BYTES):
                frame("chunk", answer_body[start : start + auth.MAX_CHUNK_BYTES])
            frame("end", b"")
            entry["attached"]["status"] = status

        entry["answered"] = "frames"
        entry["answered_t"] = self.elapsed()
        try:
            handler.send_response(200)
            handler.send_header("content-type", FRAMES_CONTENT_TYPE)
            handler.send_header("transfer-encoding", "chunked")
            handler.end_headers()
            for one in frames:
                handler.wfile.write(b"%x\r\n" % len(one) + one + b"\r\n")
                handler.wfile.flush()
            handler.wfile.write(b"0\r\n\r\n")
            handler.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError) as error:
            entry["answered"] = f"unread: {type(error).__name__}"
        return None

    @staticmethod
    def encode(answer):
        """An answer as the wire writes it, `v` first."""
        answer = answer if isinstance(answer, dict) else {"ok": answer}
        return {"v": 4, **{k: v for k, v in answer.items() if k != "v"}}

    @staticmethod
    def answer_plain(handler, status, answer, close=False):
        encoded = json.dumps(ControlPlane.encode(answer), separators=(",", ":")).encode()
        try:
            handler.send_response(status)
            handler.send_header("content-type", "application/json")
            handler.send_header("content-length", str(len(encoded)))
            if close:
                handler.send_header("connection", "close")
                handler.close_connection = True
            handler.end_headers()
            handler.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    @staticmethod
    def refuse(handler, status, error):
        """A listener's refusal, plain, on a connection it closes: whatever
        of the body is unread is never read."""
        ControlPlane.answer_plain(handler, status, {"error": error}, close=True)

    # ------------------------------------------------------------------
    # Minting
    # ------------------------------------------------------------------

    def mint(self, boot, ref, wasm, call, athanor_id, timeout_ms, secrets=None, parent=None, lease_ms=LEASE_MS, authority=None, attached=None,
             libraries=0):
        """An attempt of reagent `ref` on this control plane, as CYFR mints one for the worker service on `boot`, under
        `authority` (the zero authority when None): its input is the call document `call`, `{"function", "args"}`
        (Prima.Call), whose bytes' digest the assignment signs. `libraries` is how many libraries are composed into
        the reagent, which the assignment carries only when there are some (Prima.Assignment).
        `attached` names the connections its attached requests may make: each a need's name to
        `{"value", "attach": {"in", "name", "template"}, "hosts": [host]}`. `secrets` holds the value of each field a
        need of `authority` discloses, which its get is answered (`secret_get`)."""
        now = auth.now_ms()
        execution_id = auth.new_id("exec")
        attempt_id = auth.new_id("att")
        input_json = json.dumps(call, separators=(",", ":"))
        artifact_digest = auth.digest(wasm)
        attempt = {
            "athanor_id": athanor_id,
            "execution_id": execution_id,
            "attempt": attempt_id,
            "fence": 1,
            "generation": self.generation,
            "service": self.service,
        }
        wire = {
            "v": 1,
            "generation": self.generation,
            "service": self.service,
            "boot": boot,
            "member": self.member,
            "host_url": self.container_url,
            "issued_at": now,
            "claim_by": now + auth.CLAIM_WINDOW_MS,
            "execution_id": execution_id,
            "attempt": attempt_id,
            "fence": 1,
            "root_execution_id": parent["root_execution_id"] if parent else execution_id,
            "athanor_id": athanor_id,
            "actor": ACTOR,
            "authority": authority or ZERO_AUTHORITY,
            "reagent": {"ref": ref, "digest": artifact_digest, "declared_needs": []},
            "input_digest": auth.digest(input_json.encode()),
            "timeout_ms": timeout_ms,
            "deadline": now + timeout_ms,
            "lease_until": now + lease_ms,
        }
        if parent:
            wire["parent_execution_id"] = parent["execution_id"]
        if libraries:
            wire["reagent"]["libraries"] = libraries
        call_key = auth.attempt_call_key(self.root, attempt)
        seal_key = auth.attempt_seal_key(self.root, attempt)
        token = auth.sign_assignment(wire, auth.assign_key(self.root))
        sealed = auth.seal_attempt_keys(self.dispatch_seal_key, attempt, call_key, seal_key)
        self.artifacts[artifact_digest] = wasm
        if secrets:
            self.secrets[execution_id] = dict(secrets)
        self.needs[execution_id] = ((authority or ZERO_AUTHORITY).get("resources") or {}).get("needs") or {}
        if attached:
            self.attached[execution_id] = {name: dict(grant) for name, grant in attached.items()}
        return {
            **attempt,
            "boot": boot,
            "token": token,
            "sealed_keys": sealed,
            "input": input_json,
            "digest": artifact_digest,
            "issued_at": now,
            "deadline": wire["deadline"],
            "lease_until": wire["lease_until"],
            "timeout_ms": timeout_ms,
            "call_key": call_key,
            "seal_key": seal_key,
            "root_execution_id": wire["root_execution_id"],
        }

    def child_answer(self, child):
        """The `admit_child` answer for a minted `child`: its assignment, its keys sealed with the parent's seal key and its
        input, as `tests/fixtures/host_api.json`'s admitted connection cases answer one."""

        def answer(args, caller, entry):
            parent_seal = auth.attempt_seal_key(self.root, caller)
            sealed = auth.seal_attempt_keys(parent_seal, child, child["call_key"], child["seal_key"])
            return {"ok": {"assignment": child["token"], "attempt_keys": sealed, "input": child["input"]}}

        return answer

    # ------------------------------------------------------------------
    # The worker service's requests
    # ------------------------------------------------------------------

    def request(self, base_url, op, args, timeout=35):
        body = auth.request_body(op, args).encode()
        fields = {"service": self.service, "boot": self.boot, "ts": auth.now_ms(), "nonce": auth.nonce()}
        header = auth.request_header(self.dispatch_key, fields, body)
        request = urllib.request.Request(
            f"{base_url}/worker/v1/{op}",
            data=body,
            method="POST",
            headers={"x-cyfr-auth": header, "content-type": "application/json"},
        )
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return response.status, json.loads(response.read())
        except urllib.error.HTTPError as error:
            raw = error.read()
            try:
                return error.code, json.loads(raw)
            except ValueError:
                return error.code, {"raw": raw.decode(errors="replace")}
        except (urllib.error.URLError, socket.timeout, OSError) as error:
            return None, {"unreachable": str(error)}

    def status(self, base_url):
        return self.request(base_url, "status", {}, timeout=10)

    def start(self, base_url, attempt):
        return self.request(base_url, "start", {"assignment": attempt["token"], "input": attempt["input"], "sealed_keys": attempt["sealed_keys"]})

    def kill(self, base_url, execution_id):
        return self.request(base_url, "kill", {"execution_id": execution_id}, timeout=10)
