#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The linker, timed: Cargo reports a crate's link as part of its compile, so
# where the two are told apart rustc is given this as its linker
# (CARGO_TARGET_<TRIPLE>_LINKER). It runs cc with what it is given, exits as
# cc does, and adds `<start> <end>`, in seconds with their fraction, to
# CYFR_LINK_LOG when that is set.
start=$EPOCHREALTIME
cc "$@"
status=$?
[ -z "${CYFR_LINK_LOG:-}" ] || printf '%s\t%s\n' "$start" "$EPOCHREALTIME" >>"$CYFR_LINK_LOG"
exit "$status"
