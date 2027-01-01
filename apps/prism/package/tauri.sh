#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Runs Tauri's command on the shell, for every system a package is made on:
#   apps/prism/package/tauri.sh build --bundles app --no-sign --config ../package/links.json -- --locked
#
# The app has the version a release of this tree has, and trusts the key that
# scripts/release/app.py says for its updates, a release's where FOR_RELEASE is
# true: tauri.conf.json therefore names neither. The command is the one the
# lockfile beside this pins, there after `npm ci` in this folder.
#
# Where a package is made, DIAL is the folder that dial.py filled, and LICENCES
# the list that licences.py wrote: the package has cyfr-dial beside the app's own
# program, and the list where the app opens it from its menu.
#
# Whatever is compiled names its source files as they lie in this tree, a
# dependency's by its package, and Rust's own by its library: no path of the
# machine's own is in the program.
set -euo pipefail

[ "$#" -ge 1 ] || { echo "usage: $0 COMMAND [ARGS...]" >&2; exit 64; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
version=$("$root/scripts/release/version.sh")
trusts=$(python3 -I "$root/scripts/release/app.py" trusts)
# As the compiler has it: on Windows this shell has other names for folders.
own() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
# Where Rust's own source is there too, as licences.py needs it, it is named by where that is.
rust=$(cd "$root/apps/prism/shell" && rustc --print sysroot)/lib/rustlib/src/rust
printf -v CARGO_ENCODED_RUSTFLAGS '%s\x1f%s\x1f%s' "--remap-path-prefix=$(own "${CARGO_HOME:-$HOME/.cargo}")=/cargo" \
  "--remap-path-prefix=$(own "$root")=/cyfr" "--remap-path-prefix=$(own "$rust")=/rust"
export CARGO_ENCODED_RUSTFLAGS
# For the C of a dependency's, on Windows: Microsoft's compiler reads this, and
# so does the Clang that is there for Arm. Each knows its own word for it, warns
# of the other's, and is told both names a folder has there.
if command -v cygpath >/dev/null; then
  home=${CARGO_HOME:-$HOME/.cargo} CL=
  for name in "$(cygpath -w "$home")" "$(cygpath -d "$home")"; do
    CL+="/d1trimfile:$name\\ /clang:-ffile-prefix-map=$name=. "
  done
  # Git's shell would take these for paths of its own, and change them.
  export CL MSYS2_ENV_CONV_EXCL=CL
fi
brings=()
if [ -n "${DIAL:-}" ]; then
  # A whole path, as the framework reads one on each system.
  whole() { (cd "$1" && { pwd -W 2>/dev/null || pwd; }); }
  [ -s "${LICENCES:-}" ] || { echo "LICENCES names no list" >&2; exit 64; }
  # Windows' installer lays both beside the app by itself (windows/place.nsh).
  if command -v cygpath >/dev/null; then
    here=$(cd "$root/apps/prism/shell" && rustc -vV | sed -n 's/^host: //p')
    PACKS_DIAL=$(cygpath -w "$(whole "$DIAL")/cyfr-dial-$here.exe") PACKS_LICENCES=$(cygpath -w "$(whole "$(dirname "$LICENCES")")/${LICENCES##*/}")
    export PACKS_DIAL PACKS_LICENCES
  fi
  # The program has this one in it, so it is as the app's own folder has it.
  dial=$(python3 -I -c 'import os, sys; print(os.path.relpath(sys.argv[1], sys.argv[2]).replace(os.sep, "/"))' "$(whole "$DIAL")" "$(whole "$root/apps/prism/shell")")
  brings=(--config "{\"bundle\":{\"externalBin\":[\"$dial/cyfr-dial\"],\"resources\":{\"$(whole "$(dirname "$LICENCES")")/${LICENCES##*/}\":\"licences.txt\"}}}")
fi
cd "$root/apps/prism/shell"
exec node "$root/apps/prism/package/node_modules/@tauri-apps/cli/tauri.js" \
  "$1" --ci --config "{\"version\":\"$version\",\"plugins\":{\"updater\":{\"pubkey\":\"$trusts\"}}}" ${brings[@]+"${brings[@]}"} "${@:2}"
