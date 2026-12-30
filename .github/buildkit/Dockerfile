# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# What builds every image in CI and at a release, each by its digest: BuildKit
# itself, and the frontend that Dockerfile.locus names for BuildKit to read it
# by. Nothing is built of this file. It is where Dependabot finds the two and
# proposes their next versions (.github/dependabot.yml), scripts/ci/buildkit.sh
# tells the workflows the first, and `workspace-check deps` holds
# Dockerfile.locus's first line to the second.
FROM moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c AS buildkit
FROM docker/dockerfile:1.7-labs@sha256:b99fecfe00268a8b556fad7d9c37ee25d716ae08a5d7320e6d51c4dd83246894 AS frontend
# No container is started of either stage, and none would be root's.
USER 65534:65534
