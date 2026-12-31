#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Runs Tauri's command on the shell, for every system a package is made on:
#   apps/prism/package/tauri.sh build --no-bundle -- --locked
#   apps/prism/package/tauri.sh bundle --bundles app,dmg
#
# The app has the version a release of this tree has, which
# tauri.conf.json therefore does not name. The command is the one the lockfile
# beside this pins, there after `npm ci` in this folder.
set -euo pipefail

[ "$#" -ge 1 ] || { echo "usage: $0 COMMAND [ARGS...]" >&2; exit 64; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
version=$("$root/scripts/release/version.sh")
cd "$root/apps/prism/shell"
exec node "$root/apps/prism/package/node_modules/@tauri-apps/cli/tauri.js" \
  "$1" --ci --config "{\"version\":\"$version\"}" "${@:2}"
