// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"fmt"
	"github.com/cyfr/codex/internal/ops"
	"os"
	"strings"

	"github.com/cyfr/codex/internal/output"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(whoamiCmd)
}

// whoamiCmd displays who the command line calls CYFR as, and the push tokens
// this CYFR holds for them at the registry. Registry failures produce a
// warning while preserving the local identity output.
var whoamiCmd = &cobra.Command{
	Use:     "whoami",
	Short:   "Show who this command line calls CYFR as",
	GroupID: "identity",
	Long: `Display who this command line calls CYFR as: the API key's name, its
person's name and role (administrator or person), the address it called,
the namespaces whose push tokens this CYFR holds for them at the registry it
is configured with, and their athanor.

Composes the local identity (` + "`session.whoami`" + `) with what this CYFR
holds at the registry (` + "`registry.whoami`" + `), which asks the registry
nothing: a token held here may have been revoked there, and a protected
registry operation reports that when it is made. The two actions are split
so the auth sliver stays registry-free. A session failure ends the command;
a registry failure preserves the local identity and adds a warning.`,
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
// name and role and the address called first, then what this CYFR holds at
// the registry the server names (heldTokenLines), then Provider / Email /
// Athanor, and the pipe-delimited User ID for support and command-line
// filtering.
//
// The push-token lines are left out when this CYFR holds none of the
// person's push tokens, which only the Registry page of a CYFR in dev mode
// makes; `Registry push tokens: (not read)` says registry.whoami failed.
func renderWhoami(composed map[string]any, registryErr error) {
	session, _ := composed["session"].(map[string]any)
	registry, hasRegistry := composed["registry"].(map[string]any)

	userID, _ := session["user_id"].(string)
	email, _ := session["email"].(string)
	provider, _ := session["provider"].(string)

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

	if hasRegistry {
		for _, line := range heldTokenLines(registry) {
			fmt.Println(line)
		}
	} else {
		fmt.Println("Registry push tokens: (not read)")
	}

	if provider != "" {
		fmt.Printf("Provider: %s\n", prettyProvider(provider))
	}
	if email != "" {
		fmt.Printf("Email: %s\n", email)
	}
	if athanor, _ := session["athanor_id"].(string); athanor != "" {
		fmt.Printf("Athanor: %s\n", athanor)
	}

	fmt.Printf("User ID: %s\n", userID)

	if !hasRegistry && registryErr != nil {
		fmt.Fprintf(os.Stderr, "(registry.whoami failed: %v)\n", registryErr)
	}
}

// heldTokenLines renders registry.whoami's answer, labelled by the registry
// it names: the namespaces whose push tokens this CYFR holds, in the
// answer's order, and the stored rows that do not open, by id. Nothing for
// an answer that holds neither.
func heldTokenLines(registry map[string]any) []string {
	label := registryLabel(registry)

	var lines []string
	if held := rowTexts(registry["push_tokens"], "namespace"); len(held) > 0 {
		lines = append(lines, fmt.Sprintf("%s push tokens held here: %s", label, strings.Join(held, ", ")))
	}
	if damaged := rowTexts(registry["damaged_credentials"], "id"); len(damaged) > 0 {
		lines = append(lines, fmt.Sprintf("%s push tokens that do not open: %s", label, strings.Join(damaged, ", ")))
	}
	return lines
}

// registryLabel is the registry an answer names, or "Registry" when it
// names none.
func registryLabel(registry map[string]any) string {
	if label, _ := registry["registry"].(string); label != "" {
		return label
	}
	return "Registry"
}

// rowTexts reads one text field of each object of a list.
func rowTexts(rows any, key string) []string {
	list, _ := rows.([]any)
	values := make([]string, 0, len(list))
	for _, row := range list {
		object, _ := row.(map[string]any)
		if value, _ := object[key].(string); value != "" {
			values = append(values, value)
		}
	}
	return values
}

// prettyProvider renders how the session was signed for: the server's own
// word for it (passkey, device), or "unknown" when it names none.
func prettyProvider(p string) string {
	if p == "" {
		return "unknown"
	}
	return p
}
