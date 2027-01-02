#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The cyfr.run stand-in's self-test, each check against a stand-in of its
# own on 127.0.0.1, every resource in one temporary directory removed on
# exit:
#   - the registry: contracts/vectors/registry_wire.json's claim and resolve, a
#     taken name, an unknown name and a malformed body, and the account
#     service's configuration (/account/config.json); a stand-in started
#     without --directory names its own directory routes, one started with
#     --directory names that URL; one started with --origin names that
#     origin as its directory and registry, and its host in its name
#     answers;
#   - the account pages, served with --pages from the tree's built bundle
#     (web/account/dist): each name answers its file's bytes
#     with its type, the pages' headers and its ETag, and a
#     revalidation naming the ETag, weakly, strongly or as *, answers 304; any
#     other /account/ name answers 404 with the headers; without --pages a page
#     name answers 404 as any unowned route;
#   - TLS: a stand-in started with --tls and a certificate the test's own
#     authority issued for dir.test and 127.0.0.1 answers each of the
#     pages, the configuration, the policy and a name over TLS, verified
#     against that authority, as one started without it answers over
#     plain HTTP; a client that speaks plain HTTP to it gets no answer,
#     and the next TLS client is answered; one started with --also-tls
#     answers at both its addresses, of one state;
#   - the directory: every scenario of contracts/vectors/directory_wire.json but
#     those of a rate, a quota or a log's limits, each step but those whose expected
#     answer is `unverified` for a signature (the stand-in checks none, and
#     a step refused that way changes nothing at a directory), a tombstone
#     step made through the stand-in's own operator route;
#   - the names: every scenario of directory_wire.json's handles section,
#     a claim signed by nothing (the stand-in checks no signature) after its
#     identifier accepts the policy;
#   - the account log's grammar: every chain of contracts/vectors/identity.json
#     whose last entry adds, removes or replaces passkeys, and that no signature
#     decides (`decided`), is posted entry by entry, and its last entry is
#     accepted, or refused as the chain says;
#   - a route the stand-in does not own: a GET answers 404 and any other
#     method 405;
#   - a stop on SIGTERM, a restart from the state file, and a refusal to
#     start on a state file that names another directory.
# Usage: python3 -I tests/registry-stand-in/standin_test.py

import hashlib
import http.client
import json
import os
import re
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
STANDIN = os.path.join(HERE, "standin.py")
REGISTRY = json.load(open(os.path.join(ROOT, "contracts", "vectors", "registry_wire.json"), encoding="utf-8"))
DIRECTORY = json.load(open(os.path.join(ROOT, "contracts", "vectors", "directory_wire.json"), encoding="utf-8"))
PAGES = os.path.join(ROOT, "web", "account", "dist")
IDENTITY = json.load(open(os.path.join(ROOT, "contracts", "vectors", "identity.json"), encoding="utf-8"))
# What cyfr.run counts and the stand-in does not: a rate, and every scenario with
# settings of its own, which are quotas and the limits of a log.
RATE = "sixth genesis from one source"

failures = []
checks = 0
scratch = tempfile.mkdtemp(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-standin-test.")
running = []


def check(held, what, detail=""):
    global checks
    checks += 1
    if held:
        print("PASS: " + what)
    else:
        failures.append(what)
        print("FAIL: " + what + (("\n  " + str(detail)) if detail else ""))


def jcs(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


class StandIn:
    def __init__(self, name, *extra, state=None, tls=None):
        self.tls = tls
        self.dir = os.path.join(scratch, name)
        os.makedirs(self.dir, exist_ok=True)
        self.state = state or os.path.join(self.dir, "state.json")
        ready = os.path.join(self.dir, "ready")
        if os.path.exists(ready):
            os.remove(ready)
        self.log = open(os.path.join(self.dir, "log"), "a")
        self.process = subprocess.Popen(
            [sys.executable, "-I", STANDIN, "--address", "127.0.0.1", "--port", "0", "--state", self.state,
             "--ready-file", ready, *extra],
            stdout=self.log, stderr=self.log)
        running.append(self.process)
        for _ in range(100):
            if os.path.exists(ready) or self.process.poll() is not None:
                break
            time.sleep(0.05)
        self.port = int(open(ready).read()) if os.path.exists(ready) else None

    def request(self, method, path, body=None, headers=None, raw=False):
        """The answer's status, its body (the bytes as sent when raw, else
        their text) and its headers."""
        connection = (http.client.HTTPSConnection("127.0.0.1", self.port, timeout=10, context=self.tls) if self.tls
                      else http.client.HTTPConnection("127.0.0.1", self.port, timeout=10))
        data = body if isinstance(body, (bytes, type(None))) else (body if isinstance(body, str) else jcs(body)).encode()
        connection.request(method, path, body=data, headers=dict({"Content-Type": "application/json"}, **(headers or {})))
        response = connection.getresponse()
        sent = response.read()
        connection.close()
        text = sent if raw else sent.decode("utf-8", "replace")
        return response.status, text, {k.lower(): v for k, v in response.getheaders()}

    def stop(self, signum=signal.SIGTERM):
        self.process.send_signal(signum)
        try:
            return self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            return None


def code_of(text):
    try:
        return json.loads(text)["errors"][0]["code"]
    except (ValueError, KeyError, IndexError, TypeError):
        return None


def request_of(name, **body):
    request = dict(REGISTRY["requests"][name]["request"])
    if body:
        request["body"] = dict(request["body"], **body)
    return request


def answer_named(name):
    return next(a for a in REGISTRY["answers"] if a["name"] == name)


# ---- the registry -------------------------------------------------------------

def registry_checks():
    own = StandIn("registry-own")
    base = "http://127.0.0.1:%d" % own.port
    status, text, _ = own.request("GET", "/v1/legal/version")
    version = json.loads(text)["policy_version"] if status == 200 else None
    check(status == 200 and isinstance(version, str), "the registry answers its policy version", text)

    status, text, _ = own.request("GET", "/account/config.json")
    want = jcs({"directory": base, "registry": base, "policy": {"version": version, "url": base + "/v1/legal/terms/" + version}})
    check(status == 200 and text == want,
          "the account service's configuration names its own directory, itself as the registry and its policy",
          (status, text, want))

    status, text, _ = own.request("GET", "/v1/legal/terms/" + version)
    terms = json.loads(text) if status == 200 else {}
    check(sorted(terms) == ["content_markdown", "name", "policy_version", "title"] and terms["policy_version"] == version
          and terms["title"].strip() and terms["content_markdown"].strip(),
          "the address the configuration names has the terms' title and text, as cyfr.run serves them", (status, text))
    status, _, _ = own.request("GET", "/v1/legal/terms/of-before")
    check(status == 404, "and another version of them is not there", status)

    status, text, _ = own.request("GET", "/.well-known/cyfr-registry.json")
    said = json.loads(text) if status == 200 else {}
    check(said.get("registry") == "127.0.0.1" and said.get("push_token_format") == "cyfr_pt_",
          "the registry says the host entries are published to, by its name alone", (status, text))

    claim = request_of("handle_claim")
    status, text, _ = own.request("POST", "/v1/namespaces/personal/claim", claim)
    check(status == 412 and code_of(text) == "POLICY_ACCEPTANCE_REQUIRED",
          "a claim before the policy's acceptance is refused for it", (status, text))

    pinned = [row for row in REGISTRY["done"] if row["request"] == "birth_policy_accept" and "result" in row]
    for row in pinned:
        status, text, _ = own.request("POST", "/v1/legal/accept", request_of("policy_accept", policy_version=version))
        said = json.loads(text)
        check(status == row["status"] and sorted(said) == sorted(row["result"]) and said["policy_version"] == version
              and re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", said["accepted_at"]),
              "the vectors' policy.accept, at the current version, is answered as they have it: " + row["name"], (status, text))

    status, text, _ = own.request("POST", "/v1/namespaces/personal/claim", claim)
    claimed = jcs({"handle": "alice", "identifier": claim["identifier"]})
    check(status == 201 and text == claimed, "the vectors' handle.claim is claimed, answered with its name and identifier",
          (status, text, claimed))

    status, again, _ = own.request("POST", "/v1/namespaces/personal/claim", claim)
    check(status == 200 and again == claimed, "a repeated claim by the same identifier answers 200 and the same", (status, again))

    expected = dict(answer_named("an answer")["result"], registry="127.0.0.1", directory=base)
    want = jcs(dict(expected, protocol="cyfr-handle/v1"))

    status, text, _ = own.request("GET", "/v1/handles/alice")
    check(status == 200 and text == want, "the claimed name resolves to the vectors' answer, rehosted", (status, text))

    other = request_of("handle_claim")
    other["identifier"] = "per_" + "b" * 64
    own.request("POST", "/v1/legal/accept", dict(request_of("policy_accept", policy_version=version), identifier=other["identifier"]))
    status, text, _ = own.request("POST", "/v1/namespaces/personal/claim", other)
    check(status == 409 and code_of(text) == "SLUG_TAKEN", "a name another identifier holds is taken", (status, text))

    reserved = dict(request_of("handle_claim"), body={"handle": "admin"})
    status, text, _ = own.request("POST", "/v1/namespaces/personal/claim", reserved)
    check(status == 400 and code_of(text) == "RESERVED", "the reserved name's claim is refused as reserved", (status, text))
    status, text, _ = own.request("GET", "/v1/handles/admin")
    check(status == 404 and code_of(text) == "HANDLE_NOT_FOUND", "the reserved name is not found", (status, text))

    status, text, _ = own.request("GET", "/v1/handles/bob")
    check(status == 404 and code_of(text) == "HANDLE_NOT_FOUND", "an unknown name is not found", (status, text))

    status, text, _ = own.request("GET", "/v1/identities/%s/handle" % claim["identifier"])
    check(status == 200 and text == want, "the identifier's name is answered as the name's own answer", (status, text))
    status, text, _ = own.request("GET", "/v1/identities/%s/handle" % other["identifier"])
    check(status == 404 and code_of(text) == "HANDLE_NOT_FOUND", "an identifier holding no name is not found", (status, text))

    for body in ["not json", "[]", jcs(dict(claim, extra=1)), jcs(dict(claim, body={"handle": "alice", "x": 1}))]:
        status, text, _ = own.request("POST", "/v1/namespaces/personal/claim", body)
        check(status == 400 and code_of(text) == "REQUEST_MALFORMED", "a malformed claim is refused: %s" % body[:40], (status, text))

    status, text, _ = own.request("POST", "/v1/namespaces/personal/claim", request_of("handle_claim", handle="Alice"))
    check(status == 400 and code_of(text) == "INVALID_USERNAME", "a name outside the grammar is refused", (status, text))
    own.stop()

    pinned = StandIn("registry-pinned", "--directory", "https://dir.test")
    status, text, _ = pinned.request("GET", "/account/config.json")
    check(status == 200 and json.loads(text).get("directory") == "https://dir.test"
          and json.loads(text).get("registry") == "http://127.0.0.1:%d" % pinned.port,
          "a stand-in started with --directory names that directory, and itself as the registry", (status, text))
    pinned.request("POST", "/v1/legal/accept", request_of("policy_accept", policy_version=version))
    pinned.request("POST", "/v1/namespaces/personal/claim", claim)
    status, text, _ = pinned.request("GET", "/v1/handles/alice")
    check(status == 200 and json.loads(text).get("directory") == "https://dir.test",
          "a stand-in started with --directory names that directory in its answers", (status, text))
    pinned.stop()

    served = StandIn("registry-origin", "--origin", "https://dir.test")
    status, text, _ = served.request("GET", "/account/config.json")
    want = jcs({"directory": "https://dir.test", "registry": "https://dir.test",
                "policy": {"version": version, "url": "https://dir.test/v1/legal/terms/" + version}})
    check(status == 200 and text == want,
          "a stand-in started with --origin names that origin as its directory and registry, its policy under it",
          (status, text, want))
    served.request("POST", "/v1/legal/accept", request_of("policy_accept", policy_version=version))
    served.request("POST", "/v1/namespaces/personal/claim", claim)
    status, text, _ = served.request("GET", "/v1/handles/alice")
    want = jcs(dict(answer_named("an answer")["result"], registry="dir.test", directory="https://dir.test",
                    protocol="cyfr-handle/v1"))
    check(status == 200 and text == want,
          "a stand-in started with --origin names the origin's host as the registry in its name answers", (status, text))
    ported = StandIn("registry-origin-port", "--origin", "https://dir.test:8443")
    ported.request("POST", "/v1/legal/accept", request_of("policy_accept", policy_version=version))
    ported.request("POST", "/v1/namespaces/personal/claim", claim)
    status, text, _ = ported.request("GET", "/v1/handles/alice")
    named = json.loads(text)
    check(status == 200 and (named.get("registry"), named.get("directory")) == ("dir.test", "https://dir.test:8443"),
          "an origin at a port of its own is named by its host alone as the registry, and whole as the directory", (status, text))
    ported.stop()
    genesis = json.loads(DIRECTORY["entries"]["genesis-alice"])
    status, text, _ = served.request("POST", "/directory/v1/register", genesis)
    check(status == 200 and json.loads(text).get("result") == "created",
          "a stand-in started with --origin https://dir.test takes a genesis naming https://dir.test", (status, text))
    served.stop()


# ---- the account pages ---------------------------------------------------------

PAGE_NAMES = [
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
PAGE_HEADERS = {
    "referrer-policy": "no-referrer",
    "cache-control": "public, max-age=0, must-revalidate",
    "cross-origin-opener-policy": "same-origin",
    "content-security-policy": "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self' https://dir.test; "
                               "base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
}


def token_checks():
    own = StandIn("tokens")
    ask = lambda operation, name, **body: own.request("POST", "/v1/tokens/" + operation, request_of(name, **body))
    status, text, _ = ask("mint", "birth_tokens_mint")
    check(status == 401 and code_of(text) == "BAD_SIGNATURE", "a key asked for by a recovery code is refused", (status, text))
    status, text, _ = ask("mint", "tokens_mint")
    check(status == 412 and code_of(text) == "POLICY_ACCEPTANCE_REQUIRED", "a key before the policy's acceptance is refused for it", (status, text))
    version = json.loads(own.request("GET", "/v1/legal/version")[1])["policy_version"]
    own.request("POST", "/v1/legal/accept", request_of("policy_accept", policy_version=version))
    status, text, _ = ask("mint", "tokens_mint")
    check(status == 403 and code_of(text) == "NOT_YOUR_NAMESPACE", "a key of a name the identifier does not hold is refused", (status, text))
    own.request("POST", "/v1/namespaces/personal/claim", request_of("handle_claim"))

    shape = lambda operation: next(t["result"] for t in REGISTRY["tokens"] if t["operation"] == operation and "result" in t)
    status, text, _ = ask("mint", "tokens_mint")
    made = json.loads(text)
    check(status == 200 and sorted(made) == sorted(shape("tokens.mint")) and re.fullmatch("cyfr_pt_[a-z2-7]{52}", made["token"])
          and made["label"] == "Alice's laptop" and made["namespace"] == "alice",
          "a key is made for the name, in the vectors' shape, with its text", (status, text))
    status, text, _ = ask("list", "tokens_list")
    listed = {key: value for key, value in made.items() if key != "token"}
    check(status == 200 and json.loads(text) == {"namespaces": [{"namespace": "alice", "kind": "personal"}], "tokens": [listed]},
          "the list has the name and the key, without its text", (status, text))
    held = open(own.state, encoding="utf-8").read()
    check(made["token"] not in held and made["id"] in held, "the state file keeps the key and not its text")

    stranger = dict(request_of("tokens_revoke", id=made["id"]), identifier="per_" + "0" * 64)
    status, text, _ = own.request("POST", "/v1/tokens/revoke", stranger)
    check(status == 404 and code_of(text) == "TOKEN_NOT_FOUND", "another identifier does not end it", (status, text))
    status, text, _ = ask("revoke", "tokens_revoke", id=made["id"])
    check(status == 200 and json.loads(text) == {"id": made["id"]}, "its own identifier ends it", (status, text))
    status, text, _ = ask("revoke", "tokens_revoke", id=made["id"])
    check(status == 404 and code_of(text) == "TOKEN_NOT_FOUND", "and it is not there to end again", (status, text))
    for refused in REGISTRY["refusals"]:
        operation = (refused.get("request") or {}).get("operation", "")
        if refused["error"] == "request_malformed" and isinstance(operation, str) and operation.startswith("tokens."):
            status, text, _ = own.request("POST", "/v1/tokens/" + operation.split(".")[1], refused["request"])
            check(status == 400 and code_of(text) == "REQUEST_MALFORMED", "refused as malformed: " + refused["name"], (status, text))
    own.stop()
    replacing_checks()


def replacing_checks():
    """Everything replaced, an account's keys for publishing end, and no other's."""
    own = StandIn("tokens-replaced", "--directory", DIRECTORY["directory"])
    entry = lambda name: json.loads(DIRECTORY["entries"][name])
    account = lambda whose: "per_" + hashlib.sha256(DIRECTORY["entries"]["genesis-" + whose].encode("utf-8")).hexdigest()
    version = json.loads(own.request("GET", "/v1/legal/version")[1])["policy_version"]
    as_ = lambda whose, name, **body: dict(request_of(name, **body), identifier=account(whose))
    listed = lambda whose: [t["label"] for t in json.loads(own.request("POST", "/v1/tokens/list", as_(whose, "tokens_list"))[1])["tokens"]]
    for whose in ("alice", "bob"):
        own.request("POST", "/directory/v1/register", entry("genesis-" + whose))
        own.request("POST", "/v1/legal/accept", as_(whose, "policy_accept", policy_version=version))
        own.request("POST", "/v1/namespaces/personal/claim", as_(whose, "handle_claim", handle=whose))
        own.request("POST", "/v1/tokens/mint", as_(whose, "tokens_mint", namespace=whose, label="before"))
    append = lambda name: own.request("POST", "/directory/v1/%s/append" % account("alice"), entry(name))
    append("add-passkey")
    check((listed("alice"), listed("bob")) == (["before"], ["before"]), "a passkey more ends no key for publishing")
    append("recover-alice")
    check((listed("alice"), listed("bob")) == ([], ["before"]), "everything replaced, its account's keys for publishing end, and no other's")
    own.request("POST", "/v1/tokens/mint", as_("alice", "tokens_mint", namespace="alice", label="after"))
    status, text, _ = append("recover-alice")
    check(json.loads(text).get("result") == "exists" and listed("alice") == ["after"], "the same entry sent again ends none", (status, text))
    append("add-recovery-after-recover")
    check(listed("alice") == ["after"], "and a recovery code more ends none")
    own.stop()


def page_checks():
    pages = StandIn("pages", "--origin", "https://dir.test", "--pages", PAGES)
    headed = lambda headers: all(headers.get(k) == v for k, v in PAGE_HEADERS.items())
    for name, file, content_type in PAGE_NAMES:
        body = open(os.path.join(PAGES, file), "rb").read()
        tag = '"%s"' % hashlib.sha256(body).hexdigest()
        status, sent, headers = pages.request("GET", "/account/" + name, raw=True)
        check(status == 200 and sent == body and headers.get("content-type") == content_type and headed(headers)
              and headers.get("etag") == tag,
              "the page %s answers %s's bytes as %s, with the pages' headers and its digest as ETag" % (name, file, content_type),
              (status, len(sent), len(body), headers))
        for named in [tag, "W/" + tag, '"other", ' + tag, "*"]:
            status, sent, headers = pages.request("GET", "/account/" + name, headers={"If-None-Match": named}, raw=True)
            check(status == 304 and sent == b"" and headed(headers) and headers.get("etag") == tag,
                  "a revalidation of %s naming %s answers 304 with no body and the headers" % (name, named), (status, sent, headers))
        status, sent, _ = pages.request("GET", "/account/" + name, headers={"If-None-Match": '"other"'}, raw=True)
        check(status == 200 and sent == body, "a revalidation of %s naming another tag answers the page" % name, status)
    for other in ["/account/", "/account/new.html", "/account/config", "/account/manage", "/account/a/b", "/account/open", "/account/open.html"]:
        status, _, headers = pages.request("GET", other)
        check(status == 404 and headed(headers), "%s, no page of the bundle, answers 404 with the pages' headers" % other,
              (status, headers))
    status, text, headers = pages.request("GET", "/account/config.json")
    check(status == 200 and json.loads(text)["directory"] == "https://dir.test" and headed(headers)
          and headers.get("etag") == '"%s"' % hashlib.sha256(text.encode()).hexdigest(),
          "with the pages, config.json carries the pages' headers and its digest as ETag", (status, headers))
    status, _, _ = pages.request("POST", "/account/new", "{}")
    check(status == 405, "a POST to a page answers 405", status)
    status, sent, headers = pages.request("GET", "/open", raw=True)
    check(status == 200 and sent == open(os.path.join(PAGES, "open.html"), "rb").read() and "etag" not in headers
          and headers.get("content-type") == "text/html; charset=utf-8" and headers.get("referrer-policy") == "no-referrer"
          and headers.get("cache-control") == "no-store" and headers.get("cross-origin-opener-policy") == "same-origin"
          and headers.get("content-security-policy") ==
          "default-src 'none'; script-src https://dir.test/account/open.js; style-src https://dir.test/account/account.css; "
          "base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
          "the page of a private link answers its bytes, kept nowhere, and may load its script and the stylesheet alone", (status, headers))
    status, _, _ = pages.request("POST", "/open", "{}")
    check(status == 405, "a POST to it answers 405", status)
    pages.stop()

    bare = StandIn("pages-none")
    status, _, headers = bare.request("GET", "/account/new")
    check(status == 404 and "content-security-policy" not in headers,
          "without --pages a page name answers 404 as a route the stand-in does not own", (status, headers))
    status, _, _ = bare.request("GET", "/open")
    check(status == 404, "and so does /open", status)
    bare.stop()

    missing = os.path.join(scratch, "pages-missing")
    os.makedirs(missing, exist_ok=True)
    refused = StandIn("pages-refused", "--pages", missing)
    code = refused.process.wait(timeout=10)
    check(code not in (0, None) and refused.port is None, "--pages naming a folder without the bundle refuses the start", code)


# ---- the directory ------------------------------------------------------------

def directory_checks():
    for scenario in DIRECTORY["scenarios"]:
        if scenario["name"] == RATE or "settings" in scenario:
            continue
        name = scenario["name"]
        standin = StandIn("directory-%d" % DIRECTORY["scenarios"].index(scenario), "--directory", DIRECTORY["directory"])
        problems = []
        for index, step in enumerate(scenario["steps"], 1):
            if "tombstone" in step:
                status, text, _ = standin.request("POST", "/stand-in/tombstone/" + step["tombstone"])
                if status != 200:
                    problems.append("step %d, tombstone: status %d: %s" % (index, status, text[:200]))
                continue
            expect = step["expect"]
            body = expect.get("body", {})
            if body.get("error") == "unverified" and body.get("reason") != "broken_link":
                continue
            request = step["request"]
            path = request["path"]
            if request.get("query"):
                path += "?" + "&".join("%s=%s" % kv for kv in request["query"].items())
            body = None if request.get("body") is None else request["body"]
            status, text, headers = standin.request(request["method"], path, body)
            where = "step %d, %s %s" % (index, request["method"], request["path"])
            if status != expect["status"]:
                problems.append("%s: status %d, not %d: %s" % (where, status, expect["status"], text[:200]))
                continue
            if status == 413:
                continue
            answer = json.loads(text)
            for field, value in expect.get("body", {}).items():
                if answer.get(field, "<absent>") != value:
                    problems.append("%s: %s is %r, not %r" % (where, field, answer.get(field, "<absent>"), value))
            for header, value in expect.get("headers", {}).items():
                if headers.get(header.lower()) != value:
                    problems.append("%s: header %s is %r" % (where, header, headers.get(header.lower())))
            for entry in answer.get("entries", []):
                if jcs(entry) not in text:
                    problems.append("%s: an entry is not on the wire as its canonical bytes" % where)
        check(not problems, "directory: " + name, "\n  ".join(problems))
        standin.stop()


# ---- the names -----------------------------------------------------------------

def name_checks():
    handles = DIRECTORY["handles"]
    for number, scenario in enumerate(handles["scenarios"]):
        standin = StandIn("names-%d" % number, "--directory", DIRECTORY["directory"])
        _, text, _ = standin.request("GET", "/v1/legal/version")
        version = json.loads(text)["policy_version"]
        problems = []
        for index, step in enumerate(scenario["steps"], 1):
            where = "step %d" % index
            if "register" in step:
                status, text, _ = standin.request("POST", "/directory/v1/register", DIRECTORY["entries"][step["register"]])
                if status != 200:
                    problems.append("%s, register: status %d: %s" % (where, status, text[:200]))
                continue
            if "tombstone" in step:
                status, text, _ = standin.request("POST", "/stand-in/tombstone/" + step["tombstone"])
                if status != 200:
                    problems.append("%s, tombstone: status %d: %s" % (where, status, text[:200]))
                continue
            if "claim" in step:
                claim = step["claim"]
                for operation, path, body in [("policy.accept", "/v1/legal/accept", {"policy_version": version}),
                                              ("handle.claim", "/v1/namespaces/personal/claim", {"handle": claim["handle"]})]:
                    status, sent, _ = standin.request("POST", path, unsigned(handles["registry"], operation, claim["identifier"], body),
                                                      raw=True)
                where += ", claim " + claim["handle"]
            else:
                status, sent, _ = standin.request(step["request"]["method"], step["request"]["path"], raw=True)
                where += ", %s %s" % (step["request"]["method"], step["request"]["path"])
            text = sent.decode("utf-8", "replace")
            expect = step["expect"]
            if status != expect["status"]:
                problems.append("%s: status %d, not %d: %s" % (where, status, expect["status"], text[:200]))
            elif "answer" in expect:
                # The stand-in names its own address as the registry, the host
                # CYFR asks it at.
                answer = dict(expect["answer"])
                if "registry" in answer:
                    answer["registry"] = "127.0.0.1"
                if json.loads(text) != answer:
                    problems.append("%s: answered %s, not %s" % (where, text[:200], jcs(answer)))
            elif not refusal_of(sent, expect["code"]):
                problems.append("%s: refused %s, not with the code %s in every client's grammar" % (where, text[:200], expect["code"]))
        check(not problems, "names: " + scenario["name"], "\n  ".join(problems))
        standin.stop()


# Whether `sent`, an answer's bytes as sent, are the refusal `code` in the
# grammar every client reads it by (the fixture's handles comment): valid
# UTF-8, an object whose errors is a non-empty array, its first an object with
# this code and a string message, the whole in JCS's domain (no null, every
# number an integer of at most 2^53 - 1 in magnitude) and no string, key or
# value, holding an unpaired surrogate (json.loads keeps a lone \u escape as
# one).
def refusal_of(sent, code):
    try:
        envelope = json.loads(sent.decode("utf-8"))
    except ValueError:
        return False
    errors = envelope.get("errors") if isinstance(envelope, dict) else None
    first = errors[0] if isinstance(errors, list) and errors else None
    return (isinstance(first, dict) and first.get("code") == code and isinstance(first.get("message"), str)
            and jcs_value(envelope))


def jcs_value(value):
    if isinstance(value, dict):
        return all(jcs_value(k) and jcs_value(v) for k, v in value.items())
    if isinstance(value, list):
        return all(jcs_value(v) for v in value)
    if isinstance(value, str):
        return not any(0xD800 <= ord(c) <= 0xDFFF for c in value)
    if isinstance(value, bool):
        return True
    return isinstance(value, int) and abs(value) <= 2 ** 53 - 1


def grammar_checks():
    cases = [
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"refused"}]}', True),
        (b'{"extra":{"ok":1},"errors":[{"code":"SLUG_TAKEN","message":"refused","x":true},7]}', True),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"\\\\ud800 \\ud83d\\ude00"}]}', True),
        (b'{"errors":[]}', False),
        (b'{"errors":[{"code":4,"message":"refused"}]}', False),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":false}]}', False),
        (b'{"errors":[{"code":"OTHER","message":"refused"}]}', False),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"refused"}],"extra":null}', False),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"refused"},null]}', False),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"refused"}],"extra":9007199254740992}', False),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"refused"}],"extra":0.5}', False),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"\\ud800"}]}', False),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"\\udc00"}]}', False),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"refused"}],"\\ud800":1}', False),
        (b'{"errors":[{"code":"SLUG_TAKEN","message":"\xed\xa0\x80"}]}', False),
    ]
    for sent, read in cases:
        check(refusal_of(sent, "SLUG_TAKEN") == read, "the refusal grammar %s %s" % ("reads" if read else "refuses", sent))


# A request in the signed shape whose signature is nothing.
def unsigned(registry, operation, identifier, body):
    return {"protocol": "cyfr-registry-request/v2", "registry": registry, "operation": operation,
            "identifier": identifier, "signer": "unsigned", "nonce": "AAAAAAAAAAAAAAAAAAAAAA",
            "expires_at": int(time.time() * 1000) + 120000, "body": body, "sig": "unsigned"}


# ---- the account log's grammar ------------------------------------------------

def identity_checks():
    entries = IDENTITY["entries"]

    def decided(chain):
        """Whether the stand-in decides the chain by what its last entry says: one
        that changes the passkeys, and is taken, or refused for a key that is none,
        for its maker, or as listed already. Left out is what turns on a signature or
        on who may sign (wrong_signer), on the log's order (the directory's own
        scenarios have it), and a removal of a key that is not listed."""
        last, error = entries[chain["entries"][-1]]["entry"], chain.get("error")
        if last.get("kind") not in ("add_key", "remove_key", "recover"):
            return False
        return error is None or error["index"] == len(chain["entries"]) - 1 and (
            error["reason"] == "duplicate_key" or error.get("field") in ("key", "keys", "aaguid"))

    chains = [c for c in IDENTITY["chains"] if decided(c)]
    kinds = lambda taken: {entries[c["entries"][-1]]["entry"]["kind"] for c in chains if ("error" not in c) == taken}
    check(kinds(True) == {"add_key", "remove_key", "recover"} == kinds(False),
          "identity.json holds chains that add, remove and replace the passkeys of an account, and some that are refused", [c["name"] for c in chains])
    for number, chain in enumerate(chains):
        standin = StandIn("identity-%d" % number, "--directory", IDENTITY["directory"])
        genesis, *rest = [entries[n]["entry"] for n in chain["entries"]]
        status, text, _ = standin.request("POST", "/directory/v1/register", genesis)
        identifier = json.loads(text).get("identifier") if status == 200 else None
        answers = [standin.request("POST", "/directory/v1/%s/append" % identifier, entry)[:2] for entry in rest]
        held = status == 200 and all(s == 200 for s, _ in answers[:-1])
        last_status, last_text = answers[-1]
        error = chain.get("error")
        if error is None:
            held = held and last_status == 200 and json.loads(last_text).get("result") == "accepted"
        else:
            twice = error["reason"] == "duplicate_key"
            want = {"error": "duplicate_key"} if twice else {"error": "invalid", "reason": error["reason"], "field": error["field"]}
            held = held and last_status == (409 if twice else 422) and json.loads(last_text) == want
        check(held, "identity: " + chain["name"], (status, text, answers))
        standin.stop()


# ---- routes it does not own ----------------------------------------------------

def unowned_checks():
    alone = StandIn("unowned")
    status, _, _ = alone.request("GET", "/v1/entries?q=x")
    check(status == 404, "a GET of a route the stand-in does not own answers 404", status)
    for method in ["POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE", "CONNECT", "PROPFIND"]:
        status, _, _ = alone.request(method, "/v1/entries", "{}")
        check(status == 405, "%s on a route the stand-in does not own answers 405" % method, status)
    alone.stop()


# ---- stopping and restarting ----------------------------------------------------

# ---- TLS ----------------------------------------------------------------------

def authority(folder):
    """An authority of the test's own and its certificate for dir.test and
    127.0.0.1: (authority.pem, cert.pem, key.pem)."""
    os.makedirs(folder, exist_ok=True)
    ca, ca_key = os.path.join(folder, "authority.pem"), os.path.join(folder, "authority.key")
    cert, key, csr = (os.path.join(folder, n) for n in ("cert.pem", "key.pem", "cert.csr"))
    ext = os.path.join(folder, "ext")
    with open(ext, "w") as f:
        f.write("subjectAltName=DNS:dir.test,IP:127.0.0.1\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n")
    for command in (
        ["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "1",
         "-subj", "/CN=stand-in test authority", "-addext", "basicConstraints=critical,CA:TRUE",
         "-addext", "keyUsage=critical,keyCertSign,cRLSign", "-keyout", ca_key, "-out", ca],
        ["openssl", "req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
         "-subj", "/CN=dir.test", "-keyout", key, "-out", csr],
        ["openssl", "x509", "-req", "-in", csr, "-CA", ca, "-CAkey", ca_key, "-set_serial", "1", "-days", "1",
         "-extfile", ext, "-out", cert],
    ):
        subprocess.run(command, check=True, capture_output=True)
    return ca, cert, key


def tls_checks():
    ca, cert, key = authority(os.path.join(scratch, "tls-authority"))
    trusting = ssl.create_default_context(cafile=ca)
    served = ["--origin", "https://dir.test", "--pages", PAGES]
    secure = StandIn("tls", *served, "--tls", cert, key, tls=trusting)
    plain = StandIn("tls-plain", *served)
    check(secure.port is not None, "a stand-in starts with --tls and the authority's certificate", secure.port)
    if secure.port is None:
        plain.stop()
        return
    for path in ["/account/config.json", "/account/new", "/account/account.js", "/v1/legal/version", "/v1/handles/alice"]:
        over_tls = secure.request("GET", path, raw=True)
        over_http = plain.request("GET", path, raw=True)
        same = lambda a: (a[0], a[1], a[2].get("content-type"), a[2].get("etag"), a[2].get("content-security-policy"))
        check(same(over_tls) == same(over_http),
              "over TLS, verified against the authority, %s answers as over plain HTTP" % path, (same(over_tls)[0], same(over_http)[0]))
    try:
        connection = http.client.HTTPConnection("127.0.0.1", secure.port, timeout=10)
        connection.request("GET", "/account/config.json")
        answered = connection.getresponse().status
    except (OSError, http.client.HTTPException):
        answered = None
    check(answered is None, "a client that speaks plain HTTP to the TLS listener gets no answer", answered)
    status, _, _ = secure.request("GET", "/account/config.json")
    check(status == 200, "after it, the next TLS client is answered", status)
    secure.stop()
    plain.stop()

    # One state at two addresses: what is written at the first is read at the
    # second, over TLS.
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        second_port = free.getsockname()[1]
    both = StandIn("tls-also", *served, "--also-tls", "127.0.0.1:%d" % second_port, cert, key)
    genesis = DIRECTORY["entries"]["genesis-alice"]
    wrote, _, _ = both.request("POST", "/directory/v1/register", genesis)
    first_port, both.port, both.tls = both.port, second_port, trusting
    path = "/directory/v1/per_" + hashlib.sha256(genesis.encode()).hexdigest()
    over_tls = both.request("GET", path)
    both.port, both.tls = first_port, None
    check(wrote == 200 and over_tls[0] == 200 and over_tls[:2] == both.request("GET", path)[:2],
          "with --also-tls the log written over plain HTTP is read at the second address over TLS", (wrote, over_tls[:2]))
    both.stop()


def lifecycle_checks():
    state = os.path.join(scratch, "restart-state.json")
    first = StandIn("restart-1", "--directory", "https://dir.test", state=state)
    genesis = json.loads(DIRECTORY["entries"]["genesis-alice"])
    alice = "per_" + hashlib.sha256(DIRECTORY["entries"]["genesis-alice"].encode()).hexdigest()
    first.request("POST", "/directory/v1/register", genesis)
    version = json.loads(first.request("GET", "/v1/legal/version")[1])["policy_version"]
    first.request("POST", "/v1/legal/accept", request_of("policy_accept", policy_version=version))
    first.request("POST", "/v1/namespaces/personal/claim", request_of("handle_claim"))
    log = first.request("GET", "/directory/v1/" + alice)
    code = first.stop(signal.SIGTERM)
    check(code == 0, "the stand-in stops on SIGTERM", code)
    saved = json.load(open(state))
    check(saved.get("directory") == "https://dir.test" and saved.get("names") == {"alice": request_of("handle_claim")["identifier"]},
          "the state file records the directory it serves and the names", saved.get("directory"))

    second = StandIn("restart-2", "--directory", "https://dir.test", state=state)
    status, text, _ = second.request("GET", "/v1/handles/alice")
    check(status == 200 and json.loads(text)["handle"] == "alice", "a restart from the state file keeps the names", (status, text))
    again = second.request("GET", "/directory/v1/" + alice)
    check(again[:2] == log[:2], "a restart from the state file keeps the logs", (again[:2], log[:2]))
    second.stop()

    elsewhere = StandIn("restart-3", "--directory", "https://other.test", state=state)
    code = elsewhere.process.wait(timeout=10)
    check(code not in (0, None) and elsewhere.port is None,
          "a state file naming another directory refuses the start", code)


try:
    registry_checks()
    token_checks()
    directory_checks()
    grammar_checks()
    name_checks()
    identity_checks()
    unowned_checks()
    page_checks()
    tls_checks()
    lifecycle_checks()
finally:
    for process in running:
        if process.poll() is None:
            process.kill()
            process.wait()
    subprocess.run(["rm", "-rf", scratch])

print("%d/%d passed" % (checks - len(failures), checks))
sys.exit(1 if failures else 0)
