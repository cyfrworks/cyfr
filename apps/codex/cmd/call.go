// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"fmt"

	"github.com/cyfr/codex/internal/output"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(callCmd)
}

var callCmd = &cobra.Command{
	Use:     "call <tool> [json-args]",
	Short:   "Invoke any MCP tool directly",
	GroupID: "admin",
	Long:    "Directly invoke any registered MCP tool by name, passing an optional JSON object as arguments. Useful for debugging, scripting, and accessing tools that don't have a dedicated CLI command.",
	Example: `  cyfr call system '{"action":"status"}'
  cyfr call entry '{"action":"search","query":"sentiment"}'
  cyfr call vault '{"action":"list"}'
  cyfr call file '{"action":"read","path":"data/notes.txt"}'
  cyfr call file '{"action":"write","path":"data/notes.txt","content":"Buy flour"}'`,
	Args: cobra.RangeArgs(1, 2),
	RunE: func(cmd *cobra.Command, args []string) error {
		toolArgs, err := callObject(args[1:])
		if err != nil {
			return err
		}

		client := newClient()
		result, err := client.CallTool(cmd.Context(), args[0], toolArgs)
		if err != nil {
			return handleToolError(err)
		}

		output.JSON(result)
		return nil
	},
}

// callObject is a call's arguments as given, read strictly (jsonObject):
// none is an empty object, and anything but one JSON object is refused.
func callObject(given []string) (map[string]any, error) {
	if len(given) == 0 {
		return map[string]any{}, nil
	}
	object, err := jsonObject(given[0])
	if err != nil {
		return nil, fmt.Errorf("Invalid JSON: %w", err)
	}
	return object, nil
}
