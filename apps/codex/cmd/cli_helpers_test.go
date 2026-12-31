// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import "github.com/spf13/cobra"

// testLinkPublic is a tunnel key's public half, the private name vectors'
// first row's, testPrivate the address on this computer of the server it is
// of, on port 4000 (testPrivateAt), and testLinkLine the .env lines the first
// run writes for it.
const (
	testLinkKey    = "privkey:b09562be8a0bfee65eaeef5555dad1576019560663ae4616a0cef7b3c5e8c872,psk:6a681bf4064665498645f666e39f9c3917071baecf8685b0923468fd769c47bc"
	testLinkPublic = "6b6b937aca103230d149eb148efbcfb59e6d1f05bb04dc648ac3e92339eae74a"
	testPrivate    = testPrivateAt + "4000"
	testLinkLine   = "CYFR_LINK_PUBLIC=" + testLinkPublic + "\n" + testHomeLine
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
