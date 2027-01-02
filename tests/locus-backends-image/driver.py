# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""A brain's driver as the image suites of the brains speak to it (brain_*.py): one run session of it, each line of
which is held to the wire that contracts/vectors/brain_wire.json pins. A suite says whose session it is and which
program's, and keeps what is its program's own.
"""

import json
import os

from harness import ROOT, expect
from packs import held

with open(os.path.join(ROOT, "contracts", "vectors", "brain_wire.json"), encoding="utf-8") as _vectors:
    VECTORS = json.load(_vectors)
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
    """One run session of a driver, spoken to as the holder speaks to it."""

    def __init__(self, c, owner, home, program, key, packs=None):
        """Opens a run session of `key` of the row named `program`; given `packs`, with those packs held and named, as
        Opus opens one."""
        self.c, self.owner = c, owner
        lifetime, digest = held(c, owner, program, key, home, packs) if packs else (None, None)
        status, opened = c.open(owner, program, key=key, argv=[], home_id=home, lifetime=lifetime, packs=digest)
        expect(status == 200 and opened["resumed"] is False, "a run session of the brain row opens fresh", opened)
        self.session = opened["session"]
        self.after = 0
        self.pending = []
        self.lines = []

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
                spec = VECTORS["events"].get(event.get("t"))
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
        return self.until_each(t)

    def close(self):
        self.c.close(self.owner, self.session)
