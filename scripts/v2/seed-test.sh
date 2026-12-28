#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/v2/seed.sh in a repository of its own, where the scripts that build
# are stand-ins: a seed that is sound passes, and each that is not is red and
# says why.
#
# Exits 0 when every case held, 1 otherwise.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-v2-seed-test.XXXXXX")
trap 'rm -rf "$S"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

sound=$S/sound
put() { mkdir -p "$(dirname "$sound/$1")" && printf '%s\n' "$2" >"$sound/$1"; }
put seed/aqua/aqua.md Aqua.
put seed/aqua-v2/aqua.md Aqua.
put seed/entries/local/r/http/1.0.0/src/Cargo.toml 'version = "1.0.0"'
put seed/entries/local/t/plain/1.0.0/cyfr-manifest.json '{"tincture":{}}'
put seed/entries/local/t/plain/1.0.0/index.html '<script src="./app.js?v=1"></script><a href="https://example.org/x">x</a><a href="#top">top</a>'
put seed/entries/local/t/plain/1.0.0/app.js 'app();'
put seed/entries/local/t/built/2.0.0/cyfr-manifest.json '{"tincture":{"entry":"dist/index.html","build":{}}}'
put seed/entries/local/t/built/2.0.0/dist/index.html '<link href="main.css">'
put seed/entries/local/t/built/2.0.0/dist/main.css 'a{}'
for name in test-reagents build-seed-guest check-seed-canvas; do
  put "scripts/$name.sh" "#!/usr/bin/env bash
[ ! -e fails-$name ] || { echo \"$name says no\"; exit 1; }"
done
mkdir -p "$sound/scripts/v2" && cp "$root/scripts/v2/seed.sh" "$sound/scripts/v2/"
chmod +x "$sound"/scripts/*.sh
git -C "$sound" init -q -b main
git -C "$sound" add -A

failed=0
# seed WANT WORDS COMMAND...: the sound one after COMMAND exits WANT and says
# WORDS.
seed() {
  local want=$1 words=$2 got=0
  shift 2
  rm -rf "$S/case" && cp -R "$sound" "$S/case"
  (cd "$S/case" && "$@") || { echo "FAIL: $*"; failed=1; return; }
  "$S/case/scripts/v2/seed.sh" >"$S/said" 2>&1 || got=$?
  if [ "$got" = "$want" ] && grep -qF -- "$words" "$S/said"; then
    echo "ok: ${*} is $want"
  else
    echo "FAIL: ${*}: exit $got, not $want with '$words': $(cat "$S/said")"
    failed=1
  fi
}
entry=seed/entries/local/t
says() { printf '%s\n' "$2" >"$1"; }
seed 0 'tracked: ok' true
seed 1 'reagents: failed' touch fails-test-reagents
seed 1 'builds: failed' touch fails-build-seed-guest
seed 1 'canvases: failed' touch fails-check-seed-canvas
seed 1 'its Cargo.toml says 1.0.1' says seed/entries/local/r/http/1.0.0/src/Cargo.toml 'version = "1.0.1"'
seed 1 'there is no reagent' rm -r seed/entries/local/r
seed 1 'seed/entries/local/r/http/1.0.0/src/target' mkdir seed/entries/local/r/http/1.0.0/src/target
seed 1 'seed/aqua is no folder with a tracked file' git rm -q -r --cached seed/aqua
seed 1 'seed/aqua-v2 is no folder with a tracked file' git rm -q -r --cached seed/aqua-v2
# replaces PATH COMMAND...: what COMMAND makes is tracked in its place.
replaces() { rm -r "$1" && "${@:2}" "$1" && git add -A; }
# leads_away FILE: a tracked link is in its place, to where the file is then,
# which is not tracked.
leads_away() { mv "$1" "$1.moved" && ln -s "${1##*/}.moved" "$1" && git add "$1"; }
seed 1 'seed/aqua-v2 is no folder with a tracked file' replaces seed/aqua-v2 touch
seed 1 'seed/aqua-v2 is no folder with a tracked file' replaces seed/aqua-v2 ln -s aqua
seed 1 'seed/entries/local/r/http/1.0.0/src/Cargo.toml' replaces seed/entries/local/r/http/1.0.0/src/Cargo.toml ln -s ../../../../../../aqua/aqua.md
seed 1 "$entry/plain/1.0.0/index.html is an entry, and is no tracked file" git rm -q --cached "$entry/plain/1.0.0/index.html"
seed 1 "$entry/plain/1.0.0/app.js, which $entry/plain/1.0.0/index.html loads, is no tracked file" git rm -q --cached "$entry/plain/1.0.0/app.js"
# Git knows each of these folders by the file that is tracked in it.
put "$entry/plain/1.0.0/src/a.js" 'a();'
git -C "$sound" add -A
seed 0 'tracked: ok' true
seed 1 "$entry/plain/1.0.0/src is an entry, and is no tracked file" says "$entry/plain/1.0.0/cyfr-manifest.json" '{"tincture":{"entry":"src"}}'
seed 1 "$entry/plain/1.0.0/src, which $entry/plain/1.0.0/index.html loads, is no tracked file" says "$entry/plain/1.0.0/index.html" '<script src="src"></script>'
seed 1 "$entry/plain/1.0.0/index.html is an entry, and is no tracked file" leads_away "$entry/plain/1.0.0/index.html"
seed 1 "$entry/plain/1.0.0/app.js, which $entry/plain/1.0.0/index.html loads, is no tracked file" replaces "$entry/plain/1.0.0/app.js" ln -s src/a.js
seed 1 "$entry/built/2.0.0/dist/more.js" touch "$entry/built/2.0.0/dist/more.js"
seed 1 "is not in its folder" says "$entry/plain/1.0.0/cyfr-manifest.json" '{"tincture":{"entry":"../1.0.0/index.html"}}'
seed 1 "not one in dist/" says "$entry/plain/1.0.0/cyfr-manifest.json" '{"tincture":{"build":{}}}'
seed 1 'there is no tincture' rm -r "$entry"
[ "$failed" = 0 ] || exit 1
echo 'every case held'
