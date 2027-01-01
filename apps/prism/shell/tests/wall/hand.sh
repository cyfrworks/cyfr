#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A person's hand and eye on an X11 desktop, for tries.rs: what is on the
# screen, and a press, a key and a window's own button as the system's input.
# And what no hand does: the end of a program's pages.
set -eu

# The windows on the screen that are a program's, by its process, but for those
# of a single point, which nobody sees.
windows() {
  for window in $(xdotool search --onlyvisible --pid "$1" 2>/dev/null); do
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
  close) windows "$2" | while read -r window _; do xdotool windowquit "$window"; done ;;
  end) pkill -KILL -f WebKitWebProcess ;;
  *) echo "windows PID, press X Y, menu X Y, key a or enter, close PID or end PID" >&2 && exit 2 ;;
esac
