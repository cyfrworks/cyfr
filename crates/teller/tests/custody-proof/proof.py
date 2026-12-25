#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Custody, proved with two users: the teller's and the home's.

    python3 -I crates/teller/tests/custody-proof/proof.py [--runs N]

It builds `cyfr-teller` and the stand-in home (`examples/home.rs`), static,
and runs each in a container of its own under a user of its own, as the
Compose services do, with a browser that seals with WebCrypto and an
upstream that is api.openai.com and api.telegram.org by the proof's own
certificates. Then:

1. The teller does not start as the home's user, or on a folder another
   user may read: exit 78. A third user who reaches its socket is hung up
   on.
2. A key and a bot token go from the browser into the teller's keeping and
   out to the upstream, one in a header and one in the path, while the home
   carries every message. Idle, the teller exits 0; started again, it is
   cold and still refuses an older opening.
3. Neither secret is anywhere in the home's memory or in what any part
   wrote, in any form `inventory` lists. All of that memory was read, and
   each part's log was collected and is what that part had to say, line for
   line: the teller's has one for each job, in order. The same search finds
   the secrets in the browser's memory, so it would have found them in the
   home's.

What it holds these to is itself held to made-up cases first: a search that
read a part of the memory is no search of it.

It ends with the teller's start time and memory, cold and warm, the medians
of N starts (10). It needs Docker, openssl and a C compiler, takes about
a minute and a quarter once built, most of it the teller's own idle minute,
and removes all it made.
"""

import argparse
import base64
import hashlib
import json
import os
import pathlib
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.parse

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[3]
IMAGE = "node:22-slim"
HOME, TELLER, STRANGER, BROWSER, UPSTREAM = 10001, 10002, 10003, 10004, 10005
PORT = 443
# How many seconds after its last job a warm teller ends.
IDLE = 60
HOSTS = ["api.openai.com", "api.telegram.org"]
# What the upstream repeats, as the home is told it.
MASKED = "you sent [REDACTED], or [REDACTED]."
BASE = {
    "home": "abcdefghijklmnop",
    "athanor": "ath_01a09fee-045b-770b-b745-a62792bb8798",
    "revision": 1,
    "disclosable": False,
}
KEY_BINDING = {
    **BASE,
    "entry": "ent_01a09fee-045b-770b-b745-a62792bb8799",
    "kind": "api_key",
    "destination": {"hosts": HOSTS[:1], "scheme": "https", "port": PORT, "methods": ["POST"], "paths": ["/v1"]},
}
BOT_BINDING = {
    **BASE,
    "entry": "ent_01a09fee-045b-770b-b745-a62792bb8800",
    "kind": "chat",
    "destination": {"hosts": HOSTS[1:], "scheme": "https", "port": PORT, "methods": ["POST"], "paths": []},
}


def run(*args, check=True, **options):
    done = subprocess.run([str(arg) for arg in args], capture_output=True, text=True, **options)
    if check and done.returncode != 0:
        sys.exit(f"{' '.join(map(str, args))}\nexit {done.returncode}\n{done.stdout}{done.stderr}")
    return done


def proved(what, held, seen=""):
    print(f"{'ok  ' if held else 'FAIL'} {what}", flush=True)
    if not held:
        sys.exit(f"it saw: {seen}")


def build():
    """The teller as it is shipped, and the home, which only a test build has."""
    triple = next(line.split()[1] for line in run("rustc", "-vV").stdout.splitlines() if line.startswith("host:"))
    flags = {**os.environ, "RUSTFLAGS": "-C target-feature=+crt-static"}
    for what in (["--release", "--bin", "cyfr-teller"], ["--example", "home"]):
        command = ["cargo", "build", "--locked", "-p", "teller", *what, "--target", triple]
        subprocess.run(command, cwd=ROOT, env=flags, check=True)
    metadata = json.loads(run("cargo", "metadata", "--no-deps", "--format-version", "1", cwd=ROOT).stdout)
    built = pathlib.Path(metadata["target_directory"]) / triple
    return built / "release" / "cyfr-teller", built / "debug" / "examples" / "home"


def certificates(folder):
    """An authority, and what each host shows of it. Answers its certificate."""
    folder.mkdir()

    def openssl(*args):
        run("openssl", *args, cwd=folder)

    new = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes"]
    openssl("req", "-x509", *new, "-keyout", "root.key", "-out", "root.crt", "-days", 2, "-subj", "/CN=custody proof")
    for host in HOSTS:
        openssl("req", *new, "-keyout", f"{host}.key", "-out", f"{host}.csr", "-subj", f"/CN={host}")
        (folder / "names").write_text(f"subjectAltName=DNS:{host}\n")
        signing = ["-CA", "root.crt", "-CAkey", "root.key", "-CAcreateserial", "-days", 2, "-extfile", "names"]
        openssl("x509", "-req", "-in", f"{host}.csr", *signing, "-out", f"{host}.crt")
    for file in (folder, *folder.iterdir()):
        file.chmod(0o755)
    return (folder / "root.crt").read_text()


def inventory(texts):
    """Every form a secret could be held or written in, each by its name:
    what both the memory and the logs are searched for."""
    forms = {}
    for name, text in texts.items():
        raw = text.encode()
        percent = urllib.parse.quote(text, safe="")
        forms |= {
            f"{name} as it is": raw,
            f"{name} in UTF-16": text.encode("utf-16-le"),
            f"{name} in hex": raw.hex().encode(),
            f"{name} in upper-case hex": raw.hex().upper().encode(),
            f"{name} percent encoded": percent.encode(),
            f"{name} percent encoded in lower case": re.sub("%..", lambda found: found[0].lower(), percent).encode(),
        }
        # Base64 of a text that has the secret in it depends on how many
        # bytes come before: these are the characters that are its own.
        for before in range(3):
            encoded = base64.b64encode(bytes(before) + raw).rstrip(b"=")
            whole = encoded[[0, 2, 3][before] : len(encoded) - ((before + len(raw)) % 3 != 0)]
            forms[f"{name} in base64 after {before}"] = whole
            forms[f"{name} in URL base64 after {before}"] = whole.replace(b"+", b"-").replace(b"/", b"_")
    return forms


def held_in(written, forms):
    return [name for name, form in forms.items() if form in written]


def is_whole(seen):
    """Whether a search of a process's memory read all of it."""
    return seen["mapped"] > 0 and seen["read"] == seen["mapped"] and seen["unread"] == []


class Lines:
    """A container spoken with a line of JSON at a time."""

    def __init__(self, *command):
        self.process = subprocess.Popen(list(map(str, command)), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.heard = []

    def ask(self, what):
        self.process.stdin.write(json.dumps(what) + "\n")
        self.process.stdin.flush()
        return self.next()

    def next(self):
        line = self.process.stdout.readline()
        self.heard.append(line)
        return json.loads(line or "{}")


class Proof:
    def __init__(self, binaries, scratch):
        self.name = f"cyfr-custody-{os.getpid()}"
        self.scratch = scratch
        self.mounts = []
        # Copies every user may read, whatever this one's umask is.
        for folder, files in (("/bin/cyfr", binaries), ("/proof", HERE.glob("*.mjs"))):
            copies = scratch / pathlib.Path(folder).name
            copies.mkdir()
            copies.chmod(0o755)
            for file in files:
                shutil.copyfile(file, copies / file.name)
                (copies / file.name).chmod(0o755)
            self.mounts += ["-v", f"{copies}:{folder}:ro"]
        self.folder = ["-v", f"{self.name}-teller:/teller"]
        self.run_folder = ["-v", f"{self.name}-run:/run/cyfr"]

    def container(self, role, user, *options):
        """The start of a `docker run` for one part, which holds no right."""
        limits = ["--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--read-only"]
        named = ["--name", f"{self.name}-{role}", "--label", f"cyfr-custody={self.name}"]
        return ["docker", "run", *named, "--user", user, *limits, *self.mounts, *options]

    def as_root(self, *command, **options):
        """What an operator does to the folders before either starts."""
        return run("docker", "run", "--rm", *self.folder, *self.run_folder, *self.mounts, IMAGE, *command, **options)

    def teller(self, role, *options, user=TELLER, home=HOME):
        # The run folder hands its group, the home's, to the socket in it.
        memory = ["--memory", "64m", "--memory-swap", "64m"]
        where = [*self.folder, *self.run_folder, "--network", f"{self.name}-net"]
        command = ["/bin/cyfr/cyfr-teller", "--dir", "/teller", "--socket", "/run/cyfr/teller.sock"]
        started = self.container(role, f"{user}:{user}", *memory, *where, *options)
        return [*started, IMAGE, *command, "--home-uid", home]

    def home(self, role, user=HOME):
        # It reaches nothing but the socket.
        options = ["-i", "--network", "none", *self.run_folder]
        return Lines(*self.container(role, f"{user}:{HOME}", *options), IMAGE, "/bin/cyfr/home", "/run/cyfr/teller.sock")

    def logs(self, role):
        """All a part wrote. One that cannot be collected ends the proof."""
        done = subprocess.run(["docker", "logs", f"{self.name}-{role}"], capture_output=True)
        if done.returncode != 0:
            sys.exit(f"the {role}'s log was not collected: exit {done.returncode}\n{done.stderr.decode()}")
        return done.stdout + done.stderr

    def written(self, role, expected, part=lambda line: line):
        """All a part wrote, once its lines are `expected`: each of them, in
        that order and no other. `part` is what of a line is compared."""
        for _ in range(100):
            log = self.logs(role)
            lines = [part(json.loads(line)) for line in log.splitlines()]
            if lines == expected:
                break
            time.sleep(0.05)
        proved(f"the {role} wrote the {len(expected)} lines it had to and no other", lines == expected, f"{lines}\nand not {expected}")
        return log

    def found_in(self, role, forms):
        """What of `forms` the first process of a container holds."""
        look = ["docker", "exec", "-i", "--user", "0", "--privileged", f"{self.name}-{role}", "node", "/proof/scan.mjs", "1"]
        seen = json.loads(run(*look, input=wanted(forms)).stdout)
        proved(f"all {seen['mapped']} bytes of the {role}'s memory were read", is_whole(seen), seen)
        return seen["found"]

    def can_fail(self, forms):
        """Holds the two searches to cases that are made up."""
        check = ["docker", "run", "--rm", "-i", *self.mounts, IMAGE, "node", "/proof/scan-check.mjs"]
        seen = json.loads(run(*check, input=wanted(forms)).stdout)
        short = seen["short"]
        proved("a search that read 32 bytes of 4096 is not taken for a whole one", (short["read"], short["mapped"]) == (32, 4096)
               and not is_whole(short), short)
        proved("nor is one that failed half way", not is_whole(seen["failing"]), seen["failing"])
        pieces = seen["pieces"]
        proved("one that came in pieces is, and finds every form", is_whole(pieces) and pieces["found"] == sorted(forms), pieces)
        lost = [name for name, form in forms.items() if name not in held_in(b"a log " + form + b" goes on", forms)]
        proved("the search of a log finds every form", not lost, lost)

    def prepare(self, authority):
        run("docker", "network", "create", "--internal", "--label", f"cyfr-custody={self.name}", f"{self.name}-net")
        for volume in ("teller", "run"):
            run("docker", "volume", "create", "--label", f"cyfr-custody={self.name}", f"{self.name}-{volume}")
        policy = json.dumps({"private_hosts": HOSTS, "certificate_roots": [authority]})
        owned = f"cat > /teller/policy.json && chown -R {TELLER}:{TELLER} /teller && chmod 0700 /teller"
        shared = f"chown {TELLER}:{HOME} /run/cyfr && chmod 2770 /run/cyfr"
        run("docker", "run", "--rm", "-i", *self.folder, *self.run_folder, IMAGE, "sh", "-c", f"{owned} && {shared}", input=policy)

    def upstream(self):
        options = ["-d", "--network", f"{self.name}-net", "-v", f"{self.scratch / 'certificates'}:/certificates:ro"]
        options += ["--sysctl", "net.ipv4.ip_unprivileged_port_start=0"]
        run(*self.container("upstream", UPSTREAM, *options), IMAGE, "node", "/proof/upstream.mjs", "/certificates", PORT)
        for _ in range(100):
            if b"listening" in self.logs("upstream"):
                break
            time.sleep(0.05)
        address = "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}"
        return run("docker", "inspect", "-f", address, f"{self.name}-upstream").stdout.strip()

    def refuses_to_start(self):
        done = run(*self.teller("as-home", "--rm", user=HOME), check=False)
        proved("as the home's own user it does not start: exit 78", done.returncode == 78, done)
        for mode in ("0750", "0500"):
            self.as_root("chmod", mode, "/teller")
            done = run(*self.teller("wrong-mode", "--rm"), check=False)
            proved(f"on a folder that is {mode} it does not start: exit 78", done.returncode == 78, done)
        self.as_root("chmod", "0700", "/teller")
        done = run(*self.teller("not-its-own", "--rm", user=STRANGER), check=False)
        proved("on another user's folder it does not start: exit 78", done.returncode == 78, done)

    def remove(self):
        kept = f"label=cyfr-custody={self.name}"
        for kind, remove in (("ps", ["rm", "-f"]), ("volume", ["volume", "rm"]), ("network", ["network", "rm"])):
            listing = ["ps", "-a"] if kind == "ps" else [kind, "ls"]
            if ids := run("docker", *listing, "-q", "--filter", kept).stdout.split():
                run("docker", *remove, *ids, check=False)


def hello(generation=None):
    job = {"job": "hello", "v": "cyfr-teller/v1", "home": BASE["home"]}
    if generation is not None:
        job["opening"] = {"activation": "act_01a09fee-045b-770b-b745-a62792bb8800", "generation": generation}
    return {"job": job}


def send(binding, envelope, address, url, placement, body):
    head = {"method": "POST", "url": url, "headers": [["content-type", "application/json"]]}
    limits = {"request_bytes": 65536, "response_bytes": 65536, "timeout_ms": 10000}
    job = {"job": "send", "generation": 7, "binding": binding, "envelope": envelope, "head": head}
    return {"job": {**job, "address": f"{address}:{PORT}", "placement": placement, "limits": limits}, "body": body}


def logged(job, outcome, binding=None, **more):
    """The line the teller writes for a job, but for how long it took."""
    line = {"job": job, "kind": None, "entry": None, "host": None, "outcome": outcome, "status": None}
    if binding:
        line |= {"kind": binding["kind"], "entry": binding["entry"]}
    return {**line, "request_bytes": 0, "response_bytes": 0, **more}


def untimed(line):
    """A line of the teller's without how long the job took, which every
    line for a job says."""
    if line["job"] and not (isinstance(line.get("ms"), int) and line["ms"] >= 0):
        return line
    return {name: value for name, value in line.items() if name != "ms"}


def said(heard):
    """The answer in what the home heard, or how the job ended without one."""
    return heard.get("answer") or {"answer": None, "ended": heard.get("ended")}


def wanted(forms):
    """`forms` as the search of a memory reads them."""
    return json.dumps({name: form.hex() for name, form in forms.items()})


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def prove(proof, runs):
    key = f"sk-proj-{secrets.token_urlsafe(36)}"
    token = f"{secrets.randbelow(10**10):010}:AA{secrets.token_urlsafe(25)}"
    proof.prepare(certificates(proof.scratch / "certificates"))
    forms = inventory({"key": key, "token": token})
    proof.can_fail(forms)
    proof.refuses_to_start()

    address = proof.upstream()
    run(*proof.teller("teller", "-d"))
    stranger = proof.home("stranger", user=STRANGER)
    heard = stranger.ask(hello())
    proved("a third user at its socket is hung up on", heard["answer"] is None and heard["ended"] != "whole", heard)

    home, browser = proof.home("home"), Lines(*proof.container("browser", BROWSER, "-i", "--network", "none"), IMAGE, "node", "/proof/browser.mjs")
    proved("the browser is ready", browser.next() == {"ready": True})
    heard = said(home.ask(hello()))
    proved("a probe is answered, with no floor yet", heard["answer"] == "hello" and heard["floor"] is None, heard)
    heard = said(home.ask(hello(7)))
    proved("the opening at 7 is served", heard["answer"] == "hello" and heard["floor"] is None, heard)
    intake = heard["intake"]

    kept = {}
    for name, binding, secret in (("key", KEY_BINDING, key), ("token", BOT_BINDING, token)):
        document = json.dumps({"value": secret}, separators=(",", ":"))
        sealed = browser.ask({"intake": intake, "binding": binding, "document": document})["sealed"]
        seal = {"job": "seal", "generation": 7, "sealed": sealed}
        heard = said(home.ask({"job": {**seal, "binding": {**binding, "revision": 2}}}))
        proved(f"the {name} does not open for other facts than the browser showed", heard == {"answer": "refused", "why": "binding_mismatch"}, heard)
        heard = said(home.ask({"job": {**seal, "binding": binding}}))
        proved(f"the {name} is sealed for keeping", heard["answer"] == "sealed", heard)
        kept[name] = heard["envelope"]

    openai = send(
        KEY_BINDING, kept["key"], address, "https://api.openai.com/v1/chat/completions",
        {"in": "header", "name": "authorization", "template": "Bearer {}"}, '{"model":"m"}',
    )
    telegram = send(
        BOT_BINDING, kept["token"], address, "https://api.telegram.org/",
        {"in": "path", "template": "/bot{}/sendMessage"}, '{"chat_id":1,"text":"hello"}',
    )
    for name, job in (("key", openai), ("token", telegram)):
        heard = home.ask(job)
        answered = said(heard)["answer"] == "head" and heard["answer"]["status"] == 200
        proved(f"the request with the {name} is answered", answered and heard["ended"] == "whole", heard)
        proved(f"the {name} is masked wherever the answer had it", heard["body"] == MASKED
               and ["x-seen", "it was [REDACTED]"] in heard["answer"]["headers"], heard)
    got = {"host": HOSTS[0], "method": "POST", "path": digest("/v1/chat/completions"),
           "authorization": digest(f"Bearer {key}"), "body": openai["body"]}
    upstream = [{"listening": True}, got, {
        "host": HOSTS[1], "method": "POST", "path": digest(f"/bot{token}/sendMessage"),
        "authorization": digest(""), "body": telegram["body"],
    }]
    # The key in its header and the token in its path, by their digests.
    proof.written("upstream", upstream)

    elsewhere = json.loads(json.dumps(openai))
    elsewhere["job"]["head"]["url"] = "https://api.telegram.org/v1"
    heard = said(home.ask(elsewhere))
    proved("the key goes to no other host", heard == {"answer": "refused", "why": "destination_mismatch"}, heard)

    # Its own exit, before anything starts it again: a container that runs
    # again says nothing of how it ended.
    began = time.monotonic()
    code = run("docker", "wait", f"{proof.name}-teller", timeout=IDLE * 2).stdout.strip()
    waited = time.monotonic() - began
    proved(f"idle, it exited 0 after {waited:.1f} s", code == "0" and IDLE - 1 < waited < IDLE + 10, (code, waited))
    run("docker", "start", f"{proof.name}-teller")
    heard = said(home.ask(hello(6)))
    proved("started again, it refuses an older opening", heard == {"answer": "refused", "why": "stale_generation"}, heard)
    heard = home.ask(openai)
    proved("and it still opens what it kept", said(heard)["answer"] == "head" and heard["ended"] == "whole", heard)

    found = proof.found_in("browser", forms)
    proved("the search finds both secrets where they were typed", {"key as it is", "token as it is"} <= set(found), found)
    found = proof.found_in("home", forms)
    proved("the home's memory holds neither", found == [], found)

    # The whole of what each part had to say.
    jobs = [{"job": None, "outcome": "not_the_home", "uid": STRANGER}, logged("hello", "done"), logged("hello", "done")]
    for binding in (KEY_BINDING, BOT_BINDING):
        jobs += [logged("seal", "binding_mismatch", binding), logged("seal", "done", binding)]
    answered = {"status": 200, "response_bytes": len(MASKED)}
    key_sent = logged("send", "done", KEY_BINDING, host=HOSTS[0], request_bytes=len(openai["body"]), **answered)
    jobs += [
        key_sent,
        logged("send", "done", BOT_BINDING, host=HOSTS[1], request_bytes=len(telegram["body"]), **answered),
        logged("send", "destination_mismatch", KEY_BINDING, host=HOSTS[1]),
        logged("hello", "stale_generation"),
        key_sent,
    ]
    logs = {
        "teller": proof.written("teller", jobs, untimed),
        "upstream": proof.written("upstream", [*upstream, got]),
        **{role: proof.written(role, list(map(json.loads, part.heard)))
           for role, part in (("home", home), ("stranger", stranger), ("browser", browser))},
    }
    for role, written in logs.items():
        found = held_in(written, forms)
        proved(f"nothing the {role} wrote holds either", not found, found)

    run("docker", "rm", "-f", f"{proof.name}-teller")
    command = ["docker", "run", "--rm", "-i", "--network", f"{proof.name}-net", *proof.folder, *proof.run_folder, *proof.mounts]
    measure = [*command, IMAGE, "node", "/proof/measure.mjs", TELLER, HOME, runs]
    medians = json.loads(run(*measure, input=json.dumps({"hello": hello(7), "send": openai})).stdout)
    print(f"\nthe teller, medians of {runs} starts:")
    for step, value in medians.items():
        print(f"  {step:42} {value:10.2f}")
    print(f"  {'the binary, kB':42} {(proof.scratch / 'cyfr' / 'cyfr-teller').stat().st_size / 1024:10.0f}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runs", type=int, default=10)
    options = parser.parse_args()
    binaries = build()
    with tempfile.TemporaryDirectory(prefix="cyfr-custody-", dir="/var/tmp") as scratch:
        os.chmod(scratch, 0o755)
        proof = Proof(binaries, pathlib.Path(scratch))
        try:
            prove(proof, options.runs)
        except SystemExit:
            # For whoever reads why, if there was a teller by then.
            subprocess.run(["docker", "logs", f"{proof.name}-teller"])
            raise
        finally:
            proof.remove()


main()
