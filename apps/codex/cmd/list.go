// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"github.com/cyfr/codex/internal/ops"

	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/ref"
	"github.com/spf13/cobra"
)

func init() {
	listCmd.Flags().String("kind", "", "List one kind: r for reagents, t for tinctures")
	listCmd.Flags().Bool("embeddable", false, "List only the reagents another reagent may embed as a library")
	rootCmd.AddCommand(listCmd)
}

var listCmd = &cobra.Command{
	Use:     "list",
	Short:   "List installed entries",
	GroupID: "entries",
	Long:    "List the reagents and tinctures installed here, with each one's reference, kind and description.\n\n" + ops.Glossary["reference"],
	Example: `  cyfr list
  cyfr list --kind r
  cyfr list --embeddable
  cyfr list --json`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		toolArgs := ops.EntryListArgs{}
		filtered := false
		if kind, _ := cmd.Flags().GetString("kind"); kind != "" {
			toolArgs.Kind = ops.Value(kind)
			filtered = true
		}
		if embeddable, _ := cmd.Flags().GetBool("embeddable"); embeddable {
			toolArgs.Embeddable = ops.Value(true)
			filtered = true
		}
		result, err := client.CallTool(cmd.Context(), ops.Entry, toolArgs)
		if err != nil {
			return handleToolError(err, "List failed")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}

		var listed ops.EntryListAnswer
		if err := ops.ReadAnswer(result, &listed); err != nil {
			return errors.New("CYFR's answer to entry.list is not the shape this command line reads.")
		}
		if len(listed.Entries) == 0 {
			if filtered {
				fmt.Println("Nothing installed matches the filter.")
				return nil
			}
			fmt.Println("Nothing is installed.")
			fmt.Println("\nHint: 'cyfr pull <ref>' downloads one from the registry.")
			return nil
		}

		headers := []string{"REFERENCE", "KIND", "DESCRIPTION"}
		rows := make([]map[string]string, 0, len(listed.Entries))
		for _, entry := range listed.Entries {
			description := ""
			if entry.Description != nil {
				description = *entry.Description
			}
			rows = append(rows, map[string]string{
				"REFERENCE":   entry.EntryRef,
				"KIND":        ref.KindWord(string(entry.Kind)),
				"DESCRIPTION": description,
			})
		}
		output.Table(headers, rows)
		fmt.Fprintf(cmd.ErrOrStderr(), "\n%d installed.\n", len(rows))
		return nil
	},
}
