#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Runs /wall, the tries of `apps/prism/shell/tests/wall`, or the program that it is
# given, at a desktop that has nothing else on it.
set -eu
export DISPLAY=:7 GDK_BACKEND=x11 PRISM_WALL=1
Xvfb "$DISPLAY" -screen 0 1280x900x24 2>/dev/null &
until xdotool getdisplaygeometry >/dev/null 2>&1; do sleep 0.1; done
openbox &
exec dbus-run-session -- "${@:-/wall}"
