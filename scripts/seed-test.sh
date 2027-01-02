#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/seed.sh in a repository of its own, where the scripts that build
# are stand-ins: a seed that is sound passes, and each that is not is red and
# says why.
#
# Exits 0 when every case held, 1 otherwise.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-seed-test.XXXXXX")
# A folder of a case may be one that cannot be read.
trap 'chmod -R u+rwX "$S"; rm -rf "$S"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

sound=$S/sound
put() { mkdir -p "$(dirname "$sound/$1")" && printf '%s\n' "$2" >"$sound/$1"; }
put seed/aqua/aqua.md Aqua.
put seed/entries/local/r/http/1.0.0/src/Cargo.toml $'[package]\nversion = "1.0.0"'
put seed/entries/local/t/plain/1.0.0/cyfr-manifest.json '{"tincture":{}}'
put seed/entries/local/t/plain/1.0.0/index.html '<script src="./app.js?v=1"></script><a href="https://example.org/x">x</a><a href="#top">top</a>'
put seed/entries/local/t/plain/1.0.0/app.js 'app();'
put seed/entries/local/t/built/2.0.0/cyfr-manifest.json '{"tincture":{"entry":"dist/index.html","build":{}}}'
put seed/entries/local/t/built/2.0.0/dist/index.html '<link href="main.css">'
put seed/entries/local/t/built/2.0.0/dist/main.css 'a{}'
put seed/entries/local/s/kit/1.0.0/cyfr-manifest.json '{"name":"kit","publisher":"local","version":"1.0.0","scroll":{}}'
put seed/entries/local/s/kit/1.0.0/skills/one/SKILL.md One.
for name in test-reagents build-seed-guest check-seed-canvas; do
  put "scripts/$name.sh" "#!/usr/bin/env bash
[ ! -e fails-$name ] || { echo \"$name says no\"; exit 1; }"
done
mkdir -p "$sound/scripts/lib"
cp "$root/scripts/seed.sh" "$sound/scripts/"
cp "$root/scripts/lib/crate.py" "$sound/scripts/lib/"
chmod +x "$sound"/scripts/*.sh
git -C "$sound" init -q -b main
git -C "$sound" add -A

failed=0
# seed WANT WORDS COMMAND...: the sound one after COMMAND exits WANT and says
# WORDS, within a minute.
seed() {
  local want=$1 words=$2 got=0
  shift 2
  [ ! -e "$S/case" ] || chmod -R u+rwX "$S/case"
  rm -rf "$S/case" && cp -R "$sound" "$S/case"
  (cd "$S/case" && "$@") || { echo "FAIL: $*"; failed=1; return; }
  timeout 60 "$S/case/scripts/seed.sh" >"$S/said" 2>&1 || got=$?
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
seed 1 'its Cargo.toml says 1.0.1' says seed/entries/local/r/http/1.0.0/src/Cargo.toml $'[package]\nversion = "1.0.1"'
seed 1 'there is no reagent' rm -r seed/entries/local/r
seed 1 'seed/entries/local/r/http/1.0.0/src/target' mkdir seed/entries/local/r/http/1.0.0/src/target
seed 1 'seed/aqua is no folder with a tracked file' git rm -q -r --cached seed/aqua
# replaces PATH COMMAND...: what COMMAND makes is tracked in its place.
replaces() { rm -r "$1" && "${@:2}" "$1" && git add -A; }
# leads_away FILE: a tracked link is in its place, to where the file is then,
# which is not tracked.
leads_away() { mv "$1" "$1.moved" && ln -s "${1##*/}.moved" "$1" && git add "$1"; }
seed 1 'seed/aqua is no folder with a tracked file' replaces seed/aqua touch
seed 1 'seed/aqua is no folder with a tracked file' replaces seed/aqua ln -s entries
seed 1 'seed/entries/local/r/http/1.0.0/src/Cargo.toml' replaces seed/entries/local/r/http/1.0.0/src/Cargo.toml ln -s ../../../../../../aqua/aqua.md
seed 1 "$entry/plain/1.0.0/index.html is an entry, and is no tracked file" git rm -q --cached "$entry/plain/1.0.0/index.html"
seed 1 "$entry/plain/1.0.0/app.js, which $entry/plain/1.0.0/index.html loads, is no tracked file" git rm -q --cached "$entry/plain/1.0.0/app.js"
# Git knows each of these folders by the file that is tracked in it.
put "$entry/plain/1.0.0/src/a.js" 'a();'
git -C "$sound" add -A
seed 0 'tracked: ok' true
seed 1 "$entry/plain/1.0.0/src is an entry, and is no tracked file" says "$entry/plain/1.0.0/cyfr-manifest.json" '{"tincture":{"entry":"src"}}'
seed 1 "$entry/plain/1.0.0/src, which $entry/plain/1.0.0/index.html loads, is no tracked file" says "$entry/plain/1.0.0/index.html" '<script src="src"></script>'
seed 1 "$entry/plain/1.0.0/index.html" leads_away "$entry/plain/1.0.0/index.html"
seed 1 "$entry/plain/1.0.0/app.js" replaces "$entry/plain/1.0.0/app.js" ln -s src/a.js
# as_file PATH: a tracked link is there, in a checkout that makes a file of it.
as_file() {
  git config core.symlinks false && printf aqua.md >"$1" &&
    git update-index --add --cacheinfo "120000,$(git hash-object -w "$1"),$1" && [ -z "$(git diff --name-only -- "$1")" ]
}
seed 1 'git has these as something else than files' as_file "$entry/plain/1.0.0/index.html"
seed 1 'git has these as something else than files' as_file seed/aqua/aqua.md
# loads_a_link: the entry loads one that is not in seed/.
loads_a_link() { as_file linked.js && says "$entry/plain/1.0.0/index.html" '<script src="../../../../../../linked.js"></script>'; }
seed 1 "linked.js, which $entry/plain/1.0.0/index.html loads, is no tracked file" loads_a_link
# What is wrong with seed/ itself is found before anything reads it.
# Who opens a pipe waits for the other end of it, which here is nobody's.
a_pipe() { rm "$1" && mkfifo "$1"; }
seed 1 'clean: failed, and the others are not run' a_pipe "$entry/plain/1.0.0/cyfr-manifest.json"
# unreadable FOLDER: it has a tracked link, and nobody may look into it.
unreadable() { ln -s a.js "$1/b.js" && git add -A && chmod 0 "$1"; }
if [ "$(id -u)" = 0 ]; then
  echo 'not run: root reads a folder nobody may read'
else
  seed 1 'seed/ is not read whole' unreadable "$entry/plain/1.0.0/src"
fi
seed 1 "$entry/built/2.0.0/dist/more.js" touch "$entry/built/2.0.0/dist/more.js"
seed 1 "is not in its folder" says "$entry/plain/1.0.0/cyfr-manifest.json" '{"tincture":{"entry":"../1.0.0/index.html"}}'
seed 1 "not one in dist/" says "$entry/plain/1.0.0/cyfr-manifest.json" '{"tincture":{"build":{}}}'
seed 1 'there is no tincture' rm -r "$entry"
scroll=seed/entries/local/s/kit/1.0.0
seed 0 'scrolls: ok' true
seed 1 'there is no scroll' rm -r seed/entries/local/s
seed 1 "$scroll/cyfr-manifest.json does not name the scroll it is beside" says "$scroll/cyfr-manifest.json" '{"name":"kit","publisher":"local","version":"1.0.1","scroll":{}}'
seed 1 "$scroll/cyfr-manifest.json does not name the scroll it is beside" says "$scroll/cyfr-manifest.json" '{"name":"kit","publisher":"local","version":"1.0.0"}'
seed 1 "$scroll/skills/one/SKILL.md is no tracked file" git mv "$scroll/skills/one/SKILL.md" "$scroll/skills/one/README.md"
seed 1 "$scroll/skills/one/SKILL.md is no tracked file" rm "$scroll/skills/one/SKILL.md"
# deeper FILE: it is tracked in a folder further down, and nowhere else.
deeper() { mkdir "${1%/*}/deeper" && git mv "$1" "${1%/*}/deeper/"; }
seed 1 "$scroll/skills/one/SKILL.md is no tracked file" deeper "$scroll/skills/one/SKILL.md"
# One of two is no reason to pass the other.
put "$scroll/skills/two/SKILL.md" Two.
put "$scroll/skills/two/more.md" More.
git -C "$sound" add -A
seed 0 'scrolls: ok' true
seed 1 "$scroll/skills/two/SKILL.md is no tracked file" deeper "$scroll/skills/two/SKILL.md"
seed 1 'these are tracked and not there' rm "$scroll/skills/two/more.md"
# hidden: a folder of skills/ is held to it whatever it is called.
hidden() { mkdir "$scroll/skills/.other" && echo Other. >"$scroll/skills/.other/README.md" && git add -A; }
seed 1 "$scroll/skills/.other/SKILL.md is no tracked file" hidden
# One with no skills/ has its own at the top.
alone() { mv "$scroll/skills/one/SKILL.md" "$scroll/SKILL.md" && rm -r "$scroll/skills" && git add -A; }
seed 0 'scrolls: ok' alone
none() { alone && git rm -q --cached "$scroll/SKILL.md"; }
seed 1 "$scroll/SKILL.md is no tracked file" none
seed 1 "$scroll/skills/one/more.md" touch "$scroll/skills/one/more.md"
[ "$failed" = 0 ] || exit 1
echo 'every case held'
