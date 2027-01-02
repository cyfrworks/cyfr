#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Sets up PyYAML on a runner that has none, by which the tests read the
# workflows: scripts/ci/pyyaml.sh. It is the system's, which is where Python
# looks under -I.
set -euo pipefail

python3 -I -c 'import yaml' 2>/dev/null && exit 0
here=$(cd "$(dirname "$0")" && pwd)
"$here/retry.sh" sudo apt-get update
"$here/retry.sh" sudo apt-get install -y python3-yaml
