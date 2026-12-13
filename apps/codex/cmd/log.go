// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"fmt"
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
	Short:   "View MCP request logs",
	GroupID: "admin",
	Long:    "List, inspect, and correlate MCP request logs. Every tool call is recorded with full input/output, status, and duration.",
}

var logListCmd = &cobra.Command{
	Use:   "list",
	Short: "List recent MCP request logs",
	Long:  "List recent MCP request logs with optional filters for tool, status, and time range.",
	Example: `  cyfr log list
  cyfr log list --tool execution --status error
  cyfr log list --since 2026-03-01T00:00:00Z --limit 50
  cyfr log list --request req_01H...   # every call in one request's chain`,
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
		if flagJSON {
			output.JSON(result)
			return nil
		}

		logs, _ := result["logs"].([]any)
		// The call id is what log get reads, the request id what correlate
		// reads: a row shows both.
		headers := []string{"id", "request_id", "tool", "action", "status", "duration_ms", "timestamp"}
		rows := make([]map[string]string, 0, len(logs))
		for _, entry := range logs {
			m, ok := entry.(map[string]any)
			if !ok {
				continue
			}
			row := make(map[string]string, len(headers))
			for _, h := range headers {
				row[h] = fmt.Sprintf("%v", m[h])
			}
			rows = append(rows, row)
		}
		output.Table(headers, rows)
		return nil
	},
}

var logGetCmd = &cobra.Command{
	Use:     "get <call_id>",
	Short:   "Show full detail for a request log",
	Long:    "Show all fields for a single MCP request log, including input and output payloads, by the row's call ID (call_…).",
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
	Long:    "Show all related records (request logs, admission decisions, executions, policy logs) for a given request ID.",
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
