#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Gives an image one name, and reads it back. Which image has which name is
# scripts/release/publish.py's to say, by a release that is out:
# scripts/ci/tag-image.sh IMAGE NAME DIGEST
#
# IMAGE is a repository, NAME a release's version or latest, and DIGEST the
# manifest that release.json names. Where NAME leads to it already, nothing is
# written.
#
# Exit status: 0 it names it, 1 it does not, 64 usage, 69 docker buildx or jq
# missing.
set -euo pipefail
# Byte by byte: under another locale a range can admit characters outside
# ASCII.
export LC_ALL=C

usage() {
  echo "usage: $0 IMAGE NAME DIGEST" >&2
  exit 64
}

[ "$#" -eq 3 ] || usage
image=$1 name=$2 digest=$3

# IMAGE is a repository: no tag on its last component, no digest.
case "$image" in
  '' | *[[:space:]]* | *@* ) usage ;;
esac
case "${image##*/}" in
  *:* ) usage ;;
esac
[[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || usage
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || usage

command -v jq > /dev/null || { echo "$0: jq is required" >&2; exit 69; }
docker buildx version > /dev/null 2>&1 || { echo "$0: docker buildx is required" >&2; exit 69; }

named() { docker buildx imagetools inspect "$image:$name" --format '{{json .Manifest}}' | jq -r '.digest'; }

if [ "$(named 2> /dev/null || true)" = "$digest" ]; then
  echo "$image:$name is $digest already"
  exit 0
fi
docker buildx imagetools create --tag "$image:$name" "$image@$digest" >&2
is=$(named)
if [ "$is" != "$digest" ]; then
  echo "$0: $image:$name names $is, not $digest" >&2
  exit 1
fi
echo "$image:$name is $digest"
