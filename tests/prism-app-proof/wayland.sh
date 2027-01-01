#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Begins a Wayland compositor as ada's screen, for seated.sh, and tells their
# desktop of it. It has no screen of the machine's, and no mouse and no keyboard:
# hand.py plugs in both.
set -eu
of_ada() { systemd-run --quiet --user --machine=ada@.host --collect "$@"; }
of_ada --unit=screen --setenv=WLR_BACKENDS=headless --setenv=WLR_LIBINPUT_NO_DEVICES=1 --setenv=WLR_RENDERER=pixman \
  sway --config /etc/sway.conf
cd "/run/user/$(id -u ada)"
until asked=$(ls -d "$PWD"/sway-ipc.*.sock 2>/dev/null) && screen=$(ls | grep -x 'wayland-[0-9]*'); do sleep 0.1; done
of_ada --pipe --wait dbus-update-activation-environment --systemd \
  "WAYLAND_DISPLAY=$screen" "SWAYSOCK=$asked" GDK_BACKEND=wayland XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=sway
