#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The cyfr.run stand-in, a tool for the proofs only. It answers for cyfr.run's
# registry, its identity directory and, with --pages, its account pages on one
# plain-HTTP listener, and it checks no signature on any registry request or
# directory entry and enforces no rate window or quota: a request is read for
# its fields alone, and one about keys for the form of its signature too, which
# is a passkey's. CYFR verifies every chain it reads from a directory, so
# honest use behaves as at cyfr.run. It is the account service of each release
# cell (tests/release-boot/release.sh), of the proofs that start a stack of
# their own, and of the install-screen proof's box, in its guest, on TLS of
# its own (--tls, tests/install-screen-proof/lib.sh `account_standin`).
# cyfr.run's own tests prove the signed requests at the real registry.
#
#   python3 -I tests/registry-stand-in/standin.py --address A --port P \
#     --state FILE --ready-file R [--origin URL] [--directory URL] \
#     [--pages DIR] [--tls CERT KEY] [--also-tls A:P CERT KEY]
#
# It listens on A:P (P 0 takes a free port) and writes the port it took,
# and a line feed, to R once it serves. It stops on SIGTERM and SIGINT.
# With --tls its listener speaks TLS with the certificate CERT (a PEM
# file, its chain after it) and the key KEY, where no front stands; each
# connection's handshake is made in the thread that answers it. With
# --also-tls it listens at a second address too, on TLS, and answers there
# as it does at its first: for a CYFR that reads its directory over https
# itself, beside browsers that reach it through a front. Its origin
# is --origin URL, the https origin a front or its own TLS reaches it at,
# such as https://dir.test, else its own listener, http://A:P, or
# https://A:P with --tls.
#
# The registry (the shapes of contracts/vectors/registry_wire.json):
#   GET  /v1/handles/{h}               the handle's answer, cyfr-handle/v1,
#                                      or HANDLE_NOT_FOUND
#   GET  /v1/identities/{id}/handle    the same for the one name {id} holds,
#                                      or HANDLE_NOT_FOUND
#   GET  /v1/legal/version             {"policy_version", "policies"}
#   GET  /v1/legal/terms/{version}     the terms as cyfr.run serves them,
#                                      {"name", "title", "content_markdown",
#                                      "policy_version"}, at the address the
#                                      configuration names; 404 for any other
#                                      version
#   POST /v1/legal/accept              a signed policy.accept, 201
#                                      {"accepted_at", "policy_version"}, or 200
#                                      for a version accepted before
#   POST /v1/namespaces/personal/claim a signed handle.claim, 201 {"handle",
#                                      "identifier"}, or 200 for a name the
#                                      identifier already holds; a name another
#                                      identifier holds is SLUG_TAKEN, the
#                                      reserved name (RESERVED_NAME) is
#                                      RESERVED and its lookup
#                                      HANDLE_NOT_FOUND, as at cyfr.run
#   POST /v1/tokens/mint, /list, /revoke
#                                      a signed tokens.mint, tokens.list or
#                                      tokens.revoke, each with a passkey's
#                                      assertion: a key of the one name the
#                                      identifier holds, whose text is answered
#                                      this once and kept nowhere, the keys it
#                                      made that stand, and the end of one. Its
#                                      keys push nothing: the stand-in has no
#                                      entries
#   GET  /account/config.json          the account service's configuration:
#                                      its directory, its origin as the
#                                      registry, and its policy, under its
#                                      origin, which a first claim needs
#                                      accepted
#   GET  /.well-known/cyfr-registry.json
#                                      the registry's discovery, as cyfr.run
#                                      answers it: the host entries are
#                                      published to and got from, here its own
#   GET  /account/{name}               with --pages DIR, the account pages
#                                      of that built bundle
#                                      (web/account/dist): new, sign, app,
#                                      recover, passkeys and publishing from
#                                      their .html files, and sw.js, account.js,
#                                      open.js and account.css, each with the quoted
#                                      SHA-256 hex of its bytes as ETag,
#                                      answered 304 to an If-None-Match
#                                      naming it, weakly or not, or naming *;
#                                      any other name is 404. Every /account/ answer then
#                                      carries cyfr.run's headers for the
#                                      pages: no referrer, a cache that
#                                      revalidates, and a CSP that lets them
#                                      load their own script and style and
#                                      talk to the origin. Without --pages
#                                      no page is served.
#   GET  /open                         with --pages DIR, the page that a
#                                      CYFR's private link is sent as
#                                      (open.html), under cyfr.run's headers
#                                      for it: no referrer, kept nowhere, out of
#                                      the hands of a page that opened it, and
#                                      a CSP that lets it load its one script
#                                      and the stylesheet and talk to nobody
# A signed request carries no directory, so, as the real registry reads
# every identity at its one configured directory, every handle answer names
# the stand-in's one directory: --directory URL, else its origin, whose
# directory routes it serves. The registry it names is the host CYFR asks:
# the origin's host with --origin, else A.
#
# The directory (the shapes of contracts/vectors/directory_wire.json,
# cyfr-directory/v2 over cyfr-identity/v2 entries):
#   POST /directory/v1/register, POST /directory/v1/{identifier}/append,
#   GET /directory/v1/{identifier}?after=N and
#   GET /directory/v1/{identifier}/from/{hash}.
# A write answers its result: created, accepted, or exists for an entry
# already the one after its prev, with the current head. It decides every
# refusal the vectors name that needs no signature: stale_head,
# duplicate_key (it lists each log's kids from its entries), broken_link,
# a key that is no passkey, an entry of the wrong kind for its route, wrong_directory (a genesis
# naming another directory than its own), a passkey's maker (`aaguid`)
# in another spelling, a body over 16 KiB (413),
# not_found and gone. POST /stand-in/tombstone/{identifier} is its
# operator's tombstone, the stand-in's alone: cyfr.run's is an
# administrator's action, and a CYFR closes no account.
#
# A GET of a route it does not own answers 404, and any other method on
# one answers 405: nothing is forwarded, and nothing leaves the machine.
#
# The state file holds the policy acceptances, the names, the publishing keys
# without their text, the logs and the tombstoned identifiers, written after every write, and the directory URL
# the stand-in serves under "directory", recorded when the file is made; a
# start naming another directory than the file's refuses.

import argparse
import base64
import hashlib
import http.server
import json
import os
import re
import signal
import ssl
import sys
import threading
import time
import urllib.parse
import uuid

MAX_BODY = 16_384
# Each account page served with --pages: its name under /account/, its
# file in the bundle and its type, as CYFR builds and cyfr.run serves them.
PAGES = [
    ("new", "new.html", "text/html; charset=utf-8"),
    ("sign", "sign.html", "text/html; charset=utf-8"),
    ("app", "app.html", "text/html; charset=utf-8"),
    ("recover", "recover.html", "text/html; charset=utf-8"),
    ("passkeys", "passkeys.html", "text/html; charset=utf-8"),
    ("publishing", "publishing.html", "text/html; charset=utf-8"),
    ("sw.js", "sw.js", "text/javascript; charset=utf-8"),
    ("account.js", "account.js", "text/javascript; charset=utf-8"),
    ("open.js", "open.js", "text/javascript; charset=utf-8"),
    ("account.css", "account.css", "text/css; charset=utf-8"),
]
# The page served at /open with --pages.
OPEN = "open.html"
MAX_ENTRY = 16_384
MAX_KEYS = 64
POINT_BYTES = 65
MAX_CREDENTIAL_ID = 1_023
PAGE_BYTES = 65_536 - 1_024
MAX_POSITION = 2_147_483_647
POLICY_VERSION = "stand-in-1"
TERMS = {
    "name": "terms",
    "title": "Terms of the stand-in",
    "content_markdown": "These are no terms of anybody's.\n\n## What they are for\n\n- A page that **shows terms** has a text to show.\n- Accepting them binds nobody.\n",
    "policy_version": POLICY_VERSION,
}
# The one name the stand-in holds reserved, as cyfr.run holds its own:
# never claimed, and so never found.
RESERVED_NAME = "admin"
PROTOCOL = "cyfr-identity/v2"
REQUEST_PROTOCOL = "cyfr-registry-request/v2"
HANDLE_PROTOCOL = "cyfr-handle/v1"

# Each grammar pattern is matched whole (fullmatch): a bare match lets `$`
# match before a final newline.
IDENTIFIER = re.compile(r"^per_[0-9a-f]{64}$")
HANDLE = re.compile(r"^[a-z0-9](?:[a-z0-9]|-(?=[a-z0-9])){0,38}$")
LABEL = re.compile(r"^[\x20-\x7e]{1,64}$")
TOKEN_ID = re.compile(r"^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$")
DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")
POSITION = re.compile(r"^-?[0-9]{1,10}$")
ENVELOPE = ["body", "expires_at", "identifier", "nonce", "operation", "protocol", "registry", "sig", "signer"]
COMMON = ["protocol", "kind", "seq", "at", "signer"]
KINDS = {
    "genesis": ["directory", "recovery"],
    "add_key": ["prev", "key"],
    "remove_key": ["prev", "kid"],
    "recover": ["prev", "keys", "recovery"],
    "add_recovery": ["prev", "recovery"],
}
OPTIONAL = {"add_key": ["aaguid"]}
AAGUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")


def jcs(value):
    """The canonical JSON of a value made of objects, arrays, strings and integers."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def sha256(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


class Refused(Exception):
    def __init__(self, status, body, raw=None):
        super().__init__(status)
        self.status, self.body, self.raw = status, body, raw


def registry_refusal(status, code, message="refused", **extra):
    return Refused(status, dict({"errors": [{"code": code, "message": message}]}, **extra))


def invalid(reason, field=None):
    body = {"error": "invalid", "reason": reason}
    if field is not None:
        body["field"] = field
    return Refused(422, body)


def fields(value, required, optional=()):
    """Exactly the required keys, and the optional ones, in the order the
    account log's grammar has them: the first unknown key by name, then the
    first missing one."""
    for key in sorted(value):
        if key not in required and key not in optional:
            raise invalid("unknown_field", key)
    for key in required:
        if key not in value:
            raise invalid("missing_field", key)


def unb64(text):
    """The bytes of unpadded base64url in its one spelling, or None."""
    try:
        value = base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
    except (TypeError, ValueError):
        return None
    return value if base64.urlsafe_b64encode(value).rstrip(b"=").decode() == text else None


def is_passkey(key):
    """Whether `key` is a passkey's, the one kind an account lists: its members,
    an uncompressed point and its digest. That it is on the curve is not checked."""
    if not isinstance(key, dict) or sorted(key) != ["alg", "credential_id", "kid", "kind", "pub"]:
        return False
    point, credential = unb64(key["pub"]), unb64(key["credential_id"])
    return ((key["alg"], key["kind"]) == ("es256", "passkey") and point is not None and len(point) == POINT_BYTES and point[0] == 4
            and credential is not None and 1 <= len(credential) <= MAX_CREDENTIAL_ID
            and key["kid"] == "sha256:" + hashlib.sha256(point).hexdigest())


class State:
    def __init__(self, path, directory):
        self.path, self.lock = path, threading.Lock()
        if os.path.exists(path):
            with open(path, encoding="utf-8") as f:
                self.data = json.load(f)
            if self.data.get("directory") != directory:
                raise SystemExit(
                    "standin: %s serves the directory %s, not %s; delete it to start afresh."
                    % (path, self.data.get("directory"), directory)
                )
        else:
            self.data = {"directory": directory, "accepted": {}, "names": {}, "tokens": [], "logs": {}, "gone": []}
            self.save()

    def save(self):
        tmp = self.path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.data, f, sort_keys=True, indent=1)
        os.replace(tmp, self.path)


def etag(body):
    return '"%s"' % hashlib.sha256(body).hexdigest()


def read_pages(folder):
    """Each page's bytes, type and ETag, read once at the start: a file
    missing from the bundle refuses it."""
    pages = {}
    for name, file, content_type in [*PAGES, (OPEN, OPEN, "text/html; charset=utf-8")]:
        path = os.path.join(folder, file)
        if not os.path.isfile(path):
            raise SystemExit("standin: %s is not in the account pages' bundle %s" % (file, folder))
        with open(path, "rb") as f:
            body = f.read()
        pages[name] = (body, content_type, etag(body))
    return pages


class StandIn:
    def __init__(self, state, registry, directory, origin, pages=None):
        self.state, self.registry, self.directory = state, registry, directory
        self.origin, self.pages = origin, pages

    def config(self):
        return 200, jcs({
            "directory": self.directory,
            "registry": self.origin,
            "policy": {"version": POLICY_VERSION, "url": self.origin + "/v1/legal/terms/" + POLICY_VERSION},
        })

    def discovery(self):
        return 200, jcs({
            "registry": urllib.parse.urlsplit(self.origin).hostname,
            "version": "v1",
            "push_token_format": "cyfr_pt_",
            "name_grammar": "[a-z0-9]+(?:[._-][a-z0-9]+)*",
            "moderation": {"contact_email": "contact@registry.example"},
        })

    # ---- the account pages --------------------------------------------------

    def page_headers(self):
        return {
            "Referrer-Policy": "no-referrer",
            "Cache-Control": "public, max-age=0, must-revalidate",
            "Content-Security-Policy":
                "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self' " + self.origin,
        }

    def account(self, name, request_headers):
        """An answer under /account/ while the pages are served: a page,
        config.json, or 404, each with the pages' headers."""
        headers = self.page_headers()
        if name == "config.json":
            _, text = self.config()
            body, content_type = text.encode("utf-8"), "application/json"
        elif name in self.pages and name != OPEN:
            body, content_type, _ = self.pages[name]
        else:
            return 404, jcs({"error": "not_found"}), "application/json", headers
        tag = etag(body)
        headers["ETag"] = tag
        if revalidated(request_headers.get_all("If-None-Match") or [], tag):
            return 304, b"", content_type, headers
        return 200, body, content_type, headers

    def opens(self):
        """The page that a CYFR's private link is sent as."""
        body, content_type, _ = self.pages[OPEN]
        return 200, body, content_type, {
            "Referrer-Policy": "no-referrer",
            "Cache-Control": "no-store",
            "Cross-Origin-Opener-Policy": "same-origin",
            "Content-Security-Policy":
                "default-src 'none'; script-src %s/account/open.js; style-src %s/account/account.css; "
                "base-uri 'none'; form-action 'none'; frame-ancestors 'none'" % (self.origin, self.origin),
        }

    # ---- the registry -------------------------------------------------------

    def answer_for(self, handle, identifier):
        return {
            "directory": self.directory,
            "handle": handle,
            "identifier": identifier,
            "protocol": HANDLE_PROTOCOL,
            "registry": self.registry,
        }

    def signed(self, raw, operation, body_keys):
        """The signed request's identifier and body, its fields checked and
        its signature not."""
        if len(raw) > MAX_BODY:
            raise registry_refusal(400, "REQUEST_MALFORMED")
        try:
            request = json.loads(raw)
        except ValueError:
            raise registry_refusal(400, "REQUEST_MALFORMED")
        if not isinstance(request, dict) or sorted(request) != ENVELOPE:
            raise registry_refusal(400, "REQUEST_MALFORMED")
        if request["protocol"] != REQUEST_PROTOCOL:
            raise registry_refusal(400, "WRONG_PROTOCOL")
        if request["operation"] != operation:
            raise registry_refusal(400, "UNKNOWN_OPERATION")
        body = request["body"]
        if not isinstance(request["identifier"], str) or not IDENTIFIER.fullmatch(request["identifier"]):
            raise registry_refusal(400, "REQUEST_MALFORMED")
        if not isinstance(body, dict) or sorted(body) != sorted(body_keys):
            raise registry_refusal(400, "REQUEST_MALFORMED")
        return request["identifier"], body

    def about_tokens(self, raw, operation, grammar):
        """`signed` for a request about tokens: each value of its body held to
        its grammar, then its signature to a passkey's form."""
        identifier, body = self.signed(raw, operation, list(grammar))
        if not all(isinstance(body[key], str) and form.fullmatch(body[key]) for key, form in grammar.items()):
            raise registry_refusal(400, "REQUEST_MALFORMED")
        if not isinstance(json.loads(raw)["sig"], dict):
            raise registry_refusal(401, "BAD_SIGNATURE")
        return identifier, body

    def handle(self, handle):
        with self.state.lock:
            identifier = self.state.data["names"].get(handle)
        if identifier is None:
            raise registry_refusal(404, "HANDLE_NOT_FOUND")
        return 200, jcs(self.answer_for(handle, identifier))

    def name_of(self, identifier):
        with self.state.lock:
            handle = next((h for h, held in self.state.data["names"].items() if held == identifier), None)
        if handle is None:
            raise registry_refusal(404, "HANDLE_NOT_FOUND")
        return 200, jcs(self.answer_for(handle, identifier))

    def accept(self, raw):
        identifier, body = self.signed(raw, "policy.accept", ["policy_version"])
        if body["policy_version"] != POLICY_VERSION:
            raise registry_refusal(412, "POLICY_ACCEPTANCE_REQUIRED", "accept the policy", required_version=POLICY_VERSION)
        with self.state.lock:
            before = self.state.data["accepted"].get(identifier)
            self.state.data["accepted"][identifier] = POLICY_VERSION
            self.state.save()
        now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        return (200 if before else 201), jcs({"accepted_at": now, "policy_version": POLICY_VERSION})

    def claim(self, raw):
        identifier, body = self.signed(raw, "handle.claim", ["handle"])
        handle = body["handle"]
        if not isinstance(handle, str) or not HANDLE.fullmatch(handle):
            raise registry_refusal(400, "INVALID_USERNAME")
        if handle == RESERVED_NAME:
            raise registry_refusal(400, "RESERVED")
        with self.state.lock:
            data = self.state.data
            if data["accepted"].get(identifier) != POLICY_VERSION:
                raise registry_refusal(412, "POLICY_ACCEPTANCE_REQUIRED", "accept the policy", required_version=POLICY_VERSION)
            holder = data["names"].get(handle)
            if holder is not None and holder != identifier:
                raise registry_refusal(409, "SLUG_TAKEN")
            if holder is None and identifier in data["names"].values():
                raise registry_refusal(409, "ALREADY_CLAIMED")
            data["names"][handle] = identifier
            self.state.save()
        return (201 if holder is None else 200), jcs({"handle": handle, "identifier": identifier})

    def mint(self, raw):
        identifier, body = self.about_tokens(raw, "tokens.mint", {"label": LABEL, "namespace": HANDLE})
        label, namespace = body["label"], body["namespace"]
        made = {
            "id": str(uuid.uuid4()),
            "label": label,
            "namespace": namespace,
            "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }
        with self.state.lock:
            data = self.state.data
            if data["accepted"].get(identifier) != POLICY_VERSION:
                raise registry_refusal(412, "POLICY_ACCEPTANCE_REQUIRED", "accept the policy", required_version=POLICY_VERSION)
            if data["names"].get(namespace) != identifier:
                raise registry_refusal(403, "NOT_YOUR_NAMESPACE")
            data["tokens"].insert(0, dict(made, by=identifier))
            self.state.save()
        text = base64.b32encode(os.urandom(32)).decode("ascii").rstrip("=").lower()
        return 200, jcs(dict(made, token="cyfr_pt_" + text))

    def list_tokens(self, raw):
        identifier, _ = self.about_tokens(raw, "tokens.list", {})
        with self.state.lock:
            data = self.state.data
            names = [{"namespace": name, "kind": "personal"} for name, held in data["names"].items() if held == identifier]
            tokens = [{key: value for key, value in token.items() if key != "by"} for token in data["tokens"] if token["by"] == identifier]
        return 200, jcs({"namespaces": names, "tokens": tokens})

    def revoke(self, raw):
        identifier, body = self.about_tokens(raw, "tokens.revoke", {"id": TOKEN_ID})
        with self.state.lock:
            tokens = self.state.data["tokens"]
            held = next((token for token in tokens if token["id"] == body["id"] and token["by"] == identifier), None)
            if held is None:
                raise registry_refusal(404, "TOKEN_NOT_FOUND")
            tokens.remove(held)
            self.state.save()
        return 200, jcs({"id": body["id"]})

    # ---- the directory ------------------------------------------------------

    def entry(self, raw):
        """A posted entry, held to its kind's fields in the order the
        account log's grammar has them; its signature is not checked."""
        if len(raw) > MAX_BODY:
            raise Refused(413, {})
        try:
            value = json.loads(raw)
        except ValueError:
            raise invalid("malformed")
        if not isinstance(value, dict):
            raise invalid("malformed")
        if len(jcs(value).encode("utf-8")) > MAX_ENTRY:
            raise invalid("too_large")
        if "protocol" not in value:
            raise invalid("missing_field", "protocol")
        if value["protocol"] != PROTOCOL:
            raise invalid("wrong_protocol")
        if "kind" not in value:
            raise invalid("missing_field", "kind")
        if value["kind"] not in KINDS:
            raise invalid("unknown_kind")
        fields(value, COMMON + KINDS[value["kind"]] + ["sig"], OPTIONAL.get(value["kind"], ()))
        if value["kind"] == "genesis" and not isinstance(value["directory"], str):
            raise invalid("invalid_field", "directory")
        if value["kind"] != "genesis" and (not isinstance(value["prev"], str) or not DIGEST.fullmatch(value["prev"])):
            raise invalid("invalid_field", "prev")
        if value["kind"] == "add_key" and not is_passkey(value["key"]):
            raise invalid("invalid_field", "key")
        # Its maker, in its one spelling.
        if "aaguid" in value and not (isinstance(value["aaguid"], str) and AAGUID.fullmatch(value["aaguid"])):
            raise invalid("invalid_field", "aaguid")
        if value["kind"] == "recover" and not (isinstance(value["keys"], list) and len(value["keys"]) <= MAX_KEYS
                                               and all(map(is_passkey, value["keys"]))):
            raise invalid("invalid_field", "keys")
        return value

    def log(self, identifier):
        if not IDENTIFIER.fullmatch(identifier):
            raise Refused(404, {"error": "not_found"})
        if identifier in self.state.data["gone"]:
            raise Refused(410, {"error": "gone"})
        log = self.state.data["logs"].get(identifier)
        if log is None:
            raise Refused(404, {"error": "not_found"})
        return log

    @staticmethod
    def wrote(identifier, log, seq, result):
        body = {"identifier": identifier, "seq": seq, "entry_hash": log["hashes"][seq], "result": result}
        if result == "exists":
            body["head"] = log["hashes"][-1]
        return 200, jcs(body)

    def register(self, raw):
        genesis = self.entry(raw)
        if genesis["kind"] != "genesis":
            raise invalid("not_genesis")
        if genesis["directory"] != self.directory:
            raise Refused(422, {"error": "wrong_directory"})
        canonical = jcs(genesis)
        identifier = "per_" + sha256(canonical)
        with self.state.lock:
            if identifier in self.state.data["gone"]:
                raise Refused(410, {"error": "gone"})
            logs = self.state.data["logs"]
            if identifier in logs:
                return self.wrote(identifier, logs[identifier], 0, "exists")
            logs[identifier] = {"entries": [canonical], "hashes": ["sha256:" + sha256(canonical)], "kids": []}
            self.state.save()
            return self.wrote(identifier, logs[identifier], 0, "created")

    def append(self, identifier, raw):
        with self.state.lock:
            log = self.log(identifier)
            entry = self.entry(raw)
            if entry["kind"] == "genesis":
                raise invalid("unexpected_genesis")
            canonical = jcs(entry)
            # An entry already the one after its prev answers as it did.
            if entry["prev"] in log["hashes"]:
                after = log["hashes"].index(entry["prev"]) + 1
                if after < len(log["entries"]) and log["entries"][after] == canonical:
                    return self.wrote(identifier, log, after, "exists")
            head = log["hashes"][-1]
            if entry["prev"] != head:
                raise Refused(409, {"error": "stale_head", "head": head})
            if entry["seq"] != len(log["hashes"]):
                raise Refused(422, {"error": "unverified", "reason": "broken_link"})
            kids = self.kids_after(log["kids"], entry)
            log["entries"].append(canonical)
            log["hashes"].append("sha256:" + sha256(canonical))
            log["kids"] = kids
            self.state.save()
            return self.wrote(identifier, log, len(log["hashes"]) - 1, "accepted")

    @staticmethod
    def kids_after(kids, entry):
        """The kids the log lists after `entry`, or duplicate_key."""
        if entry["kind"] == "add_key":
            kid = entry["key"]["kid"]
            if kid in kids:
                raise Refused(409, {"error": "duplicate_key"})
            return kids + [kid]
        if entry["kind"] == "remove_key":
            return [k for k in kids if k != entry["kid"]]
        if entry["kind"] == "recover":
            listed = [key["kid"] for key in entry["keys"]]
            if len(set(listed)) != len(listed):
                raise Refused(409, {"error": "duplicate_key"})
            return listed
        return kids

    def tombstone(self, identifier):
        with self.state.lock:
            self.log(identifier)
            self.state.data["gone"].append(identifier)
            self.state.save()
        return 200, jcs({"identifier": identifier, "result": "gone"})

    def page_after(self, identifier, after):
        log = self.log(identifier)
        entries, used = [], 0
        for entry in log["entries"][after + 1:]:
            size = len(entry.encode("utf-8")) + 1
            if entries and used + size > PAGE_BYTES:
                break
            entries.append(entry)
            used += size
        last = after + len(entries)
        head_seq = len(log["hashes"]) - 1
        body = '{"entries":[%s],"from":%d,"head":%s,"identifier":%s,"length":%d,"next":%s}' % (
            ",".join(entries),
            after + 1,
            json.dumps(log["hashes"][-1]),
            json.dumps(identifier),
            head_seq + 1,
            json.dumps(last if last < head_seq else None),
        )
        return 200, body

    def page(self, identifier, query):
        after = query.get("after", ["-1"])
        if len(after) != 1 or not POSITION.fullmatch(after[0]) or not -1 <= int(after[0]) <= MAX_POSITION:
            raise invalid("invalid_field", "after")
        with self.state.lock:
            return self.page_after(identifier, int(after[0]))

    def page_from(self, identifier, entry_hash):
        with self.state.lock:
            log = self.log(identifier)
            if entry_hash not in log["hashes"]:
                raise Refused(404, {"error": "not_found"})
            return self.page_after(identifier, log["hashes"].index(entry_hash))

    # ---- routing ------------------------------------------------------------

    def route(self, method, path, query, read_body, headers):
        """The answer of an owned route, (status, text) or (status, body,
        type, headers); None for a route the stand-in does not own; Refused
        for a method an owned route does not take."""
        parts = path.split("/")[1:]
        if self.pages is not None and len(parts) >= 2 and parts[0] == "account":
            if method != "GET":
                raise Refused(405, {"error": "method_not_allowed"})
            return self.account("/".join(parts[1:]), headers)
        if self.pages is not None and parts == ["open"]:
            if method != "GET":
                raise Refused(405, {"error": "method_not_allowed"})
            return self.opens()
        routes = {
            ("account", "config.json"): ("GET", self.config),
            (".well-known", "cyfr-registry.json"): ("GET", self.discovery),
            ("v1", "legal", "version"): ("GET", lambda: (200, jcs({"policies": [], "policy_version": POLICY_VERSION}))),
            ("v1", "legal", "terms", POLICY_VERSION): ("GET", lambda: (200, jcs(TERMS))),
            ("v1", "legal", "accept"): ("POST", lambda: self.accept(read_body())),
            ("v1", "namespaces", "personal", "claim"): ("POST", lambda: self.claim(read_body())),
            ("v1", "tokens", "mint"): ("POST", lambda: self.mint(read_body())),
            ("v1", "tokens", "list"): ("POST", lambda: self.list_tokens(read_body())),
            ("v1", "tokens", "revoke"): ("POST", lambda: self.revoke(read_body())),
            ("directory", "v1", "register"): ("POST", lambda: self.register(read_body())),
        }
        owned = routes.get(tuple(parts))
        if owned is None and len(parts) == 3 and parts[:2] == ["v1", "handles"]:
            owned = ("GET", lambda: self.handle(parts[2]))
        if owned is None and len(parts) == 4 and parts[:2] == ["v1", "identities"] and parts[3] == "handle":
            owned = ("GET", lambda: self.name_of(parts[2]))
        if owned is None and len(parts) == 3 and parts[:2] == ["directory", "v1"] and parts[2] != "register":
            owned = ("GET", lambda: self.page(parts[2], query))
        if owned is None and len(parts) == 4 and parts[:2] == ["directory", "v1"] and parts[3] == "append":
            owned = ("POST", lambda: self.append(parts[2], read_body()))
        if owned is None and len(parts) == 5 and parts[:2] == ["directory", "v1"] and parts[3] == "from":
            owned = ("GET", lambda: self.page_from(parts[2], parts[4]))
        if owned is None and len(parts) == 3 and parts[:2] == ["stand-in", "tombstone"]:
            owned = ("POST", lambda: self.tombstone(parts[2]))
        if owned is None:
            return None
        if method != owned[0]:
            raise Refused(405, {"error": "method_not_allowed"})
        return owned[1]()


def revalidated(values, tag):
    """Whether an If-None-Match names `tag`, weakly or not, or names *."""
    named = [v.strip() for value in values for v in value.split(",")]
    return any(v == "*" or v.removeprefix("W/") == tag for v in named)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    server_version = "cyfr-run-stand-in"
    sys_version = ""

    def log_message(self, format, *args):
        sys.stderr.write("standin: %s %s\n" % (self.address_string(), format % args))

    def send(self, status, text, content_type="application/json", headers=None):
        data = text.encode("utf-8") if isinstance(text, str) else text
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        if status != 304:
            self.send_header("Content-Length", str(len(data)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        if self.command != "HEAD" and status != 304:
            self.wfile.write(data)

    def read_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            # Read past the bound only so far as the refusal needs: the
            # answer closes the connection.
            return b"x" * (MAX_BODY + 1)
        return self.rfile.read(length)

    def dispatch(self):
        stand_in = self.server.stand_in
        url = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(url.query, keep_blank_values=True)
        try:
            answer = stand_in.route(self.command, url.path, query, lambda: self.read_body().decode("utf-8", "replace"),
                                    self.headers)
        except Refused as refused:
            if refused.status == 413:
                return self.send(413, "request body too large", "text/plain")
            text = jcs(refused.body)
            if "errors" in refused.body:
                text += "\n"
            return self.send(refused.status, text)
        if answer is not None:
            return self.send(*answer)
        if self.command != "GET":
            return self.send(405, jcs({"error": "method_not_allowed"}), headers={"Allow": "GET"})
        self.send(404, jcs({"error": "not_found"}))

    # Every method, TRACE and CONNECT and any other included, goes to the
    # one router, which answers a method a route does not take 405; the
    # base class would answer a method it has no handler for 501.
    def __getattr__(self, name):
        if name.startswith("do_"):
            return self.dispatch
        raise AttributeError(name)


def over_tls(server, cert, key):
    """`server`, with each connection spoken to over TLS by `cert` and `key`."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    return server


def main(argv):
    parser = argparse.ArgumentParser(description="The cyfr.run stand-in for the proofs.")
    parser.add_argument("--address", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--state", required=True)
    parser.add_argument("--ready-file", required=True)
    parser.add_argument("--origin")
    parser.add_argument("--directory")
    parser.add_argument("--pages")
    parser.add_argument("--tls", nargs=2, metavar=("CERT", "KEY"))
    parser.add_argument("--also-tls", nargs=3, metavar=("ADDRESS:PORT", "CERT", "KEY"))
    args = parser.parse_args(argv)

    pages = read_pages(args.pages) if args.pages is not None else None

    server = http.server.ThreadingHTTPServer((args.address, args.port), Handler)
    server.daemon_threads = True
    if args.tls:
        over_tls(server, *args.tls)
    port = server.server_address[1]
    origin = args.origin or "%s://%s:%d" % ("https" if args.tls else "http", args.address, port)
    registry = urllib.parse.urlsplit(origin).hostname if args.origin else args.address
    directory = args.directory or origin
    state = State(args.state, directory)
    server.stand_in = StandIn(state, registry, directory, origin, pages)
    if args.also_tls:
        address, _, tls_port = args.also_tls[0].rpartition(":")
        second = http.server.ThreadingHTTPServer((address, int(tls_port)), Handler)
        second.daemon_threads = True
        second.stand_in = server.stand_in
        over_tls(second, *args.also_tls[1:])
        threading.Thread(target=second.serve_forever, daemon=True).start()

    def stop(_signum, _frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    tmp = args.ready_file + ".tmp"
    with open(tmp, "w") as f:
        f.write("%d\n" % port)
    os.replace(tmp, args.ready_file)
    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main(sys.argv[1:])
