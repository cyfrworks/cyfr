#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""OpenAI Codex's brain driver runs beside its harness in a kept folder of the backends image.

Driven only by requests signed as CYFR signs them (harness.py), as the
holder (`Opus.Brain`) drives it: an owner whose one program is a brain row,
`cyfr-codex` followed by the harness's command, kept. The harness is
fake-openai-codex.mjs, a stand-in for Codex's app-server speaking the lines
the app-server was proved to speak, which keeps its threads in the folder
as Codex does. Every line the driver writes is read against the wire's
vectors (tests/fixtures/brain_wire.json): its message is one of the events,
with exactly its members.

- A run session's first line is the driver's `hello`, naming the wire's
  version and a boot of its own; `models` with no harness running starts an
  app-server for the listing alone and leaves no process of it, and lists the
  one access the driver honours, full access with no approvals, and each
  model with its own efforts.
- `status` is answered from the program's own documented commands, run one
  at a time and gone after: that it is there, its version, its account
  and plan by an app-server's `account/read`, and that its driver offers
  a check.
- A `check` of a model is `ready` after one prompt to that model, in a
  thread Codex does not keep, started read-only, never asking and with
  every switch for something that runs off, and leaves no process and no
  thread.
- A start runs the app-server and starts a thread with the start's tools as
  the image's own stub, an MCP server beside the person's of the same name,
  its system prompt as developer instructions, its model,
  and, in the full access it names, Codex's own sandbox and asking off, and
  `started` names the new thread; a work writes nothing; a post is a turn,
  streamed as `text` and said whole, the start's effort its own, its own
  command shown by name only, its usage the
  thread's total, and its `idle` naming the post, every event naming the
  post's work.
- A post while the turn works is added to it (`turn/steer`), and the turn's
  `idle` names both posts.
- An ask of CYFR's tool comes through the stub with its arguments, held, and
  is answered by an `answer`, which reaches Codex as the call's result.
- What Codex asks the person in a turn is their question, in Codex's words
  and with its own choices: a choice and a decline reach Codex as its
  answers, once; a question the program withdraws is unasked; and one a
  Stop finds waiting is answered by nobody, the turn interrupted and the
  thread left in Codex's way.
- A start of a session the person's packs are bound into
  (/run/cyfr/scrolls, held and named as Opus holds them) names each pack's
  `skills/` to Codex before the thread starts, and a turn's post lists the
  skills of each and reaches one by the name Codex gives it.
- A new process, started resuming the thread with no access named, holds
  it with its own start's tools, and `held` names the post Codex reads back
  in it and not one it never had.
- A resume of a thread Codex's whole listing lacks is `gone`, and a fresh
  start runs in the same driver.
- `forget` has Codex delete that thread, touches nothing Codex leaves of it,
  and leaves another thread's and the sign-in; asked again it is refused,
  `uncertain`; the running thread is not forgotten.
- Every command line the vectors refuse (their `refuse` lines from the
  holder) ends the driver, its one line its `ending`, `broken`; a start
  naming an access the driver does not list, fresh or resuming, ends it
  with `unfit`.
- Nothing of the harness's standard error, its folder, its sign-in or its
  account reaches a line of the driver's.
- On a terminal, the driver runs the harness's command unchanged: the
  harness's own words, not the wire, are what the terminal shows.

Prerequisites: harness.py's. Usage: tests/locus-backends-image/brain_openai_codex.py IMAGE
"""

import json
import os
import sys
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import ROOT, Stack, ending, eventually, expect, owner_of, probe, require_docker  # noqa: E402
from packs import held  # noqa: E402

with open(os.path.join(ROOT, "tests", "fixtures", "brain_wire.json"), encoding="utf-8") as _vectors:
    VECTORS = json.load(_vectors)
EVENTS = VECTORS["events"]

OWNER = owner_of("brain-openai-codex")
HOME = "mcp_brain-openai-codex"
FAKE = "fake-openai-codex.mjs"
PROGRAM = {"name": "brain", "command": f"cyfr-codex node /probe/{FAKE}", "env": {}, "home": "kept", "packs": True}
CANARIES = ("FAKE-STDERR-CANARY", "FAKE-FOLDER-CANARY", "FAKE-ACCOUNT-CANARY")
# A tool row shows its command and its diff, so the name of a credentials
# file may appear as an own start's detail and nowhere else; its contents
# never. The fake's own command names the
# sign-in file (fake-openai-codex.mjs), so the name is held to that one place
# (beside_start_detail) and its contents stay a canary above.
SIGNIN_NAME = "auth.json"
SIGNIN_TOOL = "commandExecution"


def beside_start_detail(lines, name, tool):
    """The lines of the driver's that carry `name` anywhere but in the detail of an own start of `tool`."""
    wrong = []
    for line in lines:
        if name not in line:
            continue
        try:
            event = json.loads(line)
        except ValueError:
            wrong.append(line)
            continue
        rest = {member: value for member, value in event.items() if member != "detail"}
        if not (event.get("t") == "own" and event.get("phase") == "start" and event.get("name") == tool
                and name in str(event.get("detail", "")) and name not in json.dumps(rest)):
            wrong.append(line)
    return wrong
FILES = {
    "name": "files",
    "description": "Read the athanor's files",
    "parameters": {"type": "object", "properties": {"action": {"type": "string"}, "path": {"type": "string"}},
                   "required": ["action", "path"]},
}
SYSTEM = "You are a crew member of this athanor."
WORK = "trn_brain_1"
TIMEOUT_S = 60
# The person's packs switched on, as the keeper binds them at
# /run/cyfr/scrolls: one named by its manifest, one by its folder, and one
# holding no skill.
PACKS = {
    "notes/README.md": (b"a pack of no skill\n", False),
    "pstack/.claude-plugin/plugin.json": (b'{"name": "pstack"}\n', False),
    "pstack/skills/poteto-mode/SKILL.md": (b"---\nname: poteto-mode\ndescription: be exact\n---\nSay what changed, then stop.\n",
                                           False),
    "taste/skills/taste/SKILL.md": (b"Make it plain.\n", False),
}


class Driver:
    """One run session of the driver, spoken to as the holder speaks to it."""

    def __init__(self, c, key, packs=None):
        """Opens a run session of `key`; given `packs`, with those packs held and named, as Opus opens one."""
        self.c = c
        lifetime, digest = held(c, OWNER, PROGRAM["name"], key, HOME, packs) if packs else (None, None)
        status, opened = c.open(OWNER, PROGRAM["name"], key=key, argv=[], home_id=HOME, lifetime=lifetime,
                                packs=digest)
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


def home_has(c, path):
    """Whether the brain row's folder holds `path` (a shell pattern), as a probe program run in the same
    kept home, under the same uid, finds it."""
    client = c.mcp(OWNER, "probe", key="folder", home_id=HOME)
    status, answer = client.call("run", {"argv": ["/bin/sh", "-c", f'for f in "$HOME"/{path}; do test -e "$f" && echo present && exit; done; echo absent']})
    result = (answer or {}).get("result") or {}
    expect(status == 200 and not result.get("isError") and "content" in result, f"the probe of {path} runs", answer)
    word = json.loads(result["content"][0]["text"])["stdout"].strip()
    expect(word in ("present", "absent"), f"the probe of {path} answers", word)
    return word == "present"


def rollout(thread):
    return f".codex/sessions/2026/11/18/rollout-*-{thread}.jsonl"


def snapshot(thread):
    return f".codex/shell_snapshots/{thread}.*"


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: brain_openai_codex.py IMAGE")
    require_docker()
    stack = Stack("locus-backends-brain-openai-codex", sys.argv[1])
    seen = []
    try:
        stack.up()
        processes = stack.exec("ps -p 1 -o pid=")
        expect(processes.returncode == 0 and processes.stdout.strip() == "1",
               "ps can inspect a process in the backends image for Codex's terminal", processes.stderr)
        c = stack.controller()
        expect(c.hello()[0] == 200, "the backends service is greeted")
        status, synced, _ = c.sync(OWNER, [PROGRAM, probe(home="kept")])
        expect(status == 200, "an owner of the brain row, kept, is synced", synced)

        # ————— hello, and a listing with no harness running —————
        d = Driver(c, "brain-one")
        hello = d.expect("hello", "the driver's first line is its hello")
        expect(hello["v"] == VECTORS["version"] and hello["driver"] == "cyfr-codex" and len(hello["boot"]) == 32,
               "hello names the wire's version, the driver and a boot of its own", hello)
        d.send({"t": "status", "id": "sts_1"})
        stands = d.expect("status", "status is answered by the program's own documented commands")
        expect(stands == {"t": "status", "id": "sts_1", "program": "available", "version": "0.169.0", "account": "signed_in",
                          "plan": "plus", "offers": ["check"]},
               "it is there, at the version it names, signed in and on its plan by account/read", stands)
        eventually(lambda: not harnesses(stack), "the status's program to end")
        d.send({"t": "models", "id": "mdl_1"})
        listed = d.expect("models", "models with no harness running is listed from an app-server of its own")
        expect([m["id"] for m in listed["models"]] == ["fake-sol", "fake-mini"]
               and [m["efforts"] for m in listed["models"]] == [["low", "high"], ["medium", "xhigh"]]
               and listed["access"] == [{"id": "full-access", "name": "Full access, no approvals"}],
               "the listing is Codex's, each model with the efforts it takes, and the driver's one "
               "access",
               listed)
        eventually(lambda: not harnesses(stack), "the listing's app-server to end")

        # ————— a check of a model —————
        d.send({"t": "check", "id": "chk_1", "model": "fake-mini"})
        expect(d.expect("ready", "a check of a model is answered ready") == {"t": "ready", "id": "chk_1"}, "by its id")
        eventually(lambda: not harnesses(stack), "the check's app-server to end")
        expect(home_has(c, ".codex/fake-checked/fake-mini") and not home_has(c, ".codex/fake-checked/fake-sol")
               and not home_has(c, ".codex/fake-checked/none"),
               "the model asked is the one the program was given, and no other")
        expect(not home_has(c, ".codex/sessions/2026/11/18/rollout-*"), "the check kept no thread")

        # ————— a start, a work and a post —————
        d.send({"t": "start", "gen": 4, "config": {"model": "fake-mini", "effort": "xhigh", "access": "full-access"},
                "system": SYSTEM, "tools": [FILES]})
        started = d.expect("started", "a fresh start answers started")
        expect(started.get("version") == "0.169.0", "the start names the version the program names", json.dumps(started))
        thread = started["session"]
        expect(started["fresh"] is True and started["held"] == [] and len(thread) == 36, "a new thread holding nothing",
               started)
        d.send({"t": "work", "id": "stp_work_1", "work": WORK})
        expect(d.expect("accepted", "the work is accepted, writing nothing")["id"] == "stp_work_1", "by the work's id")
        d.send({"t": "post", "id": "stp_post_1", "work": WORK, "content": [{"type": "text", "text": "say hello"}]})
        turn = d.until("idle")
        expect(turn[0] == {"t": "accepted", "id": "stp_post_1"}, "the post is accepted first, once Codex took it", turn[0])
        streamed = "".join(e["delta"] for e in turn if e["t"] == "text")
        said = [e["text"] for e in turn if e["t"] == "said"]
        expect(said and streamed == said[0]
               and f"thread {thread}, model fake-mini, effort xhigh, tools files, policy never/danger-full-access" in said[0]
               and f'instructions "{SYSTEM}"' in said[0],
               "the reply streams and is said whole; the thread runs the start's tools, model and prompt in the box's "
               "policy, the effort per turn", said)
        expect([(e["name"], e["phase"]) for e in turn if e["t"] == "own"]
               == [("commandExecution", "start"), ("commandExecution", "end")],
               "Codex's own command is shown by name only", turn)
        usage = [e for e in turn if e["t"] == "usage"]
        expect(len(usage) == 2 and all(u["total"] == thread and u["accounting"] == "complete" for u in usage)
               and usage[-1]["models"][0]["model"] == "fake-mini"
               and usage[-1]["models"][0]["counts"]["input_tokens"] == 12
               and usage[-1]["models"][0]["counts"]["cache_read_tokens"] == 5
               and usage[-1]["models"][0]["counts"]["cache_write_tokens"] == 2,
               "each total Codex sends is the thread's, under the thread's model, its counts by the wire's names", usage)
        expect(turn[-1]["answered"] == ["stp_post_1"] and turn[-1]["stop"] == "end_turn",
               "idle names the post Codex named in the turn", turn[-1])
        expect(all(e.get("work") == WORK and e.get("gen") == 4 for e in turn[1:]),
               "every event of the turn names the post's work and the start's gen", turn)

        # ————— a post while the turn works is added to it —————
        d.send({"t": "post", "id": "stp_post_2", "work": WORK, "content": [{"type": "text", "text": "slow one"}]})
        expect(d.expect("accepted", "the slow post is accepted")["id"] == "stp_post_2", "by its id")
        expect(d.expect("text", "its turn streams a first part")["delta"] == "Starting", "the first part")
        d.send({"t": "post", "id": "stp_post_3", "work": WORK, "content": [{"type": "text", "text": "the steer"}]})
        steered = d.until("idle")
        expect(steered[0] == {"t": "accepted", "id": "stp_post_3"}
               and "Read the steer: the steer" in [e["text"] for e in steered if e["t"] == "said"]
               and steered[-1]["answered"] == ["stp_post_2", "stp_post_3"],
               "the post is steered into the turn, and the turn's idle names both posts", steered)

        # ————— an ask of CYFR's tool, answered by its id —————
        d.send({"t": "post", "id": "stp_post_4", "work": WORK, "content": [{"type": "text", "text": "read notes"}]})
        asked = [e for e in d.until("ask") if e["t"] == "ask"][0]
        expect(asked["name"] == "files" and asked["arguments"] == {"action": "read", "path": "notes.txt"}
               and len(asked["ask"]) == 36 and asked["work"] == WORK,
               "an ask names CYFR's tool as CYFR names it, an id of its own, its arguments and its work", asked)
        d.send({"t": "answer", "id": "stp_answer_1", "ask": asked["ask"], "content": "three lines", "is_error": False})
        answered = d.until("idle")
        said = [e["text"] for e in answered if e["t"] == "said"]
        expect(answered[0] == {"t": "accepted", "id": "stp_answer_1"} and "The file says: three lines" in said,
               "the answer reaches Codex as the call's result", answered)
        seen += d.lines
        d.close()
        eventually(lambda: not harnesses(stack), "the closed session's app-server to end")

        # ————— the person's packs, loaded by the program as its own —————
        d = Driver(c, "brain-packs", packs=PACKS)
        d.expect("hello", "a process with the person's packs says hello")
        d.send({"t": "start", "gen": 4, "config": {}, "system": SYSTEM})
        d.expect("started", "a start with the packs answers started")
        d.send({"t": "work", "id": "stp_work_packs", "work": "trn_brain_packs"})
        d.expect("accepted", "its work is accepted")
        d.send({"t": "post", "id": "stp_post_skills", "work": "trn_brain_packs", "content": [{"type": "text", "text": "skills"}]})
        said = [e["text"] for e in d.until("idle") if e["t"] == "said"]
        expect(said == ["Skills: pstack:poteto-mode, taste."],
               "the program lists the skills of each pack it was given, under the names it gives them", said)
        d.send({"t": "post", "id": "stp_post_use", "work": "trn_brain_packs",
                "content": [{"type": "text", "text": "use pstack:poteto-mode"}]})
        said = [e["text"] for e in d.until("idle") if e["t"] == "said"]
        expect(said == ["Using pstack:poteto-mode: Say what changed, then stop."],
               "a turn's post reaches a pack's skill by its name", said)
        seen += d.lines
        d.close()
        eventually(lambda: not harnesses(stack), "the packs session's app-server to end")

        # ————— a new process resumes the thread —————
        d = Driver(c, "brain-two")
        d.expect("hello", "a new process says hello")
        d.send({"t": "start", "gen": 4, "session": thread, "config": {"model": "fake-sol"}, "system": SYSTEM,
                "pending": ["stp_post_1", "stp_never"], "tools": [{**FILES, "name": "notes"}]})
        resumed = d.expect("started", "a resume answers started")
        expect(resumed == {"t": "started", "session": thread, "fresh": False, "held": ["stp_post_1"], "version": "0.169.0"},
               "the resumed thread is the same, and held names the post its rollout holds", resumed)
        d.send({"t": "work", "id": "stp_work_2", "work": "trn_brain_2"})
        d.expect("accepted", "the resumed thread's work is accepted")
        d.send({"t": "post", "id": "stp_post_5", "work": "trn_brain_2", "content": [{"type": "text", "text": "say hello"}]})
        said = [e["text"] for e in d.until("idle") if e["t"] == "said"]
        expect(said and f"thread {thread}, model fake-sol" in said[0] and "tools notes" in said[0]
               and "policy never/danger-full-access" in said[0],
               "the new process runs the thread with the new model, this start's tools and the first access's policy",
               said)

        # ————— a thread the folder does not hold —————
        seen += d.lines
        d.close()
        d = Driver(c, "brain-three")
        d.expect("hello", "another process says hello")
        d.send({"t": "start", "gen": 5, "session": str(uuid.uuid4()), "config": {}})
        d.expect("gone", "a resume of a thread the folder does not hold is gone")
        d.send({"t": "start", "gen": 6, "config": {}, "tools": [FILES]})
        other = d.expect("started", "a fresh start runs after gone")["session"]
        d.send({"t": "work", "id": "stp_work_3", "work": "trn_brain_3"})
        d.expect("accepted", "its work is accepted")
        d.send({"t": "post", "id": "stp_post_6", "work": "trn_brain_3", "content": [{"type": "text", "text": "say hello"}]})
        d.until("idle")

        # ————— forget —————
        expect(home_has(c, rollout(thread)) and home_has(c, snapshot(thread)) and home_has(c, rollout(other))
               and home_has(c, ".codex/auth.json"),
               "both threads' rollouts, the first's snapshot and the sign-in are in the folder (a positive control)")
        d.send({"t": "forget", "id": "obx_1", "session": thread})
        expect(d.expect("forgot", "forget is answered") == {"t": "forgot", "id": "obx_1", "session": thread},
               "by its id and the thread")
        expect(not home_has(c, rollout(thread)) and home_has(c, snapshot(thread)),
               "the forgotten thread's rollout is gone from the folder, and what Codex leaves of it is not the driver's to remove")
        d.send({"t": "forget", "id": "obx_again", "session": thread})
        expect(d.expect("refused", "a thread Codex lists no more is no removal it confirmed").get("why") == "uncertain", "it is uncertain")
        expect(home_has(c, rollout(other)) and home_has(c, snapshot(other)) and home_has(c, ".codex/auth.json"),
               "another thread and the sign-in stay")
        d.send({"t": "forget", "id": "obx_2", "session": other})
        expect(d.expect("refused", "the running thread is not forgotten")["id"] == "obx_2", "by its id")

        # ————— what Codex asks the person is their question —————
        def question(id, words):
            d.send({"t": "post", "id": id, "work": "trn_brain_3", "content": [{"type": "text", "text": words}]})
            return [e for e in d.until("question") if e["t"] == "question"][0]
        asked = question("stp_post_7", "approve")
        expect(asked["kind"] == "permission" and asked["work"] == "trn_brain_3"
               and [(o["label"], o["is"]) for o in asked["options"]] == [("Yes, proceed", "allow_once"),
               ("Yes, and don't ask again for commands that start with `touch out.txt`", "allow_always"),
               ("No, and tell Codex what to do differently", "reject_once")],
               "a command's approval is the person's, with Codex's own choices in its order", asked)
        d.send({"t": "reply", "id": "rpl_1", "question": asked["question"], "outcome": "chosen", "choice": "0"})
        turn = d.until("idle")
        said = [json.loads(e["text"][len("answered "):]) for e in turn if e["t"] == "said" and e["text"].startswith("answered ")]
        expect(turn[0] == {"t": "accepted", "id": "rpl_1"} and said == [{"decision": "accept"}],
               "the choice reaches Codex as its answer", turn)
        asked = question("stp_post_8", "form")
        expect(asked["kind"] == "form" and asked["decline"] is True and [f["name"] for f in asked["form"]["fields"]] == ["colour", "name"],
               "a server's form is the person's form", asked)
        d.send({"t": "reply", "id": "rpl_2", "question": asked["question"], "outcome": "declined"})
        turn = d.until("idle")
        said = [json.loads(e["text"][len("answered "):]) for e in turn if e["t"] == "said" and e["text"].startswith("answered ")]
        expect(turn[0] == {"t": "accepted", "id": "rpl_2"} and said == [{"action": "decline", "content": None, "_meta": None}],
               "a decline reaches Codex as its own", turn)
        asked = question("stp_post_9", "withdraw")
        turn = d.until("idle")
        expect([e for e in turn if e["t"] == "unasked"] == [{"t": "unasked", "gen": 6, "work": "trn_brain_3", "question": asked["question"]}],
               "a question the server withdrew is unasked", turn)
        d.send({"t": "reply", "id": "rpl_3", "question": asked["question"], "outcome": "declined"})
        expect(d.expect("refused", "a reply to it reaches nothing")["id"] == "rpl_3", "by its id")
        question("stp_post_10", "hold")
        seen += d.lines
        d.close()
        eventually(lambda: not harnesses(stack), "the asking session's app-server to end")
        status, answer = c.mcp(OWNER, "probe", key="folder", home_id=HOME).call("run", {"argv": ["/bin/sh", "-c", 'cat "$HOME/.codex/fake-answered"']})
        answers = json.loads(answer["result"]["content"][0]["text"])["stdout"].split()
        expect(home_has(c, ".codex/fake-left") and len(answers) == 2,
               "the question a Stop found waiting was answered by nobody, its turn interrupted and the thread left", answers)

        # ————— a command the wire refuses ends the driver —————
        for i, refused in enumerate(r for r in VECTORS["refuse"] if r["from"] == "holder"):
            r = Driver(c, f"brain-refused-{i}")
            r.expect("hello", "a driver to refuse a command")
            status, answer = c.send(OWNER, r.session, [refused["line"]])
            expect(status == 200, f"the line is written: {refused['name']}", answer)
            lines, _after, running = c.lines_until(OWNER, r.session, lambda got: False, r.after, timeout_s=TIMEOUT_S)
            expect(not running and lines == [ending("broken")], f"the driver ends on it and writes only its ending, broken: {refused['name']}", lines)
            r.close()
        for key, start in (("brain-unlisted-access", {"t": "start", "gen": 7, "config": {"access": "workspace-write"}, "tools": [FILES]}),
                           ("brain-unlisted-access-resumed", {"t": "start", "gen": 7, "session": other, "config": {"access": "default"}})):
            r = Driver(c, key)
            r.expect("hello", f"{key}: a driver to refuse an unlisted access")
            status, answer = c.send(OWNER, r.session, [json.dumps(start)])
            expect(status == 200, f"{key}: the start is written", answer)
            lines, _after, running = c.lines_until(OWNER, r.session, lambda got: False, r.after, timeout_s=TIMEOUT_S)
            expect(not running and lines == [ending("unfit")], f"{key}: a start naming an access the driver does not list ends it and writes only its ending, unfit", lines)
            r.close()

        # ————— nothing of stderr, the folder, the sign-in or the account —————
        expect(home_has(c, ".codex/auth.json") and home_has(c, snapshot(other)),
               "the harness kept its folder's canaries, in its sign-in and its snapshot (a positive control)")
        for canary in CANARIES:
            expect(not any(canary in line for line in seen), f"no line of the driver's carries {canary}")
        expect(any(SIGNIN_NAME in line for line in seen),
               f"the harness's own command names {SIGNIN_NAME} on the wire (a positive control for the check below)")
        wrong = beside_start_detail(seen, SIGNIN_NAME, SIGNIN_TOOL)
        expect(not wrong, f"{SIGNIN_NAME} is on the wire only as the detail of an own start of {SIGNIN_TOOL}", wrong)

        # ————— on a terminal the harness runs unchanged —————
        status, opened = c.open(OWNER, PROGRAM["name"], key="brain-terminal", mode="terminal", argv=[], home_id=HOME,
                                rows=24, cols=80)
        expect(status == 200, "a terminal of the brain row opens", opened)
        read, _after, _running = c.output_until(OWNER, opened["session"], lambda got: b"not app-server" in got)
        expect(b"not app-server" in read and b'"t":"hello"' not in read,
               "the terminal shows the harness's own words, not the wire: it ran unchanged", read[-400:])
        print("PASS: OpenAI Codex's brain driver runs beside its harness in a kept folder")
    finally:
        stack.down()


if __name__ == "__main__":
    main()
