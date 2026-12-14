// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/cyfr/codex/internal/mcp"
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
		rows, err := programRows(result, ".")
		if err != nil {
			return err
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		printRows(rows, "No programs.")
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
		// Shown as read, in either output mode, once it reads.
		var answer ops.ProgramsGetAnswer
		if err := ops.ReadAnswer(result, &answer); err != nil {
			return unreadable("programs.get", ".")
		}
		return renderResult(result)
	},
}

var programsTestCmd = &cobra.Command{
	Use:     "test <name>",
	Short:   "Test a program",
	Long:    "Test a program that talks MCP, starting it when it is not running, and report its status, how many tools it offers and what it says of itself; cyfr programs get lists its tools. CYFR checks a brain's program only when a person signed in at a screen asks, so a key's test of one is refused.",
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
		if err != nil {
			return handleToolError(err)
		}
		var answer ops.ProgramsEnableAnswer
		if !answered("programs.enable", result, &answer) {
			return nil
		}
		turned := toggle{changed: answer.Changed}
		ended, _ := answer.Ended.Get()
		for _, e := range ended {
			turned.ended = append(turned.ended, [2]string{e.Session, e.By})
		}
		unconfirmed, _ := answer.Unconfirmed.Get()
		for _, u := range unconfirmed {
			turned.unconfirmed = append(turned.unconfirmed, u.Session)
		}
		return printToggled(result, turned, "Program", args[0], "enabled")
	},
}

var programsDisableCmd = &cobra.Command{
	Use:     "disable <name>",
	Short:   "Disable a program without removing it",
	Example: "  cyfr programs disable gh",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		result, err := newClient().CallTool(cmd.Context(), ops.Programs, ops.ProgramsDisableArgs{Name: args[0]})
		if err != nil {
			return handleToolError(err)
		}
		var answer ops.ProgramsDisableAnswer
		if !answered("programs.disable", result, &answer) {
			return nil
		}
		turned := toggle{changed: answer.Changed}
		ended, _ := answer.Ended.Get()
		for _, e := range ended {
			turned.ended = append(turned.ended, [2]string{e.Session, e.By})
		}
		unconfirmed, _ := answer.Unconfirmed.Get()
		for _, u := range unconfirmed {
			turned.unconfirmed = append(turned.unconfirmed, u.Session)
		}
		return printToggled(result, turned, "Program", args[0], "disabled")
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
		var answer ops.ProgramsRefreshAnswer
		if !answered("programs.refresh", result, &answer) {
			return nil
		}
		failed, _ := answer.Failed.Get()
		failures := make([]failure, 0, len(failed))
		for _, f := range failed {
			failures = append(failures, failure{Name: f.Name, Error: f.Error})
		}
		printRefreshed(result, answer.Refreshed, failures)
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
// followed. A program its owner answers in error after it says so, with
// the owner's reason, and fails the command; a ready one is summarized;
// any other status, which this command line does not read, and an answer
// it cannot read at all, is shown once as given and succeeds, for the
// restart happened. Nothing is retried.
func printRestarted(name string, result map[string]any) error {
	var answer ops.ProgramsRestartAnswer
	if !answered("programs.restart", result, &answer) {
		return nil
	}
	if answer.Status == "error" {
		if flagJSON {
			output.JSON(result)
		}
		reason, _ := answer.Error.Get()
		return fmt.Errorf("Program '%s' restarted at epoch %d, but it is not ready: %s", name, answer.Epoch, reason)
	}
	if answer.Status != "ready" {
		shownAsGiven("programs.restart", result)
		return nil
	}
	if flagJSON {
		return renderResult(result)
	}
	fmt.Printf("Program '%s' restarted (%s, epoch %d).\n", name, answer.Status, answer.Epoch)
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
			return programOptions(ctx, newClient())
		},
	})
}

// programOptions are the listed programs as a picker offers them, each by
// its name with its status; a list this command line cannot read stops the
// command before it acts.
func programOptions(ctx context.Context, client *mcp.Client) ([]prompt.Option, error) {
	result, err := client.CallTool(ctx, ops.Programs, ops.ProgramsListArgs{})
	if err != nil {
		return nil, err
	}
	rows, err := programRows(result, "; nothing was changed.")
	if err != nil {
		return nil, err
	}
	return rowOptions(rows), nil
}

// listedRow is one row of a programs or a connections list: its name, its
// status, whether it is enabled and how many tools it has.
type listedRow struct {
	Name      string
	Status    string
	Enabled   bool
	ToolCount ops.Int
}

// unreadable is the error of a read this command line cannot read, tail
// saying what became of the command.
func unreadable(operation, tail string) error {
	return fmt.Errorf("CYFR's answer to %s is not the shape this command line reads%s", operation, tail)
}

// programRows are the rows of programs.list's answer, or the error of an
// answer this command line cannot read.
func programRows(result map[string]any, tail string) ([]listedRow, error) {
	var answer ops.ProgramsListAnswer
	if err := ops.ReadAnswer(result, &answer); err != nil {
		return nil, unreadable("programs.list", tail)
	}
	rows := make([]listedRow, 0, len(answer.Programs))
	for _, p := range answer.Programs {
		rows = append(rows, listedRow{Name: p.Name, Status: p.Status, Enabled: p.Enabled, ToolCount: p.ToolCount})
	}
	return rows, nil
}

// printRows prints each row of a list.
func printRows(rows []listedRow, empty string) {
	if len(rows) == 0 {
		fmt.Println(empty)
		return
	}
	for _, row := range rows {
		enabled := "enabled"
		if !row.Enabled {
			enabled = "disabled"
		}
		fmt.Printf("  %-20s %-10s %-10s %d tools\n", row.Name, row.Status, enabled, row.ToolCount)
	}
}

// rowOptions are a list's rows as picker options, each labelled with its
// status.
func rowOptions(rows []listedRow) []prompt.Option {
	opts := make([]prompt.Option, 0, len(rows))
	for _, row := range rows {
		opts = append(opts, prompt.Option{Label: fmt.Sprintf("%s (%s)", row.Name, row.Status), Value: row.Name})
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

// toggle is what an enable or a disable answered: whether it changed
// anything, the sessions a disable ended, each with who ran it, and those
// that did not confirm their end in time.
type toggle struct {
	changed     bool
	ended       [][2]string
	unconfirmed []string
}

// printToggled prints an enable's or a disable's answer as the owner gave
// it: that nothing changed for a program already so, or the change and the
// sessions a disable ended.
func printToggled(result map[string]any, turned toggle, kind, name, state string) error {
	if flagJSON {
		output.JSON(result)
		return nil
	}
	if !turned.changed {
		fmt.Printf("%s '%s' was already %s; nothing changed.\n", kind, name, state)
		return nil
	}
	fmt.Printf("%s '%s' %s.\n", kind, name, state)
	if len(turned.ended) > 0 {
		fmt.Printf("It ended %d session(s):\n", len(turned.ended))
		for _, session := range turned.ended {
			fmt.Printf("  %s (%s)\n", session[0], session[1])
		}
	}
	if len(turned.unconfirmed) > 0 {
		fmt.Printf("%d session(s) did not answer in time, so they are not confirmed ended:\n", len(turned.unconfirmed))
		for _, session := range turned.unconfirmed {
			fmt.Printf("  %s\n", session)
		}
	}
	return nil
}

// failure is one program or connection a refresh of every one could not
// refresh, and why.
type failure struct {
	Name  string `json:"name"`
	Error string `json:"error"`
}

// printRefreshed prints what a refresh re-discovered and what failed.
func printRefreshed(result map[string]any, refreshed []string, failed []failure) {
	if flagJSON {
		output.JSON(result)
		return
	}
	fmt.Printf("Refreshed: %s\n", strings.Join(refreshed, ", "))
	if len(failed) > 0 {
		b, _ := json.MarshalIndent(failed, "", "  ")
		fmt.Printf("Failed:\n%s\n", string(b))
	}
}
