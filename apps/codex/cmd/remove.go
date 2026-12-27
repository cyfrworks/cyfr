// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"errors"
	"fmt"
	"os"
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
		"Its files are deleted. When it is the last version of its name, its schedules, feeds,\n" +
		"webhooks and shares go with it, printed first, and so do the standing answers given for\n" +
		"it. It asks before removing; with no terminal it removes without asking. A schedule, feed\n" +
		"or webhook made since it printed stays. Under --json it prints on stderr; when it cannot\n" +
		"print what goes, nothing is removed.\n" +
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
			confirmed, err := prompt.Confirm(cmd.Context(), fmt.Sprintf("Remove '%s' and its files?", normalized))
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
		var removed ops.EntryDeleteAnswer
		if !answered("entry.delete", result, &removed) {
			return nil
		}
		if flagJSON {
			output.JSON(result)
		} else {
			fmt.Println(removedSentence(normalized, removed))
		}
		return nil
	},
}

// removalShown reads entry.removal's answer: the registrations it named,
// by id, whether the release is its name's last, whose standing answers
// are then forgotten, the digest of the shares it named, and its
// sentences, none when nothing else goes. A preview it cannot read, or one
// that names what goes and says nothing of it, stops the remove before the
// delete is sent.
func removalShown(result map[string]any) (ops.EntryDeleteArgsShown, []string, error) {
	var preview ops.EntryRemovalAnswer
	if err := ops.ReadAnswer(result, &preview); err != nil || len(preview.Related) > 0 && len(preview.Sentences) == 0 {
		return ops.EntryDeleteArgsShown{}, nil, errors.New("CYFR's answer to entry.removal is not the shape this command line reads; nothing was removed.")
	}
	shown := ops.EntryDeleteArgsShown{Registrations: make([]string, 0, len(preview.Related)), Answers: preview.Last}
	// The shares' digest binds the delete to the shares it named.
	if preview.Shares != nil {
		shown.Shares = ops.Value(*preview.Shares)
	}
	for _, row := range preview.Related {
		shown.Registrations = append(shown.Registrations, row.Id)
	}
	return shown, preview.Sentences, nil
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
func removedSentence(reference string, removed ops.EntryDeleteAnswer) string {
	went := make([]string, 0, len(removed.RemovedWith))
	for _, row := range removed.RemovedWith {
		went = append(went, string(row.Kind)+" "+row.Name)
	}
	said := fmt.Sprintf("Removed '%s'.", reference)
	if len(went) > 0 {
		said = fmt.Sprintf("Removed '%s' with its %s.", reference, strings.Join(went, ", "))
	}
	switch forgotten := int(removed.AnswersForgotten); {
	case forgotten == 1:
		said += " 1 standing answer given for it was forgotten."
	case forgotten > 1:
		said += fmt.Sprintf(" %d standing answers given for it were forgotten.", forgotten)
	}
	return said
}
