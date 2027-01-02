#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Claude Code's brain driver runs its sessions by Anthropic's Agent SDK in a kept folder of the backends image.

Driven only by requests signed as CYFR signs them (harness.py), as CYFR
drives a brain: an owner whose one program is a brain row,
`cyfr-claude-code` followed by the person's own Claude Code, kept. The
driver, its bridge and `cyfr-stub` are the image's, the SDK is fetched into
each folder by the driver's own update, from npm's registry through the box's
own way out, and Claude Code is
fake-claude.mjs, a stand-in that speaks to the SDK as Claude Code 2.1.353 was
seen to, and refuses to start without the options each kind of run needs.
Every line the driver writes is read against the wire's vectors
(contracts/vectors/brain_wire.json): its message is one of the events, with
exactly its members.

- Without the SDK the program is there and needs an update: nothing is
  listed or started. The update fetches it at the pin's version,
  whatever registry the person's npm is set to, and leaves nothing beside it.
- What Node compiled of the SDK is kept beside it by the first run, and the
  next one takes it as it is.
- `status` is answered from the program's own documented commands, and `models`
  from a query that sends nothing and keeps nothing. No process of either is
  left.
- A start carries its model, effort, instructions and packs, a post is
  streamed and said whole, its usage each model's, and `idle` names it.
- CYFR's tools are one server beside the person's own, named as none of
  theirs is and holding the start's tools alone, which are in the prompt
  without a search, as no other server's are; its call is passed up as an
  ask, whose answer reaches Claude Code through `cyfr-stub`.
- What Claude Code asks the person is carried to them as a question and
  waits: a tool of its own, allowed once and run, or rejected and Claude going
  on; its questions as one form and a server's form, each declined; one
  Claude Code stops waiting on, unasked; and one the session is closed on,
  answered by nobody, with no process left.
- A resume holds the session under its own instructions, and `held` names the
  post its history holds. One the folder does not hold is `gone`; one whose
  folder is not there or cannot be listed is `uncertain`, and never gone.
- `forget` removes that session and its subagents' folder, and leaves
  another's, the plans and the sign-in; one it cannot confirm is refused
  `uncertain`.
- Another athanor, another person or the same one in another CYFR, runs in a
  folder and under a sign-in of its own: the first's session is not there,
  and without a sign-in of its own its turn is refused.
- A row whose program is not there, or is not Claude Code, runs nothing in
  its place.
- Every command line the vectors refuse ends the driver, `broken`.
- Nothing of Claude Code's standard error, its folder, its account or its
  sign-in reaches a line of the driver's.
- On a terminal, the driver runs the program's command unchanged.

Prerequisites: harness.py's. Usage: tests/locus-backends-image/brain_claude_code.py IMAGE
"""

import json
import os
import sys
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import ROOT, Stack, ending, eventually, expect, owner_of, probe, read_output, require_docker  # noqa: E402
from packs import held  # noqa: E402

with open(os.path.join(ROOT, "contracts", "vectors", "brain_wire.json"), encoding="utf-8") as _vectors:
    VECTORS = json.load(_vectors)
EVENTS = VECTORS["events"]

OWNER, OTHER = owner_of("brain-claude-code"), owner_of("brain-claude-other")
HOME, OTHER_HOME = "mcp_brain-claude-code", "mcp_brain-claude-other"
FAKE = "/probe/fake-claude.mjs"
SDK = "@anthropic-ai/claude-agent-sdk"
CLAUDE = ".local/bin/claude"
PROGRAM = {"name": "brain", "command": "cyfr-claude-code claude", "env": {}, "home": "kept", "shared": True, "packs": True}
# Rows whose program is not Claude Code, or is not there.
WRONG = {"nowhere": "/probe/no-such-claude", "another": "/bin/true"}
CANARIES = ("FAKE-STDERR-CANARY", "FAKE-FOLDER-CANARY", "FAKE-SIGNIN-CANARY", "FAKE-ACCOUNT-CANARY")
FILES = {
    "name": "files",
    "description": "Read the athanor's files",
    "parameters": {"type": "object", "properties": {"action": {"type": "string"}, "path": {"type": "string"}},
                   "required": ["action", "path"]},
}
SYSTEM = "You are a crew member of this athanor."
WORK = "trn_brain_1"
LISTED = [("default", ["low", "medium", "high"]), ("fake-opus", ["low", "medium", "high", "max"]), ("fake-haiku", [])]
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

    def __init__(self, c, key, packs=None, owner=OWNER, home=HOME, program=PROGRAM["name"]):
        """Opens a run session of `key`, read past its hello; given `packs`, with those packs held and named, as
        Opus opens one."""
        self.c, self.owner = c, owner
        lifetime, digest = held(c, owner, program, key, home, packs) if packs else (None, None)
        status, opened = c.open(owner, program, key=key, argv=[], home_id=home, lifetime=lifetime, packs=digest)
        expect(status == 200 and opened["resumed"] is False, "a run session of the brain row opens fresh", opened)
        self.session = opened["session"]
        self.after = 0
        self.pending = []
        self.lines = []
        self.hello = self.expect("hello", f"{key}: the driver's first line is its hello")

    def send(self, command):
        status, answer = self.c.send(self.owner, self.session, [json.dumps(command)])
        expect(status == 200 and answer["status"] == "running", f"the driver takes {command['t']}", answer)

    def event(self):
        while not self.pending:
            lines, self.after, running = self.c.lines_until(self.owner, self.session, lambda got: got, self.after,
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

    def ask(self, t, **members):
        """The one answer to a command that is not a delivery's."""
        self.send({"t": t, "id": f"{t}_1", **members})
        return self.event()

    def start(self, **members):
        """The answer to a start, and a session that started given the work its posts are of."""
        self.send({"t": "start", "gen": 4, "config": {}, **members})
        answer = self.event()
        if answer["t"] == "started":
            expect(self.ask("work", work=WORK) == {"t": "accepted", "id": "work_1"}, "the work is bound")
        return answer

    def post(self, ident, words):
        self.send({"t": "post", "id": ident, "work": WORK, "content": [{"type": "text", "text": words}]})
        expect(self.event() == {"t": "accepted", "id": ident}, f"the post {words!r} is accepted", ident)

    def turn(self, ident, words):
        """A post's whole turn: its events after the post was accepted, and what it said."""
        self.post(ident, words)
        events = self.until("idle")
        return events, [e["text"] for e in events if e["t"] == "said"]

    def ended(self, why, what):
        """The driver's last event, once its process ended."""
        lines, self.after, running = self.c.lines_until(self.owner, self.session, lambda got: False, self.after,
                                                        timeout_s=TIMEOUT_S)
        self.lines += lines
        expect(not running and lines and lines[-1] == ending(why), what, lines)
        return [json.loads(line) for line in lines]

    def close(self):
        self.c.close(self.owner, self.session)


def programs(stack):
    """Every process of a bridge, of the stand-in or of the stub: what a driver starts, itself left out."""
    return [p["cmd"] for p in stack.processes()
            if any(word in p["cmd"] for word in (FAKE, CLAUDE, "bridge.mjs", "cyfr-stub")) and "cyfr-claude-code " not in p["cmd"]]


def folder(c, script, *args, owner=OWNER, home=HOME):
    """What `script` prints, run in the brain row's folder by a probe program of the same kept home, under the same
    uid: no other uid, root's in the container among them, reads inside a home."""
    client = c.mcp(owner, "probe", key="folder", home_id=home)
    status, answer = client.call("run", {"argv": ["/bin/sh", "-c", f'cd "$HOME" && {script}', "sh", *args]})
    result = (answer or {}).get("result") or {}
    ran = json.loads(result["content"][0]["text"]) if status == 200 and not result.get("isError") else {}
    expect(ran.get("status") == 0, f"the folder's probe runs: {script}", answer)
    return ran["stdout"].strip()


def plant(c, path, text, **whose):
    """Writes `text` to `path` in the folder, as the person would in the program's own terminal."""
    folder(c, 'mkdir -p "$(dirname "$2")" && printf %s "$1" > "$2"', text, path, **whose)


def of_session(c, session):
    """Every path of the folder whose name begins with the session's."""
    return folder(c, 'find .claude/projects -name "$1*"', session).split()


# The person's own servers, in the folder's `.claude.json` as Claude Code
# keeps them: the probe program, once under a name of its own and once under
# CYFR's server's name.
THEIRS = {"mcpServers": {name: {"type": "stdio", "command": "node", "args": ["/probe/probe-backend.mjs"],
                                "env": {"THEIR_SERVER": f"their {name}"}} for name in ("mine", "cyfr")}}
SIGN_IN = ".claude/.credentials.json"


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: brain_claude_code.py IMAGE")
    require_docker()
    stack = Stack("locus-backends-brain-claude-code", sys.argv[1])
    seen = []
    try:
        stack.up()
        c = stack.controller()
        expect(c.hello()[0] == 200, "the backends service is greeted")
        wrong = [{**PROGRAM, "name": name, "command": f"cyfr-claude-code {command}"} for name, command in WRONG.items()]
        for owner in (OWNER, OTHER):
            status, synced, _ = c.sync(owner, [PROGRAM, probe(home="kept", shared=True), *wrong])
            expect(status == 200, "an owner of the brain row, kept, is synced", synced)

        # ————— no session without the SDK, which an update fetches —————
        expect(sorted(read_output(stack.exec("ls -A /opt/cyfr/lib/claude-code"), "the pin's folder").split()) == ["bridge.mjs", "package-lock.json", "package.json"],
               "the image holds the SDK's pin and not the SDK")
        with open(os.path.join(ROOT, "apps/locus/keeper/cmd/cyfr-claude-code/sdk/package-lock.json"), encoding="utf-8") as lock:
            pinned = json.load(lock)["packages"][f"node_modules/{SDK}"]["version"]
        for owner, home in ((OWNER, HOME), (OTHER, OTHER_HOME)):
            folder(c, f'mkdir -p "$(dirname {CLAUDE})" && ln -s {FAKE} {CLAUDE}', owner=owner, home=home)
            plant(c, ".npmrc", "registry=http://127.0.0.1:9/\n@anthropic-ai:registry=http://127.0.0.1:9/\n", owner=owner, home=home)
            d = Driver(c, f"brain-sdk-{home}", owner=owner, home=home)
            needs = {"program": "outdated", "version": "2.1.353"}
            stands = d.ask("status")
            expect(stands == {"t": "status", "id": "status_1", **needs, "offers": ["update"]}, "without it the program needs an update", stands)
            refused = d.ask("models")
            expect(refused == {"t": "refused", "id": "models_1", **needs, "reason":
                               "Claude Code needs an update; choose Update on the Programs page."},
                   "without it no listing", refused)
            expect(folder(c, "ls -A .claude .local/share 2>/dev/null; true", owner=owner, home=home) == "", "and nothing of it ran")
            every = "find . -mindepth 1 -not -path './.local/share/cyfr/claude-code*' | sort"
            before = folder(c, f"mkdir -p .local/share/cyfr && {every}", owner=owner, home=home)
            for attempt in range(3):
                updated = d.ask("update")
                if updated["t"] == "updated":
                    break
            expect(updated == {"t": "updated", "id": "update_1", "change": "unchanged", "before": "2.1.353", "after": "2.1.353"},
                   "its update fetches the SDK", updated)
            place = f".local/share/cyfr/claude-code/node_modules/{SDK}"
            version = json.loads(folder(c, f"cat {place}/package.json", owner=owner, home=home))["version"]
            expect(version == pinned, "at the pin's version, from the lock's address and not the person's registry", version)
            expect(folder(c, f"ls {os.path.dirname(place)}", owner=owner, home=home) == "claude-agent-sdk", "without its Claude Code binaries")
            expect(folder(c, every, owner=owner, home=home) == before, "and nothing is written in the folder beside it")
            d.close()

        plant(c, ".claude.json", json.dumps(THEIRS))
        plant(c, SIGN_IN, '{"FAKE-SIGNIN-CANARY":"the sign-in a person made"}')

        # ————— a status and a listing —————
        d = Driver(c, "brain-one")
        expect(d.hello["v"] == VECTORS["version"] and d.hello["driver"] == "cyfr-claude-code" and len(d.hello["boot"]) == 32,
               "hello names the wire's version, the driver and a boot of its own", d.hello)
        stands = d.ask("status")
        expect(stands == {"t": "status", "id": "status_1", "program": "available", "version": "2.1.353",
                          "account": "signed_in", "offers": ["update"]},
               "it is there, at the version it names, signed in by its own auth status", stands)
        listed = d.ask("models")
        expect([(m["id"], m["efforts"]) for m in listed.get("models", [])] == LISTED
               and listed.get("access") == [{"id": "default", "name": "Default mode"}],
               "the listing is Claude Code's, each model with the efforts it takes, and the driver's one access", listed)
        expect(folder(c, "ls -A .claude") == ".credentials.json", "neither left a session or anything else")
        eventually(lambda: not programs(stack), "what each ran to end")
        compiled = "find .local/share/cyfr/claude-code/compiled -type f -printf '%i %s %p\\n' | sort"
        kept = folder(c, compiled)
        expect(len(kept.splitlines()) >= 1, "the first run keeps the SDK's compiled code beside it", kept)
        d.ask("models")
        eventually(lambda: not programs(stack), "a second listing to end")
        expect(folder(c, compiled) == kept, "and the next takes it as it is, writing none anew", kept)

        # ————— a start, a work and a post —————
        started = d.start(config={"model": "fake-haiku", "effort": "high"}, system=SYSTEM, tools=[FILES])
        session = started.get("session", "")
        expect(started == {"t": "started", "session": session, "fresh": True, "held": [], "version": "2.1.353"}
               and len(session) == 36, "a fresh start answers a new session holding nothing", started)
        refused = d.ask("post", work="trn_brain_other", content=[{"type": "text", "text": "say hello"}])
        expect(refused["t"] == "refused" and "why" not in refused, "a post of another work is refused", refused)
        turn, said = d.turn("stp_post_1", "say hello")
        streamed = "".join(e["delta"] for e in turn if e["t"] == "text")
        expect(said == [f'Hello from the stand-in: session {session}, model claude-fake-haiku-1, effort high, prompt "{SYSTEM}".']
               and streamed == said[0], "the reply streams and is said whole, under the start's own settings", said)
        usage = [e for e in turn if e["t"] == "usage"]
        expect(len(usage) == 1 and usage[0]["accounting"] == "complete"
               and {m["model"]: (m["counts"]["input_tokens"], m["counts"]["cache_read_tokens"]) for m in usage[0]["models"]}
               == {"claude-fake-haiku-1": (12, 5), "fake-side": (30, 0)},
               "the result's usage is each model's, the side request's included", usage)
        expect(turn[-1]["answered"] == ["stp_post_1"] and turn[-1]["stop"] == "end_turn",
               "idle names the post the result answered", turn[-1])
        expect(all(e.get("work") == WORK and e.get("gen") == 4 for e in turn),
               "every event of the turn names the post's work and the start's gen", turn)

        # ————— an ask of CYFR's tool, answered through the stub —————
        for ident, content, is_error, reads in (("stp_read", "three lines", False, "The file says: three lines"),
                                                ("stp_again", "not allowed", True, "CYFR refused: not allowed")):
            d.post(ident, "read notes")
            events = d.until("ask")
            expect(not any(e["t"] == "question" for e in events), "CYFR's own server is allowed by its name, and asks nothing", events)
            asked = events[-1]
            expect(asked["name"] == "files" and asked["arguments"] == {"action": "read", "path": "notes.txt"},
                   "an ask names CYFR's tool as CYFR names it, with its arguments", asked)
            answered = d.ask("answer", ask=asked["ask"], content=content, is_error=is_error)
            expect(answered == {"t": "accepted", "id": "answer_1"}, "the answer is taken", answered)
            said = [e["text"] for e in d.until("idle") if e["t"] == "said"]
            expect(said == [reads], "the answer reaches Claude Code through cyfr-stub as the tool's result", said)

        # ————— what another session wrote is told before the call it asks for —————
        expect(not any(e["t"] == "written" for e in events), "a call for CYFR's own post is nobody else's", events)
        d.post("stp_another", "another wrote")
        events = d.until("ask")
        expect([e["t"] for e in events if e["t"] in ("written", "ask")] == ["written", "ask"],
               "that another session wrote comes before the call that follows from it", events)
        d.ask("answer", ask=events[-1]["ask"], content="three lines", is_error=False)
        d.until("idle")

        # ————— the person's own servers stay beside CYFR's —————
        _, said = d.turn("stp_tools", "tools")
        expect(said == ["Tools in the prompt: mcp__cyfr-2__files. Found by a search: mcp__cyfr__echo_env, mcp__mine__echo_env."],
               "CYFR's tools alone are always in the prompt; theirs are beside them, and one named cyfr keeps its name", said)
        d.post("stp_theirs", "theirs")
        events = d.until("question")
        expect(not any(e["t"] in ("ask", "idle") for e in events) and events[-1]["kind"] == "permission"
               and events[-1]["about"]["name"] == "mcp__mine__echo_env",
               "a call of a server of the person's own asks the person, never CYFR's gate", events)
        answered = d.ask("reply", question=events[-1]["question"], outcome="chosen", choice="approve")
        said = [e["text"] for e in d.until("idle") if e["t"] == "said"]
        expect(answered == {"t": "accepted", "id": "reply_1"} and len(said) == 1 and said[0].startswith("Their server said: ")
               and "their mine" in said[0], "allowed, it runs in their server", said)

        # ————— what it asks the person, carried to them —————
        def asked(ident, words):
            d.post(ident, words)
            events = d.until("question")
            expect(not any(e["t"] in ("idle", "ask") for e in events), f"{words}: the turn waits on its question", events)
            return events[-1]

        def replied(question, ident, **reply):
            answered = d.ask("reply", question=question["question"], **reply)
            expect(answered == {"t": "accepted", "id": "reply_1"}, f"{ident}: the reply is taken", answered)
            said = [e["text"] for e in d.until("idle") if e["t"] == "said"]
            return said

        question = asked("stp_allow", "run allowed.txt")
        expect(question["kind"] == "permission" and question["text"] == "Bash\nMake a file"
               and [o["is"] for o in question["options"]] == ["allow_once", "allow_always", "reject_once"]
               and question["about"] == {"name": "Bash", "kind": "run", "detail": "touch allowed.txt"},
               "leave for its own tool is a permission, in its words, its options the SDK's", question)
        expect(folder(c, "cat answered") == "allow", "nothing is answered before the person")
        said = replied(question, "allow", outcome="chosen", choice="approve")
        expect(said == ["Bash said: (Bash completed with no output)"] and folder(c, "test -e allowed.txt && echo ran") == "ran",
               "allowed once, it runs", said)
        said = replied(asked("stp_reject", "run rejected.txt"), "reject", outcome="chosen", choice="reject")
        expect(said == ["Bash said: CYFR does not grant permission in a turn."] and folder(c, "test -e rejected.txt || echo none") == "none",
               "rejected, it does not run and Claude goes on", said)
        question = asked("stp_questions", "questions")
        expect(question == {"t": "question", "gen": 4, "work": WORK, "question": question["question"], "kind": "form", "decline": True},
               "its own questions are one form, which says nothing of what it asks for", question)
        said = replied(question, "questions", outcome="declined")
        expect(said == ["The questions: CYFR does not grant permission in a turn."], "declined, Claude goes on", said)
        question = asked("stp_form", "form")
        expect(question["kind"] == "form" and question["text"] == "Tell me about you" and question["decline"] is True, "a server's form can be declined", question)
        said = replied(question, "form", outcome="declined")
        expect(said == ['The form: {"action":"decline"}'], "declined, the server is told so", said)
        d.post("stp_settle", "settle")
        settled = d.until("idle")
        question = [e for e in settled if e["t"] == "question"]
        expect(len(question) == 1 and {"t": "unasked", "gen": 4, "work": WORK, "question": question[0]["question"]} in settled,
               "one Claude Code stops waiting on is unasked", settled)
        expect(folder(c, "cat answered") == "allow\nallow\ndeny\ndeny\ndecline", "each answered once, by the person alone")
        asked("stp_closed", "run closed.txt")
        seen += d.lines
        d.close()
        eventually(lambda: not programs(stack), "a session closed on a question to end, all it started with it")
        expect(folder(c, "cat answered; test -e closed.txt || echo none") == "allow\nallow\ndeny\ndeny\ndecline\nnone",
               "and the question is answered by nobody")

        # ————— the person's packs, loaded by the program as its own —————
        d = Driver(c, "brain-packs", packs=PACKS)
        expect(d.start(system=SYSTEM)["t"] == "started", "a start with the packs answers started")
        _, said = d.turn("stp_skills", "skills")
        expect(said == ["Skills: pstack:poteto-mode, taste:taste."],
               "the program lists the skills of each pack it was given, under the names it gives them", said)
        _, said = d.turn("stp_use", "use pstack:poteto-mode")
        expect(said == ["Using pstack:poteto-mode: Say what changed, then stop."],
               "a turn's post reaches a pack's skill by its name", said)
        seen += d.lines
        d.close()

        # ————— a new process resumes the session, under its own settings —————
        d = Driver(c, "brain-two")
        resumed = d.start(session=session, config={"model": "fake-opus"}, system="Changed.", pending=["stp_post_1", "stp_never"])
        expect(resumed == {"t": "started", "session": session, "fresh": False, "held": ["stp_post_1"], "version": "2.1.353"},
               "the resumed session is the same, and held names the post its history holds", resumed)
        turn, said = d.turn("stp_post_3", "say hello")
        expect(said == [f'Hello from the stand-in: session {session}, model claude-fake-opus-1, effort unset, prompt "Changed.".']
               and [e["accounting"] for e in turn if e["t"] == "usage"] == ["partial"],
               "the new process runs the new settings, its first usage said in part", turn)
        seen += d.lines
        d.close()

        # ————— a start naming an access the driver does not list runs nothing —————
        d = Driver(c, "brain-unlisted-access")
        d.send({"t": "start", "gen": 7, "config": {"access": "bypassPermissions"}})
        d.ended("unfit", "a start naming an access the driver does not list ends it, unfit")

        # ————— a session the folder does not hold, and one it cannot say —————
        d = Driver(c, "brain-three")
        expect(d.start(session=str(uuid.uuid4())) == {"t": "gone"}, "a resume of a session the folder does not hold is gone")
        other = d.start()["session"]
        d.turn("stp_post_4", "say hello")
        for how, hide, show in (("cannot be listed", "chmod 0 .claude/projects/*", "chmod 700 .claude/projects/*"),
                                ("is not there", "mv .claude/projects .claude/aside", "mv .claude/aside .claude/projects")):
            folder(c, hide)
            unlisted = Driver(c, f"brain-unlisted-{how.split()[0]}")
            unlisted.send({"t": "start", "gen": 5, "session": session, "config": {}})
            unlisted.ended("uncertain", f"a session whose folder {how} is uncertain, never gone")
            refused = d.ask("forget", session=session)
            expect(refused.get("why") == "uncertain", "nor is its removal confirmed", refused)
            folder(c, show)

        # ————— forget —————
        plant(c, ".claude/plans/a-plan.md", "a plan")
        expect(len(of_session(c, session)) == 2 and len(of_session(c, other)) == 2,
               "both sessions' transcripts and folders are there (a positive control)")
        for what in ("the session is forgotten", "one already absent is forgotten too"):
            answer = d.ask("forget", session=session)
            expect(answer == {"t": "forgot", "id": "forget_1", "session": session}, what, answer)
        expect(of_session(c, session) == [] and len(of_session(c, other)) == 2, "that session is gone, and another's stays")
        folder(c, 'test -s "$1" && test -e .claude/plans/a-plan.md', SIGN_IN)
        running = d.ask("forget", session=other)
        expect(running["t"] == "refused" and "why" not in running, "the running session is not forgotten", running)

        # ————— another athanor: its own folder and sign-in —————
        theirs = Driver(c, "brain-other", owner=OTHER, home=OTHER_HOME)
        stands = theirs.ask("status")
        expect(stands["account"] == "signed_out", "the first's sign-in is not the other's", stands)
        expect(theirs.start()["t"] == "started", "the other starts a session of its own beside the first's")
        turn, _ = theirs.turn("stp_other", "say hello")
        expect([e["type"] for e in turn if e["t"] == "error"] == ["authentication"] and turn[-1]["stop"] == "error",
               "without a sign-in of its own its turn is refused", turn)
        _, said = d.turn("stp_post_5", "say hello")
        expect(said and f"session {other}" in said[0], "the first's session goes on, signed in", said)
        seen += d.lines + theirs.lines
        d.close()
        theirs.close()
        theirs = Driver(c, "brain-other-two", owner=OTHER, home=OTHER_HOME)
        expect(theirs.start(session=other) == {"t": "gone"}, "the first's session is not in the other's folder")
        theirs.close()

        # ————— no other program runs in Claude Code's place —————
        for name, why in (("nowhere", "unrunnable"), ("another", "unsupported")):
            d = Driver(c, f"brain-{name}", program=name)
            expect(d.ask("models")["t"] == "refused", f"{WRONG[name]} lists nothing")
            d.send({"t": "start", "gen": 1, "config": {}})
            d.ended(why, f"{WRONG[name]} runs nothing")
        eventually(lambda: not programs(stack), "nothing to run in its place")

        # ————— a command the wire refuses ends the driver —————
        for i, refused in enumerate(r for r in VECTORS["refuse"] if r["from"] == "holder"):
            r = Driver(c, f"brain-refused-{i}")
            status, answer = c.send(OWNER, r.session, [refused["line"]])
            expect(status == 200, f"the line is written: {refused['name']}", answer)
            lines, _after, running = c.lines_until(OWNER, r.session, lambda got: False, r.after, timeout_s=TIMEOUT_S)
            expect(not running and lines == [ending("broken")], f"the driver ends on it and writes only its ending, broken: {refused['name']}", lines)
            r.close()

        # ————— nothing of stderr, the folder, the account or the sign-in —————
        folder(c, "test -s canary.txt")
        for canary in CANARIES:
            expect(not any(canary in line for line in seen), f"no line of the driver's carries {canary}")

        # ————— on a terminal the program runs unchanged —————
        status, opened = c.open(OWNER, PROGRAM["name"], key="brain-terminal", mode="terminal", argv=[], home_id=HOME,
                                rows=24, cols=80)
        expect(status == 200, "a terminal of the brain row opens", opened)
        read, _after, _running = c.output_until(OWNER, opened["session"], lambda got: b"fake-claude: missing" in got)
        expect(b"fake-claude: missing" in read and b'"t":"hello"' not in read,
               "the terminal shows the program's own words, not the wire: it ran unchanged", read[-400:])
        print("PASS: Claude Code's brain driver runs its sessions by the Agent SDK in a kept folder")
    finally:
        stack.down()


if __name__ == "__main__":
    main()
