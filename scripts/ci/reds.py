#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Carry a red run to someone who acts, through one issue per kind of red:

    python3 -I scripts/ci/reds.py nightly|watchdog

The workflows run it with the facts of the run in the environment and
nothing else; it reads and writes issue records through gh's API and never
runs anything a run made. Each issue has a fixed title, and
the open issue of that title, the oldest when there are two, is the one
written to; a closed one is never reopened, so the next red opens another.

nightly (.github/workflows/host-nightly.yml's report): OUTCOME, the outcome
of the step that checks the host's report, and the report's COMMIT, STATUS,
SUMMARY and LOGS, with RUN_URL. A failed check comments on NIGHTLY with the
commit, the exit, the rows that did not pass and the host's log folder; a
passed one closes NIGHTLY with a comment.

watchdog (the same workflow's watchdog): OUTCOME and RUN_URL. A failed
check comments on SILENT; a passed one closes it.

Text a run carries (the host's rows) reaches an issue only inside an indented
code block, where GitHub renders no mention, link or markup, and with its
control characters removed.

Exit 0 when every action was taken, 1 when gh could not read or write, 64
for a usage error or a missing or malformed fact.
"""
import json
import os
import re
import subprocess
import sys

NIGHTLY = "Host nightly is red"
SILENT = "Host nightly sent no report"

OK, ERROR, USAGE = 0, 1, 64
# What block() removes from text a run carries.
CONTROL = re.compile(r"[\x00-\x1f\x7f]")
# What an issue has of one line.
LONGEST = 300


class Unreadable(Exception):
    pass


def gh(*args):
    done = subprocess.run(["gh", "api", *args], capture_output=True, text=True)
    if done.returncode != 0:
        raise Unreadable(f"gh api {' '.join(args[:3])}: {(done.stderr or done.stdout).strip()}")
    return done.stdout


def pages(url):
    """Every item of a paginated listing: gh prints one JSON document a page."""
    text, items, decoder, i = gh("--paginate", url), [], json.JSONDecoder(), 0
    while True:
        while i < len(text) and text[i].isspace():
            i += 1
        if i == len(text):
            return items
        page, i = decoder.raw_decode(text, i)
        items.extend(page)


def block(lines):
    """Lines as an indented code block; a carriage return ends a line, and
    every other control character (below 0x20, and 0x7f) is removed."""
    out = []
    for line in lines:
        out += ["    " + CONTROL.sub("", part)[:LONGEST] for part in str(line).replace("\r", "\n").split("\n")]
    return "\n".join(out)


def open_issue(title):
    issues = [i for i in pages("repos/{owner}/{repo}/issues?state=open&per_page=100")
              if i.get("title") == title and "pull_request" not in i]
    return min((i["number"] for i in issues), default=None)


def report(title, body):
    """Comment on the open issue of TITLE, or open it with BODY.

    Two runs that both found none open both open one. Issue numbers rise in
    the order issues are made, so the later of the two, reading the open
    issues again, finds the earlier one older than its own: it moves its
    text there as a comment and closes its own, and both reports end in
    one issue."""
    number = open_issue(title)
    if number is None:
        made = json.loads(gh("-X", "POST", "repos/{owner}/{repo}/issues", "-f", f"title={title}", "-f", f"body={body}"))
        mine, oldest = made.get("number"), open_issue(title)
        if oldest is None or oldest == mine:
            print(f"reds: opened #{mine}, {title}")
            return
        gh("-X", "POST", f"repos/{{owner}}/{{repo}}/issues/{oldest}/comments", "-f", f"body={body}")
        gh("-X", "PATCH", f"repos/{{owner}}/{{repo}}/issues/{mine}", "-f", "state=closed", "-f", "state_reason=not_planned")
        print(f"reds: opened #{mine} beside the older #{oldest}, moved its text there and closed it, {title}")
    else:
        gh("-X", "POST", f"repos/{{owner}}/{{repo}}/issues/{number}/comments", "-f", f"body={body}")
        print(f"reds: commented on #{number}, {title}")


def close(title, body):
    """Close the open issue of TITLE with a comment; none open is nothing to do."""
    number = open_issue(title)
    if number is None:
        print(f"reds: none open, {title}")
        return
    gh("-X", "POST", f"repos/{{owner}}/{{repo}}/issues/{number}/comments", "-f", f"body={body}")
    gh("-X", "PATCH", f"repos/{{owner}}/{{repo}}/issues/{number}", "-f", "state=closed", "-f", "state_reason=completed")
    print(f"reds: closed #{number}, {title}")


def facts(*names, pattern=None):
    values = {n: os.environ.get(n, "") for n in names}
    for n, v in values.items():
        if pattern and n in pattern and not re.fullmatch(pattern[n], v):
            raise ValueError(f"{n} is {v!r}")
    return values


def nightly():
    f = facts("OUTCOME", "COMMIT", "STATUS", "SUMMARY", "LOGS", "RUN_URL", pattern={"OUTCOME": r"success|failure"})
    if f["OUTCOME"] == "success":
        close(NIGHTLY, f"The host's [nightly]({f['RUN_URL']}) of {f['COMMIT']} exited 0.")
        return
    rows = [r for r in f["SUMMARY"].replace("\r", "\n").split("\n") if r.strip() and not re.search(r": ok [0-9]+s$", r)]
    report(NIGHTLY, f"The host's [nightly report]({f['RUN_URL']}) failed:\n\n" + block(
        [f"commit: {f['COMMIT']}", f"exit: {f['STATUS']}", f"logs on the host: {f['LOGS']}", "rows that did not pass:"]
        + (["  " + r for r in rows] or ["  none named"])))


def watchdog():
    f = facts("OUTCOME", "RUN_URL", pattern={"OUTCOME": r"success|failure"})
    if f["OUTCOME"] == "success":
        close(SILENT, f"A report from the host's nightly arrived ([watchdog]({f['RUN_URL']})).")
    else:
        report(SILENT, f"No report from the host's nightly completed within 26 hours ([watchdog]({f['RUN_URL']})): "
                       "the host is off, its timer did not run, or scripts/nightly.sh could not reach GitHub "
                       "(systemctl --user status cyfr-nightly on the host).")


def main(argv):
    command = {"nightly": nightly, "watchdog": watchdog}.get(argv[0] if len(argv) == 1 else "")
    if command is None:
        print("usage: scripts/ci/reds.py nightly|watchdog", file=sys.stderr)
        return USAGE
    try:
        command()
    except ValueError as e:
        print(f"reds: a fact is malformed: {e}", file=sys.stderr)
        return USAGE
    except Unreadable as e:
        print(f"reds: {e}", file=sys.stderr)
        return ERROR
    return OK


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
