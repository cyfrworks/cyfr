#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
#   RELEASE_BOOT_IMAGE=IMAGE tests/prism-app-proof/machine/build.sh FOLDER
#
# Makes the small Linux of the proof (`Dockerfile`), for the processor it is
# made on: FOLDER/kernel and FOLDER/root. IMAGE is the home's own image, whose
# programs, Prism and seed are the ones that run, and Locus's runner and role
# are this checkout's (scripts/locus-bins.sh).
set -euo pipefail
[ "$#" -eq 1 ] || { echo "usage: $0 FOLDER" >&2; exit 64; }
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
context=$(mktemp -d)
trap 'rm -rf "$context"' EXIT
{ read -r runner; read -r role; } < <("$root/scripts/locus-bins.sh" pair)
cp "$here/Dockerfile" "$here/init" "$here/home.sh" "$context/"
cp "$runner" "$context/runner"
cp "$role" "$context/role"
docker build --quiet --build-arg "HOMES=$RELEASE_BOOT_IMAGE" --output "type=local,dest=$1" "$context"
