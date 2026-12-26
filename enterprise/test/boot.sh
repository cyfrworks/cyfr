#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Has cyfr-hostd run homes of the real cyfrd and cyfr-teller, as root and
# each home as its own users, in a container:
#   enterprise/test/boot.sh PROGRAMS [--bench]
#
# PROGRAMS is a folder with the two in it, for this machine's processor:
#   cargo build --release -p cyfrd -p teller, and target/release
#
# It proves that a home opens when it is asked for, drains and closes, opens
# again after it was killed, ends by itself when its daemon does, and is
# reported with its own words when it refuses. Whether this cyfrd makes setup
# links is said: where it does not, the tests of the fake home prove that
# part. With --bench it says what twenty homes take to wake and have of
# memory, on a volume of the container engine's disk.
#
# It takes about a minute, and half of one more to measure. A home's process
# asks for what the engine's own seccomp profile denies (pidfd_getfd), and
# this one starts it in a cgroup (clone3), so that the container has none.
# Exit 0 when all held, 1 when not, 64 on usage.
set -euo pipefail

usage="usage: $0 PROGRAMS [--bench]"
[ "$#" -ge 1 ] && [ "$#" -le 2 ] && [ "${2:---bench}" = --bench ] || { echo "$usage" >&2; exit 64; }
programs=$(cd "$1" && pwd -P)
for program in cyfrd cyfr-teller; do
  [ -f "$programs/$program" ] || { echo "$usage: there is no $programs/$program" >&2; exit 64; }
done

repository=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
image=ubuntu:26.04@sha256:6a06111c3b0a8600feadb270aec771dc239bf407b25625f93f44ab00e11f4d3c
built=$(mktemp -d "${TMPDIR:-/tmp}/cyfr-hostd-boot.XXXXXX")
trap 'rm -rf "${built:?}"' EXIT
chmod 755 "$built"
install -m 755 "$programs/cyfrd" "$programs/cyfr-teller" "$built/"
cd "$repository/enterprise"
go test -c -o "$built/boot.test" ./cmd/cyfr-hostd
go test -c -o "$built/bench.test" ./bench

# The homes are on a volume, which goes with the container.
within() { # FOLDER PROGRAM FLAG...
  docker run --rm --init --network none --cgroupns private --memory 6g --pids-limit 4096 \
    --security-opt writable-cgroups=true --security-opt seccomp=unconfined --cap-add SYS_PTRACE \
    --volume "$repository:$repository:ro" --volume "$built:/programs:ro" --volume /srv \
    --env CYFR_PROGRAMS=/programs --env CYFR_BENCH_DIR=/srv --env TMPDIR=/srv \
    --workdir "$repository/enterprise/$1" "$image" "/programs/$2" "${@:3}"
}
within cmd/cyfr-hostd boot.test -test.v -test.timeout 4m -test.run '^Test.*TheRealPrograms'
if [ "${2:-}" = --bench ]; then
  within bench bench.test -test.v -test.timeout 4m
fi
