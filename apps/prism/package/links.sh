#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Prints which links a system hands the app, as Tauri's configuration says it,
# for an installer that registers them for good (Windows' and Linux'): those by
# which a browser comes back to the app, whose scheme is the app's own name, and
# a CYFR's private links (links.json). On a Mac what comes back comes to the
# session that opened it, so the app there registers a CYFR's alone.
#
# It needs jq.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
jq -ce --arg app "$(jq -er .identifier "$here/../shell/tauri.conf.json")" \
  '.plugins["deep-link"].desktop.schemes |= [$app] + .' "$here/links.json"
