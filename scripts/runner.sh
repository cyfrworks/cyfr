#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Check, build or name the WASM runner's crate (apps/locus/runner):
#   scripts/runner.sh check   lint, test and single, one after another
#   scripts/runner.sh lint    rustfmt's check, and clippy with every warning
#                             an error
#   scripts/runner.sh test    the crate's tests
#   scripts/runner.sh single  its tests of a run's posts in flight together
#                             again with each runner held to one processor
#                             (taskset), a runner's default, one test at a
#                             time: the tests hold every runner to the same
#                             first processor, so tests run side by side
#                             would time each other, not the runner
#   scripts/runner.sh build   the release binary and its stamp beside it,
#                             the pair; prints the binary's path
#   scripts/runner.sh take IMAGE  the same pair, of the binary that a Locus image
#                             made of this checkout has, which nobody builds
#                             here again; prints the binary's path
#   scripts/runner.sh shipped its tests of what the release binary imports, and
#                             of what it leaves in memory, on the pair
#   scripts/runner.sh stamp   prints the stamp of the checkout's sources
#   scripts/runner.sh pair    prints the binary's path when the pair is
#                             there and its stamp is the checkout's; exit
#                             1, saying why, when it is missing or stale
#
# The stamp is the one hash of everything the binary is built from: the
# SHA-256 of the list of SHA-256 sums of every file under apps/locus/runner and
# crates/prima but their tests, the workspace's Cargo.toml and Cargo.lock,
# rust-toolchain.toml and wit/, sorted by path from the checkout's root.
# `build` writes it, as it stood when the build began, to cyfr-runner.stamp
# beside the binary, so a source changed during the build leaves the pair
# stale. scripts/locus-bins.sh builds a missing or stale pair with the runtime
# role's test build beside it; the Go runtime's tests refuse one.
#
# Every cargo step is --locked to the committed Cargo.lock, under the Rust
# release rust-toolchain.toml names, and builds the one crate and what it
# depends on, never beside the workspace's others: it has serde_json keep each
# number's text, and Cargo gives a dependency every feature that the packages it
# builds together ask for. It builds into _build/runner unless CARGO_TARGET_DIR
# names another folder, so that what is built with that feature is apart from
# target/ too. The release binary is of the workspace's profile runner-release,
# under which a panic aborts and nothing unwinds. The tests' runner is built to
# abort too, so that what they read of it, its imports among it, is so of the one
# that ships. The crate's tests read the vector files under contracts/vectors.
# suites.yml's job locus-bins runs build; its job runner runs what check does, on
# two machines; and its job runner-release runs shipped on the pair locus-bins
# built, and tests/runner-pair-test.sh, which holds pair's refusals.
#
# Exit 0 when every step passed, cargo's status at the first that failed,
# 1 for a pair missing or stale, 64 on usage, 69 without cargo, rustfmt,
# clippy or (for check and single) taskset, or (for stamp and pair) sha256sum.
set -uo pipefail

usage() { echo "usage: $0 check|lint|test|single|build|take IMAGE|shipped|stamp|pair" >&2; exit 64; }
case "$#:${1:-}" in 1:take) usage ;; 1:* | 2:take) ;; *) usage ;; esac
root=$(cd "$(dirname "$0")/.." && pwd -P) || exit 1
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$root/_build/runner}
release=$CARGO_TARGET_DIR/runner-release

stamp() {
  command -v sha256sum >/dev/null || { echo "runner: no sha256sum on PATH (coreutils)" >&2; return 69; }
  (cd "$root" && find apps/locus/runner crates/prima Cargo.toml Cargo.lock rust-toolchain.toml wit \
    \( -path apps/locus/runner/tests -o -path crates/prima/tests -o -path crates/prima/fuzz \) -prune -o -type f -print0 |
    LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
}

pair() {
  local want
  want=$(stamp) || return
  [ -x "$release/cyfr-runner" ] || { echo "runner: $release/cyfr-runner is not built (scripts/runner.sh build)" >&2; return 1; }
  [ "$(cat "$release/cyfr-runner.stamp" 2>/dev/null)" = "$want" ] ||
    { echo "runner: $release/cyfr-runner is stale: its stamp is not the checkout's (scripts/runner.sh build)" >&2; return 1; }
  echo "$release/cyfr-runner"
}

case "$1" in
  stamp) stamp; exit ;;
  pair) pair; exit ;;
esac
cd "$root" || exit 1
command -v cargo >/dev/null || { echo "runner: no cargo on PATH (CONTRIBUTING.md names the Rust toolchain)" >&2; exit 69; }

has_lints() {
  for tool in fmt clippy; do
    cargo "$tool" --version >/dev/null 2>&1 ||
      { echo "runner: cargo $tool is not installed for rust-toolchain.toml's release" >&2; exit 69; }
  done
}
has_taskset() { command -v taskset >/dev/null || { echo "runner: no taskset on PATH (util-linux)" >&2; exit 69; }; }
tests() { cargo test --locked --config 'profile.dev.panic="abort"' -p cyfr-runner "$@"; }
lint() { cargo fmt -p cyfr-runner --check && cargo clippy --locked -p cyfr-runner --all-targets -- -D warnings; }
single() { CYFR_TEST_RUNNER_CPUS=1 tests --test runner -- --test-threads=1 posts::; }

case "$1" in
  check)
    has_lints
    has_taskset
    lint || exit
    tests || exit
    single
    ;;
  lint) has_lints; lint ;;
  test) tests ;;
  single) has_taskset; single ;;
  build)
    built=$(stamp) || exit
    cargo build --locked --profile runner-release -p cyfr-runner || exit
    printf '%s\n' "$built" > "$release/cyfr-runner.stamp" || exit
    echo "$release/cyfr-runner"
    ;;
  take)
    built=$(stamp) || exit
    held=$(docker create "$2") || exit
    mkdir -p "$release" && docker cp "$held:/usr/local/bin/cyfr-runner" "$release/cyfr-runner" >&2
    took=$?
    docker rm "$held" >/dev/null
    [ "$took" -eq 0 ] || exit "$took"
    printf '%s\n' "$built" > "$release/cyfr-runner.stamp" || exit
    echo "$release/cyfr-runner"
    ;;
  shipped)
    binary=$(pair) || exit
    CYFR_TEST_RUNNER_BINARY=$binary tests --test runner -- every_libc_import _left_in_the_runners_memory
    ;;
  *) usage ;;
esac
