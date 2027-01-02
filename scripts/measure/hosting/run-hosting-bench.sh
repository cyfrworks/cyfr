#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The scorecard's rows K7 and K8, on 20 homes that are 40 users of this
# machine's kernel:
#   scripts/measure/hosting/run-hosting-bench.sh [--fake-home]
#       [--cyfrd FILE] [--teller FILE] [--prism DIR]
#       [--homes N] [--settle SECONDS] [--wakes N]
#
# FILE are the programs as this machine built them, of a release build, and
# DIR is web/prism/dist, which a real home answers `/` from. With --fake-home
# whichever program is not named is the stand-in's (hostd/fakehome), so that
# the harness itself is held to account without them; its numbers are then
# the stand-in's, and no row of the scorecard.
#
# cyfr-hostd (hostd/) runs in a container that reaches no network, with no
# capability but the five it needs, the homes' folders on a volume on this
# machine's disk. bench.py says what is proved and measured there, and reads
# the processes with rights the container itself does not have. The homes
# settle for 75 seconds before they are weighed: a teller that read its keys
# ends once it was idle for 60, and the cold one after it is what an idle
# home has. Stand-ins alone have no such state and settle for 5.
#
# The container runs on the processors this script may: a quarter of the
# machine under scripts/heavy-check.sh, which is how to run it on a host
# that others use. Two runs at once share the pages of the programs both
# run, which then count as private to neither: what is recorded is of a run
# alone.
#
# Exit 0 when every proof held and every number was measured, within its
# budget or not, which is said beside it; 1 otherwise; 64 on usage. The
# container, its volume, its image and the copies are removed however it ends.
set -euo pipefail

usage="usage: $0 [--fake-home] [--cyfrd FILE] [--teller FILE] [--prism DIR] [--homes N] [--settle SECONDS] [--wakes N]"
refuse() { echo "$1" >&2; exit 64; }

told=() fake=false cyfrd='' teller='' prism='' homes=20 settle='' wakes=100
while [ "$#" -gt 0 ]; do
  case $1 in
    --fake-home) fake=true; shift; continue ;;
    --cyfrd | --teller | --prism | --homes | --settle | --wakes) [ "$#" -ge 2 ] || refuse "$usage" ;;
    *) refuse "$usage" ;;
  esac
  case $1 in
    --cyfrd | --teller) [ -x "$2" ] && [ -f "$2" ] || refuse "$1 $2 is no program" ;;
    --prism) [ -f "$2/index.html" ] || refuse "$1 $2 is no built Prism" ;;
    *) [[ $2 =~ ^[1-9][0-9]{0,3}$ ]] || refuse "$1 is a number" ;;
  esac
  printf -v "${1#--}" %s "$2"
  shift 2
done
$fake || { [ -n "$cyfrd" ] && [ -n "$teller" ] && [ -n "$prism" ]; } ||
  refuse "--cyfrd, --teller and --prism name what is measured, or --fake-home stands in"
if [ -z "$settle" ]; then
  settle=75
  [ -n "$cyfrd$teller" ] || settle=5
fi

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
name=${PROOF_RUN_PREFIX:-}cyfr-hosting-bench-$$
# What is given, as copies that the homes' users may read: what a build
# writes is often its own user's alone.
given=$(mktemp -d "${TMPDIR:-/tmp}/$name.XXXXXX")
cleanup() {
  docker rm --force --volumes "$name" >/dev/null 2>&1 || true
  docker image rm "$name" >/dev/null 2>&1 || true
  rm -rf "$given"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# By a name of this run's own: another run's image of the same files is the
# same image, and goes with the last of its names.
docker build --quiet --tag "$name" --file "$here/Dockerfile" "$here/hostd" >/dev/null

scripts=/checkout/scripts/measure
mounts=(--volume "${here%/*}:$scripts:ro" --volume "$given:/given:ro")
serve=(/programs/cyfr-hostd --root /srv/cyfr --listen 127.0.0.1:4001 --admin /run/hostd/admin.sock --homes "$homes")
place() { # NAME FILE: has hostd run the program FILE, or the stand-in for none.
  local at=/programs/fake/$1
  if [ -n "$2" ]; then
    at=/given/$1
    cp "$2" "$given/$1"
  fi
  serve+=("--${1#cyfr-}" "$at")
}
place cyfrd "$cyfrd"
place cyfr-teller "$teller"
if [ -n "$prism" ]; then
  cp -r "$prism" "$given/prism"
  serve+=(--prism /given/prism)
fi
chmod -R a+rX "$given"

cpus=$(taskset -cp $$ | sed 's/.*: //')
docker run --detach --init --name "$name" --user 0:0 --network none --read-only --cpuset-cpus "$cpus" \
  --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add KILL --cap-add SETGID --cap-add SETUID \
  --tmpfs /run/hostd:mode=0700 --tmpfs /tmp --volume /srv/cyfr "${mounts[@]}" "$name" "${serve[@]}" >/dev/null
echo "on processors $cpus: cyfrd is ${cyfrd:-the stand-in}, the teller is ${teller:-the stand-in}"
[ -n "$cyfrd" ] || told=(--stand-in)
if ! docker exec --privileged "$name" python3 -I "$scripts/hosting/bench.py" run --settle "$settle" --wakes "$wakes" "${told[@]}"; then
  echo "the homes' log:" >&2
  docker logs --tail 40 "$name" >&2
  exit 1
fi
