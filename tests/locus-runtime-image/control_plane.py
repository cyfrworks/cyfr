# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""A home as the runtime image tests script it: everything its Locus asks of
it, and everything it asks of its Locus, over the one stream it makes to it.
The stream itself is the keeper's own (Home, below: a Go program of
apps/locus/keeper/internal/runtime/runtimetest/home, built here), which dials
the runtime's port, holds it to the key its public file gives and says the
home's hello; what goes over it is this plane's. Each call is verified as CYFR
verifies it: a runner's under the attempt's call key, its sealed body opened
and its answer sealed back, under the tests' own root, which is the home's
secret; a report of the service's own carries no header, since whose the
stream is was settled by the hello. Each is recorded with its time, and
answered from a script.

The wire is versioned: every body and answer this plane writes carries
`"v": 5` first; a header at another version is answered
`401 {"v":5,"error":"unknown_version"}`; and a body that opens without `v`, or
at another version, is answered `400` `unknown_version` before its `op` is
read. Every other header refusal is `401 lost`, as CYFR answers it.

Every id this plane gives names its home first, `<home>/<id>`, and every
assignment the opening of the home this plane is (`member`).

A guest's outbound target is an `egress_pin` host call, answered from a table
the test sets (`egress`): a host pinned to an address, as a pin naming the
URL's own scheme, host and port, or refused by name (`denied`, `metadata`,
`resolution`, `redirect_credentials`); a host the table does not name does not
resolve. A `redirect` names, as `from`, a pin this plane answered the same
attempt within two windows, and keeps its scheme and host, or it is
`redirect_credentials`, as CYFR decides it. Every pin answered is kept
(`pins`).

A guest's request naming a connection is an `attached_fetch` host call, made
by this plane as CYFR makes it: a connection the attempt was minted with
(`mint`'s `attached`) has a value, the rule that attaches it and the hosts it
may go to. A request carrying a credential header, or a header that routes,
frames or overrides it (the rosters of `contracts/vectors/host_api.json`), a
connection the attempt does not hold and a host outside the connection's are
each refused as one sealed `guest_error` naming the request's `call_id`.
Otherwise the rule is applied, the request is made to the local upstream (this
machine, at the address the upstream's listener binds, `upstream_host`, and
the URL's port, the URL's host kept for `Host`), the value is masked out of
the answer's header values and body, and the answer goes back as frames
sealed for the call id, of no length said before, the `end` last. Its record
names the connection and the URL, never the value.

A guest's read of a credential field is a `secret_get` host call, decided as
CYFR decides it (crates/opus/src/host/secrets.rs) under the attempt's
authority, whose `needs` declare each need's fields and whether CYFR only
attaches it: a field no need declares is refused `secret_denied`, and one of a
need CYFR only attaches `disclosure_refused`, both before any question; a
field a need discloses is answered the value `mint`'s `secrets` holds for it,
as CYFR answers it once the person's standing answer covers the get. The value
is sealed as the home's teller seals it, to the key the get names
(tests/recipient.py): one the plane's Locus did not sign for, as its public
file says who that is, is refused `disclosure_refused`. Each
answer is the shape `contracts/vectors/host_api.json`'s guarded secret cases
write (`secret_answer`). An attach discloses nothing: it is answered an empty
object, as CYFR answers it.

`mint` makes an attempt as CYFR would — its keys, a signed assignment, the
keys sealed for the worker service, the artifact the runner fetches by the
assignment's digest, the field values its gets disclose and the
connections its attached requests may name — and `start`,
`kill`, `status` and `pool` ask the service. `script` sets what an operation
answers for one execution or for all: a value the runner reads as
`{"v": 5, "ok": value}`, a refusal, `DROP` (an answer that never comes, which
the runner's client counts as lost), a `Raw` status and body written as
given, unsealed, as a refusal before the call is read is, or a function of the
request that answers any of those. `join` says where the plane's Locus is, which
it then keeps a stream to while it serves: `stop` ends the stream, as when
CYFR is gone, and `serve` makes one again as the same opening.
"""

import base64
import http.client
import json
import os
import secrets as random
import subprocess
import sys
import threading
import time
import urllib.parse

# tests/, which holds the image suites' shared plumbing.
_TESTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TESTS not in sys.path:
    sys.path.append(_TESTS)

import imagesuite  # noqa: E402
import recipient  # noqa: E402
import worker_auth as auth  # noqa: E402

DROP = object()


class Raw:
    """An answer of `status` and `body` written as given, unsealed: a refusal of a call that was not read, whose body
    CYFR's client reads as no answer of its own."""

    def __init__(self, status, body):
        self.status = status
        self.body = body


class Frames:
    """An answer of the pieces `pieces`, in order, of no length said before: an attached request's sealed frames."""

    def __init__(self, pieces):
        self.pieces = pieces


LEASE_MS = 60_000
# The authority every minted assignment carries: the zero authority, as
# `contracts/vectors/worker_auth.json` spells it on the wire.
ZERO_AUTHORITY = {
    "activation": {},
    "budget": {"id": "bgt_AAAAAAAAAAHKmY6r"},
    "chain": [],
    "cursor": "unbound",
    "depth": 0,
}
ACTOR = {"authenticated": True, "user_id": "usr_worker_image_test"}
MASK = "[REDACTED]"
# A worker service's own reports, under no header: a runner's exit and its
# runners' operator events, each answered plain and recorded.
REPORTS = ("runner_exited", "report_events")
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "contracts", "vectors", "host_api.json")) as _vectors:
    HOST_VECTORS = json.load(_vectors)
# The headers an attached request may not set beyond the credential roster:
# those that route or frame it and those that override it, as
# `contracts/vectors/host_api.json` lists them.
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
# The calls whose answer discloses a credential's value.
DISCLOSURES = ("oauth_token", "secret_get")


def secret_answer(said, field, value=None):
    """CYFR's answer to a `secret_get` of `field` that asks nobody, as the vectors write it: `disclosed` with the
    field's `value`, which `take` seals, or the refusal `said` (`secret_denied`, `disclosure_refused`) naming the field."""
    shape = SECRET_SHAPES[said]
    if said == "disclosed":
        return {**shape, "ok": value}
    return {**shape, "message": field}

# The sentences CYFR refuses an attached request with.
ATTACHED_REFUSALS = {
    "credential_header_refused": "A request that names a connection carries no credential header.",
    "connection_not_granted": "This connection is none of your own vault entries the reagent can use; name one of them, or none.",
    "destination_mismatch": "The request goes outside the destination its credential is bound to.",
}


KEEPER = os.path.join(imagesuite.ROOT, "apps", "locus", "keeper")
# How long Locus may take to answer a question of the home's.
ASK_S = 35
_built = []


def _home_program():
    """The home's end of the stream, built once a run from this checkout."""
    if not _built:
        folder = imagesuite.temporary_directory("cyfr-home-")
        path = os.path.join(folder, "home")
        built = subprocess.run(["go", "build", "-o", path, "./internal/runtime/runtimetest/home"], cwd=KEEPER,
                               env={**os.environ, "CGO_ENABLED": "0"}, capture_output=True, text=True)
        if built.returncode != 0:
            sys.exit(f"FAIL: the home's end of the stream was not built\n{built.stdout}{built.stderr}")
        _built.append(path)
    return _built[0]


class Home:
    """The plane's end of the stream to the Locus at `address`, whose public file is the text `public`: it dials until
    it is welcomed, and again whenever its stream is over, until `close`."""

    def __init__(self, plane, address, public):
        self.plane = plane
        self.lock = threading.Lock()
        self.number = 0
        # What waits for a word of the program's, by the word and its number,
        # and the words nobody waited for yet.
        self.waiting = {}
        self.early = {}
        self.over = False
        self.program = subprocess.Popen([_home_program()], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.say({"address": address, "public": public, "home": plane.home, "activation": plane.member,
                  "generation": plane.generation, "secret": plane.root.hex(), "service": plane.service})
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def say(self, order):
        line = json.dumps(order, separators=(",", ":")).encode() + b"\n"
        with self.lock:
            self.program.stdin.write(line)
            self.program.stdin.flush()

    def read(self):
        for line in self.program.stdout:
            news = json.loads(line)
            for word in ("reply", "answered"):
                if word in news:
                    with self.lock:
                        waits = self.waiting.pop((word, news[word]), None)
                        if waits:
                            waits["news"] = news
                            waits["came"].set()
                        else:
                            self.early[(word, news[word])] = news
            if "asked" in news:
                threading.Thread(target=self.answer, args=(news,), daemon=True).start()
            for word in ("up", "down", "refused"):
                if word in news:
                    self.plane.streamed(word, news[word])
        with self.lock:
            self.over = True
            waiting, self.waiting = self.waiting, {}
        for waits in waiting.values():
            waits["came"].set()
        self.plane.streamed("down", "the home is gone")

    def heard(self, word, number, order, within):
        """The program's word of `number` once `order` was said, or one of an error."""
        waits = {"came": threading.Event()}
        with self.lock:
            if (word, number) in self.early:
                return self.early.pop((word, number))
            if self.over:
                return {"error": "the home is gone"}
            self.waiting[(word, number)] = waits
        try:
            self.say(order)
        except (OSError, ValueError):
            return {"error": "the home is gone"}
        waits["came"].wait(within)
        return waits.get("news", {"error": "the home is gone"})

    def ask(self, op, body, within_s):
        """Locus's status and answer to `body` asked as `op`: no status, and why, where it gave none."""
        with self.lock:
            self.number += 1
            number = self.number
        news = self.heard("reply", number, {"ask": number, "op": op, "within_ms": int(within_s * 1000),
                                            "body": base64.b64encode(body).decode()}, within_s + 5)
        if "error" in news:
            return None, news["error"]
        return news["status"], base64.b64decode(news.get("body", ""))

    def answer(self, asked):
        """Answers what Locus asked as the plane does, and writes down an answer nobody took."""
        answer, entry = self.plane.take(asked["op"], asked.get("header"), base64.b64decode(asked.get("body", "")))
        order = {"answer": asked["asked"]}
        if answer is DROP:
            order["lost"] = True
        elif isinstance(answer, Frames):
            order.update(status=200, pieces=[base64.b64encode(piece).decode() for piece in answer.pieces])
        else:
            order.update(status=answer.status, body=base64.b64encode(answer.body).decode())
        news = self.heard("answered", asked["asked"], order, 60)
        if "error" in news and entry is not None:
            entry["answered"] = f"unread: {news['error']}"

    def close(self):
        """Ends the stream, as when the home is gone."""
        try:
            self.program.stdin.close()
        except OSError:
            pass
        try:
            self.program.wait(10)
        except subprocess.TimeoutExpired:
            self.program.kill()
        self.reader.join(5)


class ControlPlane:
    def __init__(self, root, service, generation=1):
        # The home the plane is, which every id it gives begins with, and its
        # secret, the root its keys with its Locus come of.
        self.home = imagesuite.Home().id
        self.root = root
        self.service = service
        self.generation = generation
        self.worker_key = auth.worker_key(root, service)
        self.dispatch_seal_key = auth.dispatch_seal_key(self.worker_key)
        # Which opening of its home this plane is: what every assignment it
        # issues names, and what every host call of those attempts and every
        # exit its Locus reports must name to be answered here.
        self.member = auth.new_id("activation")
        # This machine's address as a container reaches it, read when the
        # plane first serves, and the one the plane makes an attached request
        # to: a listener reached by the plane alone binds the loopback; one a
        # container reaches as well binds the gateway, and its case names
        # that address here.
        self.host = None
        self.upstream_host = "127.0.0.1"
        self.lock = threading.Condition()
        self.requests = []
        self.scripts = {}
        self.artifacts = {}
        # The field values a get may be disclosed, and the needs the
        # attempt's authority declares, by execution.
        self.secrets = {}
        self.needs = {}
        self.attached = {}
        # What `egress_pin` answers, by (host, execution_id or None): an IP
        # literal, or a refusal name.
        self.egress_table = {}
        # Every pin answered, oldest first, and the pins a redirect may
        # follow, by (attempt, id): (host, scheme, keep_until).
        self.pins = []
        self.pinned = {}
        # Where its Locus is, while it serves the stream to it, what that
        # stream was welcomed with while it is up, and every word of it:
        # `up`, `down` or `refused`, each with its time.
        self.serving = False
        self.locus = None
        self.stream = None
        self.up = None
        self.streams = []
        self.epoch = time.monotonic()

    # ------------------------------------------------------------------
    # Serving
    # ------------------------------------------------------------------

    def serve(self):
        """Keeps a stream to the plane's Locus from now on, once `join` says where it is."""
        if self.host is None:
            self.host = imagesuite.bridge_gateway()
            _home_program()
        self.serving = True
        if self.locus and self.stream is None:
            self.stream = Home(self, *self.locus)
        return self

    def join(self, address, public):
        """The plane's Locus is at `address`, `host:port`, and is who the text `public` says."""
        if self.locus != (address, public):
            self.leave()
            self.locus = (address, public)
        if self.serving:
            self.serve()

    def leave(self):
        """Ends the stream there is."""
        stream, self.stream = self.stream, None
        if stream:
            stream.close()

    def stop(self):
        """Ends the stream and makes none until `serve`: the home is gone."""
        self.serving = False
        self.leave()

    def streamed(self, word, said):
        with self.lock:
            if word == "down" and self.up is None:
                return
            self.up = said if word == "up" else None
            self.streams.append({"t": self.elapsed(), "at": time.time(), "is": word, "said": said})
            self.lock.notify_all()

    def wait_streamed(self, word, timeout, after=0.0):
        """The first `word` of the stream (`up`, `down`, `refused`) after `after`."""
        return self.wait_for(lambda: next((s for s in self.streams if s["is"] == word and s["t"] > after), None), timeout,
                             f"the home's stream to be {word}")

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

    def take(self, op, header, body):
        """The plane's answer to one call of `op`, as its Locus has it over the stream: a `Raw` status and bytes,
        `Frames`, or `DROP`; and what was recorded of it, None for a call that was not read."""
        if op not in HOST_VECTORS["timeouts_ms"]:
            return self.refuse(404, "not_found"), None
        if op in REPORTS:
            return self.take_report(op, header, body)
        now = auth.now_ms()
        # What the header alone decides is refused before the body is opened.
        verified, refusal = auth.verify_host_call_header(self.root, header, now, self.generation, self.member)
        if refusal:
            self.record({"op": op, "refused": refusal})
            return self.refuse(401, "unknown_version" if refusal == "unknown_version" else "lost"), None
        call, body_hash = verified
        if not auth.verify_body(body_hash, body):
            self.record({"op": op, "refused": "bad_mac"})
            return self.refuse(401, "lost"), None
        seal_key = auth.attempt_seal_key(self.root, call)
        plain = auth.open_call(seal_key, "body", call, body.decode(errors="replace"))
        if plain is None:
            self.record({"op": op, "refused": "unsealable", "execution_id": call["execution_id"]})
            return self.refuse(401, "lost"), None
        # The version is read before the operation.
        args, refusal = auth.read_body(op, plain)
        if refusal:
            self.record({"op": op, "refused": refusal, "execution_id": call["execution_id"]})
            return self.refuse(400, refusal), None
        # Whom a value is to be sealed to is recorded beside the arguments: it is another of each attempt's.
        to = args.pop("recipient", None)
        entry = {"op": op, "caller": call, "args": args, "execution_id": call["execution_id"], "runner": call["runner"]}
        if op in DISCLOSURES:
            entry["recipient"] = to
        self.record(entry)
        if op in DISCLOSURES and not self.vouched(to, call):
            answer = secret_answer("disclosure_refused", args.get("field") or args.get("provider"))
        elif op == "attached_fetch" and self.scripted(op, entry["execution_id"]) is None:
            answer = self.attached_fetch(args, call, seal_key, entry)
        else:
            answer = self.answer_for(op, args, call, entry)
        if answer is DROP:
            entry["answered"] = "dropped"
            return DROP, entry
        if isinstance(answer, Frames):
            entry["answered"] = "frames"
        elif isinstance(answer, Raw):
            entry["answered"] = f"raw {answer.status}"
        else:
            encoded = self.encode(answer)
            if op in DISCLOSURES and "ok" in encoded:
                encoded["ok"] = recipient.seal(auth.aes_gcm_encrypt, to["public_key"], recipient.RUNNER,
                                               recipient.runner_context(call), encoded["ok"].encode())
            admits = encoded.pop("admits", None)
            sealed = auth.seal_call(seal_key, "answer", call, json.dumps(encoded, separators=(",", ":")).encode())
            if admits is not None:
                admits = json.dumps(self.encode({"ok": admits}), separators=(",", ":")).encode()
                sealed = auth.seal_call(seal_key, "admits", call, admits) + "." + sealed
            entry["answered"] = "ok" if "ok" in encoded else encoded.get("error")
            answer = Raw(200, sealed.encode())
        entry["answered_t"] = self.elapsed()
        return answer, entry

    def vouched(self, to, call):
        """Whether the plane's Locus signed that the key of `to` is the runner's that makes `call`."""
        if self.locus is None or not to:
            return False
        said = recipient.runner_statement(to["public_key"], call)
        return recipient.is_signed(self.locus[1], said, to["signature"])

    def take_report(self, op, header, body):
        """A report of the service's own, whose stream it came by: it carries no header, and one of a runner's exit
        names the opening whose attempts the runner held."""
        args, refusal = auth.read_body(op, body)
        if header:
            refusal = "malformed"
        if refusal:
            self.record({"op": op, "refused": refusal})
            return self.refuse(400, refusal), None
        reporter = self.up or {}
        entry = {"op": op, "report": {"service": reporter.get("service"), "boot": reporter.get("boot")}, "args": args,
                 "attempts": args.get("attempts", [])}
        self.record(entry)
        if op == "runner_exited" and args.get("member") != self.member:
            answer = {"error": "lost"}
        else:
            answer = self.answer_for(op, args, None, entry)
        encoded = self.encode(answer)
        entry["answered"] = "ok" if "ok" in encoded else encoded.get("error")
        entry["answered_t"] = self.elapsed()
        return Raw(200, json.dumps(encoded, separators=(",", ":")).encode()), entry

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
        # CYFR refuses it: lost.
        if op == "runner_exited" and "memory" in args and args["memory"] not in ("cap", "machine", "either"):
            return {"error": "lost"}
        if op in ("take_rate", "record_denial", "release_child", *REPORTS):
            return {"ok": True}
        return {"error": "guest_error", "type": "dispatch_error", "message": "The scripted control plane has no answer for this call."}

    def secret_get(self, args, caller):
        """The `secret_get` answer for `args` from the calling attempt, as CYFR decides it: the first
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

    def attached_fetch(self, args, call, seal_key, entry):
        """The answer to an attached request made as CYFR makes it: a refusal
        before admission is one answer naming the call id, an admitted one
        its sealed frames."""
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

        return Frames(frames)

    @staticmethod
    def encode(answer):
        """An answer as the wire writes it, `v` first."""
        answer = answer if isinstance(answer, dict) else {"ok": answer}
        return {"v": 5, **{k: v for k, v in answer.items() if k != "v"}}

    @staticmethod
    def refuse(status, error):
        """A refusal of a call that was not read, plain."""
        return Raw(status, json.dumps(ControlPlane.encode({"error": error}), separators=(",", ":")).encode())

    # ------------------------------------------------------------------
    # Minting
    # ------------------------------------------------------------------

    def id(self, local):
        """The id this home writes `local` as; one it wrote is itself."""
        return local if local.startswith(self.home + "/") else f"{self.home}/{local}"

    def mint(self, boot, ref, wasm, call, athanor_id, timeout_ms, secrets=None, parent=None, lease_ms=LEASE_MS, authority=None, attached=None,
             libraries=0):
        """An attempt of reagent `ref` on this control plane, as CYFR mints one for the worker service on `boot`, under
        `authority` (the zero authority when None): its input is the call document `call`, `{"function", "args"}`,
        whose bytes' digest the assignment signs. `libraries` is how many libraries are composed into
        the reagent, which the assignment carries only when there are some.
        `attached` names the connections its attached requests may make: each a need's name to
        `{"value", "attach": {"in", "name", "template"}, "hosts": [host]}`. `secrets` holds the value of each field a
        need of `authority` discloses, which its get is answered (`secret_get`)."""
        now = auth.now_ms()
        execution_id = self.id(auth.new_id("exec"))
        attempt_id = self.id(auth.new_id("att"))
        athanor_id = self.id(athanor_id)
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
        """The `admit_child` answer for a minted `child`: what admits it, its assignment and its keys sealed with the parent's
        seal key, and beside that its attempt and its input, as `contracts/vectors/host_api.json`'s admitted connection cases answer one."""

        def answer(args, caller, entry):
            parent_seal = auth.attempt_seal_key(self.root, caller)
            sealed = auth.seal_attempt_keys(parent_seal, child, child["call_key"], child["seal_key"])
            return {"ok": {"attempt": child["attempt"], "input": child["input"]},
                    "admits": {"assignment": child["token"], "attempt_keys": sealed}}

        return answer

    # ------------------------------------------------------------------
    # The worker service's requests
    # ------------------------------------------------------------------

    def ask(self, op, body, timeout=ASK_S):
        """Its Locus's status and answer to `body` asked as `op` over the stream; no status, and why, where the plane has
        no stream or nobody can say."""
        stream = self.stream
        if stream is None:
            return None, {"unreachable": "the home has no stream"}
        status, answer = stream.ask(op, body.encode(), timeout)
        if status is None:
            return None, {"unreachable": answer}
        try:
            return status, json.loads(answer)
        except ValueError:
            return status, {"raw": answer.decode(errors="replace")}

    def request(self, op, args, timeout=ASK_S):
        return self.ask(op, auth.request_body(op, args), timeout)

    def status(self):
        return self.request("status", {}, timeout=10)

    def start(self, attempt):
        return self.request("start", {"assignment": attempt["token"], "input": attempt["input"], "sealed_keys": attempt["sealed_keys"]})

    def kill(self, execution_id):
        return self.request("kill", {"execution_id": execution_id}, timeout=10)

    def pool(self, after=0):
        """What this home's runs used of its Locus's machine, after the rev `after`."""
        return self.ask("pool", imagesuite.pool_body(after), timeout=30)
