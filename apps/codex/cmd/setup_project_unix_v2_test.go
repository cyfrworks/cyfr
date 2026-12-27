// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix && cyfr_v2

package cmd

// saysOpen has the docker of setup's work answer for the CYFR it started: it
// is open.
func (p workProject) saysOpen() {
	p.answer("exec.out", `CYFR_ROSTER={"state":"open","slots":[]}`+"\n")
}
