#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes the installer a person installs CYFR with on Windows, of the app that
# `tauri.sh build --no-bundle` compiled on a machine of the same processor, and
# prints its path:
#   apps/prism/package/windows/package.sh DIAL LICENCES
#
# DIAL is the folder that ../dial.py filled, whose cyfr-dial goes beside the app,
# and so does LICENCES, the list that ../licences.py wrote.
#
# The app, cyfr-dial, the uninstaller, the installer and what that runs are each signed
# and timestamped, the way SIGNING says: a certificateThumbprint or a
# signCommand, as Tauri's `bundle.windows` has them, in JSON. Where SIGNING is
# `nobody`, none of them is signed. It compiles nothing.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: $0 DIAL LICENCES" >&2; exit 64; }
if [ "${SIGNING:-}" = nobody ]; then
  signed=(--no-sign)
else
  # Tauri signs nothing, and says nothing of it, where it is told neither.
  signing=$(jq -ce 'select((.certificateThumbprint // "") != "" or .signCommand) | {bundle: {windows: .}}' <<<"${SIGNING:-}") ||
    { echo "SIGNING does not say how to sign" >&2; exit 64; }
  signed=(--config "$signing")
fi

prism=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
installers=$prism/target/release/bundle/nsis
rm -rf "$installers"
DIAL=$1 LICENCES=$2 "$prism/package/tauri.sh" bundle --bundles nsis --config ../package/links.json "${signed[@]}" >&2

# Microsoft's own installer of WebView2 is in it, fetched as it was made.
microsoft=$(cygpath -w "$LOCALAPPDATA/tauri/MicrosoftEdgeWebview2Setup.exe")
SETUP=$microsoft pwsh -NoProfile -Command '
  $signature = Get-AuthenticodeSignature -LiteralPath $env:SETUP
  if ($signature.Status -ne "Valid" -or $signature.SignerCertificate.Subject -notmatch "(^|, )O=Microsoft Corporation(,|$)") {
    [Console]::Error.WriteLine("the installer of WebView2 is not signed by Microsoft")
    exit 1
  }'
ls "$installers"/*.exe
