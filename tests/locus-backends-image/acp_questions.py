#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What the ACP drivers' image proofs share: the program's own questions in a turn, carried to the person and back.

brain_antigravity.py and brain_opencode.py each call it with their own program's fixtures.
"""

import json

from harness import eventually, expect


def questions(d, gen, work, run, ended, permission, form, filled, mine):
    """The program's own questions in a turn of `d`, a session at `gen`: a
    permission and a form, each carried in the program's words and options
    and answered by the person alone; a form declined; a question the
    program withdraws; and one a Stop cancels. Each answer the program read
    is the last line of its `~/answers.jsonl`, which `run(key, script)`
    prints as a probe in the program's kept home; `ended()` says the
    program has ended. `work` is the work the session is bound to; the
    fixtures are the program's own: `permission` and `form` the questions it
    asks, `filled` a form that fits and `mine` a value of it."""
    def last_answer():
        return json.loads(run("answers", 'tail -n 1 "$HOME/answers.jsonl"'))

    def asked(post, words):
        d.send({"t": "post", "id": post, "work": work, "content": [{"type": "text", "text": words}]})
        got = d.until("question")
        expect(got[0] == {"t": "accepted", "id": post}, f"{post}: the post is accepted", got)
        return got[-1]

    def reply(question, rid, **outcome):
        d.send({"t": "reply", "id": rid, "question": question["question"], **outcome})
        return d.event()

    q = asked("stp_q_permission", "question")
    expect(q == {"t": "question", "gen": gen, "work": work, "question": q["question"], **permission},
           "a permission goes out in the program's words, exactly its options in its order, and the call it is for", q)
    d.send({"t": "post", "id": "stp_q_later", "work": work, "content": [{"type": "text", "text": "and this"}]})
    expect(d.event() == {"t": "later", "id": "stp_q_later"}, "a post while the question waits is later")
    expect(run("answers-none", 'test -e "$HOME/answers.jsonl" && echo some || echo none').strip() == "none",
           "nothing answers the question while it waits")
    deny = [o for o in permission["options"] if o["is"] == "reject_once"][0]["id"]
    expect(reply(q, "stp_r_permission", outcome="chosen", choice=deny) == {"t": "accepted", "id": "stp_r_permission"},
           "the person's choice is accepted")
    d.until("idle")
    expect(last_answer() == {"result": {"outcome": {"outcome": "selected", "optionId": deny}}},
           "the program has the person's choice, once", last_answer())
    expect(reply(q, "stp_r_again", outcome="chosen", choice=deny)["t"] == "refused", "a second reply is refused")

    q = asked("stp_q_form", "form")
    expect(q == {"t": "question", "gen": gen, "work": work, "question": q["question"], **form},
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

    d.send({"t": "post", "id": "stp_q_withdraw", "work": work, "content": [{"type": "text", "text": "withdraw"}]})
    got = d.until("idle")
    q = [e for e in got if e["t"] == "question"]
    expect(len(q) == 1 and [e for e in got if e["t"] == "unasked"] == [{"t": "unasked", "gen": gen, "work": work, "question": q[0]["question"]}],
           "a question the program withdraws is unasked", got)
    expect(last_answer() == {"error": {"code": -32800, "message": "Request cancelled"}},
           "its request is answered as ACP has the side that receives the cancel answer it", last_answer())
    expect(reply(q[0], "stp_r_late", outcome="chosen", choice=deny)["t"] == "refused", "a reply to it after is refused")

    asked("stp_q_stop", "question")
    d.close()
    eventually(ended, "the stopped program to end")
    expect(last_answer() == {"result": {"outcome": {"outcome": "cancelled"}}},
           "a Stop cancels the turn and the question with it, never deciding it", last_answer())
