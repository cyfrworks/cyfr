#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# Check how Docker Compose resolves the hosting stack without starting it.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
compose=(docker compose --env-file /dev/null
  --file "$root/docker-compose.yml" --file "$root/enterprise/locus.compose.yml"
  --profile locus)
export CYFRD_IMAGE=unused CYFR_LOCUS_DIR="$root"
unset CYFR_LOCUS_IMAGE

refuses_missing_image() {
  local output
  if output="$("${compose[@]}" config 2>&1)" || [[ $output != *"CYFR_LOCUS_IMAGE"* ]]; then
    printf 'Expected Compose to refuse a missing Locus image, got:\n%s\n' "$output" >&2
    return 1
  fi
}
refuses_missing_image
CYFR_LOCUS_IMAGE= refuses_missing_image

export CYFR_LOCUS_IMAGE=ghcr.io/cyfrworks/cyfr-locus@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
"${compose[@]}" config --format json | python3 -I -c '
import json
import os
import sys

services = json.load(sys.stdin)["services"]
for name in ("locus", "locus-guard"):
    if services[name]["image"] != os.environ["CYFR_LOCUS_IMAGE"]:
        sys.exit(f"{name} did not use CYFR_LOCUS_IMAGE")
'
