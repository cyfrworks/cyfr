#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""A person's sessions are on one computer: they share a network and temporary files, and nobody else is on it.

`walk` is what the person and their neighbour find, on a stack that is up,
whether the person's programs run in spaces of the Locus container (this
suite) or in a VM of their own (vm.py's `shared_in_vm`, which walks the
same). CYFR marks a program `shared` whose sessions are one person's
side by side; the person here has two of them, each a program row with a
home of its own, and a third whose row names its hosts:

- One session serves a page on 127.0.0.1 and the other reads it, and
  a file one leaves in /tmp or /var/tmp the other reads and changes. The
  neighbour, on the same Locus, finds neither, serves a page of their own
  on the same port and leaves a file of the same name.
- Each session is still a space of its own: it lists its own processes
  alone and signals none of the other's, and the two first processes have
  two numbers, so files named by number in the one /tmp never meet.
- The door one session's driver opens to CYFR's tools (cyfr-stub's
  --socket) is not there for the other: its cyfr-stub reaches nothing.
- /tmp and /var/tmp are mounted nosuid and nodev, as a session's own are.
- The program that names hosts finds neither page nor file and is refused
  a public address its row does not name, as before.
- A session whose program waits for its next work shares as before: the
  other reads its page and its file, and it is not ended.
- One session's end takes nothing from the other, which still reads
  its page and the file; after the last one's end nothing of either is
  left, and the next session finds an empty /tmp and a free port.

`keeper_lost` kills the keeper while two sessions share: the next life
finds nothing of what they shared and the next session starts clean.

This suite then holds the Locus container to the same: after the last
session no route of the person's at the guard, no process of their uid
and no folder of temporary files on their disk.

Prerequisites: harness.py's. Usage: tests/locus-backends-image/shared.py IMAGE
"""

import json
import os
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import (  # noqa: E402
    CONNECT_PROBE, REFUSED, Stack, TLS_PROBE, eventually, expect, owner_of, probe, require_docker, run,
)
import imagesuite  # noqa: E402
import packs  # noqa: E402

# The person's three programs, each a row, and the neighbour's one.
ONE, OTHER, NAMED = ({**owner_of("shared"), "server": f"mcp_shared-{name}"} for name in ("one", "other", "named"))
NEIGHBOUR = owner_of("shared-neighbour")
PORT = 47333
# An address no resolver is asked for, which the named program's list admits,
# and a public one it does not name.
LISTED_HOST, UNLISTED = "one.one.one.one", "8.8.8.8:443"
TOOLS = "/run/cyfr-tools"
NOTHING = "ECONNREFUSED"
STUB = "/opt/cyfr/bin/cyfr-stub"
LISTING = '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'


def say(c, owner, script, key="k"):
    """What `script`, run by `sh -c` in the session `key` of the owner's program, prints."""
    done = packs.run_in(c.mcp(owner, "probe", key=key, home_id=owner["server"]), script)
    if done["status"] != 0:
        sys.exit(f"FAIL: {owner['server']}: {script}: {done}")
    return done["stdout"].strip()


def serve(c, owner, word):
    """The session serves a page that says `word` on its 127.0.0.1, and answers once it reads it itself."""
    say(c, owner, f"setsid node -e \"require('http').createServer((q, s) => s.end('{word}')).listen({PORT}, '127.0.0.1')\""
                  " >/dev/null 2>&1 &")
    eventually(lambda: page(c, owner) == word, f"{owner['server']}'s page to be served")


def page(c, owner):
    """The page the session finds on 127.0.0.1, or why there is none."""
    return say(c, owner, f"node -e \"fetch('http://127.0.0.1:{PORT}/').then(async (r) => console.log(await r.text()), "
                         "(e) => console.log(e.cause.code))\"")


def temporary(c, owner):
    """What the session's /tmp and /var/tmp hold of the suite's file, each a line."""
    return say(c, owner, "for d in /tmp /var/tmp; do cat $d/note 2>/dev/null || echo none; done").split("\n")


def closed(c, owner):
    client = c.mcp(owner, "probe", key="k", home_id=owner["server"])
    status, answer = c.close(owner, client.session)
    expect(status == 200, f"{owner['server']}'s session ends", answer)
    client.session = None


def waits(c, owner):
    """The session's program waits for its next work, as a brain's does after its answer."""
    session = c.mcp(owner, "probe", key="k", home_id=owner["server"]).session
    status, answer = c.send(owner, session, [json.dumps({"jsonrpc": "2.0", "method": "notifications/waits"})], rests=True)
    expect(status == 200, f"{owner['server']}'s program waits", answer)
    return session


def greeted(stack, program, offline):
    """A controller that has greeted the service and defined the person's programs and their neighbour's."""
    c = stack.controller()
    expect(c.hello()[0] == 200, "the service is greeted")
    defined(c, program, offline)
    return c


def defined(c, program, offline):
    shared = program(home="kept", shared=True)
    named = [] if offline else [(NAMED, program(home="kept", shared=True, hosts=[LISTED_HOST]))]
    for owner, wanted in [(ONE, shared), (OTHER, shared), (NEIGHBOUR, shared), *named]:
        status, answer, _ = c.sync(owner, [wanted], lease_ms=60_000)
        expect(status == 200, f"{owner['server']} is synced", answer)


def processes(c, owner):
    """The session's processes as it lists them, {pid: the command's name}."""
    listed = say(c, owner, "for p in /proc/[0-9]*; do echo ${p#/proc/} $(cat $p/comm); done; true")
    return {int(pid): command for pid, _, command in (line.partition(" ") for line in listed.split("\n"))}


def apart_as_sessions(c):
    """Two sessions that share are apart in the rest: their processes, their numbers and their doors."""
    say(c, ONE, "setsid sleep 86399 >/dev/null 2>&1 &")
    ones, others = processes(c, ONE), processes(c, OTHER)
    sleeping = [pid for pid, command in ones.items() if command == "sleep"]
    expect(len(sleeping) == 1 and "sleep" not in others.values(),
           "a session's process list is its own", [ones, others])
    expect(say(c, OTHER, f"kill -9 {sleeping[0]} 2>/dev/null && echo signalled || echo none") == "none"
           and sleeping[0] in processes(c, ONE), "and it signals no process of the other's", sleeping)
    mine, theirs = (min(pid for pid in listed if pid != 1) for listed in (ones, others))
    expect(mine != theirs, "two sessions' programs have two numbers, so a file one names by its number is not "
           "the other's", [ones, others])

    say(c, ONE, f"setsid node -e \"require('net').createServer((s) => s.end('answered')).listen('{TOOLS}')\""
                " >/dev/null 2>&1 &")
    knock = (f"node -e \"require('net').connect('{TOOLS}').on('data', (d) => console.log(String(d)))"
             ".on('error', (e) => console.log(e.code))\"")
    eventually(lambda: say(c, ONE, knock) == "answered", "the first session's door to answer it")
    expect(say(c, OTHER, knock) == "ENOENT", "the door to one session's tools is not there for the other")
    called = say(c, OTHER, f"echo '{LISTING}' | {STUB} --socket {TOOLS}")
    expect("CYFR's tools are not reachable" in called and "answered" not in called,
           "and the other's own cyfr-stub calls no tool through it", called)


def walk(stack, program, offline):
    """What the person and their neighbour find; answers the controller, every session of the person ended."""
    c = greeted(stack, program, offline)
    serve(c, ONE, "served by one")
    say(c, ONE, "echo first > /tmp/note; echo first > /var/tmp/note")
    expect(page(c, OTHER) == "served by one", "the person's other session reads the page on 127.0.0.1")
    expect(temporary(c, OTHER) == ["first", "first"], "and the file the first left in /tmp and /var/tmp")
    say(c, OTHER, "echo second >> /tmp/note")
    expect(temporary(c, ONE) == ["first", "second", "first"], "what the other adds the first reads", temporary(c, ONE))
    mounts = {point: options.split(",") for point, options in
              (line.split() for line in say(c, OTHER, "awk '$5 == \"/tmp\" || $5 == \"/var/tmp\" {print $5, $6}' "
                                                      "/proc/self/mountinfo").split("\n"))}
    expect(sorted(mounts) == ["/tmp", "/var/tmp"] and all({"nosuid", "nodev"} <= set(o) for o in mounts.values()),
           "both are mounted nosuid and nodev", mounts)

    expect(page(c, NEIGHBOUR) == NOTHING, "the neighbour finds no page there")
    expect(temporary(c, NEIGHBOUR) == ["none", "none"], "and neither file")
    serve(c, NEIGHBOUR, "served by the neighbour")
    say(c, NEIGHBOUR, "echo theirs > /tmp/note")
    expect(page(c, OTHER) == "served by one" and temporary(c, OTHER) == ["first", "second", "first"],
           "the neighbour's own page and file, of the same port and name, change nothing of the person's")

    apart_as_sessions(c)

    if offline:
        print(f"skip: the program that names {LISTED_HOST} does not start: CYFR_TEST_OFFLINE=1 says this host has no "
              "public network", flush=True)
    else:
        expect(page(c, NAMED) == NOTHING and temporary(c, NAMED) == ["none", "none"],
               "the person's program that names its hosts finds neither the page nor the files")
        status, answer = c.mcp(NAMED, "probe", key="k", home_id=NAMED["server"]).call(
            "run", {"argv": ["node", "-e", CONNECT_PROBE, "targets", UNLISTED]})
        expect(status == 200, "the program that names its hosts tries an address of none", answer)
        reached = json.loads(answer["result"]["content"][0]["text"])["stdout"].strip()
        status, answer = c.mcp(NAMED, "probe", key="k", home_id=NAMED["server"]).call(
            "run", {"argv": ["node", "-e", TLS_PROBE, "targets", f"{LISTED_HOST}@1.1.1.1:443"]})
        expect(status == 200, "and asks for the host its row names", answer)
        served = json.loads(answer["result"]["content"][0]["text"])["stdout"].strip()
        expect(reached.partition("=")[2] in REFUSED and served == f"{LISTED_HOST}@1.1.1.1:443=served",
               "it is refused the one and served by the other", [reached, served])
        closed(c, NAMED)

    session = waits(c, ONE)
    # Past two of the keeper's readings, with which a VM's own keeper hears it.
    time.sleep(3)
    expect(page(c, OTHER) == "served by one" and temporary(c, OTHER) == ["first", "second", "first"],
           "while the first's program waits, the other reads its page and the files")
    status, answer = c.recv(ONE, session, max_wait_ms=0)
    expect(status == 200 and answer["running"], "and it goes on", answer)

    closed(c, ONE)
    expect(temporary(c, OTHER) == ["first", "second", "first"], "the first session's end leaves the other the files")
    expect(page(c, OTHER) == NOTHING, "its own page is gone with it")
    serve(c, OTHER, "served by the other")
    expect(page(c, ONE) == "served by the other" and temporary(c, ONE) == ["first", "second", "first"],
           "the first program's next session reads the other's page and the files")
    closed(c, OTHER)
    waits(c, ONE)
    closed(c, ONE)
    expect(page(c, OTHER) == NOTHING and temporary(c, OTHER) == ["none", "none"]
           and say(c, OTHER, "ls -A /tmp /var/tmp | grep -v : | wc -w") == "0",
           "once the last, which waited, has ended the next session finds an empty /tmp and /var/tmp and no page")
    serve(c, OTHER, "again")
    closed(c, OTHER)
    return c


def keeper_lost(stack, c, program):
    """The keeper killed while two sessions share leaves the next ones nothing of it; answers their controller."""
    defined(c, program, True)
    serve(c, ONE, "before")
    say(c, ONE, "fallocate -l 1G /tmp/note && sync")
    expect(page(c, OTHER) == "before", "two sessions share before the keeper is lost")
    keepers = [p["pid"] for p in stack.processes() if p["cmd"].startswith("cyfr-locus serve")]
    expect(len(keepers) == 1, "one keeper runs", keepers)
    restarts = stack.inspect(stack.container)["RestartCount"]
    run("docker", "exec", "-u", "0", stack.container, "kill", "-KILL", str(keepers[0]), check=False)

    def again():
        state = stack.inspect(stack.container)
        return state["RestartCount"] > restarts and state["State"]["Running"] and not state["State"]["Restarting"]

    eventually(again, "the Locus container to start again", timeout_s=60)
    stack.published()
    c = greeted(stack, program, True)
    expect(page(c, OTHER) == NOTHING and temporary(c, OTHER) == ["none", "none"],
           "after the keeper's loss the next session finds nothing of what was shared")
    serve(c, OTHER, "after")
    expect(page(c, ONE) == "after", "and shares its own with the person's next")
    return c


def folders(stack, owner):
    """The folders of temporary files on the owner's person's disk, as the observer lists them."""
    return imagesuite.listing(stack.observe(f"ls -A {stack.disk_of(owner)}/tmp"), "the disk's folders of temporary files").split()


def routes(stack):
    """The routes the guard holds, by its end of each."""
    return set(imagesuite.listing(stack.guard_exec("ls -A /run/cyfr-guard/routes"), "the guard's routes").split())


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: shared.py IMAGE")
    require_docker()
    offline = os.environ.get("CYFR_TEST_OFFLINE") == "1"
    stack = Stack("locus-backends-shared", sys.argv[1])
    try:
        stack.up()
        stack.answering()
        roles = routes(stack)
        c = walk(stack, probe, offline)
        uid = int(imagesuite.required(stack.observe(f"stat -c %u {stack.disk_of(ONE)}"), r"[0-9]+", "the disk's uid").group(0))
        eventually(lambda: folders(stack, ONE) == [] and not [p for p in stack.processes() if uid in p["uids"]],
                   "nothing to run under the person's uid and no temporary file to be on their disk")
        neighbours = folders(stack, NEIGHBOUR)
        expect(len(neighbours) == 1, "the neighbour's session goes on, with its own", neighbours)
        expect(len(routes(stack) - roles) == 1, "and its route is the one the guard holds beside the roles'",
               [sorted(roles), sorted(routes(stack))])
        closed(c, NEIGHBOUR)

        c = keeper_lost(stack, c, probe)
        eventually(lambda: len(folders(stack, ONE)) == 1, "the new sessions' temporary files alone to be on the disk")
        closed(c, ONE)
        closed(c, OTHER)
        eventually(lambda: folders(stack, ONE) == [], "none to be left after their end")
        shown = stack.observe(f"ls -A {stack.kept_root()}").stdout.split()
        print(f"PASS: a person's sessions are on one computer; their home's kept root holds {sorted(shown)}")
    finally:
        stack.down()


if __name__ == "__main__":
    main()
