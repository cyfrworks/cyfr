#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Test one shard of the workspace's crates, so that three machines share them:
#   scripts/ci/crate-shard.sh SHARD CARGO-OPTION...
#   scripts/ci/crate-shard.sh --list SHARD|apart
#
# SHARD is `first`, `second` or `third`, which take about as long as each other:
# opus and aqua are the two longest by far, and lead one each. Each package of
# the workspace is in one of them. CARGO-OPTION says which
# packages `cargo test` builds, `--workspace` or `-p` each: all of them are
# built whichever the shard, since Cargo gives a dependency the features that
# the packages it builds together ask for, and a shard built alone would be
# tested on others. Cargo then hands each test program, and each crate's tests
# in its documentation, to this script (`target.<cfg>.runner`), which runs it
# where its package is of the shard and says that it is another's where not.
#
# The packages `apart` are in none, and no CARGO-OPTION names one: the runner
# is built and tested by itself (scripts/runner.sh), since a feature it asks for
# would be given to every crate built beside it.
#
# Exit cargo's status, 1 for a package that is in no shard, 64 on usage.
set -euo pipefail

usage() { echo "usage: $0 first|second|third CARGO-OPTION... | --list first|second|third|apart" >&2; exit 64; }

shard() {
  case "$1" in
    first) echo contracts-gen opus prima teller workspace-check ;;
    second) echo aqua aqua-core aqua-memory arca canvas ;;
    third)
      echo bridge-discord bridge-slack bridge-telegram bridge-whatsapp compendium cyfr-fixture cyfrd emissary \
        sanctum
      ;;
    apart) echo cyfr-runner ;;
    *) usage ;;
  esac
}

[ "$#" -ge 2 ] || usage
case "$1" in
  --list) [ "$#" -eq 2 ] || usage; shard "$2" ;;
  # What Cargo calls: a program of the package CARGO_PKG_NAME, and its arguments.
  --run)
    [ "$#" -ge 3 ] || usage
    mine="$(shard "$2")" all="$(for one in first second third; do shard "$one"; done | paste -sd ' ')" package="${CARGO_PKG_NAME:?is what Cargo tells a runner}"
    shift 2
    case " $mine " in *" $package "*) exec "$@" ;; esac
    case " $all " in
      *" $package "*) echo "$package is of another shard" ;;
      *) echo "::error::$package is in no shard of scripts/ci/crate-shard.sh" >&2; exit 1 ;;
    esac
    ;;
  first | second | third)
    self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/crate-shard.sh"
    of="$1"
    shift
    exec cargo test --locked "$@" --config "target.'cfg(all())'.runner = ['$self', '--run', '$of']"
    ;;
  *) usage ;;
esac
