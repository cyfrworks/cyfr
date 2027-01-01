#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A person's hand and eye on an X11 desktop, for tries.rs: what is on the
# screen, and a press and a key as the system's input.
set -eu

# The windows on the screen that are a program's, by its process, but for those
# of a single point, which nobody sees.
windows() {
  why="$(mktemp)"
  # One that goes while they are looked for ends the looking.
  until found="$(xdotool search --onlyvisible --pid "$1" 2>"$why")" || ! grep -q BadWindow "$why"; do :; done
  rm "$why"
  for window in $found; do
    shape="$(xdotool getwindowgeometry --shell "$window" 2>/dev/null)" || continue
    case "$shape" in *WIDTH=1[!0-9]*) continue ;; esac
    echo "$window $(xdotool getwindowname "$window")"
  done
}

# What the server calls a key.
named() { [ "$1" = enter ] && echo Return || echo "$1"; }

case "$1" in
  windows) windows "$2" ;;
  press) xdotool mousemove "$2" "$3" sleep 0.05 mousedown 1 sleep 0.05 mouseup 1 ;;
  menu) xdotool mousemove "$2" "$3" sleep 0.05 mousedown 3 sleep 0.05 mouseup 3 ;;
  # Down and up in one moment, as a program has it that types for its person.
  key) xdotool key --delay 0 "$(named "$2")" ;;
  down) xdotool keydown "$(named "$2")" ;;
  # One that is held down: the server says so again and again by itself.
  again) sleep 1 ;;
  up) xdotool keyup "$(named "$2")" ;;
  *) echo "windows PID, press X Y, menu X Y, or key, down, again or up, and a or enter" >&2 && exit 2 ;;
esac
