// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import "github.com/spf13/cobra"

// testLinkKey is a tunnel key, and testPrivate the address on this computer of
// a server on port 4000 (testPrivateAt).
const (
	testLinkKey = "privkey:b09562be8a0bfee65eaeef5555dad1576019560663ae4616a0cef7b3c5e8c872,psk:6a681bf4064665498645f666e39f9c3917071baecf8685b0923468fd769c47bc"
	testPrivate = testPrivateAt + "4000"
)

// subcommand is parent's subcommand by its name or one of its aliases, or
// nil.
func subcommand(parent *cobra.Command, name string) *cobra.Command {
	for _, c := range parent.Commands() {
		if c.Name() == name || c.HasAlias(name) {
			return c
		}
	}
	return nil
}
