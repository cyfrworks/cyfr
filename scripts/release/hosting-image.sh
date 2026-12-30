#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes this tree's image of a hosting machine (enterprise.Dockerfile) on a
# home's that Docker has here, where there is no release's to take:
#   scripts/release/hosting-image.sh HOME NAME
#
# HOME is the home's image and NAME what the one made on it is called. A release
# makes its own of the same file, on the home's image that it pushed
# (.github/workflows/release.yml).
#
# Exit 0 made, 1 not, 64 usage.
set -euo pipefail

[ "$#" -eq 2 ] && [ -n "$1" ] && [ -n "$2" ] || { echo "usage: $0 HOME NAME" >&2; exit 64; }
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
version=$(scripts/release/version.sh)
# By Docker's own builder, whatever other is in use: it alone has HOME.
docker buildx build --builder default --quiet --load --tag "$2" --build-arg "CYFR=$1" --build-arg "VERSION=$version" \
  --build-context hosting=enterprise --file scripts/release/enterprise.Dockerfile . >/dev/null ||
  { echo "$0: no hosting machine's image was made on $1" >&2; exit 1; }
