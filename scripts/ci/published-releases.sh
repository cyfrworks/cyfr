#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Prints the version of each release of CYFR's that is published, pre-releases
# among them and drafts not, a line each, the latest published first:
#   scripts/ci/published-releases.sh
#
# A tag is no release: its run may have published nothing. Every page of
# GitHub's list is read. Exit 0, with no line where none is published, or gh's
# status when GitHub could not be asked for each: what is printed then is not
# the list.
set -euo pipefail
export LC_ALL=C

[ "$#" -eq 0 ] || { echo "usage: $0" >&2; exit 64; }
gh api --paginate 'repos/cyfrworks/cyfr/releases?per_page=100' \
  --jq '.[] | select(.draft | not) | "\(.published_at) \(.tag_name)"' | sort -r | cut -d ' ' -f 2
