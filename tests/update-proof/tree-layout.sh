# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash disable=SC2034 # read by who sources it
#
# Where this tree has what a release of it is made by. A proof that makes a
# release of another commit's tree sources that tree's own, by tree_layout of
# tests/lib/candidate-release.sh, so that each side is made by its own files,
# whatever they are named and wherever they are. It sets these and does nothing
# else, and a path is from the tree's root.

# What the home's image is built by.
TREE_DOCKERFILE=Dockerfile.cyfrd
# The folder of version.sh, schema.sh, scaffold.sh and manifest.sh.
TREE_RELEASE=scripts/v2/release
# The Go build tags `cyfr` is built with, more than one with spaces between,
# or empty for none.
TREE_CLI_TAGS=cyfr_v2
