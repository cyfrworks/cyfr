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

case "$1" in
  windows) windows "$2" ;;
  press) xdotool mousemove "$2" "$3" sleep 0.05 mousedown 1 sleep 0.05 mouseup 1 ;;
  menu) xdotool mousemove "$2" "$3" sleep 0.05 mousedown 3 sleep 0.05 mouseup 3 ;;
  key) xdotool key "$([ "$2" = enter ] && echo Return || echo "$2")" ;;
  *) echo "windows PID, press X Y, menu X Y, or key a or enter" >&2 && exit 2 ;;
esac
