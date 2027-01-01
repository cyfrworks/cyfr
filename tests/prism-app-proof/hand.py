#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A person at the desktop: they read what its programs tell assistive programs
# is on the screen, move the mouse there, press, and type. What is pressed is
# pressed by the X server, as any mouse has it, and nothing is asked of a
# program itself.
#
#   hand.py shows PROGRAM                       what it shows, a line for each
#   hand.py sees PROGRAM TEXT                   waits until it shows TEXT
#   hand.py presses PROGRAM ROLE NAME           presses what is called NAME
#   hand.py acts PROGRAM ROLE NAME              has it pressed by no hand, as a screen reader has it
#   hand.py types PROGRAM ROLE NAME TEXT        presses it and types TEXT
#   hand.py measures PROGRAM ROLE NAME          where what is called NAME begins, and how wide and high it is
#   hand.py scrolls PROGRAM                     turns the wheel over its dialog, to its end
import subprocess
import sys
import time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi, GLib  # noqa: E402

WITHIN = 20
# How long something has stood there before its person has read it. What the app
# asks takes no press that comes sooner than that.
READ = 0.7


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


def program(name):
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


def lines(name):
    for of in program(name):
        for node in nodes(of):
            if showing(node):
                try:
                    yield node, node.get_role_name(), said(node)
                except GLib.Error:
                    continue


def until(what, look):
    """What `look` finds, once it has found the same for as long as it takes to read."""
    end = time.monotonic() + WITHIN
    before, since = None, 0.0
    while time.monotonic() < end:
        Atspi.get_desktop(0).clear_cache()
        found = look()
        if found != before:
            before, since = found, time.monotonic()
        if found and time.monotonic() - since >= READ:
            return found
        time.sleep(0.1)
    sys.exit(f"never: {what}")


def place(node):
    box = node.get_extents(Atspi.CoordType.SCREEN)
    return box.x + box.width // 2, box.y + box.height // 2


def presses(name, role, called):
    def look():
        for node, is_, text in lines(name):
            # A field's name goes on with what stands in it.
            if is_ == role and (text == called or role == "entry" and text.startswith(called)):
                x, y = place(node)
                if x > 0 and y > 0:
                    return x, y
        return None

    x, y = until(f"the {role} {called!r} of {name}", look)
    subprocess.run(["xdotool", "mousemove", str(x), str(y), "sleep", "0.1", "click", "1"], check=True)


def main(does, name, *rest):
    if does == "shows":
        for _, role, text in lines(name):
            if text:
                print(f"{role}: {text}")
    elif does == "sees":
        until(f"{rest[0]!r} in {name}", lambda: any(rest[0] in text for _, _, text in lines(name)))
    elif does == "presses":
        presses(name, *rest)
    elif does == "acts":
        role, called = rest

        def those():
            return [it for it, is_, text in lines(name) if (is_, text) == (role, called)]

        until(f"the {role} {called!r} of {name}", lambda: len(those()))
        Atspi.Action.do_action(those()[0], 0)
    elif does == "measures":
        role, called = rest

        def look():
            of = next((it for it, is_, text in lines(name) if (is_, text) == (role, called)), None)
            box = of and of.get_extents(Atspi.CoordType.SCREEN)
            return box and (box.x, box.y, box.width, box.height)

        print(*until(f"the {role} {called!r} of {name}", look))
    elif does == "scrolls":
        x, y = until(f"a dialog of {name}", lambda: next((place(it) for it, is_, _ in lines(name) if is_ == "dialog"), None))
        subprocess.run(["xdotool", "mousemove", str(x), str(y), "click", "--repeat", "20", "--delay", "20", "5"], check=True)
    elif does == "types":
        role, called, text = rest
        presses(name, role, called)
        subprocess.run(["xdotool", "type", "--delay", "20", text], check=True)


main(*sys.argv[1:])
