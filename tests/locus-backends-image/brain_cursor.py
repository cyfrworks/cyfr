#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Cursor's brain driver runs beside its program in a kept folder of the backends image.

Driven only by requests signed as CYFR signs them (harness.py), as the
holder (`Opus.Brain`) drives it: an owner whose brain row is
`cyfr-cursor` (the image's cyfr-acp, under Cursor's name) followed by the
program's command, kept. The program is fake-cursor.mjs, a stand-in for
`agent acp` that offers what Cursor 2026.12.15-99da7c2 does and keeps each
session as a folder of its own in the folder, `.cursor/acp-sessions/<id>/`,
as Cursor does. Every line the driver writes is read against the wire's
vectors (tests/fixtures/brain_wire.json): its message is one of the events,
with exactly its members.

- `status` is answered from the program's own documented commands, run one
  at a time and gone after: that it is there, its version, that it offers no
  way to say its account, and that its driver offers nothing.
- Cursor lists its models in a session alone and removes none, so `models`
  with no program running, `check` and `forget` are each `unsupported`, and
  none makes or removes a session.
- It has no documented way to be given instructions, nor one to keep CYFR's
  tools apart from the person's servers without starting them: a start with
  either ends the driver `unsupported`, no session made and the person's
  servers never listed.
- A start with neither makes a UUID session with no server; a post streams
  as `text` and is said whole, the program's own tool shown by its kind, its
  usage `unavailable`, and its `idle` naming the post; the running session's
  models are listed.
- A post while the prompt runs is `later`, and written once the holder
  writes it again after the turn's `idle`.
- A new process goes on with the session by its load, its replay never
  shown, and one no listing of the program's has is `gone`.
- A start naming an access the driver does not list ends the driver, its one
  line its `ending`, `unfit`.
- Nothing of the program's standard error, its folder or its sign-in
  reaches a line of the driver's.
- On a terminal, the driver runs the program's command unchanged.
- The image holds cyfr-cursor as cyfr-acp under its name.

Prerequisites: harness.py's. Usage: tests/locus-backends-image/brain_cursor.py IMAGE
"""

import json
import os
import sys
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import ROOT, Stack, ending, eventually, expect, owner_of, probe, require_docker  # noqa: E402

with open(os.path.join(ROOT, "tests", "fixtures", "brain_wire.json"), encoding="utf-8") as _vectors:
    VECTORS = json.load(_vectors)
EVENTS = VECTORS["events"]

OWNER = owner_of("brain-cursor")
HOME = "mcp_brain-cursor"
FAKE = "fake-cursor.mjs"
PROGRAM = {"name": "brain", "command": f"cyfr-cursor node /probe/{FAKE}", "env": {}, "home": "kept"}
CANARIES = ("FAKE-STDERR-CANARY", "FAKE-FOLDER-CANARY", "FAKE-SIGNIN-CANARY")
FILES = {
    "name": "files",
    "description": "Read the athanor's files",
    "parameters": {"type": "object", "properties": {"action": {"type": "string"}, "path": {"type": "string"}},
                   "required": ["action", "path"]},
}
SYSTEM = "You are a crew member of this athanor."
WORK = "trn_brain_1"
VERSION = "2026.11.22-e9042b2"
MODEL = "claude-opus-5-5[context=300k,effort=medium,fast=false]"
LISTED = [("default[]", "Auto", []), (MODEL, "claude-opus-5-5", [])]
TIMEOUT_S = 60


class Driver:
    """One run session of the driver, spoken to as the holder speaks to it."""

    def __init__(self, c, key, program=PROGRAM):
        self.c = c
        status, opened = c.open(OWNER, program["name"], key=key, argv=[], home_id=HOME)
        expect(status == 200 and opened["resumed"] is False, "a run session of the brain row opens fresh", opened)
        self.session = opened["session"]
        self.after = 0
        self.pending = []
        self.lines = []

    def send(self, command):
        status, answer = self.c.send(OWNER, self.session, [json.dumps(command)])
        expect(status == 200 and answer["status"] == "running", f"the driver takes {command['t']}", answer)

    def event(self):
        while not self.pending:
            lines, self.after, running = self.c.lines_until(OWNER, self.session, lambda got: got, self.after,
                                                            timeout_s=TIMEOUT_S)
            expect(running or lines, "the driver still runs", self.session)
            for line in lines:
                self.lines.append(line)
                event = json.loads(line)
                spec = EVENTS.get(event.get("t"))
                expect(spec is not None and set(spec["fields"]) <= set(event)
                       and set(event) <= set(spec["fields"]) | set(spec["optional"]),
                       "every line the driver writes is an event of the wire, with exactly its members", line)
                self.pending.append(event)
        return self.pending.pop(0)

    def expect(self, t, what):
        event = self.event()
        expect(event["t"] == t, what, event)
        return event

    def until(self, t):
        got = []
        while True:
            got.append(self.event())
            if got[-1]["t"] == t:
                return got

    def close(self):
        self.c.close(OWNER, self.session)


def harnesses(stack):
    return [p for p in stack.processes() if p["cmd"].startswith(f"node /probe/{FAKE}")]


def probe_run(c, key, script):
    """`script`'s standard output, as a probe program run in the same kept home, under the same uid, in a space
    of its own, prints it."""
    client = c.mcp(OWNER, "probe", key=key, home_id=HOME)
    status, answer = client.call("run", {"argv": ["/bin/sh", "-c", script]})
    result = (answer or {}).get("result") or {}
    expect(status == 200 and not result.get("isError") and "content" in result, f"the probe runs: {script}", answer)
    return json.loads(result["content"][0]["text"])["stdout"]


def folder(c):
    """The sessions' folders, the listings of the person's servers counted, and whether the sign-in stands, as a
    probe reads them in the home."""
    return json.loads(probe_run(c, "folder", 'printf \'{"sessions":["%s"],"listings":%s,"signin":%s}\' '
                                '"$(ls "$HOME/.cursor/acp-sessions" | paste -sd, - | sed \'s/,/","/g\')" '
                                '"$(cat "$HOME/.cursor/listings" 2>/dev/null | wc -l)" '
                                '"$(test -f "$HOME/.config/cursor/auth.json" && echo true || echo false)"'))


def fresh_turn(d, work, post, words):
    """A work and a post of `words` in the session `d` runs: the post's turn, to its idle."""
    d.send({"t": "work", "id": f"stp_work_{post}", "work": work})
    d.expect("accepted", f"the work before {post} is accepted, writing nothing")
    d.send({"t": "post", "id": post, "work": work, "content": [{"type": "text", "text": words}]})
    return d.until("idle")


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: brain_cursor.py IMAGE")
    require_docker()
    stack = Stack("locus-backends-brain-cursor", sys.argv[1])
    seen = []
    try:
        stack.up()
        linked = stack.exec('cmp /opt/cyfr/bin/cyfr-acp /opt/cyfr/bin/cyfr-cursor && echo same')
        expect(linked.stdout.strip() == "same", "the image holds cyfr-cursor as cyfr-acp under Cursor's name",
               linked.stdout + linked.stderr)
        c = stack.controller()
        expect(c.hello()[0] == 200, "the backends service is greeted")
        status, synced, _ = c.sync(OWNER, [PROGRAM, probe(home="kept")])
        expect(status == 200, "an owner of the brain row, kept, is synced", synced)

        # ————— hello, and a listing with no program running —————
        d = Driver(c, "brain-one")
        hello = d.expect("hello", "the driver's first line is its hello")
        expect(hello["v"] == VECTORS["version"] and hello["driver"] == "cyfr-cursor" and len(hello["boot"]) == 32,
               "hello names the wire's version, the driver and a boot of its own", hello)
        d.send({"t": "status", "id": "sts_1"})
        stands = d.expect("status", "status is answered by the program's own documented commands")
        expect(stands == {"t": "status", "id": "sts_1", "program": "available", "version": VERSION, "account": "unknown",
                          "offers": []},
               "it is there, at the version it names, and a program that offers no way to say its account reads unknown", stands)
        eventually(lambda: not harnesses(stack), "the status's program to end")
        for t, extra in (("models", {}), ("check", {"model": MODEL}), ("forget", {"session": str(uuid.uuid4())})):
            d.send({"t": t, "id": f"cmd_{t}", **extra})
            refused = d.expect("refused", f"{t} has no documented way")
            expect(refused["id"] == f"cmd_{t}" and refused.get("why") == "unsupported", "it is said as such", refused)
        eventually(lambda: not harnesses(stack), "the commands' programs to end")
        expect(folder(c)["sessions"] == [""], "no session was made that could not be removed", folder(c))

        # ————— a start, a work and a post —————
        d.send({"t": "start", "gen": 4, "config": {"model": MODEL, "access": "full-access"}, "tools": []})
        started = d.expect("started", "a start with no instructions and no tools answers started")
        first = started["session"]
        expect(started == {"t": "started", "session": first, "fresh": True, "held": [], "version": VERSION} and uuid.UUID(first),
               "a new UUID session, holding nothing", started)
        d.send({"t": "models", "id": "mdl_1"})
        listed = d.expect("models", "the running session's models are listed")
        expect([(m["id"], m["name"], m["efforts"]) for m in listed["models"]] == LISTED
               and listed["access"] == [{"id": "full-access", "name": "Agent"}],
               "each model value whole with no efforts, the driver's one access by its mode's name", listed)
        turn = fresh_turn(d, WORK, "stp_post_1", "say hello")
        expect(turn[0] == {"t": "accepted", "id": "stp_post_1"}, "the post is accepted first", turn[0])
        streamed = "".join(e["delta"] for e in turn if e["t"] == "text")
        said = [e["text"] for e in turn if e["t"] == "said"]
        expect(said and streamed == said[0]
               and f"session {first}, opened by new, model {MODEL}, mode agent, servers , earlier 0, texts [\"say hello\"]." in said[0],
               "the reply streams and is said whole; the session runs the start's model in agent mode with no server, "
               "and the prompt is the job alone", said)
        expect([(e["name"], e["phase"]) for e in turn if e["t"] == "own"] == [("read", "start"), ("read", "end")],
               "the program's own tool is shown by its kind", turn)
        usage = [e for e in turn if e["t"] == "usage"]
        expect(len(usage) == 1 and usage[0]["accounting"] == "unavailable" and "models" not in usage[0],
               "Cursor reports no usage: unavailable", usage)
        expect(turn[-1]["answered"] == ["stp_post_1"] and turn[-1]["stop"] == "end_turn",
               "idle names the post its prompt carried", turn[-1])

        # ————— a post while the prompt runs is later —————
        d.send({"t": "post", "id": "stp_post_2", "work": WORK, "content": [{"type": "text", "text": "slow one"}]})
        expect(d.expect("accepted", "the slow post is accepted")["id"] == "stp_post_2", "by its id")
        expect(d.expect("text", "its turn streams a first part")["delta"] == "Starting", "the first part")
        d.send({"t": "post", "id": "stp_post_3", "work": WORK, "content": [{"type": "text", "text": "the steer"}]})
        expect(d.event() == {"t": "later", "id": "stp_post_3"}, "a post mid-turn is later: Cursor's own would cancel the turn")
        slow = d.until("idle")
        expect([e["text"] for e in slow if e["t"] == "said"] == ["Starting and done."] and slow[-1]["answered"] == ["stp_post_2"],
               "the running turn goes on to its end, uncancelled", slow)
        d.send({"t": "post", "id": "stp_post_3", "work": WORK, "content": [{"type": "text", "text": "say hello"}]})
        later = d.until("idle")
        expect(later[0] == {"t": "accepted", "id": "stp_post_3"} and later[-1]["answered"] == ["stp_post_3"],
               "the later post, written again after the idle, is the next prompt", later)
        seen += d.lines
        d.close()
        eventually(lambda: not harnesses(stack), "the closed session's program to end, though its input's end does not end it")

        # ————— a new process goes on with the session —————
        d = Driver(c, "brain-two")
        d.expect("hello", "a new process says hello")
        d.send({"t": "start", "gen": 5, "session": first, "config": {}, "tools": [], "pending": ["stp_post_1", "stp_never"]})
        resumed = d.expect("started", "a resume answers started")
        expect(resumed == {"t": "started", "session": first, "fresh": False, "held": [], "version": VERSION},
               "the session goes on by its load, and held names none", resumed)
        said = [e["text"] for e in fresh_turn(d, "trn_brain_2", "stp_post_7", "say hello") if e["t"] == "said"]
        expect(len(said) == 1 and f"session {first}, opened by load," in said[0] and "earlier 3," in said[0],
               "the new process holds the session's history, the replay never shown", said)
        seen += d.lines
        d.close()

        # ————— a session the folder does not hold —————
        d = Driver(c, "brain-gone")
        d.expect("hello", "another process says hello")
        d.send({"t": "start", "gen": 7, "session": str(uuid.uuid4()), "config": {}, "tools": []})
        d.expect("gone", "a resume of a session the program's whole listing lacks is gone")
        seen += d.lines
        d.close()

        # ————— instructions and tools —————
        for key, extra in (("brain-instructed", {"system": SYSTEM, "tools": []}), ("brain-tooled", {"tools": [FILES]})):
            r = Driver(c, key)
            r.expect("hello", f"{key}: a driver to refuse a start its program has no documented way for")
            r.send({"t": "start", "gen": 8, "config": {}, **extra})
            expect(r.expect("ending", f"{key}: the start ends the driver") == {"t": "ending", "why": "unsupported"}, "unsupported")
            seen += r.lines
            r.close()
        after = folder(c)
        expect(after["sessions"] == [first] and after["listings"] == 0 and after["signin"],
               "neither made a session, the person's servers were never started, and the session and the sign-in stand", after)

        # ————— a start the driver cannot honour ends it —————
        for key, start in (("brain-unlisted-access", {"t": "start", "gen": 9, "config": {"access": "default"}, "tools": [FILES]}),):
            r = Driver(c, key)
            r.expect("hello", f"{key}: a driver to refuse a start it cannot honour")
            status, answer = c.send(OWNER, r.session, [json.dumps(start)])
            expect(status == 200, f"{key}: the start is written", answer)
            lines, _after, running = c.lines_until(OWNER, r.session, lambda got: False, r.after, timeout_s=TIMEOUT_S)
            expect(not running and lines == [ending("unfit")], f"{key}: the start ends the driver and writes only its ending, unfit", lines)
            r.close()
        eventually(lambda: not harnesses(stack), "no program to run for a refused start")

        # ————— nothing of stderr, the folder or the sign-in —————
        for canary in CANARIES:
            expect(not any(canary in line for line in seen), f"no line of the driver's carries {canary}")

        # ————— on a terminal the program runs unchanged —————
        status, opened = c.open(OWNER, PROGRAM["name"], key="brain-terminal", mode="terminal", argv=[], home_id=HOME,
                                rows=24, cols=80)
        expect(status == 200, "a terminal of the brain row opens", opened)
        read, _after, _running = c.output_until(OWNER, opened["session"], lambda got: b"not acp" in got)
        expect(b"not acp" in read and b'"t":"hello"' not in read,
               "the terminal shows the program's own words, not the wire: it ran unchanged", read[-400:])
        print("PASS: Cursor's brain driver runs beside its program in a kept folder")
    finally:
        stack.down()


if __name__ == "__main__":
    main()
