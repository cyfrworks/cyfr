// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(removeCmd)
}

var removeCmd = &cobra.Command{
	Use:     "remove [reference]",
	Short:   "Remove an entry [interactive]",
	GroupID: "entries",
	Long: "Remove a reagent or tincture installed here.\n" +
		"It first prints what goes with it, as the Compendium page says it: the schedules, feeds\n" +
		"and webhooks of its name when it is the last version, and the standing answers given for\n" +
		"it. It asks before removing; with no terminal it removes without asking. Either way it\n" +
		"takes exactly what it printed: a registration made since stays. Under --json it prints\n" +
		"that on stderr; when it cannot print it, nothing is removed.\n" +
		"Run without arguments for interactive selection.",
	Example: `  cyfr remove r:local.sentiment:1.0.0
  cyfr remove t:local.my-dashboard:0.1.0
  cyfr remove`,
	Args: cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		normalized, err := pickTarget(cmd.Context(), args, selector{
			Title: "Select an entry to remove",
			Empty: "Nothing is installed. Nothing to remove.",
			Usage: "Usage: cyfr remove <reference>",
			Fetch: func(ctx context.Context) ([]prompt.Option, error) {
				return prompt.FetchEntries(ctx, client, "")
			},
			Normalize: func(ctx context.Context, arg string) (string, error) {
				return resolveRef(ctx, client, arg)
			},
		})
		if err != nil {
			return err
		}

		// What goes with it, read and worded by the Compendium
		// (entry.removal), the sentences its page shows; the delete sends
		// back what was printed and takes only that.
		preview, err := client.CallTool(cmd.Context(), ops.Entry, ops.EntryRemovalArgs{Reference: normalized})
		if err != nil {
			return handleToolError(err, "Remove failed")
		}
		shown, sentences, err := removalShown(preview)
		if err != nil {
			return err
		}
		if err := showRemoval(sentences); err != nil {
			return err
		}

		if prompt.IsInteractive(flagNoInteractive) {
			confirmed, err := prompt.Confirm(cmd.Context(), fmt.Sprintf("Remove '%s'?", normalized))
			if err != nil {
				if prompt.IsAborted(err) {
					return prompt.ErrAborted
				}
				return fmt.Errorf("Prompt failed: %w", err)
			}
			if !confirmed {
				fmt.Println("Cancelled.")
				return nil
			}
		}

		result, err := client.CallTool(cmd.Context(), ops.Entry, ops.EntryDeleteArgs{Reference: normalized, Shown: shown})
		if err != nil {
			return handleToolError(err, "Delete failed")
		}
		if flagJSON {
			output.JSON(result)
		} else {
			fmt.Println(removedSentence(normalized, result))
		}
		return nil
	},
}

// removalShown reads entry.removal's answer: the registrations it named,
// by id, whether it said the standing answers are forgotten, the digest
// of the shares it named, and its sentences.
func removalShown(preview map[string]any) (ops.EntryDeleteArgsShown, []string, error) {
	last, ok := preview["last"].(bool)
	related, okRelated := preview["related"].([]any)
	said, okSaid := preview["sentences"].([]any)
	if !ok || !okRelated || !okSaid {
		return ops.EntryDeleteArgsShown{}, nil, fmt.Errorf("CYFR's answer to what removing it takes is unreadable")
	}
	shown := ops.EntryDeleteArgsShown{Registrations: make([]string, 0, len(related)), Answers: last}
	// The shares' digest binds the delete to the shares it named.
	if digest, ok := preview["shares"].(string); ok {
		shown.Shares = ops.Value(digest)
	}
	for _, item := range related {
		row, _ := item.(map[string]any)
		id, ok := row["id"].(string)
		if !ok {
			return ops.EntryDeleteArgsShown{}, nil, fmt.Errorf("CYFR's answer to what removing it takes is unreadable")
		}
		shown.Registrations = append(shown.Registrations, id)
	}
	sentences := make([]string, 0, len(said))
	for _, item := range said {
		sentence, ok := item.(string)
		if !ok {
			return ops.EntryDeleteArgsShown{}, nil, fmt.Errorf("CYFR's answer to what removing it takes is unreadable")
		}
		sentences = append(sentences, sentence)
	}
	return shown, sentences, nil
}

// showRemoval prints what goes, one sentence a line: on stdout, or on
// stderr under --json so stdout stays the result's JSON. The delete names
// what the person was shown, so a preview that could not be written
// refuses it: nothing is sent.
func showRemoval(sentences []string) error {
	w := os.Stdout
	if flagJSON {
		w = os.Stderr
	}
	for _, sentence := range sentences {
		if _, err := fmt.Fprintln(w, sentence); err != nil {
			return fmt.Errorf("What goes with it could not be shown, so nothing was removed: %w", err)
		}
	}
	return nil
}

// removedSentence says what the delete took, as its answer names it: the
// registrations it took with the entry and how many standing answers it
// forgot.
func removedSentence(reference string, result map[string]any) string {
	went := []string{}
	if rows, ok := result["removed_with"].([]any); ok {
		for _, item := range rows {
			row, _ := item.(map[string]any)
			kind, _ := row["kind"].(string)
			name, _ := row["name"].(string)
			went = append(went, kind+" "+name)
		}
	}
	said := fmt.Sprintf("Removed '%s'.", reference)
	if len(went) > 0 {
		said = fmt.Sprintf("Removed '%s' with its %s.", reference, strings.Join(went, ", "))
	}
	forgotten, _ := strconv.Atoi(fmt.Sprint(result["answers_forgotten"]))
	switch {
	case forgotten == 1:
		said += " 1 standing answer given for it was forgotten."
	case forgotten > 1:
		said += fmt.Sprintf(" %d standing answers given for it were forgotten.", forgotten)
	}
	return said
}
