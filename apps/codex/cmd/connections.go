// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"fmt"

	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(connectionsCmd)
	connectionsCmd.AddCommand(connectionsListCmd)
	connectionsCmd.AddCommand(connectionsGetCmd)
	connectionsCmd.AddCommand(connectionsTestCmd)
	connectionsCmd.AddCommand(connectionsEnableCmd)
	connectionsCmd.AddCommand(connectionsDisableCmd)
	connectionsCmd.AddCommand(connectionsRefreshCmd)
	connectionsCmd.AddCommand(connectionsRemoveCmd)
}

var connectionsCmd = &cobra.Command{
	Use:     "connections",
	Short:   "Manage the MCP servers CYFR reaches at a URL",
	GroupID: "admin",
	Long: `List, test, enable, disable, refresh and remove the connections: MCP servers
elsewhere (Notion, GitHub, custom servers) that CYFR reaches at their URL. A
connection's tools appear alongside built-in tools in tools/list as
connection_name:tool_name. Add a connection, or change its definition, on
CYFR's MCP servers page.`,
}

var connectionsListCmd = &cobra.Command{
	Use:     "list",
	Aliases: []string{"ls"},
	Short:   "List the connections",
	Example: "  cyfr connections list",
	Args:    cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		result, err := newClient().CallTool(cmd.Context(), ops.Connections, ops.ConnectionsListArgs{})
		if err != nil {
			return handleToolError(err)
		}
		listed, err := connectionRows(result, ".")
		if err != nil {
			return err
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		rows := make([]listedRow, 0, len(listed))
		for _, c := range listed {
			rows = append(rows, listedRow{Name: c.Name, Status: c.Status, Enabled: c.Enabled, ToolCount: c.ToolCount})
		}
		printRows(rows, "No connections.")
		return nil
	},
}

var connectionsGetCmd = &cobra.Command{
	Use:     "get <name>",
	Short:   "Get details of a connection",
	Long:    "Show a connection: its definition, its status and its tools.",
	Example: "  cyfr connections get notion",
	Args:    cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, err := pickConnection(cmd.Context(), args, "get", "Select a connection")
		if err != nil || name == "" {
			return err
		}
		result, err := newClient().CallTool(cmd.Context(), ops.Connections, ops.ConnectionsGetArgs{Name: name})
		if err != nil {
			return handleToolError(err)
		}
		// Shown as read, in either output mode, once it reads.
		var answer ops.ConnectionsGetAnswer
		if err := ops.ReadAnswer(result, &answer); err != nil {
			return unreadable("connections.get", ".")
		}
		return renderResult(result)
	},
}

var connectionsTestCmd = &cobra.Command{
	Use:     "test <name>",
	Short:   "Test a connection",
	Long:    "Connect to the server again and report whether it answers, with its tools.",
	Example: "  cyfr connections test notion",
	Args:    cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, err := pickConnection(cmd.Context(), args, "test", "Select a connection to test")
		if err != nil || name == "" {
			return err
		}
		result, err := newClient().CallTool(cmd.Context(), ops.Connections, ops.ConnectionsTestArgs{Name: name})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

var connectionsEnableCmd = &cobra.Command{
	Use:     "enable <name>",
	Short:   "Enable a disabled connection",
	Example: "  cyfr connections enable notion",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		result, err := newClient().CallTool(cmd.Context(), ops.Connections, ops.ConnectionsEnableArgs{Name: args[0]})
		if err != nil {
			return handleToolError(err)
		}
		var answer ops.ConnectionsEnableAnswer
		if !answered("connections.enable", result, &answer) {
			return nil
		}
		return printToggled(result, toggle{changed: answer.Changed}, "Connection", args[0], "enabled")
	},
}

var connectionsDisableCmd = &cobra.Command{
	Use:     "disable <name>",
	Short:   "Disable a connection without removing it",
	Example: "  cyfr connections disable notion",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		result, err := newClient().CallTool(cmd.Context(), ops.Connections, ops.ConnectionsDisableArgs{Name: args[0]})
		if err != nil {
			return handleToolError(err)
		}
		var answer ops.ConnectionsDisableAnswer
		if !answered("connections.disable", result, &answer) {
			return nil
		}
		return printToggled(result, toggle{changed: answer.Changed}, "Connection", args[0], "disabled")
	},
}

var connectionsRefreshCmd = &cobra.Command{
	Use:   "refresh [name]",
	Short: "Re-discover the tools of connections",
	Long:  "Connect again to one or every enabled connection and re-discover its tools.",
	Example: `  cyfr connections refresh          # refresh all
  cyfr connections refresh notion   # refresh one`,
	Args: cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		// No name is the batch, sent named: the tool refreshes nothing for
		// a call that names neither one connection nor all.
		toolArgs := ops.ConnectionsRefreshArgs{All: ops.Value(true)}
		if len(args) >= 1 {
			toolArgs = ops.ConnectionsRefreshArgs{Name: ops.Value(args[0])}
		}
		result, err := newClient().CallTool(cmd.Context(), ops.Connections, toolArgs)
		if err != nil {
			return handleToolError(err)
		}
		var answer ops.ConnectionsRefreshAnswer
		if !answered("connections.refresh", result, &answer) {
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

var connectionsRemoveCmd = &cobra.Command{
	Use:     "remove <name>",
	Aliases: []string{"rm", "delete"},
	Short:   "Remove a connection",
	Long:    "Remove a connection. Its tools no longer appear in tools/list.",
	Example: "  cyfr connections remove notion",
	Args:    cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		// The ask is the catalog's, for every command alike (destroyAsk). A
		// remove names its connection by the id read for it, as a key's
		// revoke does: the one the person picked from the list, or the
		// name given read first, so a connection made since under that
		// name is left (connections.delete refuses it). What went is the
		// ask's own line with no terminal, and the owner's answer below on
		// both roads.
		names := map[string]string{}
		id, err := pickTarget(cmd.Context(), args, selector{
			Title: "Select a connection to remove",
			Empty: "No connections.",
			Usage: "Usage: cyfr connections remove <name>",
			Fetch: func(ctx context.Context) ([]prompt.Option, error) {
				return connectionIDs(ctx, newClient(), names)
			},
			Normalize: func(ctx context.Context, name string) (string, error) {
				result, err := newClient().CallTool(ctx, ops.Connections, ops.ConnectionsGetArgs{Name: name})
				if err != nil {
					return "", handleToolError(err)
				}
				var read ops.ConnectionsGetAnswer
				if err := ops.ReadAnswer(result, &read); err != nil {
					return "", unreadable("connections.get", "; nothing was changed.")
				}
				if read.Id == "" {
					return "", fmt.Errorf("the connection %s names no connection id", name)
				}
				names[read.Id] = name
				return read.Id, nil
			},
		})
		if err != nil || id == "" {
			return err
		}
		result, err := newClient().CallTool(cmd.Context(), ops.Connections, ops.ConnectionsDeleteArgs{Name: names[id], Id: ops.Value(id)})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

// connectionIDs is each listed connection as a picker offers it to be
// removed: its name and status read, its id the value picked, so the
// remove takes the row the person saw. names gains each id's name.
func connectionIDs(ctx context.Context, client *mcp.Client, names map[string]string) ([]prompt.Option, error) {
	result, err := client.CallTool(ctx, ops.Connections, ops.ConnectionsListArgs{})
	if err != nil {
		return nil, err
	}
	rows, err := connectionRows(result, "; nothing was changed.")
	if err != nil {
		return nil, err
	}
	opts := make([]prompt.Option, 0, len(rows))
	for _, row := range rows {
		if row.Name == "" || row.Id == "" {
			continue
		}
		names[row.Id] = row.Name
		opts = append(opts, prompt.Option{Label: fmt.Sprintf("%s (%s)", row.Name, row.Status), Value: row.Id})
	}
	return opts, nil
}

// pickConnection is the connection args name, or the one the person picks.
func pickConnection(ctx context.Context, args []string, verb, title string) (string, error) {
	return pickTarget(ctx, args, selector{
		Title: title,
		Empty: "No connections.",
		Usage: "Usage: cyfr connections " + verb + " <name>",
		Fetch: func(ctx context.Context) ([]prompt.Option, error) {
			return connectionOptions(ctx, newClient())
		},
	})
}

// connectionOptions are the listed connections as a picker offers them,
// each by its name with its status; a list this command line cannot read
// stops the command before it acts.
func connectionOptions(ctx context.Context, client *mcp.Client) ([]prompt.Option, error) {
	result, err := client.CallTool(ctx, ops.Connections, ops.ConnectionsListArgs{})
	if err != nil {
		return nil, err
	}
	listed, err := connectionRows(result, "; nothing was changed.")
	if err != nil {
		return nil, err
	}
	rows := make([]listedRow, 0, len(listed))
	for _, c := range listed {
		rows = append(rows, listedRow{Name: c.Name, Status: c.Status, Enabled: c.Enabled, ToolCount: c.ToolCount})
	}
	return rowOptions(rows), nil
}

// connectionRows are the rows of connections.list's answer, or the error of
// an answer this command line cannot read, tail saying what became of the
// command.
func connectionRows(result map[string]any, tail string) ([]ops.ConnectionsListAnswerConnectionsItem, error) {
	var answer ops.ConnectionsListAnswer
	if err := ops.ReadAnswer(result, &answer); err != nil {
		return nil, unreadable("connections.list", tail)
	}
	return answer.Connections, nil
}
