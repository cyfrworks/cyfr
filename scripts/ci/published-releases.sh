#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Prints the version of each release of CYFR's that is published, pre-releases
# among them and drafts not, a line each, the latest published first:
#   scripts/ci/published-releases.sh
#
# A tag is no release: its run may have published nothing. Exit 0, with no line
# where none is published, or gh's status when GitHub could not be asked.
set -euo pipefail

[ "$#" -eq 0 ] || { echo "usage: $0" >&2; exit 64; }
exec gh release list --repo cyfrworks/cyfr --exclude-drafts --limit 1000 --json tagName,publishedAt \
  -q 'sort_by(.publishedAt) | reverse | .[].tagName'
