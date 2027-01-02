#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Regression cases for scripts/ci/seed-guard.sh, scripts/build-seed-guest.sh's
# stamp check, scripts/ci/retry.sh, scripts/ci/world-checks.sh,
# scripts/ci/cargo-cache-prune.py, scripts/ci/codeql-languages.sh,
# scripts/ci/vocabulary.sh (against a worktree of the checkout's HEAD),
# scripts/ci/main-run.py and scripts/ci/reds.py (each against a stand-in gh),
# scripts/ci/release-binary-check.sh (against real builds of the command
# line, so it needs go and the module's dependencies), for
# scripts/release.sh's proof that every check of HEAD is green and
# scripts/ci/release-commit.sh, which it and a release's own run ask
# (each against a stand-in gh, through jq), for what several machines share,
# each part of which one of them runs: the cases of a person's machine, the
# workspace's crates and the runner's checks (it reads the workflows through
# PyYAML), for the jobs of suites.yml that others need, for what lets a check
# pass in every workflow (a trivy scan's pin and inputs, continue-on-error,
# the npm audit's lockfiles), for the image builds' layer cache (one workflow writes it and a package, release.yml's
# publishing aside), and for the run prefix the proof scripts name what
# they make under.
# Each case builds its own scratch git repository and runs the scripts there
# by path, so nothing in this file reimplements their rules.
#
# Usage: bash tests/ci-guards-test.sh
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
seed_guard="$root/scripts/ci/seed-guard.sh"
tmp=${TMPDIR:-/tmp}
scratch=$(mktemp -d "${tmp%/}/${PROOF_RUN_PREFIX:-}cyfr-ci-guards-test.XXXXXX") || {
  echo "FAIL: cannot create a temporary directory"
  exit 1
}
trap 'git -C "$root" worktree remove --force "$scratch/vocabulary" > /dev/null 2>&1; rm -rf "$scratch"' EXIT

# Neither the host's nor the runner's git configuration reaches the cases:
# no signing, no hooks, no default-branch advice.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=ci-guards GIT_AUTHOR_EMAIL=ci-guards@example.invalid
export GIT_COMMITTER_NAME=ci-guards GIT_COMMITTER_EMAIL=ci-guards@example.invalid

failures=0
cases=0
pass() { cases=$((cases + 1)); echo "PASS: $1"; }
fail() {
  cases=$((cases + 1))
  echo "FAIL: $1"
  echo "  exit: $code"
  sed 's/^/  stdout: /' "$scratch/out"
  sed 's/^/  stderr: /' "$scratch/err"
  failures=$((failures + 1))
}

# A fresh repository for one case; the case runs inside it.
repo_count=0
new_repo() {
  repo_count=$((repo_count + 1))
  repo="$scratch/repo-$repo_count"
  mkdir -p "$repo"
  cd "$repo" || exit 1
  git init -q -b main
  git config commit.gpgsign false
}
commit() { git add -A && git commit -q -m "$1"; }

run() {
  local script=$1
  shift
  bash "$script" "$@" > "$scratch/out" 2> "$scratch/err"
  code=$?
}

has_err() { grep -qF -- "$1" "$scratch/err"; }
quiet() { [ ! -s "$scratch/out" ] && [ ! -s "$scratch/err" ]; }
refused() { [ "$code" -eq 1 ] && has_err "$1" && ! grep -qF -- "$1" "$scratch/out"; }
accepted() { [ "$code" -eq 0 ] && quiet; }
check() { if "$@"; then pass "$label"; else fail "$label"; fi; }

# --- scripts/ci/seed-guard.sh ---

v1=seed/entries/local/r/demo/1.0.0
v2=seed/entries/local/r/demo/1.0.1

# Two shipped versions of one reagent, the base of every seed case.
seed_repo() {
  new_repo
  mkdir -p "$v1" "$v2"
  printf 'one\n' > "$v1/a.txt"
  printf 'two\n' > "$v1/b.txt"
  printf 'one\n' > "$v2/a.txt"
  commit base
  base=$(git rev-parse HEAD)
}

label="seed-guard refuses a modified file in an existing version"
seed_repo
printf 'changed\n' > "$v1/a.txt"
commit modify
run "$seed_guard" "$base"
check refused "$v1/a.txt"

label="seed-guard refuses a deleted file whose version directory remains"
seed_repo
git rm -q "$v1/b.txt"
commit delete
run "$seed_guard" "$base"
check refused "$v1/b.txt"

label="seed-guard refuses an added file in an existing version"
seed_repo
printf 'new\n' > "$v1/c.txt"
commit add
run "$seed_guard" "$base"
check refused "$v1/c.txt"

label="seed-guard refuses a file replaced by a symlink in an existing version"
seed_repo
rm "$v1/a.txt"
ln -s b.txt "$v1/a.txt"
commit typechange
run "$seed_guard" "$base"
check refused "$v1/a.txt"

label="seed-guard refuses a symlink replaced by a file in an existing version"
new_repo
mkdir -p "$v1"
printf 'one\n' > "$v1/a.txt"
ln -s a.txt "$v1/link"
commit base
base=$(git rev-parse HEAD)
rm "$v1/link"
printf 'plain\n' > "$v1/link"
commit typechange
run "$seed_guard" "$base"
check refused "$v1/link"

label="seed-guard refuses a deleted file with a non-ASCII name whose version directory remains"
seed_repo
printf 'x\n' > "$v1/caf$(printf '\303\251').txt"
commit "add with a non-ASCII name"
base=$(git rev-parse HEAD)
git rm -q "$v1/caf$(printf '\303\251').txt"
commit delete
run "$seed_guard" "$base"
check refused "$v1/caf$(printf '\303\251').txt"

label="seed-guard refuses an added file with a non-ASCII name in an existing version"
seed_repo
printf 'x\n' > "$v1/caf$(printf '\303\251').txt"
commit "add with a non-ASCII name"
run "$seed_guard" "$base"
check refused "$v1/caf$(printf '\303\251').txt"

# A version directory whose name carries a byte that is not valid UTF-8,
# under a UTF-8 locale as on GitHub's runners. Under C every byte is a
# character and the case would prove nothing, so the locale is checked to
# be in effect first: there a bracket expression does not match the byte.
label="seed-guard refuses a deletion and an addition in a version whose directory name is not valid UTF-8 under C.UTF-8"
new_repo
v8=seed/entries/local/r/caf$(printf '\351')/1.0.0
mkdir -p "$v8"
printf 'one\n' > "$v8/a.txt"
printf 'two\n' > "$v8/b.txt"
commit base
base=$(git rev-parse HEAD)
git rm -q "$v8/b.txt"
printf 'new\n' > "$v8/c.txt"
commit "delete and add"
if LC_ALL=C.UTF-8 bash -c '[[ $1 =~ ^[^/]$ ]]' _ "$(printf '\351')"; then
  code=-1
  echo "the C.UTF-8 locale is not in effect on this host" > "$scratch/err"
  : > "$scratch/out"
  fail "$label"
else
  LC_ALL=C.UTF-8 run "$seed_guard" "$base"
  if refused "$v8/b.txt" && has_err "$v8/c.txt"; then pass "$label"; else fail "$label"; fi
fi

label="seed-guard accepts a whole new version directory"
seed_repo
mkdir -p seed/entries/local/r/demo/1.0.2
printf 'three\n' > seed/entries/local/r/demo/1.0.2/a.txt
commit "new version"
run "$seed_guard" "$base"
check accepted

label="seed-guard accepts a deleted whole version while another stays tracked"
seed_repo
git rm -q -r "$v1"
commit retire
run "$seed_guard" "$base"
check accepted

# With rename detection the move pairs the two versions as a rename and
# reads as a change inside a shipped version.
label="seed-guard accepts retiring a version while shipping a new one with the same content"
seed_repo
git mv "$v1" seed/entries/local/r/demo/1.0.2
commit "retire 1.0.0, ship 1.0.2"
run "$seed_guard" "$base"
check accepted

label="seed-guard refuses a deleted file whose version remains when run from a subdirectory"
seed_repo
git rm -q "$v1/b.txt"
commit delete
cd seed || exit 1
run "$seed_guard" "$base"
check refused "$v1/b.txt"

label="seed-guard judges the tree it is given, which no commit has: an edit, a file that is gone and a new one, and a whole version retired"
seed_repo
printf 'changed\n' > "$v1/a.txt"
rm "$v1/b.txt"
printf 'new\n' > "$v2/new.txt"
git add -A
run "$seed_guard" "$base" "$(git write-tree)"
if refused "$v1/a.txt" && has_err "$v1/b.txt" && has_err "$v2/new.txt"; then
  git reset -q --hard && rm -r "$v1" && git add -A
  run "$seed_guard" "$base" "$(git write-tree)"
  check accepted
else
  fail "$label"
fi

label="seed-guard accepts BASE equal to HEAD with no output"
seed_repo
run "$seed_guard" "$base"
check accepted

label="seed-guard refuses a tree with no tracked seed file"
new_repo
printf 'x\n' > README.md
commit base
run "$seed_guard" HEAD
check refused "seed/entries holds no tracked file"

usage_case() {
  if [ "$code" -eq 64 ] && has_err "usage: " && [ ! -s "$scratch/out" ]; then pass "$label"; else fail "$label"; fi
}

label="seed-guard exits 64 with no BASE"
seed_repo
run "$seed_guard"
usage_case

label="seed-guard exits 64 for a BASE that is not a commit"
run "$seed_guard" no-such-revision
usage_case
label="seed-guard exits 64 for a BASE that names a tree"
run "$seed_guard" "$base^{tree}"
usage_case

label="seed-guard exits 64 with an extra argument"
run "$seed_guard" "$base" HEAD HEAD
usage_case
label="seed-guard exits 64 for a TREE that is none, and for an empty one"
run "$seed_guard" "$base" no-such-tree
if [ "$code" -eq 64 ]; then run "$seed_guard" "$base" ''; fi
usage_case
label="seed-guard exits 64 with usage only when given -h"
run "$seed_guard" -h
if ! has_err "is not a commit"; then usage_case; else fail "$label"; fi

# --- scripts/build-seed-guest.sh --check ---

# The stamp check reads files only, so its cases need no toolchain: each
# stamp is written here as the build writes it, over a stand-in source
# tree, binary and laid wit/ folder.
stamp_check="$root/scripts/build-seed-guest.sh"
ra=seed/entries/local/r/model/2.0.0
rb=seed/entries/local/r/other/2.0.0
tree_digest() {
  (
    cd "$1" && find src wit Cargo.toml Cargo.lock -type f | LC_ALL=C sort | while IFS= read -r f; do
      printf '%s  %s\n' "$(shasum -a 256 "$f" | cut -d' ' -f1)" "$f"
    done | shasum -a 256 | cut -d' ' -f1
  )
}
# A reagent with a crate declaring two features, built with the first,
# and a second reagent built from the first one's source with the second.
stamp_repo() {
  new_repo
  mkdir -p "$ra/src/src" "$ra/src/wit" "$rb/src"
  printf '[package]\nname = "model"\nversion = "2.0.0"\n\n[features]\none = []\ntwo = []\n\n[dependencies]\n' > "$ra/src/Cargo.toml"
  printf 'lock\n' > "$ra/src/Cargo.lock"
  printf 'fn a() {}\n' > "$ra/src/src/lib.rs"
  printf 'package model:chat;\n' > "$ra/src/wit/chat.wit"
  mkdir -p "$ra/src/wit/deps/cyfr-host" "$ra/wit/deps/cyfr-host" "$rb/wit/deps/cyfr-host"
  printf 'package cyfr:host;\n' > "$ra/src/wit/deps/cyfr-host/host.wit"
  printf 'not wit\n' > "$ra/src/wit/README.md"
  for v in "$ra" "$rb"; do
    cp "$ra/src/wit/chat.wit" "$v/wit/chat.wit"
    cp "$ra/src/wit/deps/cyfr-host/host.wit" "$v/wit/deps/cyfr-host/host.wit"
  done
  printf 'one\n' > "$ra/reagent.wasm"
  printf 'two\n' > "$rb/reagent.wasm"
  local source
  source=$(tree_digest "$ra/src")
  printf 'feature one\nsource %s\nwasm %s\nrustc 1.100.0\n' "$source" "$(shasum -a 256 "$ra/reagent.wasm" | cut -d' ' -f1)" > "$ra/src/build.stamp"
  printf 'from %s\nfeature two\nsource %s\nwasm %s\nrustc 1.100.0\n' "$ra" "$source" "$(shasum -a 256 "$rb/reagent.wasm" | cut -d' ' -f1)" > "$rb/src/build.stamp"
}
stamp_ok() { [ "$code" -eq 0 ] && grep -qF "reagent.wasm is the reviewed source's build" "$scratch/out" && [ ! -s "$scratch/err" ]; }

label="the stamp check accepts a stamp with its feature, and one naming another version's source and feature"
stamp_repo
run "$stamp_check" "$ra" --check
if stamp_ok; then
  run "$stamp_check" "$rb" --check
  if stamp_ok && grep -qF "from $ra with two" "$scratch/out"; then pass "$label"; else fail "$label"; fi
else
  fail "$label"
fi

label="the stamp check accepts a plain stamp: its own source, no feature"
new_repo
mkdir -p "$ra/src/src" "$ra/src/wit"
printf 'package cyfr:host;\n' > "$ra/src/wit/host.wit"
mkdir -p "$ra/wit" && cp "$ra/src/wit/host.wit" "$ra/wit/host.wit"
printf '[package]\nname = "plain"\nversion = "2.0.0"\n' > "$ra/src/Cargo.toml"
printf 'lock\n' > "$ra/src/Cargo.lock"
printf 'fn a() {}\n' > "$ra/src/src/lib.rs"
printf 'plain\n' > "$ra/reagent.wasm"
printf 'source %s\nwasm %s\nrustc 1.100.0\n' "$(tree_digest "$ra/src")" "$(shasum -a 256 "$ra/reagent.wasm" | cut -d' ' -f1)" > "$ra/src/build.stamp"
run "$stamp_check" "$ra" --check
check stamp_ok

# The build's own cases have a cargo and a rustc that only play them: the
# binary holds what BUILT says.
label="a build that holds a path below the builder's home is refused and not laid"
stamp_repo
mkdir -p "$scratch/bin" "$scratch/home/.cargo"
cat > "$scratch/bin/cargo" <<'EOF'
#!/bin/sh
[ "$1" = build ] || exit 0
[ -z "${FLAGS:-}" ] || printf '%s\n' "${RUSTFLAGS:-none}" "$CARGO_ENCODED_RUSTFLAGS" | tr '\037' '\n' > "$FLAGS"
while [ "$1" != --target-dir ]; do shift; done
mkdir -p "$2/wasm32-wasip2/release" && printf '%s' "$BUILT" > "$2/wasm32-wasip2/release/model.wasm"
[ -z "${TWO:-}" ] || cp "$2/wasm32-wasip2/release/model.wasm" "$2/wasm32-wasip2/release/other.wasm"
EOF
cat > "$scratch/bin/rustc" <<'EOF'
#!/bin/sh
case "$1" in --print) echo /sysroot ;; -vV) echo "commit-hash: 0" ;; *) echo "rustc 1.100.0 (0)" ;; esac
EOF
chmod +x "$scratch/bin/cargo" "$scratch/bin/rustc"
laid=$(cat "$ra/reagent.wasm")
PATH="$scratch/bin:$PATH" HOME="$scratch/home" CARGO_HOME= BUILT="at $scratch/home/.cargo/a.rs" run "$stamp_check" "$ra" --feature one
if [ "$code" -eq 1 ] && has_err "holds a path below $scratch/home" && [ "$(cat "$ra/reagent.wasm")" = "$laid" ]; then
  PATH="$scratch/bin:$PATH" HOME="$scratch/home" CARGO_HOME= BUILT="at /cargo/a.rs" run "$stamp_check" "$ra" --feature one
  if [ "$code" -eq 0 ] && [ "$(cat "$ra/reagent.wasm")" = "at /cargo/a.rs" ]; then pass "$label"; else fail "$label"; fi
else
  fail "$label"
fi

label="a build ships what it made, and nothing an older one or another's left, and refuses two programs"
stamp_repo
mkdir -p "$ra/src/target/wasm32-wasip2/release" "$scratch/shared/wasm32-wasip2/release"
printf 'old' | tee "$ra/src/target/wasm32-wasip2/release/a.wasm" > "$scratch/shared/wasm32-wasip2/release/a.wasm"
PATH="$scratch/bin:$PATH" HOME="$scratch/home" CARGO_HOME= CARGO_TARGET_DIR="$scratch/shared" BUILT=built run "$stamp_check" "$ra" --feature one
if [ "$code" -eq 0 ] && [ "$(cat "$ra/reagent.wasm")" = built ] && [ "$(cat "$scratch/shared/wasm32-wasip2/release/a.wasm")" = old ]; then
  PATH="$scratch/bin:$PATH" HOME="$scratch/home" CARGO_HOME= BUILT=again TWO=1 run "$stamp_check" "$ra" --feature one
  if [ "$code" -eq 1 ] && has_err 'left 2 programs, not one' && [ "$(cat "$ra/reagent.wasm")" = built ]; then pass "$label"; else fail "$label"; fi
else
  fail "$label"
fi

label="a crate's features are read as Cargo reads them, in any case, spacing and quotes"
stamp_repo
printf '[package]\nname = "model"\nversion = "2.0.0"\n[dependencies.x]\nversion = "9"\n[features]\n"One"\t= []\nTwo_2=[]\n' > "$ra/src/Cargo.toml"
if [ "$(python3 -I "$root/scripts/lib/crate.py" features "$ra/src/Cargo.toml" | paste -sd ' ')" = 'One Two_2' ] &&
  [ "$(python3 -I "$root/scripts/lib/crate.py" version "$ra/src/Cargo.toml")" = 2.0.0 ]; then pass "$label"; else fail "$label"; fi

# Cargo splits RUSTFLAGS at its spaces, and CARGO_ENCODED_RUSTFLAGS at none.
label="a build in a folder with a space in its name gives rustc each path whole"
stamp_repo
mv "$repo" "$scratch/a repo" && cd "$scratch/a repo" || exit 1
at=$(pwd -P)
PATH="$scratch/bin:$PATH" HOME="$scratch/home" CARGO_HOME= BUILT=built FLAGS="$scratch/flags" run "$stamp_check" "$ra" --feature one
wants=$(printf '%s\n' none "--remap-path-prefix=$at/$ra/src=/reagent" \
  "--remap-path-prefix=$(cd "$scratch/home/.cargo" && pwd -P)=/cargo" \
  "--remap-path-prefix=/sysroot/lib/rustlib/src/rust=/rustc/0")
if [ "$code" -eq 0 ] && [ "$(cat "$scratch/flags")" = "$wants" ]; then pass "$label"; else fail "$label"; fi

label="the stamp check refuses a stamp naming a missing source"
stamp_repo
sed -i.bak 's#^from .*#from seed/entries/local/r/gone/2.0.0#' "$rb/src/build.stamp" && rm "$rb/src/build.stamp.bak"
run "$stamp_check" "$rb" --check
check refused "names the source seed/entries/local/r/gone/2.0.0, and no crate is there"

label="the stamp check refuses a source outside the seed's reagent versions"
stamp_repo
sed -i.bak 's#^from .*#from seed/entries/local/r/model/2.0.0/../2.0.0#' "$rb/src/build.stamp" && rm "$rb/src/build.stamp.bak"
run "$stamp_check" "$rb" --check
check refused "which is not a reagent version directory"

label="the stamp check refuses a feature the source does not declare"
stamp_repo
sed -i.bak 's#^feature .*#feature three#' "$rb/src/build.stamp" && rm "$rb/src/build.stamp.bak"
run "$stamp_check" "$rb" --check
check refused "turns on the feature three, which $ra does not declare"

label="the stamp check refuses both stamps after an edit to their shared source"
stamp_repo
printf 'fn b() {}\n' >> "$ra/src/src/lib.rs"
run "$stamp_check" "$ra" --check
if refused "the source of model 2.0.0 changed"; then
  run "$stamp_check" "$rb" --check
  check refused "the source of other 2.0.0 changed"
else
  fail "$label"
fi

label="the stamp check refuses a version built from another's source that carries a source of its own"
stamp_repo
printf 'fn c() {}\n' > "$rb/src/lib.rs"
run "$stamp_check" "$rb" --check
check refused "carries a source of its own in src/"

label="the stamp check refuses a binary the build did not write"
stamp_repo
printf 'patched\n' > "$rb/reagent.wasm"
run "$stamp_check" "$rb" --check
check refused "is not the binary the build script wrote"

label="the stamp check refuses a version that ships no wit/ folder"
stamp_repo
rm -r "$rb/wit"
run "$stamp_check" "$rb" --check
check refused "other 2.0.0 ships no wit/ folder"

label="the stamp check refuses a wit/ that is not its source's WIT: a file changed, missing, added or not a .wit file"
stamp_repo
printf '// edited\n' >> "$ra/wit/chat.wit"
run "$stamp_check" "$ra" --check
if refused "model 2.0.0's wit/ is not its source's WIT"; then
  stamp_repo
  rm "$rb/wit/deps/cyfr-host/host.wit"
  run "$stamp_check" "$rb" --check
  if refused "other 2.0.0's wit/ is not its source's WIT"; then
    stamp_repo
    cp "$ra/src/wit/README.md" "$ra/wit/README.md"
    run "$stamp_check" "$ra" --check
    check refused "model 2.0.0's wit/ is not its source's WIT"
  else
    fail "$label"
  fi
else
  fail "$label"
fi

label="seed-guard leaves no temporary file after a passing and a failing run"
seed_repo
rm -rf "$scratch/tmpdir"
mkdir "$scratch/tmpdir"
TMPDIR="$scratch/tmpdir" bash "$seed_guard" "$base" > "$scratch/out" 2> "$scratch/err"
passed=$?
printf 'changed\n' > "$v1/a.txt"
commit modify
TMPDIR="$scratch/tmpdir" bash "$seed_guard" "$base" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$passed" -eq 0 ] && [ "$code" -eq 1 ] && [ -z "$(ls -A "$scratch/tmpdir")" ]; then pass "$label"; else fail "$label"; fi

# --- what Cargo's cache keeps ---

# cargo_tree: a workspace that has the crate `own` and depends on `third` and
# on `both`, whose name a crate of its own has too, and what it left built.
cargo_tree() {
  new_repo
  printf '[[package]]\nname = "%s"\nversion = "1.0.0"\n' own both > Cargo.lock
  printf '[[package]]\nname = "%s"\nversion = "1.0.0"\nsource = "registry+https://example.invalid"\n' third both >> Cargo.lock
  local profile path
  for profile in debug x86_64-unknown-linux-gnu/release tests/trybuild/debug; do
    mkdir -p target/$profile/{incremental/own-1,examples}
    for path in third own both own-tests; do
      mkdir -p "target/$profile/build/$path/0a1b/out" && echo built > "target/$profile/build/$path/0a1b/out/lib"
    done
    touch target/$profile/{own,own.d,.cargo-lock}
  done
  mkdir -p target/tests/trybuild/own target/tmp && touch target/tests/trybuild/own/main.rs target/links.log
  ln -s "$PWD/Cargo.lock" target/debug/a-link
  touch target/CACHEDIR.TAG target/.rustc_info.json
}
prunes() { python3 -I "$root/scripts/ci/cargo-cache-prune.py" target > "$scratch/out" 2> "$scratch/err"; code=$?; }
label="cargo-cache-prune: what is left is each profile's dependencies, whole, and what Cargo knows of rustc"
cargo_tree
prunes
want=$(printf '%s\n' .rustc_info.json CACHEDIR.TAG {debug,tests/trybuild/debug,x86_64-unknown-linux-gnu/release}/build/third/0a1b/out/lib)
if [ "$code" -eq 0 ] && [ "$(cd target && find . ! -type d | cut -c3- | LC_ALL=C sort)" = "$want" ] && [ -s Cargo.lock ]; then pass "$label"; else fail "$label"; fi
label="cargo-cache-prune: a folder made before Cargo built into it, which has no CACHEDIR.TAG, is pruned the same"
cargo_tree
rm target/CACHEDIR.TAG
prunes
want=$(printf '%s\n' .rustc_info.json {debug,tests/trybuild/debug,x86_64-unknown-linux-gnu/release}/build/third/0a1b/out/lib)
if [ "$code" -eq 0 ] && [ "$(cd target && find . ! -type d | cut -c3- | LC_ALL=C sort)" = "$want" ]; then pass "$label"; else fail "$label"; fi
label="cargo-cache-prune: a layout it does not read is an error, and not an empty cache"
cargo_tree
find target -name build -prune -exec rm -r {} + && mkdir -p target/debug/deps && touch target/debug/deps/libthird.rlib
prunes
check refused "Cargo's layout is not the one this reads"
label="cargo-cache-prune: a folder that is not Cargo's is left as it is"
cargo_tree
rm target/CACHEDIR.TAG target/.rustc_info.json
before=$(find target | LC_ALL=C sort)
prunes
if refused 'is no target folder' && [ "$(find target | LC_ALL=C sort)" = "$before" ]; then pass "$label"; else fail "$label"; fi
label="cargo-cache-prune: a folder whose only file of Cargo's is a link is left as it is"
cargo_tree
rm target/CACHEDIR.TAG target/.rustc_info.json
touch "$scratch/rustc_info" && ln -s "$scratch/rustc_info" target/.rustc_info.json
before=$(find target | LC_ALL=C sort)
prunes
if refused 'is no target folder' && [ "$(find target | LC_ALL=C sort)" = "$before" ]; then pass "$label"; else fail "$label"; fi
label="cargo-cache-prune: a profile's build that is a link is taken away, and what it leads to is left as it is"
cargo_tree
mkdir -p "$scratch/outside/third/0a1b" && echo kept > "$scratch/outside/third/0a1b/lib" && echo kept > "$scratch/outside/other"
rm -r target/debug/build && ln -s "$scratch/outside" target/debug/build
before=$(find "$scratch/outside" | LC_ALL=C sort)
prunes
if [ "$code" -eq 0 ] && [ ! -e target/debug ] && [ ! -L target/debug/build ] && [ "$(find "$scratch/outside" | LC_ALL=C sort)" = "$before" ] &&
  [ -e target/tests/trybuild/debug/build/third/0a1b/out/lib ]; then pass "$label"; else fail "$label"; fi
rm -r "$scratch/outside"
label="cargo-cache-prune: a link in the place of a file of Cargo's is taken away, and not kept in the cache"
cargo_tree
rm target/CACHEDIR.TAG && touch "$scratch/tag" && ln -s "$scratch/tag" target/CACHEDIR.TAG
prunes
if [ "$code" -eq 0 ] && [ ! -L target/CACHEDIR.TAG ] && [ -e "$scratch/tag" ] && [ -f target/.rustc_info.json ] &&
  [ -e target/debug/build/third/0a1b/out/lib ]; then pass "$label"; else fail "$label"; fi
label="cargo-cache-prune: a link to a target folder is left as it is"
cargo_tree
ln -s target target-link
before=$(find target | LC_ALL=C sort)
python3 -I "$root/scripts/ci/cargo-cache-prune.py" target-link > "$scratch/out" 2> "$scratch/err"; code=$?
if refused 'is no target folder' && [ "$(find target | LC_ALL=C sort)" = "$before" ]; then pass "$label"; else fail "$label"; fi

# --- the languages CodeQL analyzes ---

# A merge commit of a branch that writes $1 onto a base, as a pull request's
# run checks out.
merge_repo() {
  new_repo
  printf 'x\n' > base.txt
  commit base
  git checkout -q -b change
  mkdir -p "$(dirname "$1")"
  printf 'x\n' > "$1"
  commit change
  git checkout -q main
  printf 'y\n' > moved.txt
  commit moved
  git merge -q --no-ff -m merge change
}

codeql_languages="$root/scripts/ci/codeql-languages.sh"
codeql_run() { env "$@" bash "$codeql_languages" > "$scratch/out" 2> "$scratch/err"; code=$?; }
# told: the languages it printed, each with how its database is made.
told() {
  python3 -I -c 'import json, sys
said = open(sys.argv[1]).read()
assert said.startswith("languages=") and said.count("\n") == 1, said
print(*(f"{it['"'"'language'"'"']}:{it['"'"'build-mode'"'"']}" for it in json.loads(said[len("languages="):])))' "$scratch/out"
}
every='actions:none go:autobuild javascript-typescript:none python:none rust:none'
while IFS='|' read -r path want; do
  label="codeql-languages: a pull request that changes $path has '$want' analyzed"
  merge_repo "$path"
  codeql_run GITHUB_EVENT_NAME=pull_request
  if [ "$code" -eq 0 ] && [ "$(told)" = "$want" ]; then pass "$label"; else fail "$label"; fi
done <<'CASES'
.github/workflows/ci.yml|actions:none
enterprise/main.go|go:autobuild
apps/codex/go.mod|go:autobuild
go.sum|go:autobuild
go.work|go:autobuild
web/app/page.tsx|javascript-typescript:none
web/app/old.jsx|javascript-typescript:none
web/app/module.mts|javascript-typescript:none
web/app/common.cts|javascript-typescript:none
tests/proof.mjs|javascript-typescript:none
web/kernel/index.html|javascript-typescript:none
web/package-lock.json|javascript-typescript:none
scripts/x.py|python:none
crates/a/src/lib.rs|rust:none
crates/a/Cargo.toml|rust:none
Cargo.lock|rust:none
rust-toolchain.toml|rust:none
docs/go.md|
scripts/x.sh|
CASES
label="codeql-languages: everywhere but on a pull request every language is analyzed"
merge_repo docs/x.md
missing=
for event in push schedule workflow_dispatch; do
  codeql_run "GITHUB_EVENT_NAME=$event"
  [ "$code" -eq 0 ] && [ "$(told)" = "$every" ] || missing=$event
done
if [ -z "$missing" ]; then pass "$label"; else fail "$label"; fi
label="codeql-languages: a change that cannot be read is an error, and not one of no language"
new_repo && printf 'x\n' > base.txt && commit base
codeql_run GITHUB_EVENT_NAME=pull_request
if [ "$code" -ne 0 ] && [ ! -s "$scratch/out" ] && has_err 'could not be read'; then pass "$label"; else fail "$label"; fi

# --- what several machines share: a person's machine ---

# machine_cases WORKFLOW VM: the job backends-machine runs VM in one step, by
# the cases each leg of its matrix names, and each case of CASES is in exactly
# one leg, once; neither the job, but for its suite's word, nor the step
# carries an if, no step a continue-on-error, and the matrix leaves no leg out
# and is the legs alone, so every run of the suite runs them all.
machine_cases() {
  python3 -I - "$1" "$2" <<'PY'
import ast, sys, yaml
job = yaml.safe_load(open(sys.argv[1]))["jobs"]["backends-machine"]
cases = next([e.id for e in n.value.elts] for n in ast.parse(open(sys.argv[2]).read()).body
             if isinstance(n, ast.Assign) and isinstance(n.targets[0], ast.Name) and n.targets[0].id == "CASES")
if job.get("if") != "contains(format(' {0} ', inputs.suites), ' backends ')":
    print(f"backends-machine runs on a condition: {job.get('if')}")
steps = [s for s in job["steps"] if "vm.py" in s.get("run", "")]
if len(steps) != 1:
    print(f"backends-machine runs vm.py in {len(steps)} steps, not one")
for step in steps:
    if step["run"].strip() != "python3 tests/locus-backends-image/vm.py cyfr-locus:ci ${{ matrix.cases }}":
        print(f"backends-machine runs vm.py as {step['run'].strip()!r}")
    for key in ("if", "continue-on-error"):
        if key in step:
            print(f"backends-machine's step '{step['name']}' carries {key}: {step[key]}")
matrix = job["strategy"]["matrix"]
if set(matrix) != {"include"}:
    print(f"backends-machine's matrix is of {', '.join(sorted(matrix))}, not its legs alone")
legs = [str(leg.get("cases") or "").split() for leg in matrix.get("include", [])]
# With no name vm.py runs every case.
if not all(legs):
    print("a leg of backends-machine names no case")
named = [name for leg in legs for name in leg]
for name in cases:
    if named.count(name) != 1:
        print(f"the case {name} runs in {named.count(name)} legs, not one")
for name in sorted(set(named) - set(cases)):
    print(f"backends-machine names {name}, which CASES does not hold")
PY
}
# planted FILE OLD NEW: FILE with its one OLD made NEW, `\n` in either a new
# line and `\x7c` a `|`, which parts the columns of the tables below.
planted() {
  python3 -I - "$1" "$2" "$3" <<'PY'
import sys
s = open(sys.argv[1]).read()
old, new = (it.replace("\\n", "\n").replace("\\x7c", "|") for it in sys.argv[2:])
assert s.count(old) == 1, (s.count(old), old)
print(s.replace(old, new), end="")
PY
}
label="suites.yml: each case of a person's machine runs in one leg"
suites="$root/.github/workflows/suites.yml" vm="$root/tests/locus-backends-image/vm.py"
machine_cases "$suites" "$vm" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
while IFS='|' read -r kind old new want; do
  label="suites.yml: the person's machine check refuses $kind ($want)"
  planted "$suites" "$old" "$new" > "$scratch/planted.yml"
  machine_cases "$scratch/planted.yml" "$vm" > "$scratch/out" 2> "$scratch/err"
  code=$?
  if [ "$code" -eq 0 ] && grep -qxF -- "$want" "$scratch/out"; then pass "$label"; else fail "$label"; fi
done <<'CASES'
a case in no leg| keeper_stopped measurements\n| keeper_stopped\n|the case measurements runs in 0 legs, not one
the boot in no leg|cases: machine_boots |cases: |the case machine_boots runs in 0 legs, not one
a case in two legs| keeper_stopped measurements\n| keeper_stopped measurements vmm_killed\n|the case vmm_killed runs in 2 legs, not one
a case twice in one leg| keeper_stopped measurements\n| keeper_stopped measurements measurements\n|the case measurements runs in 2 legs, not one
a case that is none| keeper_stopped measurements\n| keeper_stopped measurements planted\n|backends-machine names planted, which CASES does not hold
a leg of no case|cases: guard_lost_at_start keeper_lost keeper_stopped measurements\n|cases:\n|a leg of backends-machine names no case
a step that names its own cases|vm.py cyfr-locus:ci ${{ matrix.cases }}\n|vm.py cyfr-locus:ci keeper_lost\n|backends-machine runs vm.py as 'python3 tests/locus-backends-image/vm.py cyfr-locus:ci keeper_lost'
a leg left out|        include:\n          - of: its boot|        exclude:\n          - of: its sleep\n        include:\n          - of: its boot|backends-machine's matrix is of exclude, include, not its legs alone
a step that may fail|vm.py cyfr-locus:ci ${{ matrix.cases }}\n|vm.py cyfr-locus:ci ${{ matrix.cases }}\n        continue-on-error: true\n|backends-machine's step 'Test a person's machine' carries continue-on-error: True
a step that may be passed over|vm.py cyfr-locus:ci ${{ matrix.cases }}\n|vm.py cyfr-locus:ci ${{ matrix.cases }}\n        if: matrix.runs\n|backends-machine's step 'Test a person's machine' carries if: matrix.runs
CASES

# --- the workspace's crates and the runner's checks ---

# crate_shards ROOT WORKFLOW_DIR: each package of ROOT's Cargo.toml is in one
# shard of scripts/ci/crate-shard.sh, or apart from them all, and each name there is
# a package's; suites.yml's workspace-tests, by --workspace without what is
# apart, and fast-product.yml's crates, by the packages the change selects, each
# run every shard, in one step that nothing passes over; and no step of either
# has Cargo build what is apart beside the rest.
crate_shards() {
  python3 -I - "$1" "$2" <<'PY'
import os, subprocess, sys, tomllib, yaml
root, workflows = sys.argv[1:]
load = lambda *path: tomllib.load(open(os.path.join(*path), "rb"))
packages = [load(root, member, "Cargo.toml")["package"]["name"] for member in load(root, "Cargo.toml")["workspace"]["members"]]
SHARDS = ["first", "second", "third"]
script = os.path.join(root, "scripts/ci/crate-shard.sh")
listed = lambda shard: subprocess.run([script, "--list", shard], check=True, capture_output=True, text=True).stdout.split()
apart = listed("apart")
held = [name for shard in SHARDS for name in listed(shard)] + apart
WHOLE = "--workspace" + "".join(f" --exclude {name}" for name in apart)
for name in packages:
    if held.count(name) != 1:
        print(f"the package {name} is in {held.count(name)} shards, not one")
for name in sorted(set(held) - set(packages)):
    print(f"a shard holds {name}, which is no package of the workspace")
SELECTED = "needs.classify.outputs.packages != ''"
for file, name, job_if, step_if, options in (
    ("suites.yml", "workspace-tests", "contains(format(' {0} ', inputs.suites), ' workspace ')", None, WHOLE),
    ("fast-product.yml", "crates", None, SELECTED, "${{ steps.crates.outputs.options }}"),
):
    job = yaml.safe_load(open(os.path.join(workflows, file)))["jobs"][name]
    if job.get("if") != job_if:
        print(f"{file} {name} runs on a condition: {job.get('if')}")
    if job["strategy"]["matrix"] != {"shard": SHARDS}:
        print(f"{file} {name} runs on {job['strategy']['matrix']}, not on each shard once")
    steps = [s for s in job["steps"] if "crate-shard.sh" in s.get("run", "")]
    want = "scripts/ci/crate-shard.sh ${{ matrix.shard }} " + options
    if [s["run"].strip() for s in steps] != [want]:
        print(f"{file} {name} tests by {[s['run'].strip() for s in steps]}, not by {want}")
    for step in steps:
        if step.get("if") != step_if or "continue-on-error" in step:
            print(f"{file} {name}'s step '{step['name']}' may be passed over or fail")
for file in ("suites.yml", "fast-product.yml"):
    for name, job in yaml.safe_load(open(os.path.join(workflows, file)))["jobs"].items():
        # One that calls suites.yml has no steps, and its job there has.
        for step in job.get("steps", []):
            for line in str(step.get("run", "")).splitlines():
                # The native client's workspace is its own.
                if "--workspace" in line and WHOLE not in line and "apps/prism/" not in line:
                    print(f"{file} {name}'s step '{step['name']}' builds what is apart beside the rest")
PY
}
# shard_tree: a tree of what crate_shards reads, copied from this one.
shard_tree() {
  rm -rf "$scratch/shards" && mkdir -p "$scratch/shards/scripts/ci" "$scratch/shards/workflows"
  cp "$root/Cargo.toml" "$scratch/shards/"
  (cd "$root" && cp --parents apps/locus/runner/Cargo.toml contracts/gen/Cargo.toml crates/*/Cargo.toml crates/bridges/*/Cargo.toml "$scratch/shards/")
  cp "$root/scripts/ci/crate-shard.sh" "$scratch/shards/scripts/ci/"
  cp "$root/.github/workflows/suites.yml" "$root/.github/workflows/fast-product.yml" "$scratch/shards/workflows/"
}
label="crate-shard.sh: each package of the workspace is tested on one machine of the three"
crate_shards "$root" "$root/.github/workflows" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
while IFS='|' read -r kind file old new want; do
  label="crate-shard.sh: the shards' check refuses $kind ($want)"
  shard_tree
  planted "$scratch/shards/$file" "$old" "$new" > "$scratch/planted" && cat "$scratch/planted" > "$scratch/shards/$file"
  crate_shards "$scratch/shards" "$scratch/shards/workflows" > "$scratch/out" 2> "$scratch/err"
  code=$?
  if [ "$code" -eq 0 ] && grep -qxF -- "$want" "$scratch/out"; then pass "$label"; else fail "$label"; fi
done <<'CASES'
a package in no shard|scripts/ci/crate-shard.sh| opus prima | prima |the package opus is in 0 shards, not one
a package in two|scripts/ci/crate-shard.sh| opus prima | opus prima cyfrd |the package cyfrd is in 2 shards, not one
a package apart and in a shard|scripts/ci/crate-shard.sh|echo cyfr-runner|echo cyfr-runner opus|the package opus is in 2 shards, not one
a name that is no package's|scripts/ci/crate-shard.sh| opus prima | opus prima planted |a shard holds planted, which is no package of the workspace
a new package that nobody placed|crates/prima/Cargo.toml|name = "prima"|name = "prima-two"|the package prima-two is in 0 shards, not one
a suite of two shards|workflows/suites.yml|shard: [first, second, third]|shard: [first, second]|suites.yml workspace-tests runs on {'shard': ['first', 'second']}, not on each shard once
a fast lane of one shard|workflows/fast-product.yml|shard: [first, second, third]|shard: [second]|fast-product.yml crates runs on {'shard': ['second']}, not on each shard once
a suite of fewer packages|workflows/suites.yml|{{ matrix.shard }} --workspace --exclude cyfr-runner\n|{{ matrix.shard }} -p opus\n|suites.yml workspace-tests tests by ['scripts/ci/crate-shard.sh ${{ matrix.shard }} -p opus'], not by scripts/ci/crate-shard.sh ${{ matrix.shard }} --workspace --exclude cyfr-runner
lints of all the crates together|workflows/suites.yml|--workspace --exclude cyfr-runner --all-targets|--workspace --all-targets|suites.yml workspace's step 'Lint every crate' builds what is apart beside the rest
a main that builds all of them together|workflows/fast-product.yml|options='--workspace --exclude cyfr-runner'|options=--workspace|fast-product.yml crates's step 'Check which crates to build' builds what is apart beside the rest
a shard that may fail|workflows/suites.yml|{{ matrix.shard }} --workspace --exclude cyfr-runner\n|{{ matrix.shard }} --workspace --exclude cyfr-runner\n        continue-on-error: true\n|suites.yml workspace-tests's step 'Test this shard's crates' may be passed over or fail
CASES

# What Cargo hands the script runs where its package is of the shard, says
# whose it is where not, and is refused where it is no shard's.
shard_runs() { CARGO_PKG_NAME=$2 run "$root/scripts/ci/crate-shard.sh" --run "$1" sh -c 'echo ran "$@"; exit 7' - an-argument; }
label="crate-shard.sh: a program of the shard runs, with its arguments and its own status"
shard_runs first opus
if [ "$code" -eq 7 ] && [ "$(cat "$scratch/out")" = 'ran an-argument' ]; then pass "$label"; else fail "$label"; fi
shard_runs third sanctum
label="crate-shard.sh: a program of the third shard runs in it"
if [ "$code" -eq 7 ] && [ "$(cat "$scratch/out")" = 'ran an-argument' ]; then pass "$label"; else fail "$label"; fi
label="crate-shard.sh: a program of another shard does not, and is said to be another's"
shard_runs second opus
if [ "$code" -eq 0 ] && [ "$(cat "$scratch/out")" = 'opus is of another shard' ]; then pass "$label"; else fail "$label"; fi
label="crate-shard.sh: a program of no shard is refused"
shard_runs first planted
check refused 'planted is in no shard'

# runner_parts WORKFLOW: the legs of suites.yml's job runner are together what
# scripts/runner.sh's check is, each part in one leg.
runner_parts() {
  python3 -I - "$1" <<'PY'
import sys, yaml
job = yaml.safe_load(open(sys.argv[1]))["jobs"]["runner"]
if job.get("if") != "contains(format(' {0} ', inputs.suites), ' runner ')":
    print(f"runner runs on a condition: {job.get('if')}")
if set(job["strategy"]["matrix"]) != {"include"}:
    print("runner's matrix is not its legs alone")
parts = sorted(part for leg in job["strategy"]["matrix"]["include"] for part in leg["parts"].split())
if parts != ["lint", "single", "test"]:
    print(f"runner's legs run {', '.join(parts)}, not each of lint, single and test once")
steps = [s for s in job["steps"] if "scripts/runner.sh" in s.get("run", "")]
if len(steps) != 1 or steps[0].get("env") != {"PARTS": "${{ matrix.parts }}"} or {"if", "continue-on-error"} & set(steps[0]):
    print("runner does not run its leg's parts in one step that nothing passes over")
PY
}
label="suites.yml: each of the runner's checks runs in one leg"
runner_parts "$suites" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
while IFS='|' read -r kind old new want; do
  label="suites.yml: the runner's check refuses $kind ($want)"
  planted "$suites" "$old" "$new" > "$scratch/planted.yml"
  runner_parts "$scratch/planted.yml" > "$scratch/out" 2> "$scratch/err"
  code=$?
  if [ "$code" -eq 0 ] && grep -qxF -- "$want" "$scratch/out"; then pass "$label"; else fail "$label"; fi
done <<'CASES'
a part in no leg|parts: lint single\n|parts: lint\n|runner's legs run lint, test, not each of lint, single and test once
a part that may fail|          PARTS: ${{ matrix.parts }}\n|          PARTS: ${{ matrix.parts }}\n        continue-on-error: true\n|runner does not run its leg's parts in one step that nothing passes over
CASES

# --- the jobs others need ---

# needed_run WORKFLOW: a job that is passed over has those that need it passed
# over too, and a run whose jobs were passed over is green. So each word that
# starts a job starts every job it needs, and none of them has a condition but
# such words.
needed_run() {
  python3 -I - "$1" <<'PY'
import re, sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
WORD = re.compile(r"contains\(format\(' \{0\} ', inputs\.suites\), ' ([a-z-]+) '\)")
words = {}
for name, job in jobs.items():
    each = [WORD.fullmatch(part) for part in str(job.get("if")).split(" || ")]
    if not all(each):
        print(f"{name} runs on {job.get('if')}, which is not its suites' words alone")
    words[name] = {found[1] for found in each if found}
for name, job in jobs.items():
    needs = job.get("needs") or []
    for needed in [needs] if isinstance(needs, str) else needs:
        for word in sorted(words[name] - words[needed]):
            print(f"{name} runs by '{word}', and {needed}, which it needs, does not")
PY
}
label="suites.yml: a word that starts a job starts every job it needs"
needed_run "$suites" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
while IFS='|' read -r kind old new want; do
  label="suites.yml: the check of what is needed refuses $kind ($want)"
  planted "$suites" "$old" "$new" > "$scratch/planted.yml"
  needed_run "$scratch/planted.yml" > "$scratch/out" 2> "$scratch/err"
  code=$?
  if [ "$code" -eq 0 ] && grep -qxF -- "$want" "$scratch/out"; then pass "$label"; else fail "$label"; fi
done <<'CASES'
a suite that does not start the home's image|, ' compose ') \x7c\x7c contains|, ' composed ') \x7c\x7c contains|compose-core-a runs by 'compose', and home-image, which it needs, does not
a needed job that may be passed over|  update-plan:\n    name: An older home, chosen\n    if: contains(|  update-plan:\n    name: An older home, chosen\n    if: github.ref == 'refs/heads/main' && contains(|update runs by 'update', and update-plan, which it needs, does not
CASES

# --- what lets a check pass ---

# fixture_workflow NAME: writes $scratch/fixture/NAME.yml from stdin, in a
# directory holding that one workflow (rm'd first), for the planted cases.
fixture_workflow() {
  rm -rf "$scratch/fixture" && mkdir -p "$scratch/fixture" && cat > "$scratch/fixture/$1.yml"
}

# trivy_scans WORKFLOW_DIR: every aquasecurity/trivy-action step of every
# workflow pins its trivy release (`version: vX.Y.Z`), all the same one (a
# step with no version installs whatever trivy is latest), fails on a
# finding (exit-code 1) and reads only inputs this check knows. An image
# scan (image-ref) fails on CRITICAL and HIGH, fixed or not yet fixable
# alike (ignore-unfixed), past .trivyignore.yaml's exceptions alone; a
# repository scan (scan-type fs) reads the whole tree, a secret scan
# failing on any secret and a misconfiguration scan on CRITICAL and HIGH
# past .trivyignore.yaml's exceptions. Each error is a line.
trivy_scans() {
  python3 -I - "$1" <<'PY'
import glob, os, re, sys, yaml
INPUTS = {"version", "cache", "image-ref", "scan-type", "scan-ref", "scanners", "format", "exit-code", "severity",
          "ignore-unfixed", "trivyignores"}
IMAGE = {"severity": "CRITICAL,HIGH", "ignore-unfixed": "true", "trivyignores": ".trivyignore.yaml"}
FS = {"secret": {}, "misconfig": {"severity": "CRITICAL,HIGH", "trivyignores": ".trivyignore.yaml"}}
pins = set()
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.yml"))):
    for job, body in (yaml.safe_load(open(path)).get("jobs") or {}).items():
        for step in body.get("steps") or []:
            if str(step.get("uses", "")).split("@")[0] != "aquasecurity/trivy-action":
                continue
            where = f"{os.path.basename(path)} {job}: '{step.get('name', 'a trivy-action step')}'"
            given = {k: str(v).lower() if isinstance(v, bool) else str(v) for k, v in (step.get("with") or {}).items()}
            version = given.get("version", "")
            if re.fullmatch(r"v\d+\.\d+\.\d+", version):
                pins.add(version)
            else:
                print(f"{where} pins {version or 'no version'}, not one vX.Y.Z")
            for k in sorted(set(given) - INPUTS):
                print(f"{where} sets {k}, an input this check does not read")
            if given.get("exit-code") != "1":
                print(f"{where} exits {given.get('exit-code', 'with no exit-code')} on a finding, not 1")
            if "image-ref" in given:
                want = IMAGE
                if given.get("scan-type", "image") != "image" or "scanners" in given:
                    print(f"{where} scans an image as {given.get('scan-type')} {given.get('scanners', '')}".rstrip())
            elif given.get("scan-type") == "fs" and given.get("scanners") in FS:
                want = FS[given["scanners"]]
                if given.get("scan-ref", ".") != ".":
                    print(f"{where} scans {given['scan-ref']}, not the whole tree")
            else:
                print(f"{where} is neither an image scan nor a secret or misconfiguration scan of the tree")
                continue
            for k in ("severity", "ignore-unfixed", "trivyignores"):
                if given.get(k) != want.get(k):
                    print(f"{where} sets {k} to {given.get(k, 'nothing')}, not {want.get(k, 'nothing')}")
if len(pins) > 1:
    print(f"the trivy-action steps pin {', '.join(sorted(pins))}, not one release")
if not pins:
    print("no trivy-action step pins a release")
PY
}
label="workflows: every trivy scan pins one release, fails on a finding, and reads what it should"
trivy_scans "$root/.github/workflows" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
# trivy_fixture [EDIT]: a workflow of one image scan, one secret scan and
# one misconfiguration scan, each as the check wants it, with EDIT (a sed
# expression) applied.
trivy_fixture() {
  fixture_workflow scans <<'YML'
jobs:
  image:
    steps:
      - name: Scan the image
        uses: aquasecurity/trivy-action@0000000000000000000000000000000000000000
        with:
          version: v1.2.3
          image-ref: fixture:ci
          format: table
          exit-code: '1'
          severity: CRITICAL,HIGH
          ignore-unfixed: true
          trivyignores: .trivyignore.yaml
  repo:
    steps:
      - name: Secret scan
        uses: aquasecurity/trivy-action@0000000000000000000000000000000000000000
        with:
          version: v1.2.3
          scan-type: fs
          scanners: secret
          format: table
          exit-code: '1'
      - name: Misconfiguration scan
        uses: aquasecurity/trivy-action@0000000000000000000000000000000000000000
        with:
          version: v1.2.3
          scan-type: fs
          scanners: misconfig
          format: table
          exit-code: '1'
          severity: CRITICAL,HIGH
          trivyignores: .trivyignore.yaml
YML
  [ -z "${1:-}" ] || sed -i -e "$1" "$scratch/fixture/scans.yml"
}
label="workflows: the trivy check passes the fixture's three scans"
trivy_fixture
trivy_scans "$scratch/fixture" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
while IFS='|' read -r kind edit want; do
  label="workflows: the trivy check refuses $kind ($want)"
  trivy_fixture "$edit"
  trivy_scans "$scratch/fixture" > "$scratch/out" 2> "$scratch/err"
  code=$?
  if [ "$code" -eq 0 ] && grep -qxF -- "$want" "$scratch/out"; then pass "$label"; else fail "$label"; fi
done <<'CASES'
a step with no version|0,/version: v1.2.3/{/version: v1.2.3/d}|scans.yml image: 'Scan the image' pins no version, not one vX.Y.Z
a second release|/name: Misconfiguration scan/,/version:/s/version: v1.2.3/version: v1.2.4/|the trivy-action steps pin v1.2.3, v1.2.4, not one release
a scan that passes on a finding|0,/exit-code: '1'/s/exit-code: '1'/exit-code: '0'/|scans.yml image: 'Scan the image' exits 0 on a finding, not 1
an image scan that lets HIGH through|0,/severity: CRITICAL,HIGH/s/severity: CRITICAL,HIGH/severity: CRITICAL/|scans.yml image: 'Scan the image' sets severity to CRITICAL, not CRITICAL,HIGH
an image scan that drops the unfixed|/ignore-unfixed: true/d|scans.yml image: 'Scan the image' sets ignore-unfixed to nothing, not true
a secret scan given a floor|/scanners: secret/a\          severity: CRITICAL|scans.yml repo: 'Secret scan' sets severity to CRITICAL, not nothing
a misconfiguration scan with another ignore file|$s/trivyignores: .trivyignore.yaml/trivyignores: other.yaml/|scans.yml repo: 'Misconfiguration scan' sets trivyignores to other.yaml, not .trivyignore.yaml
a repository scan of one directory|/scanners: secret/a\          scan-ref: apps|scans.yml repo: 'Secret scan' scans apps, not the whole tree
an input the check does not read|/scanners: secret/a\          skip-dirs: apps|scans.yml repo: 'Secret scan' sets skip-dirs, an input this check does not read
CASES

# advisory_steps WORKFLOW_DIR: no job sets continue-on-error, and a step
# sets it only as an advisory check does, informational exactly when
# scripts/ci/world-checks.sh says so (WORLD below, in a job that runs that
# script in an earlier step with id world). Any other continue-on-error lets a
# failed check pass. Each error is a line.
advisory_steps() {
  python3 -I - "$1" <<'PY'
import glob, os, sys, yaml
WORLD = "${{ steps.world.outputs.informational == 'true' }}"
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.yml"))):
    wf = os.path.basename(path)
    for job, body in (yaml.safe_load(open(path)).get("jobs") or {}).items():
        if "continue-on-error" in body:
            print(f"{wf} {job}: the job sets continue-on-error")
        world = False
        for step in body.get("steps") or []:
            where = f"{wf} {job}: '{step.get('name', step.get('uses', 'a step'))}'"
            if "continue-on-error" in step:
                value = step["continue-on-error"]
                if value != WORLD:
                    print(f"{where} sets continue-on-error: {value}")
                elif not world:
                    print(f"{where} is advisory with no world-checks step before it")
            if step.get("id") == "world" and str(step.get("run", "")).strip() == "scripts/ci/world-checks.sh":
                world = True
PY
}
label="workflows: a failed check fails its job, save an advisory check the world checks release"
advisory_steps "$root/.github/workflows" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
# advisory_fixture [EDIT]: a job whose scan is advisory after its world
# step, with EDIT applied.
advisory_fixture() {
  fixture_workflow release <<'YML'
jobs:
  image:
    steps:
      - name: Whether the advisory checks block this run
        id: world
        run: scripts/ci/world-checks.sh
      - name: Scan the image
        continue-on-error: ${{ steps.world.outputs.informational == 'true' }}
        run: "true"
      - name: Run the suite
        run: "true"
YML
  [ -z "${1:-}" ] || sed -i -e "$1" "$scratch/fixture/release.yml"
}
label="workflows: the advisory check passes the fixture's advisory scan"
advisory_fixture
advisory_steps "$scratch/fixture" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
while IFS='|' read -r kind edit want; do
  label="workflows: the advisory check refuses $kind ($want)"
  advisory_fixture "$edit"
  advisory_steps "$scratch/fixture" > "$scratch/out" 2> "$scratch/err"
  code=$?
  if [ "$code" -eq 0 ] && grep -qxF -- "$want" "$scratch/out"; then pass "$label"; else fail "$label"; fi
done <<'CASES'
a scan that always passes|s/continue-on-error: \${{ steps.world.outputs.informational == 'true' }}/continue-on-error: true/|release.yml image: 'Scan the image' sets continue-on-error: True
a suite that may fail|/name: Run the suite/a\        continue-on-error: true|release.yml image: 'Run the suite' sets continue-on-error: True
an advisory step with no world step|/id: world/d|release.yml image: 'Scan the image' is advisory with no world-checks step before it
a job that may fail|/^  image:/a\    continue-on-error: true|release.yml image: the job sets continue-on-error
CASES

# npm_audit SCRIPT TREE: security.yml's audit step, its script SCRIPT run
# in TREE with a stand-in for scripts/security-scan.sh, audits every
# package-lock.json TREE tracks outside seed/entries once, each with an
# audit level no laxer than high, and fails when one audit fails; without
# one of the two that ship it fails. Each error is a line.
NPM_STEP="Audit every lockfile but a tincture's"
NPM_SHIPPED='web/prism apps/locus/keeper/cmd/cyfr-claude-code/sdk'
npm_audit_script() { # WORKFLOW: the npm-audit job's audit step's script
  python3 -I - "$1" "$NPM_STEP" <<'PY'
import sys, yaml
job = yaml.safe_load(open(sys.argv[1]))["jobs"]["npm-audit"]
print(next(s["run"] for s in job["steps"] if s.get("name") == sys.argv[2]))
PY
}
npm_audit() {
  local script=$1 tree=$2 ws="$scratch/npm-ws" want got status
  rm -rf "$ws" && mkdir -p "$ws/scripts"
  printf '#!/usr/bin/env bash\necho "$PWD|$*" >> "%s/calls"\n[ "${NPM_FAIL:-}" != "$PWD" ]\n' "$ws" > "$ws/scripts/security-scan.sh"
  want=$(git -C "$tree" ls-files '*package-lock.json' ':!seed/entries' | sed "s|^|$tree/|; s|/package-lock.json$||" | sort)
  status=0; (cd "$tree" && GITHUB_WORKSPACE="$ws" bash -c "$script") >/dev/null 2>&1 || status=$?
  [ "$status" = 0 ] || echo "the audit step exited $status with every audit passing"
  got=$(cut -d'|' -f1 "$ws/calls" 2>/dev/null | sort)
  [ "$got" = "$want" ] || echo "the audit step audited $(printf '%s' "$got" | grep -c .) of $(printf '%s\n' "$want" | grep -c .) lockfiles"
  while IFS='|' read -r dir args; do
    case "$args " in
      "npm audit "*"--audit-level=critical "* | "npm audit "*"--audit-level critical "* | "npm audit "*"--audit-level=none "* | \
        "npm audit "*"--audit-level none "*) echo "$dir is audited at a laxer level: $args" ;;
      "npm audit "*) ;;
      *) echo "$dir is audited by something other than npm audit: $args" ;;
    esac
  done < "$ws/calls"
  rm -f "$ws/calls"
  status=0; (cd "$tree" && NPM_FAIL="$(printf '%s\n' "$want" | head -n 1)" GITHUB_WORKSPACE="$ws" bash -c "$script") >/dev/null 2>&1 || status=$?
  [ "$status" != 0 ] || echo "the audit step passed with an audit failing"
  for missing in $NPM_SHIPPED; do
    npm_tree "$scratch/npm-less" "$missing"
    status=0; (cd "$scratch/npm-less" && GITHUB_WORKSPACE="$ws" bash -c "$script") >/dev/null 2>&1 || status=$?
    [ "$status" != 0 ] || echo "the audit step passed without $missing's lockfile"
  done
}
# npm_tree DIR [WITHOUT]: a repository at DIR with the two lockfiles that ship,
# but WITHOUT, one that does not, and a tincture's.
npm_tree() {
  local d
  rm -rf "$1" && git init -q -b main "$1"
  for d in $NPM_SHIPPED web/account seed/entries/local/t/a/1.0.0; do
    [ "$d" != "${2:-}" ] || continue
    mkdir -p "$1/$d" && echo '{}' > "$1/$d/package-lock.json"
  done
  git -C "$1" add -A
}
npm_audit_script "$root/.github/workflows/security.yml" > "$scratch/npm-step.sh" || fail "security.yml has no npm-audit step '$NPM_STEP'"
label="security.yml: the npm audit reads every lockfile but a tincture's and fails on a failed audit"
npm_audit "$(cat "$scratch/npm-step.sh")" "$root" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
# The step's script with a protection taken out.
npm_tree "$scratch/npm-tree"
while IFS='#' read -r kind old new want; do
  label="security.yml: the npm audit check refuses $kind ($want)"
  python3 -I - "$scratch/npm-step.sh" "$old" "$new" > "$scratch/npm-planted.sh" <<'PY'
import sys
s = open(sys.argv[1]).read()
old, new = sys.argv[2].replace("\\n", "\n"), sys.argv[3].replace("\\n", "\n")
assert s.count(old) == 1, old
print(s.replace(old, new), end="")
PY
  npm_audit "$(cat "$scratch/npm-planted.sh")" "$scratch/npm-tree" > "$scratch/out" 2> "$scratch/err"
  code=$?
  if [ "$code" -eq 0 ] && grep -qF -- "$want" "$scratch/out"; then pass "$label"; else fail "$label"; fi
done <<'CASES'
a step that audits one lockfile#for lock in "${locks[@]}"; do#for lock in "${locks[0]}"; do#the audit step audited 1 of 3 lockfiles
a step at a laxer level#--audit-level=high#--audit-level=critical#is audited at a laxer level
a step that passes on a failed audit#) || status=1#) || :#the audit step passed with an audit failing
a step that asks for one of the two that ship#for shipped in web/prism apps/locus/keeper/cmd/cyfr-claude-code/sdk; do#for shipped in web/prism; do#the audit step passed without apps/locus/keeper/cmd/cyfr-claude-code/sdk's lockfile
a step that audits what is in no image# ':!seed/entries'##the audit step audited 4 of 3 lockfiles
CASES

# --- the image builds' layer cache ---

# cache_boundary WORKFLOW_DIR: the layer cache's credential is one
# workflow's. No workflow asks for packages: write (nor write-all) but
# layer-cache.yml's writer, release.yml's publishing jobs and names.yml, which
# gives a published release's images their names; no other
# workflow writes a layer cache, neither by a cache-to of its own nor by
# .github/actions/image-build with write other than 'false'; and
# layer-cache.yml runs on a push to main and on a schedule, nothing else,
# its first step reads main's head and every later step runs only when the
# run's commit is that head, so no rerun of an older commit writes. Each
# error is a line.
cache_boundary() {
  python3 -I - "$1" <<'PY'
import glob, os, sys, yaml
WRITERS = {("layer-cache.yml", "write"), ("names.yml", "names"), *(("release.yml", job) for job in ("images", "hosting", "merge", "names"))}
def writes_packages(perms):
    return perms == "write-all" or (isinstance(perms, dict) and perms.get("packages") == "write")
# GitHub runs a workflow file of either extension.
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.yml")) + glob.glob(os.path.join(sys.argv[1], "*.yaml"))):
    wf = os.path.basename(path)
    doc = yaml.safe_load(open(path)) or {}
    if writes_packages(doc.get("permissions")):
        print(f"{wf}: the workflow asks for packages: write")
    for job, body in (doc.get("jobs") or {}).items():
        if writes_packages(body.get("permissions")) and (wf, job) not in WRITERS:
            print(f"{wf} {job}: the job asks for packages: write")
        if wf == "layer-cache.yml":
            continue
        for step in body.get("steps") or []:
            where = f"{wf} {job}: '{step.get('name', step.get('uses', 'a step'))}'"
            given = step.get("with") or {}
            if "cache-to" in given:
                print(f"{where} writes a layer cache")
            if step.get("uses") == "./.github/actions/image-build" and str(given.get("write")) != "false":
                print(f"{where} builds with write {given.get('write')}, not 'false'")
    if wf == "layer-cache.yml":
        # PyYAML reads the bare key on as True.
        on = doc.get("on", doc.get(True))
        if not (isinstance(on, dict) and set(on) == {"push", "schedule"} and on["push"] == {"branches": ["main"]}
                and isinstance(on["schedule"], list) and on["schedule"]):
            print(f"layer-cache.yml runs on {on}, not a push to main and a schedule alone")
        for job, body in (doc.get("jobs") or {}).items():
            steps = body.get("steps") or []
            first = str(steps[0].get("run", "")) if steps and steps[0].get("id") == "main" else ""
            if "git ls-remote" not in first or '[ "$head" = "$GITHUB_SHA" ]' not in first:
                print(f"layer-cache.yml {job}: its first step does not compare the run's commit with main's head")
            for step in steps[1:]:
                if "steps.main.outputs.head == 'true'" not in str(step.get("if", "")):
                    print(f"layer-cache.yml {job}: '{step.get('name', step.get('uses', 'a step'))}' runs off main's head")
PY
}
label="workflows: only the layer cache's writer and release's publishing write a package, and only the writer writes the cache"
cache_boundary "$root/.github/workflows" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
while IFS='|' read -r kind wf body want; do
  label="workflows: the layer cache's boundary check refuses $kind"
  rm -rf "$scratch/fixture" && mkdir -p "$scratch/fixture" && printf '%b' "$body" > "$scratch/fixture/$wf"
  cache_boundary "$scratch/fixture" > "$scratch/out" 2> "$scratch/err"
  code=$?
  if [ "$code" -eq 0 ] && grep -qxF -- "$want" "$scratch/out"; then pass "$label"; else fail "$label"; fi
done <<'CASES'
a suite that writes a package|suites.yml|jobs:\n  image:\n    permissions:\n      packages: write\n    steps: []\n|suites.yml image: the job asks for packages: write
a release build that writes a cache|release.yml|jobs:\n  images:\n    steps:\n      - name: Build\n        with:\n          cache-to: type=registry,ref=example/cache:app\n|release.yml images: 'Build' writes a layer cache
a writer a pull request starts|layer-cache.yml|on:\n  push:\n    branches: [main]\n  schedule:\n    - cron: '7 0 * * *'\n  pull_request:\njobs: {}\n|layer-cache.yml runs on {'push': {'branches': ['main']}, 'schedule': [{'cron': '7 0 * * *'}], 'pull_request': None}, not a push to main and a schedule alone
a write off main's head|layer-cache.yml|on:\n  push:\n    branches: [main]\n  schedule:\n    - cron: '7 * * * *'\njobs:\n  write:\n    steps:\n      - id: main\n        run: git ls-remote origin; [ "$head" = "$GITHUB_SHA" ]\n      - name: Write the layer cache\n        uses: ./.github/actions/image-build\n|layer-cache.yml write: 'Write the layer cache' runs off main's head
a layer cache that never reads main's head|layer-cache.yml|on:\n  push:\n    branches: [main]\n  schedule:\n    - cron: '7 * * * *'\njobs:\n  write:\n    steps:\n      - name: Write the layer cache\n        uses: ./.github/actions/image-build\n|layer-cache.yml write: its first step does not compare the run's commit with main's head
a .yaml workflow that writes a package|plant.yaml|jobs:\n  image:\n    permissions:\n      packages: write\n    steps: []\n|plant.yaml image: the job asks for packages: write
CASES

# --- a step that pipes ends as what it runs did ---

# piped WORKFLOW...: each step that hands on what a program says through tee,
# and ends 0 whatever that one ended with: GitHub gives a `run` no pipefail
# unless a shell is named.
piped() {
  python3 -I - "$@" <<'PY'
import re, sys, yaml
for path in sys.argv[1:]:
    wf = yaml.safe_load(open(path))
    for name, job in wf["jobs"].items():
        shells = [((it.get("defaults") or {}).get("run") or {}).get("shell") for it in (job, wf)]
        for step in job.get("steps", []):
            run = str(step.get("run", ""))
            # What the shell alone says does not fail. Of a block it may be more.
            said = re.findall(r"^(?! *echo\b).*\| *tee\b", run, re.M)
            if said and "pipefail" not in run and "bash" not in (step.get("shell"), *shells):
                print(f"{path.rsplit('/', 1)[-1]} {name}'s step '{step.get('name')}' passes whatever it pipes ended with")
PY
}
label="workflows: a step that pipes into tee ends as what it runs did"
piped "$root"/.github/workflows/*.y*ml > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
label="workflows: the piped steps' check refuses one without pipefail"
planted "$root/.github/workflows/fast-product.yml" '          set -o pipefail\n          python3 -I scripts/measure/measure.py links' '          python3 -I scripts/measure/measure.py links' > "$scratch/piped.yml"
piped "$scratch/piped.yml" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && grep -qxF "piped.yml rules's step 'Check how long the links took' passes whatever it pipes ended with" "$scratch/out"; then pass "$label"; else fail "$label"; fi

label="workflows: the piped steps' check refuses a block without it"
sed 's/set -euo pipefail/set -eu/' "$root/.github/workflows/fast-product.yml" > "$scratch/piped.yml"
piped "$scratch/piped.yml" > "$scratch/out" 2> "$scratch/err"
code=$?
blocks=$(grep -cE '^ *\{ echo .*\| *tee' "$root/.github/workflows/fast-product.yml")
if [ "$code" -eq 0 ] && [ "$blocks" -gt 0 ] && [ "$(wc -l < "$scratch/out")" -ge "$blocks" ]; then pass "$label"; else fail "$label"; fi

# --- the proofs' run prefix ---

# run_prefixes ROOT: every script that names what it makes after its run
# reads PROOF_RUN_PREFIX in the expressions that name it, and no tracked
# script or program under ROOT's tests/, scripts/, apps/ or enterprise/ makes a folder named
# cyfr-... without the prefix before it, by mktemp or what Python and Node
# have for it, nor names a run of its own cyfr-...-$$ without it. Each error is
# a line. Read as text, it passes a new `docker run` or `docker create` with no
# --name under the prefix, whose container then outlives a killed run.
# FILE:EXPRESSION, each a script and the expression that names what it makes.
PREFIX_SPECS=(
  'tests/compose-proof/run.sh:RUN="${PROOF_RUN_PREFIX:-}cyfr-compose-proof-'
  'tests/compose-proof/run.sh:STANDIN_IMAGE="${PROOF_RUN_PREFIX:-}cyfr-tailscale-standin:'
  'tests/tailnet-real/run.sh:STANDIN="${PROOF_RUN_PREFIX:-}cyfr-tailscale-standin:'
  'tests/slice-proof/stack.mjs:const name = `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-slice-'
  'enterprise/test/boot.sh:project=${PROOF_RUN_PREFIX:-}cyfr-hostd-boot-'
  'tests/update-proof/run.sh:RUN="${PROOF_RUN_PREFIX:-$(run_names_prefix "$ROOT")}update-proof-'
  'tests/compose-proof/tailscale-standin/proof.sh:RUN="${PROOF_RUN_PREFIX:-}cyfr-standin-proof-'
  'tests/compose-proof/tailscale-standin/proof.sh:IMAGE="${PROOF_RUN_PREFIX:-}cyfr-tailscale-standin:'
  'tests/handle-proof/front.sh:FRONT="${PROOF_RUN_PREFIX:-}cyfr-handle-front-'
  'tests/proxy-hsts/run.sh:RUN="${PROOF_RUN_PREFIX:-}cyfr-proxy-hsts-'
  'tests/handle-proof/run.sh:RUN="${PROOF_RUN_PREFIX:-}cyfr-handle-proof-'
  'tests/publish-proof/run.sh:RUN="${PROOF_RUN_PREFIX:-}cyfr-publish-proof-'
  'tests/identity-proof/lib.sh:WORLD="${PROOF_RUN_PREFIX:-}cyfr-$PROOF-world-'
  'tests/multi-home-smoke/hosted.sh:HOSTED_NAME="${PROOF_RUN_PREFIX:-}cyfr-hosted-'
  'tests/release-boot/enterprise-image.sh:READ="${PROOF_RUN_PREFIX:-}hosting-image-'
  'tests/release-boot/release.sh:BOOT_RUN="${PROOF_RUN_PREFIX:-}cyfr-boot-'
  'tests/browser/harness.sh:${PROOF_RUN_PREFIX:+--name "${PROOF_RUN_PREFIX}cyfr-playwright-$$-'
  'tests/imagesuite.py:PROJECT_PREFIX = os.environ.get("PROOF_RUN_PREFIX", "")'
  'tests/imagesuite.py:tempfile.mkdtemp(prefix=PROJECT_PREFIX + prefix)'
)
run_prefixes() {
  local spec f want unprefixed
  for spec in "${PREFIX_SPECS[@]}"; do
    f=${spec%%:*} want=${spec#*:}
    grep -qF -- "$want" "$1/$f" || echo "$f names what it makes without the run prefix: no $want"
  done
  # The logs and the evidence of a run are kept for people, under names that
  # the janitor knows (run_names_left), and install.sh is nobody's run here.
  unprefixed=$(cd "$1" && git grep -nE '(mktemp|mkdtemp|mkdtempSync|TemporaryDirectory)\b.*[/"'"'"'`]cyfr-|^ *(const )?[A-Za-z_]+ ?= ?["`]?cyfr-[a-z0-9-]+[-:]\$(\$|RUN\b|\{(RUN|process\.pid)\b)' -- tests scripts apps enterprise |
    grep -vE 'PROOF_RUN_PREFIX|prefix=RUN \+|cyfr-(stage|evidence)\.|^tests/ci-guards-test.sh:') || :
  [ -z "$unprefixed" ] || echo "what a run makes is named without the run prefix: $unprefixed"
}
label="proofs: the scripts that name what they make after their run read PROOF_RUN_PREFIX for it"
run_prefixes "$root" > "$scratch/out" 2> "$scratch/err"
code=$?
if [ "$code" -eq 0 ] && quiet; then pass "$label"; else fail "$label"; fi
# Planted, in a repository holding the scripts' copies: the HSTS proof's
# run named under no prefix, and a script making an unprefixed directory.
new_repo
for spec in "${PREFIX_SPECS[@]}"; do f=${spec%%:*}; mkdir -p "$(dirname "$f")" && cp "$root/$f" "$f"; done
sed -i 's/RUN="${PROOF_RUN_PREFIX:-}cyfr-proxy-hsts-/RUN="cyfr-proxy-hsts-/' tests/proxy-hsts/run.sh
printf 'd=$(mktemp -d "${TMPDIR:-/tmp}/%s")\n' cyfr-planted.XXXXXX > tests/planted.sh
printf 'tmp=${TMPDIR:-/tmp}\nd=$(mktemp -d "${tmp%%/}/%s")\n' cyfr-planted.XXXXXX > tests/planted-so.sh
printf 'name=%s-$$\n' cyfr-planted > tests/planted-name.sh
printf 'image="%s:$RUN"\n' cyfr-k11-planted > enterprise/planted-image.sh
mkdir -p apps
printf 'const name = `%s-${process.pid}`;\n' cyfr-planted > apps/planted-name.mjs
printf 'd = tempfile.mkdtemp(prefix="%s")\n' cyfr-planted- > tests/planted.py
printf 'const d = await mkdtemp(join(tmpdir(), "%s"));\n' cyfr-planted- > tests/planted.mjs
commit planted
cd "$root" || exit 1
while IFS='|' read -r kind want; do
  label="proofs: the run prefix check refuses $kind ($want)"
  run_prefixes "$repo" > "$scratch/out" 2> "$scratch/err"
  code=$?
  if [ "$code" -eq 0 ] && grep -qF -- "$want" "$scratch/out"; then pass "$label"; else fail "$label"; fi
done <<'CASES'
a run named under no prefix|tests/proxy-hsts/run.sh names what it makes without the run prefix: no RUN="${PROOF_RUN_PREFIX:-}cyfr-proxy-hsts-
an unprefixed directory of a shell script's|tests/planted.sh:1:
one whose folder is in a variable|tests/planted-so.sh:2:
a run's own name without it|tests/planted-name.sh:1:
an image's that has the run's, outside of the proofs|enterprise/planted-image.sh:1:
a program's own name without it|apps/planted-name.mjs:1:
an unprefixed directory of Python's|tests/planted.py:1:
an unprefixed directory of Node's|tests/planted.mjs:1:
CASES

# --- retry ---

retry="$root/scripts/ci/retry.sh"
# Each gap is recorded in $scratch/slept and not waited. What hangs has a second. What
# this machine has received is what $scratch/received says, and $scratch/comes more each
# time it is asked; from itself it always receives. `sudo` runs what it is asked.
mkdir -p "$scratch/retry-bin"
printf '#!/bin/sh\necho "$1" >> "%s/slept"\n' "$scratch" > "$scratch/retry-bin/sleep"
cat > "$scratch/retry-bin/cat" <<SH
#!/bin/sh
[ "\$*" = /proc/net/dev ] || exec $(command -v cat) "\$@"
read -r all < "$scratch/received"; read -r comes < "$scratch/comes"
echo \$((all + comes)) > "$scratch/received"
printf 'Inter-|   Receive\n face |bytes    packets\n    lo: %s 1 0\n  eth0: %s 1 0\n' "\$(date +%s%N)" "\$all"
SH
printf '#!/bin/sh\necho "$*" >> "%s/asked"\nexec "$@"\n' "$scratch" > "$scratch/retry-bin/sudo"
chmod +x "$scratch"/retry-bin/*
echo 0 > "$scratch/received"; echo 0 > "$scratch/comes"
run_retry() { PATH="$scratch/retry-bin:$PATH" timeout 60 bash "$retry" "$@" > "$scratch/out" 2> "$scratch/err"; code=$?; }
# A command that fails until it has been run $2 times, counting in $1.
flaky="c=\$(cat \"\$1\" 2>/dev/null || echo 0); echo \$((c + 1)) > \"\$1\"; [ \"\$c\" -ge \"\$2\" ]"

for passes_on in 1 2 3; do
  label="retry: a fetch that passes on attempt $passes_on ends 0 after $passes_on"
  rm -f "$scratch/count"
  run_retry bash -c "$flaky" - "$scratch/count" "$((passes_on - 1))"
  if [ "$code" -eq 0 ] && [ "$(cat "$scratch/count")" = "$passes_on" ]; then pass "$label"; else fail "$label"; fi
done

label="retry: a fetch that never passes ends with its own status after three, 30 s apart"
rm -f "$scratch/count" "$scratch/slept"
run_retry bash -c 'echo x >> "$1"; exit 7' - "$scratch/count"
if [ "$code" -eq 7 ] && [ "$(wc -l < "$scratch/count")" -eq 3 ] && [ "$(tr '\n' ' ' < "$scratch/slept")" = '30 30 ' ]; then pass "$label"; else fail "$label"; fi

label="retry: a fetch has its time by a clock that no sleep on PATH stands in for"
rm -f "$scratch/count"
run_retry bash -c 'echo x >> "$1"; /bin/sleep 1' - "$scratch/count"
if [ "$code" -eq 0 ] && quiet && [ "$(wc -l < "$scratch/count")" -eq 1 ]; then pass "$label"; else fail "$label"; fi

# What hangs is known by a number that is this run's alone.
export RETRY_WITHIN=1
never="/bin/sleep 9$$"
goes_on() { pgrep -f "[s]leep 9$$" >/dev/null; }
# Hangs once, with a program of its own that hangs too, and passes then.
hangs='echo "$$" >> "$1"; [ "$(wc -l < "$1")" -gt 1 ] && exit 0; '"$never"' & wait'
for by in "" sudo; do
  label="retry: a fetch that hangs is ended with all it started, and tried again${by:+, by $by}"
  rm -f "$scratch/count" "$scratch/slept" "$scratch/asked"
  run_retry $by bash -c "$hangs" - "$scratch/count"
  if [ "$code" -eq 0 ] && [ "$(wc -l < "$scratch/count")" -eq 2 ] && ! goes_on &&
    [ "$(tr '\n' ' ' < "$scratch/slept")" = '30 ' ] && grep -qF 'bash hangs, and is ended' "$scratch/err" &&
    [ "$([ -z "$by" ] || grep -cF "env RETRY_WITHIN=1 $retry bash" "$scratch/asked")" = "${by:+1}" ]; then pass "$label"; else fail "$label"; fi
done

label="retry: a fetch that only hangs is ended three times, and ends with 143"
rm -f "$scratch/count"
run_retry bash -c 'echo x >> "$1"; exec '"$never" - "$scratch/count"
if [ "$code" -eq 143 ] && [ "$(wc -l < "$scratch/count")" -eq 3 ] && ! goes_on; then pass "$label"; else fail "$label"; fi

label="retry: a fetch that does not heed its end is killed a moment later"
rm -f "$scratch/count"
run_retry bash -c 'echo x >> "$1"; [ "$(wc -l < "$1")" -gt 2 ] && exit 0; trap "" TERM; exec '"$never" - "$scratch/count"
if [ "$code" -eq 0 ] && [ "$(wc -l < "$scratch/count")" -eq 3 ] && ! goes_on; then pass "$label"; else fail "$label"; fi

label="retry: a fetch that is slow is not ended while something comes"
rm -f "$scratch/count"; echo 5000 > "$scratch/comes"
run_retry bash -c 'echo x >> "$1"; /bin/sleep 4' - "$scratch/count"
if [ "$code" -eq 0 ] && quiet && [ "$(wc -l < "$scratch/count")" -eq 1 ]; then pass "$label"; else fail "$label"; fi
echo 0 > "$scratch/comes"

label="retry: whoever ends it ends what it runs"
rm -f "$scratch/count"
PATH="$scratch/retry-bin:$PATH" RETRY_WITHIN=300 "$retry" bash -c 'echo "$$" > "$1"; exec '"$never" - "$scratch/count" & ended=$!
until [ -s "$scratch/count" ]; do sleep 0.05; done
kill -TERM "$ended"; wait "$ended"; code=$?
if [ "$code" -eq 143 ] && ! goes_on; then pass "$label"; else fail "$label"; fi

label="retry: no command is refused"
run_retry
if [ "$code" -eq 64 ]; then pass "$label"; else fail "$label"; fi
unset RETRY_WITHIN

# --- scripts/ci/main-run.py ---

main_run="$root/scripts/ci/main-run.py"
# The stand-in gh answers from $GH_STATE, a JSON list of push runs on main.
# `api --paginate URL` lists, two to a page as gh prints pages, the runs of
# the URL's head_sha, or without one every run created at or after its
# `created` bound; each page states the total, which GH_SHORT makes one
# more than it lists, as a capped or broken listing does. A POST to
# runs/ID/rerun-failed-jobs or runs/ID/rerun takes the run to its next
# attempt, queued; under GH_STALE the listing keeps the attempt it had and
# a second POST for the run is refused, as for a run already rerunning.
# Every call is a line of $GH_CALLS; under GH_FAIL every call fails, under
# GH_FAIL_POST every POST.
mkdir -p "$scratch/gh-bin"
cat > "$scratch/gh-bin/gh" <<'GH'
#!/usr/bin/env python3
import json, os, re, sys, urllib.parse
args = sys.argv[1:]
with open(os.environ["GH_CALLS"], "a") as f:
    f.write(" ".join(args) + "\n")
if os.environ.get("GH_FAIL") or args[:1] != ["api"]:
    sys.exit("gh: stand-in refused")
state = os.environ["GH_STATE"]
runs = json.load(open(state))
if args[1:3] == ["-X", "POST"]:
    m = re.fullmatch(r"repos/\{owner\}/\{repo\}/actions/runs/(\d+)/(rerun-failed-jobs|rerun)", args[3])
    run = next((r for r in runs if m and str(r["id"]) == m[1]), None)
    posted = state + ".posted"
    seen = open(posted).read().split() if os.path.exists(posted) else []
    if os.environ.get("GH_FAIL_POST") or run is None or m[1] in seen:
        sys.exit("gh: HTTP 403")
    open(posted, "a").write(m[1] + "\n")
    if not os.environ.get("GH_STALE"):
        run.update(run_attempt=run["run_attempt"] + 1, status="queued", conclusion=None)
        json.dump(runs, open(state, "w"))
    sys.exit(0)
path, _, query = args[-1].partition("?")
q = dict(urllib.parse.parse_qsl(query))
if args[1] != "--paginate" or path != "repos/{owner}/{repo}/actions/runs" or (q.get("branch"), q.get("event")) != ("main", "push"):
    sys.exit(f"gh: stand-in does not answer {args}")
if "head_sha" in q:
    runs = [r for r in runs if r["head_sha"] == q["head_sha"]]
else:
    runs = [r for r in runs if r["created_at"] >= q["created"].removeprefix(">=")]
total = len(runs) + (1 if os.environ.get("GH_SHORT") else 0)
for i in range(0, max(len(runs), 1), 2):
    print(json.dumps({"total_count": total, "workflow_runs": runs[i:i + 2]}))
GH
chmod +x "$scratch/gh-bin/gh"

# Main: B, then C, D and E, a minute apart from 12:00 UTC, with X on a
# branch. B's workflow files would mislead a reader of them (Wild runs on
# every branch's push, Codex only under apps/codex): the script reads runs
# alone.
main_run_repo() {
  local c n=0
  new_repo
  mkdir -p .github/workflows
  printf "name: Wild\non:\n  push:\n    branches: ['**']\njobs: {}\n" > .github/workflows/wild.yml
  printf "name: Codex\non:\n  push:\n    branches: [main]\n    paths: ['apps/codex/**']\njobs: {}\n" > .github/workflows/codex.yml
  printf "name: Test\non:\n  push:\n    branches: [main]\njobs: {}\n" > .github/workflows/test.yml
  for c in B C D E; do
    printf '%s\n' "$c" > "$c.txt"
    GIT_COMMITTER_DATE="2026-01-01T12:0${n}:00Z" GIT_AUTHOR_DATE="2026-01-01T12:0${n}:00Z" commit "$c"
    eval "$c=\$(git rev-parse HEAD)"; n=$((n + 1))
  done
  git checkout -q -b side "$C"; printf 'x\n' > x.txt; commit X; X=$(git rev-parse HEAD); git checkout -q main
  git init -q --bare "$repo.origin"
  git remote add origin "$repo.origin"
  git push -q origin main
  git fetch -q origin
  rm -f "$scratch/gh-state.posted"
}
# runs 'WORKFLOW COMMIT STATUS CONCLUSION ATTEMPT [CREATED]'...: the
# stand-in's runs, numbered from 101 in order, COMMIT one of B C D E X,
# each named after its workflow and made at 13:00 UTC unless CREATED says.
runs() {
  : > "$scratch/gh-calls"
  python3 -I - "$scratch/gh-state" "$B" "$C" "$D" "$E" "$X" "$@" <<'PY'
import json, sys
state, shas, specs = sys.argv[1], dict(zip("BCDEX", sys.argv[2:7])), sys.argv[7:]
runs = []
for i, spec in enumerate(specs):
    wf, c, status, conclusion, attempt, *created = spec.split()
    runs.append({"id": 101 + i, "name": wf.removesuffix(".yml").capitalize(), "path": f".github/workflows/{wf}",
                 "head_sha": shas[c], "status": status, "conclusion": None if conclusion == "-" else conclusion,
                 "run_attempt": int(attempt), "created_at": (created or ["2026-01-01T13:00:00Z"])[0],
                 "html_url": f"https://example.invalid/runs/{101 + i}"})
json.dump(runs, open(state, "w"))
PY
}
# main_run_at COMMIT [ARGS...]: reads with COMMIT given, MAIN_RUN_ENV set.
main_run_at() {
  local c=$1; shift
  # shellcheck disable=SC2086 # each word is one assignment
  env PATH="$scratch/gh-bin:$PATH" GH_STATE="$scratch/gh-state" GH_CALLS="$scratch/gh-calls" ${MAIN_RUN_ENV:-} \
    python3 -I "$main_run" "$@" ${c:+"$c"} > "$scratch/out" 2> "$scratch/err"
  code=$?
}
line() { grep -qxE -- "$1" "$scratch/out"; }
lines() { grep -c '' "$scratch/out"; }
posts() { grep -c -- '-X POST' "$scratch/gh-calls"; }
reran() { grep -qxF -- "api -X POST repos/{owner}/{repo}/actions/runs/$1/rerun-failed-jobs" "$scratch/gh-calls"; }

label="main-run: the commit's own runs green, one line for each workflow with a run"
main_run_repo
runs "test.yml C completed success 1" "codex.yml C completed success 1"
main_run_at "$C"
if [ "$code" -eq 0 ] && [ "$(lines)" = 3 ] && line 'Codex: green, run 102 on [0-9a-f]{9} \(the commit\), attempt 1: https://example.invalid/runs/102' &&
  line 'Test: green, run 101 on [0-9a-f]{9} \(the commit\), attempt 1: .*' && [ "$(posts)" = 0 ]; then pass "$label"; else fail "$label"; fi

label="main-run: origin's main head is the commit by default"
main_run_repo
runs "test.yml E completed success 1" "codex.yml C completed failure 1"
main_run_at ""
if [ "$code" -eq 0 ] && [ "$(lines)" = 2 ] && line 'Test: green, run 101 .*\(the commit\).*' && [ "$(posts)" = 0 ]; then pass "$label"; else fail "$label"; fi

label="main-run: a workflow without a run is not listed, nor called path-filtered"
main_run_repo
runs "test.yml C completed success 1"
main_run_at "$C"
if [ "$code" -eq 0 ] && [ "$(lines)" = 2 ] && line 'Test: green, .*' && ! grep -q 'Codex\|Wild\|not run' "$scratch/out"; then pass "$label"; else fail "$label"; fi

label="main-run: a workflow's run is read whatever its file's branch patterns say"
main_run_repo
runs "wild.yml C completed failure 2" "test.yml C completed success 1"
main_run_at "$C"
if [ "$code" -eq 4 ] && line 'Wild: red twice \(failure\), run 101 .*: open a regression job'; then pass "$label"; else fail "$label"; fi

label="main-run: no run on the commit or later on main is no run yet, and the read waits"
main_run_repo
runs "test.yml B completed success 1" "test.yml X completed success 1"
main_run_at "$C"
if [ "$code" -eq 2 ] && [ "$(lines)" = 2 ] && line 'no run yet'; then pass "$label"; else fail "$label"; fi

label="main-run: a run in progress waits"
main_run_repo
runs "test.yml C in_progress - 1" "codex.yml C completed success 1"
main_run_at "$C"
if [ "$code" -eq 2 ] && line 'Test: running, run 101 .*' && line 'Codex: green, .*'; then pass "$label"; else fail "$label"; fi

label="main-run: a red first attempt has its failed jobs rerun once, and a second read starts no second rerun"
main_run_repo
runs "test.yml C completed failure 1" "codex.yml C completed success 1"
main_run_at "$C"
first=$code first_ok=false
line 'Test: red \(failure\), rerun started, run 101 on [0-9a-f]{9} \(the commit\), attempt 1: .*' && reran 101 && [ "$(posts)" = 1 ] && first_ok=true
main_run_at "$C"
if [ "$first" -eq 3 ] && $first_ok && [ "$code" -eq 2 ] && line 'Test: running, run 101 .*attempt 2: .*' && [ "$(posts)" = 1 ]; then pass "$label"; else fail "$label"; fi

# A second read that still sees the first attempt cannot tell it from the
# first read: it asks again, and GitHub, which refuses a rerun of a run
# already rerunning, makes it an error rather than a second rerun.
label="main-run: a second read of a stale first attempt asks again and reports the refusal"
main_run_repo
runs "test.yml C completed failure 1"
MAIN_RUN_ENV=GH_STALE=1 main_run_at "$C"
first=$code
MAIN_RUN_ENV=GH_STALE=1 main_run_at "$C"
if [ "$first" -eq 3 ] && [ "$code" -eq 1 ] && line 'Test: red \(failure\), its rerun could not be started .*HTTP 403.*' &&
  [ "$(posts)" = 2 ] && [ "$(grep -c '' "$scratch/gh-state.posted")" = 1 ]; then pass "$label"; else fail "$label"; fi

label="main-run: a run red on its rerun is red twice and never rerun again"
main_run_repo
runs "test.yml C completed failure 2" "codex.yml C completed success 1"
main_run_at "$C"
if [ "$code" -eq 4 ] && line 'Test: red twice \(failure\), run 101 .*attempt 2: .*: open a regression job' && [ "$(posts)" = 0 ]; then pass "$label"; else fail "$label"; fi

# A run .github/workflows/rerun.yml already reran reads as its rerun ended.
label="main-run: a run green on its rerun is green, and nothing is rerun"
main_run_repo
runs "test.yml C completed success 2"
main_run_at "$C"
if [ "$code" -eq 0 ] && line 'Test: green, run 101 .*attempt 2: .*' && [ "$(posts)" = 0 ]; then pass "$label"; else fail "$label"; fi

for conclusion in timed_out action_required startup_failure stale; do
  label="main-run: a whole run concluded $conclusion is red"
  main_run_repo
  runs "test.yml C completed $conclusion 1"
  main_run_at "$C" -n
  if [ "$code" -eq 3 ] && line "Test: red \\($conclusion\\), would rerun, run 101 .*" && [ "$(posts)" = 0 ]; then pass "$label"; else fail "$label"; fi
done

for conclusion in skipped neutral; do
  label="main-run: a whole run concluded $conclusion is green"
  main_run_repo
  runs "test.yml C completed $conclusion 1"
  main_run_at "$C"
  if [ "$code" -eq 0 ] && line 'Test: green, run 101 .*'; then pass "$label"; else fail "$label"; fi
done

label="main-run: a cancelled run gives way to a later commit's"
main_run_repo
runs "test.yml C completed cancelled 1" "test.yml D completed success 1" "codex.yml C completed success 1"
main_run_at "$C"
if [ "$code" -eq 0 ] && line 'Test: green, run 102 on [0-9a-f]{9} \(1 commit later on main\), attempt 1: .*' && [ "$(posts)" = 0 ]; then pass "$label"; else fail "$label"; fi

label="main-run: a cover of cancelled runs alone starts nothing and is red twice"
main_run_repo
runs "test.yml C completed cancelled 1" "test.yml D completed cancelled 1" "codex.yml C completed success 1"
main_run_at "$C"
if [ "$code" -eq 4 ] && line 'Test: red \(cancelled, and nothing newer covers it\), nothing started, run 101 .*: open a regression job' &&
  [ "$(posts)" = 0 ]; then pass "$label"; else fail "$label"; fi

label="main-run: the nearest covering run decides, the commit's own before a later one"
main_run_repo
runs "test.yml E completed failure 2" "test.yml D completed success 1" "codex.yml C completed success 1" "codex.yml D completed failure 1"
main_run_at "$C"
if [ "$code" -eq 0 ] && line 'Test: green, run 102 on [0-9a-f]{9} \(1 commit later on main\), .*' && line 'Codex: green, run 103 .*\(the commit\).*' && [ "$(posts)" = 0 ]; then pass "$label"; else fail "$label"; fi

# A push that left main's first-parent line: C on main, then D (a child of
# C) pushed, then main fast-forwarded to X, a merge of D into E, a branch
# commit from C. Main's first-parent line is X, E, C, and D's runs still
# cover C, before X's.
label="main-run: a pushed commit off main's first-parent line still covers it"
main_run_repo
git reset -q --hard "$C"
printf 'd\n' > d2.txt; commit D2; D=$(git rev-parse HEAD)
git push -q -f origin main
git checkout -q -b branch "$C"; printf 'e\n' > e2.txt; commit E2; E=$(git rev-parse HEAD)
git merge -q --no-ff -m merge "$D"; X=$(git rev-parse HEAD)
git checkout -q main; git merge -q --ff-only "$X"; git push -q origin main
runs "test.yml D completed failure 2" "test.yml X completed success 1"
main_run_at "$C"
if [ "$code" -eq 4 ] && [ "$(git rev-list --first-parent "$X" | grep -c "$D")" = 0 ] &&
  line "Test: red twice \\(failure\\), run 101 on ${D:0:9} \\([0-9]+ commits? later on main\\), .*"; then pass "$label"; else fail "$label"; fi

label="main-run: a commit's run made long before its commit time still covers it"
main_run_repo
runs "test.yml C completed failure 2 2026-01-01T10:00:00Z" "test.yml D completed success 1"
main_run_at "$C"
if [ "$code" -eq 4 ] && line 'Test: red twice \(failure\), run 101 .*'; then pass "$label"; else fail "$label"; fi

label="main-run: a listing that does not hold every run is an error, never a later green"
main_run_repo
runs "test.yml C completed failure 2" "test.yml D completed success 1"
MAIN_RUN_ENV=GH_SHORT=1 main_run_at "$C"
if [ "$code" -eq 1 ] && has_err 'were not all read' && ! grep -q 'green' "$scratch/out"; then pass "$label"; else fail "$label"; fi

label="main-run: a red-twice line outranks a rerun started beside it"
main_run_repo
runs "test.yml C completed failure 2" "codex.yml C completed failure 1"
main_run_at "$C"
if [ "$code" -eq 4 ] && line 'Codex: red \(failure\), rerun started, .*' && line 'Test: red twice .*' && reran 102 && [ "$(posts)" = 1 ]; then pass "$label"; else fail "$label"; fi

label="main-run: a rerun that cannot be started is an error"
main_run_repo
runs "test.yml C completed failure 1" "codex.yml C completed success 1"
MAIN_RUN_ENV=GH_FAIL_POST=1 main_run_at "$C"
if [ "$code" -eq 1 ] && line 'Test: red \(failure\), its rerun could not be started .*'; then pass "$label"; else fail "$label"; fi

label="main-run: runs that cannot be read are an error"
main_run_repo
runs "test.yml C completed success 1"
MAIN_RUN_ENV=GH_FAIL=1 main_run_at "$C"
if [ "$code" -eq 1 ] && has_err 'main-run: gh api'; then pass "$label"; else fail "$label"; fi

label="main-run: a commit not on origin's main is refused"
main_run_repo
runs "test.yml X completed success 1"
main_run_at "$X"
if [ "$code" -eq 64 ] && has_err 'is not on origin' && [ ! -s "$scratch/out" ]; then pass "$label"; else fail "$label"; fi

label="main-run: an unknown option is refused"
main_run_repo
runs
main_run_at "$C" --wait
if [ "$code" -eq 64 ] && has_err 'usage:' && [ "$(grep -c '' "$scratch/gh-calls")" = 0 ]; then pass "$label"; else fail "$label"; fi

# --- scripts/ci/reds.py ---

reds="$root/scripts/ci/reds.py"
# The stand-in gh answers from $GH_STATE, a JSON object: "issues", the
# repository's issues and pull requests (each {number, title, state,
# comments[, pull_request]}). It lists the open issues two to a page, as gh
# prints pages, and opens, comments on and closes
# issues. Every call is a line of $GH_CALLS; under GH_FAIL every call
# fails. Calls take turns on the state, and under GH_BARRIER, a file, the
# first two listings of the open issues each read the issues, then wait
# for the other before answering, as two runs that list at one moment.
mkdir -p "$scratch/reds-bin"
cat > "$scratch/reds-bin/gh" <<'GH'
#!/usr/bin/env python3
import json, os, re, sys
args = sys.argv[1:]
with open(os.environ["GH_CALLS"], "a") as f:
    f.write(" ".join(a.replace("\n", "\\n") for a in args) + "\n")
if os.environ.get("GH_FAIL") or args[:1] != ["api"]:
    sys.exit("gh: stand-in refused")
import fcntl, time
path = os.environ["GH_STATE"]
lock = open(path + ".lock", "a")
fcntl.flock(lock, fcntl.LOCK_EX)
state = json.load(open(path))
barrier = os.environ.get("GH_BARRIER")
args = args[1:]
method = "GET"
if args[:1] == ["-X"]:
    method, args = args[1], args[2:]
paginate = args[:1] == ["--paginate"]
url, fields = (args[1:] if paginate else args)[0], {}
rest = (args[1:] if paginate else args)[1:]
while rest:
    flag, value, rest = rest[0], rest[1], rest[2:]
    assert flag == "-f", rest
    k, _, v = value.partition("=")
    fields[k] = v
issue = lambda n: next(i for i in state["issues"] if i["number"] == n)
def save():
    json.dump(state, open(path, "w"))
def pages(items, wrap):
    for i in range(0, max(len(items), 1), 2):
        print(json.dumps(wrap(items[i:i + 2])))
r = "repos/{owner}/{repo}/"
if method == "GET" and paginate and url == r + "issues?state=open&per_page=100":
    listed = [i for i in state["issues"] if i["state"] == "open"]
    if barrier:
        with open(barrier, "a") as f:
            f.write("listed\n")
        arrived = len(open(barrier).read().split())
        fcntl.flock(lock, fcntl.LOCK_UN)
        until = time.time() + 10
        while arrived <= 2 and len(open(barrier).read().split()) < 2 and time.time() < until:
            time.sleep(0.05)
    pages(listed, lambda p: p)
elif method == "POST" and url == r + "issues" and sorted(fields) == ["body", "title"]:
    n = 1 + max((i["number"] for i in state["issues"]), default=0)
    state["issues"].append({"number": n, "title": fields["title"], "state": "open", "comments": [fields["body"]]}); save()
    print(json.dumps({"number": n}))
elif method == "POST" and (m := re.fullmatch(re.escape(r) + r"issues/(\d+)/comments", url)) and sorted(fields) == ["body"]:
    issue(int(m[1]))["comments"].append(fields["body"]); save()
elif method == "PATCH" and (m := re.fullmatch(re.escape(r) + r"issues/(\d+)", url)) and fields in ({"state": "closed", "state_reason": "completed"}, {"state": "closed", "state_reason": "not_planned"}):
    issue(int(m[1]))["state"] = "closed"; save()
else:
    sys.exit(f"gh: stand-in does not answer {sys.argv[1:]}")
GH
chmod +x "$scratch/reds-bin/gh"

# reds_state [ISSUE...]: a fresh stand-in state, each ISSUE 'NUMBER
# open|closed|pr TITLE'.
reds_state() {
  : > "$scratch/reds-calls"
  python3 -I - "$scratch/reds-state" "$@" <<'PY'
import json, sys
issues = []
for spec in sys.argv[2:]:
    n, kind, title = spec.split(" ", 2)
    issue = {"number": int(n), "title": title, "state": "closed" if kind == "closed" else "open", "comments": []}
    if kind == "pr":
        issue["pull_request"] = {}
    issues.append(issue)
json.dump({"issues": issues}, open(sys.argv[1], "w"))
PY
}
# reds_run COMMAND [NAME=VALUE...]: runs the script with only those facts.
reds_run() {
  local command=$1; shift
  env -i PATH="$scratch/reds-bin:$PATH" GH_STATE="$scratch/reds-state" GH_CALLS="$scratch/reds-calls" ${REDS_ENV:-} "$@" \
    python3 -I "$reds" "$command" > "$scratch/out" 2> "$scratch/err"
  code=$?
}
sha=0123456789abcdef0123456789abcdef01234567
# state EXPRESSION: the Python expression over the stand-in's state `s`,
# `issues` its issues by title, holds.
state() {
  python3 -I - "$scratch/reds-state" "$1" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
issues = {}
for i in s["issues"]:
    issues.setdefault(i["title"], []).append(i)
sys.exit(0 if eval(sys.argv[2]) else 1)
PY
}
writes() { grep -c -- '^api -X ' "$scratch/reds-calls"; }
calls() { grep -c '' "$scratch/reds-calls"; }
nightly_red="Host nightly is red"
silent="Host nightly sent no report"

label="reds: a malformed fact or an unknown command is refused before any call"
reds_state
reds_run nightly OUTCOME=perhaps COMMIT="$sha" STATUS=1 SUMMARY= LOGS=/var/tmp/x RUN_URL=u
first=$code
reds_run rerun
if [ "$first" -eq 64 ] && [ "$code" -eq 64 ] && has_err 'usage:' && [ "$(calls)" = 0 ]; then pass "$label"; else fail "$label"; fi

label="reds: records that cannot be read are an error"
reds_state
REDS_ENV=GH_FAIL=1 reds_run watchdog OUTCOME=failure RUN_URL=u
if [ "$code" -eq 1 ] && has_err 'stand-in refused'; then pass "$label"; else fail "$label"; fi

# Two nights recorded at one moment: both find no record open and both open
# one; the later, listing again, moves its text to the earlier and closes its
# own.
label="reds: two reds recorded at one moment end in one open record holding both"
reds_state "1 closed $nightly_red"
: > "$scratch/reds-barrier"
racers=()
for status in 1 69; do
  env -i PATH="$scratch/reds-bin:$PATH" GH_STATE="$scratch/reds-state" GH_CALLS="$scratch/reds-calls" GH_BARRIER="$scratch/reds-barrier" \
    OUTCOME=failure COMMIT="$sha" STATUS="$status" SUMMARY= LOGS=/var/tmp/x RUN_URL=https://example.invalid/runs/7 \
    python3 -I "$reds" nightly > "$scratch/out-$status" 2> "$scratch/err-$status" &
  racers+=("$!")
done
wait "${racers[0]}"; first=$?
wait "${racers[1]}"; code=$?
cat "$scratch/out-1" "$scratch/out-69" > "$scratch/out"
cat "$scratch/err-1" "$scratch/err-69" > "$scratch/err"
if [ "$first" -eq 0 ] && [ "$code" -eq 0 ] && [ "$(grep -c '^listed$' "$scratch/reds-barrier")" -ge 2 ] &&
  state '[(i["number"], i["state"]) for i in issues["Host nightly is red"]] == [(1, "closed"), (2, "open"), (3, "closed")] and sorted(n for n in ("    exit: 1\n", "    exit: 69\n") if any(n in c + "\n" for c in issues["Host nightly is red"][1]["comments"])) == ["    exit: 1\n", "    exit: 69\n"]'; then pass "$label"; else fail "$label"; fi

# The host's nightly report and its watchdog.
night() { # OUTCOME STATUS: the report job's facts
  reds_run nightly OUTCOME="$1" COMMIT="$sha" STATUS="$2" LOGS=/var/tmp/cyfr/cyfr-stage.nightly.Ab1sCd \
    SUMMARY=$'janitor: ok 9s\nhandle-proof: failed 1 312s\nupdate-proof: not run 69 0s' RUN_URL=https://example.invalid/runs/9
}
label="reds: a red night opens the nightly issue naming the commit, the exit, the rows that did not pass and the host's log folder"
reds_state "1 open $silent"
night failure 1
if [ "$code" -eq 0 ] && state '[i["comments"] for i in issues["Host nightly is red"]] == [["The host'"'"'s [nightly report](https://example.invalid/runs/9) failed:\n\n" + "\n".join([
  "    commit: '"$sha"'", "    exit: 1", "    logs on the host: /var/tmp/cyfr/cyfr-stage.nightly.Ab1sCd", "    rows that did not pass:",
  "      handle-proof: failed 1 312s", "      update-proof: not run 69 0s"])]]' && state 'not s["issues"][0]["comments"]'; then pass "$label"; else fail "$label"; fi

label="reds: a second red night is one more comment on the open nightly issue"
reds_state "2 open $nightly_red"
night failure 69
if [ "$code" -eq 0 ] && state 'len(s["issues"]) == 1 and len(s["issues"][0]["comments"]) == 1 and "    exit: 69" in s["issues"][0]["comments"][0]'; then pass "$label"; else fail "$label"; fi

label="reds: a green night closes the open nightly issue with a comment, and leaves the watchdog's open"
reds_state "2 open $nightly_red" "3 open $silent"
night success 0
if [ "$code" -eq 0 ] && state '[(i["state"], i["comments"]) for i in s["issues"]] == [("closed", ["The host'"'"'s [nightly](https://example.invalid/runs/9) of '"$sha"' exited 0."]), ("open", [])]'; then pass "$label"; else fail "$label"; fi

label="reds: a green night with no issue open writes nothing"
reds_state "2 closed $nightly_red"
night success 0
if [ "$code" -eq 0 ] && [ "$(writes)" = 0 ] && state 's["issues"][0]["state"] == "closed"'; then pass "$label"; else fail "$label"; fi

label="reds: the watchdog's red opens its own issue, then comments on it, and its green closes it alone"
reds_state "1 open $nightly_red"
reds_run watchdog OUTCOME=failure RUN_URL=https://example.invalid/runs/10
first=$code
reds_run watchdog OUTCOME=failure RUN_URL=https://example.invalid/runs/11
second=$code
red_ok=false
state '[len(i["comments"]) for i in issues["Host nightly sent no report"]] == [2] and "[watchdog](https://example.invalid/runs/11)" in issues["Host nightly sent no report"][0]["comments"][1]' && red_ok=true
reds_run watchdog OUTCOME=success RUN_URL=https://example.invalid/runs/12
if [ "$first" -eq 0 ] && [ "$second" -eq 0 ] && $red_ok && [ "$code" -eq 0 ] &&
  state '[(i["title"], i["state"]) for i in s["issues"]] == [("Host nightly is red", "open"), ("Host nightly sent no report", "closed")]'; then pass "$label"; else fail "$label"; fi

label="reds: a check outcome other than success or failure is refused"
reds_state
reds_run watchdog OUTCOME=skipped RUN_URL=u
if [ "$code" -eq 64 ] && [ "$(calls)" = 0 ]; then pass "$label"; else fail "$label"; fi

# --- scripts/ci/release-binary-check.sh ---
# Real builds of the command line: as the release builds it (.goreleaser.yml's
# env and ldflags), and with the release proof's tag and folder as
# tests/compose-proof/run.sh builds it. The marker check is shown alone on
# the tagged binary, its build settings read through a go whose tag line is
# masked, as a build that reached the proof file some other way would read.
binary_check="$root/scripts/ci/release-binary-check.sh"
bins="$scratch/bins"
mkdir -p "$bins"
built=1
(cd "$root/apps/codex" &&
  CGO_ENABLED=0 go build -mod=readonly -ldflags "-s -w -X github.com/cyfr/codex/internal/version.Version=0.1.0" -o "$bins/release" . &&
  CGO_ENABLED=0 go build -mod=readonly -tags releaseproof \
    -ldflags "-s -w -X github.com/cyfr/codex/cmd.proofReleases=$bins/releases" -o "$bins/proof" .) > "$scratch/out" 2> "$scratch/err" || built=0
code=$built

label="release-binary-check passes the command line built as the release builds it"
if [ "$built" = 1 ]; then
  run "$binary_check" "$bins/release"
  if [ "$code" -eq 0 ] && grep -qF "release binary ok" "$scratch/out" && [ ! -s "$scratch/err" ]; then pass "$label"; else fail "$label"; fi
else
  fail "$label (the command line did not build)"
fi

label="release-binary-check refuses the command line built with the release proof's tag"
if [ "$built" = 1 ]; then
  run "$binary_check" "$bins/proof"
  check refused "was built with build tags:  build -tags=releaseproof"
else
  fail "$label (the command line did not build)"
fi

label="release-binary-check refuses a binary holding the release proof's marker with no tag recorded"
if [ "$built" = 1 ]; then
  mkdir -p "$scratch/masked-go"
  real_go=$(command -v go)
  printf '#!/usr/bin/env bash\n"%s" "$@" | grep -vE "^[[:space:]]+build[[:space:]]+-tags="\n' "$real_go" > "$scratch/masked-go/go"
  chmod +x "$scratch/masked-go/go"
  PATH="$scratch/masked-go:$PATH" run "$binary_check" "$bins/proof"
  check refused "holds the release proof"
else
  fail "$label (the command line did not build)"
fi

# --- scripts/release.sh's proof that HEAD is green on GitHub ---

release_commit="$root/scripts/ci/release-commit.sh"

# A stand-in gh answers HEAD's check runs and workflow runs from
# $GH_PROOF/check-runs (id, suite, completed, status, conclusion, name) and
# $GH_PROOF/runs (created, id, suite, status, conclusion, event, file), one
# line per run, through the script's own -q expression, as gh applies it to
# each page, and full.yml's own run of it as green. A stand-in cargo stops the
# script at the first step after the proof, so a passing proof makes nothing.
mkdir -p "$scratch/proof-bin"
cat > "$scratch/proof-bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
[ "$1 $2 $3" != "api --paginate repos/cyfrworks/cyfr/releases?per_page=100" ] || exit 0
[ "$1" = api ] || exit 1
url=$2
shift 2
q=
while [ $# -gt 0 ]; do
  case "$1" in -q) q=$2; shift 2 ;; *) shift ;; esac
done
head=$(git rev-parse HEAD)
null='if . == "-" then null else . end'
case "$url" in
  "repos/{owner}/{repo}/actions/workflows/full.yml/runs?event=push&branch=main&head_sha=$head&per_page=100")
    echo '{"workflow_runs": [{"run_number": 1, "event": "push", "head_branch": "main", "status": "completed", "conclusion": "success", "html_url": "-"}]}' ;;
  "repos/{owner}/{repo}/commits/$head/check-runs?per_page=100")
    jq -Rn "{check_runs: [inputs | split(\" \") | {id: (.[0] | tonumber), check_suite: {id: (.[1] | tonumber)},
      completed_at: (.[2] | $null), status: .[3], conclusion: (.[4] | $null), name: (.[5:] | join(\" \"))}]}" "$GH_PROOF/check-runs" ;;
  "repos/{owner}/{repo}/actions/runs?head_sha=$head&per_page=100")
    jq -Rn "{workflow_runs: [inputs | split(\" \") | {created_at: .[0], id: (.[1] | tonumber),
      check_suite_id: (.[2] | tonumber), status: .[3], conclusion: (.[4] | $null), event: .[5], path: .[6]}]}" "$GH_PROOF/runs" ;;
  *) echo "gh: stand-in does not answer $url" >&2; exit 1 ;;
esac | jq -r "$q"
GH
printf '#!/usr/bin/env bash\necho "cargo: reached after the proof" >&2\nexit 1\n' > "$scratch/proof-bin/cargo"
chmod +x "$scratch/proof-bin/gh" "$scratch/proof-bin/cargo"

# Every case's HEAD holds a green run of full.yml (suite 1); $1 and $2 are the
# case's further check runs and workflow runs. What the tree says of the desktop
# app is not what is proved here: a stand-in answers for it, with $has_app.
has_app=0
proof_case() {
  seed_repo
  mkdir -p scripts/ci scripts/release
  cp "$root/scripts/release.sh" scripts/
  cp "$root/scripts/release/version.sh" scripts/release/
  printf 'raise SystemExit(%s)\n' "$has_app" > scripts/release/app.py
  cp "$release_commit" "$seed_guard" "$root/scripts/ci/published-releases.sh" scripts/ci/
  printf '[workspace.package]\nversion = "0.1.1"\n' > Cargo.toml
  commit "release scripts"
  printf 'A release note.\n' > "$scratch/notes.md"
  git init -q --bare "$repo.origin"
  git remote add origin "$repo.origin"
  git push -q origin main
  GH_PROOF="$scratch/proof-$repo_count"
  mkdir -p "$GH_PROOF"
  printf '1001 1 2026-12-07T21:40:00Z completed success Prism\n%s' "$1" > "$GH_PROOF/check-runs"
  printf '2026-12-07T21:14:32Z 100 1 completed success push .github/workflows/full.yml\n%s' "$2" > "$GH_PROOF/runs"
  PATH="$scratch/proof-bin:$PATH" GH_PROOF="$GH_PROOF" run scripts/release.sh 0.1.1 --notes "$scratch/notes.md"
}
proved() {
  [ "$code" -eq 1 ] && grep -qF "HEAD's tree is proved green on GitHub" "$scratch/out" &&
    has_err "cargo: reached after the proof" && ! git rev-parse --verify --quiet 0.1.1 > /dev/null
}
not_proved() {
  [ "$code" -eq 1 ] && grep -qF "is not proved green on GitHub" "$scratch/out" && grep -qxF "  $1" "$scratch/out" &&
    ! has_err "cargo: reached" && ! git rev-parse --verify --quiet 0.1.1 > /dev/null
}
night=.github/workflows/host-nightly.yml
weekly=.github/workflows/fuzz.yml

label="release.sh tags no tree that has the desktop app for no system, before it asks for its proof"
has_app=1
proof_case "" ""
has_app=0
no_app() {
  [ "$code" -eq 1 ] && grep -qF "HEAD has no desktop app to release" "$scratch/out" &&
    ! has_err "cargo: reached" && ! git rev-parse --verify --quiet 0.1.1 > /dev/null
}
check no_app

label="release.sh's proof passes a check whose failed run a later green run of it followed"
proof_case $'2001 2 2026-12-07T21:37:00Z completed failure The host\'s night\n2002 3 2026-12-07T22:28:00Z completed success The host\'s night\n' \
  "2026-12-07T21:32:02Z 200 2 completed failure workflow_dispatch $night
2026-12-07T22:23:05Z 201 3 completed success workflow_dispatch $night
"
check proved

label="release.sh's proof refuses a check whose green run a later failed run of it followed"
proof_case $'2001 2 2026-12-07T21:37:00Z completed success The host\'s night\n2002 3 2026-12-07T22:28:00Z completed failure The host\'s night\n' \
  "2026-12-07T21:32:02Z 200 2 completed success workflow_dispatch $night
2026-12-07T22:23:05Z 201 3 completed failure workflow_dispatch $night
"
check not_proved "completed failure The host's night"

label="release.sh's proof refuses a workflow's failed job beside a later green job of that name in another workflow"
proof_case $'2001 2 2026-12-07T21:37:00Z completed failure build\n2002 3 2026-12-07T22:28:00Z completed success build\n' \
  "2026-12-07T21:32:02Z 200 2 completed failure workflow_dispatch .github/workflows/a.yml
2026-12-07T22:23:05Z 201 3 completed success workflow_dispatch .github/workflows/b.yml
"
check not_proved "completed failure build"

label="release.sh's proof refuses a failed check run of no workflow run beside a later green one of that name"
proof_case $'2001 9 2026-12-07T21:37:00Z completed failure Another app\n2002 10 2026-12-07T22:28:00Z completed success Another app\n' ""
check not_proved "completed failure Another app"

label="release.sh's proof refuses a night's failed run beside a later run of the same file by another event"
proof_case $'2001 2 2026-12-07T20:07:00Z completed failure The host\'s night\n2002 3 2026-12-08T02:17:30Z completed skipped The host\'s night\n2003 3 2026-12-08T02:18:00Z completed success Watch the host\'s night\n' \
  "2026-12-07T20:02:00Z 200 2 completed failure workflow_dispatch $night
2026-12-08T02:17:00Z 201 3 completed success schedule $night
"
check not_proved "completed failure The host's night"

label="release.sh's proof refuses a failed run beside a later run of it that ended with no job"
proof_case $'2001 2 2026-12-07T21:37:00Z completed failure The host\'s night\n' \
  "2026-12-07T21:32:02Z 200 2 completed failure workflow_dispatch $night
2026-12-07T22:23:05Z 201 3 completed startup_failure workflow_dispatch $night
"
check not_proved "completed failure The host's night"

# A run's later attempt keeps its run's id, suite and created_at; its
# check runs are new ones, and the listing shows them in the suite's place.
label="release.sh's proof refuses an earlier run's later attempt still running beside a later green run"
proof_case $'3001 2 - in_progress - Fuzz\n2001 3 2026-12-07T19:40:00Z completed success Fuzz\n' \
  "2026-12-06T18:37:00Z 200 2 in_progress - schedule $weekly
2026-12-07T18:37:00Z 201 3 completed success schedule $weekly
"
check not_proved "in_progress - Fuzz"

label="release.sh's proof refuses an earlier run's later attempt that failed after a later green run"
proof_case $'3001 2 2026-12-08T03:40:00Z completed failure Fuzz\n2001 3 2026-12-07T19:40:00Z completed success Fuzz\n' \
  "2026-12-06T18:37:00Z 200 2 completed failure schedule $weekly
2026-12-07T18:37:00Z 201 3 completed success schedule $weekly
"
check not_proved "completed failure Fuzz"

# --- scripts/ci/release-commit.sh ---

# A stand-in gh answers the runs of full.yml at one commit from $GH_RUNS
# (number, status, conclusion, event, branch), and the pages of the releases
# from $GH_PUBLISHED, each through the script's own expression. It fails where
# there is no such file, and after the last page there is where the next one is
# not to be had ($GH_PUBLISHED.cut).
mkdir -p "$scratch/commit-bin"
cat > "$scratch/commit-bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1 $2 $3 $4" = "api --paginate repos/cyfrworks/cyfr/releases?per_page=100 --jq" ]; then
  jq -r "$5" "$GH_PUBLISHED"
  [ ! -e "$GH_PUBLISHED.cut" ] || { echo "gh: HTTP 502" >&2; exit 1; }
  exit 0
fi
[ "$1 $2 $3" = "api repos/{owner}/{repo}/actions/workflows/full.yml/runs?event=push&branch=main&head_sha=$(git rev-parse "$GH_COMMIT^{commit}")&per_page=100 -q" ] ||
  { echo "gh: stand-in does not answer $*" >&2; exit 1; }
jq -Rn '{workflow_runs: [inputs | split(" ") | {run_number: (.[0] | tonumber), status: .[1],
  conclusion: (.[2] | if . == "-" then null else . end), event: .[3], head_branch: .[4], html_url: "https://example.invalid/\(.[0])"}]}' "$GH_RUNS" | jq -r "$4"
GH
chmod +x "$scratch/commit-bin/gh"

# published [VERSION...]: these are published, one after the other, each on a
# page of its own beside a draft that is not.
published() {
  jq -cn '[{draft: true, published_at: null, tag_name: "9.9.9"}],
    ($ARGS.positional | to_entries[] | [{draft: false, published_at: "2026-12-\(10 + .key)T00:00:00Z", tag_name: .value}])' \
    --args "$@" > "$repo.published"
}
# A repository whose first commit was released as 0.1.0, with one commit on it
# that ships a new version of a reagent, on main at an origin of its own.
commit_repo() {
  seed_repo
  git tag 0.1.0
  mkdir -p seed/entries/local/r/demo/1.0.2
  printf 'three\n' > seed/entries/local/r/demo/1.0.2/a.txt
  commit next
  git init -q --bare "$repo.origin"
  git remote add origin "$repo.origin"
  git push -q origin main
  published 0.1.0
}
# may_release COMMIT RUN...: asks for COMMIT, where full.yml has these runs.
may_release() {
  local commit=$1
  shift
  printf '%s\n' "$@" > "$repo.runs"
  PATH="$scratch/commit-bin:$PATH" GH_RUNS="$repo.runs" GH_PUBLISHED="$repo.published" GH_COMMIT="$commit" run "$release_commit" "$commit"
}
unproved() { [ "$code" -eq 1 ] && has_err "::error::" && has_err "$1"; }

label="release-commit: a commit of main's that full.yml proved may be released"
commit_repo
may_release HEAD '7 completed success push main'
if [ "$code" -eq 0 ] && grep -qF 'is on main, and proved by https://example.invalid/7; published releases its seed is held to: 1' "$scratch/out"; then pass "$label"; else fail "$label"; fi

label="release-commit: main may have moved on since"
git tag 0.1.1
git commit -q --allow-empty -m later
git push -q origin main
git checkout -q 0.1.1
may_release 0.1.1 '7 completed success push main'
if [ "$code" -eq 0 ] && grep -qF 'held to: 1' "$scratch/out"; then pass "$label"; else fail "$label"; fi

label="release-commit: a commit whose release is published is not released again, nor once another came after it"
published 0.1.0 0.1.1
may_release 0.1.1 '7 completed success push main'
unproved "release 0.1.1 is of this commit and is published"
first=$?
git tag 0.1.2 main
published 0.1.0 0.1.1 0.1.2
may_release 0.1.1 '7 completed success push main'
if [ "$first" -eq 0 ] && unproved "gh workflow run names.yml -f version=0.1.1"; then pass "$label"; else fail "$label"; fi

label="release-commit: a commit that is not checked out is refused, for its seed is not what is compared"
git checkout -q main
may_release 0.1.1 '7 completed success push main'
check unproved "is not what is checked out"

label="release-commit: the first release has none before it, whatever tags there are"
published
may_release HEAD '7 completed success push main'
if [ "$code" -eq 0 ] && grep -qF 'held to: 0' "$scratch/out"; then pass "$label"; else fail "$label"; fi

label="release-commit: a push's later green run is the verdict, and an earlier one is not"
commit_repo
may_release HEAD '8 completed success push main' '7 completed failure push main'
first=$code
may_release HEAD '8 completed failure push main' '7 completed success push main'
if [ "$first" -eq 0 ] && unproved "is completed failure https://example.invalid/8, not completed success"; then pass "$label"; else fail "$label"; fi

# As a release does that failed before it was published, and is tried again:
# its first try found the run green, and that run has gone again since.
label="release-commit: a run that has gone again since it was green has the verdict of its last attempt"
commit_repo
may_release HEAD '7 completed success push main'
first=$code
may_release HEAD '7 in_progress - push main'
unproved "is in_progress - https://example.invalid/7, not completed success"
second=$?
may_release HEAD '7 completed failure push main'
if [ "$first $second" = "0 0" ] && unproved "is completed failure https://example.invalid/7"; then pass "$label"; else fail "$label"; fi

while IFS='|' read -r kind runs want; do
  label="release-commit: $kind proves nothing"
  may_release HEAD ${runs:+"${runs%%;*}"} ${runs:+"${runs##*;}"}
  check unproved "$want"
done <<'CASES'
a run that has not ended|7 in_progress - push main|is in_progress - https://example.invalid/7, not completed success
a cancelled run|7 completed cancelled push main|is completed cancelled
a pull request's run, which is of its merge,|7 completed success pull_request main|has a run of full.yml, so nothing proves it
a run that was started by hand|7 completed success workflow_dispatch main|has a run of full.yml, so nothing proves it
a run started by hand after the push's was red|7 completed failure push main;8 completed success workflow_dispatch main|is completed failure https://example.invalid/7
a push to another branch|7 completed success push side|has a run of full.yml, so nothing proves it
CASES

label="release-commit: runs that cannot be read prove nothing"
PATH="$scratch/commit-bin:$PATH" GH_RUNS="$repo.none" GH_PUBLISHED="$repo.published" GH_COMMIT=HEAD run "$release_commit" HEAD
check unproved "the runs of full.yml could not be read"

label="release-commit: a commit that is not on main is not released, whatever proved it"
git checkout -q -b side
git commit -q --allow-empty -m side
git push -q origin side
may_release HEAD '7 completed success push main'
check unproved "is not on main"

label="release-commit: a version of the seed that the release before shipped is as it was"
commit_repo
printf 'changed\n' > "$v1/a.txt"
commit "change a shipped version"
git commit -q --allow-empty -m "and one commit more"
git push -q origin main
may_release HEAD '7 completed success push main'
if unproved "a version of the seed that 0.1.0 shipped is changed" && has_err "$v1/a.txt"; then pass "$label"; else fail "$label"; fi

# Three releases: 0.1.0 shipped a version, 0.2.0 was without it, and the third
# has it again. A home that 0.1.0 opened keeps that release's bytes.
seed_repo
git tag 0.1.0
git rm -q -r "$v1"
commit "take a version out"
git tag 0.2.0
git init -q --bare "$repo.origin"
git remote add origin "$repo.origin"
published 0.1.0 0.2.0

label="release-commit: a version that was taken out for a release comes back as it was"
git checkout -q 0.1.0 -- "$v1"
commit "bring it back"
git push -q origin main
may_release HEAD '7 completed success push main'
if [ "$code" -eq 0 ] && grep -qF 'held to: 2' "$scratch/out"; then pass "$label"; else fail "$label"; fi

while IFS='|' read -r kind change path; do
  label="release-commit: a version that was taken out for a release does not come back with $kind"
  git reset -q --hard 0.2.0
  git checkout -q 0.1.0 -- "$v1"
  eval "$change"
  commit "bring it back otherwise"
  git push -q -f origin main
  may_release HEAD '7 completed success push main'
  if unproved "a version of the seed that 0.1.0 shipped is changed" && has_err "$path"; then pass "$label"; else fail "$label"; fi
done <<CASES
other bytes|printf 'other bytes\n' > "$v1/a.txt"|$v1/a.txt
a file less|rm "$v1/b.txt"|$v1/b.txt
a file more|printf 'more\n' > "$v1/c.txt"|$v1/c.txt
CASES

label="release-commit: a release that was never published holds the seed to nothing"
published 0.2.0
may_release HEAD '7 completed success push main'
if [ "$code" -eq 0 ]; then pass "$label"; else fail "$label"; fi

label="release-commit: a published release whose tag is not here is refused, and not passed over"
published 0.1.0 0.2.0
git tag -d 0.1.0 > /dev/null
may_release HEAD '7 completed success push main'
check unproved "release 0.1.0 is published, and its tag is not in this checkout"

label="release-commit: releases that cannot be read are no first release"
rm "$repo.published"
may_release HEAD '7 completed success push main'
check unproved "the published releases could not be read"

label="release-commit: releases that cannot be read to the last page are not taken for all there are"
published 0.2.0
: > "$repo.published.cut"
may_release HEAD '7 completed success push main'
check unproved "the published releases could not be read"
rm "$repo.published.cut"

label="published-releases: every page is read, and what is printed is latest first and no draft"
printf '%s\n' '[{"draft":false,"published_at":"2026-12-02T00:00:00Z","tag_name":"0.1.1"},{"draft":true,"published_at":null,"tag_name":"0.3.0"}]' \
  '[{"draft":false,"published_at":"2026-12-03T00:00:00Z","tag_name":"0.2.0-rc.1"},{"draft":false,"published_at":"2026-12-01T00:00:00Z","tag_name":"0.1.0"}]' > "$repo.pages"
PATH="$scratch/commit-bin:$PATH" GH_PUBLISHED="$repo.pages" run "$root/scripts/ci/published-releases.sh"
if [ "$code" -eq 0 ] && [ "$(tr '\n' ' ' < "$scratch/out")" = "0.2.0-rc.1 0.1.1 0.1.0 " ]; then pass "$label"; else fail "$label"; fi

label="release-commit: a checkout that lacks the history is refused, where the releases before are not seen"
published 0.2.0
git clone -q --depth 1 --branch main "file://$repo.origin" "$repo.shallow"
cd "$repo.shallow" || exit 1
may_release HEAD '7 completed success push main'
check unproved "has not the whole history"

label="release-commit: what is no commit is a usage error"
run "$release_commit" nothing
if [ "$code" -eq 64 ]; then pass "$label"; else fail "$label"; fi

# --- scripts/ci/vocabulary.sh ---

# The script reads the whole tracked tree, so its cases run in a worktree
# of the checkout's HEAD, where one word is planted and taken out again.
vocabulary="$scratch/vocabulary"
git -C "$root" worktree add -q --detach "$vocabulary" HEAD > /dev/null 2>&1 || {
  echo "FAIL: cannot add a worktree of HEAD for vocabulary.sh"
  exit 1
}

label="vocabulary.sh refuses a planted retired word for the unit (its positive control)"
cd "$vocabulary" || exit 1
# The planted word is spelled in two halves so this file spells none.
printf '// A %s runs here.\n' "cata""lyst" >> crates/prima/src/lib.rs
run scripts/ci/vocabulary.sh
if [ "$code" -eq 1 ] && grep -qF "retired word [Cc]atalyst" "$scratch/out" && grep -qF "crates/prima/src/lib.rs:" "$scratch/out"; then pass "$label"; else fail "$label"; fi

git checkout -q -- crates/prima/src/lib.rs

# Each further plant is one form the gate refuses, in the place it would
# be written: a retired function name inside a longer identifier, the
# camel-case form Go writes, and a retired word in a workflow, which the
# scan reads as it reads the code. Each is spelled in two halves, as the
# control is, and taken out after its case.
plant_unit() {
  label=$1
  printf '%s\n' "$3" > "$2"
  git add -N "$2"
  run scripts/ci/vocabulary.sh
  if [ "$code" -eq 1 ] && grep -qF "$2:1:" "$scratch/out"; then pass "$label"; else fail "$label"; fi
  git rm -q --cached "$2"
  rm -f "$2"
}
plant_unit "vocabulary.sh refuses a retired function name inside a longer identifier" \
  crates/prima/src/vocabulary_plant.rs "entries = list_comp""onents_for_athanor(athanor)"
plant_unit "vocabulary.sh refuses a retired name in camel case" \
  apps/locus/keeper/internal/wire/vocabulary_plant.go "var comp""onentMembers = map[string]bool{}"
plant_unit "vocabulary.sh reads the workflows" \
  .github/workflows/vocabulary-plant.yml "name: Build cata""lysts"
plant_unit "vocabulary.sh refuses a page that asks a person to make an account" \
  crates/prima/src/vocabulary_plant.rs "Crea""te your account"
plant_unit "vocabulary.sh refuses an exported Go name holding a retired function form" \
  apps/locus/keeper/internal/wire/vocabulary_plant.go "func mustGetComp""onentForAthanor() {}"
plant_unit "vocabulary.sh refuses a retired function name in exported camel case" \
  apps/locus/keeper/internal/wire/vocabulary_plant.go "func GetComp""onent() {}"
plant_unit "vocabulary.sh refuses a retired field name in exported camel case" \
  apps/locus/keeper/internal/wire/vocabulary_plant.go "var Comp""onentMembers = map[string]bool{}"

plant_unit "vocabulary.sh refuses another name of the CYFR app" \
  crates/prima/src/vocabulary_plant.rs "const APP: &str = \"run.cy""fr.another\";"
plant_unit "vocabulary.sh refuses the app's name where its own tree reads it from one place" \
  apps/prism/shell/src/vocabulary_plant.rs "const NAME: &str = $(sed -n 's/^  "identifier": \(.*\),$/\1/p' apps/prism/shell/tauri.conf.json);"

plant_unit "vocabulary.sh refuses a path that is gone, in a file no other word of it is read in" \
  crates/cyfrd/src/vocabulary_plant.rs "//! As apps/cy""fr/lib has it."
plant_unit "vocabulary.sh refuses a path that is gone, spelled in parts" \
  enterprise/internal/vocabulary_plant.go "var gone = filepath.Join(root, \"tests\", \"fix""tures\", \"access.json\")"

# The folders of the program's own code, one that is added among them, in
# one run: each plant is named.
label="vocabulary.sh reads each crate, the hosted half and what the pages share"
planted=(crates/cyfrd/src crates/emissary/src crates/vocabulary-plant/src enterprise/internal web/prism/shared/src)
for folder in "${planted[@]}"; do
  mkdir -p "$folder"
  printf '// A %s runs here.\n' "cata""lyst" > "$folder/vocabulary_plant.ts"
done
printf 'var says = fmt.Sprintf("It was for “%%s”.", asked)\n' > enterprise/internal/vocabulary_plant.go
printf 'export const says = "It waits for your approval";\n' > web/prism/shared/src/vocabulary-plant.ts
git add -N crates enterprise web/prism/shared/src
run scripts/ci/vocabulary.sh
missed=""
for said in "${planted[@]/%//vocabulary_plant.ts:1:}" enterprise/internal/vocabulary_plant.go:1: "web/prism/shared/src/vocabulary-plant.ts:1 says approval"; do
  grep -qF "$said" "$scratch/out" || missed="$missed $said"
done
if [ "$code" -eq 1 ] && [ -z "$missed" ]; then pass "$label"; else fail "$label"; echo "  missed:$missed"; fi
git reset -q
git clean -fdq

# A seed root nobody named is refused however many files it holds: a list
# as long as this one outlives a reader that stops at its first line.
# A value between marks that were typed by hand.
plant_marks() {
  label=$1
  printf '%s\n' "$3" > "$2"
  git add -N "$2"
  run scripts/ci/vocabulary.sh
  if [ "$code" -eq 1 ] && grep -qF "marks typed by hand around a value" "$scratch/out" && grep -qF "$2:" "$scratch/out"; then pass "$label"; else fail "$label"; fi
  git rm -q --cached "$2"
  rm -f "$2"
}
# shellcheck disable=SC2016 # the templates are the pages' own
plant_marks "vocabulary.sh refuses a value between marks typed by hand (its positive control)" \
  web/prism/app/src/vocabulary-plant.ts 'export const says = (title: string) => `the schedule “${title}”`;'
# shellcheck disable=SC2016
plant_marks "vocabulary.sh refuses a value with one such mark, in the kernel" \
  web/prism/kernel/src/vocabulary-plant.ts 'export const says = (name: string) => `“${name} asks`;'
plant_marks "vocabulary.sh refuses marks joined to a value, on the account's pages" \
  web/account/src/vocabulary-plant.js 'export const says = (name) => "It calls itself “" + name + "” now"'
plant_marks "vocabulary.sh refuses a value between marks typed by hand, in Rust" \
  crates/aqua/src/vocabulary_plant.rs 'fn says(asked: &str) -> String { format!("It was for “{asked}”.") }'
plant_marks "vocabulary.sh refuses a value between marks typed by hand, in Go" \
  apps/codex/cmd/vocabulary_plant.go 'var says = fmt.Sprintf("It was for “%s”.", asked)'

label="vocabulary.sh refuses another root of seed/, of many files"
mkdir -p seed/elsewhere/scrolls/cyfr/skills/avatars
for n in $(seq 75); do
  printf 'x\n' > "seed/elsewhere/scrolls/cyfr/skills/avatars/a-part-of-a-face-$n.svg"
done
git add -N seed/elsewhere
run scripts/ci/vocabulary.sh
if [ "$code" -eq 1 ] && [ ! -s "$scratch/err" ] && grep -qF "seed/ carries only its roots" "$scratch/out" &&
  [ "$(grep -c '^seed/elsewhere/' "$scratch/out")" -eq 75 ]; then pass "$label"; else fail "$label"; fi
git rm -rq --cached seed/elsewhere
rm -rf seed/elsewhere

label="vocabulary.sh refuses a seed/ whose files git cannot list"
mkdir "$scratch/no-list"
cat > "$scratch/no-list/git" <<SH
#!/bin/sh
[ "\$1 \$2" = "ls-files seed/*" ] && exit 128
exec "$(command -v git)" "\$@"
SH
chmod +x "$scratch/no-list/git"
PATH="$scratch/no-list:$PATH" run scripts/ci/vocabulary.sh
if [ "$code" -eq 1 ] && grep -qF "the tracked files of seed/ could not be listed" "$scratch/out"; then pass "$label"; else fail "$label"; fi

label="vocabulary.sh reads what the seed tells Aqua"
printf 'A %s runs here.\n' "cata""lyst" >> seed/aqua/rules.md
run scripts/ci/vocabulary.sh
if [ "$code" -eq 1 ] && grep -qF "seed/aqua/rules.md:" "$scratch/out"; then pass "$label"; else fail "$label"; fi
git checkout -q -- seed/aqua/rules.md

# A dependency's own name that holds a listed form as a prefix of a longer
# word is not CYFR's: wit-component's embed_component_metadata passes.
label="vocabulary.sh passes a dependency's name that holds a listed form inside a longer word"
printf '%s\n' "fn embed() { wit_component::embed_comp""onent_metadata(); }" > apps/locus/runner/src/vocabulary_plant.rs
git add -N apps/locus/runner/src/vocabulary_plant.rs
run scripts/ci/vocabulary.sh
check accepted
git rm -q --cached apps/locus/runner/src/vocabulary_plant.rs
rm -f apps/locus/runner/src/vocabulary_plant.rs

label="vocabulary.sh passes HEAD's tree with the planted words taken out"
run scripts/ci/vocabulary.sh
check accepted

cd "$root" || exit 1
git worktree remove --force "$vocabulary" > /dev/null 2>&1

cd "$root" || exit 1
echo "$((cases - failures)) of $cases cases passed"
[ "$failures" -eq 0 ]
