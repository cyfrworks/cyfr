#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Seats ada at the screen, opens their keyring with their password as a sign-in
# does, and runs the program given as their desktop starts one: under their own
# service manager, and of no session.
set -eu
of_ada() { systemd-run --quiet --user --machine=ada@.host --collect "$@"; }
systemctl start session@ada
of_ada --unit=screen Xvfb :7 -screen 0 1280x900x24
of_ada --pipe --wait dbus-update-activation-environment --systemd DISPLAY=:7 GDK_BACKEND=x11
of_ada --unit=polkit-window /usr/libexec/polkit-mate-authentication-agent-1
of_ada --unit=keyring sh -c \
  'printf lovelace | gnome-keyring-daemon --unlock --foreground --components=secrets'
of_ada --pipe --wait sh -c 'until secret-tool search none none >/dev/null 2>&1; do sleep 0.1; done'
of_ada --pipe --wait "$@"
