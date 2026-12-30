#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Gives a release's image its public names, which is the last a release does:
# the version, and :latest for one that is not a pre-release.
#
# Usage: scripts/ci/tag-image.sh IMAGE VERSION DIGEST
#
# IMAGE is a repository, VERSION the release's version (a tag name, never
# latest) and DIGEST the manifest scripts/ci/merge-image.sh printed, which
# release.json names by now. The version is moved to it and read back.
#
# :latest goes forward only. It is moved to the digest too when VERSION is the
# highest there is of the published releases that are not pre-releases
# (scripts/ci/published-releases.sh). So a pre-release leaves it where it was,
# and so does a release whose names are given again, or only then, after a
# later one was published. One publication runs at a time (release.yml), so no
# other release is published between the reading and the move.
#
# Exit status: 0 each names it, 1 one does not or the releases could not be
# read, 64 usage, 69 docker buildx or jq missing.
set -euo pipefail
# Byte by byte: under another locale a range can admit characters outside
# ASCII.
export LC_ALL=C

usage() {
  echo "usage: $0 IMAGE VERSION DIGEST" >&2
  exit 64
}

[ "$#" -eq 3 ] || usage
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

name_it "$version"
release='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$version" =~ $release ]] || exit 0
published=$("$(dirname "$0")/published-releases.sh") || { echo "$0: the published releases could not be read, so $image:latest stays" >&2; exit 1; }
highest=$(printf '%s\n' "$version" $published | grep -E "$release" | sort -V | tail -n 1)
if [ "$highest" = "$version" ]; then
  name_it latest
else
  echo "$image:latest stays where it is: $highest is published, and later than $version" >&2
fi
