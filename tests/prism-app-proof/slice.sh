#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
#   tests/prism-app-proof/slice.sh PICTURES [--keep]
#
# The desktop app's first slice on Linux, as proof.mjs beside this has it. The
# app is built here, unless PRISM_APP names one that is, and the home is built
# too, unless RELEASE_BOOT_IMAGE names an image of one.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
if [ -z "${PRISM_APP:-}" ]; then
  cargo build --manifest-path "$root/apps/prism/Cargo.toml" --locked -p prism
  PRISM_APP="${CARGO_TARGET_DIR:-$root/apps/prism/target}/debug/prism"
fi
# Each image goes by what it is made of: two checkouts' runs at once have theirs.
made_of() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16); }
machine="$root/apps/prism/platform/proof/linux"
base="cyfr-prism-platform:$(made_of "$machine")"
desk="cyfr-prism-app:$(printf '%s %s' "$base" "$(made_of "$here")" | sha256sum | cut -c1-16)"
docker build --quiet --target app --tag "$base" "$machine" >/dev/null
docker build --quiet --tag "$desk" --build-arg "MACHINE=$base" "$here" >/dev/null
exec node "$here/proof.mjs" "$PRISM_APP" "$desk" "$@"
