#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What shows a desktop's notifications, and its dock, for proof.mjs: it shows
none, and writes down what it was told.

Each line of what it writes to the file it is given is JSON: {"gives": [number,
title, text]}, {"takes": number}, or {"icon": count}. A notification is pressed by

    busctl --user call org.freedesktop.Notifications \
      /org/freedesktop/Notifications test.Presses Press u NUMBER
"""
import json
import sys

from gi.repository import Gio, GLib

NAME, AT = "org.freedesktop.Notifications", "/org/freedesktop/Notifications"
INTERFACES = Gio.DBusNodeInfo.new_for_xml("""<node>
  <interface name="org.freedesktop.Notifications">
    <method name="Notify">
      <arg direction="in" type="s"/><arg direction="in" type="u"/><arg direction="in" type="s"/>
      <arg direction="in" type="s"/><arg direction="in" type="s"/><arg direction="in" type="as"/>
      <arg direction="in" type="a{sv}"/><arg direction="in" type="i"/><arg direction="out" type="u"/>
    </method>
    <method name="CloseNotification"><arg direction="in" type="u"/></method>
    <signal name="ActionInvoked"><arg type="u"/><arg type="s"/></signal>
  </interface>
  <interface name="test.Presses"><method name="Press"><arg direction="in" type="u"/></method></interface>
</node>""").interfaces
last = 0


def writes(**what):
    with open(sys.argv[1], "a") as file:
        file.write(json.dumps(what) + "\n")


def called(bus, _sender, _at, _interface, method, given, answer):
    global last
    args = given.unpack()
    if method == "Notify":
        last += 1
        writes(gives=[last, args[3], args[4]])
        return answer.return_value(GLib.Variant("(u)", (last,)))
    if method == "CloseNotification":
        writes(takes=args[0])
    else:
        bus.emit_signal(None, AT, NAME, "ActionInvoked", GLib.Variant("(us)", (args[0], "default")))
    return answer.return_value(None)


def there(bus, _name):
    for interface in INTERFACES:
        bus.register_object(AT, interface, called, None, None)
    dock = "com.canonical.Unity.LauncherEntry"
    bus.signal_subscribe(None, dock, "Update", None, None, Gio.DBusSignalFlags.NONE, told)


def told(_bus, _sender, _at, _interface, _signal, given):
    entry, says = given.unpack()
    if entry == "application://works.cyfr.prism.desktop":
        writes(icon=says["count"] if says["count-visible"] else 0)


open(sys.argv[1], "w").close()
Gio.bus_own_name(Gio.BusType.SESSION, NAME, Gio.BusNameOwnerFlags.NONE, there, None, None)
GLib.MainLoop().run()
