#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# image-pin.sh DOCKERFILE NAME: the image of that name which a Dockerfile of
# this checkout begins a stage from, with its tag and its digest. What runs a
# program in the image it ships in, or is built with, asks here, so a pin
# stands in the Dockerfile alone. Where the file has none, one without a
# digest, or two that differ, it says so and ends 65.
set -euo pipefail
[ "$#" -eq 2 ] || { echo "usage: scripts/lib/image-pin.sh DOCKERFILE NAME" >&2; exit 64; }
file="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/$1"
pin=$(awk -v name="$2" '$1 == "FROM" { split($2, of, /[:@]/); if (of[1] == name) print $2 }' "$file" | sort -u)
[[ "$pin" =~ ^[a-z0-9./-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$ ]] ||
  { echo "image-pin: $1 begins from no one $2 image by its digest: ${pin:-none}" >&2; exit 65; }
printf '%s\n' "$pin"
