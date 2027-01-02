#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
#   tests/prism-app-proof/tries.sh
#
# What a page is kept from by the windows the shell makes, as the tries of
# `apps/prism/shell/tests/wall` have it, and what the next program is given of the
# clipboard (`shell/src/rest/copy.rs`), on Linux at a desktop of its own: the one of
# proof.mjs, with nothing on it. They are built here, unless PRISM_WALL and PRISM_SHELL
# name a program of each. Before them, that what the proof is made of on a Mac and on
# Windows is read where there is no shell and no Docker, as it is there.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app=$(cd "$here/../../apps/prism" && pwd)
node=$(node -p process.execPath)
for system in mac windows; do
  PATH=/nowhere "$node" --input-type=module --eval 'await import(process.argv[1])' "$here/$system.mjs"
done
built() {
  cargo test --manifest-path "$app/Cargo.toml" --locked -p prism "$@" --no-run --message-format json \
    | jq -r 'select(.profile.test? == true) | .executable // empty'
}
wall=${PRISM_WALL:-$(built --test wall)}
shell=${PRISM_SHELL:-$(built --lib)}
desk=$(node --input-type=module --eval 'console.log(await (await import(process.argv[1])).built(".deb"))' "$here/linux.mjs")
tries() {
  local program=$1
  shift
  docker run --rm --network none --memory 3g --shm-size 512m --entrypoint /wall.sh \
    --mount "type=bind,src=$(realpath "$program"),dst=/wall,readonly" "$desk" "$@"
}
tries "$wall"
tries "$shell" /wall --ignored what_is_copied
