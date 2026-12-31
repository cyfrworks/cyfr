#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Prints the BuildKit that CI and a release build images with, by its digest,
# as .github/buildkit/Dockerfile names it: scripts/ci/buildkit.sh
#
# Exit 0, or 1 where that file names none, or more than one.
set -euo pipefail

file="$(dirname "$0")/../../.github/buildkit/Dockerfile"
named=$(sed -nE 's/^FROM (moby\/buildkit:[^@ ]+@sha256:[0-9a-f]{64}) AS buildkit$/\1/p' "$file")
[ -n "$named" ] && [ "$(wc -l <<<"$named")" -eq 1 ] || { echo "$0: $file names no one BuildKit by its digest" >&2; exit 1; }
echo "$named"
