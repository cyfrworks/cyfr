# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""One tap at X Y of a 1280x720 output, by a virtual pointer of labwc's
(zwlr_virtual_pointer_v1): input as a person's is, which the engine asks of
playback before it holds the screen awake. The pointer stays until the tap
is taken, which wlrctl's does not, and then moves to the output's top
right corner, where no page draws anything that lights: the cursor stays
where this pointer leaves it after the pointer goes, and Chromium keeps
what is under it lit as hovered, a rail's tile just pressed among them.

With --move it only moves the pointer to X Y: a window that maps after the
pointer last moved knows it only where it was before, until a motion
reaches that window."""

import os
import socket
import struct
import sys
import time

DISPLAY, REGISTRY, LISTED, MANAGER, POINTER, MOVED = 1, 2, 3, 4, 5, 6
MANAGER_NAME = "zwlr_virtual_pointer_manager_v1"
LEFT_BUTTON = 272

moving = sys.argv[1] == "--move"
x, y = int(sys.argv[-2]), int(sys.argv[-1])
compositor = socket.socket(socket.AF_UNIX)
compositor.connect(os.path.join(os.environ["XDG_RUNTIME_DIR"], os.environ["WAYLAND_DISPLAY"]))


def send(target, opcode, body=b""):
    compositor.sendall(struct.pack("=II", target, (8 + len(body)) << 16 | opcode) + body)


def exactly(size):
    read = b""
    while len(read) < size:
        more = compositor.recv(size - len(read))
        if not more:
            sys.exit("tap: labwc closed the connection")
        read += more
    return read


def text(value):
    raw = value.encode() + b"\0"
    return struct.pack("=I", len(raw)) + raw + b"\0" * (-len(raw) % 4)


def motion(at_x, at_y=y):
    send(POINTER, 1, struct.pack("=IIIII", 0, at_x, at_y, 1280, 720))
    send(POINTER, 4)


def taken():
    """labwc has taken what was sent once it answers a sync sent after it,
    before the pointer goes with this connection."""
    send(DISPLAY, 0, struct.pack("=I", MOVED))
    while True:
        target, sized = struct.unpack("=II", exactly(8))
        exactly((sized >> 16) - 8)
        if target == MOVED:
            break


send(DISPLAY, 1, struct.pack("=I", REGISTRY))
send(DISPLAY, 0, struct.pack("=I", LISTED))
name = None
while True:
    target, sized = struct.unpack("=II", exactly(8))
    body = exactly((sized >> 16) - 8)
    if target == LISTED:
        break
    if target == REGISTRY and sized & 0xFFFF == 0:
        number, length = struct.unpack("=II", body[:8])
        if body[8:8 + length - 1].decode() == MANAGER_NAME:
            name = number
if name is None:
    sys.exit("tap: labwc offers no virtual pointer")

send(REGISTRY, 0, struct.pack("=I", name) + text(MANAGER_NAME) + struct.pack("=II", 1, MANAGER))
send(MANAGER, 0, struct.pack("=II", 0, POINTER))
time.sleep(1)  # sleep-ok: the seat tells its clients of a pointer, which answers nothing to wait on
if moving:
    motion(x)
    taken()
    sys.exit(0)
motion(x + 2)
motion(x)
time.sleep(0.3)  # sleep-ok: the pointer enters the window before it presses
# The press's time on this machine's clock, where TAP_AT names a file for
# it: what a row times from.
if os.environ.get("TAP_AT"):
    with open(os.environ["TAP_AT"], "w") as f:
        f.write(f"{time.time():.6f}\n")
for pressed in (1, 0):
    send(POINTER, 2, struct.pack("=III", 0, LEFT_BUTTON, pressed))
    send(POINTER, 4)
    time.sleep(0.1)  # sleep-ok: the length of a tap
time.sleep(0.7)  # sleep-ok: the tap is taken before its pointer moves on
motion(1279, 0)
taken()
