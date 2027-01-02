#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Grok Build's brain driver runs beside its program in a kept folder of the backends image.

Driven only by requests signed as CYFR signs them (harness.py), as CYFR
drives a brain: an owner whose brain row is `cyfr-grok`
(the image's cyfr-acp, under Grok Build's name) followed by the program's
command, kept. The program is fake-grok.mjs, a stand-in for `grok agent
--no-leader stdio` speaking the lines Grok Build 2.0.25 was recorded
writing. Every line the driver writes is read against the wire's vectors
(contracts/vectors/brain_wire.json): its message is one of the events, with
exactly its members.

- `status` is answered by the program's own command: that it is there, its
  version, and that somebody is signed in, never who.
- `models` lists each model with its efforts from a session of the driver's
  own, which the program's own command then deletes.
- A new session has the start's instructions as its rules, its model and
  effort, and CYFR's tools under a name of the session's own; a session
  resumed in a new process is handed the start's instructions at the head of
  its first prompt. Both are whole at the length of a day's, the words Aqua
  ships with twice over, though Grok leaves the text of so long a file out.
- CYFR's tool, which Grok calls through a tool of its own after asking leave,
  is an ask and no question, answered to the program; two sessions at
  once are each answered their own.
- A command of Grok's own is a question to the person; refused, the turn ends
  cancelled.
- A sub-agent's words are none of the member's, and its call of CYFR's tool is
  an ask.
- A command left running is told until it ends, and what Grok then says by
  itself is the next work's.
- A post while a prompt runs is `later`, and a close cancels the turn, which
  the program is told, and ends the program.
- A session not there is `gone`; a forget deletes that session alone.
- Nothing of the program's standard error, its folder or its sign-in reaches
  a line of the driver's, and on a terminal the program runs unchanged.
- The image holds cyfr-grok as cyfr-acp under its name.

Prerequisites: harness.py's. Usage: tests/locus-backends-image/brain_grok.py IMAGE
"""

import json
import os
import re
import sys
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import ROOT, Stack, eventually, expect, owner_of, probe, require_docker  # noqa: E402

with open(os.path.join(ROOT, "contracts", "vectors", "brain_wire.json"), encoding="utf-8") as _vectors:
    VECTORS = json.load(_vectors)
EVENTS = VECTORS["events"]

OWNER = owner_of("brain-grok")
HOME = "mcp_brain-grok"
FAKE = "fake-grok.mjs"
PROGRAM = {"name": "brain", "command": f"cyfr-grok node /probe/{FAKE}", "env": {}, "home": "kept", "shared": True}
CANARIES = ("FAKE-STDERR-CANARY", "FAKE-FOLDER-CANARY", "FAKE-SIGNIN-CANARY")
FILES = {
    "name": "files",
    "description": "Read the athanor's files",
    "parameters": {"type": "object", "properties": {"action": {"type": "string"}, "path": {"type": "string"}},
                   "required": ["action", "path"]},
}
with open(os.path.join(ROOT, "seed", "aqua", "aqua.md"), encoding="utf-8") as _shipped:
    SYSTEM = _shipped.read() * 2
LATER = "You are its cook now.\n" + SYSTEM + "Check your wording today."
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

    def until_each(self, *types):
        """The events up to the first moment one of each of `types` has come, in whatever order they come."""
        got = []
        while not all(any(e["t"] == t for e in got) for t in types):
            got.append(self.event())
        return got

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


def kept(c):
    """The sessions the program keeps, as a probe lists its folder."""
    return set(probe_run(c, "kept", 'cd "$HOME/.grok/sessions" && for f in *.json; do [ -e "$f" ] && echo "${f%.json}"; done; true').split())


def started(d, **members):
    d.expect("hello", "the driver's first line is its hello")
    d.send({"t": "start", "gen": 4, "config": {}, "system": SYSTEM, "tools": [FILES], **members})
    return d.expect("started", "the start answers started")


def work(d, name):
    d.send({"t": "work", "id": f"stp_work_{name}", "work": name})
    d.expect("accepted", "its work is accepted")


def post(d, name, words, until="idle"):
    d.send({"t": "post", "id": f"stp_{words.split()[0]}", "work": name, "content": [{"type": "text", "text": words}]})
    return d.until(until)


def said(events):
    return "".join(e["text"] for e in events if e["t"] == "said")


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: brain_grok.py IMAGE")
    require_docker()
    stack = Stack("locus-backends-brain-grok", sys.argv[1])
    seen = []
    try:
        stack.up()
        linked = stack.exec('cmp /opt/cyfr/bin/cyfr-acp /opt/cyfr/bin/cyfr-grok && echo same')
        expect(linked.stdout.strip() == "same", "the image holds cyfr-grok as cyfr-acp under Grok Build's name",
               linked.stdout + linked.stderr)
        c = stack.controller()
        expect(c.hello()[0] == 200, "the backends service is greeted")
        status, synced, _ = c.sync(OWNER, [PROGRAM, probe(home="kept", shared=True)])
        expect(status == 200, "an owner of the brain row, kept, is synced", synced)

        # ————— status and models, with no program running —————
        d = Driver(c, "brain-lists")
        hello = d.expect("hello", "the driver's first line is its hello")
        expect(hello["v"] == VECTORS["version"] and hello["driver"] == "cyfr-grok", "hello names the driver", hello)
        d.send({"t": "status", "id": "sts_1"})
        stands = d.expect("status", "status is answered by the program's own command")
        expect(stands == {"t": "status", "id": "sts_1", "program": "available", "version": "2.0.25", "account": "signed_in", "offers": []},
               "it is there, at its version, signed in, and nothing says as whom", stands)
        d.send({"t": "models", "id": "mdl_1"})
        listed = d.expect("models", "its models are listed from a session of the driver's own")
        expect([(m["id"], m["efforts"]) for m in listed["models"]] == [("grok-4.7", ["high", "low"]), ("grok-plain", [])]
               and listed["access"] == [{"id": "full-access", "name": "Agent"}],
               "each with the efforts its selection offers, and Grok's one access", listed)
        eventually(lambda: kept(c) == set(), "the listing's session to be deleted by the program's own command")
        seen += d.lines
        d.close()

        # ————— a new session —————
        d = Driver(c, "brain-one")
        first = started(d, config={"model": "grok-4.7", "effort": "low", "access": "full-access"})
        expect(first == {"t": "started", "session": first["session"], "fresh": True, "held": [], "version": "2.0.25"},
               "a new session, holding nothing, naming no account", first)
        first = first["session"]
        work(d, "trn_1")
        turn = post(d, "trn_1", "hello")
        told = f"session {first}, opened by new, model grok-4.7, effort low, rules {re.escape(SYSTEM)}, tools cyfr[0-9a-f]{{12}}__files, led by \\[\\], earlier 0\\."
        expect(re.search(told, said(turn)), "it has the start's model, effort, instructions and tools", said(turn))
        usage = [e for e in turn if e["t"] == "usage"]
        expect(len(usage) == 1 and usage[0]["accounting"] == "partial" and usage[0]["models"] == [
            {"model": "grok-4.7", "counts": {"input_tokens": 800, "output_tokens": 100, "cache_read_tokens": 1200, "cache_write_tokens": 0}}],
            "its usage counts the cached input once", usage)

        # ————— CYFR's tool, in two sessions at once —————
        b = Driver(c, "brain-beside")
        second = started(b)["session"]
        work(b, "trn_b")
        asks = [(driver, post(driver, name, "read notes", until="ask")) for driver, name in ((d, "trn_1"), (b, "trn_b"))]
        for driver, got in asks:
            expect(got[-1]["name"] == "files" and got[-1]["arguments"] == {"action": "read", "path": "notes.txt"}
                   and not [e for e in got if e["t"] in ("question", "own")],
                   "a call of CYFR's tool is an ask, neither a question nor a row of Grok's own", got)
        for driver, got in reversed(asks):
            mine = "the first's" if driver is d else "the second's"
            driver.send({"t": "answer", "id": "stp_answer", "ask": got[-1]["ask"], "content": mine, "is_error": False})
            expect(said(driver.until("idle")) == f"The file says: {mine}", "each session is answered its own")
        seen += b.lines
        b.close()

        # ————— a command of Grok's own is the person's to allow —————
        for choice, stop in (("allow-once", "end_turn"), ("reject-once", "cancelled")):
            asked = post(d, "trn_1", "remove it", until="question")[-1]
            expect(asked["text"] == "Execute `rm x`" and asked["about"] == {"name": "other", "kind": "run", "detail": "rm x"}
                   and [o["is"] for o in asked["options"]] == ["allow_always", "allow_once", "reject_once"],
                   "the person is asked in Grok's words and options, with the command", asked)
            d.send({"t": "reply", "id": f"stp_{choice}", "question": asked["question"], "outcome": "chosen", "choice": choice})
            got = d.until("idle")
            expect(got[0]["t"] == "accepted" and got[-1]["stop"] == stop, f"{choice}: the turn ends {stop}", got)

        # ————— a sub-agent —————
        got = post(d, "trn_1", "helper", until="ask")
        d.send({"t": "answer", "id": "stp_answer_c", "ask": got[-1]["ask"], "content": "three lines", "is_error": False})
        got += d.until("idle")
        expect(said(got) == "It found: three lines" and len({e["call"] for e in got if e["t"] == "own"}) == 1,
               "its words are none of the member's, and the call that started it is the one row", got)

        # ————— a command left running, and what Grok says after —————
        got = post(d, "trn_1", "watch")
        expect(said(got) == "It runs." and [e["on"] for e in got if e["t"] == "background"] == [["sleep 2"]],
               "the command runs on past the answer", got)
        # The command's end is told by its process and the turn by its words, in either order.
        before = d.until("woke")
        expect({e["t"] for e in before} <= {"background", "woke"}, "nothing else comes before Grok begins by itself", before)
        d.send({"t": "work", "id": "stp_work_trn_2", "work": "trn_2"})
        taken = d.until("accepted")
        expect({e["t"] for e in taken[:-1]} <= {"background"}, "its work is accepted", taken)
        # A turn nobody asked for is over when Grok has been quiet a while: the lease is renewed for it.
        expect(c.renew([dict(OWNER)], lease_ms=60_000)[0] == 200, "the owner is renewed")
        got = d.until("idle")
        expect(said(got) == "It ended." and got[-1]["work"] == "trn_2" and got[-1]["answered"] == [], "its words are the next work's", got)
        got = before + taken + got
        expect([e["on"] for e in got if e["t"] == "background"] == [[]], "the command's end is told once", got)

        # ————— a post mid-turn, and a close —————
        post(d, "trn_2", "slow one", until="text")
        d.send({"t": "post", "id": "stp_mid", "work": "trn_2", "content": [{"type": "text", "text": "hello"}]})
        expect(d.event() == {"t": "later", "id": "stp_mid"}, "a post mid-turn is later")
        seen += d.lines
        d.close()
        eventually(lambda: not harnesses(stack), "the closed sessions' programs to end")
        at_end = json.loads(probe_run(c, "kept", f'cat "$HOME/.grok/sessions/{first}.json"'))
        expect(at_end.get("cancelled") is True, "the close cancelled the turn, as the program was told", sorted(at_end))

        # ————— a new process goes on with the session —————
        d = Driver(c, "brain-two")
        again = started(d, session=first, system=LATER)
        expect(again["session"] == first and again["fresh"] is False, "the session goes on", again)
        work(d, "trn_3")
        words = said(post(d, "trn_3", "hello"))
        led = json.dumps("Your current instructions, in place of any given earlier in this session:\n" + LATER, ensure_ascii=False)
        expect("opened by resume" in words and f"rules {SYSTEM}" in words and f"led by [{led}]" in words,
               "it keeps the instructions it began with, and the start's own lead the prompt in their place", words)
        expect("led by []" in said(post(d, "trn_3", "hello")), "they are handed once")

        # ————— gone, and forget —————
        g = Driver(c, "brain-gone")
        g.expect("hello", "another process says hello")
        g.send({"t": "start", "gen": 7, "session": str(uuid.uuid4()), "config": {}})
        g.expect("gone", "a session that is not there is gone")
        seen += g.lines
        g.close()
        expect({first, second} <= kept(c), "both sessions are kept (a positive control)")
        d.send({"t": "forget", "id": "obx_1", "session": first})
        expect(d.expect("refused", "the running session is not forgotten")["id"] == "obx_1", "by its id")
        d.send({"t": "forget", "id": "obx_2", "session": second})
        expect(d.expect("forgot", "forget is answered") == {"t": "forgot", "id": "obx_2", "session": second}, "by its id and the session")
        expect(kept(c) == {first}, "the program deleted that session alone")
        seen += d.lines
        d.close()

        # ————— nothing of stderr, the folder or the sign-in —————
        for canary in CANARIES:
            expect(not any(canary in line for line in seen), f"no line of the driver's carries {canary}")

        # ————— on a terminal the program runs unchanged —————
        status, opened = c.open(OWNER, PROGRAM["name"], key="brain-terminal", mode="terminal", argv=[], home_id=HOME,
                                rows=24, cols=80)
        expect(status == 200, "a terminal of the brain row opens", opened)
        read, _after, _running = c.output_until(OWNER, opened["session"], lambda got: b"not as an agent" in got)
        expect(b"not as an agent" in read and b'"t":"hello"' not in read,
               "the terminal shows the program's own words, not the wire: it ran unchanged", read[-400:])
        print("PASS: Grok Build's brain driver runs beside its program in a kept folder")
    finally:
        stack.down()


if __name__ == "__main__":
    main()
