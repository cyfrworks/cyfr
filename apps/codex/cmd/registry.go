// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

// Registry namespace and push-token management commands.
// Each command delegates to the MCP registry tool, which resolves the push
// tokens CYFR stores for the person. They read; every change the registry
// needs signed by the person (minting, issuing and revoking tokens,
// claiming and verifying a publisher, a namespace's members) is made on
// the screen, on CYFR's Registry page, never here.
package cmd

import (
	"fmt"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/spf13/cobra"
)

func init() {
	// Top-level
	registryCmd.AddCommand(registryWhoamiCmd)
	registryCmd.AddCommand(registryGetNamespaceCmd)

	// tokens
	registryCmd.AddCommand(registryTokensCmd)
	registryTokensCmd.AddCommand(registryTokensListCmd)

	// members
	registryCmd.AddCommand(registryMembersCmd)
	registryMembersCmd.AddCommand(registryMembersListCmd)
}

// ----------------------------------------------------------------------------
// registry whoami — the push tokens this CYFR holds
// ----------------------------------------------------------------------------

var registryWhoamiCmd = &cobra.Command{
	Use:   "whoami",
	Short: "Show the push tokens this CYFR holds for you at the registry, by namespace",
	Long: `Queries the registry.whoami MCP action and prints the namespaces whose push
tokens this CYFR holds for you at the registry it is configured with, which
the answer names, and any stored token that no longer opens, by its id.

It asks the registry nothing: a token held here may have been revoked
there, and a protected registry operation reports that when it is made.
The registry half of ` + "`cyfr whoami`" + ` — use this form when you only
want what this CYFR holds.`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Registry, ops.RegistryWhoamiArgs{})
		if err != nil {
			return handleToolError(err, "Registry whoami failed")
		}
		var held ops.RegistryWhoamiAnswer
		if err := ops.ReadAnswer(result, &held); err != nil {
			return unreadable("registry.whoami", ".")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		lines := heldTokenLines(held)
		if len(lines) == 0 {
			lines = []string{registryLabel(held) + " push tokens held here: none"}
		}
		for _, line := range lines {
			fmt.Println(line)
		}
		return nil
	},
}

// ----------------------------------------------------------------------------
// registry get-namespace <slug>
// ----------------------------------------------------------------------------

var registryGetNamespaceCmd = &cobra.Command{
	Use:   "get-namespace <slug>",
	Short: "Inspect a namespace at the registry this CYFR is configured with",
	Long: `Public endpoint — returns the namespace's kind (personal / publisher /
reserved) and its DNS verification status. Works without a push token.`,
	Args:    cobra.ExactArgs(1),
	Example: "  cyfr registry get-namespace stripe.com",
	RunE: func(cmd *cobra.Command, args []string) error {
		slug := args[0]

		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Registry, ops.RegistryGetNamespaceArgs{Slug: slug})
		if err != nil {
			return handleToolError(err, "get-namespace failed")
		}

		if flagJSON {
			output.JSON(result)
			return nil
		}
		output.KeyValue(result)
		return nil
	},
}

// ----------------------------------------------------------------------------
// registry tokens list
// ----------------------------------------------------------------------------

var registryTokensCmd = &cobra.Command{
	Use:   "tokens",
	Short: "List a namespace's push tokens; issue and revoke them on CYFR's Registry page",
}

var registryTokensListCmd = &cobra.Command{
	Use:     "list <namespace>",
	Short:   "List push tokens for a namespace",
	Args:    cobra.ExactArgs(1),
	Example: "  cyfr registry tokens list alice",
	RunE: func(cmd *cobra.Command, args []string) error {
		slug := args[0]

		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Registry, ops.RegistryTokensListArgs{Slug: slug})
		if err != nil {
			return handleToolError(err, "tokens list failed")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		output.KeyValue(result)
		return nil
	},
}

// ----------------------------------------------------------------------------
// registry members list
// ----------------------------------------------------------------------------

var registryMembersCmd = &cobra.Command{
	Use:   "members",
	Short: "List a publisher namespace's members; change them on CYFR's Registry page",
	Long: `Publisher namespaces have members (admin / member); personal
namespaces do not. Members are added, changed and removed on CYFR's
Registry page.`,
}

var registryMembersListCmd = &cobra.Command{
	Use:     "list <namespace>",
	Short:   "List members of a publisher namespace",
	Args:    cobra.ExactArgs(1),
	Example: "  cyfr registry members list acme.com",
	RunE: func(cmd *cobra.Command, args []string) error {
		slug := args[0]

		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Registry, ops.RegistryMembersListArgs{Slug: slug})
		if err != nil {
			return handleToolError(err, "members list failed")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		output.KeyValue(result)
		return nil
	},
}
