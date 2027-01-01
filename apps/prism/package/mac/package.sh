#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes the disk image a person installs CYFR from on a Mac, of the app that
# `tauri.sh build --bundles app --no-sign --config ../package/links.json` made,
# with cyfr-dial in it:
#   apps/prism/package/mac/package.sh CYFR.app.tar IMAGE.dmg
#
# Beside IMAGE.dmg it writes IMAGE.app.tar.gz, the same app as an update has it.
#
# App and image are each signed, notarised and stapled. An app is asked about
# again once it was dragged out of its image, by a Mac that may be offline, so
# the image's own ticket is not enough for it.
#
# With CYFR.provisionprofile beside this, macOS gives the app the passkeys of the
# account pages' site, which the app is signed to have then, and nothing else
# (passkeys.py). Without it the app is signed to have nothing.
#
# From the environment:
#   APPLE_CERTIFICATE            the Developer ID certificate and its key, a
#                                .p12 in base64
#   APPLE_CERTIFICATE_PASSWORD   what opens it
#   APPLE_SIGNING_IDENTITY       its name
#   APPLE_API_KEY                the App Store Connect key the notary is asked
#                                with, a .p8 in base64
#   APPLE_API_KEY_ID             its ID
#   APPLE_API_ISSUER             whose it is
#
# What it is given goes to Apple's own tools and to nothing else. It runs
# nothing of the app, and belongs on a machine where nothing of it was compiled
# or run before: what that left there could read the keys (desktop.yml).
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: $0 CYFR.app.tar IMAGE.dmg" >&2; exit 64; }
for name in APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_SIGNING_IDENTITY \
  APPLE_API_KEY APPLE_API_KEY_ID APPLE_API_ISSUER; do
  [ -n "${!name:-}" ] || { echo "$name is not set" >&2; exit 64; }
done
packed=$1 image=$2
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
retry=$(cd "$here/../../../.." && pwd)/scripts/ci/retry.sh
profile=$here/CYFR.provisionprofile

umask 077
work=$(mktemp -d)
keychain=$work/signing.keychain-db
clean() {
  # It is off the search list with that, too.
  [ ! -e "$keychain" ] || security delete-keychain "$keychain"
  rm -rf "$work"
}
trap clean EXIT

base64 -d <<<"$APPLE_API_KEY" >"$work/notary.p8"
base64 -d <<<"$APPLE_CERTIFICATE" >"$work/certificate.p12"
password=$(openssl rand -hex 24)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/certificate.p12" -f pkcs12 -k "$keychain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
searched=()
while IFS= read -r line; do searched+=("$(sed 's/^ *"//; s/"$//' <<<"$line")"); done < <(security list-keychains -d user)
security list-keychains -d user -s "$keychain" "${searched[@]}"

sign() { codesign --sign "$APPLE_SIGNING_IDENTITY" --keychain "$keychain" --force --timestamp "$@"; }

notary() {
  xcrun notarytool "$@" --key "$work/notary.p8" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER"
}

# notarise SENT WHAT: asks the notary about SENT, and staples its ticket to WHAT
notarise() {
  local answer id
  answer=$(notary submit "$1" --wait --timeout 25m --output-format json)
  id=$(jq -er .id <<<"$answer")
  if [ "$(jq -r .status <<<"$answer")" != Accepted ]; then
    echo "the notary did not accept ${2##*/}:" >&2
    notary log "$id" >&2
    exit 1
  fi
  echo "the notary accepted ${2##*/}: $id"
  "$retry" xcrun stapler staple -q "$2"
}

# What is dragged to where, as the image shows it.
mkdir "$work/shown"
app=$work/shown/CYFR.app
tar -xf "$packed" -C "$work/shown"
xattr -cr "$app"

# From the inside out: the app's signature holds that of what lies in it.
sign --options runtime --identifier "$(jq -er .identifier "$here/../../shell/tauri.conf.json").dial" "$app/Contents/MacOS/cyfr-dial"
if [ -e "$profile" ]; then
  cp "$profile" "$app/Contents/embedded.provisionprofile"
  security cms -D -i "$profile" -o "$work/profile.plist"
  python3 -I "$here/passkeys.py" given "$work/profile.plist" >"$work/given.plist"
  sign --options runtime --entitlements "$work/given.plist" "$app"
  (cd "$work" && codesign -d --extract-certificates "$app" 2>/dev/null)
  python3 -I "$here/passkeys.py" signer "$work/profile.plist" "$work/codesign0"
else
  echo "no profile is here: the app asks for no passkey itself"
  sign --options runtime "$app"
fi
ditto -c -k --keepParent "$app" "$work/CYFR.zip"
notarise "$work/CYFR.zip" "$app"
# Every person of the Mac reads it, its signature and its ticket too, which were
# written for their maker alone.
chmod -R u=rwX,go=rX "$work/shown"
ln -s /Applications "$work/shown/Applications"

mkdir -p "$(dirname "$image")"
# Without what macOS alone keeps of a file, which the updater would unpack as
# files of its own.
tar --no-mac-metadata --no-xattrs -czf "${image%.dmg}.app.tar.gz" -C "$work/shown" CYFR.app
chmod 0644 "${image%.dmg}.app.tar.gz"
"$retry" hdiutil create -quiet -ov -volname CYFR -srcfolder "$work/shown" -format UDZO "$image"
sign "$image"
notarise "$image" "$image"
chmod 0644 "$image"
