#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Every program's process in the backends image is held to its memory bound, alone.

Run as docker-compose.yml's locus service, driven only by requests
signed as CYFR signs them (harness.py). The keeper bounds every session at
half of the pool's work, never under a session's least bound; the suite
makes the work twice that least and two sessions' relays, beside what the
runtime's warm floor keeps of it, on this machine (`WORK`, through the reserve compose reads), so a
session's bound is half of that, and no setting names a bound:

- Every session's process runs in a cgroup of its own whose memory.max is
  that bound, inside the pool's rest.
- A process that holds less than its bound answers.
- A process that reaches past its bound is ended there by the kernel: its
  session ends before it answers, saying its own cap ended it
  (`ended_by: cap`), its status counts the crash and names
  the kill, and the next call starts the program again under a new
  process, initialized afresh; nothing of its uid outlives the kill but
  what the new start started.
- Its sibling, another owner's program, runs on untouched, and the service
  answers throughout.

A session is refused for room by the pool alone, in a service started
afresh at the same work: two athanors' sessions each hold most of half the
work, read by the keeper past their allowance's time. A start of each
athanor then waits the room's wait and is refused `capacity` with `held`:
its own athanor's holder by its row, the other's only in `others_bytes`,
no name of it anywhere in the answer. Once the first athanor's holder is
released, its next start is served. Meanwhile the backends role's report
on the pool wire holds a program's or a terminal's
counters alone, each once: each holder under its athanor and row, holding
what it holds, its time measured; a request signed with the pool key the
same home has at the builds service is refused.

And the service's own memory has a bound, in a service started afresh:

- As many sessions as it admits, up to its pool's uids, open silent, and
  the group it runs in (the keeper's, `keeper`) peaks at its idle figure.
  Then all but one write 8 MiB of lines each that nobody reads, while one
  is read as it comes. The group's peak stays within its idle peak and the
  allowance `allowance()` computes from the figures the Go role has, as
  harness.py reads them: what
  its counts let it hold and the two keeper frames it has of each session's
  spawn at a time, which Go's collector may let grow to GO_HEAP_GROWTH
  times before it collects, that much again of freed heap not yet given
  back, the kernel's queue of each spawn's relay and BACKENDS_SLACK,
  measured; the suite prints the peak beside the allowance whether it
  holds or not. The kernel kills nothing in the container,
  every session runs on, the service answers health and renewals
  throughout, the session read as it comes loses no line, and each unread
  session kept its newest lines, whole and in order, its oldest dropped and
  counted, within the unread bound together.
- A person stops a program while it floods, deaf to the stop's SIGTERM, so
  it writes through the stop grace until it is killed: once with its
  session taking as it comes, once with the session slow, masking every
  line against many credentials. In a service started afresh each time,
  the stop is answered, nothing of the program outlives it, the kernel
  kills nothing, and the service leaf's peak stays within its idle peak and
  the allowance of one session, printed beside it.

Prerequisites: harness.py's. Usage: tests/locus-backends-image/memory.py IMAGE
"""

import os
import sys
import threading
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import (  # noqa: E402
    BOUNDS, POOL_FIRST, POOL_LAST, RELEASE, ROLE, VERSION, Stack, eventually, expect, health, owner_of, probe,
    require_docker, wait_healthy,
)
import imagesuite  # noqa: E402

# The pool's work of the bound case: twice a session's least bound and its
# relay, beside what the warm floor keeps, which no session has. A session's bound is half
# of the work. The hog's session and its sibling's are charged their allowance
# (the least) and its relay together for their first seconds, which is all but the floor's:
# a session opened beside them waits for room until an allowance's time has
# passed, within the keeper's wait.
WORK = 2 * (imagesuite.LEAST_CAP_BYTES["session"] + imagesuite.RELAY_BYTES) + imagesuite.FLOOR_BYTES
BOUND = imagesuite.cap_bytes("program", WORK)
HOG, SIBLING = owner_of("hog"), owner_of("sibling")

MIB = 1024 * 1024
# The backends role's own memory and the figures every role shares, by the
# role table: what the service keeps unread over every session, answers at
# once and holds of what it is asked, and what each spawn holds beside them; and
# the most one session keeps unread, by the wire's bounds.
MEMORY, SHARED = ROLE["memory"], RELEASE["memory"]
UNREAD_BOUND = MEMORY["unread"]
ANSWERING_BOUND = MEMORY["answering"]
BODIES_BOUND = MEMORY["bodies"]
# How many ask the service at once here: the case itself, and the one that asks
# after its health and its owners throughout (`Answering`).
ASKING = 2
SESSION_UNREAD = BOUNDS["max_buffer_bytes"]
# The role sets no GOGC and no memory limit, so under Go's default its heap
# may grow to twice what is live before a collection.
GO_HEAP_GROWTH = 2
# Measured, not derived: how far a working role's rise over idle passed
# GO_HEAP_GROWTH times what it holds, that much freed and the queues. None
# did: ten rounds on this tree's image on the verification host
# (2026-12-01) rose 223.5 to 264.2 MB in the flood, 89% of that line, and
# 58.1 to 81.4 MB in a stop, 76% of its; GitHub's runners read the flood
# alike (256.9 and 259.8 MB on the two runs of the pull request that set
# it). The slack lifts the flood's line a quarter above its highest
# reading here. A
# role that kept every line it buffered rose 832.6 to 869.2 MB in the flood
# and 1,582 to 1,781 MB in a stop, in three rounds, each past its line. The
# readings are in the pull request that set it.
BACKENDS_SLACK = 32 * MIB
# A flood's line: 992 bytes and its newline, which the service charges 1,024
# with its framing, so 8,192 of them leave a session's 8 MiB unread.
FLOOD_TEXT = 992
FLOOD_LINES = 8192
LINE_CHARGE = FLOOD_TEXT + 32
# The most sessions the service runs at once: its pool's uids. An owner
# holds at most 16 (the wire's max_sessions), so two hold them.
SESSIONS = POOL_LAST - POOL_FIRST + 1
FLOODED = [owner_of("flood-a"), owner_of("flood-b")]
ROUND = 64
# A program holding this many credentials has each line it writes masked
# against every one of them, so its session takes its output about twenty
# times slower than one holding none.
CREDENTIALS = 200


def held(spawns):
    """What the role's counts let it hold with `spawns` sessions open.

    The unread count, no more than each session's own bound together; the
    answering count; the count of what its requests say, no more than
    those who ask at once here say together, none of it more than a control
    message; and two keeper frames of each session's spawn, the one that
    comes and the one its session has not done with.
    """
    return (min(UNREAD_BOUND, spawns * SESSION_UNREAD) + ANSWERING_BOUND
            + min(BODIES_BOUND, ASKING * BOUNDS["max_control_bytes"]) + spawns * SHARED["keeper_read_bytes"])


def allowance(spawns):
    """What the flood may raise the service's group by, over its idle peak, with `spawns` sessions open.

    What the role holds (`held()`), which its heap may grow to
    GO_HEAP_GROWTH times before a collection; as much again of freed heap,
    the lines the flood drops and answers, not yet given back by Go's
    scavenger; the kernel's queue of each spawn's relay; and BACKENDS_SLACK,
    measured, above that. No session writes stderr or an unfinished line,
    and what the service writes its sessions is a line at a time.

    The line catches a role that holds more than its counts let it: one
    that kept every line it buffered rose 832.6 to 869.2 MB in the flood,
    past the line in every round. A role whose unread count did not hold
    its bound need not cross it (32 sessions' 8 MiB is 268,435,456 bytes,
    below the line); the flood's own check of the unread bound, on the
    lines each session kept, refuses that role first. A memory limit or a
    lower GOGC set in the role needs this case measured again.
    """
    return ((GO_HEAP_GROWTH + 1) * held(spawns) + spawns * SHARED["relay_queue_bytes"]
            + BACKENDS_SLACK)


def role_pids(stack):
    """The pids of the backends role's process, cyfr-locus's own `role backends`."""
    return [p["pid"] for p in stack.processes() if imagesuite.self_role(p["cmd"], "backends")]


def cgroup_limit(stack, pid):
    """The memory.max of the cgroup `pid` runs in, and that cgroup's path, read as root in the container."""
    path = imagesuite.read_output(stack.exec(f"sed -n 's/^0:://p' /proc/{pid}/cgroup"), f"the cgroup of pid {pid}").strip()
    limit = imagesuite.read_output(stack.exec(f"cat /sys/fs/cgroup{path}/memory.max"), f"memory.max of the cgroup {path}").strip()
    return path, limit


# The backends role's leaf, its process and its relays, outside the pool's
# work, and the group over every backend's group, rest, which the keeper
# bounds at the pool's bound less the floor's, each from the cgroup root.
SERVICE_GROUP = imagesuite.service_leaf(ROLE).removeprefix(imagesuite.CGROUP + "/")
BOUND_GROUP = imagesuite.bound_group(ROLE).removeprefix(imagesuite.CGROUP + "/")


def container_limit(stack):
    """Rest's memory.max, the pool's bound every backend's bound must sit inside."""
    return imagesuite.read_output(stack.exec(f"cat /sys/fs/cgroup/{BOUND_GROUP}/memory.max"),
                                  "rest's memory.max").strip()


def bounds_each_program(stack):
    """Every program's process held to its bound, alone, its sibling and the service untouched."""
    stack.up(work_bytes=WORK)
    work = imagesuite.read_output(stack.exec(f"cat {imagesuite.CGROUP}/work/memory.max"), "work's memory.max").strip()
    expect(work == str(WORK), f"the pool's work is {WORK} bytes, so a session's bound is half of it, {BOUND}", work)
    c = stack.controller()
    expect(c.hello()[0] == 200, "the service is greeted")
    for owner in [HOG, SIBLING]:
        status, answer, _ = c.sync(owner, [probe()])
        expect(status == 200, f"{owner['athanor']} is synced", answer)
        c.running(owner)

    hog, sibling = c.tool(HOG, "probe__whoami"), c.tool(SIBLING, "probe__whoami")
    container = container_limit(stack)
    hogged = stack.outside(hog)
    for name, who in [("hog", hog), ("sibling", sibling)]:
        path, limit = cgroup_limit(stack, stack.outside(who)["pid"])
        expect(path not in ("", "/") and limit == str(BOUND),
               f"the {name} backend runs in a cgroup of its own bounded at {BOUND} bytes", [path, limit])
    expect(container.isdigit() and int(container) > BOUND,
           "the bound sits inside the pool's rest", container)

    held = c.tool(HOG, "probe__hog", {"bytes": BOUND // 4})
    expect(held == {"held": BOUND // 4}, "a backend below its bound answers", held)

    client = c.mcp(HOG, "probe")
    status, answer = c.call(HOG, "probe__hog", {"bytes": BOUND * 2})
    expect(status == 200 and answer.get("ended") == "before_answer" and answer.get("ended_by") == "cap",
           "a call past the bound ends the session before the program answers, ended by its own cap", answer)
    eventually(lambda: not any(p["pid"] == hogged["pid"] for p in stack.processes()),
               "the kernel to end the process at its bound")

    crashed = eventually(lambda: (lambda p: p if p["restarts"] >= 1 and p["sessions"] == 0 else None)(
        c.program(HOG)), "the kill to be reported")
    expect(crashed["status"] == "idle" and "SIGKILL" in (crashed.get("error") or ""),
           "the program's status counts the crash, names the kill and runs nothing", crashed)
    initialized = client.initializations
    again = c.tool(HOG, "probe__whoami")
    # A pid namespace's number may be the ended one's again: the container's
    # numbering tells the two processes apart.
    restarted = stack.outside(again)
    expect(restarted and restarted["pid"] != hogged["pid"] and client.initializations == initialized + 1
           and client.resumed is False, "the next call starts the program again under a new process, initialized afresh", again)
    expect(c.program(HOG)["status"] == "running", "the program runs again")
    expect(cgroup_limit(stack, restarted["pid"])[1] == str(BOUND), "the restarted process is bounded again")
    # One reading of the process table holds both: the restarted process listed under its uid, so an absence in it
    # is one it could show, and the leftover of the killed process's uid.
    listed = stack.processes()
    expect(any(p["pid"] == restarted["pid"] and again["uid"] in p["uids"] for p in listed),
           "the restarted process is listed under its uid", listed)
    leftover = [p for p in listed if hog["uid"] in p["uids"] and (hog["uid"] != again["uid"] or p["pid"] == hogged["pid"])]
    expect(not leftover, "nothing of the killed process's uid outlives it but what the restart started", leftover)

    expect(c.tool(SIBLING, "probe__whoami")["pid"] == sibling["pid"], "the sibling runs on untouched")

    wait_healthy(stack.base)
    expect(c.renew([{**HOG}, {**SIBLING}])[0] == 200, "the service answers throughout")


def group_memory(stack, group=SERVICE_GROUP):
    """A cgroup's memory.current, memory.peak and the oom and oom_kill counts of its memory.events, each read or failed."""
    def value(name):
        text = imagesuite.read_output(stack.exec(f"cat /sys/fs/cgroup/{group}/{name}"), f"{group}/{name}").strip()
        if not text.isdigit():
            sys.exit(f"FAIL: {group}/{name} reads {text!r}, no count of bytes")
        return int(text)

    events = imagesuite.read_counters(stack.exec(f"cat /sys/fs/cgroup/{group}/memory.events"), ("oom", "oom_kill"),
                                      f"{group}/memory.events")
    return {"current": value("memory.current"), "peak": value("memory.peak"), "events": events}


def flood_command(text_bytes, lines):
    """A program that waits for one line, then writes `lines` lines of `text_bytes` bytes and stays."""
    return f'read go && yes "$(printf \'%0{text_bytes}d\' 0)" | head -n {lines}; exec sleep 3600'


def endless_flood_command(text_bytes):
    """A program that waits for one line, then writes lines of `text_bytes` bytes until it is killed, deaf to SIGTERM."""
    return f'trap "" TERM; read go && exec yes "$(printf \'%0{text_bytes}d\' 0)"'


def kept(answer, lines, text_bytes):
    """What an unread session kept, read from `answer` with `after` 0: (dropped, kept), or None until its last line is in.

    The lines it kept must be its newest, whole and in order, every one before
    them counted in `dropped`; anything else fails the suite.
    """
    seqs = [line["seq"] for line in answer["lines"]]
    if not seqs or seqs[-1] < lines:
        return None
    dropped = answer["dropped"]
    expect(seqs == list(range(dropped + 1, lines + 1)) and
           all(line["text"] == "0" * text_bytes for line in answer["lines"]),
           f"an unread session kept its newest lines whole and in order, its {dropped} oldest dropped and counted",
           {"dropped": dropped, "first": seqs[0], "last": seqs[-1], "count": len(seqs)})
    return dropped, len(seqs)


class Answering(threading.Thread):
    """Asks the service's health and renews the flooded owners until stopped, keeping every failure."""

    def __init__(self, base, controller):
        super().__init__(daemon=True)
        self.base, self.controller = base, controller
        self.stopped = threading.Event()
        self.failures = []
        self.asked = 0

    def run(self):
        renewed = 0.0
        while not self.stopped.is_set():
            try:
                status, answer = health(self.base)
                if status != 200:
                    self.failures.append(("health", status, answer))
                if time.monotonic() - renewed > 5:
                    status, answer, _boot = self.controller.renew([dict(o) for o in FLOODED], lease_ms=60_000)
                    if status != 200:
                        self.failures.append(("renew", status, answer))
                    renewed = time.monotonic()
                self.asked += 1
            except OSError as error:
                self.failures.append(("unanswered", repr(error)))
            except Exception as error:  # an answer of another shape is kept, never a thread that ends unseen
                self.failures.append(("raised", repr(error)))
            self.stopped.wait(0.2)


def read_round(c, owner, session, after, round_number):
    """One round of the session read as it comes: ROUND lines sent and read back, every answer telling no drop.

    Answers the last sequence number read; any refusal, drop or line out of
    place fails the suite.
    """
    sent = [f"{round_number}:{i}:".ljust(FLOOD_TEXT, "r") for i in range(ROUND)]
    status, answer = c.send(owner, session, sent)
    if status != 200 or answer["status"] != "running":
        sys.exit(f"FAIL: the session read as it comes refused its lines in round {round_number}: {status} {answer}")
    read = []
    deadline = time.monotonic() + 30
    while len(read) < ROUND:
        status, answer = c.recv(owner, session, after, 5_000)
        if status != 200 or answer["dropped"] != 0:
            told = answer if status != 200 else {k: v for k, v in answer.items() if k != "lines"}
            sys.exit(f"FAIL: the session read as it comes lost lines or was refused in round {round_number}: "
                     f"{status} {told}")
        read += [line["text"] for line in answer["lines"]]
        after = answer["lines"][-1]["seq"] if answer["lines"] else after
        if time.monotonic() > deadline:
            sys.exit(f"FAIL: the session read as it comes answered {len(read)} of {ROUND} lines in 30 s")
    if read != sent:
        sys.exit(f"FAIL: the session read as it comes answered other lines than it was sent in round {round_number}")
    return after


def bounds_the_service(stack):
    """The service's own memory, with as many sessions as it admits leaving 8 MiB each unread."""
    stack.up()
    c = stack.controller()
    expect(c.hello()[0] == 200, "a fresh service is greeted")
    programs = [{"name": "flood", "command": flood_command(FLOOD_TEXT, FLOOD_LINES), "env": {}},
                {"name": "echo", "command": "exec cat", "env": {}}]
    for owner in FLOODED:
        status, answer, _ = c.sync(owner, programs, lease_ms=60_000)
        expect(status == 200, f"{owner['athanor']} is synced", answer)

    answering = Answering(stack.base, c)
    answering.start()
    try:
        status, answer = c.open(FLOODED[0], "echo", key="read")
        expect(status == 200, "the session read as it comes is open", answer)
        reader = answer["session"]
        floods = []
        for index in range(SESSIONS - 1):
            owner = FLOODED[(index + 1) // 16]
            status, answer = c.open(owner, "flood", key=f"flood-{index}")
            if status != 200:
                print(f"the service admits {len(floods) + 1} sessions: the next open is answered {status} {answer}")
                break
            floods.append((owner, answer["session"]))
        expect(len(floods) * FLOOD_LINES * LINE_CHARGE > 2 * UNREAD_BOUND,
               f"{len(floods)} unread sessions of 8 MiB each are more than twice the unread bound", len(floods))

        role = role_pids(stack)
        idle = group_memory(stack)
        allowed = allowance(len(floods) + 1)
        print(f"idle with {len(floods) + 1} silent sessions: the service leaf holds {idle['current'] // MIB} MiB, "
              f"its peak {idle['peak'] // MIB} MiB; the bound is that peak and {allowed // MIB} MiB "
              f"({allowed} bytes)")

        for owner, session in floods:
            status, answer = c.send(owner, session, ["go"])
            expect(status == 200 and answer["status"] == "running", "an unread session starts writing", answer)

        # The session read as it comes is read while the others write, and on
        # after every one has written all its lines and waits (its program's
        # last command), each of its rounds pushing the count past its bound
        # for the one holding most to drop.
        after, rounds = 0, 0
        deadline = time.monotonic() + 300
        while True:
            after = read_round(c, FLOODED[0], reader, after, rounds)
            rounds += 1
            waiting = [p for p in stack.pool_processes() if p["cmd"].startswith("sleep 3600")]
            if len(waiting) == len(floods) and rounds >= 8:
                break
            if time.monotonic() > deadline:
                sys.exit(f"FAIL: {len(floods) - len(waiting)} unread sessions still write after 300 s")
        after = read_round(c, FLOODED[0], reader, after, rounds)

        def settled():
            reads = []
            for owner, session in floods:
                status, answer = c.recv(owner, session, 0, 0)
                expect(status == 200 and answer["running"], "an unread session runs on and is answered", status)
                held = kept(answer, FLOOD_LINES, FLOOD_TEXT)
                if held is None:
                    return None
                reads.append(held)
            return reads if sum(k for _d, k in reads) * LINE_CHARGE <= UNREAD_BOUND else None

        reads = eventually(settled, "every unread session's lines to be in and the unread bound to hold", 60)
    finally:
        answering.stopped.set()
        answering.join()

    after_flood = group_memory(stack)
    container = imagesuite.read_counters(stack.exec(f"cat /sys/fs/cgroup/{BOUND_GROUP}/memory.events"), ("oom", "oom_kill"),
                                         "rest's memory.events")
    unread = sum(k for _d, k in reads) * LINE_CHARGE
    print(f"{len(floods)} unread sessions of {FLOOD_LINES * LINE_CHARGE // MIB} MiB: they keep {unread // MIB} MiB "
          f"together, {sum(d for d, _k in reads)} lines dropped; the service leaf holds "
          f"{after_flood['current'] // MIB} MiB, its peak {after_flood['peak'] // MIB} MiB "
          f"({(after_flood['peak'] - idle['peak']) // MIB} MiB past idle, {after_flood['peak'] - idle['peak']} bytes, "
          f"of the {allowed} allowed: {GO_HEAP_GROWTH + 1} x {held(len(floods) + 1)} held (the unread and answering "
          f"counts, what it is asked and two keeper frames of each of {len(floods) + 1}) + {len(floods) + 1} x {SHARED['relay_queue_bytes']} relay "
          f"queues + {BACKENDS_SLACK} measured); keeper events {after_flood['events']}, "
          f"container events {container}; {answering.asked} health asks, {rounds + 1} rounds read as they came")

    expect(rounds >= 8, f"the session read as it comes answered every line of its {rounds + 1} rounds, in order")
    expect(all(dropped > 0 for dropped, _kept in reads), "every unread session dropped its oldest", reads)
    expect(after_flood["peak"] <= idle["peak"] + allowed,
           f"the service leaf's peak stays within its idle peak and {allowed // MIB} MiB",
           {"idle_peak": idle["peak"], "peak": after_flood["peak"], "allowance": allowed})
    expect(imagesuite.no_kills(after_flood["events"]) and imagesuite.no_kills(container),
           "the kernel killed nothing in the container", {"keeper": after_flood["events"], "container": container})
    expect(role and role_pids(stack) == role, "the service runs on, the same role process", role)
    expect(not answering.failures and answering.asked > 0,
           "the service answers health and renewals throughout", answering.failures[:5])


def stops_a_flood(stack, label, env):
    """A person stops a program while it floods, its session taking as it does with `env`'s values to mask.

    The service's group rises over its idle peak by no more than the
    allowance of one session.
    """
    stack.up()
    c = stack.controller()
    expect(c.hello()[0] == 200, "a fresh service is greeted")
    owner = owner_of("stop")
    program = {"name": "flood", "command": endless_flood_command(FLOOD_TEXT), "env": env}
    status, answer, _ = c.sync(owner, [program], lease_ms=60_000)
    expect(status == 200, f"{owner['athanor']} is synced", answer)
    status, answer = c.open(owner, "flood", key="flood")
    expect(status == 200, "the flooding session is open", answer)
    session = answer["session"]
    idle = group_memory(stack)
    allowed = allowance(1)
    status, answer = c.send(owner, session, ["go"])
    expect(status == 200 and answer["status"] == "running", "the session starts writing", answer)

    def dropping():
        status, answer = c.recv(owner, session, 0, 0)
        expect(status == 200, "the flooding session is answered", status)
        return answer["dropped"] or None

    eventually(dropping, "the session to take past its bound, dropping its oldest", 60)
    expect(any(p["cmd"].startswith("yes") for p in stack.pool_processes()),
           "the program still floods when its stop is asked")
    status, answer = c.close(owner, session)
    expect(status == 200 and answer.get("status") == "closed", "the stop is answered", [status, answer])
    eventually(lambda: not stack.pool_processes(), "nothing of the program to outlive its stop")

    after = group_memory(stack)
    container = imagesuite.read_counters(stack.exec(f"cat /sys/fs/cgroup/{BOUND_GROUP}/memory.events"), ("oom", "oom_kill"),
                                         "rest's memory.events")
    rise = after["peak"] - idle["peak"]
    print(f"a stop while the program floods, its session {label}: the service leaf's idle peak "
          f"{idle['peak'] // MIB} MiB, its peak {after['peak'] // MIB} MiB ({rise // MIB} MiB past idle, {rise} bytes, "
          f"of the {allowed} allowed for one session); keeper events {after['events']}, container events {container}")
    expect(rise <= allowed, f"the service leaf's peak stays within its idle peak and {allowed // MIB} MiB",
           {"idle_peak": idle["peak"], "peak": after["peak"], "allowance": allowed})
    expect(imagesuite.no_kills(after["events"]) and imagesuite.no_kills(container),
           "the kernel killed nothing in the container", {"keeper": after["events"], "container": container})
    wait_healthy(stack.base)


# The room case: what each holder holds, below a session's bound with its
# program's own memory beside it, so two of them leave less than a session's
# allowance of the work free; and the keeper's wait for room.
ROOM_HOLD = 288 * MIB
ROOM_WAIT_S = imagesuite.ROOM_WAIT_MS / 1000


def room_owner(athanor, row):
    return {"athanor": f"ath_room-{athanor}", "server": f"mcp_room-{athanor}{row}", "e": 1}


def utc_day():
    return time.strftime("%Y-%m-%d", time.gmtime())


def counted_once(counters, holder, days):
    """Whether `holder`'s program is counted once under its athanor and row on each day the report holds, those
    days among `days`, the UTC days the case's holding spans; the one of its counters that holds bytes holds what it
    holds, and it was measured on one of those days. The keeper counts per UTC day, and at a day's end moves a place's
    bytes to its counter of the new day, which is measured at its next reading (admission's
    TestADaysEndMovesEachPlacesBytesToTheNewDay): a case that crosses midnight reads two counters, and until that
    reading the new day's holds the bytes unmeasured."""
    counted = [c for c in counters if (c.get("athanor"), c.get("subject")) == (holder["athanor"], holder["server"])]
    on = [c["day"] for c in counted]
    holding = [c for c in counted if c["bytes"] > 0]
    return (len(on) == len(set(on)) and set(on) <= set(days) and all(c["kind"] == "program" for c in counted)
            and len(holding) == 1 and holding[0]["bytes"] >= ROOM_HOLD
            and holding[0]["peak_bytes"] >= holding[0]["bytes"] and any(c["measured_ms"] > 0 for c in counted))


def reports_its_programs(stack, holders, first_day):
    """The backends role's report holds its sessions' counters alone, each holder's under its athanor and row with
    what it holds, from `first_day`, the UTC day before the case's first session, to the day it is read; and the
    route refuses the other services' pool keys."""
    _boot, counters = imagesuite.pool_reports(imagesuite.pool_asks(stack.base, "backends", stack.home), "backends")
    days = {first_day, utc_day()}
    for holder in holders:
        expect(counted_once(counters, holder, days),
               f"{holder['server']}'s program is counted once under its athanor and row on each UTC day the case "
               "spans, holding what it holds",
               {"days": sorted(days), "counted": [c for c in counters if c.get("subject") == holder["server"]]})
    imagesuite.pool_refuses_others(stack.base, "backends", stack.home)


def refuses_for_room(stack):
    """A session refused by the pool alone, saying what holds it to its own athanor, served once a holder goes."""
    stack.up(work_bytes=WORK)
    c = stack.controller()
    expect(c.hello()[0] == 200, "a fresh service is greeted")
    a1, a2, b1, b2 = room_owner("a", 1), room_owner("a", 2), room_owner("b", 1), room_owner("b", 2)
    first_day = utc_day()
    for owner in [a1, a2, b1, b2]:
        status, answer, _ = c.sync(owner, [probe()], lease_ms=60_000)
        expect(status == 200, f"{owner['server']} is synced", answer)

    for holder in [a1, b1]:
        held = c.tool(holder, "probe__hog", {"bytes": ROOM_HOLD})
        expect(held == {"held": ROOM_HOLD}, f"{holder['server']} holds {ROOM_HOLD} bytes", held)
    # Past the allowance's time each holder is charged its reading.
    # sleep-ok: the keeper charges a reading only once the allowance's time has passed
    time.sleep(imagesuite.ALLOWANCE_MS / 1000 + 2)
    expect(c.renew([a1, a2, b1, b2], lease_ms=60_000)[0] == 200, "the owners are renewed")

    reports_its_programs(stack, [a1, b1], first_day)

    for asking, own, other in [(a2, a1, b1), (b2, b1, a1)]:
        started = time.monotonic()
        status, answer = c.open(asking, "probe", timeout=60)
        waited = time.monotonic() - started
        expect(status == 409 and answer.get("version") == VERSION and answer.get("error") == "capacity"
               and sorted(answer) == ["error", "held", "version"],
               f"{asking['server']}'s start, with no room, is refused capacity carrying what holds the pool", answer)
        held = answer["held"]
        mine = held["mine"]
        expect(ROOM_WAIT_S - 1 <= waited <= ROOM_WAIT_S + 5,
               f"the refusal came after the room's wait and no later ({waited:.1f} s)", waited)
        expect(held["need"] == imagesuite.ALLOWANCE_BYTES["session"] + imagesuite.RELAY_BYTES and held["free"] < held["need"],
               "held names a session's allowance and its relay as the need, more than was free", held)
        expect([(h["kind"], h.get("subject")) for h in mine] == [("program", own["server"])]
               and mine[0]["bytes"] >= ROOM_HOLD,
               f"of {asking['athanor']}'s own, held names its holder by its row, {own['server']}", held)
        expect(held["others_bytes"] >= ROOM_HOLD and other["server"] not in str(answer)
               and other["athanor"] not in str(answer),
               "the other athanor's holder is only a sum, its row and athanor never named", held)
        expect(c.renew([a1, a2, b1, b2], lease_ms=60_000)[0] == 200, "the owners are renewed")

    expect(c.release([a1])[0] == 200, f"{a1['server']} is released")
    status, answer = c.open(a2, "probe", key="after", timeout=60)
    expect(status == 200, f"once {a1['server']}'s holder is gone, {a2['server']}'s start is served", answer)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: memory.py IMAGE")
    require_docker()
    stack = Stack("locus-backends-memory", sys.argv[1])
    try:
        bounds_each_program(stack)
        refuses_for_room(stack)
        bounds_the_service(stack)
        stops_a_flood(stack, "taking as it comes", {})
        stops_a_flood(stack, f"masking {CREDENTIALS} credentials in every line",
                      {f"TOKEN_{i:03d}": f"credential-{i:03d}-{'k' * 20}" for i in range(CREDENTIALS)})
    finally:
        stack.down()


if __name__ == "__main__":
    main()
