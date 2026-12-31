#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Two homes share one Locus, and nothing of either is the other's.

Run as docker-compose.yml's locus service, whose folder of homes has a file of
each, and driven only by requests signed as each home's CYFR signs them
(harness.py). The two homes are as alike as two can be: a person of the same
athanor id, who has the same program row, of the same programs, with a kept
home of the same id.

- Each person has a disk of their own, in their home's own folder of the kept
  homes' root, under a uid of its own; the keeper's record of it names the
  athanor as that home knows it. Each home's program finds its own at the one
  path a program is told, with what it was given and what it wrote there, and
  nothing of the other's.
- The key the service reads by is signed for by who the Locus's public file
  says it is, as that service's at that start. An environment that a home's
  teller sealed to it opens for no other home, and for no other version of a
  program (`bad_request`).
- One home's key says nothing as the other, on either route, and no more does
  that of a home that has no file here (`unauthorized`, 401). With its own key
  a home that names the other's session is answered as one that never was.
- A home is told of its own alone: `homes` lists the kept homes of its people,
  and the pool report counts what its people's programs use.
- A home that asks for large answers and reads none of them, and one that
  begins large messages and never sends them, has its own share of what the
  service holds and no more: the other home's `recv`, `send` and `status` are
  answered meanwhile, and what the first held is given back once its time has
  passed, its connections open all the while.
- One home's `reconcile` that keeps nothing ends its own sessions, and the
  other's goes on, the same process.
- One home's file removed, its sessions are over within 5 seconds with every
  process of theirs, none is started from then on, and by then nothing more of
  it is taken, while the other home's program goes on writing. What the first kept stays: with its file back it is
  greeted again, and its program finds its folder as it was, under the uid it
  had.
- An administrator's removal of the one person's disk leaves the other home's
  person, of the same id, theirs.

tests/builder-image/isolation.py shows the same of two homes' builds, and
vm.py's two_homes_in_vm of two people's machines.

Prerequisites: harness.py's. Usage: tests/locus-backends-image/homes.py IMAGE
"""

import hashlib
import json
import os
import secrets
import sys
import threading
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import (  # noqa: E402
    BOUNDS, KEPT_FIRST, KEPT_LAST, KEPT_ROOT, ROLE, STATUSES, VERSION, Stack, eventually, expect, home_of, owner_of, probe,
    require_docker, stalled,
)
import imagesuite  # noqa: E402
import recipient  # noqa: E402
from kept_home import sh, whoami  # noqa: E402

OWNER = owner_of("of-both")
ROW, MORE = "mcp_of-both-home", "mcp_of-both-more"
MIB = 1 << 20
# The credential each home gives its person's programs. The service masks it in all a program says, so a program says
# the digest of the one it has.
GIVEN = {word: secrets.token_hex(16) for word in ("one", "other")}
# What the other home's scratch program holds, which is in its own home's count alone.
HELD = 96 * MIB
# How soon nothing of a home whose file is gone is left.
GONE_WITHIN_S = 5
# A person of each home's whose program pours out what one answer may carry of a
# home's share of them, and one whose program says a line; neither reads.
POURS = owner_of("pours")
POURED_LINES, POURED_TEXT = 7000, 991
POURING = f"yes \"$(printf '%0{POURED_TEXT}d' 0)\" | head -n {POURED_LINES}; exec sleep 3600"
SAYING = "echo hello; exec sleep 3600"
# How long the service gives an answer to be taken and a body to come (its listener's own figures), and how soon what
# the other home asks meanwhile is answered.
OWN_TIME_S, MEANWHILE_S = 15, 5
# A program that writes as it goes, in a process of its own that outlives the command that starts it.
TICKING = "setsid sh -c 'while echo . >> \"$HOME/ticks\"; do sleep 0.2; done' > /dev/null 2>&1 &"


def refusal(code):
    return STATUSES[code], {"version": VERSION, "error": code}


def renewed(*controllers, owner=OWNER):
    for c in controllers:
        c.running(owner, lease_ms=60_000)


def greeted(stack, home, word, owner=OWNER, **options):
    """The control plane of `home`, which has greeted the service and told it of its person's programs, the kept one
    given the home's own credential."""
    c = stack.controller(home, **options)
    expect(c.hello()[0] == 200, f"the {word} home greets the service")
    status, answer, _ = c.sync(owner, [probe(env={"WHOSE": GIVEN[word]}, home="kept"), probe("scratch")], lease_ms=60_000)
    expect(status == 200, f"the {word} home's person has their programs", answer)
    return c


def kept_file(stack, home):
    """What the container has of the file in the kept home `ROW` of `home`'s person."""
    path = f"{stack.home_of(OWNER, ROW, home)}/file"
    return imagesuite.read_output(stack.observe(f"cat {path}"), path)


def each_its_own(stack, one, other, mine, theirs):
    """Each person's program, disk, uid and record; answers what each program says it is."""
    a, b = (whoami(c, OWNER, home_id=ROW) for c in (mine, theirs))
    expect(a["home"] == b["home"] == home_of(OWNER, ROW) and a["uid"] != b["uid"]
           and all(KEPT_FIRST <= who["uid"] <= KEPT_LAST for who in (a, b)),
           "both programs are told the one path of their kept home, each under a uid of its own", [a, b])
    for c, word in ((mine, "one"), (theirs, "other")):
        wrote = sh(c, OWNER, f'echo {word} > "$HOME/file"; echo {word} > /work/file; printf %s "$WHOSE" | sha256sum', home_id=ROW)
        expect(wrote["status"] == 0 and wrote["stdout"].split()[:1] == [hashlib.sha256(GIVEN[word].encode()).hexdigest()],
               f"the {word} home's program has what its own home gave it, and keeps a file in its home and one in /work", wrote)
    for c, home, who, word in ((mine, one, a, "one"), (theirs, other, b, "other")):
        seen = sh(c, OWNER, 'cat "$HOME/file" /work/file; ls -A /work', home_id=ROW)
        expect(seen["stdout"].split() == [word, word, "file"], f"the {word} home's program finds its own alone", seen)
        expect(kept_file(stack, home) == f"{word}\n", f"and it is in the {word} home's own folder")
        record = json.loads(imagesuite.read_output(stack.observe(f"cat {stack.record_of(OWNER, home)}"), "the disk's record"))
        expect(record["athanor"] == OWNER["athanor"] and record["uid"] == who["uid"] and record["homes"] == [ROW],
               "the keeper's record of the disk is there too, and names the person as their home knows them", record)
    roots = imagesuite.listing(stack.observe(f"ls -A {KEPT_ROOT}"), "the kept homes' root").split()
    expect(sorted(roots) == sorted([one.id, other.id]), "the kept homes' root has a folder of each home, and no more", roots)
    return a, b


def sealed_for_one(stack, mine, theirs):
    """Whose key the service reads by, and what is sealed to it, is for one home and one version of a program."""
    to = mine.recipient
    expect(to == theirs.recipient, "each home is told of the one key the service reads by", [to, theirs.recipient])
    said = recipient.session_statement(to["public_key"], to["service"], mine.boot)
    public = stack.folder.public()
    expect(recipient.is_signed(public, said, to["signature"], to["service"]),
           "the Locus that its public file names signed for it, as this start's of its service", [public, to])
    owner, programs = owner_of("sealed"), [probe(env={"WHOSE": GIVEN["one"]})]
    later = {**owner, "e": owner["e"] + 1}
    for c, asked, sealed, what in (
        (theirs, owner, mine.sealed(owner, programs), "what one home had sealed opens for no other"),
        (mine, later, mine.sealed(owner, programs), "nor for another version of the program"),
        (mine, owner, mine.sealed(owner, programs, boot="bb_" + "0" * 32), "nor where it was sealed for another start"),
    ):
        expect(c.sync(asked, programs, sealed=sealed)[:2] == refusal("bad_request"), what)
    expect(mine.sync(owner, programs, sealed=mine.sealed(owner, programs))[0] == 200, "as what it is, it does")
    status, answer, _ = mine.release([owner])
    expect(status == 200 and len(answer["released"]) == 1, "and the home lets go of it", answer)


def nobody_elses_word(stack, one, other, mine, theirs):
    """What one home signs says nothing as the other, and names nothing of the other's."""
    session = theirs.mcp(OWNER, "probe", home_id=ROW).session
    for what, home in (("one home's key says nothing as the other", imagesuite.Home(other.id, one.secret)),
                       ("a home that has no file here is none", imagesuite.Home())):
        stranger = stack.controller(home)
        stranger.boot = theirs.boot
        for asked in (stranger.hello()[:2], stranger.homes()[:2], stranger.status([OWNER])[:2], stranger.reconcile([])[:2],
                      stranger.open(OWNER, "scratch"), stranger.recv(OWNER, session, 0, 0)):
            expect(asked == refusal("unauthorized"), what, asked)
    for asked in (mine.recv(OWNER, session, 0, 0), mine.send(OWNER, session, ["{}"])):
        expect(asked == refusal("unknown_session"), "with its own key a home finds no session of the other's by its id", asked)


def told_of_its_own(stack, one, other, mine, theirs):
    """What each home is told of what there is, and of what is used."""
    whoami(theirs, OWNER, key="more", home_id=MORE)
    for c, rows, word in ((mine, [ROW], "one"), (theirs, [ROW, MORE], "other")):
        status, answer, _ = c.homes()
        expect(status == 200 and sorted(answer) == ["homes", "version"]
               and sorted(h["home_id"] for h in answer["homes"]) == sorted(rows)
               and all(h == {"athanor": OWNER["athanor"], "home_id": h["home_id"]} for h in answer["homes"]),
               f"the {word} home is told of the kept homes of its own people alone", answer)

    expect(theirs.tool(OWNER, "scratch__hog", {"bytes": HELD}) == {"held": HELD}, "the other home's program holds memory")

    def peaks(home):
        _boot, counters = imagesuite.pool_reports(imagesuite.pool_asks(stack.base, "backends", home), "backends")
        strangers = [c for c in counters if "athanor" in c and (c["athanor"], c.get("subject")) != (OWNER["athanor"], OWNER["server"])]
        expect(strangers == [], "a report names its home's people alone, as that home knows them", strangers)
        return max((c["peak_bytes"] for c in counters if "athanor" in c), default=0)

    eventually(lambda: peaks(other) >= HELD and peaks(one) > 0, "each home's programs to be counted for it", timeout_s=30)
    expect(peaks(one) < HELD <= peaks(other), "what the other's program holds is in the other's count alone",
           [peaks(one), peaks(other)])


def takes_its_share_alone(mine, theirs):
    """The one home reads none of its answers, then sends none of its messages, and the other is served as ever."""
    sessions = []
    for c, program in ((mine, POURING), (theirs, SAYING)):
        status, answer, _ = c.sync(POURS, [{"name": "says", "command": program, "env": {}}], lease_ms=60_000)
        expect(status == 200, "each home has a program that writes", answer)
        status, answer = c.open(POURS, "says")
        expect(status == 200, "and it runs", answer)
        sessions.append(answer["session"])
    poured, said = sessions

    def poured_out():
        status, answer = mine.recv(POURS, poured, 0, 0)
        return status == 200 and bool(answer["lines"]) and answer["lines"][-1]["seq"] == POURED_LINES

    eventually(poured_out, "the first home's program to have written all it does", timeout_s=30)
    eventually(lambda: theirs.recv(POURS, said, 0, 0)[1]["lines"], "the other's to have written its line")
    # Each on a connection of its own, enough to take all the service has for every home's answers, were they let.
    count = ROLE["memory"]["answering"] // (POURED_LINES * POURED_TEXT) + 2
    expect(ROLE["memory"]["answering_share"] < 2 * POURED_LINES * POURED_TEXT, "two answers of it are more than a home's share")

    def goes_on(while_it):
        began = time.monotonic()
        status, answer = theirs.recv(POURS, said, 0, 0)
        expect(status == 200 and [line["text"] for line in answer["lines"]] == ["hello"], f"the other home's recv is answered while {while_it}",
               [status, answer])
        status, answer = theirs.send(POURS, said, ["{}"])
        expect((status, answer["status"]) == (200, "running"), f"its send is taken while {while_it}", [status, answer])
        expect(theirs.report(POURS)["state"] == "running", f"and its status is answered while {while_it}")
        took = time.monotonic() - began
        expect(took < MEANWHILE_S, f"all three in {took:.1f} s, within {MEANWHILE_S} s", took)

    def again():
        renewed(mine, theirs)
        renewed(mine, theirs, owner=POURS)

    # On each connection so many answers one after another that no buffer between takes them all.
    asks = {"type": "recv", "session": poured, "after": 0, "max_wait_ms": BOUNDS["max_recv_wait_ms"]}
    readers = [stalled([mine.sign_session(POURS, asks) for _ in range(8)]) for _ in range(count)]
    try:
        eventually(lambda: mine.recv(POURS, poured, 0, 0)[1]["lines"] == [],
                   "the first home's share to be taken by the answers it does not read", timeout_s=OWN_TIME_S)
        for _ in range(3):
            goes_on("the first reads none of its answers")
        again()
        # One stays, which is not waited for longer than an answer has.
        for reader in readers[1:]:
            reader.close()
        eventually(poured_out, "what an answer nobody reads held to be given back once its time has passed",
                   timeout_s=2 * OWN_TIME_S + MEANWHILE_S)
    finally:
        for reader in readers:
            reader.close()

    again()
    large = {"type": "send", "session": poured, "lines": ["x" * BOUNDS["max_line_bytes"]] * 15}
    senders = [stalled([mine.sign_session(POURS, large)], sent=1000) for _ in range(3)]
    try:
        began = time.monotonic()
        # It has the turn after them, in its own home's order, and is answered once their time has passed.
        waits = threading.Thread(target=lambda: mine.recv(POURS, poured, 0, 0))
        waits.start()
        time.sleep(1)
        for _ in range(3):
            goes_on("the first sends none of its messages")
        expect(waits.is_alive(), "the first home's own next message waits for what they hold")
        waits.join(OWN_TIME_S + 10)
        expect(not waits.is_alive(), f"and is answered {time.monotonic() - began:.1f} s later, once their time has passed")
        eventually(poured_out, "the first home to be served as before", timeout_s=OWN_TIME_S)
    finally:
        for sender in senders:
            sender.close()
    again()
    for c in (mine, theirs):
        status, answer, _ = c.release([{"athanor": POURS["athanor"], "server": POURS["server"], "e": POURS["e"]}])
        expect(status == 200 and len(answer["released"]) == 1, "each home lets go of its program", answer)


def reconciled_alone(stack, mine, theirs, a, b):
    """The one home keeps nothing, and the other's session is the one it was."""
    status, answer, _ = mine.reconcile([])
    expect(status == 200 and [(r["athanor"], r["server"]) for r in answer["released"]] == [(OWNER["athanor"], OWNER["server"])],
           "a home that keeps nothing has its own released", answer)
    eventually(lambda: not stack.under_uid(a["uid"]), "every process of its person's to end")
    expect(whoami(theirs, OWNER, home_id=ROW)["pid"] == b["pid"], "and the other home's session goes on")


def gone_and_back(stack, one, other, mine, theirs, b):
    """The one home's file goes while both write, and is put back."""
    owner = {**OWNER, "e": 2}
    status, answer, _ = mine.sync(owner, [probe(env={"WHOSE": GIVEN["one"]}, home="kept")], lease_ms=60_000)
    expect(status == 200, "the first home's person has their program again", answer)
    a = whoami(mine, owner, home_id=ROW)
    for c, whose in ((mine, owner), (theirs, OWNER)):
        sh(c, whose, TICKING, home_id=ROW)
    renewed(theirs)

    def ticks(home):
        counted = stack.observe(f"wc -l 2>/dev/null < {stack.home_of(OWNER, ROW, home)}/ticks || echo 0")
        return int(imagesuite.required(counted, r"[0-9]+", "how much a program wrote as it went").group(0))

    eventually(lambda: ticks(one) > 2 and ticks(other) > 2, "both homes' programs to write as they go")
    stack.folder.forgets(one.id)
    began = time.monotonic()
    eventually(lambda: not stack.under_uid(a["uid"]), "every process of the home whose file is gone to end", timeout_s=30)
    took = time.monotonic() - began
    expect(took <= GONE_WITHIN_S, f"they are over {took:.1f} s after the home's file is gone, within {GONE_WITHIN_S} s", took)
    # The service may go by what it last heard of the home until those seconds are over, and the keeper starts nothing.
    asked = mine.open(owner, "probe", home_id=ROW)
    expect(asked[0] != 200 and not stack.under_uid(a["uid"]), "no program of that home is started meanwhile", asked)
    eventually(lambda: mine.hello()[:2] == refusal("unauthorized"), "the service to know the home no more",
               timeout_s=GONE_WITHIN_S - (time.monotonic() - began))
    asked = mine.open(owner, "probe", home_id=ROW)
    expect(asked == refusal("unauthorized"), f"and within {GONE_WITHIN_S} s nothing more of it is taken", asked)
    stopped, going = ticks(one), ticks(other)
    eventually(lambda: ticks(other) > going + 2, "the other home's program to go on writing")
    expect(ticks(one) == stopped and whoami(theirs, OWNER, home_id=ROW)["pid"] == b["pid"],
           "in the session it had, while the first's writes nothing more")

    stack.folder.knows(one.id, one.secret.hex())
    # A home that was gone comes back as one opened anew.
    back = greeted(stack, one, "one", owner={**OWNER, "e": 3}, generation=2)
    again = whoami(back, {**OWNER, "e": 3}, home_id=ROW)
    expect(again["uid"] == a["uid"] and sh(back, {**OWNER, "e": 3}, 'cat "$HOME/file" /work/file', home_id=ROW)["stdout"] == "one\none\n",
           "with its file back the home's program finds its folder as it was, under the uid it had", again)
    return back


def removed_alone(stack, one, other, back, theirs, b):
    """The one person's disk is removed, and the other home's person, of the same id, has theirs."""
    status, removed, _ = back.remove_disk(OWNER["athanor"])
    expect((status, removed) == (200, {"version": VERSION, "athanor": OWNER["athanor"], "state": "removed"}),
           "an administrator's removal of the one person's disk answers it removed", removed)
    left = [path for path in (stack.disk_of(OWNER, one), stack.record_of(OWNER, one)) if stack.present(path)]
    expect(left == [], "their disk and its record are gone", left)
    expect(all(stack.present(path) for path in (stack.disk_of(OWNER, other), stack.record_of(OWNER, other)))
           and kept_file(stack, other) == "other\n" and whoami(theirs, OWNER, home_id=ROW)["pid"] == b["pid"],
           "the other home's person, of the same id, has their disk, their file and their session")


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: homes.py IMAGE")
    require_docker()
    one, other = imagesuite.Home(), imagesuite.Home()
    stack = Stack("locus-backends-homes", sys.argv[1], homes=[one, other])
    try:
        stack.up()
        mine, theirs = greeted(stack, one, "one"), greeted(stack, other, "other")
        a, b = each_its_own(stack, one, other, mine, theirs)
        sealed_for_one(stack, mine, theirs)
        nobody_elses_word(stack, one, other, mine, theirs)
        renewed(mine, theirs)
        told_of_its_own(stack, one, other, mine, theirs)
        renewed(mine, theirs)
        takes_its_share_alone(mine, theirs)
        renewed(mine, theirs)
        reconciled_alone(stack, mine, theirs, a, b)
        renewed(theirs)
        back = gone_and_back(stack, one, other, mine, theirs, b)
        renewed(theirs)
        removed_alone(stack, one, other, back, theirs, b)
    finally:
        stack.down()


if __name__ == "__main__":
    main()
