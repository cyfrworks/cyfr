#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The scorecard's row K11, what one home's own Locus costs while it is idle:
#   scripts/measure/hosting/measure-k11.sh [--image TAG] [--runs N]
#       [--settle SECONDS] [--json FILE]
#
# Starts docker-compose.yml's `locus` and `locus-guard` as they ship, with
# the keys of all three roles, N times from nothing (3), and says how long
# each took to answer and to hold its warm floor. The last is left idle for
# SECONDS (20) and weighed, role by role. k11.py says how each is read.
#
# TAG is the image, this checkout's own by default: scripts/image.sh builds
# it or finds it built. The stack's fixed networks let one of it run at a
# time, so N runs follow each other. Locus's containers run where Docker puts
# them, whatever processors this script may use.
#
# Exit 0 when every number was read; 1 otherwise; 64 on usage. The stack,
# its volumes, its networks and the image that reads /proc are removed however
# it ends; Locus's own stays, as scripts/image.sh keeps it.
set -euo pipefail

usage="usage: $0 [--image TAG] [--runs N] [--settle SECONDS] [--json FILE]"
refuse() { echo "$1" >&2; exit 64; }

image='' runs=3 settle=20 json=''
while [ "$#" -gt 0 ]; do
  [ "$#" -ge 2 ] || refuse "$usage"
  case $1 in
    --image | --json) ;;
    --runs | --settle) [[ $2 =~ ^[1-9][0-9]{0,3}$ ]] || refuse "$1 is a number" ;;
    *) refuse "$usage" ;;
  esac
  printf -v "${1#--}" %s "$2"
  shift 2
done

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
[ -n "$image" ] || image=$("$here/../../image.sh" --undated --for $$ locus)
# What reads another user's /proc, in a container of the host's processes.
# It goes by a name of this run's own, and with it.
reader=${PROOF_RUN_PREFIX:-}cyfr-k11-reader-$$
trap 'docker image rm "$reader" >/dev/null 2>&1 || true' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
docker build --quiet --tag "$reader" --file "$here/Dockerfile" "$here/hostd" >/dev/null
python3 -I "$here/k11.py" --image "$image" --reader "$reader" --runs "$runs" --settle "$settle" ${json:+--json "$json"}
