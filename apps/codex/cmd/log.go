// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"errors"
	"fmt"
	"os"
	"strconv"

	"github.com/cyfr/codex/internal/ops"

	"github.com/cyfr/codex/internal/output"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(logCmd)
	logCmd.AddCommand(logListCmd)
	logCmd.AddCommand(logGetCmd)
	logCmd.AddCommand(logCorrelateCmd)

	logListCmd.Flags().String("tool", "", "Filter by tool name")
	logListCmd.Flags().String("status", "", "Filter by status (pending, success, error)")
	logListCmd.Flags().Int("limit", 20, "Maximum number of results")
	logListCmd.Flags().String("since", "", "ISO8601 timestamp — return logs after this time")
	logListCmd.Flags().String("request", "", "Filter by request ID — returns every call in that chain")
}

var logCmd = &cobra.Command{
	Use:     "log",
	Short:   "View the call log",
	GroupID: "admin",
	Long: "List, inspect, and correlate the call log. Each call recorded as an admission decision in " +
		"your athanor has a row: where it came in, its tool and action, its sanitized input and output, " +
		"its status and its duration. Admitted discovery and the audit's own reads are not recorded, " +
		"and of file content, or a value that can be a secret, only the length is kept (not_kept_bytes).",
}

var logListCmd = &cobra.Command{
	Use:   "list",
	Short: "List recent calls in the call log",
	Long:  "List recent rows of the call log with optional filters for tool, status, and time range.",
	Example: `  cyfr log list
  cyfr log list --tool execution --status error
  cyfr log list --since 2026-03-01T00:00:00Z --limit 50
  cyfr log list --request req_01H...   # every call in one request's chain`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		toolArgs := ops.CallLogListArgs{}

		if v, _ := cmd.Flags().GetString("tool"); v != "" {
			toolArgs.Tool = ops.Value(v)
		}
		if v, _ := cmd.Flags().GetString("status"); v != "" {
			toolArgs.Status = ops.Value(v)
		}
		if v, _ := cmd.Flags().GetInt("limit"); v != 20 {
			toolArgs.Limit = ops.Value(v)
		}
		if v, _ := cmd.Flags().GetString("since"); v != "" {
			toolArgs.Since = ops.Value(v)
		}
		if v, _ := cmd.Flags().GetString("request"); v != "" {
			toolArgs.RequestId = ops.Value(v)
		}

		result, err := client.CallTool(cmd.Context(), ops.CallLog, toolArgs)
		if err != nil {
			return handleToolError(err)
		}
		// Read in both output modes: --json changes how a readable answer
		// is printed, never whether it is read.
		var listed ops.CallLogListAnswer
		if err := ops.ReadAnswer(result, &listed); err != nil {
			return errors.New("CYFR's answer to call_log.list is not the shape this command line reads.")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}

		// The call id is what log get reads, the request id what correlate
		// reads: a row shows both.
		headers := []string{"id", "request_id", "tool", "action", "status", "duration_ms", "timestamp"}
		rows := make([]map[string]string, 0, len(listed.Logs))
		for _, l := range listed.Logs {
			duration := ""
			if l.DurationMs != nil {
				duration = strconv.Itoa(int(*l.DurationMs))
			}
			rows = append(rows, map[string]string{
				"id":          l.Id,
				"request_id":  text(l.RequestId),
				"tool":        text(l.Tool),
				"action":      text(l.Action),
				"status":      string(l.Status),
				"duration_ms": duration,
				"timestamp":   l.Timestamp,
			})
		}
		output.Table(headers, rows)
		// Where the log begins, beside the rows, so a pipe carries rows alone.
		if listed.BeginsAt != nil {
			fmt.Fprintf(os.Stderr, "The call log begins at %s: it holds no earlier call.\n", *listed.BeginsAt)
		}
		return nil
	},
}

var logGetCmd = &cobra.Command{
	Use:     "get <call_id>",
	Short:   "Show full detail for a call",
	Long:    "Show all fields of one call log row, including its stored input and output, by the row's call ID (call_…).",
	Example: "  cyfr log get call_01abc123",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.CallLog, ops.CallLogGetArgs{Id: args[0]})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

var logCorrelateCmd = &cobra.Command{
	Use:     "correlate <request_id>",
	Short:   "Cross-reference a request with its decisions, executions and policy logs",
	Long:    "Show all related records (call log rows, admission decisions, executions, policy logs) for a given request ID.",
	Example: "  cyfr log correlate req_01abc123",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.CallLog, ops.CallLogCorrelateArgs{RequestId: args[0]})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}
