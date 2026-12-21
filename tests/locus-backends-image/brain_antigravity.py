#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Antigravity's brain driver runs beside its program in a kept folder of the backends image.

Driven only by requests signed as CYFR signs them (harness.py), as the
holder (`Opus.Brain`) drives it: an owner whose brain row is
`cyfr-antigravity` (the image's cyfr-acp, under Antigravity's name)
followed by the program's command, kept. The program is fake-acp.mjs, a
stand-in for `agy acp` and agy's own commands, speaking the lines agy
1.5.28 writes, which keeps its sessions in the folder as agy does and starts the
image's `cyfr-stub --socket` for CYFR's tools as agy starts a stdio
server. Every line the driver writes is read against the wire's vectors
(tests/fixtures/brain_wire.json): its message is one of the events, with
exactly its members.

- A run session's first line is the driver's `hello`, naming the wire's
  version and a boot of its own; `models` makes a session of the driver's own,
  reads each model's levels by choosing it, and removes that session by the
  program's own command, leaving no process: each model and level is one a
  start can ask for, beside the one access the driver honours, named as the
  program names its mode.
- `status` is answered from the program's own documented commands, run one
  at a time and gone after: that it is there, its version, its login by
  the exit of `agy login --status` and never its words, and that its driver
  offers nothing: a `check` is unsupported.
- A start makes a session with CYFR's server, its model and effort set as
  the session's config options, its first prompt led by the start's
  instructions as embedded context, and `started` names the new session once the stub has
  listed the start's tools; a work writes nothing; a post is a prompt,
  streamed as `text` and said whole, the program's own tool shown by name
  only, its usage the prompt's under the session's model, `partial`, and
  its `idle` naming the post, every event naming the post's work.
- A post while the prompt runs is a second prompt, which steers the turn:
  it is `accepted` once the earlier prompt has answered, and the turn's
  `idle` names both posts.
- An ask of CYFR's tool reaches the driver through the stub and the
  session's socket, is passed up with its arguments, held, and answered by
  an `answer`, which reaches the program as the call's result. A post while
  the ask is held is `later`, and written once the holder writes it again
  after the turn's `idle`.
- A second run session of the same home at once, in a space of its own,
  binds a socket of its own: each session's asks are its own and each is
  answered in its own session, and a process of a third space reaches
  neither socket.
- agy's prompt for a call of CYFR's own server, the one this process named,
  is settled by its own allow; the call is then CYFR's ask. Each other
  question of agy's in a turn, leave to run its own command and its
  questions as an ACP form, goes out as one `question` in its words and
  options, and its person's `reply` is its answer, once: a choice, a form
  filled, a decline. A question agy withdraws is `unasked`, and a Stop
  cancels a waiting one with the turn.
- A new process, started resuming the session, holds it: the session's
  history, the start's tools and instructions, and `held` naming none; a
  resume the program answers by loading is the same, and nothing of the
  load's replay reaches the wire.
- A resume of a session the folder does not hold is `gone`, and a fresh
  start runs in the same driver.
- `forget` is the program's own removal, proved by a new server's word that
  it has no such session: that one is gone, another, the index every
  session shares and the sign-in stay, and so do its logs, which agy
  keeps and CYFR never touches; the running session is not forgotten.
- Every command line the vectors refuse (their `refuse` lines from the
  holder) ends the driver, its one line its `ending`, `broken`; a start
  naming an access the driver does not list, fresh or resuming, ends it
  with `unfit`.
- Nothing of the program's standard error, its folder, its tier or its
  sign-in reaches a line of the driver's.
- On a terminal, the driver runs the program's command unchanged: the
  program's own words, not the wire, are what the terminal shows.
- The image holds cyfr-antigravity as cyfr-acp under its name.

Prerequisites: harness.py's. Usage: tests/locus-backends-image/brain_antigravity.py IMAGE
"""

import json
import os
import re
import sys
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import ROOT, Stack, ending, eventually, expect, owner_of, probe, require_docker  # noqa: E402

with open(os.path.join(ROOT, "tests", "fixtures", "brain_wire.json"), encoding="utf-8") as _vectors:
    VECTORS = json.load(_vectors)
EVENTS = VECTORS["events"]

OWNER = owner_of("brain-antigravity")
HOME = "mcp_brain-antigravity"
FAKE = "fake-acp.mjs"
PROGRAM = {"name": "brain", "command": f"cyfr-antigravity node /probe/{FAKE}", "env": {}, "home": "kept"}
# The same program, answering every resume as agy answers one it cannot
# read, so the driver loads the session.
LOADING = {**PROGRAM, "name": "brain-loading", "env": {"FAKE_RESUME_FAILS": "1"}}
CANARIES = ("FAKE-STDERR-CANARY", "FAKE-FOLDER-CANARY", "FAKE-SIGNIN-CANARY", "FAKE-TIER-CANARY", "oauth_creds")
FILES = {
    "name": "files",
    "description": "Read the athanor's files",
    "parameters": {"type": "object", "properties": {"action": {"type": "string"}, "path": {"type": "string"}},
                   "required": ["action", "path"]},
}
SYSTEM = "You are a crew member of this athanor."
WORK = "trn_brain_1"
CLI = ".gemini/antigravity-cli"
# The program's index of every session, by the names fake-acp.mjs keeps it
# under, as Antigravity does.
SHARED = (f"{CLI}/*_summaries.db", f"{CLI}/*_summaries_proto.pb")
SIGNIN = ".gemini/oauth_creds.json"
PREAMBLE = "Your current instructions, in place of any given earlier in this session:\n"
LEVELS = ["low", "medium", "high", "xhigh"]
LISTED = [("gemini-4-neon", LEVELS), ("gemini-3.8-flash", LEVELS), ("gpt-oss-120b-medium", LEVELS)]
# The name CYFR's server takes, made up for each process.
TOOLS = r"tools cyfr-tools-[0-9a-f]{16}/files, "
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


def home_has(c, path):
    """Whether the brain row's folder holds `path` (a shell pattern)."""
    word = probe_run(c, "folder", f'for f in "$HOME"/{path}; do test -e "$f" && echo present && exit; done; echo absent').strip()
    expect(word in ("present", "absent"), f"the probe of {path} answers", word)
    return word == "present"


def database(session):
    """The session's database, by a pattern that leaves out the program's own word for its folder."""
    return f"{CLI}/*/{session}.db"


def logs(session):
    return f"{CLI}/brain/{session}"


def ending_event(why):
    return {"t": "ending", "why": why}


def fresh_turn(d, work, post, words):
    """A work and a post of `words` in the session `d` runs: the post's turn, to its idle."""
    d.send({"t": "work", "id": f"stp_work_{post}", "work": work})
    d.expect("accepted", f"the work before {post} is accepted, writing nothing")
    d.send({"t": "post", "id": post, "work": work, "content": [{"type": "text", "text": words}]})
    return d.until("idle")

def questions(c, stack, d, gen, permission, form, filled, mine):
    """The program's own questions in a turn of `d`, a session at `gen`: a
    permission and a form, each carried in the program's words and options
    and answered by the person alone; a form declined; a question the
    program withdraws; and one a Stop cancels. Each answer the program read
    is the last line of its `~/answers.jsonl`."""
    def last_answer():
        return json.loads(probe_run(c, "answers", 'tail -n 1 "$HOME/answers.jsonl"'))

    def asked(post, words):
        d.send({"t": "post", "id": post, "work": WORK, "content": [{"type": "text", "text": words}]})
        got = d.until("question")
        expect(got[0] == {"t": "accepted", "id": post}, f"{post}: the post is accepted", got)
        return got[-1]

    def reply(question, rid, **outcome):
        d.send({"t": "reply", "id": rid, "question": question["question"], **outcome})
        return d.event()

    q = asked("stp_q_permission", "question")
    expect(q == {"t": "question", "gen": gen, "work": WORK, "question": q["question"], **permission},
           "a permission goes out in the program's words, exactly its options in its order, and the call it is for", q)
    d.send({"t": "post", "id": "stp_q_later", "work": WORK, "content": [{"type": "text", "text": "and this"}]})
    expect(d.event() == {"t": "later", "id": "stp_q_later"}, "a post while the question waits is later")
    expect(probe_run(c, "answers-none", 'test -e "$HOME/answers.jsonl" && echo some || echo none').strip() == "none",
           "nothing answers the question while it waits")
    deny = [o for o in permission["options"] if o["is"] == "reject_once"][0]["id"]
    expect(reply(q, "stp_r_permission", outcome="chosen", choice=deny) == {"t": "accepted", "id": "stp_r_permission"},
           "the person's choice is accepted")
    d.until("idle")
    expect(last_answer() == {"result": {"outcome": {"outcome": "selected", "optionId": deny}}},
           "the program has the person's choice, once", last_answer())
    expect(reply(q, "stp_r_again", outcome="chosen", choice=deny)["t"] == "refused", "a second reply is refused")

    q = asked("stp_q_form", "form")
    expect(q == {"t": "question", "gen": gen, "work": WORK, "question": q["question"], **form},
           "a form goes out in the program's words, a field per property in its order, with its decline", q)
    expect(reply(q, "stp_r_form", outcome="submitted", form=filled) == {"t": "accepted", "id": "stp_r_form"},
           "a form that fits is accepted")
    said = [e["text"] for e in d.until("idle") if e["t"] == "said"]
    expect(last_answer() == {"result": {"action": "accept", "content": filled}} and said == [f"The person accept: {json.dumps(filled, separators=(',', ':'))}"],
           "the program has the form as filled, and its turn goes on", (last_answer(), said))
    expect(not [line for line in d.lines if mine in line and json.loads(line)["t"] not in ("text", "said")],
           "no line of the driver's carries a value of the form, but the program's own words")

    q = asked("stp_q_decline", "form")
    expect(reply(q, "stp_r_decline", outcome="declined") == {"t": "accepted", "id": "stp_r_decline"}, "a decline is accepted")
    d.until("idle")
    expect(last_answer() == {"result": {"action": "decline"}}, "the program has the person's decline", last_answer())

    d.send({"t": "post", "id": "stp_q_withdraw", "work": WORK, "content": [{"type": "text", "text": "withdraw"}]})
    got = d.until("idle")
    q = [e for e in got if e["t"] == "question"]
    expect(len(q) == 1 and [e for e in got if e["t"] == "unasked"] == [{"t": "unasked", "gen": gen, "work": WORK, "question": q[0]["question"]}],
           "a question the program withdraws is unasked", got)
    expect(last_answer() == {"error": {"code": -32800, "message": "Request cancelled"}},
           "its request is answered as ACP has the side that receives the cancel answer it", last_answer())
    expect(reply(q[0], "stp_r_late", outcome="chosen", choice=deny)["t"] == "refused", "a reply to it after is refused")

    asked("stp_q_stop", "question")
    d.close()
    eventually(lambda: not harnesses(stack), "the stopped program to end")
    expect(last_answer() == {"result": {"outcome": {"outcome": "cancelled"}}},
           "a Stop cancels the turn and the question with it, never deciding it", last_answer())


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: brain_antigravity.py IMAGE")
    require_docker()
    stack = Stack("locus-backends-brain-antigravity", sys.argv[1])
    seen = []
    try:
        stack.up()
        linked = stack.exec('cmp /opt/cyfr/bin/cyfr-acp /opt/cyfr/bin/cyfr-antigravity && echo same')
        expect(linked.stdout.strip() == "same", "the image holds cyfr-antigravity as cyfr-acp under Antigravity's name",
               linked.stdout + linked.stderr)
        c = stack.controller()
        expect(c.hello()[0] == 200, "the backends service is greeted")
        status, synced, _ = c.sync(OWNER, [PROGRAM, LOADING, probe(home="kept")])
        expect(status == 200, "an owner of the brain rows, kept, is synced", synced)

        # ————— hello, and a listing with no program running —————
        d = Driver(c, "brain-one")
        hello = d.expect("hello", "the driver's first line is its hello")
        expect(hello["v"] == VECTORS["version"] and hello["driver"] == "cyfr-antigravity" and len(hello["boot"]) == 32,
               "hello names the wire's version, the driver and a boot of its own", hello)
        d.send({"t": "status", "id": "sts_1"})
        stands = d.expect("status", "status is answered by the program's own documented commands")
        expect(stands == {"t": "status", "id": "sts_1", "program": "available", "version": "1.5.28", "account": "signed_in",
                          "offers": []},
               "it is there, at the version it names, signed in by its login's own status, and offered nothing", stands)
        eventually(lambda: not harnesses(stack), "the status's program to end")
        d.send({"t": "models", "id": "mdl_1"})
        listed = d.expect("models", "models are listed from a session of the driver's own")
        expect([(m["id"], m["efforts"]) for m in listed["models"]] == LISTED
               and listed["models"][0]["name"] == "Gemini 4 Neon"
               and listed["access"] == [{"id": "full-access", "name": "Default"}],
               "the listing is the session's models with their levels, and the driver's one access by its mode's name", listed)
        eventually(lambda: not harnesses(stack), "the listing's program to end")
        expect(not home_has(c, f"{CLI}/*/????????-*.db"), "the listing's session is removed")
        d.send({"t": "check", "id": "chk_1", "model": LISTED[0][0]})
        expect(d.expect("refused", "a check is refused").get("why") == "unsupported",
               "a check has no documented way to run with no tool")

        # ————— a start, a work and a post —————
        d.send({"t": "start", "gen": 4, "config": {"model": "gemini-3.8-flash", "effort": "medium", "access": "full-access"},
                "system": SYSTEM, "tools": [FILES]})
        started = d.expect("started", "a fresh start answers started")
        expect(started.get("version") == "1.5.28", "the start names the version the program names", json.dumps(started))
        first = started["session"]
        expect(started == {"t": "started", "session": first, "fresh": True, "held": [], "version": "1.5.28"}
               and len(first) == 36, "a new session holding nothing", started)
        turn = fresh_turn(d, WORK, "stp_post_1", "say hello")
        expect(turn[0] == {"t": "accepted", "id": "stp_post_1"}, "the post is accepted first", turn[0])
        streamed = "".join(e["delta"] for e in turn if e["t"] == "text")
        said = [e["text"] for e in turn if e["t"] == "said"]
        expect(said and streamed == said[0]
               and f"session {first}, opened by new, model gemini-3.8-flash, effort medium, mode default, tools " in said[0]
               and re.search(TOOLS + "blocks 1, earlier 0, instructions " + re.escape(json.dumps(PREAMBLE + SYSTEM)), said[0]),
               "the reply streams and is said whole; the session runs the start's model at its level, the default "
               "mode, CYFR's tools through its server, and the prompt embeds the instructions beside the job",
               said)
        expect([(e["name"], e["phase"]) for e in turn if e["t"] == "own"] == [("read_file", "start"), ("read_file", "end")],
               "the program's own tool is shown by name only", turn)
        usage = [e for e in turn if e["t"] == "usage"]
        expect(len(usage) == 1 and usage[0]["accounting"] == "partial" and "result" in usage[0]
               and "total" not in usage[0]
               and usage[0]["models"] == [{"model": "gemini-3.8-flash",
                                           "counts": {"input_tokens": 12, "output_tokens": len(said[0]) + 1,
                                                      "cache_read_tokens": 5, "cache_write_tokens": 2}}],
               "the prompt's usage is under the session's model, by the wire's names, partial", usage)
        expect(turn[-1]["answered"] == ["stp_post_1"] and turn[-1]["stop"] == "end_turn",
               "idle names the post its prompt carried", turn[-1])
        expect(all(e.get("work") == WORK and e.get("gen") == 4 for e in turn[1:]),
               "every event of the turn names the post's work and the start's gen", turn)

        # ————— a post while the prompt runs steers the turn —————
        d.send({"t": "post", "id": "stp_post_2", "work": WORK, "content": [{"type": "text", "text": "slow one"}]})
        expect(d.expect("accepted", "the slow post is accepted")["id"] == "stp_post_2", "by its id")
        expect(d.expect("text", "its turn streams a first part")["delta"] == "Starting", "the first part")
        d.send({"t": "post", "id": "stp_post_3", "work": WORK, "content": [{"type": "text", "text": "the steer"}]})
        steered = d.until("idle")
        expect(steered[0] == {"t": "accepted", "id": "stp_post_3"}
               and [e["text"] for e in steered if e["t"] == "said"] == ["Starting Read the steer: the steer"]
               and len([e for e in steered if e["t"] == "usage"]) == 1
               and steered[-1]["answered"] == ["stp_post_2", "stp_post_3"],
               "the steer is accepted once the earlier prompt answered, the turn reads it, and its idle names both "
               "posts", steered)

        # ————— an ask of CYFR's tool through the socket, and a post while it is held —————
        d.send({"t": "post", "id": "stp_post_4", "work": WORK, "content": [{"type": "text", "text": "read notes"}]})
        asked = [e for e in d.until("ask") if e["t"] == "ask"][0]
        expect(asked["name"] == "files" and asked["arguments"] == {"action": "read", "path": "notes.txt"}
               and asked["work"] == WORK and len(asked["ask"]) == 36,
               "an ask names CYFR's tool as CYFR names it, with the arguments the program called it with", asked)
        d.send({"t": "post", "id": "stp_post_5", "work": WORK, "content": [{"type": "text", "text": "say hello"}]})
        expect(d.event() == {"t": "later", "id": "stp_post_5"}, "a post while the ask is held is later")
        d.send({"t": "answer", "id": "stp_answer_1", "ask": asked["ask"], "content": "three lines", "is_error": False})
        answered = d.until("idle")
        expect(answered[0] == {"t": "accepted", "id": "stp_answer_1"}
               and [e["text"] for e in answered if e["t"] == "said"] == ["The file says: three lines"]
               and answered[-1]["answered"] == ["stp_post_4"]
               and not [e for e in answered if e["t"] == "own"],
               "the answer reaches the program as the call's result, CYFR's call is no own tool, and the later "
               "post was not written", answered)
        d.send({"t": "post", "id": "stp_post_5", "work": WORK, "content": [{"type": "text", "text": "say hello"}]})
        later = d.until("idle")
        expect(later[0] == {"t": "accepted", "id": "stp_post_5"} and later[-1]["answered"] == ["stp_post_5"]
               and 'earlier 4, instructions "".' in [e["text"] for e in later if e["t"] == "said"][0],
               "the later post, written again after the idle, is the session's next prompt, its instructions not "
               "handed again", later)

        # ————— a second session of the same home at once —————
        b = Driver(c, "brain-beside")
        b.expect("hello", "a second run session of the same home says hello")
        b.send({"t": "start", "gen": 4, "config": {}, "system": SYSTEM, "tools": [FILES]})
        beside = b.expect("started", "a second session starts while the first runs, its socket bound in its own space")
        second = beside["session"]
        expect(beside["fresh"] is True and second != first, "a session of its own", beside)
        b.send({"t": "work", "id": "stp_work_b", "work": "trn_brain_b"})
        b.expect("accepted", "the second session's work is accepted")
        reached = probe_run(c, "reach", r"""printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' """
                            r"""'{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' | /opt/cyfr/bin/cyfr-stub --socket cyfr-tools""")
        listing = [m for m in map(json.loads, reached.splitlines()) if m.get("id") == 2]
        expect(len(listing) == 1 and "result" not in listing[0]
               and "CYFR's tools are not reachable" in listing[0]["error"]["message"],
               "a process of a third space of the same home and uid reaches neither session's socket", reached)
        d.send({"t": "post", "id": "stp_post_6", "work": WORK, "content": [{"type": "text", "text": "read notes"}]})
        b.send({"t": "post", "id": "stp_post_b1", "work": "trn_brain_b", "content": [{"type": "text", "text": "read notes"}]})
        first_ask = [e for e in d.until("ask") if e["t"] == "ask"][0]
        second_ask = [e for e in b.until("ask") if e["t"] == "ask"][0]
        expect(first_ask["ask"] != second_ask["ask"] and first_ask["work"] == WORK and second_ask["work"] == "trn_brain_b",
               "both sessions hold an ask at once, each on its own wire", (first_ask, second_ask))
        b.send({"t": "answer", "id": "stp_answer_b", "ask": second_ask["ask"], "content": "the second's", "is_error": False})
        said_b = [e["text"] for e in b.until("idle") if e["t"] == "said"]
        d.send({"t": "answer", "id": "stp_answer_2", "ask": first_ask["ask"], "content": "the first's", "is_error": False})
        said_a = [e["text"] for e in d.until("idle") if e["t"] == "said"]
        expect(said_b == ["The file says: the second's"] and said_a == ["The file says: the first's"],
               "each session's call is answered by its own session's answer", (said_a, said_b))
        for driver in (d, b):
            seen += driver.lines
            driver.close()
        eventually(lambda: not harnesses(stack), "the closed sessions' programs to end")

        # ————— a new process resumes the session —————
        d = Driver(c, "brain-two")
        d.expect("hello", "a new process says hello")
        d.send({"t": "start", "gen": 5, "session": first, "config": {"model": "gemini-4-neon"}, "system": SYSTEM,
                "tools": [FILES], "pending": ["stp_post_1", "stp_never"]})
        resumed = d.expect("started", "a resume answers started")
        expect(resumed == {"t": "started", "session": first, "fresh": False, "held": [], "version": "1.5.28"},
               "the resumed session is the same, and held names none, since agy returns no prompt's id", resumed)
        said = [e["text"] for e in fresh_turn(d, "trn_brain_2", "stp_post_7", "say hello") if e["t"] == "said"]
        expect(said and f"session {first}, opened by resume, model gemini-4-neon, effort high, mode default, tools " in said[0]
               and re.search(TOOLS + "blocks 1, earlier 6, instructions " + re.escape(json.dumps(PREAMBLE + SYSTEM)), said[0]),
               "the new process holds the session's history, with the new model, the start's tools and instructions",
               said)
        seen += d.lines
        d.close()

        # ————— a resume the program answers by loading —————
        d = Driver(c, "brain-loaded", LOADING)
        d.expect("hello", "a process of the loading row says hello")
        d.send({"t": "start", "gen": 6, "session": first, "config": {}, "system": SYSTEM, "tools": [FILES]})
        loaded = d.expect("started", "a resume agy answers by loading answers started")
        expect(loaded == {"t": "started", "session": first, "fresh": False, "held": [], "version": "1.5.28"},
               "the loaded session is the same, holding none", loaded)
        turn = fresh_turn(d, "trn_brain_3", "stp_post_8", "say hello")
        said = [e["text"] for e in turn if e["t"] == "said"]
        expect(turn[0] == {"t": "accepted", "id": "stp_post_8"} and len(said) == 1 and f"session {first}, opened by load," in said[0] and "earlier 7," in said[0]
               and "".join(e["delta"] for e in turn if e["t"] == "text") == said[0],
               "the load's replay never reaches the wire: the next turn shows its own reply alone", turn)
        seen += d.lines
        d.close()

        # ————— the program's own questions in a turn —————
        d = Driver(c, "brain-asked")
        d.expect("hello", "a process to be asked something says hello")
        d.send({"t": "start", "gen": 6, "config": {}, "tools": [FILES]})
        d.expect("started", "it starts")
        d.send({"t": "work", "id": "stp_work_ask", "work": WORK})
        d.expect("accepted", "its work is accepted")
        d.send({"t": "post", "id": "stp_post_ask", "work": WORK, "content": [{"type": "text", "text": "ask first"}]})
        got = d.until("ask")
        expect(not [e for e in got if e["t"] == "question"]
               and json.loads(probe_run(c, "permission", 'cat "$HOME/permission.json"')) == {"outcome": {"outcome": "selected", "optionId": "allow"}},
               "agy's prompt for a call of CYFR's own server is settled by its own allow, and the call is CYFR's ask", got)
        d.send({"t": "answer", "id": "stp_answer_ask", "ask": got[-1]["ask"], "content": "two lines", "is_error": False})
        d.expect("accepted", "the ask's answer is accepted")
        expect([e["text"] for e in d.until("idle") if e["t"] == "said"] == ["The file says: two lines"], "and the call goes on")
        questions(c, stack, d, 6,
                  {"kind": "permission", "text": "echo hi > made.txt", "decline": False,
                   "options": [{"id": "allow", "label": "Allow", "is": "allow_once"}, {"id": "deny", "label": "Deny", "is": "reject_once"}],
                   "about": {"name": "run_command", "kind": "run", "detail": "echo hi > made.txt"}},
                  {"kind": "form", "text": "The agent has 2 questions.", "decline": True, "form": {"fields": [
                      {"name": "q1", "title": "Which package manager?", "type": "enum",
                       "options": [{"value": "1", "label": "Bun"}, {"value": "2", "label": "npm"}]},
                      {"name": "q1_other", "title": "Other", "description": "Optional free-form answer to: Which package manager?", "type": "string"},
                      {"name": "q2", "title": "Which tests?", "type": "enums",
                       "options": [{"value": "1", "label": "unit"}, {"value": "2", "label": "e2e"}]},
                      {"name": "q2_other", "title": "Other", "description": "Optional free-form answer to: Which tests?", "type": "string"}]}},
                  {"q1": "2", "q2": ["1", "2"], "q2_other": "FORM-VALUE-MINE"}, "FORM-VALUE-MINE")
        seen += d.lines

        # ————— a session the folder does not hold —————
        d = Driver(c, "brain-three")
        d.expect("hello", "another process says hello")
        d.send({"t": "start", "gen": 7, "session": str(uuid.uuid4()), "config": {}})
        d.expect("gone", "a resume of a session the folder does not hold is gone")
        d.send({"t": "start", "gen": 8, "config": {}, "tools": [FILES]})
        third = d.expect("started", "a fresh start runs after gone")["session"]
        fresh_turn(d, "trn_brain_4", "stp_post_9", "say hello")

        # ————— forget —————
        kept = (database(second), logs(first), logs(second)) + SHARED + (SIGNIN,)
        expect(all(home_has(c, f) for f in (database(first),) + kept),
               "both sessions, their logs, the shared index and the sign-in are in the folder (a positive control)")
        for obx in ("obx_1", "obx_again"):
            d.send({"t": "forget", "id": obx, "session": first})
            expect(d.expect("forgot", "forget is answered, and again of one already absent") == {"t": "forgot", "id": obx, "session": first},
                   "by its id and the session")
        expect(not home_has(c, database(first)), "the forgotten session is gone")
        expect(all(home_has(c, f) for f in kept),
               "another session, the index every session shares and the sign-in stay, and the logs agy keeps")
        d.send({"t": "forget", "id": "obx_2", "session": third})
        expect(d.expect("refused", "the running session is not forgotten")["id"] == "obx_2", "by its id")
        expect(home_has(c, database(third)), "the running session stays")
        seen += d.lines
        d.close()

        # ————— a command the wire refuses ends the driver —————
        for i, refused in enumerate(r for r in VECTORS["refuse"] if r["from"] == "holder"):
            r = Driver(c, f"brain-refused-{i}")
            r.expect("hello", "a driver to refuse a command")
            status, answer = c.send(OWNER, r.session, [refused["line"]])
            expect(status == 200, f"the line is written: {refused['name']}", answer)
            lines, _after, running = c.lines_until(OWNER, r.session, lambda got: False, r.after, timeout_s=TIMEOUT_S)
            expect(not running and lines == [ending("broken")], f"the driver ends on it and writes only its ending, broken: {refused['name']}", lines)
            r.close()
        for key, start in (("brain-unlisted-access", {"t": "start", "gen": 9, "config": {"access": "default"}, "tools": [FILES]}),
                           ("brain-unlisted-access-resumed", {"t": "start", "gen": 9, "session": second, "config": {"access": "auto"}})):
            r = Driver(c, key)
            r.expect("hello", f"{key}: a driver to refuse a start it cannot honour")
            status, answer = c.send(OWNER, r.session, [json.dumps(start)])
            expect(status == 200, f"{key}: the start is written", answer)
            lines, _after, running = c.lines_until(OWNER, r.session, lambda got: False, r.after, timeout_s=TIMEOUT_S)
            expect(not running and lines == [ending("unfit")], f"{key}: the start ends the driver and writes only its ending, unfit", lines)
            r.close()
        eventually(lambda: not harnesses(stack), "no program to run for a refused start")

        # ————— nothing of stderr, the folder, the tier or the sign-in —————
        expect(home_has(c, "notes.md") and home_has(c, SIGNIN),
               "the program kept its folder's canary and its sign-in (a positive control)")
        for canary in CANARIES:
            expect(not any(canary in line for line in seen), f"no line of the driver's carries {canary}")

        # ————— on a terminal the program runs unchanged —————
        status, opened = c.open(OWNER, PROGRAM["name"], key="brain-terminal", mode="terminal", argv=[], home_id=HOME,
                                rows=24, cols=80)
        expect(status == 200, "a terminal of the brain row opens", opened)
        read, _after, _running = c.output_until(OWNER, opened["session"], lambda got: b"not acp" in got)
        expect(b"not acp" in read and b'"t":"hello"' not in read,
               "the terminal shows the program's own words, not the wire: it ran unchanged", read[-400:])
        print("PASS: Antigravity's brain driver runs beside its program in a kept folder")
    finally:
        stack.down()


if __name__ == "__main__":
    main()
