// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"errors"
	"fmt"

	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"

	"github.com/spf13/cobra"
)

func init() {
	scheduleUpdateCmd.Flags().String("name", "", "New schedule name")
	scheduleUpdateCmd.Flags().String("cron", "", "New cron expression")
	scheduleUpdateCmd.Flags().String("input", "", "The call each fire runs: {\"function\": name, \"args\": {…}}")
	addMissedRunsFlags(scheduleUpdateCmd)
	scheduleListCmd.Flags().Int("offset", 0, "How many of the newest schedules to pass over first")

	scheduleCmd.AddCommand(scheduleListCmd)
	scheduleCmd.AddCommand(scheduleGetCmd)
	scheduleCmd.AddCommand(scheduleUpdateCmd)
	scheduleCmd.AddCommand(schedulePauseCmd)
	scheduleCmd.AddCommand(scheduleResumeCmd)
	scheduleCmd.AddCommand(scheduleDeleteCmd)

	rootCmd.AddCommand(scheduleCmd)
}

var scheduleCmd = &cobra.Command{
	Use:     "schedule",
	Short:   "Manage recurring reagent runs",
	GroupID: "entries",
	Long:    `List, update, pause, resume and delete recurring cron schedules that run a reagent's function. Make one on CYFR's Schedules page.`,
}

var scheduleListCmd = &cobra.Command{
	Use:   "list",
	Short: "List cron schedules, newest first, a page at a time",
	Example: `  cyfr schedule list
  cyfr schedule list --offset 25`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()

		toolArgs := ops.ScheduleListArgs{}
		if cmd.Flags().Changed("offset") {
			v, _ := cmd.Flags().GetInt("offset")
			toolArgs.Offset = ops.Value(v)
		}
		result, err := client.CallTool(cmd.Context(), ops.Schedule, toolArgs)
		if err != nil {
			return handleToolError(err)
		}
		// The page is not the whole: the owner says when more remain, and
		// where the next page starts.
		var page ops.ScheduleListAnswer
		unread := ops.ReadAnswer(result, &page)
		if unread == nil && len(page.Schedules) == 0 && !page.More && !flagJSON {
			if offset, _ := cmd.Flags().GetInt("offset"); offset > 0 {
				fmt.Println("No more schedules.")
			} else {
				fmt.Println("No schedules. Make one on CYFR's Schedules page.")
			}
			return nil
		}
		if err := renderResult(result); err != nil {
			return err
		}
		if unread != nil {
			return errors.New("CYFR's answer to schedule.list is not the shape this command line reads; it is shown above as given.")
		}
		if page.More && page.NextOffset != nil && !flagJSON {
			fmt.Printf("More schedules remain: cyfr schedule list --offset %d\n", *page.NextOffset)
		}
		return nil
	},
}

var scheduleGetCmd = &cobra.Command{
	Use:   "get <id|name>",
	Short: "Show schedule details",
	Example: `  cyfr schedule get my-schedule
  cyfr schedule get 550e8400-e29b-41d4-a716-446655440000`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()

		result, err := client.CallTool(cmd.Context(), ops.Schedule, ops.ScheduleGetArgs{ScheduleId: args[0]})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

var scheduleUpdateCmd = &cobra.Command{
	Use:   "update <id|name>",
	Short: "Update a cron schedule",
	Long: "Update one or more fields of an existing schedule: its name, time, the call each fire runs and missed-run policy. Only explicitly set flags are sent. " +
		"The schedule is read first and the update carries the definition read, so a change made by anyone since is refused, never overwritten. " +
		"What a schedule runs changes on CYFR's Schedules page, or with the schedule tool's update and its reference.",
	Example: `  cyfr schedule update my-schedule --cron "0 */2 * * *"
  cyfr schedule update my-schedule --name new-name
  cyfr schedule update my-schedule --input '{"function":"api#fetch","args":{"url":"https://example.com"}}'
  cyfr schedule update my-schedule --missed-runs catch_up --catch-up-limit 3
  cyfr schedule update my-schedule --missed-runs skip`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()

		read, err := readSchedule(cmd.Context(), client, args[0])
		if err != nil {
			return err
		}

		// The schedule read, by its id: never the name again, which a
		// schedule made since under it would answer to.
		toolArgs := ops.ScheduleUpdateArgs{ScheduleId: read.ScheduleId, Definition: ops.Value(read.Definition)}
		if cmd.Flags().Changed("name") {
			v, _ := cmd.Flags().GetString("name")
			toolArgs.Name = ops.Value(v)
		}
		if cmd.Flags().Changed("cron") {
			v, _ := cmd.Flags().GetString("cron")
			toolArgs.CronExpression = ops.Value(v)
		}
		if cmd.Flags().Changed("input") {
			inputStr, _ := cmd.Flags().GetString("input")
			inputMap, err := jsonObject(inputStr)
			if err != nil {
				return fmt.Errorf("Invalid --input: %w", err)
			}
			toolArgs.Input = ops.Value(inputMap)
		}
		toolArgs.MissedRuns, toolArgs.CatchUpLimit = missedRunsFlags(cmd)

		result, err := client.CallTool(cmd.Context(), ops.Schedule, toolArgs)
		if err != nil {
			return handleToolError(err)
		}

		if flagJSON {
			output.JSON(result)
		} else {
			fmt.Println("Schedule updated.")
			output.KeyValue(result)
		}
		return nil
	},
}

var schedulePauseCmd = &cobra.Command{
	Use:   "pause <id|name>",
	Short: "Pause a cron schedule",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()

		result, err := client.CallTool(cmd.Context(), ops.Schedule, ops.SchedulePauseArgs{ScheduleId: args[0]})
		if err != nil {
			return handleToolError(err)
		}

		if flagJSON {
			output.JSON(result)
		} else {
			fmt.Println("Schedule paused.")
			output.KeyValue(result)
		}
		return nil
	},
}

var scheduleResumeCmd = &cobra.Command{
	Use:   "resume <id|name>",
	Short: "Resume a paused cron schedule",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()

		result, err := client.CallTool(cmd.Context(), ops.Schedule, ops.ScheduleResumeArgs{ScheduleId: args[0]})
		if err != nil {
			return handleToolError(err)
		}

		if flagJSON {
			output.JSON(result)
		} else {
			fmt.Println("Schedule resumed.")
			output.KeyValue(result)
		}
		return nil
	},
}

var scheduleDeleteCmd = &cobra.Command{
	Use:   "delete <id|name>",
	Short: "Delete a cron schedule",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		// The ask is the catalog's, for every command alike (destroyAsk). A
		// delete names its schedule: it is read first, as an update reads
		// it, and the delete carries the id read, so a schedule made since
		// under that name is left. The person is asked for what they gave;
		// the call sends the id. What went is the ask's own line with no
		// terminal, and the owner's answer below on both roads.
		client := newClient()
		read, err := readSchedule(cmd.Context(), client, args[0])
		if err != nil {
			return err
		}

		result, err := client.CallToolShowing(cmd.Context(), ops.Schedule, ops.ScheduleDeleteArgs{ScheduleId: read.ScheduleId}, args[0])
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

// readSchedule reads the schedule an update or a delete acts on, by the id or
// name given. A read the command line cannot read as schedule.get's answer,
// or one whose id or definition is empty, stops the command before any write.
func readSchedule(ctx context.Context, client *mcp.Client, schedule string) (ops.ScheduleGetAnswer, error) {
	var read ops.ScheduleGetAnswer
	result, err := client.CallTool(ctx, ops.Schedule, ops.ScheduleGetArgs{ScheduleId: schedule})
	if err != nil {
		return read, handleToolError(err)
	}
	if err := ops.ReadAnswer(result, &read); err != nil || read.ScheduleId == "" || read.Definition == "" {
		return read, errors.New("CYFR's answer to schedule.get is not the shape this command line reads; nothing was changed.")
	}
	return read, nil
}

// addMissedRunsFlags declares a schedule's missed-run policy on create and
// update: what becomes of due times the server missed.
func addMissedRunsFlags(cmd *cobra.Command) {
	cmd.Flags().String("missed-runs", "", "Missed due times: skip (default) or catch_up")
	cmd.Flags().Int("catch-up-limit", 0, "How many missed times one catch-up fires (with --missed-runs catch_up)")
}

// missedRunsFlags reads the two flags as set: one not given is not sent, so
// an update keeps what the schedule holds. The tool decides what a policy
// and a limit may be, and refuses a catch_up without one.
func missedRunsFlags(cmd *cobra.Command) (ops.Field[string], ops.Field[*int]) {
	var policy ops.Field[string]
	var limit ops.Field[*int]
	if cmd.Flags().Changed("missed-runs") {
		v, _ := cmd.Flags().GetString("missed-runs")
		policy = ops.Value(v)
	}
	if cmd.Flags().Changed("catch-up-limit") {
		v, _ := cmd.Flags().GetInt("catch-up-limit")
		limit = ops.Value(&v)
	}
	return policy, limit
}
