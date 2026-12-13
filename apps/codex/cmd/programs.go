// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(programsCmd)
	programsCmd.AddCommand(programsListCmd)
	programsCmd.AddCommand(programsGetCmd)
	programsCmd.AddCommand(programsTestCmd)
	programsCmd.AddCommand(programsEnableCmd)
	programsCmd.AddCommand(programsDisableCmd)
	programsCmd.AddCommand(programsRefreshCmd)
	programsCmd.AddCommand(programsRestartCmd)
	programsCmd.AddCommand(programsRemoveCmd)
}

var programsCmd = &cobra.Command{
	Use:     "programs",
	Short:   "Manage the programs CYFR runs",
	GroupID: "admin",
	Long: `List, test, enable, disable, refresh, restart and remove the programs CYFR
runs in Locus. Each program says how CYFR talks to it: its terminal, MCP, the
brain wire or the browser driver. The tools of a program that talks MCP
appear alongside built-in tools in tools/list as program_name:tool_name. Add
a program, or change its definition, on CYFR's Programs page.`,
}

var programsListCmd = &cobra.Command{
	Use:     "list",
	Aliases: []string{"ls"},
	Short:   "List the programs",
	Example: "  cyfr programs list",
	RunE: func(cmd *cobra.Command, args []string) error {
		result, err := newClient().CallTool(cmd.Context(), ops.Programs, ops.ProgramsListArgs{})
		if err != nil {
			return handleToolError(err)
		}
		printRows(result, "programs", "No programs.")
		return nil
	},
}

var programsGetCmd = &cobra.Command{
	Use:     "get <name>",
	Short:   "Get details of a program",
	Long:    "Show a program: its definition, how CYFR talks to it, its status and its tools.",
	Example: "  cyfr programs get gh",
	Args:    cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, err := pickProgram(cmd.Context(), args, "get", "Select a program")
		if err != nil || name == "" {
			return err
		}
		result, err := newClient().CallTool(cmd.Context(), ops.Programs, ops.ProgramsGetArgs{Name: name})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

var programsTestCmd = &cobra.Command{
	Use:     "test <name>",
	Short:   "Test a program",
	Long:    "Test a program and report what it answers: a brain's sign-in, or the tools of a program that talks MCP.",
	Example: "  cyfr programs test gh",
	Args:    cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, err := pickProgram(cmd.Context(), args, "test", "Select a program to test")
		if err != nil || name == "" {
			return err
		}
		result, err := newClient().CallTool(cmd.Context(), ops.Programs, ops.ProgramsTestArgs{Name: name})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

var programsEnableCmd = &cobra.Command{
	Use:     "enable <name>",
	Short:   "Enable a disabled program",
	Example: "  cyfr programs enable gh",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		result, err := newClient().CallTool(cmd.Context(), ops.Programs, ops.ProgramsEnableArgs{Name: args[0]})
		return printToggled(result, err, "Program", args[0], "enabled")
	},
}

var programsDisableCmd = &cobra.Command{
	Use:     "disable <name>",
	Short:   "Disable a program without removing it",
	Example: "  cyfr programs disable gh",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		result, err := newClient().CallTool(cmd.Context(), ops.Programs, ops.ProgramsDisableArgs{Name: args[0]})
		return printToggled(result, err, "Program", args[0], "disabled")
	},
}

var programsRefreshCmd = &cobra.Command{
	Use:   "refresh [name]",
	Short: "Re-discover the tools of programs that talk MCP",
	Long:  "Start one or every enabled program that talks MCP again and re-discover its tools.",
	Example: `  cyfr programs refresh       # refresh all
  cyfr programs refresh gh    # refresh one`,
	Args: cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		// No name is the batch, sent named: the tool refreshes nothing for
		// a call that names neither one program nor all.
		toolArgs := ops.ProgramsRefreshArgs{All: ops.Value(true)}
		if len(args) >= 1 {
			toolArgs = ops.ProgramsRefreshArgs{Name: ops.Value(args[0])}
		}
		result, err := newClient().CallTool(cmd.Context(), ops.Programs, toolArgs)
		if err != nil {
			return handleToolError(err)
		}
		printRefreshed(result)
		return nil
	},
}

var programsRestartCmd = &cobra.Command{
	Use:     "restart <name>",
	Short:   "Restart a program",
	Long:    "Stop a program in Locus and start it again at its next epoch.",
	Example: "  cyfr programs restart gh",
	Args:    cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, err := pickProgram(cmd.Context(), args, "restart", "Select a program to restart")
		if err != nil || name == "" {
			return err
		}
		result, err := newClient().CallTool(cmd.Context(), ops.Programs, ops.ProgramsRestartArgs{Name: name})
		if err != nil {
			return handleToolError(err)
		}
		return printRestarted(name, result)
	},
}

// printRestarted prints a restart's answer: the epoch moved whatever
// followed, and a program that is not ready after it says so, with the
// owner's reason, and fails the command. Nothing is retried.
func printRestarted(name string, result map[string]any) error {
	if flagJSON {
		output.JSON(result)
	}
	if result["status"] != "ready" {
		return fmt.Errorf("Program '%s' restarted at epoch %v, but it is not ready: %v", name, result["epoch"], result["error"])
	}
	if !flagJSON {
		fmt.Printf("Program '%s' restarted (%v, epoch %v).\n", name, result["status"], result["epoch"])
	}
	return nil
}

var programsRemoveCmd = &cobra.Command{
	Use:     "remove <name>",
	Aliases: []string{"rm", "delete"},
	Short:   "Remove a program",
	Long:    "Remove a program and stop it. Its tools no longer appear in tools/list.",
	Example: "  cyfr programs remove gh",
	Args:    cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, err := pickProgram(cmd.Context(), args, "remove", "Select a program to remove")
		if err != nil || name == "" {
			return err
		}
		result, err := newClient().CallTool(cmd.Context(), ops.Programs, ops.ProgramsDeleteArgs{Name: name})
		return printDone(result, err, "Program '%s' removed.\n", name)
	},
}

// pickProgram is the program args name, or the one the person picks.
func pickProgram(ctx context.Context, args []string, verb, title string) (string, error) {
	return pickTarget(ctx, args, selector{
		Title: title,
		Empty: "No programs.",
		Usage: "Usage: cyfr programs " + verb + " <name>",
		Fetch: func(ctx context.Context) ([]prompt.Option, error) {
			result, err := newClient().CallTool(ctx, ops.Programs, ops.ProgramsListArgs{})
			if err != nil {
				return nil, err
			}
			return rowOptions(result, "programs"), nil
		},
	})
}

// printRows prints each row of a list's answer under key: its name,
// status, whether it is enabled and how many tools it has.
func printRows(result map[string]any, key, empty string) {
	if flagJSON {
		output.JSON(result)
		return
	}
	rows, ok := result[key].([]any)
	if !ok || len(rows) == 0 {
		fmt.Println(empty)
		return
	}
	for _, r := range rows {
		row, ok := r.(map[string]any)
		if !ok {
			continue
		}
		enabled := "enabled"
		if b, ok := row["enabled"].(bool); ok && !b {
			enabled = "disabled"
		}
		fmt.Printf("  %-20s %-10s %-10s %v tools\n", row["name"], row["status"], enabled, row["tool_count"])
	}
}

// rowOptions are a list's rows under key as picker options, each labelled
// with its status.
func rowOptions(result map[string]any, key string) []prompt.Option {
	rows, _ := result[key].([]any)
	opts := make([]prompt.Option, 0, len(rows))
	for _, r := range rows {
		if row, ok := r.(map[string]any); ok {
			if name, ok := row["name"].(string); ok {
				status, _ := row["status"].(string)
				opts = append(opts, prompt.Option{Label: fmt.Sprintf("%s (%s)", name, status), Value: name})
			}
		}
	}
	return opts
}

// printDone prints an act's answer, or says in words that it is done.
func printDone(result map[string]any, err error, said, name string) error {
	if err != nil {
		return handleToolError(err)
	}
	if flagJSON {
		output.JSON(result)
	} else {
		fmt.Printf(said, name)
	}
	return nil
}

// printToggled prints an enable's or a disable's answer as the owner gave
// it: that nothing changed for a program already so, or the change and the
// sessions a disable ended.
func printToggled(result map[string]any, err error, kind, name, state string) error {
	if err != nil {
		return handleToolError(err)
	}
	if flagJSON {
		output.JSON(result)
		return nil
	}
	if result["changed"] == false {
		fmt.Printf("%s '%s' was already %s; nothing changed.\n", kind, name, state)
		return nil
	}
	fmt.Printf("%s '%s' %s.\n", kind, name, state)
	if ended, _ := result["ended"].([]any); len(ended) > 0 {
		fmt.Printf("It ended %d session(s):\n", len(ended))
		for _, e := range ended {
			if session, ok := e.(map[string]any); ok {
				fmt.Printf("  %v (%v)\n", session["session"], session["by"])
			}
		}
	}
	if unconfirmed, _ := result["unconfirmed"].([]any); len(unconfirmed) > 0 {
		fmt.Printf("%d session(s) did not answer in time, so they are not confirmed ended:\n", len(unconfirmed))
		for _, e := range unconfirmed {
			if session, ok := e.(map[string]any); ok {
				fmt.Printf("  %v\n", session["session"])
			}
		}
	}
	return nil
}

// printRefreshed prints what a refresh re-discovered and what failed.
func printRefreshed(result map[string]any) {
	if flagJSON {
		output.JSON(result)
		return
	}
	if list, ok := result["refreshed"].([]any); ok {
		names := make([]string, len(list))
		for i, v := range list {
			names[i] = fmt.Sprintf("%v", v)
		}
		fmt.Printf("Refreshed: %s\n", strings.Join(names, ", "))
	}
	if list, ok := result["failed"].([]any); ok && len(list) > 0 {
		b, _ := json.MarshalIndent(list, "", "  ")
		fmt.Printf("Failed:\n%s\n", string(b))
	}
}
