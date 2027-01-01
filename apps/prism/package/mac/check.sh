#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Checks the disk image a person installs CYFR from, as their Mac does and
# before it: apps/prism/package/mac/check.sh IMAGE TEAM
#
# Image and app are signed by TEAM's Developer ID, notarised and stapled, and
# Gatekeeper accepts both. Every program in the app is for Apple silicon, is
# held to the hardened runtime, is given no entitlement, and runs on the oldest
# macOS that tauri.conf.json names; and none names a path of the machine it was
# compiled on. They are the app's own and cyfr-dial beside it, which starts and
# refuses what is no link. The list of everything of others in it is there.
# Where CYFR.provisionprofile lies beside this, the app holds that file, which is
# of TEAM too, and its own program alone is given what goes with it (passkeys.py)
# and no more. The app has this tree's version, trusts the key that
# scripts/release/app.py says for its updates, and opens. IMAGE.app.tar.gz
# beside the image, which is what an update is, holds that very app.
#
# It runs the app, so it belongs on a machine that holds no signing key.
#
# Exit 0, 1 when any of it is not so, 64 on usage.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: $0 IMAGE TEAM" >&2; exit 64; }
image=$1 team=$2
[[ $team =~ ^[A-Z0-9]{10}$ ]] || { echo "$0: TEAM is no team's ID" >&2; exit 64; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../../.." && pwd)
profile=$here/CYFR.provisionprofile
refuse() { echo "refused: $*" >&2; exit 1; }

# A Developer ID Application certificate of the team's, by the mark Apple puts
# in each, and in the one it is issued by.
signer="=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
signer+=" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""

# Where it is off, it accepts whatever it is asked about.
[ "$(spctl --status)" = "assessments enabled" ] || refuse "Gatekeeper is off here, so nothing it says counts"

codesign --verify --strict -R "$signer" "$image" || refuse "the image is not signed by the team"
xcrun stapler validate -q "$image" || refuse "the image has no ticket"
spctl --assess --type open --context context:primary-signature "$image" || refuse "Gatekeeper refuses the image"

work=$(mktemp -d)
clean() {
  hdiutil detach -quiet "$work/image" || hdiutil detach -quiet -force "$work/image" || true
  rm -rf "$work/installed"
  rmdir "$work/image" "$work" || true
}
mkdir "$work/image"
trap clean EXIT
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$work/image" "$image"
[ "$(readlink "$work/image/Applications")" = /Applications ] || refuse "there is nowhere to drag the app to"

# Dragged out, as a person installs it.
mkdir "$work/installed"
app=$work/installed/CYFR.app
ditto "$work/image/CYFR.app" "$app"
# To somebody who may not read its signature, it was changed by another.
closed=$(cd "$app" && find . ! -perm -004)
[ -z "$closed" ] || refuse "only who installs the app may read" $closed
codesign --verify --deep --strict -R "$signer" "$app" || refuse "the app is not signed by the team"
xcrun stapler validate -q "$app" || refuse "the app has no ticket"
spctl --assess --type execute "$app" || refuse "Gatekeeper refuses the app"

# What the updater puts in its place.
update=$work/installed/update
mkdir "$update"
tar -xzf "${image%.dmg}.app.tar.gz" -C "$update"
[ "$(ls -A "$update")" = CYFR.app ] && diff -r "$app" "$update/CYFR.app" || refuse "an update is not the image's app"
codesign --verify --deep --strict -R "$signer" "$update/CYFR.app" || refuse "an update is not signed by the team"

told() { plutil -extract "$1" raw -o - "$app/Contents/Info.plist"; }
oldest=$(jq -r .bundle.macOS.minimumSystemVersion "$root/apps/prism/shell/tauri.conf.json")
[ "$(told LSMinimumSystemVersion)" = "$oldest" ] || refuse "the app asks for macOS $(told LSMinimumSystemVersion), and not $oldest"

own=Contents/MacOS/$(told CFBundleExecutable)
embedded=$app/Contents/embedded.provisionprofile
if [ -e "$profile" ]; then
  cmp -s "$profile" "$embedded" || refuse "the app does not hold the profile that is here"
  security cms -D -i "$profile" -o "$work/installed/profile.plist"
else
  [ ! -e "$embedded" ] || refuse "the app holds a profile, and none is here"
fi

programs=()
while IFS= read -r -d '' file; do
  [[ $(file -b "$file") == Mach-O* ]] || continue
  name=${file#"$app/"}
  programs+=("$name")
  [ "$(lipo -archs "$file")" = arm64 ] || refuse "$name is not for Apple silicon alone"
  codesign --verify --strict -R "$signer" "$file" || refuse "$name is not signed by the team"
  ! LC_ALL=C grep -qa /Users/ "$file" || refuse "$name names a path of the machine it was compiled on"
  needs=$(vtool -show-build "$file" | awk '$1 == "minos" { print $2 }')
  [ -n "$needs" ] && [ "$(printf '%s\n' "$needs" "$oldest" | sort -V | tail -n 1)" = "$oldest" ] ||
    refuse "$name needs macOS ${needs:-of no version it names}, and not $oldest"
  signature=$(codesign -d --verbose=2 "$file" 2>&1)
  grep -qE '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$signature" || refuse "$name has no hardened runtime"
  grep -q '^Timestamp=' <<<"$signature" || refuse "$name has no timestamp"
  codesign -d --entitlements - --xml "$file" 2>/dev/null >"$work/installed/given.plist"
  if [ "$name" = "$own" ] && [ -e "$profile" ]; then
    python3 -I "$here/passkeys.py" has "$work/installed/given.plist" "$work/installed/profile.plist" "$team"
  else
    [ ! -s "$work/installed/given.plist" ] || refuse "$name is given entitlements: $(cat "$work/installed/given.plist")"
  fi
done < <(find "$app" -type f -print0)
held=$(printf '%s\n' ${programs[@]+"${programs[@]}"} | sort | paste -sd ' ' -)
[ "$held" = "Contents/MacOS/cyfr-dial Contents/MacOS/prism" ] || refuse "the app holds these programs: $held"
for of in 'three ' 'tauri ' "Rust's standard library " 'miniz_oxide ' 'tailscale.com '; do
  grep -q "^$of.*: " "$app/Contents/Resources/licences.txt" || refuse "its licences do not name $of"
done
# It reads a line, and goes nowhere by this one.
ended=0
says=$(echo '{}' | "$app/Contents/MacOS/cyfr-dial" 2>"$work/installed/said") || ended=$?
[ "$ended $says" = '2 {"refused":"link"}' ] || refuse "cyfr-dial ends with $ended and says: $says $(cat "$work/installed/said")"

version=$("$root/scripts/release/version.sh")
[ "$(told CFBundleShortVersionString)" = "$version" ] || refuse "the app is of $(told CFBundleShortVersionString), and the tree of $version"
called=$(jq -er .identifier "$root/apps/prism/shell/tauri.conf.json")
[ "$(told CFBundleIdentifier)" = "$called" ] || refuse "the app is $(told CFBundleIdentifier), and not $called"
[ "$(codesign -d --verbose=2 "$app/Contents/MacOS/cyfr-dial" 2>&1 | sed -n 's/^Identifier=//p')" = "$called.dial" ] ||
  refuse "cyfr-dial is not signed as the app's"
# What a name of the app's looks like: by no other is it called to the system.
says=$(LC_ALL=C grep -rahoE '(run|works)\.cyfr\.[a-z0-9-]+' "$app" | sort -u) || true
grep -q "^$called" <<<"$says" || refuse "the app does not say that it is called $called"
! grep -v "^$called" <<<"$says" >&2 || refuse "the app is called $called, and by that name too"
[ "$(plutil -extract CFBundleURLTypes json -o - "$app/Contents/Info.plist" | jq -c '[.[].CFBundleURLSchemes[]]')" = '["cyfr"]' ] ||
  refuse "the app opens other links than a CYFR's own"

program=installed/CYFR.app/$own
LC_ALL=C grep -qaF "$(python3 -I "$root/scripts/release/app.py" trusts)" "$work/$program" || refuse "the app trusts another key for its updates"
open -n "$app" || refuse "the app does not open"
for _ in {1..10}; do
  sleep 1
  pgrep -qf "$program" || refuse "the app ended as it opened"
done
pkill -f "$program"
with="asks for the passkey in the browser alone"
[ ! -e "$profile" ] || with="asks for the passkey itself"
echo "checked ${image##*/}: $version, $held, $with"
