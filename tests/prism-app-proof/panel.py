#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""A desktop's panel, for proof.mjs, as KDE's and Ubuntu's ask a program for its
picture and its menu there. It shows nothing, and writes down what it has.

Each line of what it writes to the file it is given is JSON: {"picture": title,
"size": [width, height], "points": a digest of them, "menu": [line...]}, each time
there is another. The picture and a line of its menu are pressed by

    busctl --user call org.kde.StatusNotifierWatcher \
      /StatusNotifierWatcher test.Panel Press s TOKEN
    busctl --user call org.kde.StatusNotifierWatcher \
      /StatusNotifierWatcher test.Panel Choose ss LINE TOKEN

with the desktop's token of that press, or none.
"""
import hashlib
import json
import sys

from gi.repository import Gio, GLib

NAME, AT = "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher"
ITEM, ITEM_AT = "org.kde.StatusNotifierItem", "/StatusNotifierItem"
MENU = "com.canonical.dbusmenu"
INTERFACES = Gio.DBusNodeInfo.new_for_xml("""<node>
  <interface name="org.kde.StatusNotifierWatcher">
    <method name="RegisterStatusNotifierItem"><arg direction="in" type="s"/></method>
    <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
  </interface>
  <interface name="test.Panel">
    <method name="Press"><arg direction="in" type="s"/></method>
    <method name="Choose"><arg direction="in" type="s"/><arg direction="in" type="s"/></method>
  </interface>
</node>""").interfaces
# Whose the picture is, by its name on the bus, and where its menu is.
has = {}


def writes(**what):
    with open(sys.argv[1], "a") as file:
        file.write(json.dumps(what) + "\n")


def asks(bus, at, interface, method, given, then):
    def came(_, answer):
        then(*bus.call_finish(answer).unpack())
    bus.call(has["of"], at, interface, method, given, None, Gio.DBusCallFlags.NONE, 5000, None, came)


def looks(bus):
    def of_the_menu(says, _revision, layout):
        lines = [line[1]["label"] for line in layout[2]]
        has["lines"] = {line[1]["label"]: line[0] for line in layout[2]}
        (width, height, points), = says["IconPixmap"]
        digest = hashlib.sha256(bytes(points)).hexdigest()
        writes(picture=says["Title"], size=[width, height], points=digest, menu=lines)

    def of_the_picture(says):
        has["menu"] = says["Menu"]
        asked = GLib.Variant("(iias)", (0, -1, []))
        asks(bus, has["menu"], MENU, "GetLayout", asked, lambda *came: of_the_menu(says, *came))
    asks(bus, ITEM_AT, "org.freedesktop.DBus.Properties", "GetAll", GLib.Variant("(s)", (ITEM,)), of_the_picture)


def called(bus, sender, _at, _interface, method, given, answer):
    if method == "RegisterStatusNotifierItem":
        has["of"] = given.unpack()[0]
        bus.signal_subscribe(has["of"], ITEM, "NewIcon", ITEM_AT, None, Gio.DBusSignalFlags.NONE, lambda *_: looks(bus))
        # A panel lets a picture go as its owner leaves the bus, and by nothing else.
        Gio.bus_watch_name_on_connection(bus, has["of"], Gio.BusNameWatcherFlags.NONE, None, lambda *_: writes(picture=None))
        looks(bus)
    else:
        *line, press = given.unpack()
        # The press is handed on before what it is of, as Ubuntu's panel and KDE's do.
        if press:
            asks(bus, ITEM_AT, ITEM, "ProvideXdgActivationToken", GLib.Variant("(s)", (press,)), lambda *_: None)
        if method == "Press":
            asks(bus, ITEM_AT, ITEM, "Activate", GLib.Variant("(ii)", (0, 0)), lambda *_: None)
        else:
            chosen = GLib.Variant("(isvu)", (has["lines"][line[0]], "clicked", GLib.Variant("i", 0), 0))
            asks(bus, has["menu"], MENU, "Event", chosen, lambda *_: None)
    answer.return_value(None)


def read(_bus, _sender, _at, _interface, _name):
    return GLib.Variant("b", True)


def there(bus, _name):
    for interface in INTERFACES:
        bus.register_object(AT, interface, called, read, None)


open(sys.argv[1], "w").close()
Gio.bus_own_name(Gio.BusType.SESSION, NAME, Gio.BusNameOwnerFlags.NONE, there, None, None)
GLib.MainLoop().run()
