#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Begins an X server as ada's screen, for seated.sh, and tells their desktop of it.
set -eu
of_ada() { systemd-run --quiet --user --machine=ada@.host --collect "$@"; }
of_ada --unit=screen Xvfb :7 -screen 0 1280x900x24
of_ada --pipe --wait dbus-update-activation-environment --systemd DISPLAY=:7 GDK_BACKEND=x11
