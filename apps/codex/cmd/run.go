// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/cyfr/codex/internal/ops"
	"io"
	"slices"
	"strings"

	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/cyfr/codex/internal/refusal"

	"github.com/spf13/cobra"
)

func init() {
	runCmd.Flags().Bool("list", false, "List running executions")
	runCmd.Flags().String("logs", "", "View execution logs")
	runCmd.Flags().String("cancel", "", "Cancel a running execution")
	runCmd.Flags().String("args", "", "The function's arguments, a JSON object by parameter name")
	runCmd.Flags().String("connection", "", "One of your vault entries, by its name, for the credentials the run uses")
	rootCmd.AddCommand(runCmd)
}

var runCmd = &cobra.Command{
	Use:     "run [reference] [function]",
	Short:   "Run one function of a reagent [interactive]",
	GroupID: "entries",
	Args:    cobra.RangeArgs(0, 2),
	Long: `Run one function of a reagent, named by the reagent's reference
(r:publisher.name[:version]) and the function's name (api#read); cyfr inspect
lists a reagent's functions with their arguments. Pass the arguments with
--args as a JSON object by parameter name; without --args the function is
called with none. Name one of your vault entries with --connection for
the run to use where it needs a credential. Use --list to see running
runs, --logs to read a run's record, and --cancel to stop one. Ctrl-C
stops waiting; the run goes on until it ends or is cancelled.

Run without arguments to pick the reagent and its function.`,
	Example: `  cyfr run r:local.http api#read --args '{"url": "https://example.com"}'
  cyfr run r:local.http:2.0.4 api#metadata --args '{"url": "https://example.com"}'
  cyfr run r:local.openai model:chat/chat@1.0.0#models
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
	// The arguments are read before anything is asked of the server,
	// whatever else the line names, so malformed ones send nothing.
	var callArgs map[string]any
	argsStr, _ := cmd.Flags().GetString("args")
	if argsStr != "" {
		var err error
		if callArgs, err = runArgs(argsStr); err != nil {
			return err
		}
	}

	client := newClient()

	if listFlag, _ := cmd.Flags().GetBool("list"); listFlag {
		result, err := client.CallTool(cmd.Context(), ops.Execution, ops.ExecutionListArgs{Status: ops.Value("running")})
		if err != nil {
			return handleToolError(err)
		}
		rows, err := runRows(result)
		if err != nil {
			return err
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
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
		// Shown as read, in either output mode, once it reads.
		var answer ops.ExecutionLogsAnswer
		if err := ops.ReadAnswer(result, &answer); err != nil {
			return unreadable("execution.logs", ".")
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
		Empty: "No reagents installed. Pull one first.",
		Usage: "Usage: cyfr run <reference>",
		Fetch: func(ctx context.Context) ([]prompt.Option, error) {
			return prompt.FetchEntries(ctx, client, "r")
		},
		// The version an omitted one means is CYFR's to choose, at a
		// terminal as in a pipe, and its answer names it.
		Normalize: func(_ context.Context, arg string) (string, error) {
			return checkedRef(arg)
		},
	})
	if err != nil {
		return err
	}

	var rest []string
	if len(args) > 1 {
		rest = args[1:]
	}
	function, err := pickTarget(cmd.Context(), rest, selector{
		Title: "Select the function to run",
		Empty: refString + " has no function a JSON call reaches.",
		Usage: "Name the function to run: cyfr run <reference> <function> --args <json> (cyfr inspect " + refString + " lists them)",
		Fetch: func(ctx context.Context) ([]prompt.Option, error) {
			return prompt.FetchFunctions(ctx, client, refString)
		},
	})
	if err != nil {
		return err
	}

	if len(rest) == 0 && argsStr == "" {
		// The function came from the picker — offer to collect its
		// arguments the same way.
		supplyArgs, err := prompt.Confirm(cmd.Context(), "Supply its arguments?")
		if err != nil {
			return fmt.Errorf("Prompt failed: %w", err)
		}
		if supplyArgs {
			typed, err := prompt.InputText(cmd.Context(), "Arguments (a JSON object)", `{"name":"value"}`)
			if err != nil {
				return fmt.Errorf("Prompt failed: %w", err)
			}
			if typed != "" {
				if callArgs, err = runArgs(typed); err != nil {
					return err
				}
			}
		}
	}

	toolArgs := ops.ExecutionRunArgs{Reference: refString, Function: function}
	if callArgs != nil {
		toolArgs.Args = ops.Value(callArgs)
	}
	// The vault entry the run's credentials come from, by its name.
	if connection, _ := cmd.Flags().GetString("connection"); connection != "" {
		toolArgs.Connection = ops.Value(connection)
	}

	// Ctrl-C from here ends the wait, not the run: a run the server
	// already started goes on there.
	reached.run = true
	result, err := client.CallTool(cmd.Context(), ops.Execution, toolArgs)
	if err != nil {
		if refused := (*refusal.Error)(nil); errors.As(err, &refused) && slices.Contains(badInputClasses, refused.Class) {
			return fmt.Errorf("%s: %w", badInput, err)
		}
		return handleToolError(err)
	}
	return renderResult(result)
}

// badInput is what a run refused for what it was given is called, as every
// other view of a run calls it (Cyfr.Bus.Execution's no-failure words), for
// the refusal classes it covers (Cyfr.Bus.Payload's bad_input);
// cross_language_drift_test.exs holds both equal to the server's. Its
// sentence then names the argument and what it must be.
const badInput = "Bad input"

var badInputClasses = []string{"invalid_argument"}

// runHeaders are the columns of `cyfr run --list`.
var runHeaders = []string{"execution_id", "reference", "status", "started_at"}

// runRows are the listed executions as table rows, or the error of an
// answer this command line cannot read.
func runRows(result map[string]any) ([]map[string]string, error) {
	var answer ops.ExecutionListAnswer
	if err := ops.ReadAnswer(result, &answer); err != nil {
		return nil, unreadable("execution.list", ".")
	}
	rows := make([]map[string]string, 0, len(answer.Executions))
	for _, run := range answer.Executions {
		rows = append(rows, map[string]string{
			"execution_id": run.ExecutionId,
			"reference":    run.Reference,
			"status":       string(run.Status),
			"started_at":   run.StartedAt,
		})
	}
	return rows, nil
}

// runArgs is a run's --args: a JSON object of the function's arguments by
// parameter name (jsonObject).
func runArgs(text string) (map[string]any, error) {
	object, err := jsonObject(text)
	if err != nil {
		return nil, fmt.Errorf("Invalid --args: %w", err)
	}
	return object, nil
}

// jsonObject reads a JSON object a person typed, strictly (strictValue): a
// member repeated in any object is refused, and every number is kept as
// written, so an integer past 2^53 reaches CYFR exactly.
func jsonObject(text string) (map[string]any, error) {
	dec := json.NewDecoder(strings.NewReader(text))
	dec.UseNumber()
	value, err := strictValue(dec, "")
	if err == nil {
		if _, end := dec.Token(); end != io.EOF {
			err = errors.New("text follows the JSON value")
		}
	}
	if err != nil {
		return nil, err
	}
	object, ok := value.(map[string]any)
	if !ok {
		return nil, errors.New("it must be a JSON object")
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
