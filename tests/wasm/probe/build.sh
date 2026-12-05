#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Build probe.wasm, the runner's test reagent, from src/lib.rs,
# Cargo.toml, Cargo.lock and wit/, with
# apps/cyfr/test/support/test_wasm/build-fixture.sh (which says how).
#
# Usage, from anywhere in the repository:
#   build.sh            build, write probe.wasm, print its digests
#   build.sh --check    build and compare with the checked-in binary
#
# Requires the toolchain build-fixture.sh pins.
case "$#:${1:-}" in
  0: | 1:--check) ;;
  *)
    echo "usage: $0 [--check]" >&2
    exit 2
    ;;
esac
here="$(dirname "$0")"
exec "$here/../../../apps/cyfr/test/support/test_wasm/build-fixture.sh" probe "$here" "$@"
