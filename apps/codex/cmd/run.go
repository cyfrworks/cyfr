// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/ops"
	"io"
	"strings"

	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"

	"github.com/spf13/cobra"
)

func init() {
	runCmd.Flags().Bool("list", false, "List running executions")
	runCmd.Flags().String("logs", "", "View execution logs")
	runCmd.Flags().String("cancel", "", "Cancel a running execution")
	runCmd.Flags().String("input", "", "JSON input for execution")
	runCmd.Flags().String("profile", "", "Profile (id or label) whose consent this runs under")
	rootCmd.AddCommand(runCmd)
}

var runCmd = &cobra.Command{
	Use:     "run [reference]",
	Short:   "Run a reagent [interactive]",
	GroupID: "entries",
	Args:    cobra.RangeArgs(0, 1),
	Long: `Run a reagent by its reference, r:publisher.name[:version].

Pass --input to supply a JSON object as execution input. Use --list to see
running executions, --logs to read a run's record, and --cancel to abort.
Ctrl-C stops waiting; the run goes on until it ends or is cancelled.

Run without arguments for interactive selection.`,
	Example: `  cyfr run r:local.http
  cyfr run r:local.http:2.0.0 --input '{"url":"https://example.com"}'
  cyfr run --list
  cyfr run --logs exec_abc123
  cyfr run --cancel exec_abc123`,
	RunE: func(cmd *cobra.Command, args []string) error {
		reached := nothingSent
		err := runWork(cmd, args, &reached)
		// One rule for the whole command: Ctrl-C (or the terminal closing)
		// wherever it arrives, at a request or at a question, is the
		// person's interruption, said as it stands where it arrived.
		if err != nil && (cmd.Context().Err() != nil || prompt.IsAborted(err)) {
			return interruption{reached.interrupted()}
		}
		return err
	},
}

// How far cyfr run got: what an interruption there leaves.
type runReached struct {
	run    bool
	cancel string
}

var nothingSent = runReached{}

func (r runReached) interrupted() error {
	switch {
	case r.cancel != "":
		return fmt.Errorf("Interrupted; whether run %s was stopped is not known: cyfr run --logs %s shows it.", r.cancel, r.cancel)
	case r.run:
		return errRunGoesOn
	default:
		return errNothingStarted
	}
}

var errRunGoesOn = errors.New("Stopped waiting. A run CYFR already started goes on: cyfr run --list shows it, and cyfr run --cancel <id> stops it.")

var errNothingStarted = errors.New("Interrupted; nothing was started.")

// runWork is cyfr run's work, noting in reached what it has asked for
// that an interruption leaves standing.
func runWork(cmd *cobra.Command, args []string, reached *runReached) error {
	// The input is read before anything is asked of the server, whatever
	// else the line names, so a malformed one sends nothing.
	var execInput map[string]any
	inputStr, _ := cmd.Flags().GetString("input")
	if inputStr != "" {
		var err error
		if execInput, err = runInput(inputStr); err != nil {
			return err
		}
	}

	client := newClient()

	if listFlag, _ := cmd.Flags().GetBool("list"); listFlag {
		result, err := client.CallTool(cmd.Context(), ops.Execution, ops.ExecutionListArgs{Status: ops.Value("running")})
		if err != nil {
			return handleToolError(err)
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		rows := runRows(result)
		if len(rows) == 0 {
			fmt.Println("Nothing is running.")
			return nil
		}
		output.Table(runHeaders, rows)
		return nil
	}

	if logsID, _ := cmd.Flags().GetString("logs"); logsID != "" {
		result, err := client.CallTool(cmd.Context(), ops.Execution, ops.ExecutionLogsArgs{ExecutionId: logsID})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	}

	if cancelID, _ := cmd.Flags().GetString("cancel"); cancelID != "" {
		reached.cancel = cancelID
		result, err := client.CallTool(cmd.Context(), ops.Execution, ops.ExecutionCancelArgs{ExecutionId: cancelID})
		if err != nil {
			return handleToolError(err)
		}
		if flagJSON {
			output.JSON(result)
		} else {
			fmt.Println("Execution cancelled.")
		}
		return nil
	}

	refString, err := pickTarget(cmd.Context(), args, selector{
		Title: "Select a reagent to run",
		Empty: "No reagents installed. Register or pull one first.",
		Usage: "Usage: cyfr run <reference>",
		Fetch: func(ctx context.Context) ([]prompt.Option, error) {
			return prompt.FetchEntries(ctx, client, "r")
		},
		Normalize: func(ctx context.Context, arg string) (string, error) {
			return resolveRef(ctx, client, arg)
		},
	})
	if err != nil {
		return err
	}

	if len(args) == 0 && inputStr == "" {
		// The ref came from the picker — offer to collect input the
		// same way.
		supplyInput, err := prompt.Confirm(cmd.Context(), "Supply JSON input?")
		if err != nil {
			return fmt.Errorf("Prompt failed: %w", err)
		}
		if supplyInput {
			typed, err := prompt.InputText(cmd.Context(), "JSON input", `{"key":"value"}`)
			if err != nil {
				return fmt.Errorf("Prompt failed: %w", err)
			}
			if typed != "" {
				if execInput, err = runInput(typed); err != nil {
					return err
				}
			}
		}
	}

	toolArgs := ops.ExecutionRunArgs{Reference: refString}
	if execInput != nil {
		toolArgs.Input = ops.Value(execInput)
	}
	// Which profile's consent this runs under. With several profiles
	// and no selector the server refuses rather than guessing.
	if profile, _ := cmd.Flags().GetString("profile"); profile != "" {
		toolArgs.Profile = ops.Value(profile)
	}

	// Ctrl-C from here ends the wait, not the run: a run the server
	// already started goes on there.
	reached.run = true
	result, err := client.CallTool(cmd.Context(), ops.Execution, toolArgs)
	if err != nil {
		// A refused grant's next step differs under a named profile.
		if ce := (*mcp.ConsentError)(nil); errors.As(err, &ce) {
			ce.Profile, _ = cmd.Flags().GetString("profile")
		}
		return handleToolError(err)
	}
	return renderResult(result)
}

// runHeaders are the columns of `cyfr run --list`.
var runHeaders = []string{"execution_id", "reference", "status", "started_at"}

// runRows are the listed executions as table rows.
func runRows(result map[string]any) []map[string]string {
	listed, _ := result["executions"].([]any)
	rows := make([]map[string]string, 0, len(listed))
	for _, item := range listed {
		run, _ := item.(map[string]any)
		row := map[string]string{}
		for _, h := range runHeaders {
			if v, ok := run[h].(string); ok {
				row[h] = v
			}
		}
		rows = append(rows, row)
	}
	return rows
}

// runInput is a run's --input: a JSON object, the one shape a run's input
// takes. It is read strictly (strictValue): a member repeated in any object
// is refused, and every number is kept as written, so an integer past 2^53
// reaches CYFR exactly.
func runInput(text string) (map[string]any, error) {
	dec := json.NewDecoder(strings.NewReader(text))
	dec.UseNumber()
	value, err := strictValue(dec, "")
	if err == nil {
		if _, end := dec.Token(); end != io.EOF {
			err = errors.New("text follows the JSON value")
		}
	}
	if err != nil {
		return nil, fmt.Errorf("Invalid JSON input: %w", err)
	}
	object, ok := value.(map[string]any)
	if !ok {
		return nil, errors.New(`The input must be a JSON object, such as '{"text":"hello"}'.`)
	}
	return object, nil
}

// strictValue reads the next JSON value from dec token by token, so a
// repeated member is seen rather than resolved to its last value, and
// names it by its JSON Pointer (pointer is the value's own).
func strictValue(dec *json.Decoder, pointer string) (any, error) {
	token, err := dec.Token()
	if err != nil {
		return nil, err
	}
	switch token {
	case json.Delim('{'):
		object := map[string]any{}
		for dec.More() {
			token, err := dec.Token()
			if err != nil {
				return nil, err
			}
			key, _ := token.(string)
			at := pointer + "/" + strings.NewReplacer("~", "~0", "/", "~1").Replace(key)
			if _, seen := object[key]; seen {
				return nil, fmt.Errorf("repeated member at %s", at)
			}
			if object[key], err = strictValue(dec, at); err != nil {
				return nil, err
			}
		}
		_, err = dec.Token()
		return object, err
	case json.Delim('['):
		list := []any{}
		for index := 0; dec.More(); index++ {
			value, err := strictValue(dec, fmt.Sprintf("%s/%d", pointer, index))
			if err != nil {
				return nil, err
			}
			list = append(list, value)
		}
		_, err = dec.Token()
		return list, err
	}
	return token, nil
}
