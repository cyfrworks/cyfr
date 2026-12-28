#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Aqua's browser in the backends image: cyfr-browser driving the image's Chromium in its kept home, framed over its terminal.

Run as docker-compose.yml's locus-backends service, driven only by requests
signed as CYFR signs them (harness.py). The browser is a kept program whose
command is cyfr-browser, opened as a terminal session in its kept home, as
the person's browser row is; this suite stands in for its one host,
Opus.Browser, speaking the driver's framing from its vector file,
tests/fixtures/browser_frames.json, whose cases it reproduces before any
container starts:

- The first exchange: the driver says hello once Chrome answers; a put of
  a page of about a megabyte of html and a `read` whose text is over a megabyte
  arrive whole, in numbered chunks, every chunk acknowledged and every
  frame's digest checked.
- With the host not acknowledging, the driver's output stops after the one
  unacknowledged chunk, and nothing is lost once the host acknowledges.
- A forced tail: the host acknowledges chunks blindly while the driver
  pours a response out, then keeps only the last 256 KiB of what the
  session printed, as Opus.Programs.Terminal hands a replacement tail; it
  takes no cut frame as whole, asks `again` from the first chunk it lacks,
  and gets the response whole. A driver started with a short --keep-ms
  answers `gone` for a response asked for again after that time, and for an
  id it never had.
- A person at the browser's screen (C12), a VNC client of this file's own
  that reads the screen's pixels and whose bytes the session carries: the
  window asked for is on top, whole, under Chrome's tabs and address bar;
  a dropdown's list, a date's calendar, a window a page opens and a page's
  box are on the screen and answer the person; what they type, and paste
  in any language, is in the page's field; while Aqua opens, clicks,
  types, reads, photographs, answers a box and closes another window,
  every letter the person types is in their own; Aqua's click and
  screenshot in a window another covers take no longer than in one none
  does; a newer viewer ends the older; with the host acknowledging
  nothing, on the screen and on a response beside it, the driver prints
  less than the 256 KiB tail, and both go on once it does; an address bar
  is refused a file, a page of Chrome's own and a page's source, and opens
  a public page (unless CYFR_TEST_OFFLINE=1); a page's download saves
  nothing. With nobody watching, an action that meets a box answers at
  once with a refusal that carries, apart from its own words, what the box
  says, and the keys Enter and Escape answer it, a page's question before
  it is left among them.
- Whose the keyboard is, in the same way: a window a person opens has it
  at once, whatever Aqua pressed just before, and one Aqua's press opens
  comes up over the page without it; what is typed for one viewer's window
  as a newer viewer's opens reaches nothing of the newer's; no view opens
  before its thread's window is in front, and a menu of Chrome's, a list or
  a calendar left open in another's keeps none out and is not in it; no key
  opens the developer
  tools; and no key of Aqua's, nor a page that press lets run, takes
  what the person copied.
- The screen as large as the view it is seen in, in the same way: within
  its bounds, Chrome's window fills it and what a person types goes on
  where it was as the view changes size; a window larger than the screen
  stands within it, its cross in reach, whether it opened so or the screen
  grew smaller, and keeps its size as the screen grows; once nobody
  watches, Aqua's pictures are as wide as ever. Its memory with one window
  is measured at the least and the largest.
- Two athanors' browsers at once: neither has the other's sign-ins or
  clipboard, each screen shows its own alone, each Chrome runs under a uid
  and in a space of its own that holds its athanor's disk, one display and
  one screen's socket, and a program of one finds or reaches none of the
  other's.
- Each operation once: open (a public page unless CYFR_TEST_OFFLINE=1, an
  address the guard refuses, and an address of another scheme), five
  failed opens that leave no window, page (a put of one file),
  read, click (a button whose click changes the page, seen by the next
  read), type, key, screenshot (a PNG that decodes) and close, with the
  errors no_window, bad_ref and bad_key.
- Pages put into the Chrome (C15), in a session that logs Chrome's
  network: a put of several files, handed over in parts as Opus.Browser
  hands it, loads under the reserved origin, its entry, a classic script,
  a module and its import, a stylesheet, a WebAssembly file, an image and
  a frame's file each answered by the driver from the put; the page is a
  secure context; its POSTs to invoke and action arrive as calls with
  their bodies' bytes in base64, named by their window, each call carrying
  exactly the fields the vector file's messages name, and the host's
  answers are the page's; a page that calls as it starts, before its load,
  sends a call naming its put, on its window's first put and on the put
  that replaces it; a frame of the reserved origin inside the page
  calls, as does a srcdoc frame, which acts with the page's origin, and a
  frame of another origin (data:) and a sandboxed frame of a put's file,
  which calls as an opaque origin, do not; a sandboxed frame runs in a
  process of its own; a socket and an
  event stream fail and the page goes on; a service worker's registration
  is refused; a dedicated worker is delivered its window's files and makes
  no call, nor does a shared worker; a page of one file loads the same
  way; a window the driver did not put, of the page's own origin, opened
  by the person's click, makes no call; a link between two pages of one
  put keeps the put, and a link away from it ends it; a window with no put
  is told the page at such an address is not loaded; a plain page with no head tag, handed
  as the host hands it (the vector file's plain_entry), has window.cyfr
  and loads a file named relative to its <base>; a put past its bound in
  bytes or files is refused; and over the session nothing left the box, no
  file the driver answered reached Chrome's network stack, and Chrome
  never asked a resolver for the reserved name.
- What a site reads to tell a browser's kind, in a first window and a
  later one: navigator.userAgent, userAgentData's brands and full versions
  and navigator.webdriver on a put page, and the User-Agent and Sec-CH-UA
  headers of a public request (unless CYFR_TEST_OFFLINE=1) as Chrome's own
  network log records them. Each is what Chromium itself says: its own
  brands at its own version, as the program gives it, no Headless, and
  navigator.webdriver false. The page, a frame of it, a sandboxed frame of
  it (another site), a dedicated worker, a worker that worker made and a
  shared worker, in the first window and the later one, and a window a
  page opened on a click, read the same User-Agent and brands, and each
  one's public request sends that User-Agent; a shared worker and an
  opened window read the page's high-entropy hints too. Started with its
  person (the vector file's person,
  ja-JP and Asia/Tokyo), the page, a frame of it, a dedicated worker, a
  worker that worker made and a shared worker, in the first window and
  the later one, read the person's zone and locale in Intl, a Date's
  offset in the zone and how a date is formatted, and their language as
  navigator.language and navigator.languages exactly as reported, and each
  one's public request carries that language as its Accept-Language, as
  Chrome sends it; a sandboxed frame, whose own process is told the locale
  once it runs, reads the person's languages and zone and may read
  Chrome's own locale in Intl; an ordinary font and a colour emoji render; a
  session started with no person reads
  Chrome's own en-US and UTC.
- A browser's start removes the Chrome the driver once fetched into its
  home and leaves the profile as it was.
- A cookie and a database's token a page set three seconds before the
  browser's session ended are there when the browser starts again, a page
  of its origin reading them, and the cache the page filled is not: the
  stopped browser's home is as large as before any page.
- A window put away and made again of the tabs it was told with, in order
  and the same one in front, holds the sign-in made in it: while Chrome
  runs on, and when Chrome was told to end right after a sign-in. Made
  again without its files, a put page says it is not loaded. A link that
  opens a new tab opens it beside the page it is on. Told that the tab
  a person left in front is another than its own, Aqua goes on from its
  address in its own. A fifth
  thread's window stands in the place of one put away, whose memory is
  measured; and of two athanors' windows of one name, each put away tells
  its own athanor's addresses alone.
- A view shows its own thread's windows alone, and what is typed there
  reaches no other's as they close. What a page of another thread asks for,
  or a frame of another site in it or in its tab, comes neither over the
  view nor among its thread's tabs, however many it asks for, and Aqua goes
  on there. A person's press on a link with Ctrl or Shift held opens it in
  their thread, and the window has the keyboard.
- A driver asked to end before its hello, while its Chrome starts, says
  hello once Chrome answers, then its bye, and exits 0.
  Every closed session reads to the driver's bye,
  its last message once its Chrome has exited, before anything Chrome
  wrote as it closed, a network log among them, is read.
- A saved profile that holds a known page does not reopen it, from the
  network or the cache: one the full Chrome made, whose session holds the
  page (a fixture below), and one the browser made, ended abruptly with a
  public page open, whose cache holds it (unless CYFR_TEST_OFFLINE=1).
- Another program in another kept home, under another uid, cannot read the
  browser's profile, nothing of the browser's uid listens on a TCP port,
  and Chrome runs on its debugging pipe with no debugging port.
- A driver whose Chrome cannot start says hello with an error and exits 1.
- Chrome reaches nothing by itself: its own network log over a start with
  nothing asked, and over one that shows a put page, on whose screen a
  person types and opens a new tab, shows no URL requested, no host
  resolved and no connection, but what the driver points at the reserved
  name, which fails inside Chrome.
- The browser is in the image and fetches nothing: the image holds
  Debian's Chromium, built for this machine, and under a
  row whose hosts admit no public host (the stack's own service name
  alone) the browser's driver says hello and its first window shows a
  page, and a page of Chinese, Japanese and Korean words draws their
  glyphs, not the missing-glyph box. A `node` and a `cyfr-stub` put in a kept folder's .local/bin:
  a shell there finds that `node` first and CYFR's own stub, and npm
  installs in the person's /work, which all their programs share. The home holds the browser's
  profile well within its 2 GiB bound. A person's own programs by the
  names of the screen's, first on their PATH, take no part in it.

It prints, without gating, the browser's memory with one, three and four
windows (the summed PSS of Chrome's processes and of the screen's, and the
session cgroup's memory.current), the time and frame count of the megabyte
read, puts of one, eight and thirty-two MiB handed over the session and
the time their largest file is answered whole in, what a shared worker
saw, the first start's time and the home's bytes, and, of the screen, its
pictures a second on a page that changes every frame, the messages and
calls that carry them, and the delay from a press to the picture that
shows it.

With --first-start it proves, for an image of another architecture, which
locus-arm64.yml and the release workflow's arm64 job start, that the
browser is in it and a person's tools come first, as above, and that the
browser's first start reads navigator.userAgent as Chromium's own, shows
its page on a person's screen and loads a public page.

Prerequisites: harness.py's, and the public network, for the public pages
(an open of one is skipped under CYFR_TEST_OFFLINE=1).
Usage: tests/locus-backends-image/browser.py [--first-start] IMAGE
"""

import base64
import hashlib
import itertools
import json
import os
import re
import struct
import subprocess
import sys
import time
import zlib

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from harness import (  # noqa: E402
    BOUNDS, KEPT_FIRST, KEPT_LAST, PORT, KEPT_ROOT, ROLE_UID, ROOT, SERVICE, Stack, disk_of, eventually, expect, home_of,
    owner_of, probe,
    require_docker, unb64,
)
import imagesuite  # noqa: E402

with open(os.path.join(ROOT, "tests", "fixtures", "browser_frames.json"), encoding="utf-8") as _frames:
    FRAMES = json.load(_frames)

START = FRAMES["start"].encode()
HEADER_BYTES = len(START) + 8 + 16
MAX_TO_HOST = FRAMES["max_to_host"]
MAX_TO_DRIVER = FRAMES["max_to_driver"]
# The tail Opus.Programs.Terminal hands in place of what it held when more
# came meanwhile than it keeps.
TAIL_BYTES = 256 * 1024
# The bytes one terminal input carries at most.
INPUT_BYTES = BOUNDS["max_chunk_bytes"]
# A put's bound and the bytes one part carries, a call's body's bound and a call's fields.
PUT = FRAMES["put"]
# The person the browser is started with in the session that reads its kind: their language and zone, its argv.
PERSON = FRAMES["person"]["accept"][0]
CALL = FRAMES["call"]
CALL_FIELDS = FRAMES["messages"]["call"]["fields"]
# Where a put's files sit: the reserved origin, under a tincture's address.
RESERVED = "https://cyfr.invalid"
ATHANOR = "ath_browser"


def root_of(name):
    return f"/t/{ATHANOR}/local/{name}"

# The title of what a window shows at a put's address when it holds no such put.
NOT_LOADED = "Page not loaded"

OWNER = owner_of("browser")
# A second athanor, which is another person's.
NEIGHBOUR = owner_of("neighbour")
# The browser's home is named as a real row's is, mcp_ and a UUID: Chrome's
# profile lock is a socket in its temporary folder, and a home this long
# leaves no room for it there unless the driver names that folder short.
BROWSER_HOME = "mcp_01890000-0000-7000-8000-00000000b005"
NEIGHBOUR_HOME = "mcp_01890000-0000-7000-8000-00000000b006"
BROKEN_HOME, OTHER_HOME, OFFLINE_HOME, TOOLS_HOME, FULL_HOME, COOKIE_HOME, TERM_HOME, WATCHED_HOME, AWAY_HOME = (
    f"mcp_browser-{name}" for name in ("broken", "other", "offline", "tools", "full", "cookie", "term", "watched", "away"))
# The bound Opus.Programs.Definition.browser/0 gives the browser's home.
HOME_MAX_BYTES = 2 << 30
BROWSER = {"name": "browser", "command": "cyfr-browser", "env": {}, "home": "kept", "home_max_bytes": HOME_MAX_BYTES}
# The image's Chromium, which the driver starts by its path.
CHROMIUM = "/usr/lib/chromium/chromium"
# A row held to the stack's own service name, which the guard admits, reaches no public host: a program under it
# that fetched anything would fail.
NO_PUBLIC_HOST = {"hosts": [SERVICE]}
PROGRAMS = [
    BROWSER,
    {**BROWSER, "name": "offline-browser", **NO_PUBLIC_HOST},
    probe(home="kept"),
]
# How long a start with nothing asked is watched for traffic of Chrome's own.
QUIET_S = 30
SHORT_KEEP_MS = 3000
# The owner's lease is renewed this often, as CYFR's box renews it: the first start fetches Chrome, and the suite
# outlasts one lease (at most 60 s).
RENEW_S = 10
_renewed = [0.0]
_leased = [OWNER]


def keep_lease(c):
    """Renews the owners' leases when RENEW_S have passed since the last renewal."""
    if time.monotonic() - _renewed[0] >= RENEW_S:
        for owner in _leased:
            c.running(owner)
        _renewed[0] = time.monotonic()


# ————— the framing, as the vector file defines it —————


def encode(body):
    """One body framed."""
    return START + b"%08x" % len(body) + hashlib.sha256(body).hexdigest()[:16].encode() + body + b"\n"


def wire(message):
    """A message's body as the host writes it: compact JSON, which escapes every byte below 0x20."""
    return json.dumps(message, separators=(",", ":"), ensure_ascii=False).encode()


def header_byte(i, c):
    if i < len(START):
        return c == START[i]
    return c in b"0123456789abcdef"


class Reader:
    """Takes whole frames out of a byte stream cut anywhere, as the vector file's comment says."""

    def __init__(self, maximum):
        self.max = maximum
        self.buf = b""

    def feed(self, data):
        self.buf += data
        bodies = []
        while True:
            start = self.buf.find(START[:1])
            if start < 0:
                self.buf = b""
                return bodies
            self.buf = self.buf[start:]
            body, used = self._take()
            if used == 0:
                return bodies
            if body is not None:
                bodies.append(body)
            self.buf = self.buf[used:]

    def _take(self):
        b = self.buf
        for i in range(1, min(HEADER_BYTES, len(b))):
            if not header_byte(i, b[i]):
                return None, 1
        if len(b) < HEADER_BYTES:
            return None, 0
        length = int(b[len(START):len(START) + 8], 16)
        if length == 0 or length > self.max:
            return None, 1
        end = HEADER_BYTES + length
        if b.find(START[:1], HEADER_BYTES, min(len(b), end)) >= 0:
            return None, 1
        if len(b) <= end:
            return None, 0
        if b[end] != 0x0A:
            return None, 1
        body = b[HEADER_BYTES:end]
        if hashlib.sha256(body).hexdigest()[:16].encode() != b[len(START) + 8:HEADER_BYTES]:
            return None, 1
        return body, end + 1


def check_frames():
    """The framing here reproduces every encode and decode case of the vector file."""
    wrong = {}
    for case in FRAMES["encode"]:
        if encode(case["body"].encode()) != case["frame"].encode():
            wrong[f"encode: {case['name']}"] = encode(case["body"].encode()).decode()
    for case in FRAMES["decode"]:
        reader = Reader(case["max"])
        taken = [body.decode() for piece in case["stream"] for body in reader.feed(piece.encode())]
        if taken != case["frames"] or reader.buf != case["rest"].encode():
            wrong[f"decode: {case['name']}"] = {"taken": taken, "rest": reader.buf.decode()}
    if wrong:
        sys.exit("FAIL: browser.py does not frame as tests/fixtures/browser_frames.json says\n"
                 + json.dumps(wrong, indent=2))


check_frames()


# ————— the host of the driver's session —————


class Host:
    """Opus.Browser's side of one driver session: framed messages in and out over the terminal's bytes."""

    def __init__(self, stack, c, home, argv=(), program="browser", owner=OWNER):
        self.stack, self.c, self.owner = stack, c, owner
        status, opened = c.open(owner, program, key=home, mode="terminal", argv=list(argv), rows=24, cols=80,
                                home_id=home)
        expect(status == 200 and opened["status"] == "running", f"the browser opens as a terminal in {home}", opened)
        self.session = opened["session"]
        self.after = 0
        self.reader = Reader(MAX_TO_HOST)
        self.inbox = []
        self.screens = {}
        self.meanwhile = None
        self.printed = 0
        self.calls = 0
        self.running = True
        self.exit_code = None

    def raw(self, wait_ms=2_000):
        """The bytes the session printed since the last read, none dropped."""
        keep_lease(self.c)
        self.calls += 1
        status, answer = self.c.output(self.owner, self.session, self.after, wait_ms)
        if status != 200:
            sys.exit(f"FAIL: an output of the browser's session is refused: {status} {answer}")
        if answer.get("dropped"):
            sys.exit(f"FAIL: the service dropped the browser's output: {answer['dropped']} chunks")
        data = b""
        for chunk in answer["chunks"]:
            data += unb64(chunk["bytes"])
            self.after = chunk["seq"]
        self.printed += len(data)
        self.running, self.exit_code = answer["running"], answer.get("exit_code")
        return data

    def read(self, wait_ms=2_000):
        """Reads the session once, giving every message it completes to the screen it names or to the inbox, once
        `meanwhile` has done what it does beside the reading."""
        if self.meanwhile:
            does, self.meanwhile = self.meanwhile, None
            does()
            self.meanwhile, wait_ms = does, 20
        self.say()
        drawn = set()
        for body in self.reader.feed(self.raw(wait_ms)):
            m = json.loads(body)
            screen = self.screens.get(m.get("id")) if m["t"] in ("screen", "screenack", "screenend") else None
            if screen is None:
                self.inbox.append(m)
                continue
            screen.message(m)
            if m["t"] == "screen" and not screen.holding:
                drawn.add(screen)
        for screen in drawn:
            screen.acknowledge()

    def write(self, data):
        for i in range(0, len(data), INPUT_BYTES):
            self.calls += 1
            status, answer = self.c.input(self.owner, self.session, data[i:i + INPUT_BYTES])
            if status != 200 or answer.get("status") != "running":
                _, state = self.c.output(self.owner, self.session, self.after, 0)
                state = {k: v for k, v in (state or {}).items() if k != "chunks"}
                sys.exit(f"FAIL: input {i // INPUT_BYTES} of {-(-len(data) // INPUT_BYTES)} to the browser's session "
                         f"is refused: {status} {answer}; the session: {state}\n"
                         + "\n".join(self.stack.logs().splitlines()[-30:]))

    def send(self, message):
        self.say()
        self.write(encode(wire(message)))

    def say(self):
        """Carries up what each person at a screen has pressed since the last, gathered."""
        for screen in list(self.screens.values()):
            screen.say()

    def take(self, want, what, timeout_s=60):
        """The first message `want` accepts, read until it arrives; the inbox keeps the others."""
        deadline = time.monotonic() + timeout_s
        while True:
            for message in self.inbox:
                if want(message):
                    self.inbox.remove(message)
                    return message
            if not self.running or time.monotonic() > deadline:
                sys.exit(f"FAIL: {what} never arrived (running: {self.running}): {self.inbox[-5:]}")
            self.read()

    def hello(self):
        return self.take(lambda m: m["t"] == "hello", "the driver's hello")

    def response(self, id, parts=None, timeout_s=60):
        """Response `id` whole, every chunk acknowledged as it arrives: (its answer, its text's bytes, frames read).

        `parts` holds chunks already taken, by seq; chunks arrive in order
        from where the driver was asked to send.
        """
        parts = dict(parts or {})
        frames = 0
        expected = None
        while True:
            m = self.take(lambda m: m["t"] in ("res", "gone") and m["id"] == id, f"response {id}", timeout_s)
            if m["t"] == "gone":
                return {"gone": True}, b"", frames
            if expected is not None and m["seq"] != expected:
                sys.exit(f"FAIL: response {id} sent chunk {m['seq']} after {expected - 1}")
            frames += 1
            parts[m["seq"]] = base64.b64decode(m["part"], validate=True)
            self.send({"t": "ack", "id": id, "seq": m["seq"]})
            expected = m["seq"] + 1
            if m["seq"] == m["of"] - 1:
                if sorted(parts) != list(range(m["of"])):
                    sys.exit(f"FAIL: response {id} ended holding chunks {sorted(parts)} of {m['of']}")
                text = b"".join(parts[seq] for seq in range(m["of"]))
                return json.loads(text), text, frames

    def quiet(self, seconds, want):
        """Reads for `seconds`; the messages `want` accepts that came meanwhile."""
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            self.read(500)
        came = [m for m in self.inbox if want(m)]
        return came

    def ask(self, id, win, op, args=None):
        self.send({"t": "req", "id": id, "win": win, "op": op, "args": args or {}})
        return self.response(id)[0]

    def send_put(self, id, win, files, root, entry="index.html"):
        """Hands a put over as Opus.Browser does: its `page` request naming each file's path, type and size, then the
        files' bytes end to end in `part`s of at most PUT["part_bytes"], in order."""
        data = b"".join(body for _path, _type, body in files)
        parts = [data[i:i + PUT["part_bytes"]] for i in range(0, len(data), PUT["part_bytes"])]
        self.send({"t": "req", "id": id, "win": win, "op": "page", "of": len(parts), "args": {
            "root": root, "entry": entry, "files": [{"path": path, "type": typ, "size": len(body)}
                                                    for path, typ, body in files]}})
        self.write(b"".join(encode(wire({"t": "part", "id": id, "seq": seq, "part": base64.b64encode(part).decode()}))
                            for seq, part in enumerate(parts)))

    def put(self, id, win, files, root, entry="index.html"):
        self.send_put(id, win, files, root, entry)
        return self.response(id)[0]

    def put_html(self, id, win, html, name="page"):
        """A page of one file, its entry."""
        return self.put(id, win, [("index.html", "text/html", html.encode())], root_of(name))

    def told(self, kind, win=None):
        """The last of what the driver told of its windows, or of the tabs of window `win`."""
        said = [m for m in self.inbox if m["t"] == kind and m.get("win") == win]
        return said[-1] if said else None

    def put_away(self, id, win):
        """Puts window `win` away; answers the tabs it was last told with."""
        ok(self.ask(id, win, "putaway"), f"window {win} is put away")
        expect(win not in self.told("windows")["names"], "a window put away stands no more", self.told("windows"))
        return self.told("tabs", win)

    def restore(self, id, win, told, html=None):
        """Makes window `win` again of the tabs it was told with, its page's put beside them when given."""
        args = {"tabs": told["tabs"], "front": told["front"]}
        if html is None:
            return ok(self.ask(id, win, "restore", args), f"window {win} is made again")
        body = html.encode()
        root = next(t["url"] for t in told["tabs"] if t["by"] == "aqua").removeprefix(RESERVED)
        self.send({"t": "req", "id": id, "win": win, "op": "restore", "of": 1, "args": {
            **args, "root": root, "entry": "index.html", "files": [{"path": "index.html", "type": "text/html",
                                                                    "size": len(body)}]}})
        self.send({"t": "part", "id": id, "seq": 0, "part": base64.b64encode(body).decode()})
        return ok(self.response(id)[0], f"window {win} is made again with its page")

    def close(self):
        """Tells the driver to end and reads it to its bye, as its host does, then closes the session: its Chrome has
        exited, so what Chrome writes as it closes, its profile and a network log, is written. Answers how long the
        driver took."""
        self.screens.clear()
        self.send({"t": "end"})
        started = time.monotonic()
        self.take(lambda m: m["t"] == "bye", "the bye of a driver told to end", FRAMES["end_ms"] / 1000)
        took = time.monotonic() - started
        status, closed = self.c.close(self.owner, self.session)
        expect(status == 200, "the ended browser's session is closed", closed)
        return took

    def drop(self):
        """Closes the session with nothing said to the driver first, as one whose row changed is: the keeper gives the
        driver a moment to end."""
        self.screens.clear()
        status, closed = self.c.close(self.owner, self.session)
        expect(status == 200, "the browser's session is closed with nothing said first", closed)


def ok(answer, what):
    expect("ok" in answer, what, answer)
    return answer["ok"]


def refused(answer, code, what):
    expect(answer.get("error", {}).get("code") == code and answer["error"]["message"].endswith("."), what, answer)


# ————— pages —————


def megabyte_page():
    """About a megabyte of html whose read is over a megabyte of text: short paragraphs, each its own line."""
    paragraphs = [f"<p>Paragraph {i:05d}: the browser reads every line of a long page and none is lost.</p>"
                  for i in range(12_000)]
    return "<title>A long page</title>" + "".join(paragraphs)


def article(n):
    """A realistic page: a site's header and navigation, an article with headings, lists, a table and a form, a footer."""
    words = ("the river runs past the old mill where the town keeps its records and the people meet on market days "
             "to trade grain wool and news of the valley").split()
    def sentence(i, length=18):
        return " ".join(words[(i * 7 + k) % len(words)] for k in range(length)).capitalize() + "."
    parts = [f"<title>Valley news {n}</title><style>body{{font-family:'Liberation Sans',sans-serif;margin:0}}"
             "header,footer{background:#234;color:#fff;padding:12px}nav a{color:#cde;margin-right:10px}"
             "main{max-width:860px;margin:auto;padding:16px}table{border-collapse:collapse}"
             "td,th{border:1px solid #999;padding:4px}.card{box-shadow:0 1px 4px #0003;padding:8px;margin:8px 0}</style>",
             "<header><h1>The Valley Gazette</h1><nav>"
             + "".join(f"<a href='/section/{i}'>Section {i}</a>" for i in range(30)) + "</nav></header><main>",
             f"<article><h2>Edition {n}</h2>"]
    for section in range(12):
        parts.append(f"<h3>Part {section}</h3>")
        parts += [f"<p>{sentence(section * 10 + p)} {sentence(section * 10 + p + 3)} {sentence(section + p, 25)}</p>"
                  for p in range(6)]
        parts.append("<ul>" + "".join(f"<li>{sentence(section + li, 8)}</li>" for li in range(5)) + "</ul>")
        parts.append(f"<div class=card><svg width=120 height=60><rect width=120 height=60 fill='#{section:02x}6a9c'/>"
                     f"<circle cx=60 cy=30 r={10 + section} fill='#fc3'/></svg> {sentence(section, 12)}</div>")
    parts.append("<table><tr><th>Market</th><th>Grain</th><th>Wool</th><th>Day</th></tr>"
                 + "".join(f"<tr><td>Town {r}</td><td>{r * 3}</td><td>{r * 5}</td><td>Day {r % 7}</td></tr>"
                           for r in range(25)) + "</table>")
    parts.append("<form><label>Name <input name=name></label><label>Town <select><option>North</option>"
                 "<option>South</option></select></label><label><input type=checkbox> Subscribe</label>"
                 "<button type=button>Send</button></form></article></main>")
    parts.append("<footer>" + "".join(f"<a href='/about/{i}'>About {i}</a> " for i in range(15)) + "</footer>")
    return "".join(parts)


# A page that changes every frame, so Chrome draws as fast as it can.
ANIMATED_PAGE = ("<title>Animated</title><body style='margin:0'><div id=b style='width:100vw;height:100vh'></div>"
                 "<script>let n=0;(function f(){n++;document.getElementById('b').style.background="
                 "'hsl('+(n%360)+',70%,50%)';document.getElementById('b').textContent=n;requestAnimationFrame(f)})()"
                 "</script></body>")

# A page that draws other noise every frame, which no encoding makes small.
NOISE_PAGE = ("<title>noise</title><canvas id=c width=400 height=300></canvas><script>const x=c.getContext('2d'),"
              "i=x.createImageData(400,300);(function f(){for(let n=0;n<48e4;n+=65536)crypto.getRandomValues("
              "i.data.subarray(n,n+65536));x.putImageData(i,0,0);requestAnimationFrame(f)})()</script>")

# A page that changes its colour on a press and nowhere else, so what the screen shows next shows the press.
PRESS_PAGE = ("<title>press</title><body style='margin:0;height:100vh;background:#ff8000' onmousedown=\"document.body.style"
              ".background=document.body.style.background=='rgb(0, 128, 255)'?'#ff8000':'#0080ff'\"></body>")

PROBE_PAGE = ("<title>Probe page</title><h1 id=h>Before</h1>"
              "<button onclick=\"document.getElementById('h').textContent='After'\">Change</button>"
              "<label>Name <input id=name></label><a href='#second'>Second</a>")


def ref_of(text, role, name):
    """The ref a read gives the node of `role` and `name`."""
    for line in text.splitlines():
        line = line.strip()
        prefix_end = line.find("] ")
        if line.startswith("[") and line[prefix_end + 2:].startswith(f'{role} "{name}"'):
            return line[1:prefix_end]
    sys.exit(f"FAIL: the read gives no ref to {role} {name!r}:\n{text}")


def png_size(data):
    """The width and height of a PNG that decodes: every chunk's CRC holds and its pixels inflate to their size."""
    expect(data[:8] == b"\x89PNG\r\n\x1a\n", "the screenshot is a PNG")
    at, idat, header = 8, b"", None
    while at < len(data):
        length, kind = struct.unpack(">I4s", data[at:at + 8])
        chunk = data[at + 8:at + 8 + length]
        crc, = struct.unpack(">I", data[at + 8 + length:at + 12 + length])
        if zlib.crc32(kind + chunk) != crc:
            sys.exit(f"FAIL: the PNG's {kind!r} chunk fails its CRC")
        if kind == b"IHDR":
            header = struct.unpack(">IIBBBBB", chunk)
        elif kind == b"IDAT":
            idat += chunk
        at += 12 + length
    width, height, depth, color, _compression, _filter, interlace = header
    channels = {0: 1, 2: 3, 4: 2, 6: 4}[color]
    pixels = zlib.decompress(idat)
    expect(depth == 8 and interlace == 0 and len(pixels) == height * (1 + width * channels),
           "the PNG's pixels inflate to its width and height", [width, height, depth, color, len(pixels)])
    return width, height


# ————— what the box holds —————


def is_chrome(cmd):
    """Whether a command line is the image's Chromium."""
    return cmd.split(" ", 1)[0] == CHROMIUM


def chrome_processes(stack, uid):
    return [p for p in stack.processes() if uid in p["uids"] and is_chrome(p["cmd"])]


def home_uid(stack, home):
    """The uid a kept home belongs to: its person's disk's, read from the disk's folder, which the role's user
    reaches by name."""
    return int(imagesuite.read_output(stack.exec(f"stat -c %u {disk_of(OWNER)}"), f"{home}'s owner"))


def as_home(stack, home, script, what):
    """`script` run as the home's disk's uid, which alone enters it."""
    return imagesuite.read_output(stack.exec(script, user=str(home_uid(stack, home))), what)


def home_bytes(stack, home, path=""):
    return int(as_home(stack, home, f"du -sb {home_of(OWNER, home)}{path}", f"{home}'s bytes").split()[0])


def memory(stack, uid, driver):
    """The browser's summed PSS, Chrome's and the screen's, the session cgroup's memory.current, in MiB, and the uid's
    threads and the most descriptors one of its processes holds, which its nproc and nofile limits bound.

    The memory is read as root, since a session's user namespace is its own, which its uid outside it is held out of.
    """
    ids = f"{uid}:{uid}"

    def pss(pids):
        read = imagesuite.read_output(stack.exec(
            f"for p in {' '.join(str(p) for p in pids)}; do awk '/^Pss:/ {{print $2}}' /proc/$p/smaps_rollup 2>/dev/null; "
            "done; true"), "the browser's PSS").split()
        return f"{sum(int(k) for k in read) / 1024:.0f} MiB over {len(read)} processes"

    chrome = [p["pid"] for p in chrome_processes(stack, uid)]
    screen = [p["pid"] for p in stack.under_uid(uid) if p["cmd"].split(" ", 1)[0].endswith(("Xtigervnc", "fvwm"))]
    path = imagesuite.read_output(stack.exec(f"sed -n 's/^0:://p' /proc/{driver}/cgroup"), "the session's cgroup").strip()
    current = stack.exec(f"cat /sys/fs/cgroup{path}/memory.current; grep -E '^(anon|file) ' /sys/fs/cgroup{path}/memory.stat")
    if current.returncode == 0:
        lines = current.stdout.split("\n")
        parts = dict(line.split() for line in lines[1:] if line.strip())
        # The file part holds the page cache of the image's Chromium and the profile, which the kernel reclaims first.
        cgroup = (f"{int(lines[0]) / 2**20:.0f} MiB (anon {int(parts['anon']) / 2**20:.0f}, "
                  f"file {int(parts['file']) / 2**20:.0f})")
    else:
        cgroup = "unreadable"
    every = " ".join(str(p["pid"]) for p in stack.under_uid(uid))
    counts = imagesuite.read_output(stack.exec(
        f"for p in {every}; do echo $(ls /proc/$p/task 2>/dev/null | wc -l) $(ls /proc/$p/fd 2>/dev/null | wc -l); done",
        user=ids), "the uid's threads and descriptors").split("\n")
    threads = sum(int(line.split()[0]) for line in counts if line.strip())
    descriptors = max(int(line.split()[1]) for line in counts if line.strip())
    return (f"PSS {pss(chrome)} and the screen's {pss(screen)}, "
            f"cgroup memory.current {cgroup}; the uid's threads {threads}, most descriptors of one process {descriptors}")


def net_log(text):
    """A Chrome network log as an object. A log Chrome did not close is read up to its last whole event; a text that
    is no log either way fails the suite saying its length and how it begins, and a log that holds no event fails it
    too: it shows nothing leaving, so it is no reading of what did."""
    cut = text.rstrip()
    for whole in (cut, cut.rstrip(",") + "]}"):
        try:
            log = json.loads(whole)
        except json.JSONDecodeError:
            continue
        if not isinstance(log, dict) or not isinstance(log.get("events"), list) or not log["events"]:
            sys.exit(f"FAIL: Chrome's network log holds no event: {whole[:200]}")
        return log
    raw = text.encode()
    sys.exit(f"FAIL: Chrome's network log is no log: {len(raw)} bytes, beginning {raw[:80]!r}")


def check_net_log():
    """`net_log` reads a closed log and one cut after an event, and says of any other text its length and start."""
    closed = '{"constants": {}, "events": [{"type": 1}]}'
    wrong = {}
    for name, text in (("closed", closed), ("cut after an event", closed[:-2] + ",\n")):
        if net_log(text) != json.loads(closed):
            wrong[name] = net_log(text)
    for name, text, says in (("empty", "", "0 bytes, beginning b''"),
                             ("not a log", "\x00\x00 events", "9 bytes, beginning b'\\x00\\x00 events'")):
        try:
            wrong[name] = net_log(text)
        except SystemExit as failed:
            if str(failed.code) != f"FAIL: Chrome's network log is no log: {says}":
                wrong[name] = str(failed.code)
    try:
        wrong["no event"] = net_log('{"constants": {}, "events": []}')
    except SystemExit as failed:
        if not str(failed.code).startswith("FAIL: Chrome's network log holds no event: "):
            wrong["no event"] = str(failed.code)
    if wrong:
        sys.exit("FAIL: browser.py does not read a network log, or say what is none, as it should\n"
                 + json.dumps(wrong, indent=2))


check_net_log()


def net_log_leaving(text):
    """What a Chrome network log shows leaving: the URLs requested, the hosts resolved and the addresses connected to,
    but for what is asked of the reserved name, which the driver's resolver rule fails inside Chrome."""
    log = net_log(text)
    names = {number: name for name, number in log["constants"]["logEventTypes"].items()}
    found = set()
    for event in log["events"]:
        kind, params = names.get(event.get("type")), event.get("params") or {}
        if kind == "URL_REQUEST_START_JOB" and "url" in params:
            if not params["url"].startswith(RESERVED + "/"):
                found.add(("url", params["url"]))
        elif kind in ("HOST_RESOLVER_MANAGER_REQUEST", "HOST_RESOLVER_MANAGER_JOB", "HOST_RESOLVER_DNS_TASK") \
                and "host" in params:
            if params["host"] != "https://~notfound":
                found.add(("host", params["host"]))
        elif kind in ("TCP_CONNECT_ATTEMPT", "TCP_CONNECT") and "address" in params:
            found.add(("connect", params["address"]))
    return sorted(found)


# The guard answers a routed space's names on 127.0.0.11:53 (0B00007F:0035
# in the kernel's table), on sockets of the space's own namespace.
GUARD_NAMES = "0B00007F:0035"


def tcp_listeners(stack, pid):
    """Every listening TCP socket of the network namespace `pid` runs in, both families, but the guard's name socket:
    (port, uid)."""
    table = imagesuite.read_output(stack.exec(f"cat /proc/{pid}/net/tcp /proc/{pid}/net/tcp6"), f"the TCP tables of {pid}")
    listening = []
    for line in table.splitlines():
        fields = line.split()
        if len(fields) > 7 and fields[3] == "0A" and fields[1] != GUARD_NAMES:
            listening.append((int(fields[1].rsplit(":", 1)[1], 16), int(fields[7])))
    return listening


# The ELF machine of a binary built for each `uname -m` a box may report.
ELF_MACHINE = {"x86_64": "3e00", "aarch64": "b700"}


# ————— pages put into the Chrome, and their calls (C15) —————

# A WebAssembly module whose one export adds two i32s, and a PNG of one pixel.
ADD_WASM = bytes.fromhex("0061736d0100000001070160027f7f017f030201000707010361646400000a09010700200020016a0b")
PIXEL_PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")

# A frame answers its parent's message by posting a call of its own, as a simple request, which no preflight
# precedes, and says how it went.
FRAME_POST = ("addEventListener('message', async e => { let result; try { const r = await fetch('" + RESERVED
              + "/_f/v1/invoke', {method: 'POST', mode: 'no-cors', body: JSON.stringify({from: FROM})});"
              " result = r.type + ' ' + r.status + (r.type === 'opaque' ? '' : ' ' + await r.text()) }"
              " catch (err) { result = 'rejected ' + err.name } parent.postMessage({id: e.data.id, result}, '*') })")


def html_attribute(text):
    return text.replace("&", "&amp;").replace('"', "&quot;").replace("<", "&lt;").replace(">", "&gt;")


def proof_site(root):
    """A built site of several files under `root`, its entry naming its own directory in a <base> as the host's
    head tags do: a classic script, a module that imports another, a stylesheet, a WebAssembly file, an image, a
    frame of one of its files, frames of no origin of its own (data:, srcdoc, a sandbox), a dedicated, a shared and
    a service worker, a socket and an event stream. On load its proof script runs each, every step bounded, and
    writes what it saw into the title."""
    from urllib.parse import quote
    data_frame = "data:text/html," + quote(f"<script>const FROM = 'data'; {FRAME_POST}</script>")
    srcdoc = html_attribute(f"<script>const FROM = 'srcdoc'; {FRAME_POST}</script>")
    entry = (f'<!doctype html><html><head><base href="{root}/"><title>loading</title>'
             '<link rel=stylesheet href="style.css"><script src="app.js"></script>'
             '<script type=module src="main.mjs"></script></head>'
             '<body><h1 id=h>A site</h1><img id=img src="pic.png" alt="">'
             '<iframe id=same src="frame.html"></iframe>'
             f'<iframe id=data src="{html_attribute(data_frame)}"></iframe>'
             f'<iframe id=srcdoc srcdoc="{srcdoc}"></iframe>'
             '<iframe id=sandboxed sandbox="allow-scripts" src="frame.html"></iframe>'
             '<script src="proof.js"></script></body></html>')
    proof = """
const out = {};
const bounded = (p, ms = 8000) => Promise.race([p, new Promise(r => setTimeout(() => r('timeout'), ms))]);
const step = async (name, p) => { try { out[name] = await bounded(p) } catch (e) { out[name] = 'rejected ' + (e && e.name) } };
const post = async (path, from) => { const r = await fetch(path, {method: 'POST', headers: {'content-type': 'application/json'},
  body: JSON.stringify({from})}); return r.status + ' ' + await r.text() };
const ask = id => new Promise(resolve => { const asked = Math.random();
  addEventListener('message', function on(e) { if (e.data && e.data.id === asked) { removeEventListener('message', on); resolve(e.data.result) } });
  document.getElementById(id).contentWindow.postMessage({id: asked}, '*') });
addEventListener('load', async () => {
  out.secure = window.isSecureContext;
  out.classic = window.classic === 1;
  out.module = window.moduleValue === 42;
  out.css = getComputedStyle(document.getElementById('h')).color;
  out.image = document.getElementById('img').naturalWidth;
  out.frameFile = document.getElementById('same').contentWindow.kind;
  await step('wasm', WebAssembly.instantiateStreaming(fetch('add.wasm')).then(m => m.instance.exports.add(2, 3)));
  await step('post', post('/_f/v1/invoke', 'page'));
  await step('frame', ask('same'));
  await step('data', ask('data'));
  await step('srcdoc', ask('srcdoc'));
  await step('sandboxed', ask('sandboxed'));
  await step('socket', new Promise(r => { const w = new WebSocket('wss://cyfr.invalid/socket'); w.onerror = () => r('error'); w.onopen = () => r('open') }));
  await step('events', new Promise(r => { const e = new EventSource('events'); e.onerror = () => { r('error ' + e.readyState); e.close() }; e.onopen = () => r('open') }));
  await step('worker', new Promise(r => { const w = new Worker('worker.js'); w.onmessage = e => r(e.data); w.onerror = () => r('error') }));
  await step('shared', new Promise(r => { const w = new SharedWorker('shared.js'); w.port.onmessage = e => r(e.data); w.onerror = () => r('error') }));
  await step('serviceWorker', navigator.serviceWorker.register('sw.js').then(() => 'registered', e => 'rejected ' + e.name));
  out.after = 'responsive';
  document.title = 'done ' + JSON.stringify(out);
});
"""
    worker = """(async () => { const out = {};
  try { const r = await fetch(LIB); out.get = r.status + ' ' + (await r.text()) } catch (e) { out.get = 'rejected ' + e.name }
  try { const r = await fetch('/_f/v1/invoke', {method: 'POST', body: JSON.stringify({from: FROM})}); out.post = r.status + ' ' + await r.text() }
  catch (e) { out.post = 'rejected ' + e.name }
  return out })()"""
    return [
        ("index.html", "text/html", entry.encode()),
        ("proof.js", "text/javascript", proof.encode()),
        ("app.js", "text/javascript", b"window.classic = 1;"),
        ("main.mjs", "text/javascript", b"import {v} from './lib.mjs'; window.moduleValue = v;"),
        ("lib.mjs", "text/javascript", b"export const v = 42;"),
        ("style.css", "text/css", b"h1 { color: rgb(1, 2, 3) }"),
        ("add.wasm", "application/wasm", ADD_WASM),
        ("pic.png", "image/png", PIXEL_PNG),
        ("frame.html", "text/html",
         f"<!doctype html><title>frame</title><script>window.kind = 'frame'; const FROM = self.origin === 'null' ? "
         f"'sandboxed' : 'frame'; {FRAME_POST}</script>".encode()),
        ("worker.js", "text/javascript",
         f"const FROM = 'worker', LIB = 'lib.mjs'; {worker}.then(out => postMessage(out));".encode()),
        ("shared.js", "text/javascript",
         f"const FROM = 'shared', LIB = 'shared-lib.mjs'; onconnect = e => {worker}.then(out => e.ports[0].postMessage(out));"
         .encode()),
        ("shared-lib.mjs", "text/javascript", b"export const v = 43;"),
        ("sw.js", "text/javascript", b"addEventListener('fetch', () => {});"),
    ]


# A page that, when clicked, opens a window of its own origin that the driver did not put, whose script posts a call.
POPUP_PAGE = ("<title>popup</title><body style='margin:0;background:#0b6e4f'><div id=d style='width:100vw;height:100vh' onclick=\"popup()\">"
              "</div><script>function popup() { const w = window.open('', '_blank'); if (!w) { document.title = 'popup "
              "blocked'; return } addEventListener('message', e => { document.title = 'popup ' + e.data });"
              " w.document.write('<script>fetch(\\'" + RESERVED + "/_f/v1/invoke\\', {method: \\'POST\\', mode: "
              "\\'no-cors\\', body: \\'{\"from\":\"popup\"}\\'}).then(r => opener.postMessage(r.type + \\' \\' + r.status, "
              "\\'*\\'), e => opener.postMessage(\\'rejected \\' + e.name, \\'*\\'))<\\/script>'); w.document.close() }"
              "</script></body>")

# A page whose sandboxed frame runs without rest for three seconds, titled with the longest its own script then waited,
# in milliseconds.
BUSY_FRAME_PAGE = """<title>loading</title><script>let last = performance.now(), stood = 0, busy = 0;
setInterval(() => { const now = performance.now(); if (busy) stood = Math.max(stood, now - last); last = now }, 20);
addEventListener('message', e => { if (e.data === 'busy') busy = 1; else setTimeout(() =>
document.title = 'stood ' + Math.round(stood), 100) })</script>
<iframe sandbox=allow-scripts srcdoc="<script>parent.postMessage('busy', '*'); setTimeout(() => { const t = Date.now();
while (Date.now() - t < 3000); parent.postMessage('rested', '*') }, 100)</script>"></iframe>"""
ONE_PAGE = "<title>one</title><script>document.title = 'one ' + isSecureContext + ' ' + location.href</script>"


def startup_site(n, root):
    """A page that calls as it starts, from its head, saying the document's state then, and titles itself with the
    answer; its load waits for an image of 4 MiB, so its put's answer, which waits for the load, likely comes after
    the call."""
    entry = ("<title>loading</title><script>fetch('/_f/v1/invoke', {method: 'POST', headers: {'content-type': "
             "'application/json'}, body: JSON.stringify({from: 'startup " + str(n) + "', state: document.readyState})})"
             ".then(r => r.text()).then(t => document.title = 'started ' + t)</script><img src='" + root + "/pad.png'>")
    return [("index.html", "text/html", entry.encode()), ("pad.png", "image/png", os.urandom(4 << 20))]


def measured_site(root, total):
    """A built site of `total` bytes in several files under `root`, raw bytes most of it, its entry fetching the
    largest and writing into its title its status, length, the milliseconds it took and its SHA-256."""
    entry = (b'<!doctype html><base href="' + root.encode() + b'/"><title>loading</title><script>(async () => {'
             b" const t0 = performance.now();"
             b" const r = await fetch('big.bin'); const b = await r.arrayBuffer(); const ms = performance.now() - t0;"
             b" const d = [...new Uint8Array(await crypto.subtle.digest('SHA-256', b))].map(x => x.toString(16)"
             b".padStart(2, '0')).join(''); document.title = 'big ' + r.status + ' ' + b.byteLength + ' ' +"
             b" Math.round(ms) + ' ' + d })()</script>")
    files = [("index.html", "text/html", entry), ("style.css", "text/css", b"body { margin: 0 }"),
             ("app.js", "text/javascript", b"/*" + b"x" * (total // 64) + b"*/"),
             ("asset.bin", "application/octet-stream", os.urandom(total // 16))]
    files.append(("big.bin", "application/octet-stream", os.urandom(total - sum(len(body) for _p, _t, body in files))))
    return files


def answer_calls(p, seen):
    """Answers every call the inbox holds with its sender's name, keeping each in `seen` with its body's bytes, which
    travel in base64, as `text`."""
    for m in [m for m in p.inbox if m["t"] == "call"]:
        p.inbox.remove(m)
        expect(sorted(m) == sorted(CALL_FIELDS), "a call carries exactly the fields the vectors name", m)
        m["text"] = base64.b64decode(m["body"], validate=True).decode(errors="replace")
        seen.append(m)
        try:
            sender = json.loads(m["text"]).get("from")
        except (ValueError, AttributeError):
            sender = None
        p.send({"t": "answer", "id": m["id"], "status": 200, "body": json.dumps({"echo": sender})})


def titled(p, win, prefix, ids, seen, timeout_s=150):
    """The rest of the title of the page in `win` once it begins with `prefix`, its calls answered meanwhile."""
    deadline = time.monotonic() + timeout_s
    while True:
        p.read(300)
        answer_calls(p, seen)
        title = ok(p.ask(next(ids), win, "read"), f"the page in {win} is read")["title"]
        answer_calls(p, seen)
        if title.startswith(prefix):
            return title[len(prefix):]
        if time.monotonic() > deadline:
            for screen in p.screens.values():
                screen.save("screen-failed.png")
            sys.exit(f"FAIL: the page in {win} never titled itself {prefix!r}: {title!r}")
        time.sleep(0.3)


def net_log_of_pages(text):
    """What a Chrome network log shows of a session: the lookups and connections made, which leave the box (a DNS
    query, a TCP connection, a QUIC session); the URLs that reached Chrome's network stack and the hosts it was asked
    to resolve, which do not; and the addresses a UDP socket was connected to, which sends nothing, as the
    resolver's check of whether IPv6 is reachable does."""
    log = net_log(text)
    names = {number: name for name, number in log["constants"]["logEventTypes"].items()}
    left, urls, asked, udp = set(), set(), set(), set()
    for event in log["events"]:
        kind, params = names.get(event.get("type")), event.get("params") or {}
        if kind in ("HOST_RESOLVER_MANAGER_JOB", "HOST_RESOLVER_DNS_TASK", "HOST_RESOLVER_SYSTEM_TASK", "DNS_TRANSACTION",
                    "DNS_TRANSACTION_QUERY", "TCP_CONNECT", "TCP_CONNECT_ATTEMPT", "QUIC_SESSION"):
            left.add((kind, json.dumps(params, sort_keys=True)[:200]))
        elif kind == "URL_REQUEST_START_JOB" and "url" in params:
            urls.add(params["url"])
        elif kind == "HOST_RESOLVER_MANAGER_REQUEST" and "host" in params:
            asked.add(params["host"])
        elif kind == "UDP_CONNECT" and "address" in params:
            udp.add(params["address"])
    return sorted(left), sorted(urls), sorted(asked), sorted(udp)


# ————— a person at the browser's screen (C12) —————

SCREEN = FRAMES["screen"]
# RFB's encodings and pseudo-encodings this client asks for: ZRLE, updates that come unasked, the fences the server
# paces them by, and the clipboard that carries any text.
ZRLE, RESIZED, UNASKED, FENCES, CLIPBOARD = 16, -223, -313, -312, 0xC0A1E5CE - (1 << 32)
CUT_TEXT, CUT_CAPS, CUT_ASK, CUT_TELL, CUT_GIVE = 1, 1 << 24, 1 << 25, 1 << 27, 1 << 28
CTRL, ALT, SHIFT, F12, ENTER, ESCAPE, DOWN, RIGHT = 0xFFE3, 0xFFE9, 0xFFE1, 0xFFC9, 0xFF0D, 0xFF1B, 0xFF54, 0xFF53
PAGE_UP, PAGE_DOWN = 0xFF55, 0xFF56


class Screen:
    """A person's screen of the browser, brought to window `win`: a VNC client whose connection request `id` opens for a
    view of size `view` and whose bytes the session's `screen` messages carry. `pixels` holds what the server has drawn
    since the screen took its size, `width` by `height`, three bytes a pixel. `meanwhile` is done once it is asked for,
    before it is waited for."""

    def __init__(self, host, id, win, view=(1280, 900), meanwhile=lambda: None):
        self.host, self.id = host, id
        self.arrived, self.taken, self.said, self.sent, self.acked = bytearray(), 0, bytearray(), 0, 0
        self.ended, self.holding, self.clip, self.pictures = False, False, "", 0
        self.unzip = zlib.decompressobj()
        host.screens[id] = self
        host.send({"t": "req", "id": id, "win": win, "op": "screen", "args": {"width": view[0], "height": view[1]}})
        meanwhile()
        ok(host.response(id)[0], f"the screen opens on {win}")
        expect(self.take(12) == b"RFB 003.008\n", "the screen's server speaks RFB 3.8")
        self.send(b"RFB 003.008\n")
        self.take(self.take(1)[0])
        self.send(b"\1")
        expect(self.take(4) == b"\0\0\0\0", "the screen's server takes the connection the session carries")
        self.send(b"\1")
        self.width, self.height = struct.unpack(">HH", self.take(4))
        self.take(16)
        self.take(struct.unpack(">I", self.take(4))[0])
        self.pixels = bytearray(self.width * self.height * 3)
        self.send(struct.pack(">BxxxBBBBHHHBBBxxx", 0, 32, 24, 0, 1, 255, 255, 255, 0, 8, 16)
                  + struct.pack(">BxH5i", 2, 5, ZRLE, RESIZED, UNASKED, FENCES, CLIPBOARD)
                  + struct.pack(">BBHHHH", 3, 0, 0, 0, self.width, self.height))
        self.until(lambda: self.pictures, "the screen's first picture")

    def message(self, m):
        """Takes one of the session's messages for this connection."""
        if m["t"] == "screenend":
            self.ended = True
        elif m["t"] == "screenack":
            self.acked = m["seq"] + 1
        else:
            data = base64.b64decode(m["bytes"], validate=True)
            if m["seq"] != self.taken or not 0 < len(data) <= SCREEN["part_bytes"]:
                sys.exit(f"FAIL: the screen sent piece {m['seq']} of {len(data)} bytes after {self.taken - 1}")
            self.taken += 1
            self.arrived += data

    def acknowledge(self):
        self.host.send({"t": "screenack", "id": self.id, "seq": self.taken - 1})

    def take(self, n):
        deadline = time.monotonic() + 20
        while len(self.arrived) < n:
            if self.ended or time.monotonic() > deadline:
                sys.exit(f"FAIL: the screen's connection {self.id} gave {len(self.arrived)} of {n} bytes "
                         f"(ended: {self.ended})")
            self.host.read(200)
        data = bytes(self.arrived[:n])
        del self.arrived[:n]
        return data

    def send(self, data):
        """Says `data` to the server, with whatever else is said before the session is next read or written: a person's
        moves, presses and the server's fences share a message."""
        self.said += data

    def say(self):
        while self.said and self.sent - self.acked < SCREEN["in_flight"]:
            piece = bytes(self.said[:SCREEN["part_bytes"]])
            del self.said[:len(piece)]
            self.sent += 1
            self.host.write(encode(wire({"t": "screen", "id": self.id, "seq": self.sent - 1,
                                         "bytes": base64.b64encode(piece).decode()})))

    def pump(self, wait_ms=200):
        """Takes one of the server's messages, waiting for it; whether one came."""
        if not self.arrived:
            self.host.read(wait_ms)
            if not self.arrived:
                return False
        kind = self.take(1)[0]
        if kind == 0:
            for _ in range(struct.unpack(">xH", self.take(3))[0]):
                x, y, w, h, encoding = struct.unpack(">HHHHi", self.take(12))
                if encoding == RESIZED:
                    self.width, self.height, self.pixels = w, h, bytearray(w * h * 3)
                    self.send(struct.pack(">BBHHHH", 150, 1, 0, 0, w, h) + struct.pack(">BBHHHH", 3, 0, 0, 0, w, h))
                    continue
                if encoding != ZRLE:
                    sys.exit(f"FAIL: the screen draws in encoding {encoding}, not the one asked for")
                self.draw(x, y, w, h, self.unzip.decompress(self.take(struct.unpack(">I", self.take(4))[0])))
            self.pictures += 1
        elif kind == 3:
            length, = struct.unpack(">xxxi", self.take(7))
            data = self.take(abs(length))
            flags = struct.unpack(">I", data[:4])[0] if length < 0 else 0
            if flags & CUT_CAPS:
                self.cut(CUT_CAPS | CUT_ASK | CUT_TELL | CUT_GIVE | CUT_TEXT, struct.pack(">I", 0))
            elif flags & CUT_ASK:
                text = self.clip.encode() + b"\0"
                self.cut(CUT_GIVE | CUT_TEXT, zlib.compress(struct.pack(">I", len(text)) + text))
        elif kind == 150:
            self.send(struct.pack(">BBHHHH", 150, 1, 0, 0, self.width, self.height))
        elif kind == 248:
            flags, length = struct.unpack(">xxxIB", self.take(8))
            payload = self.take(length)
            if flags & 1 << 31:
                self.send(struct.pack(">BxxxIB", 248, flags & 7, length) + payload)
        elif kind != 2:
            sys.exit(f"FAIL: the screen's server sent a message of kind {kind}")
        return True

    def draw(self, x, y, w, h, data):
        """Draws one rectangle of ZRLE: tiles of at most 64 by 64, each raw, of one colour, or by a palette or runs."""
        at = 0
        for top in range(y, y + h, 64):
            for left in range(x, x + w, 64):
                tw, th = min(64, x + w - left), min(64, y + h - top)
                kind, at = data[at], at + 1
                colours = kind & 127 if kind != 129 else 0
                palette = [data[at + 3 * n:at + 3 * n + 3] for n in range(colours)]
                at += 3 * colours
                if kind == 0:
                    rows, at = data[at:at + tw * th * 3], at + tw * th * 3
                elif kind == 1:
                    rows = palette[0] * (tw * th)
                elif kind < 128:
                    bits = 1 if kind == 2 else 2 if kind <= 4 else 4
                    line, shifts, seen, rows = (tw * bits + 7) // 8, range(8 - bits, -1, -bits), {}, bytearray()
                    for _ in range(th):
                        row = bytearray()
                        for byte in data[at:at + line]:
                            if byte not in seen:
                                seen[byte] = b"".join(palette[min(byte >> s & (1 << bits) - 1, kind - 1)] for s in shifts)
                            row += seen[byte]
                        rows += row[:tw * 3]
                        at += line
                else:
                    rows = bytearray()
                    while len(rows) < tw * th * 3:
                        if kind == 128:
                            colour, at, runs = data[at:at + 3], at + 3, True
                        else:
                            colour, runs, at = palette[data[at] & 127], data[at] > 127, at + 1
                        run = 1
                        while runs:
                            run, runs, at = run + data[at], data[at] == 255, at + 1
                        rows += colour * run
                for n in range(th):
                    to = ((top + n) * self.width + left) * 3
                    self.pixels[to:to + tw * 3] = rows[n * tw * 3:(n + 1) * tw * 3]

    def until(self, held, what, timeout_s=15):
        """Takes what the server draws until `held` says so, and answers what it said."""
        deadline = time.monotonic() + timeout_s
        while not (said := held()):
            if time.monotonic() > deadline or self.ended:
                self.save("screen-failed.png")
                sys.exit(f"FAIL: {what} never came on the screen (ended: {self.ended}); it is in screen-failed.png")
            self.pump()
        return said

    def rest(self, seconds):
        """Takes what the server draws for `seconds`."""
        until = time.monotonic() + seconds
        while (left := until - time.monotonic()) > 0:
            self.pump(max(1, int(left * 1000)))

    def spot(self, colour):
        """Where `colour` is on the screen, as (left, top, right, bottom, its pixels), or None."""
        colour, line = bytes.fromhex(colour), self.width * 3
        left, right, rows, count = self.width, -1, [], 0
        for y in range(self.height):
            row = self.pixels[y * line:(y + 1) * line]
            at = row.find(colour)
            while at % 3 and at >= 0:
                at = row.find(colour, at + 1)
            if at < 0:
                continue
            rows.append(y)
            last = row.rfind(colour)
            left, right, count = min(left, at // 3), max(right, last // 3), count + row.count(colour)
        return (left, rows[0], right, rows[-1], count) if rows else None

    def covers(self, colour):
        """How many pixels `colour` covers."""
        found = self.spot(colour)
        return found[4] if found else 0

    def shows(self, colour, least):
        """`spot`, once `colour` covers at least `least` pixels."""
        return self.spot(colour) if self.covers(colour) >= least else None

    def save(self, path):
        """Writes the screen as a PNG."""
        def chunk(kind, data):
            return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
        line = self.width * 3
        rows = b"".join(b"\0" + self.pixels[y * line:(y + 1) * line] for y in range(self.height))
        with open(path, "wb") as png:
            png.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", self.width, self.height, 8, 2, 0, 0, 0))
                      + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))

    def cut(self, flags, body=b""):
        self.send(struct.pack(">BxxxiI", 6, -4 - len(body), flags) + body)

    def click(self, x, y, *held):
        """Presses the mouse at (x, y), with the keys `held`."""
        self.send(b"".join([struct.pack(">BBxxI", 4, 1, k) for k in held] + [struct.pack(">BBHH", 5, down, x, y) for down in (0, 1, 0)]
                           + [struct.pack(">BBxxI", 4, 0, k) for k in reversed(held)]))

    def press(self, *keys):
        """Presses keys together: a character of ASCII, or an X key symbol."""
        held = [k if isinstance(k, int) else ord(k) for k in keys]
        self.send(b"".join([struct.pack(">BBxxI", 4, 1, k) for k in held]
                           + [struct.pack(">BBxxI", 4, 0, k) for k in reversed(held)]))

    def type(self, text):
        """Types `text` by its keys, which the screen's keyboard has for ASCII alone: for any other character the
        server gives a key a new meaning as it comes, which Chrome learns too late and now and then types another. What
        an input method or an accented key gives is pasted."""
        for c in text:
            self.press(c)

    def paste(self, text):
        """Puts `text` on the person's clipboard and pastes it; the server asks for it as the page takes it."""
        self.clip = text
        self.cut(CUT_TELL | CUT_TEXT)
        self.press(CTRL, "v")

    def resize(self, view, screen):
        """Says that the person's view is `view` large now, and takes the screen's size for it, `screen`."""
        self.host.send({"t": "screensize", "id": self.id, "width": view[0], "height": view[1]})
        self.until(lambda: (self.width, self.height) == screen, f"a screen of {screen} for a view of {view}")

    def close(self):
        self.host.send({"t": "screenend", "id": self.id})
        self.host.screens.pop(self.id)


# The colours of what the pages below draw, each on nothing else on the screen, and the pages: a page whose list,
# date, window and boxes a person uses, with a field; and one that Aqua uses under it, whose buttons open a window
# and a box.
GROUND, LISTED, OPENED, UNDER = "0b6e4f", "c71585", "ff7f0e", "5b3fd1"
WIDGETS_PAGE = f"""<title>widgets</title><style>body{{margin:0;background:#{GROUND};height:100vh}}
body>*{{position:absolute;top:40px;width:200px;height:30px;box-sizing:border-box}}</style>
<select aria-label=List style="left:60px" onchange="document.title='chose '+value"><option>one
<option value=two style="background:#{LISTED};color:#{LISTED}">two</select>
<input type=date aria-label=Day value=2026-01-15 style="left:300px" onchange="document.title='dated '+value">
<button style="left:540px" onclick="window.open('','','width=320,height=240').document.write('<title>opened</title>'+
'<body style=background:#{OPENED}>')">Window</button>
<button style="left:780px" onclick="document.title='said '+confirm('Stand clear?')">Box</button>
<input id=f aria-label=Field autofocus style="left:60px;top:400px;width:900px" oninput="document.title='holds '+value">"""
UNDER_PAGE = f"""<title>under</title><body style="margin:0;background:#{UNDER}"><h1 id=h>0</h1>
<button onclick="h.textContent=+h.textContent+1">Count</button>
<button onclick="window.open('','','width=320,height=240').document.write('<title>mine</title>')">Open</button>
<button onclick="h.textContent=confirm('Shall I?')">Confirm</button><input aria-label=Note autofocus>"""
# A page whose button opens a window with a field, as a site's sign-in does, and which has a field itself: the page's
# title says what each holds. Its box asks first; its last two buttons read the clipboard, as a page does by script.
SIGN_IN_PAGE = f"""<title>sign-in</title><style>body{{margin:0;background:#{GROUND};height:100vh}}
body>*{{position:absolute;top:40px;width:200px;height:30px;box-sizing:border-box}}</style>
<script>const held={{page:'',popup:''}}; function holds(where, text) {{ held[where]=text; document.title='holds '+JSON.stringify(held) }}
function signIn() {{ window.open('','','width=320,height=240').document.write('<title>opened</title>'+
'<body style=background:#{OPENED}><input autofocus oninput="opener.holds(\\'popup\\',value)">') }}
function pasted() {{ f.focus(); f.select(); document.title='pasted '+document.execCommand('paste')+' '+f.value }}
async function readClip() {{ document.title='clip '+await Promise.race([navigator.clipboard.readText().then(t=>'read '+t,e=>e.name),
new Promise(r=>setTimeout(()=>r('unanswered'),2000))]) }}</script>
<button style="left:60px" onclick="signIn()">Sign in</button>
<button style="left:300px" onclick="document.title='said '+confirm('Stand clear?')">Ask</button>
<button style="left:540px" onclick="pasted()">Paste</button><button style="left:780px" onclick="readClip()">Read clipboard</button>
<input id=f aria-label=Field autofocus style="left:60px;top:400px;width:900px" oninput="holds('page',value)">"""
# A page whose button opens a window larger than a small screen, as some sites' sign-ins do, and a field.
LARGE_PAGE = f"""<title>large</title><style>body{{margin:0;background:#{GROUND};height:100vh}}
body>*{{position:absolute;left:20px;top:40px;width:200px;height:30px;box-sizing:border-box}}</style>
<button onclick="window.open('','','width=900,height=800').document.write('<title>opened</title><body style=background:#{OPENED}>')">Sign in</button>
<input aria-label=Field autofocus style="top:120px" oninput="document.title='holds '+value">"""
# A page whose two buttons open windows of nearly one size, so that they stand a pixel apart.
PAIR_PAGE = f"""<title>pair</title><style>body{{margin:0;background:#{GROUND};height:100vh}}
body>*{{position:absolute;left:20px;width:200px;height:30px}}</style><script>function opens(width, colour) {{
window.open('','_blank','width='+width+',height=240').document.write('<title>opened</title><body style=background:#'+colour+'>') }}</script>
<button style="top:40px" onclick="opens(320,'{OPENED}')">First</button><button style="top:120px" onclick="opens(318,'{LISTED}')">Second</button>"""
# What asks for a link in a tab as a press with Ctrl held does, and in a window as one with Shift does: Chrome names no
# opener of either. Every ask is at an address of its own, which begins with `who`, and `late` ms after its press.
def asking(who, late=0):
    return f"""<a id=a rel=noopener target=_blank>Link</a><script>let n = 0; const ask = how => setTimeout(() => {{
a.href = 'https://example.com/?{who}-' + how + n++;
a.dispatchEvent(new MouseEvent('click', {{[how + 'Key']: true, bubbles: true, cancelable: true, view: window}}))}}, {late});
const keys = {{ArrowDown: 'ctrl', ArrowUp: 'shift'}}; onkeydown = e => keys[e.key] && ask(keys[e.key])</script>"""


# A frame of another site that asks so, on a key and on a press anywhere in it.
def asking_frame(who, late=0):
    inner = asking(who, late) + "<script>onmousedown = () => ask('shift')</script>"
    return ('<iframe id=f style="position:fixed;left:300px;top:0;width:300px;height:300px" '
            f'sandbox="allow-scripts allow-popups allow-popups-to-escape-sandbox" srcdoc="{html_attribute(inner)}"></iframe>')


# A page that asks so on a key, has a frame that does, and opens windows and a tab with a way back to it. The tab holds
# such a frame too, which asks well after its press.
ASKING_PAGE = f"""<title>asking</title><body style="background:#{UNDER}">{asking('page')}{asking_frame('frame')}
<button onclick="blur(); focus()">Page</button><button onclick="f.focus()">Frame</button>
<button onclick="open('https://example.com/?back', '', 'popup,width=600,height=500')">Back</button>
<script>const TAB = {json.dumps(f'<body style="background:#{OPENED}">' + asking_frame('tab', 2500)).replace('</', '<' + chr(92) + '/')}</script>
<button onclick="const w = window.open('about:blank'); w.document.write(TAB); w.document.close()">Tab</button>"""
# A page that is a link.
LINK_PAGE = f"""<title>link</title><body style="background:#{GROUND}"><a rel=noopener href="https://example.com/?link"
style="position:fixed;inset:0"></a>"""
# A page that says how many pictures Chrome made of it in the last second.
MOVING_PAGE = """<title>loading</title><script>let n=0;(function f(){n++;requestAnimationFrame(f)})();
setInterval(()=>{document.title='drew '+n;n=0},1000)</script>"""
# A page that is one link, which saves a file.
DOWNLOAD_PAGE = f"""<title>loading</title><body style="background:#{GROUND}"><a id=a download=cyfr-saved.txt
style="position:fixed;inset:0" onclick="document.title='saving'"></a>
<script>a.href=URL.createObjectURL(new Blob(['kept']))</script>"""
# A page that shows a box of each kind on a press, saying what it was answered, and one that asks before it is left.
BOXES_PAGE = """<title>boxes</title><h1 id=h>none</h1>
<button onclick="alert('The mill is closed.');h.textContent='alert done'">Alert</button>
<button onclick="h.textContent='confirm '+confirm('Sell the grain?')">Confirm</button>
<button onclick="h.textContent='prompt '+prompt('Which town?','North')">Prompt</button>
<button onclick="onbeforeunload=e=>e.preventDefault();h.textContent='guarded'">Guard</button>"""


def ground_of(s):
    """Where the page of the ground's colour begins on the screen, once it shows."""
    s.until(lambda: s.shows(GROUND, 400_000), "the person's page")
    left, top, *_ = s.spot(GROUND)
    return left, top


def pressed(p, id, win):
    """A person's screen brought to `win`, its page of the ground's colour pressed in the middle once it shows."""
    s = Screen(p, id, win)
    ground_of(s)
    s.click(640, 500)
    return s


def buttons(p, ids, win, *names):
    text = ok(p.ask(next(ids), win, "read"), f"the page in {win} is read")["text"]
    return [ref_of(text, "button", name) for name in names]


def person(stack, c):
    """A person at the browser's screen while Aqua goes on beside them, over one session."""
    p = Host(stack, c, BROWSER_HOME)
    expect("error" not in p.hello(), "a session a person will watch says hello")
    ids = iter(range(400, 900))
    uid = home_uid(stack, BROWSER_HOME)

    # ————— the whole browser is on the screen —————
    ok(p.put_html(next(ids), "thr_person", WIDGETS_PAGE, "widgets"), "a page a person will use is put")
    ok(p.put_html(next(ids), "thr_aqua", UNDER_PAGE, "under"), "a page Aqua will use is put")
    s = Screen(p, next(ids), "thr_person")
    expect((s.width, s.height) == (1280, 900), "the screen is 1280 by 900", [s.width, s.height])
    x, y = ground_of(s)
    expect(s.spot(UNDER) is None and x == 0 and 60 < y < 160,
           "the window asked for is on top, whole, under Chrome's tabs and address bar", [x, y, s.spot(UNDER)])

    s.click(x + 160, y + 55)
    row = s.until(lambda: s.shows(LISTED, 1000), "the dropdown's list")
    s.click((row[0] + row[2]) // 2, (row[1] + row[3]) // 2)
    chose = titled(p, "thr_person", "chose ", ids, [])
    expect(chose == "two", "a person opens a dropdown's list on the screen and chooses from it", chose)

    before = s.until(lambda: s.shows(GROUND, 400_000), "the page, its list gone")[4]
    s.click(x + 485, y + 55)
    s.until(lambda: s.covers(GROUND) < before - 40_000, "the date's calendar over the page")
    s.press(RIGHT)
    s.press(ENTER)
    dated = titled(p, "thr_person", "dated ", ids, [])
    expect(dated == "2026-01-16", "a person opens a date's calendar on the screen and picks the next day", dated)

    s.until(lambda: s.covers(GROUND) > before - 2_000, "the page, its calendar gone")
    s.click(x + 640, y + 55)
    left, top, right, bottom, _ = s.until(lambda: s.shows(GROUND, 300_000) and s.shows(OPENED, 60_000),
                                          "the window the page opened, over the page")
    expect(right - left > 280 and bottom - top > 150,
           "a window the page opens on the person's press is on the screen", [left, top, right, bottom])
    s.press(CTRL, "w")
    s.until(lambda: s.spot(OPENED) is None, "the opened window's end")

    before = s.until(lambda: s.shows(GROUND, before - 2_000), "the page alone")[4]
    s.click(x + 880, y + 55)
    s.until(lambda: s.covers(GROUND) < before - 19_000, "the page's box")
    s.press(ENTER)
    s.until(lambda: s.covers(GROUND) > before - 2_000, "the page, its box gone")
    said = titled(p, "thr_person", "said ", ids, [])
    expect(said == "true", "a person answers a page's box on the screen", said)

    # ————— every letter lands —————
    def field():
        s.click(x + 400, y + 415)
        s.press(CTRL, "a")

    field()
    s.type("The Mill (No. 3) sells @ 12% & more: ~$5!")
    eventually(lambda: titled(p, "thr_person", "holds ", ids, []) == "The Mill (No. 3) sells @ 12% & more: ~$5!",
               "what a person types to be in the page's field")
    field()
    words = ["Grüße,", "汉字", "かな", "한글", " — ünï ✓", "谷の新聞" * 100]
    for n, word in enumerate(words):
        s.paste(word)
        whole = "".join(words[:n + 1])
        eventually(lambda: (s.rest(0.1), titled(p, "thr_person", "holds ", ids, []) == whole)[1],
                   f"text in another language, {len(word)} characters pasted as an input method gives it, to be in the field")
    print("proof: typed and pasted text, Chinese, Japanese and Korean among it, is in the page's field", flush=True)

    # The person types on, twenty letters a second, so the letters fall before, in and after each of Aqua's steps.
    field()
    typed, last = [], [0.0]

    def letter():
        if time.monotonic() - last[0] < 0.05:
            return
        last[0] = time.monotonic()
        typed.append("abcdefghijklmnopqrstuvwxyz"[len(typed) % 26])
        s.press(typed[-1])

    p.meanwhile = letter
    ok(p.put_html(next(ids), "thr_aqua2", UNDER_PAGE, "under"), "Aqua opens a window beside the typing person")
    count, opens, asks = buttons(p, ids, "thr_aqua2", "Count", "Open", "Confirm")
    for ref in (count, opens, count):
        ok(p.ask(next(ids), "thr_aqua2", "click", {"ref": ref}), "Aqua clicks in it")
    text = ok(p.ask(next(ids), "thr_aqua2", "read"), "Aqua reads it")["text"]
    expect('heading "2"' in text, "Aqua's clicks landed in its own window", text)
    ok(p.ask(next(ids), "thr_aqua2", "type", {"ref": ref_of(text, "textbox", "Note"), "text": "Aqua's own"}),
       "Aqua types in it")
    ok(p.ask(next(ids), "thr_aqua2", "screenshot"), "Aqua takes its picture")
    refused(p.ask(next(ids), "thr_aqua2", "click", {"ref": asks}), "dialog", "Aqua's click meets the box it opened")
    ok(p.ask(next(ids), "thr_aqua2", "key", {"key": "Escape"}), "Aqua dismisses it")
    text = ok(p.ask(next(ids), "thr_aqua2", "read"), "Aqua reads it again")["text"]
    ok(p.ask(next(ids), "thr_aqua2", "close"), "Aqua closes it")
    p.meanwhile = None
    expect('heading "false"' in text and '"Note" = "Aqua\'s own"' in text, "Aqua's text and answer are its own", text)
    s.rest(1)
    held = titled(p, "thr_person", "holds ", ids, [])
    expect(len(typed) > 20 and held == "".join(typed),
           "every letter a person types while Aqua opens, clicks, types, reads, photographs, answers a box and closes "
           "another window is in the person's own", [held, "".join(typed)])
    expect(s.covers(GROUND) > 400_000 and not s.covers(UNDER), "and their page stays on top")
    print(f"proof: {len(typed)} letters typed beside Aqua's work, all of them the person's", flush=True)

    # ————— a covered window is as quick —————
    def took(win):
        """The middle of five times a click, and a screenshot, take in `win`."""
        ref, = buttons(p, ids, win, "Count")
        times = {"click": [], "screenshot": []}
        for op, args in (("click", {"ref": ref}), ("screenshot", {})) * 5:
            started = time.monotonic()
            ok(p.ask(next(ids), win, op, args), f"a {op} in {win}")
            times[op].append(time.monotonic() - started)
        return {op: sorted(each)[2] for op, each in times.items()}

    covered = took("thr_aqua")
    s.close()
    s = Screen(p, next(ids), "thr_aqua")
    s.until(lambda: s.shows(UNDER, 400_000), "Aqua's window, brought to the front")
    uncovered = took("thr_aqua")
    print(f"measure: covered, a click took {covered['click']:.3f} s and a screenshot {covered['screenshot']:.3f} s; "
          f"uncovered, {uncovered['click']:.3f} s and {uncovered['screenshot']:.3f} s", flush=True)
    expect(all(covered[op] < uncovered[op] + 0.5 for op in covered),
           "a click and a screenshot in a covered window take no longer than in an uncovered one", [covered, uncovered])

    # ————— one viewer at a time, and its bytes —————
    newer = Screen(p, next(ids), "thr_person")
    eventually(lambda: (p.read(200), s.ended)[1], "the older viewer to be told it ended")
    ground_of(newer)
    s.host.screens.pop(s.id)
    s = newer
    ok(p.put_html(next(ids), "thr_person", ANIMATED_PAGE, "animated"), "a page that changes every frame is put")
    s.rest(1)
    started, first, calls, pieces = time.monotonic(), s.pictures, p.calls, s.taken
    s.rest(5)
    lasted = time.monotonic() - started
    print(f"measure: a page that changes every frame: {(s.pictures - first) / lasted:.1f} pictures a second, in "
          f"{(s.taken - pieces) / lasted:.0f} messages and {(p.calls - calls) / lasted:.0f} calls of the service a second",
          flush=True)
    expect(s.pictures - first > 5, "the screen follows a page that changes every frame", s.pictures - first)

    # With the host silent, on the screen and on a response beside it, the driver prints less than the session's tail.
    ok(p.put_html(next(ids), "thr_long", megabyte_page(), "long"), "a page of about a megabyte is put beside it")
    ok(p.put_html(next(ids), "thr_person", NOISE_PAGE, "noise"), "a page of noise is put under the screen")
    drawn = s.pictures
    s.until(lambda: s.pictures > drawn + 5, "the noise")
    asked, s.holding = next(ids), True
    s.acknowledge()
    before, taken = p.printed, s.taken
    p.send({"t": "req", "id": asked, "win": "thr_long", "op": "read", "args": {}})
    until = time.monotonic() + 4
    while time.monotonic() < until:
        p.read(200)
        # The server's fences are answered: it stops at one that is not, before its bound.
        while s.arrived[:1] == b"\xf8" and len(s.arrived) >= 9 + s.arrived[8]:
            s.pump()
    expect(p.printed - before < TAIL_BYTES and s.taken - taken == SCREEN["in_flight"]
           and [m["seq"] for m in p.inbox if m["t"] == "res" and m["id"] == asked] == [0],
           "with the host acknowledging nothing, the screen stops at its bound, a response after its first chunk, and "
           "both are within the session's tail", [p.printed - before, s.taken - taken])
    print(f"measure: unacknowledged, a screen and a response printed {p.printed - before} bytes of the tail's "
          f"{TAIL_BYTES}", flush=True)
    s.holding = False
    s.acknowledge()
    drawn = s.pictures
    p.inbox = [m for m in p.inbox if m["t"] != "res"]
    p.send({"t": "again", "id": asked, "seq": 0})
    text = ok(p.response(asked)[0], "the response beside the screen")["text"]
    expect("Paragraph 11999:" in text, "asked again, the response beside the screen arrives whole")
    s.until(lambda: s.pictures > drawn + 3, "the next pictures, once acknowledged")
    ok(p.ask(next(ids), "thr_long", "close"), "the long page is closed")

    # ————— how soon a press shows —————
    ok(p.put_html(next(ids), "thr_person", PRESS_PAGE, "press"), "a page that changes on a press is put")
    delays, colour = [], "0080ff"
    s.until(lambda: s.shows("ff8000", 400_000), "the page before a press")
    for _ in range(10):
        s.rest(0.3)
        pressed = time.monotonic()
        s.click(640, 500)
        at = (500 * s.width + 400) * 3  # beside the pointer, which the server draws
        s.until(lambda: s.pixels[at:at + 3] == bytes.fromhex(colour), "the press on the screen")
        delays.append((time.monotonic() - pressed) * 1000)
        colour = "ff8000" if colour == "0080ff" else "0080ff"
    delays.sort()
    print(f"measure: a press showed on the screen in {delays[5]:.0f} ms (the middle of 10), {delays[-1]:.0f} ms at most, "
          "both carried over the session", flush=True)

    # ————— what a person's address bar reaches —————
    def goes(address, titles, what):
        s.press(CTRL, "l")
        s.rest(0.3)  # the address bar has the keyboard a moment after its key
        s.type(address)
        s.press(ENTER)
        page = {}
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            s.rest(0.3)
            page = p.ask(next(ids), "thr_person", "read").get("ok", {})
            if titles(page):
                return
        sys.exit(f"FAIL: {what}: {page}")

    for address in ("file:///etc/passwd", "chrome://settings", "view-source:https://example.com/",
                    "devtools://devtools/bundled/inspector.html"):
        goes(address, lambda page: "blocked" in page.get("text", "").lower() and "root:" not in page["text"],
             f"an address bar is refused {address}")
    if os.environ.get("CYFR_TEST_OFFLINE") == "1":
        print("skip: an address bar's public page needs the public network (CYFR_TEST_OFFLINE=1)", flush=True)
    else:
        goes("https://example.com/", lambda page: page.get("title") == "Example Domain",
             "a person opens a public page from the address bar")
    ok(p.put_html(next(ids), "thr_person", DOWNLOAD_PAGE, "download"), "a page that saves a file is put")
    ground_of(s)
    s.click(640, 500)
    expect(titled(p, "thr_person", "saving", ids, []) == "", "a person presses its link")
    s.rest(2)
    saved = as_home(stack, BROWSER_HOME, f"find {home_of(OWNER, BROWSER_HOME)} -name 'cyfr-saved*'", "what was saved").split()
    expect(saved == [], "a page a person uses saves no file", saved)
    s.close()

    # ————— boxes with nobody watching —————
    ok(p.put_html(next(ids), "thr_boxes", BOXES_PAGE, "boxes"), "a page with a box of each kind is put")
    alert, confirm, prompt, guard = buttons(p, ids, "thr_boxes", "Alert", "Confirm", "Prompt", "Guard")
    for ref, quoted, key, then in ((alert, "The mill is closed.", "Enter", "alert done"),
                                   (confirm, "Sell the grain?", "Escape", "confirm false"),
                                   (prompt, "Which town?", "Enter", "prompt North")):
        kind = then.split()[0]
        started = time.monotonic()
        met = p.ask(next(ids), "thr_boxes", "click", {"ref": ref})
        refused(met, "dialog", f"a click that opens the box {quoted!r} is answered by a refusal")
        for op in ("read", "screenshot"):
            refused(p.ask(next(ids), "thr_boxes", op), "dialog", f"a {op} under it is refused too")
        lasted = time.monotonic() - started
        said = met["error"]
        expect(lasted < 5 and said["box"] == {"kind": kind, "words": quoted} and quoted not in said["message"]
               and "key Enter accepts" in said["message"] and "key Escape dismisses" in said["message"],
               "each at once, saying how the box is answered and, apart from that, what it says", [lasted, met])
        ok(p.ask(next(ids), "thr_boxes", "key", {"key": key}), f"the key {key} answers it")
        text = ok(p.ask(next(ids), "thr_boxes", "read"), "the page is read again")["text"]
        expect(f'heading "{then}"' in text, f"and the page goes on with the answer {then!r}", text)
    ok(p.ask(next(ids), "thr_boxes", "click", {"ref": guard}), "the page will ask before it is left")
    met = p.put_html(next(ids), "thr_boxes", ONE_PAGE, "one")
    refused(met, "dialog", "a page put over one that asks to stay meets its box")
    ok(p.ask(next(ids), "thr_boxes", "key", {"key": "Escape"}), "the key Escape stays")
    text = ok(p.ask(next(ids), "thr_boxes", "read"), "the page is read")["text"]
    expect('heading "guarded"' in text, "the page stays", text)
    refused(p.put_html(next(ids), "thr_boxes", ONE_PAGE, "one"), "dialog", "put again, it asks again")
    ok(p.ask(next(ids), "thr_boxes", "key", {"key": "Enter"}), "the key Enter leaves")
    ok(p.put_html(next(ids), "thr_boxes", ONE_PAGE, "one"), "a page is put in its place")

    # Its end leaves nothing: Chrome, the screen's server and its window manager go with the driver.
    names = {os.path.basename(each["cmd"].split(" ", 1)[0]) for each in stack.under_uid(uid)}
    expect({"Xtigervnc", "fvwm"} <= names, "the screen's server and window manager run under the browser's uid", names)
    p.close()
    eventually(lambda: not stack.under_uid(uid), "the watched session's processes to end")


def whose_keyboard(stack, c):
    """Whose the keyboard is as windows open and viewers change, and that a person can always connect: a VNC client at
    the screen and Aqua's actions, over one session."""
    p = Host(stack, c, BROWSER_HOME)
    expect("error" not in p.hello(), "a session whose windows open and whose viewers change says hello")
    ids = iter(range(400, 1200))
    ok(p.put_html(next(ids), "thr_person", SIGN_IN_PAGE, "sign-in"), "a page that opens a sign-in window is put")

    def held():
        return json.loads(titled(p, "thr_person", "holds ", ids, []))

    # ————— the window asked for comes to the front, however late the window manager hears of Aqua's —————
    manager = next(q["pid"] for q in stack.under_uid(home_uid(stack, BROWSER_HOME)) if q["cmd"].startswith("/usr/bin/fvwm "))
    as_home(stack, BROWSER_HOME, f"kill -STOP {manager}", "the window manager is held")
    ok(p.put_html(next(ids), "thr_aqua", UNDER_PAGE, "under"), "a page Aqua uses is put while the window manager is held")
    time.sleep(0.5)  # Chrome asks for a new window several times, over some 200 ms
    id = next(ids)

    def goes_on():
        early = p.quiet(1.5, lambda m: m.get("id") == id)
        expect(early == [], "no view opens while another thread's window may be what the screen shows", early)
        as_home(stack, BROWSER_HOME, f"kill -CONT {manager}", "the window manager goes on")

    s = Screen(p, id, "thr_person", meanwhile=goes_on)
    expect(s.shows(GROUND, 900_000) and not s.covers(UNDER), "its first picture is the person's page", s.covers(UNDER))
    x, y = ground_of(s)
    s.rest(0.5)
    expect(s.shows(GROUND, 900_000), "the person's page is at the front and stays there, though Aqua's window was heard "
           "of just before", s.covers(UNDER))

    # ————— a window a person opens is theirs at once, whatever Aqua did just before —————
    ok(p.ask(next(ids), "thr_person", "key", {"key": "Escape"}), "Aqua presses a key in the window the person sees")
    s.click(x + 160, y + 55)
    s.until(lambda: s.shows(OPENED, 60_000), "the window the person's press opened, over the page")
    told = [m for m in p.inbox if m["t"] == "windows"][-1]
    expect(told == {"t": "windows", "names": ["thr_aqua", "thr_person"]},
           "the host is told which threads' windows stand, one a page opened under its thread's name", told)
    s.type("theirs")
    eventually(lambda: held() == {"page": "", "popup": "theirs"},
               "what a person types in a window they opened just after Aqua pressed in the page to be in that window alone")
    s.press(CTRL, "w")
    s.until(lambda: s.spot(OPENED) is None, "the opened window's end")

    # ————— two windows a pixel apart come back with their page —————
    ok(p.put_html(next(ids), "thr_person", PAIR_PAGE, "pair"), "a page that opens two windows is put")
    x, y = ground_of(s)
    for top, colour in ((55, OPENED), (135, LISTED)):
        s.click(x + 40, y + top)
        s.until(lambda: s.shows(colour, 60_000), "each window the person opens, over the page")
    s.close()
    s = Screen(p, next(ids), "thr_aqua")
    s.until(lambda: s.shows(UNDER, 900_000), "another thread's window, over the page and both of its own")
    s.close()
    s = Screen(p, next(ids), "thr_person")
    s.until(lambda: s.shows(GROUND, 600_000) and s.shows(LISTED, 60_000), "the page, and the window opened last over it")
    for colour in (LISTED, OPENED):
        left, top, *_ = s.until(lambda: s.shows(colour, 60_000), "each window, over the page in the order they opened")
        s.click(left + 100, top + 150)
        s.rest(0.3)
        s.press(CTRL, "w")
        s.until(lambda: s.spot(colour) is None, "that window's end")

    # ————— a view that changes size as it opens still gets its window, and the keyboard with it —————
    ok(p.put_html(next(ids), "thr_person", WIDGETS_PAGE, "widgets"), "a page with a field is put")
    for what, holds, goes_on in (
            ("the window manager lags", lambda: as_home(stack, BROWSER_HOME, f"kill -STOP {manager}", "it is held"),
             lambda: as_home(stack, BROWSER_HOME, f"kill -CONT {manager}", "it goes on")),
            ("Chrome's menu is open", lambda: s.press(ALT, "f"), lambda: None)):
        ok(p.put_html(next(ids), "thr_aqua", UNDER_PAGE, "under"), "the other thread's page is put afresh")
        ground_of(s)
        s.click(x + 400, y + 415)
        s.rest(0.3)
        full = s.covers(GROUND)
        holds()
        if what == "Chrome's menu is open":
            s.until(lambda: s.covers(GROUND) < full - 1_000, "Chrome's menu, over the person's page")
        s.close()
        id = next(ids)
        s = Screen(p, id, "thr_aqua", meanwhile=lambda: (
            p.send({"t": "screensize", "id": id, "width": 1040, "height": 780}), time.sleep(0.1), goes_on()))
        s.until(lambda: (s.width, s.height) == (1040, 780) and s.shows(UNDER, 600_000),
                f"the window asked for, at the view's new size, though {what} as it opened")
        s.rest(0.5)
        s.type("example")
        eventually(lambda: '"Note" = "example"' in ok(p.ask(next(ids), "thr_aqua", "read"), "that page is read")["text"],
                   "what the person types to be in the window they see")
        s.close()
        s = Screen(p, next(ids), "thr_person")
    x, y = ground_of(s)

    # ————— a window that Aqua's own press opens never takes the keyboard —————
    ok(p.put_html(next(ids), "thr_person", SIGN_IN_PAGE, "sign-in"), "the page is put afresh")
    ground_of(s)
    s.click(x + 400, y + 415)
    typed = []

    def letter():
        typed.append("abcdefghijklmnopqrstuvwxyz"[len(typed) % 26])
        s.press(typed[-1])

    sign_in, = buttons(p, ids, "thr_person", "Sign in")
    p.meanwhile = letter
    ok(p.ask(next(ids), "thr_person", "click", {"ref": sign_in}), "Aqua presses the button in the window the person types in")
    s.until(lambda: s.shows(OPENED, 60_000), "the window Aqua's press opened, over the page")
    p.meanwhile = None
    s.type("mine")
    s.rest(0.5)
    # Aqua's press gave the button the page's own focus, so the field holds the letters typed before it.
    got = held()
    expect(len(typed) > 3 and got["popup"] == "" and got["page"] and "".join(typed).startswith(got["page"]),
           "a window Aqua's press opens comes up over the page, and no letter the person types goes to it", [typed, got])
    left, top, *_ = s.spot(OPENED)
    s.click(left + 100, top + 150)
    s.rest(0.3)  # the window manager gives it the keyboard a moment after the press
    s.press(CTRL, "w")
    s.until(lambda: s.spot(OPENED) is None, "that window's end, which the person pressed and closed")
    s.close()

    # ————— what is typed for one window never reaches the next —————
    for turn in range(4):
        ok(p.put_html(next(ids), "thr_aqua", UNDER_PAGE, "under"), "the window that comes next is put afresh")
        old = Screen(p, next(ids), "thr_person")
        ground_of(old)
        old.click(x + 400, y + 415)
        p.meanwhile = lambda: old.ended or old.type("secret")
        old.rest(0.3)
        new = Screen(p, next(ids), "thr_aqua")
        p.meanwhile = None
        new.until(lambda: new.shows(UNDER, 400_000), "the newer viewer's window")
        new.rest(0.5)
        text = ok(p.ask(next(ids), "thr_aqua", "read"), "the newer viewer's page is read")["text"]
        expect(old.ended and '"Note" =' not in text, "what the older viewer typed as the newer one opened is in none of the "
               "newer one's window", [turn, old.ended, text])
        p.screens.pop(old.id)
        new.close()

    # ————— a menu or a list left open keeps nobody out, and is in nobody else's view —————
    ok(p.put_html(next(ids), "thr_person", WIDGETS_PAGE, "widgets"), "a page with a list is put")
    for what, opens in (("nothing", lambda s: None), ("Chrome's menu", lambda s: s.press(ALT, "f")),
                        ("a list", lambda s: s.click(x + 160, y + 55)), ("a date's calendar", lambda s: s.click(x + 485, y + 55))):
        for win in ("thr_aqua", "thr_person"):
            s = Screen(p, next(ids), "thr_person")
            full = s.until(lambda: s.shows(GROUND, 900_000), "the person's page, whole")[4]
            opens(s)
            s.until(lambda: what == "nothing" or s.covers(GROUND) < full - 1_000, f"{what}, open")
            s.close()
            started = time.monotonic()
            s = Screen(p, next(ids), win)
            lasted = time.monotonic() - started
            seen, other = (s.covers(UNDER), s.covers(GROUND)) if win == "thr_aqua" else (s.covers(GROUND), s.covers(UNDER))
            expect(lasted < 2 and seen > 300_000 and other == 0, f"with {what} left open, the screen opens on {win} and its first "
                   "picture is that thread's alone", [lasted, seen, other])
            print(f"measure: with {what} left open, a screen opened on {win} in {lasted:.2f} s", flush=True)
            if win == "thr_aqua":
                s.until(lambda: s.covers(UNDER) > 900_000, f"that window whole, {what} gone", 5)
                s.type("a")
                eventually(lambda: '"Note" = "a' in ok(p.ask(next(ids), "thr_aqua", "read"), "that page is read")["text"],
                           "what the person types to be in the window they see")
            else:
                s.press(ESCAPE)
                s.until(lambda: s.covers(GROUND) > full - 2_000, f"the page, once the person closed {what} themselves", 5)
            s.close()

    # ————— what a person copied is theirs —————
    ok(p.put_html(next(ids), "thr_person", SIGN_IN_PAGE, "sign-in"), "the page is put afresh")
    s = Screen(p, next(ids), "thr_person")
    ground_of(s)
    s.click(x + 400, y + 415)
    s.paste("correct horse")
    eventually(lambda: (s.rest(0.1), held()["page"] == "correct horse")[1], "what a person pastes to be in the field")
    paste, read = buttons(p, ids, "thr_person", "Paste", "Read clipboard")
    refused(p.ask(next(ids), "thr_person", "key", {"key": "Ctrl+V"}), "bad_key", "Aqua's keys paste nothing")
    ok(p.ask(next(ids), "thr_aqua", "click", {"ref": buttons(p, ids, "thr_aqua", "Count")[0]}), "Aqua goes on beside")
    ok(p.ask(next(ids), "thr_person", "click", {"ref": paste}), "Aqua presses a button whose page pastes by script")
    answered = titled(p, "thr_person", "pasted ", ids, [])
    expect(answered == "false correct horse", "a page a press of Aqua's lets run pastes nothing by script", answered)
    ok(p.ask(next(ids), "thr_person", "click", {"ref": read}), "Aqua presses a button whose page reads the clipboard")
    answered = titled(p, "thr_person", "clip ", ids, [])
    expect(answered in ("unanswered", "NotAllowedError"), "and reads nothing of the person's clipboard", answered)
    s.press(ESCAPE)
    s.rest(0.5)  # the key that closes Chrome's question also stops a page that has begun to load

    # ————— Chrome's own tools for developers, which reach every page's files —————
    ok(p.put_html(next(ids), "thr_person", WIDGETS_PAGE, "widgets"), "a page is put")
    full = s.until(lambda: s.shows(GROUND, 900_000), "the page, whole")[4]
    for keys in ((F12,), (CTRL, SHIFT, "i")):
        s.press(*keys)
        s.until(lambda: s.covers(GROUND) == 0, "Chrome's word that its tools are not allowed, over the dimmed page")
        s.press(ENTER)
        s.rest(1)
        expect(s.covers(GROUND) > full - 2_000, "no key opens the developer tools: once the person has read so, the page is "
               "whole again", [keys, full, s.covers(GROUND)])
    s.close()
    p.close()
    eventually(lambda: not stack.under_uid(home_uid(stack, BROWSER_HOME)), "that session's processes to end")


def sized(stack, c):
    """The screen as large as the view a person sees it in, on one connection as the view changes: a VNC client over one
    session."""
    p = Host(stack, c, BROWSER_HOME)
    expect("error" not in p.hello(), "a session seen in views of several sizes says hello")
    ids = iter(range(400, 900))
    uid = home_uid(stack, BROWSER_HOME)
    driver = next(q["pid"] for q in stack.under_uid(uid) if q["cmd"].startswith("cyfr-browser"))
    ok(p.put_html(next(ids), "thr_person", LARGE_PAGE, "large"), "a page a person will use is put")

    def sees(s, view, screen):
        """The person's view of `s` is `view` large now, and the screen `screen`."""
        started = time.monotonic()
        s.resize(view, screen)
        print(f"measure: the screen was {screen[0]} by {screen[1]} after {(time.monotonic() - started) * 1000:.0f} ms", flush=True)

    def fills(s, what):
        found = s.until(lambda: (g := s.shows(GROUND, s.width * s.height // 2)) and g[0] == 0 and g[2:4]
                        == (s.width - 1, s.height - 1) and g, what)
        expect(60 < found[1] < 160, f"{what}: Chrome's tabs and address bar over it", found)
        return found

    def stands(s, what):
        """The opened window, whole on the screen under a title of its own."""
        s.until(lambda: (g := s.shows(OPENED, 90_000)) and g[0] <= 1 and g[2] >= s.width - 3 and g[1] > 40
                and g[3] >= s.height - 3, f"{what}, no larger than the screen, its title in reach,")

    # ————— the page fills it, and a person's words go on where they were —————
    s = Screen(p, next(ids), "thr_person", (366, 650))
    expect((s.width, s.height) == (500, 888), "a phone's view opens a screen of its shape", [s.width, s.height])
    top = fills(s, "the page, on a phone's screen")[1]
    s.click(120, top + 135)
    s.type("one-")
    eventually(lambda: (s.rest(0.1), titled(p, "thr_person", "holds ", ids, []) == "one-")[1], "what a person types on a phone")
    sees(s, (620, 522), (620, 522))
    fills(s, "the page, on a desk's screen")
    s.type("two")
    eventually(lambda: (s.rest(0.1), titled(p, "thr_person", "holds ", ids, []) == "one-two")[1],
               "what a person types as the view changed size, in the field they were in")

    # ————— a window larger than the screen —————
    sees(s, (500, 400), (500, 400))
    fills(s, "the page, on the least screen")
    s.click(120, top + 55)
    stands(s, "a larger window, opened on the least screen")
    s.click(485, 15)
    s.until(lambda: s.spot(OPENED) is None, "the larger window's end, by its cross")
    sees(s, (2560, 1600), (1280, 800))
    fills(s, "the page, on the widest screen")
    s.click(120, top + 55)
    found = s.until(lambda: s.shows(OPENED, 500_000), "the window at its own size")
    expect(880 < found[2] - found[0] < 902, "a window the screen holds stands at the size its page asked", found)
    sees(s, (500, 400), (500, 400))
    stands(s, "the window, once the screen is smaller than it")
    sees(s, (1280, 900), (1280, 900))
    found = s.until(lambda: s.shows(GROUND, 600_000) and s.shows(OPENED, 90_000),
                    "the window over the page, which fills the screen, once that is larger again")
    expect(found[2] - found[0] < 502, "the window is no larger than it was", found)
    s.press(CTRL, "w")
    s.until(lambda: s.spot(OPENED) is None, "the window's end")

    # ————— another size moves no window, no tab and no key —————
    ok(p.put_html(next(ids), "thr_person", SIGN_IN_PAGE, "sign-in"), "a page that opens a sign-in window is put")
    x, y = ground_of(s)
    s.click(x + 160, y + 55)
    s.until(lambda: s.shows(OPENED, 60_000), "the window the person's press opened, over the page")
    s.type("pop")
    s.click(x + 145, y + 415)
    s.until(lambda: s.spot(OPENED) is None, "the page the person went back to, over that window")
    typed = []

    def letter():
        typed.append("abcdefghijklmnopqrstuvwxyz"[len(typed) % 26])
        s.press(typed[-1])

    def held():
        return json.loads(titled(p, "thr_person", "holds ", ids, []))

    p.meanwhile = letter
    s.rest(0.3)
    sees(s, (990, 760), (990, 760))
    fills(s, "the page the person was in, at another size")
    s.rest(0.3)
    p.meanwhile = None
    eventually(lambda: (s.rest(0.1), held() == {"page": "".join(typed), "popup": "pop"})[1],
               "every letter a person types as the view changes size to be in the field they were in")
    expect(len(typed) > 10 and s.spot(OPENED) is None, "and the window they left stays behind", len(typed))
    ok(p.put_html(next(ids), "thr_person", WIDGETS_PAGE, "widgets"), "a page with a field is put")
    ground_of(s)
    s.click(x + 400, y + 415)
    s.type("before")
    eventually(lambda: (s.rest(0.1), titled(p, "thr_person", "holds ", ids, []) == "before")[1], "what a person types in a tab")
    s.press(CTRL, "t")
    s.until(lambda: s.covers(GROUND) == 0, "the tab the person opened, over the first")
    s.type("new")
    sees(s, (955, 752), (955, 752))
    s.type("tab")
    s.rest(1)
    expect(s.covers(GROUND) == 0 and titled(p, "thr_person", "holds ", ids, []) == "before",
           "at another size the person is still in the tab they opened, and types there")
    s.press(CTRL, "w")
    ground_of(s)

    # ————— Aqua's pages are not a phone's —————
    s.resize((366, 650), (500, 888))
    s.close()
    eventually(lambda: ok(p.ask(next(ids), "thr_person", "screenshot"), "Aqua's picture")["width"] == 1281,
               "Aqua's pictures to be as wide as ever once nobody watches", 10)

    # ————— a moving page is drawn as smoothly at any size —————
    ok(p.put_html(next(ids), "thr_person", MOVING_PAGE, "moving"), "a page that moves all of the time is put")
    s = Screen(p, next(ids), "thr_person")
    for view in ((500, 400), (1280, 900)):
        sees(s, view, view)
        eventually(lambda: (s.rest(0.2), int(titled(p, "thr_person", "drew ", ids, []) or 0) >= 20)[1],
                   f"Chrome to draw a moving page 20 times a second or more on a screen of {view}")

    # ————— memory at the least and the largest —————
    ok(p.put_html(next(ids), "thr_person", article(1)), "a realistic page is put")
    for view in ((500, 400), (1280, 900)):
        sees(s, view, view)
        s.rest(3)
        print(f"measure: Chrome with 1 window on a screen of {view[0]} by {view[1]}: {memory(stack, uid, driver)}", flush=True)
    p.close()
    eventually(lambda: not stack.under_uid(uid), "that session's processes to end")


def two_athanors(stack, c):
    """Two athanors' browsers at once: neither holds the other's sign-ins, files, clipboard, display or socket."""
    status, answer, _ = c.sync(NEIGHBOUR, PROGRAMS)
    expect(status == 200, "a second athanor's browser and probe are synced", answer)
    _leased.append(NEIGHBOUR)
    ids = iter(range(1, 400))
    # A home is its athanor's from its first naming: the other's program opens in it by no name.
    both = {"first": Host(stack, c, BROWSER_HOME)}
    status, answer = c.open(NEIGHBOUR, "browser", key=BROWSER_HOME, mode="terminal", rows=24, cols=80, home_id=BROWSER_HOME)
    expect(status == 200 and answer.get("error") == "bad_request" or status != 200,
           "the second athanor's browser is refused the first's home", [status, answer])
    both["second"] = Host(stack, c, NEIGHBOUR_HOME, owner=NEIGHBOUR)
    for name, host in both.items():
        expect("error" not in host.hello(), f"the {name} athanor's browser starts beside the other's")
    first, second = both["first"], both["second"]

    # Sign-ins: the same site's cookie, set in one.
    ok(first.put_html(next(ids), "thr_one", SET_COOKIE_PAGE, "sign-in"), "the first athanor signs in to a site")
    for host, holds in ((first, "cyfr=kept"), (second, "none")):
        shown = ok(host.put_html(next(ids), "thr_cookie", COOKIE_PAGE, "signed-in"), "the site is shown")
        expect(shown["title"] == f"cookie {holds}", "a sign-in in one athanor's browser is in that one's alone", shown)

    # Screen and clipboard: each shows its own page, and what is copied on one is pasted on the other by nothing.
    ok(first.put_html(next(ids), "thr_one", WIDGETS_PAGE, "widgets"), "the first athanor's page is put")
    ok(second.put_html(next(ids), "thr_one", UNDER_PAGE, "under"), "the second athanor's page is put, its window of the same name")
    a, b = Screen(first, next(ids), "thr_one"), Screen(second, next(ids), "thr_one")
    x, y = ground_of(a)
    a.click(x + 400, y + 415)
    a.paste("correct horse")
    eventually(lambda: (a.rest(0.1), titled(first, "thr_one", "holds ", ids, []) == "correct horse")[1], "the first athanor's paste to be in its field")
    b.until(lambda: b.shows(UNDER, 400_000), "the second athanor's page")
    b.press(CTRL, "v")
    b.rest(1)
    a.rest(0.5)
    text = ok(second.ask(next(ids), "thr_one", "read"), "the second athanor's page is read")["text"]
    expect('"Note" =' not in text, "nothing the first athanor's person pasted is on the second's clipboard", text)
    expect(not a.ended and not b.ended and not a.covers(UNDER) and not b.covers(GROUND),
           "each screen stands beside the other and shows its own athanor's browser alone", [a.covers(UNDER), b.covers(GROUND)])

    # Files, display and socket: what each Chrome's own space holds, as the observer reads it. Both displays are named
    # :0, each on sockets of its own space.
    spaces = {}
    for name, host in both.items():
        uid = int(imagesuite.read_output(stack.exec(f"stat -c %u {disk_of(host.owner)}"), "the disk's owner"))
        chrome = next(each["pid"] for each in stack.under_uid(uid)
                      if is_chrome(each["cmd"]) and "--type=" not in each["cmd"])
        read = imagesuite.read_output(stack.observe(
            f"cd /proc/{chrome} && echo uid {uid} && for n in mnt net pid ipc user; do echo $n $(readlink ns/$n); done && "
            f"echo disks $(ls root{KEPT_ROOT}) && echo displays $(ls root/tmp/.X11-unix) && "
            "echo screen $(ls -d root/tmp/cyfr-screen-*/vnc)"), f"the {name} browser's space")
        spaces[name] = dict(line.split(" ", 1) for line in read.strip().splitlines())
    one, two = spaces["first"], spaces["second"]
    expect(all(one[part] != two[part] for part in ("uid", "mnt", "net", "pid", "ipc", "user", "screen")),
           "each athanor's browser runs under a uid and in a space of its own", [one, two])
    expect(all(space["disks"] == os.path.basename(disk_of(both[name].owner)) and space["displays"] == "X0"
               and " " not in space["screen"] for name, space in spaces.items()),
           "each space holds its own athanor's disk, one display and one screen's socket", [one, two])
    # And tried by a program of the second athanor's on the first's.
    probe_of = c.mcp(NEIGHBOUR, "probe", key="other", home_id=f"{NEIGHBOUR_HOME}-probe")
    for what, path in (("home", home_of(OWNER, BROWSER_HOME)), ("screen's folder", os.path.dirname(one["screen"][4:])),
                       ("display", "/tmp/.X11-unix/X0")):
        read = probe_of.call("read_path", {"path": path})[1]["result"]["content"][0]["text"]
        expect('"ok":false' in read and "ENOENT" in read, f"a program of the second athanor's finds no {what} of the first's",
               [path, read])
    tried = probe_of.call("run", {"argv": ["node", "-e", "require('net').connect({path: '\\0/tmp/.X11-unix/X0'})"
                                           ".on('error', e => console.log(e.code)).on('connect', () => console.log('open'))"]})
    said = json.loads(tried[1]["result"]["content"][0]["text"])["stdout"].strip()
    expect(said == "ECONNREFUSED", "nor reaches its display", said)
    c.close(NEIGHBOUR, probe_of.session)
    a.close()
    b.close()

    # Addresses: each host is told its own athanor's, of windows of one name too.
    for host, own, others in ((first, "widgets", "under"), (second, "under", "widgets")):
        said = json.dumps([m for m in host.inbox if m["t"] == "tabs"])
        away = host.put_away(next(ids), "thr_one")
        expect(away["tabs"] == [{"url": RESERVED + root_of(own), "by": "aqua"}] and root_of(others) not in said,
               "a window put away in one athanor tells that one's addresses alone", [away, said])
    expect(first.told("windows")["names"] == second.told("windows")["names"] == ["thr_cookie"],
           "and no other window went with it", [first.told("windows"), second.told("windows")])
    for host in both.values():
        host.close()
    _leased.remove(NEIGHBOUR)


# A profile the full Chrome made (Chrome for Testing 158.0.8127.36, --headless, set to continue where it left off) that
# holds https://example.com/?cyfr-restore-fixture in its session, killed with the page open: its Sessions file as that
# Chrome wrote it, and Preferences reduced to that one setting. Given back on a debugging port, that Chrome reopens
# the page from it; a .tar.gz, in base64.
FULL_CHROME_PROFILE = (
    "H4sIAAAAAAAAA+2VT2vUQBTAX3fpthHFiooKguviQcE0k2ySTfZSD0UQQQp70ktMspN2Id0sSVZbStFjDx568K7fxKtfwoN40Ivi"
    "N6hvskndpn9WSqtI3y/Mvn8z895MZjaLPHCHYaosxTzgMe/7PIGThiEmY5lk+yVjugGq0WSsxdTMrza1lgF1duKVHMAwSd24Xoc4"
    "itKj+k2K/6dsNBKeJL2o32hvNGKepFHMnajviF1Jh4NGW93cPPeviyROjcX8/ndGpyBRTiGHuOKto+4/6nvvv9ZSTagbp1DLPs74"
    "/d/3/nPFUZt607ZM27ZsnemWph0/x4T/f00ztdL7NzWd0f//36DzpNOpopRAqnx691C4LsDFWRS/zVt7zWvjpgT1QjWgwfLITZQv"
    "eJz2fDd0UtfDz0ncGzh+FIbuIOHdaYwHbphwlDY09HzYnYOHDfu7A52XvW66IgoWJ0SC89XdOiqFehtuFOphSKN8opsKl++jp5qn"
    "V13TMpnpO5ZndR2d+6bj6brtcGYzy/A4D3RPgtlizZfgapFr5mnwdvODAtNwRUQlmCkij6q1xeoohTDvYVtJ00HSVhS+5q4OQj7v"
    "R6vKgr8exHL+DZaD3lo6jHle8JsKwFZFrA3gNcrruX+uJGdzuY2thm2rtPBvJfvnmF4bi39///nx1+c1+JHLu1Mj/4OpveOt3N4u"
    "+cuU63sG+T5Ais8AEmiDgg+HNXBhFT0h6vPgQ4SWAguorUMAMcjYOPZPMSI0Gb09HJXCMLMPzleWFjZRMhuz/4S5CXZ9wvgif7m+"
    "JWzi+DXBhBZeiQB0lCauTsN75eLqZfQY0MVHxmoZeGiLqJc9Oo7UMKZiTMVxh83vYzTAXxP7Wtn8Ns5l4gxifpHLQM3DfVRxRhkz"
    "B9gzyKqycFyAfvxYZ2elAI/jsc70qy/L2YURfATYnXPnEERsCnYm7DBBEARBEARBEARBEARBEARBEARBnGF+AduFKJYAKAAA"
)
FULL_CHROME_PAGE = "cyfr-restore-fixture"


# A page that reads what a site reads of the browser's kind and titles itself with it.
# A page that reads what a site reads of the browser: its kind; on each surface, the page, a frame of it, a sandboxed
# frame of it (an opaque origin, another site), a dedicated worker, a worker that worker made, and a shared worker (with
# its high-entropy client hints), its navigator.userAgent and userAgentData's brand names, the
# language as navigator.language and navigator.languages,
# Intl's zone and locale, a Date's offset and how it formats a date, each surface sending a public request marked
# kind-<surface>-<token> whose headers Chrome's network log shows, when it is shown as the put named kind, the one a
# session that may reach the public network shows, and telling what it read once that request is answered or after five
# seconds, since a request not yet sent goes with its page; and whether an ordinary font and a colour emoji render,
# each against a face no font has. A service worker is not among them: a put page's registration is refused, and a
# session reaches no other origin of the suite's own.
KIND_PAGE = r"""<title>reading</title><body><script>(async () => {
const token = Math.random().toString(36).slice(2);
const READ = `({agent: navigator.userAgent,
  brandNames: navigator.userAgentData ? navigator.userAgentData.brands.map(b => b.brand) : null, language: navigator.language, languages: [...navigator.languages],
  timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone, locale: Intl.DateTimeFormat().resolvedOptions().locale,
  date: new Date(Date.UTC(2026, 0, 15, 12)).toLocaleString(), offset: new Date(Date.UTC(2026, 0, 15, 12)).getTimezoneOffset()})`;
const sent = surface => location.pathname.endsWith('/local/kind') ? `Promise.race([new Promise(r => setTimeout(r, 5000)),
  fetch('https://example.com/?kind-${surface}-${token}', {mode: 'no-cors'}).catch(() => {})])` : 'Promise.resolve()';
const blob = source => URL.createObjectURL(new Blob([source], {type: 'text/javascript'}));
const bounded = p => Promise.race([p, new Promise(r => setTimeout(() => r('timeout'), 8000))]);
const nested = `const s = ${sent('nested')}, read = ${READ}; s.then(() => postMessage(read))`;
const dedicated = `const s = ${sent('dedicated')}, own = ${READ}, n = new Worker(${JSON.stringify(blob(nested))});
  const tell = nested => s.then(() => postMessage({own, nested}));
  n.onmessage = e => tell(e.data); n.onerror = () => tell('error')`;
const sharedSource = `onconnect = e => { const s = ${sent('shared')}; navigator.userAgentData.getHighEntropyValues(['architecture',
  'bitness', 'formFactors', 'fullVersionList', 'uaFullVersion']).then(hints => { const read = Object.assign(${READ}, {hints});
  s.then(() => e.ports[0].postMessage(read)) }) }`;
const worker = await bounded(new Promise(r => { const w = new Worker(blob(dedicated)); w.onmessage = e => r(e.data); w.onerror = () => r('error') }));
const shared = await bounded(new Promise(r => { const w = new SharedWorker(blob(sharedSource)); w.port.onmessage = e => r(e.data); w.onerror = () => r('error') }));
const frame = await bounded(new Promise(r => {
  addEventListener('message', function on(e) { if (e.data && e.data.frame) { removeEventListener('message', on); r(e.data.frame) } });
  const f = document.createElement('iframe');
  f.srcdoc = `<script>const s = ${sent('frame')}, frame = ${READ}; s.then(() => parent.postMessage({frame}, '*'))<\/script>`;
  document.body.append(f) }));
const xframe = await bounded(new Promise(r => {
  addEventListener('message', function on(e) { if (e.data && e.data.xframe) { removeEventListener('message', on); r(e.data.xframe) } });
  const f = document.createElement('iframe'); f.sandbox = 'allow-scripts';
  f.srcdoc = `<script>const s = ${sent('xframe')}, xframe = ${READ}; s.then(() => parent.postMessage({xframe}, '*'))<\/script>`;
  document.body.append(f) }));
const s = eval(sent('page'));
const width = font => { const x = document.createElement('canvas').getContext('2d'); x.font = '32px ' + font;
  return x.measureText('Hamburgefonstiv 0123').width };
const coloured = () => { const c = document.createElement('canvas'); c.width = c.height = 48; const x = c.getContext('2d');
  x.font = '32px "Noto Color Emoji"'; x.textBaseline = 'top'; x.fillText('\u{1F600}', 0, 0);
  const p = x.getImageData(0, 0, 48, 48).data;
  for (let i = 0; i < p.length; i += 4) if (p[i + 3] > 0 && (Math.abs(p[i] - p[i + 1]) > 40 || Math.abs(p[i + 1] - p[i + 2]) > 40)) return true;
  return false };
const d = navigator.userAgentData; const high = d ? await d.getHighEntropyValues(['architecture', 'bitness',
  'formFactors', 'fullVersionList', 'uaFullVersion']) : null;
const title = 'kind ' + JSON.stringify(Object.assign(eval(READ), {ua: navigator.userAgent, webdriver: navigator.webdriver,
  brands: d ? d.brands : null, fullVersionList: high ? high.fullVersionList : null, hints: high, token,
  frame, xframe, worker: worker && worker.own, nested: worker && worker.nested, shared,
  dejavu: width('"DejaVu Sans", monospace') !== width('"No Such Face", monospace'), emoji: coloured()}));
await s; document.title = title;
})();</script>"""


def own_agent(image):
    """The User-Agent the image's Chromium gives itself, which holds its major version alone, and its whole version,
    as the program says it."""
    version = imagesuite.read_output(imagesuite.run(
        "docker", "run", "--rm", "--network", "none", "--entrypoint", CHROMIUM, image, "--product-version",
        check=False, timeout=60), "Chromium's own version").strip()
    return (f"Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/{version.split('.')[0]}.0.0.0 "
            "Safari/537.36"), version


# A page whose first click opens a window it writes into, which reads navigator.userAgent, userAgentData's brand names
# and its high-entropy client hints, sends a public request marked kind-popup-<token> and, once that is answered or
# after five seconds, tells its opener, which titles itself with it; and whose second click opens a window on a public
# address marked kind-popupnav-<token>, and titles itself "opened" once that window holds a document of another origin,
# or after eight seconds.
POPUP_KIND_PAGE = r"""<title>popup</title><body style='margin:0;background:#0b6e4f'><div style='width:100vw;height:100vh' onclick='popup()'></div>
<script>const token = Math.random().toString(36).slice(2); let clicks = 0;
addEventListener('message', e => { document.title = 'popup ' + JSON.stringify(Object.assign(e.data, {token})) });
function navigated(w, since) { let away = false; try { w.location.href } catch (e) { away = true }
  if (away || Date.now() - since > 8000) document.title = 'opened ' + JSON.stringify({away});
  else setTimeout(() => navigated(w, since), 50) }
function popup() { if (++clicks === 2) { navigated(window.open('https://example.com/?kind-popupnav-' + token, '_blank'),
    Date.now()); return }
  const w = window.open('', '_blank'); if (!w) { document.title = 'popup {"blocked": true}'; return }
  w.document.write(`<script>const s = Promise.race([new Promise(r => setTimeout(r, 5000)),
    fetch('https://example.com/?kind-popup-${token}', {mode: 'no-cors'}).catch(() => {})]);
    navigator.userAgentData.getHighEntropyValues(['architecture', 'bitness', 'formFactors', 'fullVersionList',
      'uaFullVersion']).then(hints => { const read = {agent: navigator.userAgent,
      brandNames: navigator.userAgentData.brands.map(b => b.brand), hints}; s.then(() => opener.postMessage(read, '*')) })<\/script>`);
  w.document.close() }</script>"""


HINTS = ("architecture", "bitness", "formFactors", "fullVersionList", "uaFullVersion")


def named_hints(hints, page):
    """Whether `hints` are Chromium's own high-entropy client hints whole, as the page of the same browser reads them
    (`page`, which holds them all): each of HINTS the same."""
    hints = hints if isinstance(hints, dict) else {}
    return (all(page.get(k) not in (None, "", []) for k in HINTS) and {k: hints.get(k) for k in HINTS}
            == {k: page.get(k) for k in HINTS})


def request_headers(text, marker):
    """The User-Agent, Sec-CH-UA and Accept-Language headers of each request a Chrome network log shows sent with
    `marker` in its path."""
    log = net_log(text)
    sent = []
    for event in log["events"]:
        headers = (event.get("params") or {}).get("headers")
        if isinstance(headers, dict):
            headers = [f"{name}: {value}" for name, value in headers.items()]
        if not isinstance(headers, list) or not any(marker in str(h) for h in headers):
            continue
        kept = {}
        for header in headers:
            name, _, value = str(header).partition(": ")
            if name.lower() in ("user-agent", "accept-language") or name.lower().startswith("sec-ch-ua"):
                kept[name.lower()] = value
        if kept:
            sent.append(kept)
    return sent


# Asia/Tokyo, the vectors' person's zone, is nine hours ahead of UTC all year: getTimezoneOffset reads -540, and noon
# UTC on 15 January 2026 formats in ja-JP as Tokyo's nine in the evening.
PERSON_OFFSET = -540
PERSON_DATE = "2026/1/15 21:00:00"


def browser_kind(stack, c, uid):
    """What a site reads to tell a browser's kind, in a first window and a later one: the page's navigator.userAgent,
    userAgentData's brands and full versions and navigator.webdriver, and a public request's User-Agent and Sec-CH-UA
    headers as Chrome's own network log records them. Each is what a Chromium a person runs says: none says Headless,
    and navigator.webdriver reads false."""
    agent, version = own_agent(stack.image)
    log = f"{home_of(OWNER, BROWSER_HOME)}/kind-netlog.json"
    k = Host(stack, c, BROWSER_HOME, ["--net-log", log] + PERSON["argv"])
    expect("error" not in k.hello(), "a session that logs Chrome's network, started with its person, says hello")
    offline = os.environ.get("CYFR_TEST_OFFLINE") == "1"
    ids, seen, read = itertools.count(9000), [], {}
    for win in ("thr_kind_first", "thr_kind_later"):
        ok(k.put_html(next(ids), win, KIND_PAGE, "kind"), f"a page that reads the browser's kind is shown in {win}")
        read[win] = json.loads(titled(k, win, "kind ", ids, seen))
        if not offline:
            ok(k.ask(next(ids), win, "open", {"url": f"https://example.com/?{win}"}), f"a public page opens in {win}")
    # A window the page opens, on the person's click.
    ok(k.put_html(next(ids), "thr_kind_popup", POPUP_KIND_PAGE, "popup"), "a page that opens a window on a click is put")
    s = pressed(k, next(ids), "thr_kind_popup")
    popup = json.loads(titled(k, "thr_kind_popup", "popup ", ids, seen, 30))
    # The window came as a tab over the page, which a person asks for again.
    s = pressed(k, next(ids), "thr_kind_popup")
    away = json.loads(titled(k, "thr_kind_popup", "opened ", ids, seen, 30))
    s.close()
    k.close()
    eventually(lambda: not stack.under_uid(uid), "that session's processes to end")
    text = as_home(stack, BROWSER_HOME, f"cat {log}", "Chrome's network log")
    as_home(stack, BROWSER_HOME, f"rm {log}", "the network log removed")
    sent = {} if offline else {win: request_headers(text, f"?{win}") for win in read}
    measured = {"page": read, "popup": popup, "requests": sent}
    print(f"measure: what a site reads of the browser's kind: {json.dumps(measured)}", flush=True)
    if offline:
        print("skip: a public request's headers need the public network (CYFR_TEST_OFFLINE=1)", flush=True)
    for win, seen_by_page in read.items():
        names = [b["brand"] for b in seen_by_page["brands"]]
        full = dict((b["brand"], b["version"]) for b in seen_by_page["fullVersionList"])
        expect("Chrome/" in seen_by_page["ua"] and len(names) == 2 and names[1] == "Chromium"
               and names == [b["brand"] for b in seen_by_page["fullVersionList"]]
               and full["Chromium"] == version,
               f"the page in {win} reads Chromium's own brands, its own GREASE and Chromium at its own version",
               [seen_by_page, version])
        expect(seen_by_page["ua"] == agent, f"the page in {win} reads navigator.userAgent as Chromium's own",
               [seen_by_page["ua"], agent])
        expect(seen_by_page["webdriver"] is False, f"the page in {win} reads navigator.webdriver false", seen_by_page)
        expect(offline or sent[win], f"the public request from {win} is in Chrome's network log", sent)
        expect(offline or all(request.get("user-agent") == agent for request in sent[win]),
               f"the public request from {win} sends that User-Agent", [sent, agent])
        expect(offline or all(names[0] in request.get("sec-ch-ua", "") and '"Chromium"' in request["sec-ch-ua"]
                              for request in sent[win]),
               f"the public request from {win} carries the same brands in Sec-CH-UA", sent)
    readings = [read, popup, sent]
    person, tag = PERSON["person"], PERSON["person"]["locale"]
    wanted = {"language": tag, "languages": PERSON["languages"], "timeZone": person["time_zone"], "locale": tag,
              "date": PERSON_DATE, "offset": PERSON_OFFSET}
    for win, seen_by_page in read.items():
        names = [b["brand"] for b in seen_by_page["brands"]]
        for surface in ("page", "frame", "worker", "nested", "shared"):
            reading = seen_by_page if surface == "page" else seen_by_page[surface]
            expect(isinstance(reading, dict) and reading.get("agent") == agent,
                   f"the {surface} of the page in {win} reads navigator.userAgent as Chromium's own",
                   [surface, reading, agent])
            expect(reading.get("brandNames") == names, f"the {surface} of the page in {win} reads the page's "
                   "brands", [surface, reading, names])
            if surface == "shared":
                expect(named_hints(reading.get("hints"), seen_by_page["hints"]),
                       f"the shared worker of the page in {win} reads Chromium's own high-entropy hints whole",
                       [surface, reading, seen_by_page["hints"]])
            expect(isinstance(reading, dict) and {k: reading.get(k) for k in wanted} == wanted,
                   f"the {surface} of the page in {win} reads the person's language as navigator.language and "
                   "navigator.languages, exactly as reported, their zone and locale in Intl, a Date's offset and how it "
                   "formats a date", [surface, reading, wanted])
            marked = [] if offline else request_headers(text, f"?kind-{'dedicated' if surface == 'worker' else surface}-"
                                                              f"{seen_by_page['token']}")
            expect(offline or (marked and all(request.get("accept-language") == PERSON["accept_language"]
                                              for request in marked)),
                   f"the public request of the {surface} of the page in {win} carries the person's language as its "
                   "Accept-Language, as Chrome sends it", [surface, marked])
            expect(offline or all(request.get("user-agent") == agent for request in marked),
                   f"the public request of the {surface} of the page in {win} sends Chromium's own User-Agent",
                   [surface, marked, agent])
            readings.append(marked)
        xframe = seen_by_page["xframe"]
        marked = [] if offline else request_headers(text, f"?kind-xframe-{seen_by_page['token']}")
        readings.append(marked)
        # Its process is told the person's locale once it runs, so its first scripts may read Chrome's own in Intl.
        own = {**wanted, "locale": xframe.get("locale"), "date": xframe.get("date")} if isinstance(xframe, dict) else {}
        expect(isinstance(xframe, dict) and xframe.get("agent") == agent and xframe.get("brandNames") == names
               and {k: xframe.get(k) for k in own} == own and xframe["locale"] in (tag, "en-US")
               and (offline or (marked and all(request.get("user-agent") == agent for request in marked))),
               f"the sandboxed frame of the page in {win}, another site, reads navigator.userAgent as Chromium's own, "
               "the page's brands and the person's language and zone, and its public request sends that User-Agent",
               [xframe, marked, agent])
        expect(seen_by_page["dejavu"] is True and seen_by_page["emoji"] is True,
               f"the page in {win} renders an ordinary font and a colour emoji", seen_by_page)
        expect(offline or all(request.get("accept-language") == PERSON["accept_language"] for request in sent[win]),
               f"the public request from {win} carries the person's language as its Accept-Language", sent)
    names = [b["brand"] for b in read["thr_kind_first"]["brands"]]
    marked = [] if offline else request_headers(text, f"?kind-popup-{popup.get('token')}")
    expect(popup.get("agent") == agent and (offline or (marked and all(request.get("user-agent") == agent
                                                                      for request in marked))),
           "a window a page opened on a click reads navigator.userAgent as Chromium's own, and its public "
           "request sends it", [popup, marked, agent])
    expect(popup.get("brandNames") == names and named_hints(popup.get("hints"), read["thr_kind_first"]["hints"])
           and (offline or all(names[0] in request.get("sec-ch-ua", "") and '"Chromium"' in request["sec-ch-ua"]
                               for request in marked)),
           "a window a page opened reads the page's brands and Chromium's own high-entropy hints whole, and its "
           "public request sends those brands in Sec-CH-UA", [popup, marked, names])
    # A window opened on an address: its first navigation is the first request it makes.
    navigation = [] if offline else request_headers(text, f"?kind-popupnav-{popup.get('token')}")
    expect(away.get("away") is True and (offline or (navigation and all(
        request.get("user-agent") == agent and names[0] in request.get("sec-ch-ua", "")
        and '"Chromium"' in request["sec-ch-ua"]
        for request in navigation))),
           "a window a page opened on a public address sends, on its first navigation, Chromium's own User-Agent "
           "and the page's brands in Sec-CH-UA", [away, navigation, agent])
    expect("headless" not in json.dumps(readings + [marked, navigation]).lower(),
           "no page, worker or request reads Headless in the User-Agent, the client hints or userAgentData, in the "
           "first window, a later one or one a page opened", readings)


def pages(stack, c, uid):
    """Pages put into the Chrome and their calls (C15), in a session that logs Chrome's network."""
    net_log = f"{home_of(OWNER, BROWSER_HOME)}/pages-netlog.json"
    p = Host(stack, c, BROWSER_HOME, ["--net-log", net_log])
    expect("error" not in p.hello(), "a session that logs Chrome's network says hello")
    ids = iter(range(5000, 9000))
    seen = []

    def done(*wins):
        """Closes the windows of a case that is over: a few stand at once."""
        for win in wins:
            ok(p.ask(next(ids), win, "close"), f"{win} is closed")

    # The first proof: a put of several files, and what its page does under the reserved origin.
    site = proof_site(root_of("site"))
    shown = ok(p.put(next(ids), "thr_site", site, root_of("site")), "a put of several files loads")
    expect(shown == {"url": RESERVED + root_of("site"), "title": "loading"},
           "it answers its entry's address under the reserved origin", shown)
    out = json.loads(titled(p, "thr_site", "done ", ids, seen))
    print(f"proof: the put page saw {json.dumps(out, sort_keys=True)}", flush=True)
    print(f"proof: the calls passed up: {json.dumps([{k: m[k] for k in ('win', 'body', 'text')} for m in seen])}",
          flush=True)
    senders = [json.loads(m["text"]).get("from") for m in seen]
    for what, held in (
            ("the navigation to the reserved origin is answered with the entry", shown["title"] == "loading"),
            ("a classic script is answered", out["classic"] is True),
            ("a module and the module it imports are answered", out["module"] is True),
            ("a stylesheet is answered", out["css"] == "rgb(1, 2, 3)"),
            ("a WebAssembly file is answered, as its type, and runs", out["wasm"] == 5),
            ("an image is answered", out["image"] == 1),
            ("the page is a secure context", out["secure"] is True),
            ("a file is answered to a frame inside the put page", out["frameFile"] == "frame")):
        expect(held, f"proof: {what}", out)
    page_call = next((m for m in seen if json.loads(m["text"]).get("from") == "page"), None)
    expect(page_call is not None and page_call["win"] == "thr_site"
           and page_call["body"] == base64.b64encode(b'{"from":"page"}').decode() and out["post"] == '200 {"echo": "page"}',
           "proof: a POST to invoke arrives with its body, named by its window, and its answer is the page's", [seen, out])
    expect("frame" in senders and out["frame"] == 'basic 200 {"echo": "frame"}',
           "a call from a frame of the reserved origin inside the page is passed up", [seen, out])
    expect("data" not in senders and out["data"] == "rejected TypeError",
           "a call from a frame of another origin inside the page is not passed up, and fails", [seen, out])
    expect(out["socket"] == "error" and out["events"] == "error 2" and out["after"] == "responsive",
           "proof: a socket and an event stream fail, and the page goes on", out)
    expect(out["serviceWorker"] == "rejected TypeError",
           "proof: a service worker's registration is refused, and the page goes on", out)
    expect(isinstance(out["worker"], dict) and out["worker"]["get"] == "200 export const v = 42;"
           and out["worker"]["post"] == "rejected TypeError" and "worker" not in senders,
           "proof: a dedicated worker is delivered its window's files and makes no call", out)
    expect(isinstance(out["shared"], dict) and "post" in out["shared"] and "shared" not in senders,
           "a shared worker runs, tries its call, and makes none", [seen, out])
    expect("sandboxed" not in senders and out["sandboxed"] == "rejected TypeError",
           "a call from a sandboxed frame of a put's file, which calls as an opaque origin, is not passed up, and fails",
           [seen, out])
    expect("srcdoc" in senders and out["srcdoc"] == 'basic 200 {"echo": "srcdoc"}',
           "a call from a srcdoc frame of the page, which acts with the page's origin, is passed up", [seen, out])
    print(f"measure: a shared worker saw {json.dumps(out['shared'])}", flush=True)

    # A sandboxed frame of a page has a process of its own: its script, which never rests, holds up nothing of the page's.
    ok(p.put_html(next(ids), "thr_own", BUSY_FRAME_PAGE, "busy"), "a page whose sandboxed frame is busy is put")
    stood = int(titled(p, "thr_own", "stood ", ids, seen, 30))
    expect(stood < 1000, "a sandboxed frame busy for three seconds holds its page up for none of them: it runs in another "
           "process", stood)

    # A session started with no person, as one for a person who never opened a screen, reads Chrome's own: the
    # image's language and UTC.
    ok(p.put_html(next(ids), "thr_own", KIND_PAGE, "own"), "a page that reads the browser's language is put")
    own = json.loads(titled(p, "thr_own", "kind ", ids, seen))
    expect(own["language"] == "en-US" and own["languages"] == ["en-US", "en"] and own["timeZone"] in ("UTC", "Etc/UTC")
           and own["offset"] == 0 and own["locale"] == "en-US",
           "with no person, the page reads Chrome's own language, its locale in Intl and UTC", own)

    done("thr_site", "thr_own")

    # A page of one file loads the same way.
    shown = ok(p.put_html(next(ids), "thr_one", ONE_PAGE, "one"), "a page of one file is put")
    expect(shown["url"] == RESERVED + root_of("one") and shown["title"] == f"one true {RESERVED}{root_of('one')}",
           "a page of one file loads under the reserved origin, a secure context", shown)

    # A page that calls as it starts, before its load, on its window's first put and on the put that replaces it:
    # the call names the put its document belongs to, which the driver answers only after the load.
    for n in (1, 2):
        put = next(ids)
        ok(p.put(put, "thr_startup", startup_site(n, root_of(f"startup{n}")), root_of(f"startup{n}")),
           f"a page that calls as it starts is put, put {n} of its window")
        before = any(m["t"] == "call" and m["put"] == put for m in p.inbox)
        started = titled(p, "thr_startup", "started ", ids, seen, 30)
        call = next((m for m in seen if json.loads(m["text"]).get("from") == f"startup {n}"), None)
        expect(call is not None and call["put"] == put and call["win"] == "thr_startup"
               and json.loads(call["text"]) == {"from": f"startup {n}", "state": "loading"}
               and started == json.dumps({"echo": f"startup {n}"}),
               f"a call the page of put {n} of its window makes as it starts, before its load, names that put",
               [put, call, started])
        print(f"measure: the call the page of put {n} made as it started came {'before' if before else 'after'} "
              f"its put's answer", flush=True)

    done("thr_one", "thr_startup")

    # A plain page with no head tag, as the host hands it: its entry after Compendium.plain_entry/1 and
    # tincture_head_tags/3, the SDK's source in its script, has window.cyfr and loads a file named relative to its
    # <base>.
    plain = FRAMES["plain_entry"]
    with open(os.path.join(ROOT, "apps", "cyfr", "priv", "static", "sdk", "cyfr.js"), "rb") as sdk:
        entry = plain["entry"].encode().replace(b"{sdk}", sdk.read())
    expect(plain["href"] == root_of("plain") + "/", "the plain entry's base names the put's root", plain["href"])
    ok(p.put(next(ids), "thr_plain", [("index.html", "text/html", entry), ("pic.png", "image/png", PIXEL_PNG)],
             root_of("plain")), "a plain page with no head tag is put with the SDK and a <base>")
    seen_plain = titled(p, "thr_plain", "object ", ids, seen, 30)
    expect(seen_plain == "1", "a plain page with no head tag has window.cyfr and loads a file named relative to its "
           "<base>", seen_plain)

    # A site in another window: a window the driver did not put, of the page's own origin, opened by the person's click.
    ok(p.put_html(next(ids), "thr_popup", POPUP_PAGE, "popup"), "a page that opens a window on a click is put")
    s = pressed(p, next(ids), "thr_popup")
    opened = titled(p, "thr_popup", "popup ", ids, seen, 30)
    s.close()
    expect(opened == "rejected TypeError" and "popup" not in [json.loads(m["text"]).get("from") for m in seen],
           "a call from a window the driver did not put, of the reserved origin, is not passed up", [opened, seen])

    done("thr_plain", "thr_popup")

    # A put of two pages: a link between them keeps the put, whose files the second page loads; a link away from it
    # ends the put, and the window is then answered nothing for it.
    root = root_of("pages")
    base = f"<base href='{root}/'>".encode()
    two = [("index.html", "text/html", base + b"<title>first</title><a href='second.html'>Second</a>"),
           ("second.html", "text/html", base + b"<title>loading</title><script src='second.js'></script>"
                                        b"<a href='about:blank'>Away</a>"),
           ("second.js", "text/javascript", b"window.loaded = 1; addEventListener('load', () => "
                                            b"document.title = 'second ' + window.loaded)")]
    ok(p.put(next(ids), "thr_pages", two, root), "a put of two pages loads")
    first = ok(p.ask(next(ids), "thr_pages", "read"), "the first page is read")
    ok(p.ask(next(ids), "thr_pages", "click", {"ref": ref_of(first["text"], "link", "Second")}), "its link is clicked")
    second = titled(p, "thr_pages", "second ", ids, seen, 30)
    expect(second == "1", "a link to the put's other page keeps the put: that page loads its script from it", second)
    page = ok(p.ask(next(ids), "thr_pages", "read"), "the second page is read")
    ok(p.ask(next(ids), "thr_pages", "click", {"ref": ref_of(page["text"], "link", "Away")}), "its link away is clicked")
    eventually(lambda: ok(p.ask(next(ids), "thr_pages", "read"), "the page is read")["url"] == "about:blank",
               "the window to leave the put")
    gone = ok(p.ask(next(ids), "thr_pages", "open", {"url": f"{RESERVED}{root}/second.html"}), "its put's address is opened")
    expect(gone["title"] == NOT_LOADED, "a window that left its put is told its page is not loaded", gone)

    # A window with no put is shown nothing of another's at the reserved origin, but that the page is not loaded.
    nothing = ok(p.ask(next(ids), "thr_noput", "open", {"url": RESERVED + root_of("site")}), "a put's address is opened")
    text = ok(p.ask(next(ids), "thr_noput", "read"), "the page is read")["text"]
    expect(nothing["title"] == NOT_LOADED and "This page is not loaded" in text,
           "a window with no put is told the page is not loaded", [nothing, text])

    # The put's bound, and what the session carries within it.
    refused(p.ask(next(ids), "thr_measure", "page", {"root": root_of("over"), "entry": "index.html", "files": [
        {"path": "index.html", "type": "text/html", "size": PUT["max_bytes"] + 1}]}), "too_large",
        "a put of a byte past its bound is refused before any part")
    refused(p.ask(next(ids), "thr_measure", "page", {"root": root_of("over"), "entry": "f0", "files": [
        {"path": f"f{n}", "type": "text/plain", "size": 0} for n in range(PUT["max_files"] + 1)]}), "too_large",
        "a put of a file past its bound is refused")
    for mib in (1, 8, 32):
        files = measured_site(root_of(f"site{mib}"), mib << 20)
        keep_lease(c)
        id = next(ids)
        started = time.monotonic()
        p.send_put(id, "thr_measure", files, root_of(f"site{mib}"))
        handed_s = time.monotonic() - started
        shown = ok(p.response(id, timeout_s=300)[0], f"a put of {mib} MiB loads")
        put_s = time.monotonic() - started
        status, length, ms, digest = titled(p, "thr_measure", "big ", ids, seen, 120).split()
        big = files[-1][2]
        expect(status == "200" and int(length) == len(big) and digest == hashlib.sha256(big).hexdigest(),
               f"the largest file of the {mib} MiB put, {len(big)} bytes, is answered whole", [status, length, digest])
        print(f"measure: a put of {mib} MiB in {len(files)} files was handed over the session in {handed_s:.2f} s and "
              f"loaded in {put_s:.2f} s; its largest file, {len(big)} bytes, was answered whole in {ms} ms", flush=True)

    # A put at its bound in files: an entry and the rest small scripts, its last file fetched.
    root = root_of("files")
    many = [("index.html", "text/html", (f'<!doctype html><base href="{root}/"><title>loading</title><script>'
                                         f"fetch('f{PUT['max_files'] - 1}.js').then(r => r.text()).then(t => "
                                         "document.title = 'last ' + t)</script>").encode())]
    many += [(f"f{n}.js", "text/javascript", f"// {n}".encode()) for n in range(1, PUT["max_files"])]
    id = next(ids)
    started = time.monotonic()
    p.send_put(id, "thr_measure", many, root)
    shown = ok(p.response(id, timeout_s=300)[0], f"a put of {len(many)} files loads")
    put_s = time.monotonic() - started
    last = titled(p, "thr_measure", "last ", ids, seen, 60)
    expect(len(many) == PUT["max_files"] and last == f"// {PUT['max_files'] - 1}",
           "a put at its bound in files loads, and its last file is answered", [len(many), last])
    print(f"measure: a put of {len(many)} files, the bound, was handed over and loaded in {put_s:.2f} s", flush=True)

    p.close()
    eventually(lambda: not stack.under_uid(uid), "the page session's processes to end")
    left, urls, asked, udp = net_log_of_pages(as_home(stack, BROWSER_HOME, f"cat {net_log}", "Chrome's network log"))
    as_home(stack, BROWSER_HOME, f"rm {net_log}", "the network log removed")
    expect(left == [], "over the page session nothing left the box: no DNS query, TCP connection or QUIC session", left)
    # What the page and its frames loaded, and what its dedicated worker fetched; not what its shared worker asked for.
    delivered = [RESERVED + root_of("site")] + [f"{RESERVED}{root_of('site')}/{path}" for path, _t, _b in site
                                                if path != "shared-lib.mjs"]
    expect(not [u for u in urls if u in delivered], "no file the driver answered reached Chrome's network stack", urls)
    expect(all("cyfr.invalid" not in host for host in asked),
           "Chrome never asked a resolver for the reserved name: its rule answered each lookup", asked)
    print(f"proof: of the page session, these reached Chrome's network stack and failed there, the reserved name "
          f"never resolved ({len(asked)} lookups answered by its rule: {asked}): {urls}; UDP sockets connected, "
          f"which send nothing: {udp}", flush=True)


def elf_machine(stack, path):
    """The ELF machine of the binary at `path`, as two bytes of hex."""
    return imagesuite.read_output(stack.exec(f"od -An -tx1 -j18 -N2 {path}"), f"{path}'s ELF machine").replace(" ", "").strip()


def in_image(stack, c):
    """The browser is in the image and starts with no public host, and draws Chinese, Japanese and Korean; what a
    person installs comes first on a kept program's PATH, and never in place of CYFR's own executables."""
    machine = imagesuite.read_output(stack.exec("uname -m"), "the box's machine").strip()
    expect(elf_machine(stack, CHROMIUM) == ELF_MACHINE.get(machine),
           f"the image holds Debian's Chromium, built for this box's {machine}", CHROMIUM)

    # The browser's first window, under a row that reaches no public host.
    started = time.monotonic()
    b = Host(stack, c, OFFLINE_HOME, program="offline-browser")
    hello = b.hello()
    expect("error" not in hello, "the browser's driver starts the image's Chromium with no public host and says hello",
           hello)
    print(f"measure: the browser's first start said hello in {time.monotonic() - started:.1f} s", flush=True)
    shown = ok(b.put_html(1, "thr_first", PROBE_PAGE), "the first window shows a page")
    expect(shown["title"] == "Probe page", "the first window answers the page's title", shown)
    drawn = ok(b.put_html(2, "thr_first", CJK_PAGE, "cjk"), "a page of Chinese, Japanese and Korean words is shown")
    expect(drawn["title"] == 'cjk {"chinese":true,"japanese":true,"korean":true}',
           "a page draws the glyphs of Chinese, Japanese and Korean, not the missing-glyph box", drawn)
    b.close()
    eventually(lambda: not stack.under_uid(home_uid(stack, OFFLINE_HOME)),
               "the offline browser's processes to end with its session")

    # Programs of a person's own by the names of the screen's, first on their PATH, take no part in it: neither the
    # display, its window manager nor what that runs is found there.
    work = f"{disk_of(OWNER)}/work/.local/bin"
    names = "Xtigervnc fvwm xkbcomp sh cat rm mv test find"
    as_home(stack, OFFLINE_HOME, f"mkdir -p {work} && for t in {names}; do printf '#!/usr/bin/bash\\necho $0 >> {disk_of(OWNER)}/ran"
                                 f"\\nexit 3\\n' > {work}/$t && chmod 0755 {work}/$t; done", "a person's own programs by those names")
    b = Host(stack, c, OFFLINE_HOME, program="offline-browser")
    expect("error" not in b.hello(), "the browser starts with a person's own programs by its screen's names first on their PATH")
    ok(b.put_html(1, "thr_first", UNDER_PAGE), "a page is shown")
    s = Screen(b, 2, "thr_first")
    s.until(lambda: s.shows(UNDER, 400_000), "the page, on the screen those programs had no part in")
    s.close()
    b.close()
    eventually(lambda: not stack.under_uid(home_uid(stack, OFFLINE_HOME)), "that browser's processes to end")
    ran = as_home(stack, OFFLINE_HOME, f"cat {disk_of(OWNER)}/ran 2>/dev/null; rm -r {work}", "what of them ran")
    expect(ran == "", "none of them ran", ran)

    # What a person installs in the folder comes first in a shell, and never in CYFR's place.
    # The probe starts first, on the image's node, and stays: what is put in the folder below is found after.
    tool = c.mcp(OWNER, "probe", key="installs", home_id=TOOLS_HOME)
    tool.list_tools()
    uid = home_uid(stack, TOOLS_HOME)
    home = f"{home_of(OWNER, TOOLS_HOME)}"
    as_home(stack, TOOLS_HOME,
            f"mkdir -p {home}/.local/bin && for t in node cyfr-stub; do "
            f"printf '#!/bin/sh\\nexit 3\\n' > {home}/.local/bin/$t && chmod 0755 {home}/.local/bin/$t; done",
            "a node and a cyfr-stub put in the folder's .local/bin")
    status, ran = tool.call("run", {"argv": ["sh", "-c", "command -v node; command -v cyfr-stub; "
                                                         "echo $NPM_CONFIG_PREFIX; echo $XDG_BIN_HOME"]})
    found = json.loads(ran["result"]["content"][0]["text"])["stdout"].split()
    expect(found == [f"{home}/.local/bin/node", "/opt/cyfr/bin/cyfr-stub", "/work/.local", "/work/.local/bin"],
           "a shell in the folder finds the person's node first and CYFR's own stub, and npm installs in the "
           "person's /work",
           found)
    c.close(OWNER, tool.session)
    eventually(lambda: not stack.under_uid(uid), "the folder's processes to end")


# A page that draws two words of each of Chinese (Han), Japanese (kana) and Korean (Hangul) and a pair of a code point
# no font has, and titles itself with whether each script's two words drew differently from each other and from that
# pair: a script with no font draws each of its characters as the same missing-glyph box.
CJK_PAGE = r"""<title>cjk</title><script>
const draw = text => { const c = document.createElement('canvas'); c.width = 160; c.height = 48;
  const x = c.getContext('2d'); x.font = '32px sans-serif'; x.textBaseline = 'top'; x.fillText(text, 0, 0); return c.toDataURL() };
const missing = draw('\u{10FFFD}\u{10FFFD}');
const words = {chinese: ['\u6c49\u5b57', '\u4e2d\u6587'], japanese: ['\u3072\u3089', '\u30ab\u30ca'],
  korean: ['\ud55c\uae00', '\uae00\uc790']};
document.title = 'cjk ' + JSON.stringify(Object.fromEntries(Object.entries(words).map(([script, [a, b]]) => {
  const one = draw(a), other = draw(b); return [script, one !== other && one !== missing && other !== missing] })));
</script>"""


# A page that sets a cookie that lasts a day, as a site's sign-in does, and one that titles itself with the cookies
# its origin holds.
SET_COOKIE_PAGE = ("<title>setting</title><script>document.cookie = 'cyfr=kept; Max-Age=86400; Path=/; Secure';"
                   " document.title = 'cookie ' + document.cookie</script>")
COOKIE_PAGE = "<title>reading</title><script>document.title = 'cookie ' + (document.cookie || 'none')</script>"
# A page that signs a person in both ways sites do, a cookie that lasts a day and a token in a database, and fills a
# cache of its own as a site's worker does; and one that titles itself with what its origin holds of the three. The
# guard holds a kept uid off the box's own addresses and every private one, so no site of the suite's own can stand in
# the stack: the pages are put, under the reserved origin.
STORE = """<script>const store = (mode, act) => new Promise((done, fail) => { const o = indexedDB.open('auth', 1);
o.onupgradeneeded = () => o.result.createObjectStore('held'); o.onerror = fail;
o.onsuccess = () => { const q = act(o.result.transaction('held', mode).objectStore('held')); q.onsuccess = () => done(q.result) } });
"""
SIGNING_IN_PAGE = "<title>setting</title>" + STORE + """(async () => {
document.cookie = 'cyfr=kept; Max-Age=86400; Path=/; Secure'; await store('readwrite', s => s.put('ann', 'token'));
await (await caches.open('v1')).put('/app', new Response(new Uint8Array(20e6))); document.title = 'signed in' })()</script>"""
SIGNED_IN_PAGE = "<title>reading</title>" + STORE + """(async () => {
const token = await store('readonly', s => s.get('token'));
const app = await (await caches.open('v1')).match('/app');
document.title = 'holds ' + [document.cookie || 'none', token || 'none', app ? (await app.blob()).size : 0].join(' ') })()</script>"""


def kept_sign_ins(stack, c):
    """What a page set three seconds before the browser's session ended is there when the browser starts again, a cookie,
    a database and a cache the page filled, as a sign-in made just before the end is kept: the end lets the driver close
    Chrome, which writes the cookie to its profile, where Chrome by itself writes it only within about 30 s. The session
    ends here with nothing said to the driver first, the least time it is given. What Chrome keeps for itself is gone
    once a browser was told to end."""
    ids = iter(range(1, 400))
    first = Host(stack, c, COOKIE_HOME)
    expect("error" not in first.hello(), "a browser in a home of its own says hello")
    first.close()
    fresh = home_bytes(stack, COOKIE_HOME)
    second = Host(stack, c, COOKIE_HOME)
    expect("error" not in second.hello(), "the browser starts again in the same home")
    ok(second.put_html(next(ids), "thr_cookie", SIGNING_IN_PAGE, "sign-in"), "a page that signs a person in is shown")
    titled(second, "thr_cookie", "signed in", ids, [])
    time.sleep(3)  # sleep-ok: the session ends seconds after the cookie is set, before Chrome writes it by itself
    used = home_bytes(stack, COOKIE_HOME)
    second.drop()
    third = Host(stack, c, COOKIE_HOME)
    expect("error" not in third.hello(), "the browser starts once more")
    ok(third.put_html(next(ids), "thr_cookie", SIGNED_IN_PAGE, "signed-in"), "a page of the same origin is shown")
    held = titled(third, "thr_cookie", "holds ", ids, [])
    expect(held == "cyfr=kept ann 20000000", "the browser started again holds the cookie, the database's token and the cache a "
           "page set three seconds before the last session ended", held)
    third.close()
    left = home_bytes(stack, COOKIE_HOME)
    print(f"measure: a home held {fresh / 1e6:.1f} MB after a start with no page, {used / 1e6:.1f} MB with 20 MB a page put in "
          f"its cache and {left / 1e6:.1f} MB once the browser stopped", flush=True)
    names = as_home(stack, COOKIE_HOME, f"cd {home_of(OWNER, COOKIE_HOME)}/chrome && ls . Default", "the profile's folders").split()
    expect("Cookies" in names and not {"Cache", "Code Cache", "GPUCache", "ShaderCache", "GrShaderCache", "Code"} & set(names),
           "a stopped browser's home keeps none of what Chrome makes or fetches again", names)


def put_away_and_back(stack, c):
    """A thread's window put away and made again of the tabs it was told with, in order and the same one in front, with a
    sign-in made just before still held: while Chrome runs on, and once it was told to end the moment the window was
    away. A page made again without its files says it is not loaded."""
    ids = iter(range(1, 400))
    page, beside = RESERVED + root_of("signed-in"), ["https://example.com/?first", "https://example.com/?second"]
    whose = [("aqua", page), ("person", beside[0]), ("page", beside[1])]
    tabs = {"tabs": [{"url": url, "by": by} for by, url in whose], "front": 1}

    def back(host, what):
        started = time.monotonic()
        host.restore(next(ids), "thr_away", tabs, SIGNED_IN_PAGE)
        stood = time.monotonic() - started
        held = titled(host, "thr_away", "holds ", ids, [])
        expect(held.startswith("cyfr=kept ann "), f"a sign-in is held in a window put away and made again {what}", held)
        read = time.monotonic() - started
        host.quiet(2, lambda m: False)  # the tabs are told a moment after they changed
        told = host.told("tabs", "thr_away")
        expect({k: told[k] for k in tabs} == tabs, f"made again {what} it holds its tabs, in order and the same one in front", told)
        return stood, read

    first = Host(stack, c, AWAY_HOME)
    expect("error" not in first.hello(), "a browser in a home of its own says hello")
    ok(first.put_html(next(ids), "thr_other", ONE_PAGE), "another thread's window stands")
    ok(first.put_html(next(ids), "thr_away", SIGNING_IN_PAGE, "signed-in"), "a page that signs a person in is shown")
    titled(first, "thr_away", "signed in", ids, [])
    first.put_away(next(ids), "thr_away")
    stood, held = back(first, "while Chrome runs")
    told = first.put_away(next(ids), "thr_away")
    expect({k: told[k] for k in tabs} == tabs, "put away again, it tells the same tabs", told)
    print(f"measure: a window of three tabs made again with Chrome running stood in {stood:.2f} s, its page read in {held:.2f} s",
          flush=True)

    # ————— a link that opens a tab —————
    ok(first.put_html(next(ids), "thr_link", '<title>Links</title><a href="https://example.com/?linked" target="_blank">On</a>', "links"),
       "a page with a link to a new tab is put")
    ref = ref_of(ok(first.ask(next(ids), "thr_link", "read"), "it is read")["text"], "link", "On")
    ok(first.ask(next(ids), "thr_link", "click", {"ref": ref}), "Aqua clicks the link")
    first.quiet(2, lambda m: False)  # the tabs are told a moment after they changed
    told = first.told("tabs", "thr_link")
    expect(told["tabs"] == [{"url": RESERVED + root_of("links"), "by": "aqua"}, {"url": "https://example.com/?linked", "by": "page"}],
           "a link to a new tab opens it, at once, beside the page it is on", told)

    # ————— signed in afresh, and Chrome ended at once —————
    ok(first.put_html(next(ids), "thr_away", SIGNING_IN_PAGE.replace("kept", "late"), "signed-in"), "the person signs in again")
    titled(first, "thr_away", "signed in", ids, [])
    first.put_away(next(ids), "thr_away")
    took = first.close()
    started = time.monotonic()
    second = Host(stack, c, AWAY_HOME)
    expect("error" not in second.hello(), "the browser starts again")
    second.restore(next(ids), "thr_away", tabs, SIGNED_IN_PAGE)
    stood = time.monotonic() - started
    held = titled(second, "thr_away", "holds ", ids, [])
    expect(held.startswith("cyfr=late ann "), "a sign-in made just before Chrome was told to end is held", held)
    print(f"measure: Chrome told to end was gone in {took:.2f} s; started again, the window's three tabs stood in {stood:.2f} s",
          flush=True)
    second.put_away(next(ids), "thr_away")
    second.restore(next(ids), "thr_away", tabs)
    eventually(lambda: ok(second.ask(next(ids), "thr_away", "read"), "the page is read")["title"] == NOT_LOADED,
               "a page made again without its files to say it is not loaded")
    second.close()


def a_persons_tabs(stack, c):
    """Tabs a person opened, moved and chose among at the screen come back as they were told when the window was put
    away: every one, the others in their order after Aqua's, and the one in front still in front. Aqua is told that
    the window opened again, and presses nothing in it before it has read the page. It is told that the person's tab is
    in front, and goes on from its address in its own, that tab left as it stands."""
    p = Host(stack, c, AWAY_HOME)
    expect("error" not in p.hello(), "a session whose person opens tabs says hello")
    ids = iter(range(1, 400))
    ok(p.put_html(next(ids), "thr_tabs", WIDGETS_PAGE, "widgets"), "a page is put")
    s = Screen(p, next(ids), "thr_tabs")
    ground_of(s)
    aqua = {"url": RESERVED + root_of("widgets"), "by": "aqua"}

    def told(tabs, front, what):
        eventually(lambda: (s.rest(0.3), {k: (p.told("tabs", "thr_tabs") or {}).get(k) for k in ("tabs", "front")}
                            == {"tabs": tabs, "front": front})[1], f"{what} to be told: {p.told('tabs', 'thr_tabs')}")

    def goes(address):
        s.press(CTRL, "l")
        s.rest(0.3)  # the address bar has the keyboard a moment after its key
        s.paste(address)
        s.rest(0.3)
        s.press(ENTER)

    def opens(address):
        s.press(CTRL, "t")
        s.rest(0.5)
        goes(address)
        return {"url": address, "by": "person"}

    one = opens("https://example.com/?one")
    told([aqua, one], 1, "a tab the person opens")
    opens("https://example.com/long?" + "q" * 5000)
    long = {"url": "https://example.com/long", "by": "person"}
    told([aqua, one, long], 2, "a tab of an address too long to keep, without its query")
    goes("https://example.com/?moved")
    long = {"url": "https://example.com/?moved", "by": "person"}
    told([aqua, one, long], 2, "an address that alone changed")
    for _ in range(2):
        s.press(CTRL, SHIFT, PAGE_UP)
        s.rest(0.3)
    s.press(CTRL, "3")
    s.rest(1)
    away = p.put_away(next(ids), "thr_tabs")
    expect({k: away[k] for k in ("tabs", "front")} == {"tabs": [long, aqua, one], "front": 2},
           "put away, the tabs are told as the person moved them, with the one they chose in front", away)
    eventually(lambda: (p.read(200), s.ended)[1], "the view of a window put away to end")
    p.screens.clear()
    p.restore(next(ids), "thr_tabs", away, WIDGETS_PAGE)
    p.quiet(2, lambda m: False)  # the tabs are told a moment after they changed
    back = p.told("tabs", "thr_tabs")
    expect({k: back[k] for k in ("tabs", "front")} == {"tabs": [aqua, long, one], "front": 2},
           "made again it holds every tab, Aqua's first, the others in their order and the same one in front", back)
    refused(p.ask(next(ids), "thr_tabs", "key", {"key": "Tab"}), "unseen", "Aqua presses nothing on a page it has not read")
    read = ok(p.ask(next(ids), "thr_tabs", "read"), "Aqua reads the page")
    expect(read["title"] == "widgets" and "opened again" in read["note"], "and is told the window opened again", read)
    expect("note" not in ok(p.ask(next(ids), "thr_tabs", "key", {"key": "Tab"}), "then it presses"), "which it is told no more")

    # ————— Aqua goes on from the tab the person left in front, in its own —————
    read = ok(p.ask(next(ids), "thr_tabs", "read"), "Aqua reads its own tab behind the person's")
    expect(read["title"] == "widgets" and "Another tab" in read["note"] and "example.com" not in json.dumps(read),
           "and is told that another is in front, and nothing of it", read)
    at = ok(p.ask(next(ids), "thr_tabs", "front"), "Aqua goes on from the tab in front")
    expect(at["url"] == one["url"] and at["title"] == "Example Domain", "at the address the person left it on", at)
    read = ok(p.ask(next(ids), "thr_tabs", "read"), "Aqua reads it")
    ok(p.ask(next(ids), "thr_tabs", "click", {"ref": re.search(r"\[(\d+)\] link", read["text"])[1]}), "Aqua clicks a link there")
    p.quiet(2, lambda m: False)  # the tabs are told a moment after they changed
    now = p.told("tabs", "thr_tabs")
    expect(now["tabs"][0]["by"] == "aqua" and now["tabs"][0]["url"] != one["url"] and now["tabs"][1:] == [long, one]
           and now["front"] == 2, "which Aqua's own tab follows, the person's as they left it", now)
    p.close()


def its_own_thread_only(stack, c):
    """A view shows its own thread's windows and nothing else: it ends as the last of them closes, with others' standing
    behind, and what the person typed there on is in none of theirs. A window of the thread's own that closes leaves
    the view and the keyboard on the next of the thread's. What another thread's page asks for stays that thread's."""
    p = Host(stack, c, AWAY_HOME)
    expect("error" not in p.hello(), "a session of two threads says hello")
    ids = iter(range(1, 800))
    ok(p.put_html(next(ids), "thr_next", UNDER_PAGE, "under"), "another thread's page stands")
    leaked = []
    for closes in ((CTRL, "w"), (CTRL, SHIFT, "W")) * 4:
        ok(p.put_html(next(ids), "thr_next", UNDER_PAGE, "under"), "another thread's page is put afresh")
        ok(p.put_html(next(ids), "thr_mine", WIDGETS_PAGE, "widgets"), "the page a person watches is put")
        s = Screen(p, next(ids), "thr_mine")
        ground_of(s)
        s.press(CTRL, "n")
        s.until(lambda: s.spot(GROUND) is None, "a window the person opens, over the page")
        s.press(*closes)
        s.until(lambda: s.shows(GROUND, 400_000), "the page again, the person's window gone")
        expect(not s.ended and not s.covers(UNDER), "a view goes on while its thread has a window")
        p.inbox = [m for m in p.inbox if m["t"] != "windows"]
        s.press(*closes)
        p.meanwhile = lambda: s.ended or s.type("secret")
        deadline = time.monotonic() + 3
        while not s.ended and time.monotonic() < deadline:
            p.read(20)
        p.meanwhile = None
        expect(s.ended and p.told("windows")["names"] == ["thr_next"],
               "the view ends with its thread's last window, which the host is told is gone", [s.ended, p.told("windows")])
        p.screens.clear()
        text = ok(p.ask(next(ids), "thr_next", "read"), "the other thread's page is read")["text"]
        leaked += re.findall(r'"Note" = "([^"]*)"', text)
        refused(p.ask(next(ids), "thr_mine", "read"), "no_window", "the closed window has no page to read")
    expect(leaked == [], "nothing the person typed on as each closed is in the other thread's page", leaked)

    # ————— a tab or a window a page nobody watches asks for —————
    ok(p.put_html(next(ids), "thr_mine", WIDGETS_PAGE, "widgets"), "the page a person watches is put")
    ok(p.put_html(next(ids), "thr_next", ASKING_PAGE, "asking"), "another thread's page, which asks for tabs and windows, is put")
    s = Screen(p, next(ids), "thr_mine")
    ground_of(s)
    whole = s.covers(GROUND)

    def told(win):
        return [t["url"] for t in p.told("tabs", win)["tabs"]]

    def stays(what):
        expect(s.covers(GROUND) == whole and told("thr_mine") == [RESERVED + root_of("widgets")],
               f"{what} is neither over the page the person watches nor among its thread's tabs", [s.covers(GROUND), whole, told("thr_mine")])

    for where in ("Page", "Frame"):
        ok(p.ask(next(ids), "thr_next", "click", {"ref": buttons(p, ids, "thr_next", where)[0]}), f"Aqua's keys go to the {where.lower()}")
        for key, how in (("ArrowDown", "ctrl"), ("ArrowUp", "shift")):
            ok(p.ask(next(ids), "thr_next", "key", {"key": key}), "Aqua presses a key there")
            s.rest(1.2)  # the tabs are told a moment after they changed
            stays(f"what the {where.lower()} asked for as a press with {how} does")
    beside = [RESERVED + root_of("asking"), "https://example.com/?page-ctrl0", "https://example.com/?frame-ctrl0"]
    expect(sorted(told("thr_next")) == sorted(beside), "the tabs are of the thread whose page asked for them", told("thr_next"))

    # A frame in a tab that page opened, pressed by the person just before they look at the other thread again.
    ok(p.ask(next(ids), "thr_next", "click", {"ref": buttons(p, ids, "thr_next", "Tab")[0]}), "Aqua has the page open a tab")
    s.close()
    s = Screen(p, next(ids), "thr_next")
    for _ in range(2):  # the windows asked for came up with their thread
        expect(not s.covers(UNDER), "a window the page asked for is over it, for who watches that thread")
        s.press(CTRL, "w")
        s.rest(0.7)
    stand = sorted(p.told("windows")["names"])
    expect(s.covers(UNDER) and stand == ["thr_mine", "thr_next"], "each key that closed one reached that thread's next window, and no other's", stand)
    for _ in range(5):
        if s.covers(OPENED) < 400_000:
            s.press(CTRL, PAGE_DOWN)
            s.rest(0.5)
    expect(s.covers(OPENED) > 400_000, "the tab that page opened is on the screen", s.covers(OPENED))
    left, top, *_ = s.spot(OPENED)
    s.click(left + 450, top + 150)
    s.rest(0.3)
    s.close()
    s = Screen(p, next(ids), "thr_mine")
    ground_of(s)
    s.rest(3.5)
    stays("what a frame in a tab of the other thread's asked for after the person had left it")

    # ————— more windows than may stand, each with a way back to its page —————
    back, = buttons(p, ids, "thr_next", "Back")
    for _ in range(13):
        ok(p.ask(next(ids), "thr_next", "click", {"ref": back}), "Aqua has the page open one more window")
        s.rest(0.1)
        stays("a window past those that may stand")
    s.close()

    # ————— a person's own press with a key held —————
    ok(p.put_html(next(ids), "thr_mine", LINK_PAGE, "link"), "a page that is a link is put in the watched thread")
    s = Screen(p, next(ids), "thr_mine")
    x, y = ground_of(s)
    page, link = RESERVED + root_of("link"), "https://example.com/?link"
    s.click(x + 600, y + 400, CTRL)
    eventually(lambda: (s.rest(0.2), told("thr_mine") == [page, link])[1], "the tab a person's press with Ctrl opened, in the thread they watch")
    expect(s.shows(GROUND, 900_000), "the page they pressed stays in front of it")
    s.click(x + 600, y + 400, SHIFT)
    s.until(lambda: not s.covers(GROUND), "the window a person's press with Shift opened, over the page")
    s.press(CTRL, "w")
    s.until(lambda: s.shows(GROUND, 900_000), "the page, once their keys closed that window")
    expect(told("thr_mine") == [page, link], "what they typed reached that window alone", told("thr_mine"))
    p.close()


def a_torn_off_tab(stack, c):
    p = Host(stack, c, AWAY_HOME)
    expect("error" not in p.hello(), "a session whose person tears off a tab says hello")
    ids = iter(range(1, 400))
    ok(p.put_html(next(ids), "thr_torn", WIDGETS_PAGE, "widgets"), "the page to tear off is put")
    s = Screen(p, next(ids), "thr_torn")
    ground_of(s)
    s.press(CTRL, "t")
    s.until(lambda: not s.covers(GROUND), "a second tab in front of the page")
    s.press(CTRL, "1")
    ground_of(s)

    for down, x, y in ((0, 90, 18), (1, 90, 18), (1, 180, 21), (1, 300, 120), (1, 450, 290), (0, 450, 290)):
        s.send(struct.pack(">BBHH", 5, down, x, y))
        s.rest(0.15)
    left, top = ground_of(s)
    # If the tab was left in the old window, Ctrl+2 would show its second tab.
    s.press(CTRL, "2")
    s.click(left + 100, top + 415)
    s.type("detached")
    eventually(lambda: (s.rest(0.1), titled(p, "thr_torn", "holds ", ids, []) == "detached")[1],
               "what the person types to reach the tab in its own window")
    p.close()


def a_background_video_pip(stack, c):
    p = Host(stack, c, AWAY_HOME)
    expect("error" not in p.hello(), "a session with two threads and a video says hello")
    ids = iter(range(1, 400))
    video = """<title>video</title><button>Open video PiP</button><video hidden muted></video>
<script>
  const canvas = document.createElement('canvas');
  canvas.width = 320;
  canvas.height = 180;
  const paint = canvas.getContext('2d');
  const video = document.querySelector('video');
  const report = () => document.title = 'PiP ' + (!document.pictureInPictureElement ? 'closed' :
      video.paused ? 'paused' : 'playing');
  video.addEventListener('pause', report);
  video.addEventListener('leavepictureinpicture', report);
  document.querySelector('button').onclick = async () => {
    video.srcObject = canvas.captureStream(30);
    paint.fillStyle = '#00ff00';
    setInterval(() => paint.fillRect(0, 0, 320, 180), 40);
    await video.play();
    navigator.mediaSession.setActionHandler('play', () => video.play());
    navigator.mediaSession.setActionHandler('pause', () => video.pause());
    await video.requestPictureInPicture();
    report();
  };
</script>"""
    ok(p.put_html(next(ids), "thr_video", video, "video"), "the other thread has a video")
    own = Screen(p, next(ids), "thr_video")
    own.close()
    ok(p.put_html(next(ids), "thr_mine", WIDGETS_PAGE, "widgets"), "the person watches a page of their own")
    s = Screen(p, next(ids), "thr_mine")
    left, top = ground_of(s)
    s.click(left + 100, top + 415)

    def window_list_height(expected=None):
        # FVWM centers its desk's window list. Each entry adds a row over the page's plain background.
        grey = bytes.fromhex("bebebe")
        x, y = s.width // 2, s.height // 2

        def menu_rows():
            rows = []
            for row in range(y - 40, y + 40):
                start = (row * s.width + x - 100) * 3
                if grey in s.pixels[start:start + 600]:
                    rows.append(row)
            return rows

        s.press(ALT, 0xFF09)  # Tab
        s.until(menu_rows, "the watched desk's window list")
        s.rest(0.4)  # the title and the entries can be drawn in separate pictures
        rows = menu_rows()
        height = rows[-1] - rows[0] + 1
        if expected is not None:
            expect(height == expected, "the other thread's video cannot be selected on the watched desk", [expected, height])

        def dismissed():
            if not menu_rows():
                return True
            s.press(ESCAPE)
            s.pump()
            return False

        eventually(dismissed, "the watched page after the window list closes")
        expect(not s.covers("00ff00"), "the video does not appear when the watched desk's window list closes")
        return height

    own_list = window_list_height()
    whole = s.covers(GROUND)

    ref, = buttons(p, ids, "thr_video", "Open video PiP")
    ok(p.ask(next(ids), "thr_video", "click", {"ref": ref}), "Aqua asks for video PiP in the other thread")
    expect(titled(p, "thr_video", "PiP ", ids, [], timeout_s=15) == "playing", "Chromium opens a real Picture-in-Picture window")
    window_list_height(own_list)
    s.type("mine")
    expect(titled(p, "thr_mine", "holds ", ids, [], timeout_s=15) == "mine", "the viewer still types into its own window")
    pictures = s.pictures
    s.send(struct.pack(">BBHHHH", 3, 0, 0, 0, s.width, s.height))
    s.until(lambda: s.pictures > pictures, "a fresh view with the other thread's video playing")
    expect(s.covers(GROUND) >= whole - 512, "the other thread's video does not cover the watched page", [whole, s.covers(GROUND)])

    s.press(CTRL, "w")
    p.meanwhile = lambda: s.ended or s.press(" ")
    eventually(lambda: (p.read(100), s.ended)[1], "the retiring view to end")
    p.meanwhile = None
    expect(titled(p, "thr_video", "PiP ", ids, [], timeout_s=15) == "playing",
           "keys queued as the watched thread closes do not pause the other thread's video")
    own = Screen(p, next(ids), "thr_video")
    expect(titled(p, "thr_video", "PiP ", ids, [], timeout_s=15) == "playing",
           "the person can turn to the video page while its PiP session stands")
    own.close()
    p.close()


def ended_before_ready(stack, c):
    """A driver asked to end before its hello, while its Chrome starts, ends as one asked later does: it says hello
    once Chrome answers, then closes Chrome and says bye, and exits 0. Its end is taken before it announces it is
    ready, so a TERM that comes then, or just after the hello, is never the default end. The TERM is sent from the
    box the moment Chrome's first process runs. The case relies on the driver's wait on Chrome's first answer
    taking far longer than the signal does, so that the TERM lands before the hello; nothing holds that answer.

    The watcher that sends it runs as root in the box, never as the home's uid: a kept session's end retires the
    uid, which kills every process of it, so a watcher or a read of the uid's would be killed with the session it
    watches. It starts once no process of the first session is seen under the uid any more."""
    made = Host(stack, c, TERM_HOME)
    expect("error" not in made.hello(), "a home for a driver asked to end early is made")
    uid = home_uid(stack, TERM_HOME)
    expect(stack.under_uid(uid), "the first session's processes are seen under the home's uid", uid)
    made.close()
    eventually(lambda: not stack.under_uid(uid), "the first session's processes to end")
    watcher = subprocess.Popen(
        ["docker", "exec", "-u", "0", stack.container, "timeout", "60", "sh", "-c",
         f"until pgrep -u {uid} -f '^{CHROMIUM}' >/dev/null; do :; done; "
         f"kill -TERM $(pgrep -u {uid} -x cyfr-browser) && echo sent"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    early = Host(stack, c, TERM_HOME)
    hello = early.hello()
    expect("error" not in hello, "a driver asked to end as Chrome starts still says hello once Chrome answers", hello)
    try:
        sent = watcher.communicate(timeout=60)[0]
    except subprocess.TimeoutExpired:
        watcher.kill()
        sent = watcher.communicate()[0]
    expect(watcher.returncode == 0 and sent == "sent\n", "the TERM was sent to the driver as its Chrome started",
           [watcher.returncode, sent])
    early.take(lambda m: m["t"] == "bye", "the bye of a driver asked to end before its hello")
    eventually(lambda: (early.read(1_000), not early.running)[1], "the driver to end")
    expect(early.exit_code == 0, "a driver asked to end before its hello exits 0", early.exit_code)


def first_start(stack, c):
    """The browser's first start names itself as Chromium does, shows its page on a person's screen, and loads a
    public page."""
    b = Host(stack, c, BROWSER_HOME)
    hello = b.hello()
    expect("error" not in hello, "the browser's first start says hello", hello)
    ids, seen = iter(range(2, 100)), []
    ok(b.put_html(next(ids), "thr_first", "<script>document.title = 'agent ' + navigator.userAgent</script>", "agent"),
       "a page that reads the User-Agent is shown")
    agent, _version = own_agent(stack.image)
    expect(titled(b, "thr_first", "agent ", ids, seen) == agent,
           "the page reads navigator.userAgent as Chromium's own", agent)
    ok(b.put_html(next(ids), "thr_first", UNDER_PAGE), "a page of one colour is shown")
    s = Screen(b, next(ids), "thr_first")
    s.until(lambda: s.shows(UNDER, 400_000), "the page")
    s.close()
    opened = ok(b.ask(1, "thr_first", "open", {"url": "https://example.com/"}), "a public page opens")
    expect(opened == {"url": "https://example.com/", "title": "Example Domain"}, "it loads, with its address and title",
           opened)
    b.close()


def reaches_nothing(stack, c):
    """Chrome reaches nothing by itself, as its own network log says: over a start with nothing asked of it, and,
    beside it in another home, over one that shows a put page, on whose screen a person types and opens a new tab."""
    def logged(home):
        path = f"{home_of(OWNER, home)}/netlog.json"
        host = Host(stack, c, home, ["--net-log", path])
        expect("error" not in host.hello(), f"a start in {home} that logs Chrome's network says hello")
        return host, path

    asked, asked_log = logged(WATCHED_HOME)
    ok(asked.put_html(1, "thr_quiet", WIDGETS_PAGE, "widgets"), "a page is put")
    s = Screen(asked, 2, "thr_quiet")
    x, y = ground_of(s)
    s.click(x + 400, y + 415)
    s.type("The mill keps its recrds")
    ids = iter(range(3, 90))
    eventually(lambda: titled(asked, "thr_quiet", "holds ", ids, []).endswith("recrds"), "what a person types in it")
    s.press(CTRL, "t")
    s.until(lambda: s.spot(GROUND) is None, "a new tab over the page")
    idle, idle_log = logged(BROWSER_HOME)
    until = time.monotonic() + QUIET_S
    while time.monotonic() < until:
        s.rest(1)
        idle.read(100)
    s.close()
    for host, home, path, what in ((idle, BROWSER_HOME, idle_log, "with nothing asked"),
                                   (asked, WATCHED_HOME, asked_log, "with a page put, its screen shown and a person's new tab")):
        host.close()
        eventually(lambda: not stack.under_uid(home_uid(stack, home)) or home == BROWSER_HOME,
                   "that session's processes to end")
        text = as_home(stack, home, f"cat {path}", "Chrome's network log")
        as_home(stack, home, f"rm {path}", "the network log removed")
        leaving = net_log_leaving(text)
        expect(leaving == [], f"over {QUIET_S} s {what}, Chrome reaches nothing by itself", leaving)
        print(f"measure: Chrome's network log over {QUIET_S} s {what}: no request", flush=True)


def main():
    args = sys.argv[1:]
    only_first_start = args[:1] == ["--first-start"]
    if only_first_start:
        args = args[1:]
    if len(args) != 1:
        sys.exit("usage: browser.py [--first-start] IMAGE")
    require_docker()
    stack = Stack("locus-backends-browser", args[0])
    try:
        stack.up()
        c = stack.controller()
        expect(c.hello()[0] == 200, "the service is greeted")
        status, answer, _ = c.sync(OWNER, PROGRAMS)
        expect(status == 200, "an owner of the browser and a probe, both kept, is synced", answer)
        _renewed[0] = time.monotonic()
        # ————— the browser in the image, and a person's tools first —————
        in_image(stack, c)
        if only_first_start:
            if os.environ.get("CYFR_TEST_OFFLINE") == "1":
                print("skip: an open of a public page needs the public network (CYFR_TEST_OFFLINE=1)", flush=True)
            else:
                first_start(stack, c)
            return

        kept_sign_ins(stack, c)
        put_away_and_back(stack, c)
        a_persons_tabs(stack, c)
        a_torn_off_tab(stack, c)
        its_own_thread_only(stack, c)
        a_background_video_pip(stack, c)
        ended_before_ready(stack, c)

        # ————— the first exchange —————
        b = Host(stack, c, BROWSER_HOME)
        hello = b.hello()
        expect(hello == {"t": "hello", "v": 1, "chunk": 49152, "keep_ms": 120000},
               "the driver says hello once Chrome answers, with its chunk and keep", hello)
        html = megabyte_page()
        started = time.monotonic()
        shown = ok(b.put_html(1, "thr_big", html, "long"), "a page of about a megabyte of html is put")
        page_s = time.monotonic() - started
        expect(shown == {"url": RESERVED + root_of("long"), "title": "A long page"},
               "the page answers its address under the reserved origin and its title", shown)
        started = time.monotonic()
        b.send({"t": "req", "id": 2, "win": "thr_big", "op": "read", "args": {}})
        answer, reference, frames = b.response(2)
        read_s = time.monotonic() - started
        text = ok(answer, "the megabyte read answers")["text"]
        of = -(-len(reference) // hello["chunk"])
        expect(len(text.encode()) > 1_000_000 and frames == of > 1
               and "Paragraph 00000:" in text and "Paragraph 11999:" in text,
               "a read of over a megabyte arrives whole in numbered chunks, each acknowledged",
               [len(text), frames, of])
        print(f"measure: a page of {len(html)} bytes of html took {page_s:.2f} s; its read, {len(reference)} bytes "
              f"of response text, took {read_s:.2f} s in {frames} frames", flush=True)

        # ————— no acknowledgement, no more output —————
        b.send({"t": "req", "id": 3, "win": "thr_big", "op": "read", "args": {}})
        first = b.take(lambda m: m["t"] == "res" and m["id"] == 3, "the first chunk of an unacknowledged read")
        held = time.monotonic() + 4
        while time.monotonic() < held:
            b.read(1_000)
        expect(first["seq"] == 0 and not [m for m in b.inbox if m["t"] == "res"],
               "with the host not acknowledging, the driver's output stops after the one chunk", b.inbox)
        b.inbox.insert(0, first)
        answer, text3, _frames = b.response(3)
        expect(text3 == reference, "acknowledged, the response arrives whole: nothing was lost")

        # ————— a forced tail —————
        # The host acknowledges every chunk but the last blindly, so the
        # driver pours the response out; the ack of the last chunk is the
        # host's word that it holds the response whole, after which the
        # driver drops it, so a host that has read nothing never sends it.
        b.send({"t": "req", "id": 4, "win": "thr_big", "op": "read", "args": {}})
        poured = bytearray()
        eventually(lambda: poured.extend(b.raw()) or b'{"t":"res","id":4,"seq":0,' in poured,
                   "the first chunk of the read poured out", 60)
        b.write(b"".join(encode(wire({"t": "ack", "id": 4, "seq": seq})) for seq in range(of - 1)))
        eventually(lambda: not poured.extend(more := b.raw(2_000)) and not more,
                   "the driver to stop pouring the response out", 60)
        tail = bytes(poured[-TAIL_BYTES:])
        taken = [json.loads(body) for body in Reader(MAX_TO_HOST).feed(tail)]
        seqs = [m["seq"] for m in taken if m["t"] == "res" and m["id"] == 4]
        # A body holds no 0x1E, so each START in the tail begins a frame: the
        # host takes exactly the frames that begin there, and not the one cut
        # before the first of them.
        expect(len(poured) > TAIL_BYTES and len(taken) == len(seqs) == tail.count(START)
               and seqs == list(range(of - len(seqs), of)) and 0 < len(seqs) < of,
               "of the poured response's last 256 KiB the host takes the frames whole there and no cut one",
               [len(poured), seqs, of, tail.find(START)])
        held = {m["seq"]: base64.b64decode(m["part"], validate=True) for m in taken}
        lacking = min(set(range(of)) - set(held))
        b.send({"t": "again", "id": 4, "seq": lacking})
        answer, text4, _frames = b.response(4, held)
        expect(lacking == 0 and text4 == reference, "asked again from the first chunk it lacks, the host gets it whole")

        # ————— each operation —————
        refused(b.ask(10, "thr_ops", "read"), "no_window", "a read before any page has no window")
        refused(b.ask(11, "thr_ops", "open", {"url": "file:///etc/passwd"}), "bad_url", "an open of a file is refused")
        refused(b.ask(12, "thr_ops", "open", {"url": "http://169.254.169.254/"}), "unreachable",
                "an open of an address the guard refuses answers that the page could not be loaded")
        # An open that fails leaves no window of its own, so the host's
        # count of the windows that showed a page counts every one standing.
        for n in range(5):
            refused(b.ask(30 + n, f"thr_fail{n}", "open", {"url": "http://169.254.169.254/"}), "unreachable",
                    f"a failed open in window thr_fail{n} answers that the page could not be loaded")
        for n in range(5):
            refused(b.ask(35 + n, f"thr_fail{n}", "read"), "no_window", f"the failed open left no window thr_fail{n}")
        if os.environ.get("CYFR_TEST_OFFLINE") == "1":
            print("skip: an open of a public page needs the public network (CYFR_TEST_OFFLINE=1)", flush=True)
        else:
            opened = ok(b.ask(13, "thr_ops", "open", {"url": "https://example.com/"}), "a public page opens")
            expect(opened == {"url": "https://example.com/", "title": "Example Domain"},
                   "the open answers once the page has loaded, with its address and title", opened)
        shown = ok(b.put_html(14, "thr_ops", PROBE_PAGE), "a page Aqua wrote is shown")
        expect(shown["title"] == "Probe page", "it answers its title", shown)
        text = ok(b.ask(15, "thr_ops", "read"), "the page is read")["text"]
        expect('heading "Before"' in text, "the read has the page's heading", text)
        button, field = ref_of(text, "button", "Change"), ref_of(text, "textbox", "Name")
        clicked = ok(b.ask(16, "thr_ops", "click", {"ref": button}), "the button is clicked")
        expect(clicked["title"] == "Probe page", "a click answers where the window is", clicked)
        text = ok(b.ask(17, "thr_ops", "read"), "the page is read again")["text"]
        expect('heading "After"' in text, "the next read sees what the click changed", text)
        expect(ok(b.ask(18, "thr_ops", "type", {"ref": field, "text": "hello"}), "text is typed") == {},
               "a type answers nothing more")
        expect(ok(b.ask(19, "thr_ops", "key", {"key": "Backspace"}), "a key is pressed") == {},
               "a key answers nothing more")
        text = ok(b.ask(20, "thr_ops", "read"), "the page is read a third time")["text"]
        expect(f'[{field}] textbox "Name" = "hell"' in text, "the typed text and the key reached the field", text)
        refused(b.ask(21, "thr_ops", "key", {"key": "F13"}), "bad_key", "a key the browser does not press is refused")
        refused(b.ask(22, "thr_ops", "click", {"ref": "999999"}), "bad_ref", "a ref no node has is refused")
        refused(b.ask(23, "thr_ops", "dance"), "bad_request", "an operation the browser does not do is refused")
        shot = ok(b.ask(24, "thr_ops", "screenshot"), "a screenshot is taken")
        expect(png_size(base64.b64decode(shot["png"], validate=True)) == (shot["width"], shot["height"])
               and shot["width"] == 1281, "the screenshot is a PNG of the window's size, a pixel past the screen's", [shot["width"], shot["height"]])
        expect(ok(b.ask(25, "thr_ops", "close"), "the window is closed") == {"closed": True}, "close answers it closed")
        expect(ok(b.ask(26, "thr_ops", "close"), "a closed window is closed again") == {"closed": False},
               "closing it again answers there was none")
        refused(b.ask(27, "thr_ops", "read"), "no_window", "a closed window has no page to read")

        # ————— what the box holds —————
        processes = [p for p in stack.processes() if is_chrome(p["cmd"])]
        uid = processes[0]["uids"][0]
        driver = next(p["pid"] for p in stack.under_uid(uid) if p["cmd"].startswith("cyfr-browser"))
        expect(KEPT_FIRST <= uid <= KEPT_LAST and all(p["uids"] == [uid] * 4 for p in processes),
               "every Chrome process runs under the browser's kept uid", processes)
        main_chrome = next(p for p in processes if "--type=" not in p["cmd"])
        expect("--remote-debugging-pipe" in main_chrome["cmd"] and "--remote-debugging-port" not in main_chrome["cmd"]
               and f"--user-data-dir={home_of(OWNER, BROWSER_HOME)}/chrome" in main_chrome["cmd"],
               "Chrome runs on its debugging pipe with its profile in the kept home, and no debugging port",
               main_chrome["cmd"])
        profile = f"{home_of(OWNER, BROWSER_HOME)}/chrome"
        found = imagesuite.read_word(stack.exec(f"test -d {profile}/Default && echo present || echo absent",
                                                user=str(uid)), ("present", "absent"), "the profile")
        expect(found == "present", "the browser's uid holds Chrome's profile in its kept home")
        other = c.mcp(OWNER, "probe", key="other", home_id=OTHER_HOME)
        status, whoami = other.call("whoami", {})
        other_uid = json.loads(whoami["result"]["content"][0]["text"])["uid"]
        expect(other_uid == uid, "the person's other kept program runs under their disk's one uid", [uid, other_uid])
        for path in [profile, f"{profile}/Default/Cookies", f"{home_of(OWNER, BROWSER_HOME)}"]:
            status, answer = other.call("read_path", {"path": path})
            read = answer["result"]["content"][0]["text"]
            # Another kept home is not in the program's space at all, the same uid's though it is.
            expect('"ok":false' in read and "ENOENT" in read, f"a program in another kept home finds no {path}", read)
        c.close(OWNER, other.session)
        # The service listens in its role's space, and the browser's
        # session in a space of its own: each namespace's own table is read.
        service = next(p["pid"] for p in stack.processes()
                       if p["uids"][0] == ROLE_UID and imagesuite.self_role(p["cmd"], "backends"))
        listening = tcp_listeners(stack, service)
        expect(any(port == PORT for port, _ in listening), "the TCP tables show the service's own listener", listening)
        listening = tcp_listeners(stack, main_chrome["pid"])
        expect(not [port for port, owner in listening if owner == uid],
               "nothing of the browser's uid listens on a TCP port", listening)

        # ————— memory with one, three and four windows —————
        expect(ok(b.ask(99, "thr_big", "close"), "the megabyte page's window is closed") == {"closed": True},
               "the window measured apart from those below is closed")
        for count in (1, 3, 4):
            keep_lease(c)
            for n in range(count):
                ok(b.put_html(100 + count * 10 + n, f"thr_m{n}", article(n)), f"window {n} shows a page")
            time.sleep(2)
            print(f"measure: Chrome with {count} window{'s' if count > 1 else ''} of a realistic page: "
                  f"{memory(stack, uid, driver)}", flush=True)
        # ————— a fifth thread's window, in the place of one put away —————
        before = memory(stack, uid, driver)
        told = b.put_away(199, "thr_m0")
        expect(told["tabs"] == [{"url": RESERVED + root_of("page"), "by": "aqua"}], "a window put away tells its tabs", told)
        time.sleep(2)  # sleep-ok: the closed window's memory is given back a moment after it
        print(f"measure: a window of four put away: from {before} to {memory(stack, uid, driver)}", flush=True)
        ok(b.put_html(200, "thr_m4", ONE_PAGE), "a fifth thread's page is put")
        expect(b.told("windows")["names"] == [f"thr_m{n}" for n in range(1, 5)], "its window stands beside the three left",
               b.told("windows"))
        b.close()
        eventually(lambda: not stack.under_uid(uid), "the browser's processes to end with its session")

        person(stack, c)
        whose_keyboard(stack, c)
        sized(stack, c)
        two_athanors(stack, c)
        pages(stack, c, uid)
        browser_kind(stack, c, uid)

        # ————— a short keep —————
        s = Host(stack, c, BROWSER_HOME, ["--keep-ms", str(SHORT_KEEP_MS)])
        expect(s.hello()["keep_ms"] == SHORT_KEEP_MS, "a driver started with --keep-ms says so")
        s.send_put(1, "thr_short", [("index.html", "text/html", PROBE_PAGE.encode())], root_of("page"))
        first = s.take(lambda m: m["t"] == "res" and m["id"] == 1, "the unacknowledged response")
        s.send({"t": "again", "id": 1, "seq": 0})
        again = s.take(lambda m: m["t"] == "res" and m["id"] == 1, "the response sent again")
        expect(again == first, "again within the keep sends the response again", [first, again])
        time.sleep(SHORT_KEEP_MS / 1000 + 1.5)
        s.send({"t": "again", "id": 1, "seq": 0})
        expect(s.take(lambda m: m["t"] in ("res", "gone"), "the answer to again past the keep") == {"t": "gone", "id": 1},
               "a response asked for again after its keep is gone")
        s.send({"t": "again", "id": 77, "seq": 0})
        expect(s.take(lambda m: m["t"] in ("res", "gone"), "the answer to again for an unknown id") == {"t": "gone", "id": 77},
               "a response the driver never had is gone")
        s.close()
        eventually(lambda: not stack.under_uid(uid), "the short keep's processes to end with its session")

        # ————— a profile with open pages starts empty —————
        # A saved profile that holds a known page, as a crash or its memory bound leaves one: a later start, logging
        # Chrome's network, asks nothing of that page, from the network or its cache, so nothing of the profile's last
        # session is reopened. First a profile the full Chrome made, which main's browser kept, whose session holds
        # the page; then one the browser itself made, ended abruptly with a public page open, whose cache holds it.
        def reopened(home, page):
            """What a start in `home` asks of `page`, read from Chrome's network log over its first seconds."""
            home_owner = home_uid(stack, home)
            restore_log = f"{home_of(OWNER, home)}/restore-netlog.json"
            again = Host(stack, c, home, ["--net-log", restore_log])
            expect("error" not in again.hello(), f"the profile in {home} that holds a page starts")
            time.sleep(5)  # sleep-ok: a reopened page would load within these seconds of the start
            again.close()
            eventually(lambda: not stack.under_uid(home_owner), "the later session's processes to end")
            log_text = as_home(stack, home, f"cat {restore_log}", "the later start's network log")
            as_home(stack, home, f"rm {restore_log}", "the network log removed")
            return [entry for entry in net_log_leaving(log_text) if page in entry[1]]

        made = Host(stack, c, FULL_HOME)
        expect("error" not in made.hello(), "a home for the full Chrome's profile is made")
        made.close()
        eventually(lambda: not stack.under_uid(home_uid(stack, FULL_HOME)), "its first session's processes to end")
        profile_dir = f"{home_of(OWNER, FULL_HOME)}/chrome"
        as_home(stack, FULL_HOME, f"rm -rf {profile_dir} && mkdir {profile_dir} && echo {FULL_CHROME_PROFILE} | "
                                  f"base64 -d | tar xzf - -C {profile_dir}", "the full Chrome's profile put in its home")
        holds = as_home(stack, FULL_HOME, f"grep -a -l -r {FULL_CHROME_PAGE} {profile_dir}/Default/Sessions || true",
                        "the profile's sessions that hold the page").split()
        expect(holds, "the full Chrome's profile holds the page in its session", holds)
        # Beside it, what the driver's fetch wrote before the image carried the browser: the fetched Chrome's
        # folder, with a version, the last check, the lock and a partial download.
        fetched = f"{home_of(OWNER, FULL_HOME)}/cyfr-browser"
        as_home(stack, FULL_HOME, f"mkdir -p {fetched}/versions/131.0.6778.85 && head -c 1048576 /dev/zero > "
                                  f"{fetched}/versions/131.0.6778.85/chrome && touch {fetched}/checked {fetched}/.lock "
                                  f"{fetched}/.partial-132.0.6834.83.zip", "a fetched Chrome put in the home")
        sessions = f"sha256sum {profile_dir}/Default/Sessions/*"
        before = as_home(stack, FULL_HOME, sessions, "the profile's sessions")
        asked = reopened(FULL_HOME, FULL_CHROME_PAGE)
        expect(asked == [], "a start from the full Chrome's profile reopens none of its last session's pages", asked)
        left = as_home(stack, FULL_HOME, f"[ -e {fetched} ] && echo present || echo absent", "the fetched Chrome").strip()
        expect(left == "absent", "the start removed the Chrome the driver once fetched", left)
        expect(as_home(stack, FULL_HOME, sessions, "the profile's sessions") == before,
               "and left the profile's session as it was", [before])

        if os.environ.get("CYFR_TEST_OFFLINE") == "1":
            print("skip: a profile's last page needs a public page to hold (CYFR_TEST_OFFLINE=1)", flush=True)
        else:
            token = f"cyfr-restore-{os.urandom(6).hex()}"
            r = Host(stack, c, BROWSER_HOME)
            expect("error" not in r.hello(), "a session that will end with a page open starts")
            ok(r.ask(1, "thr_restore", "open", {"url": f"https://example.com/?{token}"}), "a page is open")
            drivers = [p["pid"] for p in stack.under_uid(uid) if p["cmd"].startswith("cyfr-browser")]
            as_home(stack, BROWSER_HOME, f"kill -9 {' '.join(map(str, drivers))}", "the driver, and its Chrome with it, ended abruptly")
            eventually(lambda: (r.read(1_000), not r.running)[1], "the driver to end with its Chrome")
            eventually(lambda: not stack.under_uid(uid), "that session's processes to end")

            def cached():
                return [path for path in as_home(
                    stack, BROWSER_HOME, f"grep -a -l -r {token} {home_of(OWNER, BROWSER_HOME)}/chrome || true",
                    "the profile's files that hold the page").splitlines() if "/Cache" in path]

            expect(cached(), "a browser killed before it could stop leaves the page in its profile's cache")
            asked = reopened(BROWSER_HOME, token)
            expect(asked == [], "a later start reopens none of the last session's pages, from its cache neither", asked)
            expect(cached() == [], "and its own stop removes the cache the killed one left", cached())

        reaches_nothing(stack, c)

        # The home holds the profile, well within its bound.
        used = home_bytes(stack, BROWSER_HOME)
        report = c.program(OWNER, "browser")
        expect(not report["over_cap"] and used < HOME_MAX_BYTES // 2,
               "the home holds the profile well within its bound", [used, HOME_MAX_BYTES, report])
        print(f"measure: the home holds {used / 1e6:.0f} MB of a {HOME_MAX_BYTES >> 20} MiB bound", flush=True)

        # ————— a Chrome that cannot start —————
        broken = Host(stack, c, BROKEN_HOME, ["--chrome", "/nonexistent/chromium"])
        said = broken.hello()
        expect(set(said) == {"t", "v", "chunk", "keep_ms", "error"} and said["error"].endswith("."),
               "a driver whose Chrome cannot start says hello with an error", said)
        eventually(lambda: (broken.read(1_000), not broken.running)[1], "the broken driver's session to end")
        expect(broken.exit_code == 1, "and exits 1", broken.exit_code)
    finally:
        stack.down()


if __name__ == "__main__":
    main()
