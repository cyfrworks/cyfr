#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
#   tests/prism-app-proof/slice.sh PICTURES [--keep]
#
# The desktop app on Linux: what a page is kept from by its windows, as the
# tries of `shell/tests/wall` have it, and its first slice, as proof.mjs beside
# this has it. The app and the tries are built here, unless PRISM_APP and
# PRISM_WALL name them, and the home is built too, unless RELEASE_BOOT_IMAGE
# names an image of one.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
if [ -z "${PRISM_APP:-}" ]; then
  cargo build --manifest-path "$root/apps/prism/Cargo.toml" --locked -p prism
  PRISM_APP="${CARGO_TARGET_DIR:-$root/apps/prism/target}/debug/prism"
fi
if [ -z "${PRISM_WALL:-}" ]; then
  PRISM_WALL="$(cargo test --manifest-path "$root/apps/prism/Cargo.toml" --locked -p prism --test wall --no-run --message-format json \
    | jq -r 'select(.target.name? == "wall") | .executable // empty')"
fi
# Each image goes by what it is made of: two checkouts' runs at once have theirs.
made_of() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16); }
machine="$root/apps/prism/platform/proof/linux"
base="cyfr-prism-platform:$(made_of "$machine")"
desk="cyfr-prism-app:$(printf '%s %s' "$base" "$(made_of "$here")" | sha256sum | cut -c1-16)"
docker build --quiet --target app --tag "$base" "$machine" >/dev/null
docker build --quiet --tag "$desk" --build-arg "MACHINE=$base" "$here" >/dev/null
docker run --rm --network none --memory 3g --shm-size 512m --entrypoint /wall.sh \
  --mount "type=bind,src=$(realpath "$PRISM_WALL"),dst=/wall,readonly" "$desk"
exec node "$here/proof.mjs" "$PRISM_APP" "$desk" "$@"
