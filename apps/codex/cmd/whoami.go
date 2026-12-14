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
registry operation reports that when it is made. The two are asked apart, so
a registry failure never hides who you are: a session failure ends the
command; a registry failure keeps the local identity and adds a warning.`,
	Example: `  cyfr whoami
  cyfr whoami --json`,
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		if err := noCYFRHere(client.BaseURL); err != nil {
			return err
		}

		result, sessionErr := client.CallTool(cmd.Context(), ops.Session, ops.SessionWhoamiArgs{})
		if sessionErr != nil {
			return handleToolError(sessionErr)
		}
		var session ops.SessionWhoamiAnswer
		if err := ops.ReadAnswer(result, &session); err != nil {
			return unreadable("session.whoami", ".")
		}

		// A registry failure keeps the local identity; an answer this
		// command line cannot read is its error, as session.whoami's is.
		held, registryErr := client.CallTool(cmd.Context(), ops.Registry, ops.RegistryWhoamiArgs{})
		var registry *ops.RegistryWhoamiAnswer
		if registryErr == nil {
			registry = &ops.RegistryWhoamiAnswer{}
			if err := ops.ReadAnswer(held, registry); err != nil {
				return unreadable("registry.whoami", ".")
			}
		}

		if flagJSON {
			output.JSON(composeWhoami(client.BaseURL, result, held, registryErr))
			return nil
		}

		renderWhoami(client.BaseURL, session, registry, registryErr)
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

	if registryErr != nil {
		out["registry_error"] = registryErr.Error()
	} else {
		out["registry"] = registry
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
func renderWhoami(address string, session ops.SessionWhoamiAnswer, registry *ops.RegistryWhoamiAnswer, registryErr error) {
	text := func(value *string) string {
		if value == nil {
			return ""
		}
		return *value
	}

	if keyName := text(session.KeyName); keyName != "" {
		fmt.Printf("Key: %s\n", keyName)
	}
	if session.Name != "" {
		fmt.Printf("Name: %s\n", session.Name)
	}
	if session.Role != "" {
		fmt.Printf("Role: %s\n", session.Role)
	}
	if address != "" {
		fmt.Printf("Address: %s\n", address)
	}

	if registry != nil {
		for _, line := range heldTokenLines(*registry) {
			fmt.Println(line)
		}
	} else {
		fmt.Println("Registry push tokens: (not read)")
	}

	if provider := text(session.Provider); provider != "" {
		fmt.Printf("Provider: %s\n", prettyProvider(provider))
	}
	if email := text(session.Email); email != "" {
		fmt.Printf("Email: %s\n", email)
	}
	if athanor := text(session.AthanorId); athanor != "" {
		fmt.Printf("Athanor: %s\n", athanor)
	}

	fmt.Printf("User ID: %s\n", text(session.UserId))

	if registry == nil && registryErr != nil {
		fmt.Fprintf(os.Stderr, "(registry.whoami failed: %v)\n", registryErr)
	}
}

// heldTokenLines renders registry.whoami's answer, labelled by the registry
// it names: the namespaces whose push tokens this CYFR holds, in the
// answer's order, and the stored rows that do not open, by id. Nothing for
// an answer that holds neither.
func heldTokenLines(registry ops.RegistryWhoamiAnswer) []string {
	label := registryLabel(registry)

	var lines []string
	if len(registry.PushTokens) > 0 {
		held := make([]string, 0, len(registry.PushTokens))
		for _, token := range registry.PushTokens {
			held = append(held, token.Namespace)
		}
		lines = append(lines, fmt.Sprintf("%s push tokens held here: %s", label, strings.Join(held, ", ")))
	}
	if len(registry.DamagedCredentials) > 0 {
		damaged := make([]string, 0, len(registry.DamagedCredentials))
		for _, row := range registry.DamagedCredentials {
			damaged = append(damaged, row.Id)
		}
		lines = append(lines, fmt.Sprintf("%s push tokens that do not open: %s", label, strings.Join(damaged, ", ")))
	}
	return lines
}

// registryLabel is the registry an answer names, or "Registry" when it
// names none.
func registryLabel(registry ops.RegistryWhoamiAnswer) string {
	if registry.Registry != "" {
		return registry.Registry
	}
	return "Registry"
}

// prettyProvider renders how the session was signed for: the server's own
// word for it (passkey, device), or "unknown" when it names none.
func prettyProvider(p string) string {
	if p == "" {
		return "unknown"
	}
	return p
}
