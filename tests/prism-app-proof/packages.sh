#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
#   tests/prism-app-proof/packages.sh [--debug] FOLDER ours|taken|older|newcomer...
#
# Makes the packages that proof.mjs takes, of this checkout and for the system
# it runs on: `ours`, as a person is given it but for the signature; `taken`, the
# same with an application that was taken over (`taken/`); and `older`, which says
# it is of version 0.0.1, and knows an update by the test key whatever the others
# do. `newcomer` has a passkey of the proof's own in the place of a system's window
# for one (`newcomer/passkeys.rs`), for newcomer.mjs: it is made for Linux, with
# --debug, and never of a release. Each is FOLDER/<which>.deb and .rpm, .dmg or .exe, and `ours` on a Mac also
# what an update is there. The app holds its documents and its version, so each
# is a compile of its own. DIAL is the folder that apps/prism/package/dial.py
# filled, and LICENCES the list that licences.py wrote. Each is made here where
# it is not said.
#
# The documents are there already (npm run build --prefix web/prism), and so is
# what packs them (npm ci --prefix apps/prism/package). On Linux it needs what
# apps/prism/package/linux/package.sh does. A Mac has Bash 3.2, to which an
# array of nothing is not set.
set -euo pipefail
usage() { echo "usage: $0 [--debug] FOLDER ours|taken|older|newcomer..." >&2; exit 64; }
kind=release debug=()
if [ "${1:-}" = --debug ]; then kind=debug debug=(--debug); shift; fi
[ "$#" -ge 2 ] || usage
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$1"
folder=$(cd "$1" && pwd)
shift
asked=${FOR_RELEASE:-false}
for which in "$@"; do
  case "$which" in
    ours | taken | older) ;;
    newcomer)
      [ "$kind,$(uname -s),$asked" = debug,Linux,false ] || { echo "$0: newcomer is made for Linux alone, with --debug, and never of a release" >&2; exit 64; }
      ;;
    *) usage ;;
  esac
done

package=$root/apps/prism/package native=$root/web/prism/native
made=${CARGO_TARGET_DIR:-$root/apps/prism/target}/$kind
work=$(mktemp -d)
cp -R "$native" "$work/native"
# What scripts/release/bump.sh writes a version to, and what a newcomer's passkey is laid over.
passkeys=apps/prism/platform/src/passkeys.rs
declares=(Cargo.toml Cargo.lock apps/prism/Cargo.lock crates/prima/fuzz/Cargo.lock crates/teller/fuzz/Cargo.lock "$passkeys")
tar -cf "$work/declares.tar" -C "$root" "${declares[@]}"
# As new: what is compiled of them is compiled again.
restores() { rm -rf "$native"; cp -R "$work/native" "$native"; tar -xmf "$work/declares.tar" -C "$root"; }
trap 'restores; rm -rf "$work"' EXIT

if [ -z "${DIAL:-}" ]; then
  case "$(uname -m)" in arm64 | aarch64) processor=arm64 ;; *) processor=amd64 ;; esac
  case "$(uname -s)" in Linux) system=linux-$processor ;; Darwin) system=macos-arm64 ;; *) system=windows-${processor/amd64/x64} ;; esac
  DIAL=$work/dial
  python3 -I "$package/dial.py" "$DIAL" "$system"
fi
DIAL=$(cd "$DIAL" && pwd)
LICENCES=${LICENCES:-$work/licences.txt}
if [ ! -s "$LICENCES" ]; then
  (cd "$root" && rustup component add rust-src)
  python3 -I "$package/licences.py" "$LICENCES" "$root/web/prism/licences.json" "$DIAL"
fi
LICENCES=$(cd "$(dirname "$LICENCES")" && pwd)/${LICENCES##*/}
export DIAL LICENCES

for which in "$@"; do
  restores
  export FOR_RELEASE=$asked
  with=()
  case "$which" in
    taken) node "$root/tests/prism-app-proof/taken/build.mjs" "$native" ;;
    older)
      FOR_RELEASE=false
      "$root/scripts/release/bump.sh" 0.0.1
      ;;
    newcomer)
      cat "$root/tests/prism-app-proof/newcomer/passkeys.rs" >"$root/$passkeys"
      with=(--features prism-host/testkit)
      ;;
  esac
  case "$(uname -s)" in
    Linux)
      "$package/tauri.sh" build ${debug[@]+"${debug[@]}"} --no-bundle -- --locked ${with[@]+"${with[@]}"}
      strip --strip-debug -o "$work/prism" "$made/prism"
      packs() { "$package/linux/package.sh" "$work/prism" "$DIAL" "$LICENCES" "$folder/$which.deb" "$folder/$which.rpm"; }
      # Of a release it is refused, by what packs a release's.
      if [ "$which" = newcomer ] && FOR_RELEASE=true packs; then echo "$0: newcomer was packed for a release" >&2; exit 1; fi
      packs
      ;;
    Darwin)
      "$package/tauri.sh" build ${debug[@]+"${debug[@]}"} --bundles app --no-sign --config ../package/links.json -- --locked
      mkdir "$work/$which"
      ditto "$made/bundle/macos/CYFR.app" "$work/$which/CYFR.app"
      hdiutil create -quiet -volname CYFR -srcfolder "$work/$which" -format UDZO "$folder/$which.dmg"
      tar --no-mac-metadata --no-xattrs -czf "$folder/$which.app.tar.gz" -C "$work/$which" CYFR.app
      ;;
    *)
      "$package/tauri.sh" build ${debug[@]+"${debug[@]}"} --no-bundle -- --locked
      rm -rf "$made/bundle/nsis"
      "$package/tauri.sh" bundle ${debug[@]+"${debug[@]}"} --bundles nsis --config "$("$package/links.sh")" --no-sign
      mv "$made"/bundle/nsis/*.exe "$folder/$which.exe"
      ;;
  esac
done
