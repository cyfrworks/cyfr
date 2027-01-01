#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Gives a release's image a public name: its version, before the release is
# shown, and :latest once it is.
#
# Usage: scripts/ci/tag-image.sh IMAGE VERSION DIGEST [latest]
#
# IMAGE is a repository, VERSION the release's version (a tag name, never
# latest) and DIGEST the manifest scripts/ci/merge-image.sh printed, which
# release.json names by now. The name is moved to it and read back.
#
# :latest goes forward only. It is moved to the digest when VERSION is the
# highest there is of the published releases that are not pre-releases
# (scripts/ci/published-releases.sh). So a pre-release leaves it where it was,
# and so does a release that is not published, or that a later one came after.
# One publication runs at a time (release.yml), so no other release is published
# between the reading and the move.
#
# Exit status: 0 it names it, or :latest stays where it is, 1 it does not or the
# releases could not be read, 64 usage, 69 docker buildx or jq missing.
set -euo pipefail
# Byte by byte: under another locale a range can admit characters outside
# ASCII.
export LC_ALL=C

usage() {
  echo "usage: $0 IMAGE VERSION DIGEST [latest]" >&2
  exit 64
}

[ "$#" -eq 3 ] || { [ "$#" -eq 4 ] && [ "$4" = latest ]; } || usage
image=$1 version=$2 digest=$3

# IMAGE is a repository: no tag on its last component, no digest.
case "$image" in
  '' | *[[:space:]]* | *@* ) usage ;;
esac
case "${image##*/}" in
  *:* ) usage ;;
esac
if ! [[ "$version" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || [ "$version" = latest ]; then
  usage
fi
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || usage

command -v jq > /dev/null || { echo "$0: jq is required" >&2; exit 69; }
docker buildx version > /dev/null 2>&1 || { echo "$0: docker buildx is required" >&2; exit 69; }

name_it() {
  local named
  docker buildx imagetools create --tag "$image:$1" "$image@$digest" >&2
  named=$(docker buildx imagetools inspect "$image:$1" --format '{{json .Manifest}}' | jq -r '.digest')
  if [ "$named" != "$digest" ]; then
    echo "$0: $image:$1 names $named, not $digest" >&2
    exit 1
  fi
}

if [ "$#" -eq 3 ]; then
  name_it "$version"
  exit 0
fi
release='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$version" =~ $release ]] || exit 0
published=$("$(dirname "$0")/published-releases.sh") || { echo "$0: the published releases could not be read, so $image:latest stays" >&2; exit 1; }
highest=$(for its in $published; do [[ "$its" =~ $release ]] && echo "$its" || true; done | sort -V | tail -n 1)
if [ "$highest" = "$version" ]; then
  name_it latest
else
  echo "$image:latest stays where it is: the latest release that is published is ${highest:-none}, not $version" >&2
fi
