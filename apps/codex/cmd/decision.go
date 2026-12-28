// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"errors"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

func init() {
	rootCmd.AddCommand(decisionCmd)
	decisionCmd.AddCommand(decisionListCmd)
	decisionCmd.AddCommand(decisionGetCmd)
	decisionCmd.AddCommand(decisionCorrelateCmd)

	addDecisionListFlags(decisionListCmd.Flags())
}

// addDecisionListFlags declares `cyfr decision list`'s flags on flags.
func addDecisionListFlags(flags *pflag.FlagSet) {
	flags.String("tool", "", "Filter by tool name")
	flags.String("admission", "", "Filter by admission (admitted, refused)")
	flags.String("refusal-class", "", "Filter by refusal class, e.g. forbidden or unauthenticated")
	flags.String("since", "", "ISO8601 timestamp — return decisions made at or after this time")
	flags.String("request", "", "Filter by request ID — returns every call in that chain")
	flags.Int("limit", 20, "Maximum number of results")
}

// decisionHeaders are the columns of `cyfr decision list`.
var decisionHeaders = []string{"call_id", "tool", "action", "admission", "refusal_class", "completion", "inserted_at"}

var decisionCmd = &cobra.Command{
	Use:     "decision",
	Short:   "View admission decisions",
	GroupID: "admin",
	Long: "List, inspect, and correlate admission decisions. Every call the server admitted or " +
		"refused is recorded once under its call ID, with how the admitted work ended.",
}

var decisionListCmd = &cobra.Command{
	Use:   "list",
	Short: "List recent admission decisions",
	Long: "List the athanor's recent admission decisions, newest first, with optional filters. " +
		"The host's own decisions, which name no athanor, are read by a platform admin on CYFR's " +
		"Settings page.",
	Example: `  cyfr decision list
  cyfr decision list --admission refused --refusal-class forbidden
  cyfr decision list --request req_01H...   # every call in one request's chain`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		toolArgs, err := decisionListArgs(cmd.Flags())
		if err != nil {
			return err
		}

		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Decision, toolArgs)
		if err != nil {
			return handleToolError(err)
		}
		// Read in both output modes: --json changes how a readable answer
		// is printed, never whether it is read.
		var listed ops.DecisionListAnswer
		if err := ops.ReadAnswer(result, &listed); err != nil {
			return errors.New("CYFR's answer to decision.list is not the shape this command line reads.")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		output.Table(decisionHeaders, decisionRows(listed))
		return nil
	},
}

var decisionGetCmd = &cobra.Command{
	Use:     "get <call_id>",
	Short:   "Show one admission decision",
	Long:    "Show every field of one admission decision by its call ID (call_…).",
	Example: `  cyfr decision get call_01abc123`,
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Decision, ops.DecisionGetArgs{CallId: args[0]})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

var decisionCorrelateCmd = &cobra.Command{
	Use:   "correlate <request_id>",
	Short: "Cross-reference a request's decisions with its logs and executions",
	Long: "Show every decision made under a request ID, with the call log rows, executions " +
		"and policy logs it left.",
	Example: "  cyfr decision correlate req_01abc123",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Decision, ops.DecisionCorrelateArgs{RequestId: args[0]})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

// decisionListArgs maps the list flags onto `decision.list`.
func decisionListArgs(flags *pflag.FlagSet) (any, error) {
	var filters ops.DecisionListArgs
	if v, _ := flags.GetString("tool"); v != "" {
		filters.Tool = ops.Value(v)
	}
	if v, _ := flags.GetString("admission"); v != "" {
		filters.Admission = ops.Value(v)
	}
	if v, _ := flags.GetString("refusal-class"); v != "" {
		filters.RefusalClass = ops.Value(v)
	}
	if v, _ := flags.GetString("since"); v != "" {
		filters.Since = ops.Value(v)
	}
	if v, _ := flags.GetString("request"); v != "" {
		filters.RequestId = ops.Value(v)
	}
	if v, _ := flags.GetInt("limit"); v != 20 {
		filters.Limit = ops.Value(v)
	}

	return filters, nil
}

// decisionRows renders a list answer's decisions as table rows. A field a
// decision leaves empty — no class on an admission, no completion yet —
// is blank rather than "<nil>".
// decisionRows is one table row per decision, a null field blank.
func decisionRows(listed ops.DecisionListAnswer) []map[string]string {
	rows := make([]map[string]string, 0, len(listed.Decisions))
	for _, d := range listed.Decisions {
		row := map[string]string{
			"call_id":       d.CallId,
			"tool":          text(d.Tool),
			"action":        text(d.Action),
			"admission":     string(d.Admission),
			"refusal_class": text((*string)(d.RefusalClass)),
			"completion":    text((*string)(d.Completion)),
			"inserted_at":   d.InsertedAt,
		}
		rows = append(rows, row)
	}
	return rows
}

// text is a nullable string as a table shows it: blank for null.
func text(value *string) string {
	if value == nil {
		return ""
	}
	return *value
}
