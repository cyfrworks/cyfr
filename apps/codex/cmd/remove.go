// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"fmt"
	"github.com/cyfr/codex/internal/ops"

	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(removeCmd)
}

var removeCmd = &cobra.Command{
	Use:     "remove [reference]",
	Short:   "Remove an entry [interactive]",
	GroupID: "entries",
	Long:    "Remove a reagent or tincture installed here. Also revokes its profiles and consents.\nRun without arguments for interactive selection.",
	Example: `  cyfr remove r:local.sentiment:1.0.0
  cyfr remove t:local.my-dashboard:0.1.0
  cyfr remove`,
	Args: cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		normalized, err := pickTarget(cmd.Context(), args, selector{
			Title: "Select an entry to remove",
			Empty: "Nothing is installed. Nothing to remove.",
			Usage: "Usage: cyfr remove <reference>",
			Fetch: func(ctx context.Context) ([]prompt.Option, error) {
				return prompt.FetchEntries(ctx, client, "")
			},
			Normalize: func(ctx context.Context, arg string) (string, error) {
				return resolveRef(ctx, client, arg)
			},
		})
		if err != nil {
			return err
		}

		// Confirm before removing — for an argument-given ref too, not just
		// a picked one.
		if prompt.IsInteractive(flagNoInteractive) {
			confirmed, err := prompt.Confirm(cmd.Context(), fmt.Sprintf("Remove '%s'?", normalized))
			if err != nil {
				if prompt.IsAborted(err) {
					return prompt.ErrAborted
				}
				return fmt.Errorf("Prompt failed: %w", err)
			}
			if !confirmed {
				fmt.Println("Cancelled.")
				return nil
			}
		}

		result, err := client.CallTool(cmd.Context(), ops.Component, ops.ComponentDeleteArgs{Reference: normalized})
		if err != nil {
			return handleToolError(err, "Delete failed")
		}
		if flagJSON {
			output.JSON(result)
		} else {
			fmt.Printf("Deleted '%s'.\n", normalized)
			if note, ok := result["note"].(string); ok && note != "" {
				fmt.Printf("Note: %s\n", note)
			}
		}
		return nil
	},
}
