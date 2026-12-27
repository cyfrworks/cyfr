#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Asks each image of a release what its cyfrd was built with, and prints the
# one fingerprint they all answer:
#   scripts/v2/release/schema.sh VERSION IMAGE...
#
# Each is asked by `cyfrd admin schema`, in a container that has no network
# and no home. One that is of another version, or that answers another
# fingerprint than the image before it, is no image of the release.
#
# Exit 0, 1 when they do not agree, 64 on usage.
set -euo pipefail

[ "$#" -ge 2 ] || { echo "usage: $0 VERSION IMAGE..." >&2; exit 64; }
version=$1 schema=''
shift
for image in "$@"; do
  said=$(docker run --rm --network none --entrypoint /usr/local/bin/cyfrd "$image" admin schema)
  [ "$(sed -n 's/^CYFR_RELEASE=//p' <<<"$said")" = "$version" ] || { echo "$image is not of $version: $said" >&2; exit 1; }
  its=$(sed -n 's/^CYFR_SCHEMA=//p' <<<"$said")
  [[ $its =~ ^[0-9a-f]{64}$ ]] || { echo "$image answers with no one fingerprint: $said" >&2; exit 1; }
  [ "${schema:=$its}" = "$its" ] || { echo "$image has the schema $its, and the one before it $schema" >&2; exit 1; }
done
echo "$schema"
