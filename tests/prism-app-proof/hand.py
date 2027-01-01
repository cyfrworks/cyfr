#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A person at the desktop: they read what its programs tell assistive programs
# is on the screen, move the mouse there, press, and type. What is pressed is
# pressed by the X server or by the Wayland compositor, as any mouse has it, and
# nothing is asked of a program itself.
#
# It stays for as long as its input is open, as a screen reader does: a program
# keeps a handle or more for each that comes to it. Each line of its input is
# one thing to do, a list as JSON, and each is answered with a line: {"did": …}
# with what came of it, or {"never": …} with what was never there.
#
#   ["shows", PROGRAM]                       what it shows, a line for each
#   ["sees", PROGRAM, TEXT]                  waits until it shows TEXT
#   ["presses", PROGRAM, ROLE, NAME]         presses what is called NAME, or with … at its
#                                            end what is called so and goes on
#   ["acts", PROGRAM, ROLE, NAME]            has it pressed by no hand, as a screen reader has it
#   ["types", PROGRAM, ROLE, NAME, TEXT]     presses it and types TEXT
#   ["measures", PROGRAM, ROLE, NAME]        where what is called NAME begins, and how wide and how high it is
#   ["scrolls", PROGRAM]                     turns the wheel over its dialog, to its end
#   ["keys", KEY…]                           presses keys, wherever they go
#   ["writes", TEXT]                         types TEXT, wherever it goes
#   ["before"]                               whose window is in front, and whose lies where
#                                            the mouse is, each with what it is called
import array
import ctypes
import json
import os
import socket
import struct
import subprocess
import sys
import time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi, Gio, GLib  # noqa: E402

WITHIN = 20
# How long something has stood there before its person has read it. What the app
# asks takes no press that comes sooner than that.
READ = 0.7
# The most that a program draws around its own window, in all.
SHADOW = 100


class Never(Exception):
    """What was looked for, and was not there within the time."""


def nodes(node, depth=0):
    """Everything in `node` that is showing, each before what it holds."""
    if node is None or depth > 60:
        return
    try:
        yield node
        count = node.get_child_count()
    except GLib.Error:
        return
    for at in range(count):
        try:
            child = node.get_child_at_index(at)
        except GLib.Error:
            continue
        yield from nodes(child, depth + 1)


# What the app's windows say whose they are. Its person's hands know it by its
# program's name, as on every system.
APP = "works.cyfr.prism"


def program(name):
    name = APP if name == "prism" else name
    desktop = Atspi.get_desktop(0)
    for at in range(desktop.get_child_count()):
        of = desktop.get_child_at_index(at)
        if of is not None and (of.get_name() or "").lower().startswith(name.lower()):
            yield of


def said(node):
    """What it is called, or else what it says. Of a field it is both."""
    try:
        name = node.get_name() or ""
        if not name or node.get_role_name() == "entry":
            text = node.get_text_iface()
            holds = Atspi.Text.get_text(text, 0, -1) if text else ""
            name = name if holds in name else f"{name} {holds}"
        return " ".join(name.replace("\ufffc", " ").split())
    except GLib.Error:
        return ""


def showing(node):
    try:
        return node.get_state_set().contains(Atspi.StateType.SHOWING)
    except GLib.Error:
        return False


def role(node):
    """What it is to whoever reads it. WebKitGTK has no name for what opens and closes the rest."""
    its = node.get_role_name()
    return "summary" if its == "unknown" else its


def lines(name):
    # What was told since is taken in, and nothing is known from before.
    while GLib.MainContext.default().iteration(False):
        pass
    Atspi.get_desktop(0).clear_cache()
    for of in program(name):
        for node in nodes(of):
            if showing(node):
                try:
                    yield node, role(node), said(node)
                except GLib.Error:
                    continue


def until(what, look):
    """What `look` finds, once it has found the same for as long as it takes to read."""
    end = time.monotonic() + WITHIN
    before, since = None, 0.0
    while time.monotonic() < end:
        found = look()
        if found != before:
            before, since = found, time.monotonic()
        if found and time.monotonic() - since >= READ:
            return found
        time.sleep(0.1)
    raise Never(what)


class X11:
    """The mouse and the keyboard of an X server."""

    def corner(self, node):
        """Where the window is whose corner a program tells the places in it from."""
        return 0, 0

    def does(self, *what):
        subprocess.run(["xdotool", *what], check=True)

    def presses(self, x, y):
        self.does("mousemove", str(x), str(y), "sleep", "0.1", "click", "1")

    def scrolls(self, x, y):
        self.does("mousemove", str(x), str(y), "click", "--repeat", "20", "--delay", "20", "5")

    def keys(self, *names):
        self.does("key", *names)

    def writes(self, text):
        self.does("type", "--delay", "20", text)

    def before(self):
        def asked(*what):
            return subprocess.run(what, capture_output=True, text=True).stdout.strip()

        def told(what, *of):
            return {name: int(is_) for name, is_ in (line.split("=") for line in asked("xdotool", what, "--shell", *of).split())}

        def whose(window):
            # Not every program says which process a window is of.
            process = window and asked("xdotool", "getwindowpid", window)
            program = "somebody" if window else "nobody"
            if process:
                with open(f"/proc/{process}/comm") as name:
                    program = name.read().strip()
            return f"{program}: {window and asked('xdotool', 'getwindowname', window)}"

        def holds(window, x, y):
            its = told("getwindowgeometry", window)
            return its["X"] <= x < its["X"] + its["WIDTH"] and its["Y"] <= y < its["Y"] + its["HEIGHT"]

        mouse = told("getmouselocation")
        # The last of them is the one on top.
        windows = asked("xprop", "-root", "_NET_CLIENT_LIST_STACKING").partition("#")[2].replace(",", " ").split()
        under = next((it for it in reversed(windows) if holds(it, mouse["X"], mouse["Y"])), "")
        return {"front": whose(asked("xdotool", "getactivewindow")), "under": whose(under)}


def american():
    """A keyboard as most are, as the system's own library for them has it: what a compositor is told of it, and by what key, and with shift or not, each symbol comes."""
    xkb = ctypes.CDLL("libxkbcommon.so.0")
    for makes in (xkb.xkb_context_new, xkb.xkb_keymap_new_from_names, xkb.xkb_keymap_get_as_string):
        makes.restype = ctypes.c_void_p
    # Its rules, model, layout, variant and options.
    called = (ctypes.c_char_p * 5)(b"evdev", b"pc105", b"us", b"", b"")
    keymap = ctypes.c_void_p(xkb.xkb_keymap_new_from_names(ctypes.c_void_p(xkb.xkb_context_new(0)), called, 0))
    comes, symbols = {}, ctypes.POINTER(ctypes.c_uint32)()
    for code in range(9, 256):
        for shift in (0, 1):
            if xkb.xkb_keymap_key_get_syms_by_level(keymap, code, 0, shift, ctypes.byref(symbols)) == 1:
                comes.setdefault(symbols[0], (code - 8, shift))

    def key(name):
        """By the one letter that it writes, or by its name."""
        return comes[xkb.xkb_utf32_to_keysym(ord(name)) if len(name) == 1 else xkb.xkb_keysym_from_name(name.encode(), 0)]

    return ctypes.string_at(xkb.xkb_keymap_get_as_string(keymap, 1)) + b"\0", key


class Wayland:
    """
    A mouse and a keyboard that are plugged in to a Wayland compositor (sway).

    No program there is told where on the screen it is. Each tells assistive
    programs the places in a window from that window's corner, and where the
    window is only the compositor says.
    """

    # What both are made with, which the compositor is asked for on the wire
    # (wlr-virtual-pointer-unstable-v1, virtual-keyboard-unstable-v1): each by the
    # number that it is given here, in the order in which it is asked for.
    DISPLAY, REGISTRY, SYNC, SEAT, MICE, MOUSE, KEYBOARDS, KEYBOARD = range(1, 9)
    LEFT = 0x110
    HELD = {"shift": 1, "ctrl": 4, "alt": 8}

    def __init__(self):
        self.wire = socket.socket(socket.AF_UNIX)
        self.wire.connect(os.path.join(os.environ["XDG_RUNTIME_DIR"], os.environ["WAYLAND_DISPLAY"]))
        self.asks(self.DISPLAY, 1, struct.pack("<I", self.REGISTRY))
        self.asks(self.DISPLAY, 0, struct.pack("<I", self.SYNC))
        offered = self.offered()

        def takes(kind, number):
            # Each of these names fills whole words, as the wire has it.
            self.asks(self.REGISTRY, 0, struct.pack(f"<II{len(kind)}sII", offered[kind], len(kind), kind, 1, number))

        takes(b"wl_seat\0", self.SEAT)
        takes(b"zwlr_virtual_pointer_manager_v1\0", self.MICE)
        self.asks(self.MICE, 0, struct.pack("<II", self.SEAT, self.MOUSE))
        takes(b"zwp_virtual_keyboard_manager_v1\0", self.KEYBOARDS)
        self.asks(self.KEYBOARDS, 0, struct.pack("<II", self.SEAT, self.KEYBOARD))
        layout, self.key = american()
        written = os.memfd_create("layout")
        os.write(written, layout)
        told = struct.pack("<IIII", self.KEYBOARD, 16 << 16, 1, len(layout))
        self.wire.sendmsg([told], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [written]))])
        [self.screen] = [it["rect"] for it in self.asked("get_outputs")]

    def asks(self, of, what, told=b""):
        self.wire.sendall(struct.pack("<II", of, (8 + len(told)) << 16 | what) + told)

    def offered(self):
        """What the compositor offers, each by its name as the wire has it, and the number it goes by."""
        heard, all_there = b"", {}
        while True:
            heard += self.wire.recv(65536)
            while len(heard) >= 8:
                of, head = struct.unpack("<II", heard[:8])
                if len(heard) < head >> 16:
                    break
                told, heard = heard[8 : head >> 16], heard[head >> 16 :]
                if of == self.REGISTRY:
                    number, long = struct.unpack("<II", told[:8])
                    all_there[told[8 : 8 + long]] = number
                if of == self.SYNC:
                    return all_there

    def asked(self, what):
        return json.loads(subprocess.run(["swaymsg", "-t", what], check=True, capture_output=True).stdout)

    def corner(self, node):
        while node.get_parent().get_role_name() != "application":
            node = node.get_parent()
        box, all_there, its = node.get_extents(Atspi.CoordType.WINDOW), [self.asked("get_tree")], []
        for it in all_there:
            all_there += it["nodes"] + it["floating_nodes"]
            if it.get("pid") == node.get_process_id():
                # What a program draws around its window, as a shadow, it counts too.
                at = it["rect"]
                its.append((box.width - at["width"], box.height - at["height"], at["x"], at["y"]))
        wide, high, x, y = min(its, key=lambda it: abs(it[0]) + abs(it[1]), default=(SHADOW + 1, 0, 0, 0))
        if abs(wide) > SHADOW or abs(high) > SHADOW:
            raise Never(f"a window of {box.width} by {box.height}")
        return x - wide // 2, y - high // 2

    def does(self, by, what, *told):
        """Something that is done by the mouse or the keyboard, at a time that only goes on."""
        self.asks(by, what, struct.pack(f"<I{len(told)}i", time.monotonic_ns() // 1000000 % 2**32, *told))

    def moves(self, what, *told):
        self.does(self.MOUSE, what, *told)
        self.asks(self.MOUSE, 4)

    def goes(self, x, y):
        self.moves(1, x, y, self.screen["width"], self.screen["height"])
        time.sleep(0.1)

    def presses(self, x, y):
        self.goes(x, y)
        self.moves(2, self.LEFT, 1)
        time.sleep(0.03)
        self.moves(2, self.LEFT, 0)

    def scrolls(self, x, y):
        self.goes(x, y)
        for _ in range(20):
            # Down, by 15 as the wire has fractions.
            self.moves(3, 0, 15 * 256)
            time.sleep(0.02)

    def holds(self, held):
        self.asks(self.KEYBOARD, 2, struct.pack("<IIII", held, 0, 0, 0))

    def types(self, name, held=0):
        key, shift = self.key(name)
        self.holds(held | shift)
        for is_down in (1, 0):
            self.does(self.KEYBOARD, 1, key, is_down)
            time.sleep(0.01)
        self.holds(0)

    def keys(self, *names):
        for name in names:
            *held, key = name.split("+")
            self.types(key, sum(self.HELD[it] for it in held))

    def writes(self, text):
        for letter in text:
            self.types(letter)

    def before(self):
        # A window fills its workspace here, so the one in front is the one under the mouse too.
        all_there = [self.asked("get_tree")]
        for it in all_there:
            all_there += it["nodes"] + it["floating_nodes"]
        front = next((f"{'prism' if it['app_id'] == APP else it['app_id']}: {it['name']}" for it in all_there if it.get("focused") and it.get("pid")), "nobody: nothing")
        return {"front": front, "under": front}


screen = Wayland() if "WAYLAND_DISPLAY" in os.environ else X11()


def place(node):
    box = node.get_extents(Atspi.CoordType.SCREEN)
    x, y = screen.corner(node)
    return x + box.x + box.width // 2, y + box.y + box.height // 2


def presses(name, role, called):
    def look():
        for node, is_, text in lines(name):
            # A field's name goes on with what stands in it, and so does one that is told with … at its end.
            goes_on = role == "entry" or called.endswith("…")
            if is_ == role and (text == called or goes_on and text.startswith(called.removesuffix("…"))):
                try:
                    x, y = place(node)
                except (GLib.Error, Never):
                    continue
                if x > 0 and y > 0:
                    return x, y
        return None

    screen.presses(*until(f"the {role} {called!r} of {name}", look))


def acts(name, role, called):
    def those():
        return [node for node, is_, text in lines(name) if (is_, text) == (role, called)]

    until(f"the {role} {called!r} of {name}", lambda: len(those()))
    if not Atspi.Action.do_action(those()[0], 0):
        raise Never(f"a press of the {role} {called!r} of {name} by no hand")


def chooses(name, role, called):
    """
    Goes to a line of the menu that is open, and presses it. That is by the keys
    where the screen is a Wayland compositor's, which tells nobody where a menu is.
    """
    if isinstance(screen, X11):
        return presses(name, role, called)

    def line():
        return next((node for node, is_, text in lines(name) if (is_, text) == (role, called)), None)

    until(f"the menu item {called!r} of {name}", lambda: line() is not None)
    for _ in range(20):
        at = line()
        if at is not None and at.get_state_set().contains(Atspi.StateType.SELECTED):
            return screen.keys("Return")
        screen.keys("Down")
        time.sleep(0.1)
    raise Never(f"the menu item {called!r} of {name} by the keys")


def does(what, *rest):
    if what == "keys":
        return screen.keys(*rest)
    if what == "writes":
        return screen.writes(*rest)
    if what == "before":
        return screen.before()
    name, *rest = rest
    if what == "shows":
        return "\n".join(f"{role}: {text}" for _, role, text in lines(name) if text)
    if what == "sees":
        until(f"{rest[0]!r} in {name}", lambda: any(rest[0] in text for _, _, text in lines(name)))
    elif what == "presses" and rest[0] in ("menu item", "check menu item"):
        chooses(name, *rest)
    elif what == "presses":
        presses(name, *rest)
    elif what == "acts":
        acts(name, *rest)
    elif what == "measures":
        role, called = rest

        def look():
            of = next((it for it, is_, text in lines(name) if (is_, text) == (role, called)), None)
            box = of and of.get_extents(Atspi.CoordType.WINDOW)
            return box and (box.x, box.y, box.width, box.height)

        return until(f"the {role} {called!r} of {name}", look)
    elif what == "scrolls":
        screen.scrolls(*until(f"a dialog of {name}", lambda: next((place(it) for it, is_, _ in lines(name) if is_ == "dialog"), None)))
    elif what == "types":
        role, called, text = rest
        presses(name, role, called)
        screen.writes(text)
    return None


# A screen reader says to the person's programs that it is there as it begins,
# and some show themselves to none that did not.
reads = GLib.Variant("(ssv)", ("org.a11y.Status", "IsEnabled", GLib.Variant("b", True)))
Gio.bus_get_sync(Gio.BusType.SESSION).call_sync("org.a11y.Bus", "/org/a11y/bus", "org.freedesktop.DBus.Properties", "Set", reads, None, Gio.DBusCallFlags.NONE, -1, None)

for line in sys.stdin:
    try:
        answer = {"did": does(*json.loads(line))}
    except Never as never:
        answer = {"never": str(never)}
    print(json.dumps(answer), flush=True)
