// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"fmt"
	"github.com/cyfr/codex/internal/ops"
	"os"

	"github.com/cyfr/codex/internal/output"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(whoamiCmd)
}

// whoamiCmd displays who the command line calls CYFR as, and their registry
// namespace memberships. Registry failures produce a warning while preserving
// the local identity output.
var whoamiCmd = &cobra.Command{
	Use:     "whoami",
	Short:   "Show who this command line calls CYFR as",
	GroupID: "identity",
	Long: `Display who this command line calls CYFR as: the API key's name, its
person's name and role (administrator or person), the address it called,
their name at the registry CYFR is configured with, their athanor and their
publisher memberships.

Composes the local identity (` + "`session.whoami`" + `) with the registry
identity (` + "`registry.whoami`" + `). The two actions are split so the
auth sliver stays registry-free; push-token state lives under the Compendium
registry tool. A session failure ends the command; a registry failure
preserves the local identity and adds a warning.`,
	Example: `  cyfr whoami
  cyfr whoami --json`,
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		if err := noCYFRHere(client.BaseURL); err != nil {
			return err
		}

		session, sessionErr := client.CallTool(cmd.Context(), ops.Session, ops.SessionWhoamiArgs{})
		if sessionErr != nil {
			return handleToolError(sessionErr)
		}

		registry, registryErr := client.CallTool(cmd.Context(), ops.Registry, ops.RegistryWhoamiArgs{})
		// Don't abort on registry errors — the local identity is still useful.

		composed := composeWhoami(client.BaseURL, session, registry, registryErr)

		if flagJSON {
			output.JSON(composed)
			return nil
		}

		renderWhoami(composed, registryErr)
		return nil
	},
}

// composeWhoami merges the two-action responses into a single shape so the
// JSON output is stable and --json consumers see both halves in one payload.
// The address is the one this command line called: the server answers none.
func composeWhoami(address string, session, registry map[string]any, registryErr error) map[string]any {
	out := map[string]any{
		"address": address,
		"session": session,
	}

	if registry != nil {
		out["registry"] = registry
	}

	if registryErr != nil {
		out["registry_error"] = registryErr.Error()
	}

	return out
}

// renderWhoami prints a flat, labelled property list: the key, its person's
// name and role and the address called first, then the registry's name
// line, labelled by the registry the server answers it is configured with
// (cyfr.run unless CYFR_REGISTRY_URL names another) — the personal-namespace
// slug when claimed, or a parenthetical status when not. Provider / Email /
// Athanor follow, memberships render as a single line when present.
//
// Five states drive the `<registry> name:` line:
//
//   - claimed:       `alice`
//   - unclaimed:     `(no personal namespace claimed)`
//   - no tokens:     `(no push tokens)`
//   - not read:      `Registry name: (not read)`, registry.whoami failed
//   - signed out:    skipped; output is just `No API key.`
//
// The pipe-delimited User ID follows the identity and membership fields
// for support and command-line filtering.
func renderWhoami(composed map[string]any, registryErr error) {
	session, _ := composed["session"].(map[string]any)
	registry, hasRegistry := composed["registry"].(map[string]any)

	userID, _ := session["user_id"].(string)
	email, _ := session["email"].(string)
	provider, _ := session["provider"].(string)

	// Signed out (no local identity at all).
	if userID == "" {
		fmt.Println("No API key.")
		fmt.Fprintln(os.Stderr, "Make one on CYFR's API Keys page and pass it with --token or CYFR_TOKEN.")
		return
	}

	address, _ := composed["address"].(string)
	if keyName, _ := session["key_name"].(string); keyName != "" {
		fmt.Printf("Key: %s\n", keyName)
	}
	if name, _ := session["name"].(string); name != "" {
		fmt.Printf("Name: %s\n", name)
	}
	if role, _ := session["role"].(string); role != "" {
		fmt.Printf("Role: %s\n", role)
	}
	if address != "" {
		fmt.Printf("Address: %s\n", address)
	}

	authenticated, _ := registry["authenticated"].(bool)
	personal := personalSlug(registry)

	// The registry name line — primary identity, at the registry the
	// server names.
	var cyfrUser string
	var hint string
	switch {
	case hasRegistry && authenticated && personal != "":
		cyfrUser = personal
	case hasRegistry && authenticated:
		cyfrUser = "(no personal namespace claimed)"
		hint = "Your name is not finished yet: finish it in Settings."
	case hasRegistry:
		cyfrUser = "(no push tokens)"
		hint = "Sync push tokens on CYFR's Registry page."
	default:
		cyfrUser = "(not read)"
	}
	label, _ := registry["registry"].(string)
	if label == "" {
		label = "Registry"
	}

	fmt.Printf("%s name: %s\n", label, cyfrUser)
	if provider != "" {
		fmt.Printf("Provider: %s\n", prettyProvider(provider))
	}
	if email != "" {
		fmt.Printf("Email: %s\n", email)
	}
	if athanor, _ := session["athanor_id"].(string); athanor != "" {
		fmt.Printf("Athanor: %s\n", athanor)
	}

	if hasRegistry {
		if memberships, ok := registry["memberships"].([]any); ok && len(memberships) > 0 {
			fmt.Print("Memberships: ")
			for i, m := range memberships {
				entry, _ := m.(map[string]any)
				slug, _ := entry["slug"].(string)
				role, _ := entry["role"].(string)
				if i > 0 {
					fmt.Print(", ")
				}
				if role == "" {
					fmt.Print(slug)
				} else {
					fmt.Printf("%s (%s)", slug, role)
				}
			}
			fmt.Println()
		}
	}

	fmt.Printf("User ID: %s\n", userID)

	if hint != "" {
		fmt.Fprintln(os.Stderr, hint)
	}
	if !hasRegistry && registryErr != nil {
		fmt.Fprintf(os.Stderr, "(registry.whoami failed: %v)\n", registryErr)
	}
}

// prettyProvider renders how the session was signed for: the server's own
// word for it (passkey, device), or "unknown" when it names none.
func prettyProvider(p string) string {
	if p == "" {
		return "unknown"
	}
	return p
}

// personalSlug extracts the personal-namespace slug from the registry response,
// returning "" when absent. Handles both the map shape from the authoritative
// response and a nil entry under the same key.
func personalSlug(registry map[string]any) string {
	if registry == nil {
		return ""
	}
	personal, ok := registry["personal_namespace"].(map[string]any)
	if !ok || personal == nil {
		return ""
	}
	slug, _ := personal["slug"].(string)
	return slug
}
