# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
set -eu
wasm=$1 seed=$2 locked=$3 libraries=${4:-0}
export CARGO_HOME="$HOME/cargo" npm_config_cache="$HOME/npm"
mkdir -p "$HOME/src" "$CARGO_HOME"
cd "$HOME/src"
tar -xf -
# The Nth library's bytes arrive beside its WIT in wit/deps/embeds-N/, a
# folder no source holds, and leave the crate's sources before Cargo reads
# them.
n=0
while [ "$n" -lt "$libraries" ]; do
  n=$((n + 1))
  mkdir -p "$HOME/libraries"
  mv "wit/deps/embeds-$n/library.wasm" "$HOME/libraries/$n.wasm"
done
if [ -n "$seed" ]; then cp -R "$seed/registry" "$CARGO_HOME/"; fi
cargo build --release --target wasm32-wasip2 $locked </dev/null >&2
out=target/wasm32-wasip2/release
# A reagent that embeds libraries is its crate's component with each
# library plugged in, in the request's order: the composed file takes the
# built one's place.
if [ "$libraries" -gt 0 ] && [ -f "$out/$wasm" ]; then
  set --
  n=0
  while [ "$n" -lt "$libraries" ]; do
    n=$((n + 1))
    set -- "$@" --plug "$HOME/libraries/$n.wasm"
  done
  wac plug "$out/$wasm" "$@" -o "$HOME/composed.wasm" </dev/null >&2
  mv "$HOME/composed.wasm" "$out/$wasm"
fi
set --
if [ -f "$out/$wasm" ]; then set -- -C "$out" "$wasm"; fi
if [ -f Cargo.lock ]; then set -- "$@" -C "$HOME/src" Cargo.lock; fi
# The crate's WIT folder as the build compiled against it: its .wit files
# that are regular files, in byte order, never a link or a folder's entry.
find wit -type f -name '*.wit' -print0 2>/dev/null | LC_ALL=C sort -z >"$HOME/wit-files"
if [ -s "$HOME/wit-files" ]; then set -- "$@" -C "$HOME/src" --null -T "$HOME/wit-files"; fi
if [ "$#" -gt 0 ]; then exec tar --format=ustar -cf - "$@"; fi
