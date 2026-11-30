# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
set -eu
export CARGO_HOME="$HOME/cargo" npm_config_cache="$HOME/npm"
mkdir -p "$HOME/src"
cd "$HOME/src"
tar -xf -
npm ci --no-audit --no-fund --ignore-scripts=false </dev/null >&2
npm run build </dev/null >&2
if [ -d dist ]; then
  node -e "$1" "$2" </dev/null >&2
  exec tar --format=ustar -cf - dist
fi
