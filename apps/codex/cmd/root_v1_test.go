// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

// resetFlags gives every flag of the command line itself its default.
func resetFlags() {
	flagJSON, flagURL, flagContext, flagNoInteractive, flagToken = false, "", "", false, ""
}
