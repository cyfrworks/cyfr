#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""A runner holds a reagent at the platform's ceiling beside its run's host budget, and cannot take more memory than its bound, run as docker-compose.yml's locus service.

cyfr-locus bounds every runner by its kind, at half of the pool's work and
never under a runner's least bound, and the service names
no bound: cyfr-locus gives the runner a cgroup v2 group of its own at that
bound, with no swap and the group killed whole, charged for the runner's
process, every guest's linear memory, the pages of its home and the kernel
memory it causes, together. It can do so only where the service mounts the
container's cgroup writable (`security_opt: writable-cgroups=true`);
anywhere else it can make no role's group and refuses its boot, so no
runner starts.

- `bound`: in a service whose pool's work is twice a runner's least
  (`WORK`, through the reserve compose reads), every runner runs in such a
  group, bounded at the least.
  - The least holds what it is sized for.
    The test reagent (tests/wasm/probe) fills its linear memory to the
    platform's ceiling (authority_wire.json's `max_memory_bytes`, which
    its node consents), every page touched and one page more refused, and
    then makes the two storage reads its run's posts' share admits at
    once, each answered together with the most a host answer carries. Its
    runner's group's `memory.peak`, its process, its stage helpers and the
    kernel's memory for them together, stays within the bound, the group
    never reaching it, and the run completes with both answers whole. The
    case prints the spare.
  - A reagent with two libraries composed into it (tests/wasm/embed), its
    assignment saying so and its node at the ceiling, grows its three
    memories, each library's and its own, until refused: their sizes come
    to the ceiling exactly, one total across them, and its runner's group's
    `memory.peak` stays within the same bound, the group never reaching it.
    The case prints the peak.
  - A run whose children run in its runner holds more than the bound
    although no run passes what the engine lets it have: the probe spawns
    children of its own (`cyfr:host/invoke`), each the probe again, which
    fills its consented 64 MiB of linear memory and keeps it, and as many
    of them as hold the bound together, so the runner's own memory is the
    margin by which they pass it. The children take their memory one at
    a time, the group read after each, and the kernel ends the runner at
    the bound while a child's pages are charged: the keeper reports the
    end at the bound (the service logs it), no child and not the parent
    completed or trapped, the container's own limit was not reached, and
    the group never held more than the bound. The service reports the
    runner's exit holding the parent's attempt and every child's; the
    runner is tainted and never assigned again; its uid holds no process,
    its home is scrubbed and its group is gone; the container's memory
    returns; a sibling runner busy meanwhile keeps its process and
    completes; the runtime role is not touched; and when the uid is next
    given to a runner, that runner has a home and a group of its own,
    which the ended one left nothing in.
- `pool`: the runtime answers its home what its runs used: every counter it
  reports is a runner's (warm or run), each once, and the warm floor's
  runner, read each second, is counted with time measured.
- `unavailable`: under the shipped service without `writable-cgroups=true`,
  cyfr-locus refuses its boot, saying it can make no cgroup group for a
  role, no runner process ever starts, and the container restart-loops.

`--measure` runs the seed reagents through the scripted control plane,
each run in a fresh runner of a fresh container, and prints each runner's
group memory.peak as the kernel accounts it: a runner that booted and ran
nothing; echo; each model reagent's `chat` with a long thread and an image
(its egress denied, as the scripted plane's authority grants none); the
chat fixture's `chat` streaming a long answer; the http reagent's `fetch`
and the files reagent's `list`; the reagent with two libraries composed
into it growing its three memories to its node's bound; and one runner of
one athanor running all of them in turn. It prints the service's own group peak and the largest
runner peak beside a runner's least bound, which holds a reagent at the
platform's ceiling beside its runner.

Usage: tests/locus-runtime-image/memory.py IMAGE [--measure [ROUNDS]] [bound|pool|unavailable]...
"""

import ast
import base64
import functools
import json
import operator
import os
import re
import secrets
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from control_plane import ControlPlane  # noqa: E402
from stack import (  # noqa: E402
    COMPOSE_SERVICE, HERE, POOL_FIRST, POOL_LAST, ROLE, ROOT, SERVICE, Stack, expect, run, wait_until,
)
import imagesuite  # noqa: E402

MIB = 1 << 20
# A runner's first attach, bounded for a loaded host.
BOOT_S = 60
# The test reagent, whose functions drive the imports of cyfr:host as a
# test asks: the bound case's runs, and their children.
PROBE = os.path.join(ROOT, "tests", "wasm", "probe", "probe.wasm")
PROBE_REF = "r:local.probe:0.1.0"


def call(function, args):
    """The call document of the probe's `function` with `args`."""
    return {"function": f"test:probe/api@0.1.0#{function}", "args": args}


def emit(kind):
    """The probe's op emitting an event of `kind`."""
    return {"emit": json.dumps({"type": kind})}


with open(os.path.join(ROOT, "contracts", "vectors", "authority_wire.json")) as _authority:
    # The platform's ceiling on a node's memory.
    CEILING_BYTES = json.load(_authority)["ceiling"]["max_memory_bytes"]
with open(os.path.join(ROOT, "contracts", "vectors", "host_api.json")) as _host:
    # The most bytes a host call's answer carries: its sealed text.
    MAX_ANSWER_BYTES = json.load(_host)["max_answer_bytes"]
# What the probe at the ceiling leaves its allocator for the two answers'
# values, each about 2.8 MiB, and the write's contents.
PEAK_SPARE = 16 * MIB
# How long the peak case's witness must stay away from the control plane once
# the reads and the write it follows have reached it: a post the runner
# admitted is sent from the same poll as theirs, and a small one is delivered
# in milliseconds, while the held calls' answers are due within the host
# API's window of 30 s (host_api.json, window_ms).
WITNESS_WINDOW_S = 2.0
# The run's host budget as the runner derives it (apps/locus/runner/src/budget.rs), read from the runner's own
# text: budget.rs's constants, each a sum, product or quotient of numbers, of the constants before it and of the
# relay's (relay.rs) and the host API's bounds (Prima's host_api.rs and envelope.rs, which the runner is built from),
# and its call_room, a host call's argument room. What a run's admitted posts may reserve together is RESERVE_BYTES.
RUNNER_SOURCE = os.path.join(ROOT, "apps", "locus", "runner", "src")
WIRE_SOURCE = os.path.join(ROOT, "crates", "prima", "src", "locus")
# Rust's integer arithmetic over figures that are never negative.
OPERATORS = {ast.Add: operator.add, ast.Sub: operator.sub, ast.Mult: operator.mul, ast.FloorDiv: operator.floordiv}


def figure(expression, names):
    """The value of a Rust constant expression over `names`, or a ValueError for one the rig does not read."""
    text = " ".join(re.sub(r"\s+as\s+(u64|usize)\b", "", expression).replace("::", "__").split())
    try:
        tree = ast.parse(text.replace("/", "//"), mode="eval").body
    except SyntaxError:
        raise ValueError(f"{expression!r} is not a figure the rig reads") from None

    def walk(node):
        if isinstance(node, ast.Constant) and isinstance(node.value, int):
            return node.value
        if isinstance(node, ast.Name) and node.id in names:
            return names[node.id]
        if isinstance(node, ast.BinOp) and type(node.op) in OPERATORS:
            return OPERATORS[type(node.op)](walk(node.left), walk(node.right))
        raise ValueError(f"{expression!r} is not a figure the rig reads")

    return walk(tree)


def constants(source, names=None, prefix=""):
    """The constants of a Rust `source` the rig can read, by name with `prefix`, beside `names`. One written
    otherwise is left out: budget() stops the case on one it needs, rather than misfill the share. A name it reads
    that is defined twice (a second definition behind a cfg, in a module) stops it too: the rig cannot tell which one
    runs. Any other constant, a test's own among them, is no figure of the rig's and is not counted."""
    names = dict(names or {})
    read = []
    for name, expression in re.findall(r"^(?:pub )?const ([A-Z][A-Z0-9_]*): (?:u64|usize) =\s*(.+?);", source, re.M | re.S):
        try:
            names[prefix + name] = figure(expression, names)
        except ValueError:
            continue
        read.append(name)
    defined = re.findall(r"^\s*(?:pub(?:\([^)]*\))?\s+)?const\s+([A-Z][A-Z0-9_]*)\s*:", source, re.M)
    twice = sorted({name for name in read if defined.count(name) > 1})
    if twice:
        raise ValueError(f"the runner's source defines {twice} more than once")
    return names


def call_room_of(source):
    """budget.rs's call_room expression in `lifted` and `args_text`: its one definition, or a ValueError."""
    defined = re.findall(r"\bfn\s+call_room\b", source)
    room = re.findall(r"pub const fn call_room\(lifted: u64, args_text: u64\) -> u64 \{\s*(.+?)\s*\}", source, re.S)
    if len(defined) != 1 or len(room) != 1:
        raise ValueError(f"budget.rs: call_room is defined {len(defined)} times, {len(room)} of them as the rig reads it")
    return room[0]


@functools.cache
def budget():
    """budget.rs's figures, boundary.rs's (what a call's arguments hold built), and a host call's argument room as
    its call_room counts it."""
    def read(name, folder=RUNNER_SOURCE):
        with open(os.path.join(folder, name)) as source:
            return source.read()

    bounds = {}
    for wire in ("host_api", "envelope"):
        bounds = constants(read(f"{wire}.rs", WIRE_SOURCE), bounds, prefix=f"{wire}__")
    bounds = constants(read("relay.rs"), bounds, prefix="relay__")
    source = read("budget.rs")
    figures = {name: value for name, value in constants(source, bounds).items() if "__" not in name}
    figures.update({name: value for name, value in constants(read("boundary.rs")).items() if name == "VAL_BYTES"})
    room = call_room_of(source)
    missing = {"RESERVE_BYTES", "LARGE_ANSWER_BYTES", "SMALL_ANSWER_BYTES", "VAL_BYTES"} - set(figures)
    if missing:
        raise ValueError(f"the rig cannot read {sorted(missing)} from the runner's source")
    return figures, lambda lifted, args_text: figure(room, {"lifted": lifted, "args_text": args_text})


def call_room(lifted, args):
    """A host call's argument room: what was lifted, and its args' JSON text as budget.rs's call_room counts it."""
    return budget()[1](lifted, len(json.dumps(args, separators=(",", ":"))))


def storage_room(action, path, ask_no, contents=0, answer=None):
    """A storage post's whole room, its argument's and its answer's, `contents` bytes written, under its call's
    number `ask_no` (apps/locus/runner/src/imports/storage.rs, `first_poll`)."""
    args = {"action": action, "ask_no": ask_no, "path": path}
    if contents:
        args["content"] = base64.b64encode(bytes(contents)).decode()
    return call_room(len(path) + contents, args) + (budget()[0]["SMALL_ANSWER_BYTES"] if answer is None else answer)


def arguments_built(ops):
    """What the probe's `sizes` call's arguments hold built, which its run reserves from the posts' share before any
    post (apps/locus/runner/src/boundary.rs, `built`; engine.rs): a value's slot for its one parameter, for each op
    and for each op's case payload and tuple element, and the text of each case's name and each string. A number
    holds nothing beyond its slot. The probe's ops are variant cases of a string, a u64 or a tuple of them."""
    slot = budget()[0]["VAL_BYTES"]

    def payload(value):
        if isinstance(value, str):
            return len(value.encode())
        if isinstance(value, list):
            return slot * len(value) + sum(payload(element) for element in value)
        return 0

    return slot + slot * len(ops) + sum(slot + len(case) + payload(value) for op in ops for case, value in op.items())


def peak_ops(reads, write, contents, witness):
    """The peak case's call: the probe at the ceiling, its large reads, its write and the witness."""
    return ([{"fill": PEAK_SPARE}] + [{"read": path} for path in reads] + [{"write-filled": [write, contents]}]
            + [{"exists": witness}])


def full_share(reads, witness):
    """The write that fills the posts' share beside the call's arguments and the large `reads`, so that once the
    witness's argument is reserved nothing of it remains, and its answer waits in the line: the most contents each
    path of the write's admits, its path the shortest (held/3, held/03, ...) whose remainder is zero, or the least
    remainder when none is. What each leaves. Each storage op takes the run's next number in turn, the reads', the
    write's, then the witness's."""
    figures = budget()[0]
    reads_room = sum(storage_room("read", path, number, answer=figures["LARGE_ANSWER_BYTES"])
                     for number, path in enumerate(reads, start=1))
    number = len(reads) + 1
    argument = storage_room("exists", witness, number + 1, answer=0)
    best = None
    for width in range(1, 17):
        write = "held/" + "3".rjust(width, "0")
        built = arguments_built(peak_ops(reads, write, 0, witness))
        room = figures["RESERVE_BYTES"] - built - reads_room - argument
        low, high = 0, room
        while low < high:
            middle = (low + high + 1) // 2
            low, high = (middle, high) if storage_room("write", write, number, middle) <= room else (low, middle - 1)
        remainder = room - storage_room("write", write, number, low)
        if remainder >= 0 and (best is None or remainder < best["remainder"]):
            best = {"share": figures["RESERVE_BYTES"], "built": built, "reads_room": reads_room,
                    "after_reads": figures["RESERVE_BYTES"] - built - reads_room,
                    "write": write, "contents": low, "write_room": storage_room("write", write, number, low),
                    "witness_argument": argument, "witness": argument + figures["SMALL_ANSWER_BYTES"],
                    "remainder": remainder}
        if remainder == 0:
            break
    if best is None:
        raise ValueError("no write fits the posts' share beside the call's arguments, the reads and the witness's argument")
    best["after_write"] = best["remainder"] + argument
    return best


# What one child holds once every page is touched: all the linear memory
# the engine lets one run have under the zero authority it runs under, of
# which it leaves its allocator a little for its last emit.
CHILD_BYTES = 64 * MIB
CHILD_SPARE = 1 * MIB
# The pool's work of the bound case: twice a runner's least, so every
# runner is bounded at the least itself, which the peak's run must fit,
# and the other half is left to the case's other runners, the sibling's
# and the warm floor's fresh one, each far above what a runner alone holds
# (the runner program with a guest compiled), so the kernel's bound over
# the pool cannot end the bound case's runner first.
WORK = 2 * imagesuite.LEAST_CAP_BYTES["runner"]


def children_for(bound):
    """The children the parent spawns: as many as hold `bound` before their runner holds a byte of its own, so
    whatever else the runner holds is the margin by which they pass it, however little another architecture gives it."""
    return -(-bound // CHILD_BYTES)


def holding():
    """The probe's call that takes all the memory its run may have and keeps it: an emit of `memory.ready`, then its
    linear memory filled, then an emit of `memory.holding`. It answers each call's answer, the fill's its size."""
    return call("in-turn", {"ops": [emit("memory.ready"), {"fill": CHILD_SPARE}, emit("memory.holding")]})


def largest_read():
    """The most bytes a read is answered in one host answer: its answer as the control plane writes and seals it,
    the IV and tag before the text, as unpadded base64url, at most a host answer's bound."""
    skeleton = len(json.dumps(ControlPlane.encode({"ok": {"content": ""}}), separators=(",", ":")))

    def sealed(length):
        return -(-4 * (12 + 16 + skeleton + 4 * -(-length // 3)) // 3)

    low, high = 0, MAX_ANSWER_BYTES
    while low < high:
        middle = (low + high + 1) // 2
        low, high = (middle, high) if sealed(middle) <= MAX_ANSWER_BYTES else (low, middle - 1)
    return low


ECHO = os.path.join(ROOT, "tests", "wasm", "echo.wasm")
ECHO_REF = "r:local.echo:0.1.0"
# The reagent with two libraries composed into it, which holds three
# memories: each library's and its own.
EMBEDDER = os.path.join(ROOT, "tests", "wasm", "embed", "embedder.wasm")
EMBEDDER_REF = "r:local.embedder:0.1.0"
EMBEDDER_LIBRARIES = 2
PAGE = 64 * 1024


def echo(text):
    """The call document of echo's `compute`, which answers its text."""
    return {"function": "compute", "args": {"input": text}}


def fill_all():
    """The call document of the embedder's `fill`: it grows the indicators library's memory, then the stats library's,
    then its own, each a page at a time until refused, and answers the three sizes in pages."""
    return {"function": "api#fill", "args": {"indicators": 65_535, "stats": 65_535, "embedder": 65_535}}


# The shipped reagents, each under its name at its versions.
SEED = os.path.join(ROOT, "seed", "entries", "local", "r")
CHAT_FIXTURE = os.path.join(ROOT, "tests", "wasm", "chat_fixture", "chat_fixture.wasm")
CHAT_FIXTURE_REF = "r:local.chat-fixture:0.1.0"
# The interface the model reagents export: theirs, which the chat fixture
# exports too.
CHAT = "model:chat/chat@1.0.0"


# The runtime role's group in the pool's work, which holds each runner's
# group at the rest of LOCUS_RUNTIME_CPU_LIMIT, and work itself, whose
# memory.max is the pool's bound over every role's spawns, the runners'
# beside rest.
ROLE_GROUP = imagesuite.work_group(ROLE)
BOUND_GROUP = imagesuite.bound_group(ROLE)


def group(uid):
    return f"{ROLE_GROUP}/keeper-{uid}/bound"


# The service's group, outside work: the runtime role's process and its relays.
KEEPER_GROUP = imagesuite.service_leaf(ROLE)


def read_group(stack, uid):
    """The group of the spawn running under `uid` as the kernel accounts it, or None when there is none.

    Absence is the word `absent` from a command that exits 0: the group is
    not there, or the keeper removed it while its fields were read, which a
    wait for a retiring runner's group meets. The fields are read whole, and
    the events must carry both OOM counters.
    """
    # Each field is read by its own command, chained so that any failed read ends the chain: a command substitution
    # inside printf's arguments would hide the failure from the status. A failed read of a group still there fails
    # the script; one whose group is gone after it is the removal, which takes the directory and its files at once.
    out = imagesuite.read_output(stack.exec(
        f"g={group(uid)}; if [ ! -d $g ]; then echo absent; "
        "elif m=$(cat $g/memory.max) && s=$(cat $g/memory.swap.max) && o=$(cat $g/memory.oom.group) && "
        "p=$(cat $g/memory.peak) && c=$(cat $g/memory.current) && e=$(tr '\\n' ' ' < $g/memory.events); then "
        "printf 'present|%s|%s|%s|%s|%s|%s\\n' \"$m\" \"$s\" \"$o\" \"$p\" \"$c\" \"$e\"; "
        "elif [ -d $g ]; then exit 1; else echo absent; fi"),
        f"the group of uid {uid}").strip()
    if out == "absent":
        return None
    word, limit, swap, oom_group, peak, current, events = out.split("|")
    if word != "present":
        sys.exit(f"FAIL: the group of uid {uid} answered {word!r}")
    pairs = events.split()
    counters = imagesuite.parse_counters("\n".join(f"{name} {count}" for name, count in zip(pairs[::2], pairs[1::2])),
                                         ("oom", "oom_kill"), f"the events of the group of uid {uid}")
    return {"max": limit, "swap_max": swap, "oom_group": oom_group, "peak": int(peak), "current": int(current),
            "events": counters}


def root_memory(stack):
    """The container's own cgroup, over its services' and its pool's: what it holds and held at its most, what of it each
    of those two holds, and how often the kernel had no room or ended a process anywhere in it."""
    root = imagesuite.CGROUP
    out = imagesuite.read_output(
        stack.exec(f"cat {root}/memory.current {root}/memory.peak {root}/service/memory.current {root}/work/memory.current "
                   f"{root}/memory.events"), "the container's memory files").split("\n")
    current, peak, service, work = (int(line) for line in out[:4])
    events = imagesuite.parse_counters("\n".join(line for line in out[4:] if line), ("oom", "oom_kill"), "the container's events")
    return {"current": current, "peak": peak, "service": service, "work": work, "events": events}


def container_memory(stack):
    """Work, the pool's bound over the runners, which stands where their container's cgroup stood: its bound, current
    use, and the events of its own bound alone."""
    out = imagesuite.read_output(
        stack.exec(f"cat {BOUND_GROUP}/memory.max {BOUND_GROUP}/memory.current; cat {BOUND_GROUP}/memory.events.local"),
        "work's memory files")
    lines = out.split("\n")
    events = imagesuite.parse_counters("\n".join(line for line in lines[2:] if line), ("oom", "oom_kill"),
                                       "the container's own events")
    return {"max": lines[0].strip(), "current": int(lines[1]), "events_local": events}


def group_stat(stack, uid):
    """What the group holds now, by kind (memory.stat): anonymous pages, page cache, kernel memory, tmpfs."""
    out = stack.exec(f"cat {group(uid)}/memory.stat").stdout.split("\n")
    stat = dict((line.split()[0], int(line.split()[1])) for line in out if len(line.split()) == 2)
    return {kind: stat.get(kind, 0) for kind in ("anon", "file", "kernel", "shmem")}


def brief_stat(stat):
    return ", ".join(f"{kind} {mib(count)}" for kind, count in stat.items())


def keeper_group(stack):
    """The keeper's group (cyfr-locus, the service and every spawn without a bound): its peak and current use."""
    out = imagesuite.read_output(stack.exec(f"cat {KEEPER_GROUP}/memory.peak {KEEPER_GROUP}/memory.current"),
                                 "the keeper group").split()
    if len(out) != 2:
        sys.exit(f"FAIL: the keeper group answered {out!r}")
    return {"peak": int(out[0]), "current": int(out[1])}


def oom_killed_flag(stack):
    """Docker's OOMKilled flag for the container, which it reads from the container's cgroup, descendants included."""
    return json.loads(run("docker", "inspect", "--format", "{{json .State.OOMKilled}}", stack.container).stdout)


def role_identity(stack):
    """The runtime role's process as its pid and the kernel's start time for it: a restarted role changes it."""
    pid = stack.service_pid()
    if pid is None:
        sys.exit("FAIL: no runtime role is listed, so its identity cannot be read")
    started = imagesuite.read_output(stack.exec(f"cut -d' ' -f22 /proc/{pid}/stat"), "the runtime role's start time").strip()
    if not started:
        sys.exit(f"FAIL: the runtime role {pid} has no start time")
    return (pid, started)


def mib(count):
    return f"{count / MIB:.0f} MiB" if count is not None else "none"


def wasm(path):
    with open(path, "rb") as f:
        return f.read()


def process_alive(container, pid):
    """Whether process `pid` runs in `container`: the word its probe prints in a command that exits 0."""
    probe = (f"if [ -d /proc/{pid} ] && ! grep -q '^State:.*Z' /proc/{pid}/status; "
             "then echo alive; else echo dead; fi")
    word = imagesuite.read_word(run("docker", "exec", container, "sh", "-c", probe, check=False), ("alive", "dead"),
                                f"whether process {pid} runs")
    return word == "alive"


class GroupSampler(threading.Thread):
    """Samples one group (`group(uid)`, or `KEEPER_GROUP`) and the container's memory from inside it, as fast as a shell reads a file.

    The loop forks nothing (`read` and `echo` are the shell's own), so it
    sees a group that fills its bound within a fraction of a second, and
    reads the group's own out-of-memory counters until the keeper removes
    it. It spins a CPU while it runs, and ending `docker exec` would not end
    it, so it names its own pid first and `stop` kills it in the
    container."""

    SCRIPT = r"""
      echo "pid $$"
      g=GROUP
      while :; do
        p=; c=; k=; o=; ok=
        { read -r p < $g/memory.peak; read -r c < $g/memory.current; } 2>/dev/null
        read -r k < BOUND_GROUP/memory.current
        { while read -r name value; do
            case $name in oom) o=$value ;; oom_kill) ok=$value ;; esac
          done < $g/memory.events; } 2>/dev/null
        echo "$p|$c|$k|oom $o oom_kill $ok"
      done"""

    def __init__(self, container, path):
        super().__init__(daemon=True)
        self.container = container
        self.pid = None
        self.process = subprocess.Popen(
            ["docker", "exec", container, "sh", "-c", self.SCRIPT.replace("BOUND_GROUP", BOUND_GROUP).replace("GROUP", path)],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.samples = []

    def run(self):
        for line in self.process.stdout:
            if line.startswith("pid "):
                self.pid = int(line.split()[1])
                continue
            parts = line.rstrip("\n").split("|")
            if len(parts) != 4:
                continue
            peak, current, container, events = parts
            words = events.split()
            if len(words) != 4:
                words = []
            self.samples.append({
                "t": time.time(),
                "peak": int(peak) if peak else None,
                "current": int(current) if current else None,
                "container": int(container) if container else None,
                "events": dict(zip(words[::2], map(int, words[1::2]))),
            })

    def stop(self):
        if self.pid:
            # The image carries no kill binary: the shell's own does it.
            run("docker", "exec", self.container, "sh", "-c", f"kill {self.pid}", check=False)
        self.process.kill()
        self.process.wait()
        self.join(5)
        wait_until(lambda: self.pid and not process_alive(self.container, self.pid),
                   5, f"the sampler's loop (pid {self.pid}) to end in the container")

    def group_peak(self):
        return max((s["peak"] for s in self.samples if s["peak"] is not None), default=None)

    def container_peak(self):
        return max((s["container"] for s in self.samples if s["container"] is not None), default=None)

    def last_events(self):
        return next((s["events"] for s in reversed(self.samples) if s["events"]), {})


def attached_runner(stack, plane, attempt, timeout=BOOT_S):
    """The runner that attached the attempt: its id, OS pid, uid and home, once its process is found."""
    attach = plane.wait_seen("attach", attempt["execution_id"], timeout)[0]
    process = wait_until(lambda: stack.runner_process(attach["runner"]), 10, f"the process of runner {attach['runner']}")
    return {**process, "attach": attach}


def terminal(plane, execution_id, timeout):
    """The attempt's close (a complete or a fail), once one was answered."""
    def closed():
        return [r for r in plane.seen(None, execution_id) if r["op"] in ("complete", "fail") and "answered" in r]
    return plane.wait_for(closed, timeout, f"the close of {execution_id}")[0]


def held(plane, op, execution_id):
    """Holds `op` for `execution_id` until the event it answers is set, then answers as the plane would."""
    release = threading.Event()

    def answer(args, caller, entry):
        entry["held"] = True
        release.wait(60)
        return plane.default(op, args, caller)

    plane.script(op, answer, execution_id)
    return release


# ---------------------------------------------------------------------------
# The bound
# ---------------------------------------------------------------------------



def prerequisites():
    """The bound case's guests are where it reads them."""
    for name, path in (("probe", PROBE), ("echo", ECHO), ("embedder", EMBEDDER)):
        if not os.path.isfile(path):
            sys.exit(f"FAIL: prerequisite missing: the {name} {path}")


def fresh_groups(stack):
    """Every live runner's group, by uid."""
    return {r["uid"]: read_group(stack, r["uid"]) for r in stack.runner_processes()}


def mint(plane, stack, ref, component, document, athanor_id, timeout_ms, **options):
    """An attempt of reagent `ref` whose call document is `document`, as the control plane mints one."""
    return plane.mint(stack.boot, ref, component, document, athanor_id, timeout_ms, **options)


class Children:
    """The parent's children, as the control plane admits them for its runner.

    Each `admit_child` of the parent is answered with the probe minted for
    the call it names, under the zero authority, as `admit_child` answers
    a child it claimed for the parent's runner. A child's first emit
    (`memory.ready`) is held until `let` lets that child take its memory;
    its second (`memory.holding`) and any later push are held until
    `finish`, so a child that holds its memory keeps it until its runner
    ends."""

    def __init__(self, plane, stack, parent):
        self.plane = plane
        self.stack = stack
        self.parent = parent
        self.minted = []
        self.lock = threading.Lock()
        self.finished = threading.Event()
        plane.script("admit_child", self.admit, parent["execution_id"])

    def admit(self, args, caller, entry):
        if args.get("reference") != PROBE_REF:
            return {"error": "guest_error", "type": "not_found", "message": "No such component."}
        child = mint(self.plane, self.stack, PROBE_REF, wasm(PROBE), {"function": args.get("function"), "args": args.get("args")},
                     self.parent["athanor_id"], 120_000, parent=self.parent)
        child["let"] = threading.Event()
        child["let_at"] = None
        self.plane.script("push_deltas", self.pushed(child), child["execution_id"])
        with self.lock:
            self.minted.append(child)
        return self.plane.child_answer(child)(args, caller, entry)

    def pushed(self, child):
        def answer(args, caller, entry):
            entry["held"] = True
            entry["events"] = [json.loads(delta["event"]) for delta in args.get("deltas", [])]
            ready = [event.get("type") for event in entry["events"]] == ["memory.ready"]
            (child["let"] if ready else self.finished).wait(120)
            return self.plane.default("push_deltas", args, caller)
        return answer

    def children(self):
        with self.lock:
            return list(self.minted)

    def events(self, child, kind):
        """The pushes of `child` carrying `kind`, oldest first."""
        return [r for r in self.plane.seen("push_deltas", child["execution_id"])
                if [event.get("type") for event in r.get("events", [])] == [kind]]

    def let(self, child):
        child["let_at"] = time.time()
        child["let"].set()

    def finish(self):
        self.finished.set()
        for child in self.children():
            child["let"].set()


def test_runner_bound(stack, plane):
    """A runner bounded at its least holds a reagent at the ceiling beside its full budget; a run whose children each
    hold what the engine lets them, together more than the bound, ends with its runner at the bound, and nothing else is
    touched."""
    groups = wait_until(lambda: (lambda g: g if g and all(g.values()) else None)(fresh_groups(stack)), 20,
                        "every runner's group to be readable")
    bounds = {g["max"] for g in groups.values()}
    expect(len(bounds) == 1 and bounds.pop().isdigit() and all(g["swap_max"] == "0" and g["oom_group"] == "1" for g in groups.values()),
           f"each of the {len(groups)} runners runs in a group of its own with one bound, no swap and the group killed whole",
           groups)
    bound = int(next(iter(groups.values()))["max"])
    work = imagesuite.read_output(stack.exec(f"cat {imagesuite.CGROUP}/work/memory.max"), "work's memory.max").strip()
    least = imagesuite.LEAST_CAP_BYTES["runner"]
    expect(work == str(WORK) and bound == imagesuite.cap_bytes("warm", WORK) == least,
           f"the pool's work is {mib(WORK)} as the kernel bounds it, and every runner is bounded at half of it, a "
           f"runner's least bound: {mib(least)}", {"work": work, "bound": bound})
    peak_case(stack, plane, bound, groups)
    composed_case(stack, plane, bound)

    count = children_for(bound)
    print(f"the runner bound is {bound} bytes ({mib(bound)}); the parent's {count} children each hold {mib(CHILD_BYTES)} "
          f"of linear memory, {mib(count * CHILD_BYTES)} between them", flush=True)
    expect(count * CHILD_BYTES >= bound,
           f"the children alone hold the bound ({count} x {mib(CHILD_BYTES)} >= {mib(bound)}), so what else their runner "
           "holds is the margin by which they pass it")

    # A sibling in another runner, held at its attach while the parent's
    # children take their memory, then let complete.
    sibling = mint(plane, stack, ECHO_REF, wasm(ECHO), echo("alive"), "ath_mem_sibling", 30_000)
    release_sibling = held(plane, "attach", sibling["execution_id"])
    expect(stack.start(sibling)[1] == {"v": 5, "ok": True}, "a sibling subtree starts and is held at its attach")
    sibling_runner = attached_runner(stack, plane, sibling)

    # The parent spawns its children, each admitted for its runner, and
    # each waits at its first emit until it is let take its memory.
    child = holding()
    ops = [{"child": {"reference": PROBE_REF, "function": child["function"], "args": json.dumps(child["args"])}}] * count
    parent = mint(plane, stack, PROBE_REF, wasm(PROBE), call("together", {"ops": ops}), "ath_mem_parent", 120_000,
                  authority=bound_authority(PROBE_REF, count))
    children = Children(plane, stack, parent)
    try:
        bound_case(stack, plane, bound, count, sibling, release_sibling, sibling_runner, parent, children)
    finally:
        children.finish()
        release_sibling.set()


def peak_case(stack, plane, bound, fresh):
    """The probe at the ceiling with its posts' share full: the two large reads it admits, answered together at a host
    answer's bound, and a write whose contents leave the share exactly the witness's argument, so the witness's post
    that follows waits in the line until they are answered. The run completes within its runner's bound, which its
    group never reaches; prints the spare."""
    content = largest_read()
    answer_text = base64.b64encode(os.urandom(content)).decode()
    reads, witness = ("held/1", "held/2"), "held/4"
    share = full_share(reads, witness)
    write = share["write"]
    filled_up = "full" if share["remainder"] == 0 else f"full but for {share['remainder']} bytes, no whole write filling it"
    if share["remainder"] == 0:
        expect(share["built"] + share["reads_room"] + share["write_room"] + share["witness_argument"] == share["share"],
               f"the posts fill their share exactly: the call's arguments ({share['built']} bytes built), both reads "
               f"({share['reads_room']}), a write of {share['contents']} bytes to {write} ({share['write_room']}) and "
               f"the witness's argument ({share['witness_argument']}) reserve all {share['share']}; 0 remain, and the "
               f"witness's answer ({share['witness'] - share['witness_argument']}) waits in the line", share)
    else:
        print(f"the posts' share is not filled exactly: no whole write leaves 0 of it; {share['remainder']} bytes "
              "remain once the witness's argument is reserved", flush=True)
    posted, answer = threading.Event(), threading.Event()
    seen, lock = [], threading.Lock()
    released = {}

    def storage(args, caller, entry):
        if args.get("path") == witness:
            return {"ok": {"exists": True}}
        entry["held"] = True
        with lock:
            seen.append(args.get("path"))
            if len(seen) == len(reads) + 1:
                posted.set()
        answer.wait(60)
        if args.get("path") == write:
            return {"ok": {"size": share["contents"]}}
        return {"ok": {"content": answer_text}}

    def witnessed():
        return [r for r in plane.seen("storage", peak["execution_id"]) if r["args"].get("path") == witness]

    peak = mint(plane, stack, PROBE_REF, wasm(PROBE), call("sizes", {"ops": peak_ops(reads, write, share["contents"], witness)}),
                "ath_mem_peak", 120_000, authority=bound_authority(PROBE_REF, 1, CEILING_BYTES))
    plane.script("storage", storage, peak["execution_id"])
    release_close = held(plane, "complete", peak["execution_id"])
    try:
        expect(stack.start(peak)[1] == {"v": 5, "ok": True}, "the probe's run at the ceiling starts")
        runner = attached_runner(stack, plane, peak)
        before = fresh.get(runner["uid"])
        sampler = GroupSampler(stack.container, group(runner["uid"]))
        sampler.start()
        try:
            expect(posted.wait(BOOT_S) and sorted(seen) == sorted(reads + (write,)),
                   f"the probe holds its memory and its posts fill their share: its arguments ({share['built']} bytes "
                   f"built), both reads and a write of {share['contents']} bytes to {write} are posted at once, leaving "
                   f"{share['after_write']} of the share's {share['share']} bytes, the witness's argument, and "
                   f"{share['remainder']} once it is reserved", seen)
            filled = read_group(stack, runner["uid"])
            time.sleep(WITNESS_WINDOW_S)  # sleep-ok: an absence over a stated window, WITNESS_WINDOW_S above
            expect(witnessed() == [],
                   f"the witness's post waits in the line: {WITNESS_WINDOW_S:.0f} s after the reads and the write reached "
                   "the control plane, it had not", plane.seen("storage", peak["execution_id"]))
            released["t"] = plane.elapsed()
            answer.set()
            plane.wait_for(lambda: [r for r in plane.seen(None, peak["execution_id"]) if r["op"] in ("complete", "fail")],
                           BOOT_S, "the probe's close")
            # The close is held: the run is over and its runner still holds whatever it held.
            ended = read_group(stack, runner["uid"])
        finally:
            sampler.stop()
    finally:
        answer.set()
        release_close.set()
    close = terminal(plane, peak["execution_id"], BOOT_S)
    arrived = witnessed()
    top = max(ended["peak"], sampler.group_peak() or 0)
    print(f"peak: runner {runner['runner']} (uid {runner['uid']}) bounded at {mib(bound)}; fresh it peaked at "
          f"{mib(before and before['peak'])}; with the probe holding {mib(CEILING_BYTES)} its group held "
          f"{mib(filled['current'])}; with its posts' share {filled_up} and both reads of {content} bytes answered its "
          f"group peaked at {mib(top)} ({top} bytes): {top - filled['current']} bytes above the probe at the ceiling, "
          f"and a spare of {bound - top} bytes ({(bound - top) / MIB:.1f} MiB) under the bound; it holds now "
          f"{brief_stat(group_stat(stack, runner['uid']))}", flush=True)
    expect(close["op"] == "complete"
           and close["args"]["outcome"]["output"] == [{"ok": CEILING_BYTES}, {"ok": content}, {"ok": content},
                                                      {"ok": share["contents"]}, {"ok": 0}],
           f"peak: the probe held all {mib(CEILING_BYTES)} the node let it have, one page more refused, both reads "
           f"reached it whole, {content} bytes each, and its write and the witness were answered", close)
    expect(len(arrived) == 1 and arrived[0]["t"] > released["t"],
           f"peak: the share was {filled_up}: the witness's post reached the control plane once, after the reads and "
           "the write were answered", {"released": released, "witness": arrived})
    expect(filled["current"] >= CEILING_BYTES,
           f"peak: the runner's group was charged the probe's whole memory ({mib(filled['current'])})", filled)
    counted = [ended["events"], sampler.last_events() or {"oom": 0, "oom_kill": 0}]
    expect(top <= bound and all(c.get("oom") == 0 and c.get("oom_kill") == 0 for c in counted),
           f"peak: the group peaked at {mib(top)}, within the runner's least bound of {mib(bound)}, which it never reached",
           {"ended": ended, "samples": sampler.samples[-3:]})
    wait_until(lambda: read_group(stack, runner["uid"]) is None, stack.idle_ttl_ms / 1000 + 30,
               "the peak's runner to retire, its group gone")


def composed_case(stack, plane, bound):
    """The reagent with two libraries composed into it, its node at the ceiling, grows its three memories until refused:
    their sizes come to the ceiling exactly, and its runner's group peaks within the bound the probe's peak holds to,
    which it never reaches. Prints the peak."""
    composed = mint(plane, stack, EMBEDDER_REF, wasm(EMBEDDER), fill_all(), "ath_mem_composed", 120_000,
                    authority=bound_authority(EMBEDDER_REF, 1, CEILING_BYTES), libraries=EMBEDDER_LIBRARIES)
    release_close = held(plane, "complete", composed["execution_id"])
    try:
        expect(stack.start(composed)[1] == {"v": 5, "ok": True}, "composed: the reagent's run at the ceiling starts")
        runner = attached_runner(stack, plane, composed)
        sampler = GroupSampler(stack.container, group(runner["uid"]))
        sampler.start()
        try:
            plane.wait_for(lambda: [r for r in plane.seen(None, composed["execution_id"]) if r["op"] in ("complete", "fail")],
                           BOOT_S, "the composed reagent's close")
            # The close is held: the run is over and its runner still holds whatever it held.
            ended = read_group(stack, runner["uid"])
        finally:
            sampler.stop()
    finally:
        release_close.set()
    close = terminal(plane, composed["execution_id"], BOOT_S)
    sizes = close["args"].get("outcome", {}).get("output")
    expect(close["op"] == "complete" and isinstance(sizes, list) and len(sizes) == 3 and sum(sizes) * PAGE == CEILING_BYTES,
           f"composed: its three memories grew until refused and came to {mib(CEILING_BYTES)}, the node's bound, "
           f"exactly: {sizes} pages", close)
    top = max(ended["peak"], sampler.group_peak() or 0)
    counted = [ended["events"], sampler.last_events() or {"oom": 0, "oom_kill": 0}]
    expect(top <= bound and all(c.get("oom") == 0 and c.get("oom_kill") == 0 for c in counted),
           f"composed: runner {runner['runner']} (uid {runner['uid']}) peaked at {mib(top)} ({top} bytes), within the "
           f"runner's least bound of {mib(bound)}, which it never reached; it holds now "
           f"{brief_stat(group_stat(stack, runner['uid']))}",
           {"ended": ended, "samples": sampler.samples[-3:]})
    wait_until(lambda: read_group(stack, runner["uid"]) is None, stack.idle_ttl_ms / 1000 + 30,
               "the composed reagent's runner to retire, its group gone")


def bound_case(stack, plane, bound, count, sibling, release_sibling, sibling_runner, parent, children):
    # The parent's artifact is held until the pool has booted the runner
    # it spawns behind the parent's, so its children wait at their first
    # emit for seconds, not for a runner's boot.
    release_parent = held(plane, "fetch_artifact", parent["execution_id"])
    try:
        expect(stack.start(parent)[1] == {"v": 5, "ok": True}, f"a run that spawns {count} children and awaits them all starts")
        runner = attached_runner(stack, plane, parent)
        plane.wait_seen("fetch_artifact", parent["execution_id"], 30)
        expect(runner["uid"] != sibling_runner["uid"], "the parent and the sibling run under different uids",
               [runner, sibling_runner])
        settled = {}
        wait_until(lambda: fresh_runners_booted(stack, settled, busy=2), BOOT_S, "the pool's fresh runners to have booted",
                   interval=0.25)
    finally:
        release_parent.set()
    kids = plane.wait_for(lambda: (lambda c: c if len(c) == count and all(children.events(k, "memory.ready") for k in c) else None)(
        children.children()), BOOT_S, f"the parent's {count} children to wait at their first emit")
    attempts = {parent["attempt"]} | {k["attempt"] for k in kids}
    wait_until(lambda: attempts <= set(stack.attempts()), 10, "the service to hold the parent's and every child's attempt")
    expect(all(r["runner"] == runner["runner"] for k in kids for r in plane.seen(None, k["execution_id"])),
           f"the control plane admitted {count} children for the parent's runner, each running in it: every host "
           f"call of theirs came from runner {runner['runner']}, and the service holds the parent's attempt and all of theirs",
           {"attempts": stack.attempts(), "children": [plane.seen(None, k["execution_id"]) for k in kids]})
    before = container_memory(stack)
    role_before = role_identity(stack)
    state_before = stack.container_state()
    flag_before = oom_killed_flag(stack)
    ready = read_group(stack, runner["uid"])
    sampler = GroupSampler(stack.container, group(runner["uid"]))
    sampler.start()
    time.sleep(0.3)

    # One child at a time takes its memory, until the runner is gone.
    holding, last = [], None
    for n, kid in enumerate(kids, start=1):
        children.let(kid)
        step = wait_until(
            lambda: ("holding" if children.events(kid, "memory.holding") else None)
            or ("gone" if stack.uid_processes(runner["uid"]) == [] else None),
            30, f"child {n} to hold its memory, or its runner to be gone", interval=0.02)
        if step == "gone":
            last = (n, kid, time.time())
            break
        group_ = read_group(stack, runner["uid"])
        if group_ is None:
            last = (n, kid, time.time())
            break
        holding.append((n, kid, group_))
        print(f"child {n} holds its {mib(CHILD_BYTES)}: the runner's group holds {mib(group_['current'])} of {mib(bound)}",
              flush=True)
    expect(last is not None, f"the runner was ended before its {count} children all held their memory",
           [(n, g) for n, _, g in holding])
    n_last, ending, _seen = last
    gone = wait_until(lambda: stack.runner_left(runner) == [] and time.time(), 30,
                      "the parent's runner's process to be gone")
    exits = plane.wait_for(lambda: [r for r in plane.seen("runner_exited") if parent["attempt"] in r["attempts"]], 15,
                           "the service's report of the parent's runner's exit")
    wait_until(lambda: read_group(stack, runner["uid"]) is None, 15, "the parent's runner's group to be removed")
    time.sleep(0.5)
    sampler.stop()
    logs = stack.logs()
    ended_line = f"runner {runner['runner']} was ended at its memory bound of {bound} bytes"

    # Detection: which layer ended it.
    print(f"parent's runner {runner['runner']} (uid {runner['uid']}): group at {mib(ready['current'])} with its "
          f"{count} children waiting; {len(holding)} held {mib(CHILD_BYTES)} each "
          f"({', '.join(mib(g['current']) for _, _, g in holding)} after each); child {n_last} was taking its memory "
          f"when its runner ended, its process gone {gone - ending['let_at']:.2f} s after the child was let; group peak "
          f"sampled {mib(sampler.group_peak())} ({sampler.group_peak()} bytes) of {bound} over {len(sampler.samples)} "
          f"samples; its last counters read {sampler.last_events()}; container peak {mib(sampler.container_peak())} of "
          f"{before['max']} bytes", flush=True)
    expect(any(ended_line in line for line in logs.splitlines()),
           "detection: the keeper reported the runner ended at its own bound (memory cap, from the group's own "
           "counters), and the service logged it", [line for line in logs.splitlines() if "memory" in line][-10:])
    expect(holding != [] and all(ready["current"] < g["current"] < bound for _, _, g in holding)
           and all(a["current"] < b["current"] for (_, _, a), (_, _, b) in zip(holding, holding[1:])),
           f"detection: each child's pages were charged to the runner's own group, which grew with each child that held "
           f"its memory and stayed under the bound until child {n_last} took its own", [ready] + [g for _, _, g in holding])
    expect(all(children.events(k, "memory.holding")[0]["at"] > k["let_at"] for _, k, _ in holding)
           and all(plane.seen("push_deltas", k["execution_id"]) == children.events(k, "memory.ready") for k in kids[n_last:]),
           f"detection: each child took its memory only once it was let, and the {count - n_last} after child {n_last} "
           "never took any", {k["execution_id"]: plane.seen("push_deltas", k["execution_id"]) for k in kids})
    closes = [r for k in [parent] + kids for r in plane.seen(None, k["execution_id"]) if r["op"] in ("complete", "fail")]
    expect(closes == [],
           "detection: neither the parent nor any child completed or trapped: the engine refused none of them anything, so "
           "the engine did not end them", closes)
    after = container_memory(stack)
    expect(after["events_local"]["oom_kill"] == before["events_local"]["oom_kill"]
           and after["events_local"]["oom"] == before["events_local"]["oom"],
           f"detection: the container's own limit was not what ended it (its local oom events {before['events_local']} -> {after['events_local']})",
           [before, after])
    # The keeper reads the group's counters once the runner is reaped and
    # removes the group only after retiring the uid, so the sampler, which
    # reads the group many times a millisecond, reads it after the kill: its
    # peak, a high-water mark, at the bound (within a 2 MiB huge page whose
    # charge the bound refused) and never past it, and its kill counted.
    peak = sampler.group_peak()
    events = sampler.last_events()
    expect(peak is not None and bound - 2 * MIB <= peak <= bound,
           f"detection: the group's peak {mib(peak)} ({peak} bytes{', the bound exactly' if peak == bound else ''}) reached "
           "the bound and never passed it", sampler.samples[-5:])
    expect(events.get("oom", 0) >= 1 and events.get("oom_kill", 0) >= 1,
           f"detection: the group's own counters count the kill ({events})", sampler.samples[-5:])

    # Durable settlement: the service reported the runner's exit holding the
    # parent's attempt and every child's, ended at its own bound.
    expect(len(exits) == 1 and exits[0]["args"]["runner"] == runner["runner"] and exits[0]["report"]["service"] == SERVICE
           and exits[0]["answered"] == "ok" and set(exits[0]["attempts"]) == attempts
           and len(exits[0]["attempts"]) == len(attempts) and exits[0]["args"].get("memory") == "cap",
           f"settlement: the service reported runner {runner['runner']}'s exit once, {exits[0]['at'] - ending['let_at']:.2f} s "
           f"after child {n_last} was let, holding the parent's attempt and its {count} children's, ended at its own "
           "memory bound", {"exits": exits, "attempts": sorted(attempts)})
    wait_until(lambda: stack.runners()["busy"] == 1 and stack.runners()["tainted"] == 0, 10,
               "the parent's runner to leave the pool, the sibling alone busy")
    expect(not attempts & set(stack.attempts()), "settlement: the service holds none of the parent's attempts", stack.attempts())

    # OS cleanup.
    expect(stack.uid_processes(runner["uid"]) == [], f"cleanup: no process of uid {runner['uid']} remains", stack.processes())
    expect(os.path.basename(runner["home"]) not in stack.homes(), f"cleanup: its home {runner['home']} is scrubbed", stack.homes())
    expect(read_group(stack, runner["uid"]) is None, f"cleanup: its group {group(runner['uid'])} is gone")
    settled = {}
    wait_until(lambda: fresh_runners_booted(stack, settled, busy=1), BOOT_S, "the pool to settle", interval=0.25)
    after = container_memory(stack)
    expect(after["current"] <= before["current"] + 32 * MIB,
           f"cleanup: the container's memory returned: {mib(before['current'])} before, {mib(sampler.container_peak())} at its peak, "
           f"{mib(after['current'])} after", [before, after])
    expect(role_identity(stack) == role_before and stack.container_state()["restarts"] == state_before["restarts"],
           "cleanup: the runtime role and the container were not touched", [role_before, role_identity(stack)])
    # Docker reads the flag from the container's memory.events, which counts
    # a kill in any group below it: a runner ended at its own bound sets it
    # though the container's limit and its release were never touched.
    print(f"Docker's OOMKilled flag for the container: {flag_before} before the children took their memory, "
          f"{oom_killed_flag(stack)} after", flush=True)

    # The sibling kept its process, and its group, which took nothing of the
    # parent's children, and completes. The group is read while the sibling
    # still holds its runner: once it completes, its runner is idle and
    # retired after the service's idle time, which may be shorter than the
    # read.
    expect(stack.runner_process(sibling_runner["runner"]) is not None
           and stack.runner_process(sibling_runner["runner"])["pid"] == sibling_runner["pid"],
           "the sibling's runner kept its process through the parent's runner's end", stack.runner_processes())
    sibling_group = read_group(stack, sibling_runner["uid"])
    expect(sibling_group is not None and sibling_group["peak"] < bound,
           f"the sibling's group peaked at {mib(sibling_group and sibling_group['peak'])}, under its bound", sibling_group)
    release_sibling.set()
    complete = terminal(plane, sibling["execution_id"], BOOT_S)
    expect(complete["op"] == "complete" and complete["args"]["outcome"]["output"] == "alive",
           "the sibling completed", complete)

    # The uid, next given to a runner, holds nothing of the ended one.
    reused = reuse_uid(stack, plane, runner)
    expect(reused["runner"] != runner["runner"] and reused["home"] != runner["home"],
           f"the uid {runner['uid']} was given to a new runner ({reused['runner']}) with a home of its own", [runner, reused])
    expect(reused["group"]["max"] == str(bound) and reused["group"]["peak"] < bound // 2 and reused["group"]["events"]["oom_kill"] == 0,
           f"its group is its own: bound {reused['group']['max']}, peak {mib(reused['group']['peak'])}, no kill counted",
           reused["group"])
    expect([r for r in plane.seen() if r.get("runner") == runner["runner"] and r["at"] > gone] == []
           and all(r["runner"] != runner["runner"] for r in plane.seen("attach") if r["execution_id"] != parent["execution_id"]),
           "the ended runner made no host call after its end, and no later attach presented it")


def fresh_runners_booted(stack, first_seen, settle_s=4.0, busy=0):
    """Whether the pool holds its fresh runners, each booted for `settle_s`, and `busy` busy ones."""
    now = time.monotonic()
    live = {r["runner"] for r in stack.runner_processes()}
    for runner in live:
        first_seen.setdefault(runner, now)
    counts = stack.runners()
    booted = [r for r in live if now - first_seen[r] >= settle_s]
    return (counts["busy"] == busy and counts["fresh"] >= imagesuite.FLOOR_RUNNERS
            and len(booted) >= imagesuite.FLOOR_RUNNERS + busy)


def reuse_uid(stack, plane, hostile, tries=POOL_LAST - POOL_FIRST + 5):
    """Runs subtrees of new athanors until a runner is given the hostile runner's uid; that runner, its home and group.

    The keeper gives the uid free longest, so a retired uid comes back once every other uid of the pool has been given:
    the subtrees are bounded by the image's whole range, and end at the reuse."""
    for n in range(tries):
        for process in stack.runner_processes():
            if process["uid"] == hostile["uid"]:
                return {**process, "group": wait_until(lambda: read_group(stack, process["uid"]), 10, "the new runner's group")}
        attempt = mint(plane, stack, ECHO_REF, wasm(ECHO), echo(f"cycle {n}"), f"ath_mem_cycle_{n}", 30_000)
        expect(stack.start(attempt)[1] == {"v": 5, "ok": True}, f"a subtree of another athanor starts ({n + 1})")
        terminal(plane, attempt["execution_id"], BOOT_S)
        time.sleep(stack.idle_ttl_ms / 1000 + 0.5)
    sys.exit(f"FAIL: uid {hostile['uid']} was not given to a runner again within {tries} subtrees")


# ---------------------------------------------------------------------------
# No writable cgroup
# ---------------------------------------------------------------------------


def test_bound_unavailable(image, plane):
    """Without writable-cgroups=true cyfr-locus refuses its boot, since no role's group can be made: no runner
    process ever starts, and the container restart-loops."""
    stack = Stack("cyfr-locus-runtime-unbounded", image, plane, writable_cgroups=False)
    try:
        stack.known()
        stack.compose("up", "--detach", "--no-build", "--force-recreate", COMPOSE_SERVICE)
        stack.container = stack.compose("ps", "--all", "--quiet", COMPOSE_SERVICE).stdout.strip()
        text = imagesuite.refused_unbounded(stack.container, stack.logs)
        expect(imagesuite.NO_GROUPS in text,
               "cyfr-locus refuses its boot without a writable cgroup, naming what it could not make, and runs no runner",
               text[-2000:])
    finally:
        stack.down()


# ---------------------------------------------------------------------------
# The measurement
# ---------------------------------------------------------------------------


def semver(version):
    """A shipped version's order: its major, minor and patch numbers, as numbers (1.10.0 after 1.9.0)."""
    return tuple(int(part) for part in version.split("-", 1)[0].split("+", 1)[0].split("."))


def seed(name):
    """The newest shipped version of reagent `name`, with its manifest and a stand-in value for each field its runner
    is handed: a need with an `attach` rule is CYFR's to attach, and its runner is handed nothing for it."""
    base = os.path.join(SEED, name)
    version = max(os.listdir(base), key=semver)
    with open(os.path.join(base, version, "cyfr-manifest.json")) as f:
        manifest = json.load(f)
    fields = [field for need in (manifest.get("needs") or {}).values()
              if isinstance(need, dict) and "attach" not in need for field in need.get("fields", [])]
    return {"ref": f"r:local.{name}:{version}", "name": name, "manifest": manifest,
            "wasm": wasm(os.path.join(base, version, "reagent.wasm")), "secrets": {f: "sk-memory-measure" for f in fields}}


def model_reagents():
    """Each shipped reagent whose manifest gives an example of the model interface's `chat`, with the model that
    example asks for."""
    out = []
    for name in sorted(os.listdir(SEED)):
        reagent = seed(name)
        examples = (reagent["manifest"].get("examples") or {}).get(f"{CHAT}#chat")
        if examples:
            out.append((reagent, examples[0]["args"]["request"]["model"]))
    return out


def chat_request(model):
    """`chat` of a model turn with a long thread, tool calls and their results, and an image: some 600 KB of input,
    in the interface's JSON form."""
    notes = ("The athanor's notes, read back in full so the model sees every line of them. " * 64)[:4_000]
    image = base64.b64encode(os.urandom(150_000)).decode()
    messages = []
    for i in range(50):
        messages.append({"role": "user", "content": [{"text": f"Note {i}: {notes}"}]})
        messages.append({"role": "assistant", "content": [
            {"text": "Reading it."},
            {"tool-call": {"id": f"call_{i}", "name": "files.read", "arguments": json.dumps({"path": f"notes/{i}.txt"})}}]})
        messages.append({"role": "tool", "content": [
            {"tool-result": {"tool-call-id": f"call_{i}", "name": "files.read", "content": notes, "is-error": False}}]})
    messages.append({"role": "user", "content": [{"text": "And this?"},
                                                 {"image": {"media-type": "image/png", "data": image}}]})
    parameters = json.dumps({"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]})
    tools = [{"name": f"tool_{i}", "description": "A tool the athanor offers. " * 8, "parameters": parameters}
             for i in range(40)]
    return {"function": f"{CHAT}#chat", "args": {"request": {
        "model": model, "system": "You are the athanor's assistant. " * 20, "messages": messages, "tools": tools,
        "max-tokens": 4096}}}


def fixture_request():
    """`chat` of the chat fixture streaming 1,000 deltas of 300 bytes, then answering 600 KB of text."""
    script = {"steps": [{
        "emit": [{"$repeat": 1000, "event": {"type": "text.delta", "text": {"$fill": "streamed ", "bytes": 300}}}],
        "answer": {"model": "chat-fixture", "content": [{"text": {"$fill": "answered ", "bytes": 600_000}}],
                   "stop-reason": "end-turn",
                   "usage": {"input-tokens": 1000, "output-tokens": 150_000, "cache-read-tokens": 0,
                             "cache-write-tokens": 0}}}]}
    text = "```chat-fixture\n" + json.dumps(script) + "\n```"
    return {"function": f"{CHAT}#chat", "args": {"request": {
        "model": "chat-fixture", "messages": [{"role": "user", "content": [{"text": text}]}]}}}


def bound_authority(ref, tasks, memory_bytes=64 * MIB):
    """An authority bound to `ref` whose node allows `tasks` concurrent children and `memory_bytes` of linear memory,
    as an assignment carries it."""
    name = ref.rsplit(":", 1)[0]
    return {
        "activation": {}, "budget": {"id": "bgt_AAAAAAAAAAHKmY6r"}, "chain": [], "cursor": {"bound": name}, "depth": 0,
        "policy": {"canonical": "jcs-1", "nodes": {name: {"limits": {
            "timeout": "5m", "max_memory_bytes": memory_bytes, "max_request_size": 1_048_576,
            "max_response_size": 5_242_880, "max_concurrent_tasks": tasks, "rate_limit": {"requests": 100, "window": "1m"}},
            "edges": {}}}},
    }


def workloads():
    """Each measured run: its label, its reagent and its call document."""
    echo_reagent = {"ref": ECHO_REF, "wasm": wasm(ECHO), "secrets": {}}
    fixture = {"ref": CHAT_FIXTURE_REF, "wasm": wasm(CHAT_FIXTURE), "secrets": {"FIXTURE_API_KEY": "sk-fixture"}}
    out = [("reagent echo", echo_reagent, echo("x" * 1_000))]
    for reagent, model in model_reagents():
        defaults = {"defaults": reagent["manifest"]["defaults"]} if "defaults" in reagent["manifest"] else {}
        out.append((f"{reagent['name']} chat", reagent, {**chat_request(model), **defaults}))
    out.append(("chat fixture: 1,000 deltas, 600 KB answer", fixture, fixture_request()))
    out.append(("http fetch", seed("http"), {"function": "api#fetch", "args": {"url": "https://example.com/"}}))
    out.append(("files list", seed("files"), {"function": "api#list", "args": {"path": "data/"}}))
    embedder = {"ref": EMBEDDER_REF, "wasm": wasm(EMBEDDER), "secrets": {}, "libraries": EMBEDDER_LIBRARIES}
    out.append(("embedder fill: two libraries, three memories to the node's bound", embedder, fill_all()))
    return out


def run_workload(stack, plane, label, reagent, document, athanor):
    attempt = mint(plane, stack, reagent["ref"], reagent["wasm"], document, athanor, 120_000, secrets=reagent["secrets"],
                   libraries=reagent.get("libraries", 0))
    code, answer = stack.start(attempt)
    expect(code == 200 and answer == {"v": 5, "ok": True}, f"{label}: starts", answer)
    runner = attached_runner(stack, plane, attempt)
    closed = terminal(plane, attempt["execution_id"], 180)
    measured = read_group(stack, runner["uid"])
    outcome = closed["args"].get("outcome", {})
    summary = "completed" if closed["op"] == "complete" else f"failed: {str(outcome.get('error'))[:120]}"
    return runner, measured, summary


def measure(image, rounds):
    results = {}
    keeper_peaks = []
    for n in range(rounds):
        plane = ControlPlane(secrets.token_bytes(32), SERVICE).serve()
        stack = Stack("cyfr-locus-runtime-memory-measure", image, plane, idle_ttl_ms=3_000)
        try:
            stack.up()
            settled = {}
            wait_until(lambda: fresh_runners_booted(stack, settled, settle_s=8.0), BOOT_S, "the fresh runners to boot", interval=0.5)
            live = stack.runner_processes()
            fresh = [read_group(stack, r["uid"]) for r in live]
            results.setdefault("a fresh runner that ran nothing", []).extend(g["peak"] for g in fresh if g)
            print(f"round {n + 1}: bound {fresh[0]['max'] if fresh and fresh[0] else '?'}; fresh runners peaked at "
                  f"{[mib(g['peak']) for g in fresh if g]}; one holds now {brief_stat(group_stat(stack, live[0]['uid']))}",
                  flush=True)
            for i, (label, reagent, document) in enumerate(workloads()):
                runner, group_, summary = run_workload(stack, plane, label, reagent, document, f"ath_measure_{n}_{i}")
                results.setdefault(label, []).append(group_["peak"])
                print(f"round {n + 1}: {label}: runner {runner['runner']} peaked at {mib(group_['peak'])} "
                      f"({group_['peak']} bytes; {summary}); it holds now {brief_stat(group_stat(stack, runner['uid']))}",
                      flush=True)
                # The idle runner retires, so the pool's uids are never exhausted.
                time.sleep(stack.idle_ttl_ms / 1000 + 0.5)
            athanor = f"ath_measure_{n}_all"
            runners = set()
            for label, reagent, document in workloads():
                runner, group_, _summary = run_workload(stack, plane, label, reagent, document, athanor)
                runners.add(runner["runner"])
            label = "one runner of one athanor running all of them in turn"
            results.setdefault(label, []).append(group_["peak"])
            print(f"round {n + 1}: {label}: {len(runners)} runner(s), peaked at {mib(group_['peak'])} ({group_['peak']} bytes)", flush=True)
            keeper = keeper_group(stack)
            keeper_peaks.append(keeper["peak"])
            print(f"round {n + 1}: the keeper group (cyfr-locus and the service) peaked at {mib(keeper['peak'])}", flush=True)
        finally:
            stack.down()
            plane.stop()
    print("--- runner peaks (memory.peak of the runner's own group), over every round")
    for label, peaks in results.items():
        print(f"{label}: {', '.join(mib(p) for p in peaks)} (max {max(peaks)} bytes)")
    largest = max(max(p) for p in results.values())
    least = imagesuite.LEAST_CAP_BYTES["runner"]
    print(f"largest runner peak {largest} bytes ({mib(largest)}), beside a runner's least bound of {least} bytes "
          f"({mib(least)}); the keeper group peaked at {', '.join(mib(p) for p in keeper_peaks)}")


def test_pool_report(stack, plane):
    """The runtime's report to its home holds a runner's counters alone, the floor's runner counted with time
    measured."""
    def floor_counted():
        _boot, counters = imagesuite.pool_reports(plane.pool, "runtime")
        return [c for c in counters if c["kind"] == "warm" and "athanor" not in c and c["measured_ms"] > 0
                and c["bytes"] > 0]

    counted = wait_until(floor_counted, 30, "the warm floor's runner is counted with time measured", interval=0.5)
    expect(all(c["mib_ms"] > 0 and c["peak_bytes"] >= c["bytes"] for c in counted),
           "a counted runner's MiB-milliseconds and peak follow its readings", counted)
    boot, _ = imagesuite.pool_reports(plane.pool, "runtime")
    again, _ = imagesuite.pool_reports(plane.pool, "runtime")
    expect(boot == again, "the keeper's boot is the same from one report to the next", [boot, again])
    print("ok: the runtime reports its runners alone to its home, each once", flush=True)


def main(image, cases, rounds):
    if run("docker", "image", "inspect", image, check=False).returncode != 0:
        sys.exit(f"FAIL: prerequisite missing: the image {image} is not built")
    if rounds:
        measure(image, rounds)
        return
    prerequisites()
    plane = ControlPlane(secrets.token_bytes(32), SERVICE).serve()
    try:
        for case in cases:
            if case == "bound":
                stack = Stack("cyfr-locus-runtime-memory", image, plane, idle_ttl_ms=1_000, work_bytes=WORK)
                try:
                    stack.up()
                    test_runner_bound(stack, plane)
                finally:
                    stack.down()
            elif case == "pool":
                stack = Stack("cyfr-locus-runtime-pool", image, plane)
                try:
                    stack.up()
                    test_pool_report(stack, plane)
                finally:
                    stack.down()
            elif case == "unavailable":
                test_bound_unavailable(image, plane)
            else:
                sys.exit(f"unknown case {case}\n{__doc__}")
    finally:
        plane.stop()


if __name__ == "__main__":
    arguments = sys.argv[1:]
    rounds = 0
    if "--measure" in arguments:
        at = arguments.index("--measure")
        rounds = int(arguments[at + 1]) if at + 1 < len(arguments) and arguments[at + 1].isdigit() else 3
        arguments = arguments[:at] + arguments[at + 1 + (1 if at + 1 < len(arguments) and arguments[at + 1].isdigit() else 0):]
    if not arguments:
        sys.exit(__doc__)
    main(arguments[0], arguments[1:] or ["bound", "pool", "unavailable"], rounds)
