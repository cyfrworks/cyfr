#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Sets an image of the release that is being made out for its scan, its start
# and its proofs, under the tag they know it by: the very image, by the digest
# it was pushed by.
#
# Usage: scripts/ci/candidate-image.sh IMAGE DIGEST TAG
#
# IMAGE is a repository, DIGEST sha256:<64 lowercase hex>, one platform's
# build as pushed, and TAG a local name. What TAG named before, it no longer
# does. Docker holds what it pulls to the digest, so nothing else is taken
# for it, and no tag of the registry's is read.
#
# Exit status: 0 set out, 1 it could not be pulled, 64 usage.
set -euo pipefail

if [ "$#" -ne 3 ] || [ -z "$1" ] || [ -z "$3" ] || ! [[ "$2" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "usage: $0 IMAGE DIGEST TAG" >&2
  exit 64
fi
"$(dirname "$0")/retry.sh" docker pull --quiet "$1@$2" || {
  echo "$0: $1@$2 could not be pulled" >&2
  exit 1
}
docker tag "$1@$2" "$3"
