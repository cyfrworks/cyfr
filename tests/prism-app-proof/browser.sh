#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The system's browser, one for every time it is asked. Its DevTools are where
# the proof gives it a passkey, which no hand can press in a container. It tells
# assistive programs of its own questions as of its pages.
exec /opt/google/chrome/chrome --remote-debugging-port=9222 --user-data-dir="$HOME/browser" \
  --no-first-run --no-default-browser-check --disable-gpu --force-renderer-accessibility "$@"
