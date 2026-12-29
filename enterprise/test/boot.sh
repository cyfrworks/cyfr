#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Has cyfr-hostd run homes of the real cyfrd and cyfr-teller, as root and
# each home as its own users, in a container:
#   enterprise/test/boot.sh PROGRAMS [--bench] [--locus IMAGE]
#
# PROGRAMS is a folder with the two in it, for this machine's processor:
#   cargo build --release -p cyfrd -p teller, and target/release
#
# It proves that the operator who makes a home is given the link that sets it
# up, and that the home opens when it is asked for, drains and closes, opens
# again after it was killed, ends by itself when its daemon does, and is
# reported with its own words when it refuses. A home that is kept in object
# storage is had back from there, goes to another node and back with its
# keyring, and is taken over by a node that stands by for it once its own is cut
# off. With --bench it says what twenty homes take to wake and have of memory, on a
# volume of the container engine's disk.
#
# With --locus a home has a Locus of that image beside it, by the machine's own
# engine. That container is on the machine's own network and has the engine's
# socket, as cyfr-hostd has where it is installed, with the homes in a folder
# that has one path in it and on the machine. It needs the AppArmor profile that
# scripts/ci/apparmor-profile.sh loads.
#
# It takes about a minute, and a quarter of one to measure. A home's process
# asks for what the engine's own seccomp profile denies (pidfd_getfd), and
# this one starts it in a cgroup (clone3), so that the container has none.
# Exit 0 when all held, 1 when not, 64 on usage.
set -euo pipefail

usage="usage: $0 PROGRAMS [--bench] [--locus IMAGE]"
refuse() { echo "$1" >&2; exit 64; }
[ "$#" -ge 1 ] && [ -d "$1" ] || refuse "$usage"
programs=$(cd "$1" && pwd -P)
shift
bench=false locus=''
while [ "$#" -gt 0 ]; do
  case $1 in
    --bench) bench=true; shift ;;
    --locus) [ "$#" -ge 2 ] && [ -n "$2" ] || refuse "$usage"; locus=$2; shift 2 ;;
    *) refuse "$usage" ;;
  esac
done
for program in cyfrd cyfr-teller; do
  [ -f "$programs/$program" ] || refuse "there is no $programs/$program"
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

more=(--network none)
# The homes are on a volume, which goes with the container.
within() { # FOLDER PROGRAM FLAG...
  docker run --rm --init --cgroupns private --memory 6g --pids-limit 4096 \
    --security-opt writable-cgroups=true --security-opt seccomp=unconfined --cap-add SYS_PTRACE \
    --volume "$repository:$repository:ro" --volume "$built:/programs:ro" --volume /srv \
    --env CYFR_PROGRAMS=/programs --env CYFR_BENCH_DIR=/srv --env TMPDIR=/srv "${more[@]}" \
    --workdir "$repository/enterprise/$1" "$image" "/programs/$2" "${@:3}"
}
within cmd/cyfr-hostd boot.test -test.v -test.timeout 4m -test.run '^Test.*TheRealPrograms'
if "$bench"; then
  within bench bench.test -test.v -test.timeout 4m
fi
if [ -n "$locus" ]; then
  # Its homes' own users pass through it, whatever this shell's mask is.
  mkdir -m 755 "$built/homes"
  more=(--network host --volume /var/run/docker.sock:/var/run/docker.sock --env "CYFR_LOCUS_IMAGE=$locus"
    --volume "$built/homes:$built/homes" --env "TMPDIR=$built/homes")
  within cmd/cyfr-hostd boot.test -test.v -test.timeout 4m -test.run '^TestARealHomeHasARealLocus$'
fi
