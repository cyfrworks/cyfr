#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The backends service under docker compose, and a control plane that signs as CYFR does.

A Stack runs docker-compose.yml's `locus` service behind its egress guard
for the homes it is given, one of its own where it is given none, so the
keeper starts all three roles, and the suites ask the backends role, but for
the few that say which other. It is layered with compose.backends.yml, which
adds only the image under test, the folder that has the homes' files, the
probe program (probe-backend.mjs, an MCP server), the residue canary, the
pool's uid range, the kept homes' root and uid range (the keeper's
`--kept-homes`), on the guard a loopback port and a tools directory first on
its PATH, a stand-in for CYFR and IPv6 on the locus network. Everything else
(capabilities, security options, read-only root, `ipc: none`, tmpfs mounts,
the `homes` volume, limits, the network, the guard's rules and the service's
wait for the guard's health) is the shipped stack. The service listens in
the guard's namespace, so its port is read on the guard, and a second
instance of it runs in a namespace of its own (`alone`).

A Controller is the control plane's side of the backends wire as one home,
whose id every header names and from whose secret every key comes
(`imagesuite.Home`), reimplemented here from its vector file,
contracts/vectors/locus_backends.json: control messages signed under the
control key with a rising sequence, program environments sealed as the home's
teller seals them, to the key of the service lifetime `hello` learned
(tests/recipient.py), and session messages
(open, send and recv of a `run` session; input, output and resize of
a `terminal` one, its bytes in padded base64) and closes, on their own
route, signed as invokes under each owner's key. An open names a lifetime
of its own unless it is given one to ask again for, and a close the one
that opened its session. Every request can be given its own timestamp, nonce, sequence,
boot or key, and every signed session message is kept so it can be sent
again unchanged. The wire carries lines and bytes, never MCP: an
`McpClient` speaks MCP's JSON-RPC over a run session's lines to the probe
program, as CYFR's MCP client does, opening the session again and
initializing afresh when it has ended. The signing and sealing here must reproduce the vector
file: `check_vectors` runs when this module is loaded, before any container
starts, and `python3 tests/locus-backends-image/harness.py --self-check`
runs it alone, with no Docker.

The backends role's facts and the release's (its service, pool, port, user and
directories) are read from the role table's vector file,
contracts/vectors/locus_roles.json, when this module is loaded: the suites
take them from here and spell none.

Prerequisites of the suites that import this module: Docker Engine 28 or
later on a cgroup v2 host (the service bounds every backend with a cgroup of
its own, `writable-cgroups=true`), the Compose plugin, the image under test
built from Dockerfile.locus and named as the suites' one argument, and the
Go image Dockerfile.locus builds with, for the residue canary. A missing
prerequisite fails the suite; nothing is skipped.

The command runner, the teardown on a signal and the part of the Stack that
does not depend on the service come from tests/imagesuite.py.
"""

import base64
import hashlib
import hmac
import json
import os
import secrets
import socket
import sys
import time
import urllib.error
import urllib.request

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
if os.path.join(ROOT, "tests") not in sys.path:
    sys.path.append(os.path.join(ROOT, "tests"))

import imagesuite  # noqa: E402
import recipient  # noqa: E402
from imagesuite import PROJECT_PREFIX, listing, read_output, run  # noqa: E402

imagesuite.stop_on_signals()

with open(os.path.join(ROOT, "contracts", "vectors", "locus_roles.json"), encoding="utf-8") as _roles:
    _TABLE = json.load(_roles)

RELEASE = imagesuite.release_of(_TABLE["release"])
ROLE = next((role for role in _TABLE["roles"] if role["name"] == "backends"), None)
if ROLE is None:
    sys.exit("FAIL: contracts/vectors/locus_roles.json names no backends role")

SERVICE = RELEASE["service"]
GUARD = RELEASE["guard"]
NETWORK = RELEASE["network"]
PORT = ROLE["port"]
RUNTIME_PORT, BUILDS_PORT = (next(r["port"] for r in _TABLE["roles"] if r["name"] == name) for name in ("runtime", "builds"))
POOL_FIRST, POOL_LAST = ROLE["first_uid"], ROLE["last_uid"]
ENDPOINT_ADDRESS = RELEASE["endpoint_address"]
HOME_ADDRESS = RELEASE["home_address"]
# The stand-in for CYFR the overlay starts, by CYFR's name and at its fixed
# address on the locus network, and at its fixed endpoint address.
STAND_IN = "cyfr-stand-in"
# The backends role's process: its user and uid, its run folder and its
# spawns' homes' root.
ROLE_UID = ROLE["uid"]
ROLE_USER = ROLE["user"]
HOME_ROOT = ROLE["home_root"]
RUN_DIR = ROLE["run_dir"]
PROBE = "node /probe/probe-backend.mjs"
# cyfr-locus's effective, permitted and bounding sets: SETUID, SETGID and
# KILL alone.
KEEPER_CAPS = "00000000000000e0"
# The MCP revision a client initializes a stdio program at.
MCP_VERSION = "2025-03-26"
# The kept homes: the keeper's `--kept-homes <root>:<first>-<last>`, which
# the shipped compose entrypoint names and the overlay repeats. A kept
# home's uid is drawn from this range, outside the pools and the image's
# users.
KEPT_ROOT = ROLE["kept_root"]
KEPT_FIRST, KEPT_LAST = ROLE["kept_first_uid"], ROLE["kept_last_uid"]

with open(os.path.join(ROOT, "contracts", "vectors", "locus_backends.json"), encoding="utf-8") as _vectors:
    WIRE = json.load(_vectors)

VERSION = WIRE["version"]
LABEL = WIRE["label"]
AUTH_HEADER = WIRE["auth_header"]
BOOT_HEADER = WIRE["boot_header"]
ROUTES = WIRE["routes"]
STATUSES = WIRE["statuses"]
BOUNDS = WIRE["bounds"]
WINDOW_MS = WIRE["window_ms"]


def pool_user(uid):
    """The name the image gives a backend uid: the role's user prefix and the uid's two-digit ordinal in the pool (Dockerfile.locus)."""
    return f"{ROLE['user_prefix']}{uid - POOL_FIRST + 1:02d}"


def ending(why):
    """A brain driver's last line when it ends of itself, as Go writes it: its `ending`, naming `why`."""
    return json.dumps({"t": "ending", "why": why}, separators=(",", ":"))


def expect(condition, message, detail=None):
    if not condition:
        text = detail if isinstance(detail, str) else json.dumps(detail, indent=2, default=str)
        sys.exit(f"FAIL: {message}\n{(text or '')[:6000]}")
    print(f"ok: {message}", flush=True)


def eventually(check, what, timeout_s=15):
    """The first truthy answer of `check`, polled until `timeout_s` passes; the suite fails after it."""
    deadline = time.monotonic() + timeout_s
    while True:
        value = check()
        if value:
            return value
        if time.monotonic() > deadline:
            sys.exit(f"FAIL: timed out waiting for {what}")
        time.sleep(0.1)


def now_ms():
    return int(time.time() * 1000)


def wire_json(value):
    """A body as every end writes it: keys sorted, no whitespace."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def new_lifetime(boot, random_hex=None):
    """A lifetime's text, of the service's `boot`."""
    return f"lt_{hashlib.sha256(boot.encode()).hexdigest()[:32]}_{random_hex or secrets.token_hex(16)}"


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def b64(data):
    """A terminal's bytes as the wire carries them: standard base64 with padding."""
    return base64.b64encode(data).decode()


def unb64(text):
    """A terminal's bytes from the wire's base64, refusing any other alphabet or a missing pad."""
    return base64.b64decode(text, validate=True)


# ————— AES-256-GCM, which a sealed environment is under —————
#
# The standard library has no AES, and the suites take no third-party
# package, so the block cipher and GCM are written out here and held to the
# vector file's sealed value by `check_vectors`.

_SBOX = bytearray(256)


def _build_sbox():
    p = q = 1
    while True:
        p = p ^ ((p << 1) & 0xFF) ^ (0x1B if p & 0x80 else 0)
        q ^= q << 1
        q ^= q << 2
        q ^= q << 4
        q &= 0xFF
        if q & 0x80:
            q ^= 0x09
        x = q ^ ((q << 1) | (q >> 7)) ^ ((q << 2) | (q >> 6)) ^ ((q << 3) | (q >> 5)) ^ ((q << 4) | (q >> 4))
        _SBOX[p] = (x ^ 0x63) & 0xFF
        if p == 1:
            break
    _SBOX[0] = 0x63


_build_sbox()


def _xtime(a):
    return ((a << 1) ^ 0x1B) & 0xFF if a & 0x80 else a << 1


def _expand_key(key):
    words = [list(key[i:i + 4]) for i in range(0, 32, 4)]
    rcon = 1
    for i in range(8, 60):
        word = list(words[i - 1])
        if i % 8 == 0:
            word = word[1:] + word[:1]
            word = [_SBOX[b] for b in word]
            word[0] ^= rcon
            rcon = _xtime(rcon)
        elif i % 8 == 4:
            word = [_SBOX[b] for b in word]
        words.append([a ^ b for a, b in zip(words[i - 8], word)])
    return [sum(words[r * 4:r * 4 + 4], []) for r in range(15)]


def _encrypt_block(round_keys, block):
    s = [b ^ k for b, k in zip(block, round_keys[0])]
    for r in range(1, 15):
        s = [_SBOX[b] for b in s]
        s = [s[(c * 4 + row + row * 4) % 16] for c in range(4) for row in range(4)]
        if r != 14:
            mixed = []
            for c in range(4):
                a = s[c * 4:c * 4 + 4]
                t = a[0] ^ a[1] ^ a[2] ^ a[3]
                mixed += [a[i] ^ t ^ _xtime(a[i] ^ a[(i + 1) % 4]) for i in range(4)]
            s = mixed
        s = [b ^ k for b, k in zip(s, round_keys[r])]
    return bytes(s)


def _gf_mult(x, y):
    r = 0
    for i in range(127, -1, -1):
        if (y >> i) & 1:
            r ^= x
        x = (x >> 1) ^ (0xE1 << 120) if x & 1 else x >> 1
    return r


def _ghash(h, aad, ciphertext):
    def blocks(data):
        padded = data + b"\x00" * (-len(data) % 16)
        return [int.from_bytes(padded[i:i + 16], "big") for i in range(0, len(padded), 16)]

    y = 0
    lengths = ((len(aad) * 8) << 64) | (len(ciphertext) * 8)
    for block in blocks(aad) + blocks(ciphertext) + [lengths]:
        y = _gf_mult(y ^ block, h)
    return y.to_bytes(16, "big")


def _gcm_ctr(round_keys, iv, data):
    out = bytearray()
    counter = 2
    for i in range(0, len(data), 16):
        stream = _encrypt_block(round_keys, iv + counter.to_bytes(4, "big"))
        out += bytes(a ^ b for a, b in zip(data[i:i + 16], stream))
        counter += 1
    return bytes(out)


def aes_gcm_encrypt(key, iv, plaintext, aad):
    """(ciphertext, tag) of AES-256-GCM with a 12-byte IV and a 16-byte tag."""
    round_keys = _expand_key(key)
    h = int.from_bytes(_encrypt_block(round_keys, b"\x00" * 16), "big")
    ciphertext = _gcm_ctr(round_keys, iv, plaintext)
    s = _ghash(h, aad, ciphertext)
    j0 = _encrypt_block(round_keys, iv + b"\x00\x00\x00\x01")
    return ciphertext, bytes(a ^ b for a, b in zip(s, j0))


# ————— the wire's keys, signatures and seals —————


def derive(key, *lines):
    """HMAC-SHA256 of `key` over the lines, one per line."""
    return hmac.new(key, "\n".join(str(line) for line in lines).encode(), hashlib.sha256).digest()


def control_key(key):
    return derive(key, f"{LABEL}/control")


def owner_key(key, athanor, server, generation, epoch):
    return derive(key, f"{LABEL}/owner", athanor, server, generation, epoch)


def canonical(kind, values, body):
    return "\n".join([f"{LABEL}/{kind}", *[str(v) for v in values], hashlib.sha256(body).hexdigest()])


def mac(signing_key, text):
    return b64url(hmac.new(signing_key, text.encode(), hashlib.sha256).digest())


# The fields a signature covers, in its order: a control message's, and an invoke's, which every session message and
# close is signed as.
CONTROL_FIELDS = ["home", "generation", "seq", "cyfr_boot", "boot", "ts"]
SESSION_FIELDS = ["home", "athanor", "server", "generation", "epoch", "boot", "ts", "nonce"]


def control_header(signing_key, fields, body):
    """The `x-cyfr-auth` value of a control message: the home, generation, seq, both lifetimes and ts."""
    signature = mac(signing_key, canonical("control", [fields[n] for n in CONTROL_FIELDS], body))
    return (f"v1 kind=control home={fields['home']} gen={fields['generation']} seq={fields['seq']} "
            f"cyfr_boot={fields['cyfr_boot']} boot={fields['boot']} ts={fields['ts']} "
            f"body={hashlib.sha256(body).hexdigest()} mac={signature}")


def invoke_header(signing_key, fields, body):
    """The `x-cyfr-auth` value of an invoke: the home, the owner's fields, the lifetime, ts and a nonce."""
    signature = mac(signing_key, canonical("invoke", [fields[n] for n in SESSION_FIELDS], body))
    return (f"v1 kind=invoke home={fields['home']} athanor={fields['athanor']} server={fields['server']} "
            f"gen={fields['generation']} epoch={fields['epoch']} boot={fields['boot']} ts={fields['ts']} "
            f"nonce={fields['nonce']} body={hashlib.sha256(body).hexdigest()} mac={signature}")


def program_wire(program):
    """A program as a sync defines it, from {name, command, env} and the optional home, its disk bound, hosts, packs and
    whether its sessions share with the person's others.

    An optional member with no value is absent, never null: the wire refuses a present null.
    """
    wire = {
        "name": program["name"],
        "command": program["command"],
        "env_names": sorted((program.get("env") or {}).keys()),
        "home": program.get("home", "scratch"),
    }
    for name in ["home_max_bytes", "hosts"]:
        if program.get(name) is not None:
            wire[name] = program[name]
    for name in ["packs", "shared"]:
        if program.get(name):
            wire[name] = True
    return wire


def check_vectors():
    """The keys, control and session signatures, bodies and seal here reproduce the vector file's."""
    key = bytes.fromhex(WIRE["key_hex"])
    owner = WIRE["owner"]
    wrong = {}

    def compare(name, ours, theirs):
        if ours != theirs:
            wrong[name] = {"ours": ours, "vector": theirs}

    compare("control_key", control_key(key).hex(), WIRE["control_key_hex"])
    compare("owner_key", owner_key(key, owner["athanor"], owner["server"], owner["generation"],
                                   owner["epoch"]).hex(), WIRE["owner_key_hex"])

    compare("version", VERSION, 15)
    compare("routes", sorted(ROUTES), ["close", "control", "health", "session"])
    for kind in ["hello", "reconcile", "sync", "renew", "release", "status", "retire_home", "disks", "remove_disk"]:
        vector = WIRE[kind]
        body = vector["body"].encode()
        fields = vector["fields"]
        compare(f"{kind}.body", wire_json(json.loads(vector["body"])).decode(), vector["body"])
        compare(f"{kind}.answer", wire_json(json.loads(vector["answer"])).decode(), vector["answer"])
        compare(f"{kind}.canonical", canonical("control", [fields[n] for n in CONTROL_FIELDS], body), vector["canonical"])
        compare(f"{kind}.header", control_header(control_key(key), fields, body), vector["header"])

    for kind in ["open", "send", "recv", "close", "open_terminal", "input", "output", "resize", "open_packs",
                 "packs_hold", "packs_put"]:
        vector = WIRE[kind]
        body = vector["body"].encode()
        fields = vector["fields"]
        signing = owner_key(key, fields["athanor"], fields["server"], fields["generation"], fields["epoch"])
        message = json.loads(vector["body"])
        compare(f"{kind}.body", wire_json(message).decode(), vector["body"])
        for answer in ["answer", "answer_ended", "answer_held", "answer_memory", "answer_vm"]:
            if answer in vector:
                compare(f"{kind}.{answer}", wire_json(json.loads(vector[answer])).decode(), vector[answer])
        compare(f"{kind}.owner", [message["owner"], message["e"]],
                [{"athanor": fields["athanor"], "server": fields["server"]}, fields["epoch"]])
        compare(f"{kind}.canonical", canonical("invoke", [fields[n] for n in SESSION_FIELDS], body), vector["canonical"])
        compare(f"{kind}.header", invoke_header(signing, fields, body), vector["header"])

    minted = WIRE["lifetime"]
    compare("lifetime", new_lifetime(minted["boot"], minted["random_hex"]), minted["text"])
    compare("close.members", sorted(json.loads(WIRE["close"]["body"])),
            ["e", "key", "lifetime", "mode", "owner", "program", "version"])
    terminal = json.loads(WIRE["open_terminal"]["body"])
    compare("open_terminal.size", [terminal["mode"], 1 <= terminal["rows"] <= BOUNDS["max_pty_size"],
                                   1 <= terminal["cols"] <= BOUNDS["max_pty_size"]], ["terminal", True, True])
    compare("open.size", [name for name in ["rows", "cols"] if name in json.loads(WIRE["open"]["body"])], [])
    put = json.loads(WIRE["packs_put"]["body"])
    compare("packs_put.part", [unb64(put["part"]), put["seq"], put["last"]], [b"hello", 0, True])
    compare("packs_put.members", sorted(put), ["digest", "e", "key", "last", "lifetime", "mode", "owner", "part",
                                               "program", "seq", "type", "version"])
    compare("open_packs.packs", json.loads(WIRE["open_packs"]["body"])["packs"],
            json.loads(WIRE["packs_hold"]["body"])["digest"])
    resized = json.loads(WIRE["resize"]["body"])
    compare("resize.size", [1 <= resized["rows"] <= BOUNDS["max_pty_size"],
                            1 <= resized["cols"] <= BOUNDS["max_pty_size"]], [True, True])

    def decoded(text):
        try:
            return unb64(text)
        except ValueError:
            return None

    typed = decoded(json.loads(WIRE["input"]["body"])["bytes"])
    compare("input.bytes", typed is not None and b64(typed), json.loads(WIRE["input"]["body"])["bytes"])
    compare("input.length", typed is not None and 1 <= len(typed) <= BOUNDS["max_chunk_bytes"], True)
    for chunk in json.loads(WIRE["output"]["answer"])["chunks"]:
        written = decoded(chunk["bytes"])
        compare(f"output.chunk.{chunk['seq']}", written is not None and b64(written), chunk["bytes"])

    sync_program = json.loads(WIRE["sync"]["body"])["programs"][0]
    compare("sync.program", program_wire({"name": sync_program["name"], "command": sync_program["command"],
                                          "env": {name: "" for name in sync_program["env_names"]},
                                          "hosts": sync_program.get("hosts")}), sync_program)
    compare("sync.program.hosts", sync_program.get("hosts"), ["api.example.com", "registry.npmjs.org"])

    to, vector = WIRE["recipient"], WIRE["seal"]
    with open(os.path.join(ROOT, "contracts", "vectors", "locus_homes.json"), encoding="utf-8") as homes:
        public = json.load(homes)["public"][0]["text"]
    statement = recipient.session_statement(to["public_key"], to["service"], to["boot"])
    context = recipient.session_context(WIRE["sync"]["fields"]["home"], owner, vector["service"], vector["boot"])
    compare("seal", recipient.check(aes_gcm_encrypt, public, statement, to, recipient.SESSION, context, vector), [])
    told = WIRE["vm"]
    for said in told["said"]:
        vm = {name: said[name] for name in ["disk_incarnation", "checkpoint_seq", "vm_id"]}
        stated = recipient.vm_statement(told["home"], told["athanor"], vm, told["service"], told["boot"], told["generation"],
                                        said["nonce"])
        compare(f"vm.{said['why']}", [stated, recipient.is_signed(public, stated, said["signature"])],
                [said["statement"], True])
    compare("sync.sealed", json.loads(WIRE["sync"]["body"])["sealed"], {name: vector[name] for name in ["ciphertext", "enc"]})

    for code, status in STATUSES.items():
        refusal = next((r for r in WIRE["refusals"] if r["code"] == code), None)
        compare(f"refusal.{code}", (refusal or {}).get("status"), status)

    if wrong:
        sys.exit("FAIL: harness.py does not speak the backends wire as contracts/vectors/locus_backends.json says\n"
                 + json.dumps(wrong, indent=2))


check_vectors()


# ————— HTTP —————


def post(url, headers, body, timeout=60):
    """POSTs `body`, whatever the answer's status: (status, JSON or text or None, the boot it names)."""
    request = urllib.request.Request(url, data=body, method="POST", headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=timeout, context=imagesuite.ANYBODY) as response:
            return response.status, _decode(response.read()), response.headers.get(BOOT_HEADER)
    except urllib.error.HTTPError as error:
        return error.code, _decode(error.read()), error.headers.get(BOOT_HEADER)


def _decode(data):
    if not data:
        return None
    try:
        return json.loads(data)
    except ValueError:
        return data.decode(errors="replace")


class Request:
    """One signed session message, kept so it can be sent again byte for byte."""

    def __init__(self, url, headers, body):
        self.url, self.headers, self.body = url, headers, body


class Controller:
    """The control plane's side of the wire as one home, signing as CYFR and the owners that speak over its sessions do.

    A home of one's id and another's secret is one that says to be another."""

    def __init__(self, base, home, generation=1, cyfr_boot=None):
        self.base = base
        self.as_home = home
        self.key = home.key("backends")
        self.generation = generation
        self.cyfr_boot = cyfr_boot or f"boot_{secrets.token_hex(8)}"
        self.seq = 0
        # The service's start, and the key that reads by, as it greeted this.
        self.boot = self.recipient = None
        self._clients = {}
        # What a close names of each session opened here.
        self._opened = {}

    def control(self, message, generation=None, seq=None, boot=None, ts=None, key=None, version=VERSION,
                timeout=60):
        """Posts a control message at the protocol version: (status, answer, boot)."""
        body = wire_json({**message, "version": version})
        if seq is None:
            self.seq += 1
            seq = self.seq
        fields = {
            "home": self.as_home.id,
            "generation": generation or self.generation,
            "seq": seq,
            "cyfr_boot": self.cyfr_boot,
            "boot": boot or ("-" if message["type"] == "hello" else self.boot),
            "ts": ts or now_ms(),
        }
        header = control_header(key or control_key(self.key), fields, body)
        return post(self.base + ROUTES["control"], {"content-type": "application/json", AUTH_HEADER: header}, body,
                    timeout=timeout)

    def hello(self, **options):
        answer = self.control({"type": "hello", "g": options.get("generation") or self.generation,
                               "cyfr_boot": self.cyfr_boot}, **options)
        if answer[0] == 200:
            self.boot, self.recipient = answer[1]["boot"], answer[1]["recipient"]
        return answer

    def reconcile(self, **options):
        return self.control({"type": "reconcile"}, **options)

    def sealed(self, owner, programs, generation=None, boot=None):
        """The environment of `programs`, as this home's teller seals it for `owner` to the service that greeted it."""
        env = {p["name"]: p.get("env") or {} for p in programs}
        version = {"athanor": owner["athanor"], "server": owner["server"], "generation": generation or self.generation,
                   "epoch": owner["e"]}
        to = self.recipient
        context = recipient.session_context(self.as_home.id, version, to["service"], boot or self.boot)
        return recipient.seal(aes_gcm_encrypt, to["public_key"], recipient.SESSION, context, wire_json(env))

    def sync(self, owner, programs, lease_ms=30_000, idle_ms=900_000, sealed=None, **options):
        """Syncs `owner` ({athanor, server, e}); `programs` are [{name, command, env, ...}], whose env is sealed here where
        `sealed` is not given, and sent as it is where none of them has a variable."""
        if sealed or any(p.get("env") for p in programs):
            named = {name: options.get(name) for name in ["generation", "boot"]}
            given = {"sealed": sealed or self.sealed(owner, programs, **named)}
        else:
            given = {"environment": {p["name"]: {} for p in programs}}
        return self.control({
            "type": "sync",
            "owner": {"athanor": owner["athanor"], "server": owner["server"]},
            "e": owner["e"],
            "lease_ms": lease_ms,
            "idle_ms": idle_ms,
            "programs": [program_wire(p) for p in programs],
            **given,
        }, **options)

    def renew(self, owners, lease_ms=30_000, **options):
        return self.control({"type": "renew", "lease_ms": lease_ms, "owners": owners}, **options)

    def release(self, owners, **options):
        return self.control({"type": "release", "owners": owners}, **options)

    def status(self, owners, **options):
        return self.control({"type": "status", "nonce": secrets.token_hex(16),
                             "owners": [{"athanor": o["athanor"], "server": o["server"]} for o in owners]}, **options)

    def retire_home(self, athanor, home_id, **options):
        """Takes the kept home `home_id` off `athanor`'s disk: (status, answer, boot)."""
        return self.control({"type": "retire_home", "athanor": athanor, "home_id": home_id}, **options)

    def disks(self, **options):
        """Asks for every disk there is of this home's people: (status, answer, boot)."""
        return self.control({"type": "disks"}, **options)

    def remove_disk(self, athanor, **options):
        """Removes `athanor`'s person's disk whole, as an administrator's act asks: (status, answer, boot).

        Waits past the service's own bound, as CYFR does, so the service's answer is what it reads."""
        return self.control({"type": "remove_disk", "athanor": athanor},
                            timeout=BOUNDS["remove_disk_wait_ms"] / 1000 + 10, **options)

    def running(self, owner, lease_ms=30_000):
        """Renews `owner`, which the service runs from its sync on, and answers its renewed entry."""
        ref = {"athanor": owner["athanor"], "server": owner["server"], "e": owner["e"]}
        status, answer, _boot = self.renew([ref], lease_ms)
        renewed = (answer or {}).get("renewed") if isinstance(answer, dict) else None
        if status != 200 or not renewed or renewed[0]["state"] != "running":
            sys.exit(f"FAIL: the service does not run {ref}: {status} {answer}")
        return renewed[0]

    def report(self, owner):
        """The service's status report of `owner`, or None when it runs none."""
        status, answer, _boot = self.status([owner])
        expect(status == 200, "a status is answered", answer)
        return (answer["owners"] or [None])[0]

    def program(self, owner, name=None):
        """One program's report of `owner`: the first, or the one named `name`."""
        report = self.report(owner)
        if report is None:
            sys.exit(f"FAIL: the service runs no {owner}")
        programs = [p for p in report["programs"] if name is None or p["name"] == name]
        if not programs:
            sys.exit(f"FAIL: {owner} runs no program {name}: {report}")
        return programs[0]

    # ————— sessions —————

    def sign_session(self, owner, message, generation=None, boot=None, ts=None, nonce=None, key=None,
                     version=VERSION, header_owner=None, route="session"):
        """Signs one session message for `owner` as an owner's process does, without sending it.

        `header_owner` signs the header for another owner version than the
        body names, so a body that names another owner than its signature
        can be sent. A close is signed alike and posted on its own `route`.
        An open that names no lifetime, or no nonce, is given one of its own.
        """
        if message.get("type") == "open" and "lifetime" not in message:
            message = {**message, "lifetime": new_lifetime(boot or self.boot)}
        if message.get("type") == "open" and "nonce" not in message:
            message = {**message, "nonce": secrets.token_hex(16)}
        body = wire_json({**message, "owner": {"athanor": owner["athanor"], "server": owner["server"]},
                          "e": owner["e"], "version": version})
        signer = header_owner or owner
        fields = {
            "home": self.as_home.id,
            "athanor": signer["athanor"],
            "server": signer["server"],
            "generation": generation or self.generation,
            "epoch": signer["e"],
            "boot": boot or self.boot,
            "ts": ts or now_ms(),
            "nonce": nonce or f"n_{secrets.token_hex(12)}",
        }
        signing = key or owner_key(self.key, fields["athanor"], fields["server"], fields["generation"], fields["epoch"])
        headers = {"content-type": "application/json", AUTH_HEADER: invoke_header(signing, fields, body)}
        return Request(self.base + ROUTES[route], headers, body)

    def session(self, owner, message, timeout=60, **options):
        """Signs and posts one session message: (status, answer, boot, request)."""
        request = self.sign_session(owner, message, **options)
        status, answer, boot = post(request.url, request.headers, request.body, timeout)
        if message.get("type") == "open" and status == 200:
            opened = json.loads(request.body)
            self._opened[answer["session"]] = {
                name: opened[name] for name in ["program", "home_id", "key", "mode", "lifetime"] if name in opened}
        return status, answer, boot, request

    def resend(self, request, base=None):
        url = base + ROUTES["session"] if base else request.url
        return (*post(url, request.headers, request.body), request)

    def lifetime(self, session):
        """The lifetime that opened `session`, to ask again for."""
        return self._opened[session]["lifetime"]

    def open(self, owner, program, key="k", mode="run", argv=None, home_id=None, rows=None, cols=None, lifetime=None,
             packs=None, apart=None, nonce=None, **options):
        """Opens the session of a lifetime of `key` and `mode`, a new one unless given: (status, answer).

        A `terminal` open names its terminal's `rows` and `cols`; a run open names neither.
        """
        message = {"type": "open", "program": program, "key": key, "mode": mode, "argv": list(argv or [])}
        for name, value in [("home_id", home_id), ("rows", rows), ("cols", cols), ("lifetime", lifetime),
                            ("packs", packs), ("apart", apart), ("nonce", nonce)]:
            if value is not None:
                message[name] = value
        status, answer, _boot, _request = self.session(owner, message, **options)
        return status, answer

    def packs_hold(self, owner, program, lifetime, digest, key="k", mode="run", home_id=None, **options):
        """Asks the keeper to hold the owner's person's pack generation of `digest` for `lifetime`: (status, answer)."""
        message = {"type": "packs_hold", "program": program, "key": key, "mode": mode, "lifetime": lifetime,
                   "digest": digest}
        if home_id is not None:
            message["home_id"] = home_id
        status, answer, _boot, _request = self.session(owner, message, **options)
        return status, answer

    def packs_put(self, owner, program, lifetime, digest, stream, key="k", mode="run", home_id=None, **options):
        """Puts the generation's `stream` in parts of the wire's bound, each awaited: every (status, answer)."""
        size = BOUNDS["max_pack_part_bytes"]
        parts = [stream[i:i + size] for i in range(0, len(stream), size)] or [b""]
        answers = []
        for seq, part in enumerate(parts):
            message = {"type": "packs_put", "program": program, "key": key, "mode": mode, "lifetime": lifetime,
                       "digest": digest, "seq": seq, "last": seq == len(parts) - 1, "part": b64(part)}
            if home_id is not None:
                message["home_id"] = home_id
            status, answer, _boot, _request = self.session(owner, message, **options)
            answers.append((status, answer))
            if status != 200:
                break
        return answers

    def send(self, owner, session, lines, rests=False, **options):
        """Writes `lines` to the session; `rests` says that its program waits for its next work after them."""
        message = {"type": "send", "session": session, "lines": list(lines)}
        if rests:
            message["rests"] = True
        status, answer, _boot, _request = self.session(owner, message, **options)
        return status, answer

    def recv(self, owner, session, after=0, max_wait_ms=5_000, **options):
        status, answer, _boot, _request = self.session(
            owner, {"type": "recv", "session": session, "after": after, "max_wait_ms": max_wait_ms},
            timeout=max_wait_ms / 1000 + 30, **options)
        return status, answer

    def input(self, owner, session, data, **options):
        """Writes the bytes `data` to a terminal session: (status, answer)."""
        status, answer, _boot, _request = self.session(owner, {"type": "input", "session": session,
                                                               "bytes": b64(data)}, **options)
        return status, answer

    def output(self, owner, session, after=0, max_wait_ms=5_000, **options):
        """Reads a terminal session's chunks past `after`, their bytes still in base64: (status, answer)."""
        status, answer, _boot, _request = self.session(
            owner, {"type": "output", "session": session, "after": after, "max_wait_ms": max_wait_ms},
            timeout=max_wait_ms / 1000 + 30, **options)
        return status, answer

    def resize(self, owner, session, rows, cols, **options):
        status, answer, _boot, _request = self.session(owner, {"type": "resize", "session": session,
                                                               "rows": rows, "cols": cols}, **options)
        return status, answer

    def close(self, owner, session, **options):
        """Closes the lifetime that opened `session`, by its owner version, waiting for its place: (status, answer)."""
        status, answer, _boot, _request = self.session(
            owner, self._opened[session], route="close", timeout=BOUNDS["close_wait_ms"] / 1000 + 30, **options)
        return status, answer

    def lines_until(self, owner, session, found, after=0, timeout_s=20):
        """Reads the session's lines from `after` until `found(lines)` is truthy or the session ends.

        Answers (every line read, the last sequence number read, whether the
        process still runs); the suite fails when neither happens in time.
        """
        lines = []
        deadline = time.monotonic() + timeout_s
        while True:
            status, answer = self.recv(owner, session, after, 2_000)
            if status != 200:
                sys.exit(f"FAIL: a recv of {session} is refused: {status} {answer}")
            for line in answer["lines"]:
                lines.append(line["text"])
                after = line["seq"]
            if found(lines) or not answer["running"]:
                return lines, after, answer["running"]
            if time.monotonic() > deadline:
                sys.exit(f"FAIL: timed out reading {session}: {lines[-20:]}")

    def output_until(self, owner, session, found, after=0, timeout_s=20):
        """Reads a terminal session's bytes from `after` until `found(bytes)` is truthy or the session ends.

        Answers (every byte read, decoded, the last sequence number read,
        whether the process still runs); the suite fails when neither happens
        in time.
        """
        read = b""
        deadline = time.monotonic() + timeout_s
        while True:
            status, answer = self.output(owner, session, after, 2_000)
            if status != 200:
                sys.exit(f"FAIL: an output of {session} is refused: {status} {answer}")
            for chunk in answer["chunks"]:
                read += unb64(chunk["bytes"])
                after = chunk["seq"]
            if found(read) or not answer["running"]:
                return read, after, answer["running"]
            if time.monotonic() > deadline:
                sys.exit(f"FAIL: timed out reading {session}: {read[-2000:]!r}")

    # ————— MCP over a session —————

    def mcp(self, owner, program, key="mcp", home_id=None):
        """The MCP client of `owner`'s program `program` over the session of `key`, one per program and key."""
        name = (owner["athanor"], owner["server"], owner["e"], program, key, home_id)
        if name not in self._clients:
            self._clients[name] = McpClient(self, owner, program, key, home_id)
        return self._clients[name]

    def call(self, owner, name, arguments=None):
        """A tool of `<program>__<tool>` called over the program's session: (status, the JSON-RPC answer).

        A refused session message is its status and body; a session that ends
        before it answers is status 200 and an error that says so (`ended`).
        """
        program, tool = name.split("__", 1)
        return self.mcp(owner, program).call(tool, arguments or {})

    def tool(self, owner, name, arguments=None):
        """A tool's first text content parsed as JSON; the suite fails on a refusal or a tool error."""
        status, answer = self.call(owner, name, arguments)
        result = (answer or {}).get("result") if isinstance(answer, dict) else None
        if status != 200 or not result or result.get("isError"):
            sys.exit(f"FAIL: {name}: {status} {answer}")
        return json.loads(result["content"][0]["text"])


class McpClient:
    """MCP's JSON-RPC as lines over one session, as CYFR's MCP client speaks to a stdio program.

    The session is opened at the first request, and opened again, with the
    program initialized afresh, when a `send` finds it ended. A request whose
    session ends before the program answers it fails, `ended`, and is not
    sent again. `initializations` counts the handshakes, so a suite can tell
    a wake from an attach.
    """

    def __init__(self, controller, owner, program, key, home_id=None):
        self.c, self.owner, self.program, self.key, self.home_id = controller, owner, program, key, home_id
        self.session = None
        self.after = 0
        self.next_id = 0
        self.initializations = 0
        self.resumed = None
        # What the next open names beside its key: a lifetime held before it, its pack generation.
        self.opening = {}

    def _open(self):
        status, answer = self.c.open(self.owner, self.program, key=self.key, home_id=self.home_id, **self.opening)
        if status != 200:
            return status, answer
        self.session, self.after, self.resumed = answer["session"], 0, answer["resumed"]
        if not answer["resumed"]:
            status, answer = self._request("initialize", {
                "protocolVersion": MCP_VERSION, "capabilities": {},
                "clientInfo": {"name": "locus-backends-image", "version": "0"}})
            if status != 200 or "result" not in answer:
                self.session = None
                return status, answer
            status, answer = self.c.send(self.owner, self.session, [json.dumps(
                {"jsonrpc": "2.0", "method": "notifications/initialized"}, separators=(",", ":"))])
            if status != 200:
                return status, answer
            self.initializations += 1
        return 200, None

    def _request(self, method, params):
        self.next_id += 1
        id = self.next_id
        line = json.dumps({"jsonrpc": "2.0", "id": id, "method": method, "params": params}, separators=(",", ":"))
        status, answer = self.c.send(self.owner, self.session, [line])
        if status != 200:
            return status, answer
        if answer["status"] == "ended":
            return 200, {"jsonrpc": "2.0", "id": id, "ended": "before_send",
                         "error": {"code": -32000, "message": "the session had ended"}}
        while True:
            status, answer = self.c.recv(self.owner, self.session, self.after, 25_000)
            if status != 200:
                return status, answer
            for entry in answer["lines"]:
                self.after = entry["seq"]
                try:
                    message = json.loads(entry["text"])
                except ValueError:
                    continue
                if isinstance(message, dict) and message.get("id") == id and ("result" in message or "error" in message):
                    return 200, message
            if not answer["running"]:
                self.session = None
                ended = {"jsonrpc": "2.0", "id": id, "ended": "before_answer",
                         "error": {"code": -32000, "message": "the session ended before the program answered"}}
                if "ended_by" in answer:
                    ended["ended_by"] = answer["ended_by"]
                return 200, ended

    def request(self, method, params):
        """One request answered: (status, the JSON-RPC answer)."""
        for _ in range(2):
            if self.session is None:
                status, answer = self._open()
                if status != 200:
                    return status, answer
            status, answer = self._request(method, params)
            if status == 200 and answer.get("ended") == "before_send":
                self.session = None
                continue
            return status, answer
        return status, answer

    def list_tools(self):
        status, answer = self.request("tools/list", {})
        if status != 200 or "result" not in answer:
            sys.exit(f"FAIL: tools/list of {self.program}: {status} {answer}")
        return answer["result"]["tools"]

    def call(self, tool, arguments):
        return self.request("tools/call", {"name": tool, "arguments": arguments})


# ————— the service under compose —————


def guard_counters(saved):
    """The packet count of each rule of `iptables-save -c` output, by the rule's text (its chain and matches), both families as given."""
    counters = {}
    for line in saved.splitlines():
        if line.startswith("[") and "] -A " in line:
            count, rule = line.split("] ", 1)
            counters[rule] = counters.get(rule, 0) + int(count[1:].split(":")[0])
    return counters


def backend_environ(stack, pid, uid):
    """The environment of process `pid`, of uid `uid`, as `NAME=value` lines, read by the observer (`Stack.observe`).

    A program runs in a space of its own, a user namespace its keeper made.
    Its /proc environ is readable only from inside that space by its own
    uid, or with CAP_SYS_PTRACE: the same uid outside the space may not
    read it, and neither may the container's root, which holds no such
    capability.
    """
    return read_output(stack.observe(f"tr '\\0' '\\n' < /proc/{pid}/environ"),
                       f"the environment of pid {pid}, uid {uid}")


def image_user_name(stack, uid):
    """The name the image gives `uid`, read from its passwd entry."""
    return read_output(stack.exec(f'user="$(getent passwd {uid})" && echo "${{user%%:*}}"'), f"the image's name for uid {uid}").strip()


# A probe of one connection per target, run by node under a backend's uid:
# for each `host:port` after the argument `targets` (an IPv6 host in
# brackets, a zone allowed), the code the kernel answers the connect with,
# or `connected`. One attempt per target, at the first address a name
# resolves to (no happy eyeballs). The guard answers a refusal at once with
# an administratively-prohibited ICMP, EHOSTUNREACH over IPv4 and EACCES
# over IPv6; a closed port answers ECONNREFUSED, an unrouted address
# ENETUNREACH, and a black hole times out, so each outcome tells the rule's
# answer from every other. A link-local IPv6 destination is the exception:
# the kernel delivers no ICMPv6 error for it, so the refused connect times
# out, and the guard's rule is shown by its counter.
CONNECT_PROBE = r"""
const net = require("net");
(async () => {
  const lines = [];
  for (const target of process.argv.slice(process.argv.indexOf("targets") + 1)) {
    const at = target.lastIndexOf(":");
    const host = target.slice(0, at).replace(/^\[|\]$/g, "");
    const port = Number(target.slice(at + 1));
    const code = await new Promise((resolve) => {
      const socket = net.connect({ host, port, timeout: 4000, autoSelectFamily: false });
      socket.on("connect", () => { socket.destroy(); resolve("connected"); });
      socket.on("error", (error) => resolve(error.code || String(error)));
      socket.on("timeout", () => { socket.destroy(); resolve("ETIMEDOUT"); });
    });
    lines.push(`${target}=${code}`);
  }
  console.log(lines.join("\n"));
})();
"""
REFUSED = ("EHOSTUNREACH", "EACCES")

# One TLS connection to each target, NAME@HOST:PORT, which asks for NAME at
# HOST's first IPv4 address: `served` once the server has shown a certificate
# of NAME's own that Node's authorities sign, or the error that ended it. A
# NAME of `-` is no TLS: an HTTP request in the clear, `answered` or ended.
TLS_PROBE = r"""
const net = require("net"), tls = require("tls"), dns = require("dns");
(async () => {
  for (const target of process.argv.slice(process.argv.indexOf("targets") + 1)) {
    const [name, at] = target.split("@");
    const cut = at.lastIndexOf(":");
    const code = await new Promise((resolve) => {
      dns.lookup(at.slice(0, cut), { family: 4 }, (unnamed, host) => {
        if (unnamed) return resolve(unnamed.code);
        const to = { host, port: Number(at.slice(cut + 1)), timeout: 8000 };
        const clear = name === "-";
        const socket = clear ? net.connect(to, () => socket.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n"))
          : tls.connect({ ...to, servername: name }, () => { socket.destroy(); resolve("served"); });
        if (clear) socket.on("data", () => { socket.destroy(); resolve("answered"); });
        socket.on("error", (error) => resolve(error.code || String(error)));
        socket.on("timeout", () => { socket.destroy(); resolve("ETIMEDOUT"); });
        socket.on("close", () => resolve("closed"));
      });
    });
    console.log(`${target}=${code}`);
  }
})();
"""
# What the guard ends a connection to a host's address with that asks for
# another name, and one that is no TLS.
UNNAMED, NO_TLS = "ERR_SSL_TLSV1_UNRECOGNIZED_NAME", "ECONNRESET"


def build_canary():
    """Builds tests/fixtures/residue-canary.go for Linux on this host's architecture."""
    # The read-only fixture mount must be traversable by pooled backend uids.
    out = imagesuite.temporary_directory("cyfr-canary-", 0o755)
    run(
        "docker", "run", "--rm", "--name", f"{PROJECT_PREFIX}cyfr-canary-build-{os.getpid()}",
        "-v", f"{os.path.join(ROOT, 'tests', 'fixtures')}:/src:ro", "-v", f"{out}:/out",
        "-e", "CGO_ENABLED=0", "-e", "GOCACHE=/tmp/go-cache", "-e", "GOFLAGS=-buildvcs=false",
        "-w", "/src", imagesuite.image_pin("Dockerfile.locus", "golang"), "go", "build", "-o", "/out/canary", "residue-canary.go",
    )
    return out


def require_docker():
    """Docker Engine 28 or later on cgroup v2, which writable-cgroups=true needs; the suite fails without."""
    version = run("docker", "version", "--format", "{{.Server.Version}}", check=False)
    cgroup = run("docker", "info", "--format", "{{.CgroupVersion}}", check=False)
    if version.returncode != 0:
        sys.exit(f"FAIL: no Docker Engine answers: {version.stderr}")
    major = int((version.stdout.strip().split(".") or ["0"])[0] or 0)
    if major < 28 or cgroup.stdout.strip() != "2":
        sys.exit(f"FAIL: Docker Engine {version.stdout.strip()} on cgroup v{cgroup.stdout.strip()}: "
                 "writable-cgroups=true, which bounds every backend, needs Docker Engine 28 or later on cgroup v2")


# A shell function for a scan of /proc: whether the process at the path ($1, /proc/<pid>) is still there and no zombie.
# A scan drops an entry it could not read only when it is not: one gone between the listing and its read, or a
# zombie, whose namespaces and descriptors are already released. A live entry that does not read fails the scan.
LIVE = """live() { s=$(sed 's/.*) //;s/ .*//' "$1/stat" 2>/dev/null); [ "$s" != Z ] && [ -e "$1" ]; }"""


class Stack(imagesuite.Stack):
    def __init__(self, project, image, canary_dir=None, guard_tools_dir=None, names=False, devices=False, checkpoints=None,
                 homes=None):
        super().__init__(project)
        # The homes the service knows from its first `up` on, the first of them the one a suite is where it names no
        # other: their files are in `folder`, which a suite changes as it goes.
        self.served = homes or [imagesuite.Home()]
        self.home = self.served[0]
        # The Docker volume the service is given for the VMs it saves
        # (compose.checkpoints.yml), none for a service that saves none.
        self.checkpoints = checkpoints
        # With names, the guard's resolver asks the suites' name listener
        # (compose.names.yml), which starts beside it.
        self.names = names
        # With devices, the stack is given the two devices of a person's VM,
        # as `cyfr` writes them to .env where the machine has them
        # (CYFR_LOCUS_KVM, CYFR_LOCUS_TUN); without, docker-compose.yml gives
        # /dev/null at their paths. A suite may change it between two `up`s,
        # and the next `up` recreates the containers as it says.
        self.devices = devices
        self.image = image
        self.canary_dir = canary_dir or HERE
        # The directory first on the guard's PATH: empty, so the guard runs
        # the image's own tools, unless a test gives it one.
        self.guard_tools_dir = guard_tools_dir or imagesuite.temporary_directory("cyfr-guard-tools-", 0o755)
        self.base = None
        self.container = None
        self.guard = None
        self.pool = f"{POOL_FIRST}-{POOL_LAST}"
        # The pool settings that size the pool's work (`up`'s `work_bytes`), as compose interpolates them; none
        # keeps the shipped reserve and share.
        self.pool_settings = {}
        # The private hosts its operator named, as compose interpolates them.
        self.private_hosts = ""

    # The compose files a suite adds to those above.
    overlays = ()

    def env(self, **extra):
        return {
            **os.environ,
            "BACKENDS_IMAGE": self.image,
            "CYFR_LOCUS_APPARMOR": imagesuite.APPARMOR,
            "CYFR_PRIVATE_EGRESS_TARGETS": self.private_hosts,
            "PROBE_DIR": HERE,
            "CANARY_DIR": self.canary_dir,
            "GUARD_TOOLS_DIR": self.guard_tools_dir,
            "ENDPOINT_ADDRESS": ENDPOINT_ADDRESS,
            "HOME_ADDRESS": HOME_ADDRESS,
            "BACKENDS_POOL": self.pool,
            "KEPT_HOMES": f"{KEPT_ROOT}:{KEPT_FIRST}-{KEPT_LAST}",
            "CYFR_LOCUS_KVM": "/dev/kvm" if self.devices else "",
            "CYFR_LOCUS_TUN": "/dev/net/tun" if self.devices else "",
            **({"CHECKPOINT_VOLUME": self.checkpoints} if self.checkpoints else {}),
            **self.pool_settings,
            **extra,
        }

    def compose(self, *args, check=True, env=None):
        files = [self.base_compose, os.path.join(HERE, "compose.backends.yml")]
        if self.names:
            files.append(os.path.join(HERE, "compose.names.yml"))
        if self.checkpoints:
            files.append(os.path.join(HERE, "compose.checkpoints.yml"))
        files += self.overlays
        return run(
            "docker", "compose", "--project-name", self.project, "--project-directory", self.project_dir,
            *[arg for file in files for arg in ("-f", file)], *args,
            env=env or self.env(), check=check,
        )

    def up(self, pool=None, work_bytes=None, stand_in=False):
        """(Re)creates the service with this pool of uids, behind its guard, and waits for the wire's health answer.

        `work_bytes` makes the pool's work, which every session's bound is half
        of, exactly that on this machine (`imagesuite.work_settings`); none
        keeps the shipped reserve and share. `stand_in` starts the stand-in for
        CYFR beside it.
        """
        self.pool = pool or f"{POOL_FIRST}-{POOL_LAST}"
        self.pool_settings = imagesuite.work_settings(self.image, work_bytes) if work_bytes else {}
        self.known()
        up = self.compose("up", "--detach", "--no-build", "--force-recreate", SERVICE, *([STAND_IN] if stand_in else []),
                          *(["name-listener"] if self.names else []), check=False)
        expect(up.returncode == 0, "compose started the service",
               f"{up.stderr}\nThe guard's log:\n{self.guard_logs()}\nIts health:\n{self.guard_health()}")
        self.container = self.compose("ps", "--quiet", SERVICE).stdout.strip()
        self.guard = self.compose("ps", "--quiet", GUARD).stdout.strip()
        expect(self.container and self.guard, f"compose started the {SERVICE} container behind its guard")
        return self.published()

    def up_refused(self):
        """Starts the service as `up` does and answers compose's refusal: the result of an `up` that must not succeed."""
        self.pool = f"{POOL_FIRST}-{POOL_LAST}"
        self.pool_settings = {}
        return self.compose("up", "--detach", "--no-build", "--force-recreate", SERVICE, check=False)

    def answering(self, after="the start", timeout_s=60):
        """Waits, bounded, until the image's probe (apps/locus/health.sh) says every role answers at its port, each by
        the route the guard has made for it."""
        eventually(lambda: self.exec("locus-health").returncode == 0, f"every role to answer after {after}", timeout_s=timeout_s)

    def published(self):
        """Reads the published port (a restart may change it) and waits for the health answer.

        The service listens in the guard's namespace: the port is the guard's.
        """
        address = self.compose("port", GUARD, str(PORT)).stdout.strip().splitlines()[0]
        self.base = f"https://{address}"
        wait_healthy(self.base, self.logs)
        return self.base

    def guard_health(self):
        """What the guard's health probe said, each time Docker asked it."""
        guard = self.compose("ps", "--all", "--quiet", GUARD, check=False).stdout.strip()
        return run("docker", "inspect", "--format", "{{json .State}}", guard, check=False).stdout if guard else "it has no container"

    def guard_logs(self):
        return read_output(self.compose("logs", "--no-color", GUARD, check=False), "the backends guard's log")

    def names_heard(self):
        """The names the suites' name listener was asked, in order (`Stack(names=True)`)."""
        text = read_output(self.compose("logs", "--no-color", "--no-log-prefix", "name-listener", check=False),
                           "the name listener's log")
        return [line.split(" ", 1)[1].strip() for line in text.splitlines() if line.startswith("heard ")]

    def guard_exec(self, script):
        return run("docker", "exec", self.guard, "sh", "-c", script, check=False)

    def guard_counters(self):
        """The packets each of the guard's rules has matched, by the rule's text, both families."""
        saved = read_output(self.guard_exec("iptables-save -c -t filter && ip6tables-save -c -t filter"),
                            "the backends guard's rule counters")
        return guard_counters(saved)

    def inspect(self, container):
        return json.loads(run("docker", "inspect", container).stdout)[0]

    def beside(self, network, *command):
        """`command` run in a container of the image under test on `network`, outside the guard's namespace: a control."""
        return run("docker", "run", "--rm", "--name", f"{self.project}-beside-{os.getpid()}", "--network", f"{self.project}_{network}",
                   "--entrypoint", command[0], self.image, *command[1:], check=False, timeout=60)

    def alone(self, suffix, publish=False):
        """A second instance of the shipped service, started as the project's `suffix` (PROJECT-SUFFIX) behind a guard of its own on the island's network.

        `compose run` would put it in the guard's namespace, beside the
        running service's listener; `docker run` gives it, and its guard
        (PROJECT-SUFFIX-guard), the running containers' own configuration
        (capabilities, security options, sysctls, read-only root, ipc, init,
        tmpfs mounts, limit, mounts, environment and entrypoint), read from
        those containers, so the second instance is the shipped service and
        spells none of it. Its guard serves its keeper the control on a
        volume of their own: every program's session runs in a routed
        space, which no keeper starts without its guard. With `publish`,
        its port is published on the loopback, read with `docker port`.
        The folder it has with its homes is one of its own, with the running
        service's homes in it. `alone_down(suffix)` removes both and their
        volumes.
        """
        guard_name = f"{self.project}-{suffix}-guard"
        run("docker", "rm", "--force", "--volumes", guard_name, check=False)
        guard = self.inspect(self.guard)
        args = ["docker", "run", "--detach", "--name", guard_name, "--network", f"{self.project}_{NETWORK}"]
        if publish:
            args += ["--publish", f"127.0.0.1::{PORT}"]
        args += self.copied(guard, control=False)
        run(*args)
        eventually(lambda: self.inspect(guard_name)["State"].get("Health", {}).get("Status") == "healthy",
                   f"{guard_name} to turn healthy", timeout_s=60)
        info = self.inspect(self.container)
        args = ["docker", "run", "--detach", "--name", f"{self.project}-{suffix}", "--network", f"container:{guard_name}"]
        folder = imagesuite.LocusFolder(self.image, f"{self.project}-{suffix}")
        for home in self.served:
            folder.knows(home.id, home.secret.hex())
        args += self.copied(info, control=True, guard_name=guard_name, folder=folder)
        run(*args)

    def copied(self, info, control, guard_name=None, folder=None):
        """The `docker run` arguments that give a container `info`'s configuration, its control volume shared with
        `guard_name`'s where `control` is set, `folder`, where there is one, in place of the folder of homes, and a fresh
        volume of its own for every other volume mount."""
        host, config = info["HostConfig"], info["Config"]
        args = []
        if host.get("Init"):
            args.append("--init")
        for cap in host.get("CapDrop") or []:
            args += ["--cap-drop", cap]
        for cap in host.get("CapAdd") or []:
            args += ["--cap-add", cap]
        for option in host.get("SecurityOpt") or []:
            # Docker reports a seccomp profile inline, as its JSON; the run
            # takes it as the file the project holds it in.
            if option.startswith("seccomp="):
                named = imagesuite.seccomp_profile_named(option.removeprefix("seccomp="))
                option = f"seccomp={os.path.join(self.project_dir, named)}"
            args += ["--security-opt", option]
        # Docker reports `systempaths=unconfined` as empty lists of masked
        # and read-only paths, never among the security options.
        if host.get("MaskedPaths") == [] and host.get("ReadonlyPaths") == []:
            args += ["--security-opt", "systempaths=unconfined"]
        for name, value in (host.get("Sysctls") or {}).items():
            args += ["--sysctl", f"{name}={value}"]
        if host.get("ReadonlyRootfs"):
            args.append("--read-only")
        if host.get("IpcMode"):
            args += ["--ipc", host["IpcMode"]]
        for path, options in (host.get("Tmpfs") or {}).items():
            args += ["--tmpfs", f"{path}:{options}" if options else path]
        if host.get("Memory"):
            args += ["--memory", str(host["Memory"])]
        for bind in host.get("Binds") or []:
            args += ["--volume", bind]
        for mount in host.get("Mounts") or []:
            if mount.get("Type") != "volume":
                continue
            if mount["Target"] == "/run/cyfr-guard-control":
                # The guard's control: the second guard's own, which its
                # service mounts read-only, as compose mounts the first.
                source = f"{guard_name or info['Name'].lstrip('/')}-control"
                args += ["--mount", f"type=volume,source={source},target={mount['Target']}" + (",readonly" if control else "")]
            elif mount["Target"] == imagesuite.LocusFolder.PATH:
                args += folder.mounted() if folder else []
            else:
                # The kept homes' volume: a fresh one of this instance's
                # own, which Docker fills from the image, so the second
                # instance never shares the running service's homes.
                args += ["--mount", f"type=volume,target={mount['Target']}"]
        # The guard's health is compose's probe, which the image does not
        # carry; the second service needs none.
        test = (config.get("Healthcheck") or {}).get("Test") or []
        if not control and test[:1] in (["CMD"], ["CMD-SHELL"]):
            args += ["--health-cmd", " ".join(test[1:]), "--health-interval", "1s"]
        for entry in config.get("Env") or []:
            args += ["--env", entry]
        entrypoint = list(config.get("Entrypoint") or [])
        args += ["--entrypoint", entrypoint[0], self.image, *entrypoint[1:], *(config.get("Cmd") or [])]
        return args

    def alone_down(self, suffix):
        """Removes the second instance `suffix` and its guard, with their volumes."""
        for name in (f"{self.project}-{suffix}", f"{self.project}-{suffix}-guard"):
            run("docker", "rm", "--force", "--volumes", name, check=False)
        run("docker", "volume", "rm", "--force", f"{self.project}-{suffix}-guard-control",
            f"{self.project}-{suffix}_locus-folder", check=False)

    def controller(self, home=None, **options):
        """The control plane of `home`, the stack's first by default."""
        return Controller(self.base, home or self.home, **options)

    # ————— where the container has what is kept —————
    #
    # Each home has a kept root of its own there, which none of its programs sees: a program has its disk at
    # `disk_of`, whatever its home.

    def kept_root(self, home=None):
        """The folder under the kept homes' root that is `home`'s, the stack's first by default: its people's disks, and
        the keeper's records of them (`.disks`) and its copies of their packs (`.packs`)."""
        return f"{KEPT_ROOT}/{(home or self.home).id}"

    def disk_of(self, owner, home=None):
        """Where the container has the disk of `owner`'s person."""
        return f"{self.kept_root(home)}/{person_of(owner)}"

    def home_of(self, owner, row, home=None):
        """Where the container has the kept home of the program row `row` on its owner's person's disk."""
        return f"{self.disk_of(owner, home)}/programs/{row}"

    def record_of(self, owner, home=None):
        """The keeper's record of the disk of `owner`'s person."""
        return f"{self.kept_root(home)}/.disks/{person_of(owner)}.json"

    def logs(self):
        return read_output(self.compose("logs", "--no-color", SERVICE, check=False), "the backends service's log")

    def exec(self, script, user=None, target=None):
        user_args = ["-u", user] if user else []
        return run("docker", "exec", *user_args, target or self.container, "sh", "-c", script, check=False)

    def observe(self, script):
        """`script` run as root with every capability (`docker exec --privileged`), the observer's alone: the service
        and its spaces keep the shipped settings."""
        return run("docker", "exec", "--privileged", "-u", "0", self.container, "sh", "-c", script, check=False)

    def present(self, path):
        """Whether `path` is in the container, as the observer finds it: it searches what no role's user may, a
        person's 0700 disk and the keeper's records among it. The word its probe prints is a required reading
        (imagesuite.required), so an observer that failed, or printed anything else, fails the proof and answers
        neither presence nor absence."""
        found = imagesuite.required(self.observe(f"test -e {path} && echo present || echo absent"), "present|absent",
                                    f"the probe of {path}")
        return found.group(0) == "present"

    def processes(self, target=None):
        """Every process in the container: pid, session, uids, capability sets, no_new_privs and command line."""
        script = r"""
          for d in /proc/[0-9]*; do
            status="$(cat "$d/status" 2>/dev/null)" || continue
            stat="$(cat "$d/stat" 2>/dev/null)" || continue
            cmd="$(tr '\0\n|' '   ' < "$d/cmdline" 2>/dev/null)"
            uids="$(printf '%s\n' "$status" | awk '/^Uid:/ {print $2","$3","$4","$5}')"
            eff="$(printf '%s\n' "$status" | awk '/^CapEff:/ {print $2}')"
            prm="$(printf '%s\n' "$status" | awk '/^CapPrm:/ {print $2}')"
            bnd="$(printf '%s\n' "$status" | awk '/^CapBnd:/ {print $2}')"
            nnp="$(printf '%s\n' "$status" | awk '/^NoNewPrivs:/ {print $2}')"
            sid="$(printf '%s\n' "${stat##*) }" | awk '{print $4}')"
            printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "${d#/proc/}" "$sid" "$uids" "$eff" "$prm" "$bnd" "$nnp" "$cmd"
          done"""
        out = []
        for line in listing(self.exec(script, target=target), "the process listing").splitlines():
            pid, sid, uids, eff, prm, bnd, nnp, cmd = line.split("|", 7)
            # The kernel gives the session of a process it is letting go as -1: it is no process to list.
            if uids and sid != "-1":
                sid = imagesuite.required(sid, r"[0-9]+", f"the session of process {pid}").group(0)
                out.append({"pid": int(pid), "sid": int(sid), "uids": [int(u) for u in uids.split(",")],
                            "cap_eff": eff, "cap_prm": prm, "cap_bnd": bnd, "no_new_privs": nnp == "1",
                            "cmd": cmd.strip()})
        return out

    def under_uid(self, uid, target=None):
        return [p for p in self.processes(target) if uid in p["uids"]]

    def outside(self, who, cmd=PROBE, target=None):
        """The container's entry (processes) for the process of the space `who` (a probe's whoami) whose command line
        is `cmd`, the probe's own by default, or None: a space numbers its processes apart, so the container finds
        the space by its pid namespace, which the observer reads."""
        script = (f"{LIVE}\nfor d in /proc/[0-9]*; do "
                  f"if n=$(readlink \"$d/ns/pid\" 2>/dev/null) && c=$(tr '\\0' ' ' 2>/dev/null < \"$d/cmdline\"); then "
                  f"[ \"$n\" = '{who['pidns']}' ] && [ \"${{c% }}\" = '{cmd}' ] && echo ${{d#/proc/}}; "
                  f"elif live \"$d\"; then exit 1; fi; done; true")
        found = listing(run("docker", "exec", "--privileged", "-u", "0", target or self.container, "sh", "-c", script,
                            check=False), "the scan for the space's pid namespace").split()
        procs = {p["pid"]: p for p in self.processes(target)}
        matched = [procs[int(pid)] for pid in found if int(pid) in procs]
        return matched[0] if len(matched) == 1 else None

    def pool_processes(self, target=None):
        return [p for p in self.processes(target) if any(POOL_FIRST <= u <= POOL_LAST for u in p["uids"])]


def health(base, version=VERSION):
    """The health probe at `version`: (status, answer). Unauthenticated, and answered at the wire's version alone."""
    status, answer, _boot = post(base + ROUTES["health"], {"content-type": "application/json"},
                                 wire_json({"version": version}), 5)
    return status, answer


def wait_healthy(base, logs=lambda: ""):
    body = wire_json({"version": VERSION})
    for _ in range(90):
        try:
            status, answer, _boot = post(base + ROUTES["health"], {"content-type": "application/json"}, body, 2)
            if status == 200 and isinstance(answer, dict) and answer.get("version") == VERSION:
                return answer
        except (OSError, ValueError):
            pass
        time.sleep(1)
    sys.exit(f"FAIL: the backends service never answered POST {ROUTES['health']}\n" + logs())


def over_tls(url, sock):
    """`sock`, which is connected to where `url` is, as whoever asks there speaks: over TLS, taking whatever certificate
    is shown, for an https url."""
    return imagesuite.ANYBODY.wrap_socket(sock) if url.startswith("https://") else sock


def raw_head(base, route, header, declared):
    """Sends a request's head and a little of a large declared body, and reads the status it is answered with."""
    host, port = base.split("://", 1)[1].rsplit(":", 1)
    with over_tls(base, socket.create_connection((host, int(port)), timeout=5)) as sock:
        sock.sendall(f"POST {route} HTTP/1.1\r\nhost: {host}\r\ncontent-type: application/json\r\n"
                     f"content-length: {declared}\r\n{AUTH_HEADER}: {header}\r\n\r\n".encode())
        sock.sendall(b"{" * 1024)
        head = b""
        while b"\r\n" not in head:
            chunk = sock.recv(4096)
            if not chunk:
                break
            head += chunk
    return int(head.split(b" ")[1])


def stalled(requests, sent=None):
    """A connection that sends the signed `requests` one after another and reads nothing, its receive buffer as small
    as the kernel makes one: of the last's body only the first `sent` bytes, all of it by default. Its caller closes it."""
    host, port = requests[0].url.split("://", 1)[1].split("/", 1)[0].rsplit(":", 1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        # Before it connects, so the service is never told of more room than this.
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        sock.settimeout(10)
        sock.connect((host, int(port)))
        sock = over_tls(requests[0].url, sock)
        for request in requests:
            body = request.body if request is not requests[-1] else request.body[:sent]
            path = "/" + request.url.split("://", 1)[1].split("/", 1)[1]
            headers = "".join(f"{name}: {value}\r\n" for name, value in request.headers.items())
            sock.sendall(f"POST {path} HTTP/1.1\r\nhost: {host}\r\n{headers}content-length: {len(request.body)}\r\n\r\n".encode()
                         + body)
    except BaseException:
        sock.close()
        raise
    return sock


def probe(name="probe", env=None, **program):
    """The probe program, an MCP server; `program` adds a home, bounds or hosts."""
    return {"name": name, "command": PROBE, "env": env or {}, **program}


def owner_of(label, e=1):
    return {"athanor": f"ath_{label}", "server": f"mcp_{label}", "e": e}


def person_of(owner):
    """The name of the owner's person's disk: the SHA-256 of their athanor's id, as their home knows it, in lowercase hex
    (the keeper's home.Person, apps/locus/keeper/internal/home/disk.go)."""
    return hashlib.sha256(owner["athanor"].encode()).hexdigest()


def disk_of(owner):
    """The owner's person's disk as a program of theirs has it, under the kept homes' root (`Stack.disk_of` is where the
    container does)."""
    return f"{KEPT_ROOT}/{person_of(owner)}"


def home_of(owner, row):
    """The kept home of the program row `row` on its owner's person's disk, as the program has it."""
    return f"{disk_of(owner)}/programs/{row}"


if __name__ == "__main__":
    if sys.argv[1:] != ["--self-check"]:
        sys.exit("usage: harness.py --self-check")
    print("ok: harness.py derives the keys, signs every control and session message, and seals "
          "the environment as contracts/vectors/locus_backends.json says")
