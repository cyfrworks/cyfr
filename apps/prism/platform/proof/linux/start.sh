#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The container's own cgroups are systemd's to keep, and no others are seen.
set -eu
mount -o remount,rw /sys/fs/cgroup
exec /sbin/init
