#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes the disk image a person installs CYFR from on a Mac, of the app that
# `tauri.sh build --no-bundle` compiled, and prints its path:
#   apps/prism/package/mac/package.sh
#
# App and image are each signed, notarised and stapled. An app is asked about
# again once it was dragged out of its image, by a Mac that may be offline, so
# the image's own ticket is not enough for it.
#
# From the environment, by the names Tauri reads them by:
#   APPLE_CERTIFICATE            the Developer ID certificate and its key, a
#                                .p12 in base64
#   APPLE_CERTIFICATE_PASSWORD   what opens it
#   APPLE_SIGNING_IDENTITY       the name it has to have
#   APPLE_API_KEY                the ID of the App Store Connect key the
#                                notary is asked with
#   APPLE_API_ISSUER             whose it is
# and by one of its own:
#   NOTARY_KEY                   that key, a .p8 in base64
#
# It compiles nothing, so no build script of a dependency's runs beside them.
# Nor may one have run on this machine before it: what it left there could read
# them (desktop.yml compiles on another). Of what it is given it prints nothing:
# Tauri is never asked to be verbose, since it would then print the
# certificate's password.
set -euo pipefail

for name in APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_SIGNING_IDENTITY \
  APPLE_API_KEY APPLE_API_ISSUER NOTARY_KEY; do
  # Tauri leaves out what it has no key for, and says so in a warning.
  [ -n "${!name:-}" ] || { echo "$name is not set" >&2; exit 64; }
done

prism=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
images=$prism/target/release/bundle/dmg
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export APPLE_API_KEY_PATH=$work/notary.p8
base64 -d <<<"$NOTARY_KEY" >"$APPLE_API_KEY_PATH"
unset NOTARY_KEY

rm -rf "$images"
"$prism/package/tauri.sh" bundle --bundles app,dmg >&2
image=$(ls "$images"/*.dmg)

notary() { xcrun notarytool "$@" --key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY" --issuer "$APPLE_API_ISSUER"; }
answer=$(notary submit "$image" --wait --timeout 25m --output-format json)
if [ "$(jq -r .status <<<"$answer")" != Accepted ]; then
  echo "the notary did not accept the image" >&2
  notary log "$(jq -r .id <<<"$answer")" >&2
  exit 1
fi
xcrun stapler staple "$image" >&2
echo "$image"
