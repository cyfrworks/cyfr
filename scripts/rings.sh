#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Hold Prism's rings apart in Chromium, Firefox and WebKit, side by side, a long
# thread to what it costs and keeps in each, a program's terminal to what it
# shows there, the setting up of an Aqua to where it leads, and the keyboard to
# whoever had it:
#   scripts/rings.sh
#
# web/prism/test/isolation.mjs plants every way out a lower ring must not
# have and says what each engine is held to. web/prism/test/long.mjs reads a
# thread of hundreds of lines, web/prism/test/terminal.mjs types to programs that
# draw menus and to one that means ill, web/prism/test/setup.mjs adds a program,
# signs in to it and has an Aqua use it, and web/prism/test/keyboard.mjs writes
# on once a card is gone. The three are those of
# Playwright's own image, which tests/browser/harness.sh names, driven by the
# library tests/browser/package-lock.json pins, so nothing is installed here.
# Prism is built first. Everything it makes but the build is removed, and so
# is the image when it had to be fetched.
#
# Exit 0 when all three held, 1 with what each that did not said.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
image=$(sed -n 's/^PLAYWRIGHT_IMAGE="\(.*\)"$/\1/p' "$root/tests/browser/harness.sh")
[ -n "$image" ] || { echo 'tests/browser/harness.sh names no Playwright image' >&2; exit 1; }
name=${PROOF_RUN_PREFIX:-}cyfr-rings-$$ fetched=false
engines=(chromium firefox webkit)
made=$(mktemp -d "${TMPDIR:-/tmp}/$name.XXXXXX")
cleanup() {
  status=$?
  trap - EXIT
  for engine in "${engines[@]}"; do docker rm --force "$name-$engine" >/dev/null 2>&1 || true; done
  if $fetched; then docker image rm "$image" >/dev/null 2>&1 || true; fi
  rm -rf "$made"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if ! docker image inspect "$image" >/dev/null 2>&1; then
  fetched=true
  "$root/scripts/ci/retry.sh" docker pull --quiet "$image" >/dev/null
fi

in_playwright() { docker run --rm --user "$(id -u):$(id -g)" --env HOME=/tmp --env npm_config_update_notifier=false "$@"; }
cp "$root/tests/browser/package.json" "$root/tests/browser/package-lock.json" "$made/"
in_playwright --volume "$made:/made" --workdir /made "$image" npm ci --ignore-scripts --no-audit --no-fund --loglevel=error >/dev/null
# The proof asks for the whole package, whose own is only what fetches
# browsers: the engines are the library's.
ln -s playwright-core "$made/node_modules/playwright"
prism=$root/web/prism
[ "$prism/node_modules/.package-lock.json" -nt "$prism/package-lock.json" ] ||
  in_playwright --volume "$prism:/prism" --workdir /prism "$image" npm ci --ignore-scripts --no-audit --no-fund --loglevel=error >/dev/null
scroll=seed/entries/local/s/cyfr
in_playwright --volume "$prism:/checkout/web/prism" --volume "$root/Cargo.toml:/checkout/Cargo.toml:ro" --volume "$root/LICENSES:/checkout/LICENSES:ro" --volume "$root/$scroll:/checkout/$scroll:ro" \
  --workdir /checkout/web/prism "$image" node build.mjs >/dev/null
# Chrome's own sandbox needs a namespace no container gives it. What is
# proved is what an engine lets a page ask for, and not what its process may.
printf '#!/bin/sh\nexec "$(ls -d /ms-playwright/chromium-*/chrome-linux*/chrome | head -n 1)" --no-sandbox "$@"\n' >"$made/chrome"
chmod 755 "$made/chrome"

running=()
for engine in "${engines[@]}"; do
  in_playwright --name "$name-$engine" --shm-size 1g --env "ENGINE=$engine" --env CHROME=/made/chrome \
    --volume "$root:/checkout:ro" --volume "$made:/made:ro" --volume "$made/node_modules:/node_modules:ro" \
    --workdir /checkout/web/prism "$image" sh -c 'node test/isolation.mjs && node test/long.mjs && node test/terminal.mjs && node test/setup.mjs && node test/keyboard.mjs' >"$made/$engine" 2>&1 &
  running+=("$!")
done
status=0
for at in "${!engines[@]}"; do
  if wait "${running[at]}"; then
    echo "${engines[at]}: held, $(grep -c '^ok' "$made/${engines[at]}") proofs"
  else
    echo "${engines[at]}: failed"
    cat "$made/${engines[at]}"
    status=1
  fi
done
exit "$status"
