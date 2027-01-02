#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes the disk image a person installs CYFR from on a Mac, of the app that
# `tauri.sh build --bundles app --no-sign --config ../package/links.json` made,
# with cyfr-dial in it:
#   apps/prism/package/mac/package.sh CYFR.app.tar IMAGE.dmg
#   apps/prism/package/mac/package.sh key
#
# The second looks at nothing but who would sign it, and signs nothing, so that
# what nobody can sign is not compiled first.
#
# Beside IMAGE.dmg it writes IMAGE.app.tar.gz, the same app as an update has it.
#
# App and image are each signed, notarised and stapled. An app is asked about
# again once it was dragged out of its image, by a Mac that may be offline, so
# the image's own ticket is not enough for it.
#
# By the profile macOS gives the app the passkeys of the account pages' site, which
# the app is signed to have, and nothing else (passkeys.py). It is signed by the
# certificate that the profile is for, known by its fingerprint: a certificate and
# the one that follows it have the same name.
#
# From the environment:
#   APPLE_CERTIFICATE            the Developer ID certificate and its key, a
#                                .p12 in base64
#   APPLE_CERTIFICATE_PASSWORD   what opens it
#   APPLE_PROVISIONING_PROFILE   Apple's profile for this app and that
#                                certificate, a .provisionprofile in base64
# and, where it makes the image:
#   APPLE_API_KEY                the App Store Connect key the notary is asked
#                                with, a .p8 in base64
#   APPLE_API_KEY_ID             its ID
#   APPLE_API_ISSUER             whose it is
#
# What it is given goes to Apple's own tools and to nothing else, and whose it is
# stands in no log: Apple's tools say it at every turn. It runs nothing of the app, and belongs on a machine where nothing of it was compiled
# or run before: what that left there could read the keys (desktop.yml).
set -euo pipefail

usage() { echo "usage: $0 CYFR.app.tar IMAGE.dmg, or $0 key" >&2; exit 64; }
needs=(APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_PROVISIONING_PROFILE)
case $# in
  1) [ "$1" = key ] || usage ;;
  2) needs+=(APPLE_API_KEY APPLE_API_KEY_ID APPLE_API_ISSUER) ;;
  *) usage ;;
esac
for name in "${needs[@]}"; do
  [ -n "${!name:-}" ] || { echo "$name is not set" >&2; exit 64; }
done
packed=$1 image=${2-}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
retry=$(cd "$here/../../../.." && pwd)/scripts/ci/retry.sh

umask 077
work=$(mktemp -d)
keychain=$work/signing.keychain-db profile=$work/CYFR.provisionprofile
# All of it goes, whatever of it does not.
clean() {
  # It is off the search list with that, too.
  [ ! -e "$keychain" ] || security delete-keychain "$keychain" || true
  rm -rf "$work"
}
trap clean EXIT

# Whose they are is hidden before any other tool has seen them.
hides() { python3 -I "$here/passkeys.py" hides "$1"; }
base64 -d <<<"$APPLE_PROVISIONING_PROFILE" >"$profile"
hides "$profile"
base64 -d <<<"$APPLE_CERTIFICATE" >"$work/certificate.p12"
# The system's own reads what a Mac exports.
/usr/bin/openssl pkcs12 -in "$work/certificate.p12" -clcerts -nokeys -passin env:APPLE_CERTIFICATE_PASSWORD \
  -out "$work/certificates.pem" 2>/dev/null || { echo "refused: APPLE_CERTIFICATE does not open with APPLE_CERTIFICATE_PASSWORD" >&2; exit 1; }
hides "$work/certificates.pem"
password=$(openssl rand -hex 24)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/certificate.p12" -f pkcs12 -k "$keychain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
searched=()
while IFS= read -r line; do searched+=("$(sed 's/^ *"//; s/"$//' <<<"$line")"); done < <(security list-keychains -d user)
security list-keychains -d user -s "$keychain" "${searched[@]}"

# Those whose key is here too, and whose issuer this Mac trusts.
at_hand=()
while IFS= read -r line; do at_hand+=("$line"); done < <(security find-identity -v -p codesigning "$keychain" |
  sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Developer ID Application: .*/\1/p')
signer=$(python3 -I "$here/passkeys.py" signer "$profile" "$work/certificates.pem" ${at_hand[@]+"${at_hand[@]}"})
echo "the app is signed by the certificate $signer"
[ "$#" -eq 2 ] || exit 0

base64 -d <<<"$APPLE_API_KEY" >"$work/notary.p8"
sign() { codesign --sign "$signer" --keychain "$keychain" --force --timestamp "$@"; }

# Asked again where it fails or hangs, which it has far past a limit it was given.
notary() {
  "$retry" xcrun notarytool "$@" --key "$work/notary.p8" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER"
}

# notarise SENT WHAT: asks the notary about SENT, and staples its ticket to WHAT. The
# notary goes on with what it has after this has given up, and can be asked by the
# number it gave.
notarise() {
  local id answer status
  id=$(notary submit "$1" --output-format json | jq -ers 'last.id')
  echo "the notary has ${2##*/}: $id"
  answer=$(RETRY_WITHIN=600 notary wait "$id" --timeout 9m --output-format json) || true
  status=$(jq -rs 'last.status' <<<"$answer") || true
  case "$status" in
    Accepted) echo "the notary accepted ${2##*/}: $id" ;;
    Invalid | Rejected)
      echo "the notary did not accept ${2##*/}:" >&2
      notary log "$id" >&2
      exit 1
      ;;
    *)
      echo "the notary has not answered about ${2##*/}, and may still: $id" >&2
      exit 1
      ;;
  esac
  "$retry" xcrun stapler staple -q "$2"
}

# What is dragged to where, as the image shows it.
mkdir "$work/shown"
app=$work/shown/CYFR.app
tar -xf "$packed" -C "$work/shown"
xattr -cr "$app"

# From the inside out: the app's signature holds that of what lies in it.
sign --options runtime --identifier "$(jq -er .identifier "$here/../../shell/tauri.conf.json").dial" "$app/Contents/MacOS/cyfr-dial"
cp "$profile" "$app/Contents/embedded.provisionprofile"
python3 -I "$here/passkeys.py" given "$profile" >"$work/given.plist"
sign --options runtime --entitlements "$work/given.plist" "$app"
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
