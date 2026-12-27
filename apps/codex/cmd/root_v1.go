// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/cyfr/codex/internal/config"
	"github.com/cyfr/codex/internal/confirmation"
	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/cyfr/codex/internal/refusal"
	"github.com/spf13/cobra"
)

var (
	flagJSON     bool
	flagURL      string
	flagContext  string
	flagToken    string
	flagVersions bool
)

// What cyfr says of itself.
const (
	rootShort = "CYFR CLI — sandboxed reagents and tinctures for AI agents"
	rootLong  = `cyfr is the command-line interface for CYFR — a sandboxed runtime
where AI agents run reagents and open tinctures via MCP. Use cyfr to manage
entries and runs from the terminal or scripts, and cyfr call to invoke a
registered MCP tool by name with a JSON object of arguments, the vault among
them.

Exit status: 0 on success; 1 on a failure; 3 when cyfr up, update,
restore or access started CYFR on this machine only, because
the tailnet machine is not ready to serve it (not the one .env names, not
joined, or HTTPS off; the message says what to do);
130 when interrupted at a prompt.`
)

func init() {
	rootCmd.PersistentFlags().BoolVar(&flagJSON, "json", false, "Output as JSON")
	rootCmd.PersistentFlags().StringVar(&flagURL, "url", "", "Override server URL")
	rootCmd.PersistentFlags().StringVar(&flagContext, "context", "", "Use specific context")
	rootCmd.PersistentFlags().StringVar(&flagToken, "token", "",
		"The API key this invocation uses (cyfr_sk_…), made on CYFR's API Keys page; CYFR_TOKEN works too.")
	// Its value is never said back to a person (continued).
	_ = rootCmd.PersistentFlags().SetAnnotation("token", credentialFlag, []string{"true"})

	rootCmd.AddGroup(
		&cobra.Group{ID: "server", Title: "Server:"},
		&cobra.Group{ID: "identity", Title: "Identity:"},
		&cobra.Group{ID: "entries", Title: "Entries:"},
		&cobra.Group{ID: "security", Title: "Security:"},
		&cobra.Group{ID: "admin", Title: "Administration:"},
	)
}

// sayFailure prints a command's failure and answers it as it was said.
func sayFailure(err error) error {
	refused := (*refusal.Error)(nil)
	if errors.As(err, &refused) && flagJSON {
		// A script reads a refusal's class beside its sentence, the
		// refusal's own and never the words wrapped around it.
		encoded, _ := json.Marshal(refused)
		fmt.Fprintln(os.Stderr, string(encoded))
		return err
	}
	err = forAPerson(err)
	sayError(err)
	if refused != nil && refused.ExecutionID != "" {
		fmt.Fprintf(os.Stderr, "Its record: %s\n", commandSaid([]string{"run", "--logs", refused.ExecutionID}))
	}
	return err
}

// newClient creates an MCP client for the selected context, with the
// invocation's credential (clientAt).
func newClient() *mcp.Client {
	cfg, err := config.Load()
	if err != nil {
		cfg = &config.Config{
			CurrentContext: "local",
			Contexts: map[string]*config.Context{
				"local": {URL: "http://127.0.0.1:4000"},
			},
		}
	}

	// Override context if flag is set
	if flagContext != "" {
		cfg.CurrentContext = flagContext
	}

	return clientAt(serverURL(cfg))
}

func clientAt(address string) *mcp.Client {
	client := mcp.NewClient(address)
	client.Refused = noCYFRHere(address)
	// A change answered confirmation_required waits here and repeats, for
	// every command alike.
	client.Confirm = (&confirmationWait{
		out:         os.Stderr,
		interactive: confirmationTerminal,
		lines:       confirmationInput,
		now:         time.Now,
		interrupts:  nextInterrupt,
		bound:       withdrawalBound,
	}).wait
	// A call of an operation that declares what it destroys is asked about
	// here, for every command alike.
	client.Destroy = (&destroyAsk{
		out:         os.Stderr,
		interactive: personAtTerminal,
		lines:       confirmationInput,
	}).around

	if flagToken != "" {
		client.APIKey = flagToken
	} else {
		client.APIKey = os.Getenv("CYFR_TOKEN")
	}

	return client
}

// contextName is the stored context a command uses: --context, or the
// current one.
func contextName(cfg *config.Config) string {
	if flagContext != "" {
		return flagContext
	}
	return cfg.CurrentContext
}

// serverURL is the home's address a command talks to: --url, else the
// --context's address, else the current context's.
func serverURL(cfg *config.Config) string {
	if flagURL != "" {
		return flagURL
	}
	if stored := cfg.Contexts[contextName(cfg)]; stored != nil {
		return stored.URL
	}
	return cfg.CurrentURL()
}

// handleToolError maps a change waiting on a fresh confirmation to the
// refusal it is, in its sentence, otherwise falls back to a contextual or generic error that
// keeps the chain, so Execute still words an unreachable CYFR or a missing
// key (forAPerson). Commands return the result so Execute prints it and
// main exits non-zero. Pass an optional prefix string (e.g. "Compile
// failed") for the fallback.
func handleToolError(err error, prefix ...string) error {
	// Leaving a wait for a fresh confirmation is the person's own Ctrl-C:
	// Execute prints the line it left (an interruption) and nothing else,
	// and main exits 130.
	if errors.Is(err, prompt.ErrAborted) {
		if i := (interruption{}); errors.As(err, &i) {
			return i
		}
		return prompt.ErrAborted
	}
	if pending := (*mcp.ConfirmationError)(nil); errors.As(err, &pending) && pending.Tag == "confirmation_required" {
		return &refusal.Error{Class: pending.Tag, Message: confirmationSentence(pending)}
	}
	if len(prefix) > 0 && prefix[0] != "" {
		return fmt.Errorf("%s: %w", prefix[0], err)
	}
	return fmt.Errorf("Failed: %w", err)
}

// forAPerson words the problems every command meets alike, whatever
// wrapped them on the way out: no CYFR answered at the address, a hosting
// machine has none of its own there, and CYFR asked for a credential the
// call did not carry. It is the one place
// those sentences are chosen, so a command, a version lookup and whoami
// say the same thing. Every other error is returned as it is.
//
// Capitalized, punctuated messages are deliberate here (staticcheck
// ST1005 would object): these errors ARE the CLI's user-facing output —
// Execute prints them verbatim as the command's final line.
func forAPerson(err error) error {
	if unreachable := (*mcp.UnreachableError)(nil); errors.As(err, &unreachable) {
		return fmt.Errorf("CYFR could not be reached at %s (%s). Check that it is running there, or name the CYFR this command line uses: cyfr context add <name> <address>, then cyfr context set <name> (or --url for one command).", unreachable.Address, unreachable.Cause())
	}
	if errors.Is(err, errNoCYFRHere) {
		return errNoCYFRHere
	}
	if errors.Is(err, mcp.ErrAuthRequired) {
		return errors.New("This command needs an API key: make one on CYFR's API Keys page and pass it with --token or CYFR_TOKEN.")
	}
	return err
}

// renderResult prints a tool result in the format the invocation selected:
// JSON under --json, the key/value layout otherwise. It returns nil so a
// command's final render can be its return statement.
func renderResult(result map[string]any) error {
	if flagJSON {
		output.JSON(result)
	} else {
		output.KeyValue(result)
	}
	return nil
}

// confirmationSentence is a change answered confirmation_required as a
// person reads it. Never a success: nothing was changed. The payload's id
// is this request's secret: the CLI repeats the change under it and never
// shows it. The person confirms the record on a device of theirs, which
// names it by its ref and names this key or client as the one asking.
func confirmationSentence(pending *mcp.ConfirmationError) string {
	payload := pending.Payload
	operation, _ := payload["operation"].(string)
	if operation == "" {
		operation = "this change"
	}
	record := "it"
	if id, _ := payload["id"].(string); id != "" {
		record = confirmation.Ref(id)
	}
	expiry := ""
	if expiresAt, ok := confirmationExpiry(payload); ok {
		expiry = " before " + localTime(expiresAt)
	}
	return fmt.Sprintf("Confirmation required: %s needs a fresh confirmation; nothing was changed.\n  Confirm %s in Prism or on the box%s, where this key or client is named as the one asking.", operation, record, expiry)
}

// confirmationWait is how a command meets a change answered
// confirmation_required (mcp.Client.Confirm). On a terminal it prints the
// sentence, which names the record by its ref, and waits for it to be
// confirmed in Prism or on the box: each Enter repeats the call once, a
// repeat answered with the same id waits again, and the wait ends at the
// record's expiry. Off a terminal, or
// past the expiry, it ends at once with the signal itself, which the
// command prints before exiting 1: nothing was changed, and the id is
// dropped with the process. Ctrl-C cancels the request (leave) and exits
// 130.
type confirmationWait struct {
	out         io.Writer
	interactive func() bool
	lines       func() <-chan []byte
	now         func() time.Time
	// interrupts is the person's next Ctrl-C (or the terminal closing)
	// while the wait leaves, and its release.
	interrupts func() (<-chan os.Signal, func())
	// bound is how long leaving waits for the withdrawal's answer.
	bound time.Duration
}

// withdrawalBound is how long a wait the person left gives its request's
// withdrawal before it leaves without an answer.
const withdrawalBound = 5 * time.Second

// nextInterrupt is the process's next Ctrl-C, SIGTERM or SIGHUP: Main's
// context is already cancelled by the first, so a second reaches only
// this.
func nextInterrupt() (<-chan os.Signal, func()) {
	next := make(chan os.Signal, 1)
	signal.Notify(next, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	return next, func() { signal.Stop(next) }
}

func (w *confirmationWait) wait(ctx context.Context, pending *mcp.ConfirmationError, again bool) error {
	expiresAt, expires := confirmationExpiry(pending.Payload)
	if !w.interactive() || (expires && !w.now().Before(expiresAt)) {
		return pending
	}

	id, _ := pending.Payload["id"].(string)
	if again {
		fmt.Fprintf(w.out, "Not confirmed yet: %s is still waiting.\n", confirmation.Ref(id))
	} else {
		fmt.Fprintln(w.out, confirmationSentence(pending))
	}
	var expired <-chan time.Time
	if expires {
		timer := time.NewTimer(expiresAt.Sub(w.now()))
		defer timer.Stop()
		expired = timer.C
	}

	fmt.Fprintln(w.out, "  Press Enter once confirmed, Ctrl-C to cancel it.")

	select {
	case <-ctx.Done():
		return w.leave(pending, expiresAt, expires)
	case <-expired:
		return pending
	case line, open := <-w.lines():
		if !open {
			return pending
		}
		clear(line)
		return nil
	}
}

// leave is the person's Ctrl-C at the wait: the request is withdrawn
// (mcp.ConfirmationError.Withdraw), within w.bound and until a second Ctrl-C,
// and one line says what became of it. Every way out exits 130, and none
// claims a cancel the CYFR did not report.
func (w *confirmationWait) leave(pending *mcp.ConfirmationError, expiresAt time.Time, expires bool) error {
	id, _ := pending.Payload["id"].(string)
	ref := confirmation.Ref(id)
	until := ""
	if expires {
		until = " until " + localTime(expiresAt)
	}

	withdrawn := make(chan error, 1)
	var found mcp.Withdrawal
	ctx, cancel := context.WithTimeout(context.Background(), w.bound)
	defer cancel()
	next, release := w.interrupts()
	defer release()
	go func() {
		var err error
		found, err = pending.Withdraw(ctx)
		withdrawn <- err
	}()

	var line string
	select {
	case err := <-withdrawn:
		switch {
		case err == nil && found == mcp.Withdrawn:
			line = fmt.Sprintf("Cancelled %s; nothing was changed.", ref)
		case err == nil:
			line = fmt.Sprintf("%s was no longer waiting; nothing was changed.", ref)
		case errors.Is(err, context.DeadlineExceeded):
			line = fmt.Sprintf("%s was not cancelled in time: it may still wait in Prism%s, where you can cancel it; nothing was changed.", ref, until)
		default:
			line = fmt.Sprintf("%s could not be cancelled: it may still wait in Prism%s, where you can cancel it; nothing was changed.", ref, until)
		}
	case <-next:
		line = fmt.Sprintf("Left without cancelling %s: it may still wait in Prism%s, where you can cancel it; nothing was changed.", ref, until)
	}
	return interruption{err: errors.New(line)}
}

// confirmationExpiry is when the pending confirmation expires, if its
// payload says.
func confirmationExpiry(payload map[string]any) (time.Time, bool) {
	raw, _ := payload["expires_at"].(string)
	expiresAt, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		return time.Time{}, false
	}
	return expiresAt, true
}
