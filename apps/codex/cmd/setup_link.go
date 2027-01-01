// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/spf13/cobra"
)

func init() {
	setupLinkCmd.Flags().Bool("yes", false, "Stop and start a running CYFR without asking")
	rootCmd.AddCommand(setupLinkCmd)
}

var setupLinkCmd = &cobra.Command{
	Use:         "setup-link",
	Annotations: map[string]string{dockerAnnotation: "yes", startsAnnotation: "yes", folderAnnotation: folderNeeded},
	Short:       "Make a new setup link, which makes whoever opens it an administrator",
	GroupID:     "server",
	Long:        setupLinkLong,
	Example:     "  cyfr setup-link",
	Args:        cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		yes, _ := cmd.Flags().GetBool("yes")
		return runSetupLink(ctx, yes, cmd.OutOrStdout())
	},
}

// runSetupLink is `cyfr setup-link` in the working directory: under the
// stack's lock and after recovery, CYFR stopped where it runs, the link made
// (mintSetupToken), CYFR started again, whatever became of the link, and the
// link printed last, for the CYFR app too where the private link is on
// (setupInApp). Where that is on, what it goes through is said of a stopped CYFR
// too (relaySaid). A CYFR that runs is stopped only once a person said yes.
// One that started again on this machine alone has its link at the address it
// has here, and that start's sentence and exit status are the command's.
func runSetupLink(ctx context.Context, yes bool, out io.Writer) error {
	if err := refuseUndeclaredRestore(); err != nil {
		return err
	}
	if neverBooted() {
		return errors.New("CYFR has never started here, so nothing was done. Run `cyfr up`, which prints its setup link")
	}
	e, unlock, receipts, err := openLocked(ctx, "setup-link", out)
	if err != nil {
		return err
	}
	defer unlock()
	if err := refuseUnfinished(receipts); err != nil {
		return err
	}
	head, err := e.Head()
	if err != nil {
		return engineFailure(err)
	}
	words, err := e.Words()
	if err != nil {
		return engineFailure(err)
	}
	running, err := stackRuns(ctx, e, access.CyfrService)
	if err != nil {
		return fmt.Errorf("%w, so nothing was done. Once `docker ps` answers, run `cyfr setup-link` again", err)
	}
	if running && !yes {
		if !askTerminal() {
			return errors.New("To make the link, CYFR is stopped for a few seconds, and there is no terminal to ask at. Nothing was done. Run it again at a terminal, or with --yes")
		}
		fmt.Fprintln(out, "This stops CYFR for a few seconds. Whoever opens the new link becomes an administrator, and the old link stops working.")
		if err := askConfirmed(ctx, bufio.NewReader(askInput), out); err != nil {
			if errors.Is(err, errDeclined) {
				return nil
			}
			return err
		}
	}
	if err := e.Take(ctx); err != nil {
		return engineFailure(err)
	}
	if running {
		// Recorded first, so a command killed from here on leaves the next
		// one the start it owes.
		if err := e.Hold("setup-link"); err != nil {
			return fmt.Errorf("cyfr setup-link could not note that it stops CYFR (%v). Nothing was done", engineFailure(err))
		}
		fmt.Fprintln(out, "Stopping CYFR...")
		if err := stopCyfrd(ctx, e, head); err != nil {
			return errors.Join(err, answerFailure(e.Start(context.WithoutCancel(ctx), "setup-link")))
		}
	}
	token, minted := mintSetupToken(ctx, e)
	// The address the link opens at: the one CYFR gives out, or the one it has
	// on this computer where it started on this computer alone.
	address, where := words.Shared(), ""
	var started error
	if running {
		fmt.Fprintln(out, "Starting CYFR...")
		started = answerFailure(e.Start(context.WithoutCancel(ctx), "setup-link"))
		if local := (startedLocally{}); errors.As(started, &local) {
			address, where = words.Private, " on this computer"
		} else if started != nil {
			started = withBootFatal(ctx, e, head, started)
			if minted == nil {
				fmt.Fprintf(out, "The link is made, and it opens once CYFR runs: %s\n", words.Shared()+"/setup#"+token)
			}
			return started
		}
	}
	if minted != nil {
		if strings.Contains(minted.Error(), restoreAwaited) {
			minted = errors.New("CYFR was restored and has not started since. Its first start ends every setup link made before. Run `cyfr up`, then `cyfr setup-link` again")
		}
		return errors.Join(fmt.Errorf("No link was made: %w", minted), started)
	}
	setupMinted = token
	if running && head.Link() {
		l, err := readyLink(ctx, e, head, linkWait, out)
		fmt.Fprint(out, beforeBrowser(setupInApp(l, err, "become an administrator of this CYFR")))
	}
	link, _ := setupLink(address)
	if address == words.Private && machine.remote() {
		fmt.Fprintln(out, tunnelled(address))
		where = " in a browser there"
		if running {
			fmt.Fprint(out, "Then open ")
		} else {
			fmt.Fprint(out, "Open ")
		}
	} else {
		fmt.Fprint(out, "Open ")
	}
	fmt.Fprintln(out, hyperlink(out, link)+where+" to become an administrator of this CYFR.")
	if !running {
		fmt.Fprintln(out, "It opens once CYFR runs. Start it with cyfr up.")
		if head.Link() {
			fmt.Fprintln(out, "For a link for the CYFR app, on any computer, run `cyfr setup-link` again once CYFR runs. This one then stops working.")
			fmt.Fprintln(out, relaySaid())
		}
	}
	return started
}

// restoreAwaited is how cyfrd's refusal of a setup link begins between a
// declared restore and the next start, which takes the restore in.
const restoreAwaited = "a restore of this home is declared"

// stopCyfrd stops CYFR's own container, and leaves the rest of the stack as
// it runs.
func stopCyfrd(ctx context.Context, e stackEngine, head access.Head) error {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), stopTimeout)
	defer cancel()
	args, err := e.ComposeArgs(ctx, head, "stop", access.CyfrService)
	if err != nil {
		return engineFailure(err)
	}
	res, err := e.Docker().Run(ctx, access.Call{Args: args, Deadline: stopTimeout})
	if failed := callFailure(e.Redactor(), res, err); failed != nil {
		return fmt.Errorf("CYFR could not be stopped (%w)", failed)
	}
	return nil
}
