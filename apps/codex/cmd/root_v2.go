// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import "github.com/spf13/cobra"

// What cyfr says of itself.
const (
	rootShort = "CYFR on this computer: set it up, start it, reach it, and keep it"
	rootLong  = `cyfr sets a CYFR up on this computer and looks after it: it starts and stops
it, updates it, takes a snapshot of it and puts one back, and says how it is
reached. What a person does in their CYFR they do in the CYFR app or a browser.

Exit status: 0 on success; 1 on a failure; 3 when cyfr up, update,
restore or access started CYFR on this machine only, because
the tailnet machine is not ready to serve it (not the one .env names, not
joined, or HTTPS off; the message says what to do);
130 when interrupted at a prompt.`
)

func init() {
	rootCmd.AddGroup(&cobra.Group{ID: "server", Title: "Server:"})
}

// forAPerson words a problem every command meets alike: each is worded where
// it is found.
func forAPerson(err error) error { return err }

// sayFailure prints a command's failure and answers it as it was said.
func sayFailure(err error) error {
	sayError(err)
	return err
}
