# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
set -eu
wasm=$1 seed=$2 locked=$3
export CARGO_HOME="$HOME/cargo" npm_config_cache="$HOME/npm"
mkdir -p "$HOME/src" "$CARGO_HOME"
cd "$HOME/src"
tar -xf -
if [ -n "$seed" ]; then cp -R "$seed/registry" "$CARGO_HOME/"; fi
cargo build --release --target wasm32-wasip2 $locked </dev/null >&2
out=target/wasm32-wasip2/release
set --
if [ -f "$out/$wasm" ]; then set -- -C "$out" "$wasm"; fi
if [ -f Cargo.lock ]; then set -- "$@" -C "$HOME/src" Cargo.lock; fi
if [ "$#" -gt 0 ]; then exec tar --format=ustar -cf - "$@"; fi
