#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes one release's multi-arch manifest of the digests its own run pushed,
# never of what a tag names, and pushes it by its digest alone: nothing names
# it until its release is out (scripts/release/publish.py names).
#
# Usage: scripts/ci/merge-image.sh IMAGE DIGEST DIGEST
#
# IMAGE is a repository and each DIGEST sha256:<64 lowercase hex>.
#
# Each DIGEST is one platform's build as pushed: an index holding the
# platform image and its provenance attestation, or a bare image manifest.
# Together they must be exactly one linux/amd64 and one linux/arm64 image.
# The index is reckoned first, which gives its digest, then pushed by that
# digest and read back by it: buildx pushes an index under the digest it
# has, whatever digest it was asked for, and exits 0. The manifests it
# lists, with their platforms, must be exactly the ones the given digests
# hold: one missing, added or moved to another platform fails the script and
# prints nothing. The same digests make the same index, so a run that is
# repeated prints the same one. It is printed on stdout.
#
# Exit status: 0 pushed, 1 the platforms or the index that is read back are
# not the ones given, 64 usage, 69 docker buildx or jq missing.
set -euo pipefail
# Byte by byte: under another locale a range can admit characters outside
# ASCII.
export LC_ALL=C

usage() {
  echo "usage: $0 IMAGE DIGEST DIGEST" >&2
  exit 64
}

[ "$#" -eq 3 ] || usage
image=$1
shift

# IMAGE is a repository: no tag on its last component, no digest.
case "$image" in
  '' | *[[:space:]]* | *@* ) usage ;;
esac
case "${image##*/}" in
  *:* ) usage ;;
esac
for digest in "$@"; do
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || usage
done

command -v jq > /dev/null || { echo "$0: jq is required" >&2; exit 69; }
docker buildx version > /dev/null 2>&1 || { echo "$0: docker buildx is required" >&2; exit 69; }

# A descriptor's platform as os/architecture[/variant].
platform='"\(.os)/\(.architecture)" + (if .variant then "/\(.variant)" else "" end)'

# The manifests the new index must list, each with its platform: an
# index's own entries, or a bare manifest with its config's platform.
given=$(
  for digest in "$@"; do
    raw=$(docker buildx imagetools inspect --raw "$image@$digest")
    if jq -e '.manifests | type == "array"' <<< "$raw" > /dev/null; then
      jq -r ".manifests[] | \"\\(.digest) \\(.platform | $platform)\"" <<< "$raw"
    else
      config=$(docker buildx imagetools inspect "$image@$digest" --format '{{json .Image}}')
      jq -r "\"$digest \\($platform)\"" <<< "$config"
    fi
  done | sort -u
)

platforms=$(awk '$2 != "unknown/unknown" { print $2 }' <<< "$given" | sort | tr '\n' ' ')
if [ "$platforms" != "linux/amd64 linux/arm64 " ]; then
  echo "$0: the digests given hold the platforms [ $platforms], not one linux/amd64 and one linux/arm64" >&2
  exit 1
fi

sources=()
for digest in "$@"; do sources+=("$image@$digest"); done
# The bytes buildx pushes, but for the line's end it prints them with.
index=$(docker buildx imagetools create --dry-run "${sources[@]}")
merged="sha256:$(printf '%s' "$index" | sha256sum | cut -d ' ' -f 1)"
docker buildx imagetools create --tag "$image@$merged" "${sources[@]}" >&2

listed=$(docker buildx imagetools inspect "$image@$merged" --format '{{json .Manifest}}' |
  jq -r ".manifests[]? | \"\\(.digest) \\(.platform | $platform)\"" | sort -u)
if [ "$listed" != "$given" ]; then
  echo "$0: $image@$merged is not the manifest of the digests given" >&2
  echo "  given:" $given >&2
  echo "  listed:" $listed >&2
  exit 1
fi

echo "$merged"
