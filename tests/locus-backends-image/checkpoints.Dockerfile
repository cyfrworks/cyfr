# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What makes the suites' encrypted volume (checkpoints.py): cryptsetup's own
# tools, beside the filesystem's and the loop device's of the base, which is
# what Locus's image begins from (checkpoints.py names it). It is root:
# what makes a loop device, a dm-crypt mapping and a filesystem on it is, and it
# runs for the suites alone.
ARG BASE
FROM ${BASE}
RUN apt-get update \
  && apt-get install -y --no-install-recommends cryptsetup-bin dmsetup e2fsprogs \
  && rm -rf /var/lib/apt/lists/*
USER 0:0
