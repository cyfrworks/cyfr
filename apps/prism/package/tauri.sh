#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Runs Tauri's command on the shell, for every system a package is made on:
#   apps/prism/package/tauri.sh build --bundles app --no-sign -- --locked
#
# The app has the version a release of this tree has, which
# tauri.conf.json therefore does not name. The command is the one the lockfile
# beside this pins, there after `npm ci` in this folder.
#
# Whatever is compiled names its source files as they lie in this tree, and a
# dependency's by its package: no path of the machine's own is in the program.
set -euo pipefail

[ "$#" -ge 1 ] || { echo "usage: $0 COMMAND [ARGS...]" >&2; exit 64; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
version=$("$root/scripts/release/version.sh")
# As the compiler has it: on Windows this shell has other names for folders.
own() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
printf -v CARGO_ENCODED_RUSTFLAGS '%s\x1f%s' \
  "--remap-path-prefix=$(own "${CARGO_HOME:-$HOME/.cargo}")=/cargo" "--remap-path-prefix=$(own "$root")=/cyfr"
export CARGO_ENCODED_RUSTFLAGS
cd "$root/apps/prism/shell"
exec node "$root/apps/prism/package/node_modules/@tauri-apps/cli/tauri.js" \
  "$1" --ci --config "{\"version\":\"$version\"}" "${@:2}"
