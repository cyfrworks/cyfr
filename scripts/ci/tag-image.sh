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
# release.json names by now. The version is moved to it and read back, and
# only when VERSION is a bare release version, MAJOR.MINOR.PATCH, is :latest
# moved to it too, by the digest, whatever the version names by then. Any
# other VERSION, a pre-release's, leaves :latest where it was. A run that is
# repeated ends where the first one would have.
#
# Exit status: 0 each names it, 1 one does not, 64 usage, 69 docker buildx or
# jq missing.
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
if [[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  name_it latest
fi
