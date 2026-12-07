// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/cyfr/codex/internal/config"
	"github.com/cyfr/codex/internal/confirmation"
	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/cyfr/codex/internal/version"
	"github.com/spf13/cobra"
)

var (
	flagJSON          bool
	flagURL           string
	flagContext       string
	flagNoInteractive bool
	flagToken         string
	flagVersions      bool
)

var rootCmd = &cobra.Command{
	Use:   "cyfr",
	Short: "CYFR CLI — sandboxed reagents and tinctures for AI agents",
	Long: `cyfr is the command-line interface for CYFR — a sandboxed runtime
where AI agents run reagents and open tinctures via MCP. Use cyfr to manage
entries, vault entries, consents and runs from the terminal or scripts.

Exit status: 0 on success; 1 on a failure; 3 when cyfr up, update,
restore or access started CYFR on this machine only, because
the tailnet machine is not ready to serve it (not the one .env names, not
joined, or HTTPS off; the message says what to do);
130 when interrupted at a prompt.`,
	// Commands report failures by returning an error (Execute prints it as
	// "Error: …" on stderr); a failure is not a usage mistake, so no help
	// text dump rides along. Errors are printed by Execute rather than by
	// cobra so a prompt abort (prompt.ErrAborted) can exit 130 silently.
	SilenceUsage:  true,
	SilenceErrors: true,
	// A command that acts on CYFR's folder enters it first (enterFolder),
	// and one a hosting machine has no use for is refused there
	// (refuseOnHosting).
	// A command that starts the stack as .env stands refuses a .env naming
	// a device this machine does not have (refuseDevices), before Docker is
	// asked anything; a command that reaches Docker, in a terminal older
	// than the account's docker group, runs again through it
	// (withDockerGroup); that run printed its own outcome, and its status
	// is this one's.
	PersistentPreRunE: func(cmd *cobra.Command, args []string) error {
		if err := enterFolder(cmd, args); err != nil {
			return err
		}
		if err := refuseOnHosting(cmd); err != nil {
			return err
		}
		if !needsDocker(cmd) {
			return nil
		}
		// A first run has no .env of its own to refuse yet, and may be
		// started in a directory that is not CYFR's folder.
		if cmd.Annotations[startsAnnotation] != "" && folderHoldsCYFR() {
			if err := refuseDevices(commandSaid(continued(cmd, args).said)); err != nil {
				return err
			}
		}
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		continued, err := withDockerGroup(ctx, cmd, args, cmd.OutOrStdout(), cmd.ErrOrStderr())
		if err == nil && continued {
			return handedOver{0}
		}
		return err
	},
}

func init() {
	rootCmd.PersistentFlags().BoolVar(&flagJSON, "json", false, "Output as JSON")
	rootCmd.PersistentFlags().StringVar(&flagURL, "url", "", "Override server URL")
	rootCmd.PersistentFlags().StringVar(&flagContext, "context", "", "Use specific context")
	rootCmd.PersistentFlags().BoolVar(&flagNoInteractive, "no-interactive", false, "Disable interactive prompts")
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

	rootCmd.Version = version.Version
	rootCmd.SetUsageFunc(customUsage)
}

// The exit statuses of a cyfr process, apart from the watchdog's
// (`cyfr internal docker-run`), whose status is its docker call's.
const (
	exitFailure        = 1
	exitStartedLocally = 3
	exitInterrupted    = 130
)

// ExitStatus is the exit status a command's failure ends the process with:
// 130 for the person's own Ctrl-C at a prompt, the status the shell
// reserves for it (128+SIGINT), which Execute prints nothing for; 3 for a
// start that left the home running on this machine only (its tailnet
// machine is not ready to serve it), which must read neither as a success
// nor as a start that failed; the status of the updated cyfr a `cyfr
// update` ran as a child to finish (handedOver), which printed its own
// outcome; and 1 for every other failure.
func ExitStatus(err error) int {
	if errors.Is(err, prompt.ErrAborted) {
		return exitInterrupted
	}
	if child := (handedOver{}); errors.As(err, &child) {
		return child.status
	}
	if local := (startedLocally{}); errors.As(err, &local) {
		return exitStartedLocally
	}
	return exitFailure
}

// interruption is a command the person interrupted at a question or a
// wait (Ctrl-C, or the terminal closing), which Execute prints as its
// sentence alone and which exits 130 (prompt.ErrAborted): the sentence
// says what was left as it was.
type interruption struct{ err error }

func (i interruption) Error() string   { return i.err.Error() }
func (i interruption) Unwrap() []error { return []error{i.err, prompt.ErrAborted} }

// errQuestionInterrupted is a question interrupted before its command
// wrote or started anything.
var errQuestionInterrupted = errors.New("Interrupted; nothing was written.")

// Main is the cyfr process: Ctrl-C, SIGTERM and SIGHUP (the terminal
// closed) cancel the context every command runs under, so a command
// unwinds through its own cleanup, a waiting tailnet join cancelled and the
// lock released, rather than die with them; it answers the status the
// process exits with (Run).
func Main() int {
	// The app's update service is read before the command line: root runs
	// none of cyfr's commands.
	if status, ok := appUpdateService(os.Args); ok {
		return status
	}
	// A second run through the docker group takes its command from the
	// environment (takeGroupRun), and no command started inherits it.
	args, continued, err := takeGroupRun(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, "Error:", err)
		return exitFailure
	}
	if continued {
		rootCmd.SetArgs(args)
	}
	groupRunning = continued
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	return Run(ctx)
}

// Run is the command line executed under ctx, answered as the status the
// process exits with, 0 or ExitStatus of the failure Execute printed.
func Run(ctx context.Context) int {
	if err := Execute(ctx); err != nil {
		return ExitStatus(err)
	}
	return 0
}

// Execute runs the root command under the process context, so every
// request a command makes is cancellable by the signals Main names. It
// prints the failure (cobra's own printing is silenced) — except a prompt
// abort, which the user caused and needs no telling about beyond an
// interrupted question's sentence of what it left, and the status
// of an updated cyfr that printed its own — and returns it for main to map
// to an exit code.
func Execute(ctx context.Context) error {
	refuseUnknownSubcommands.Do(func() { refuseUnknown(rootCmd) })
	err := rootCmd.ExecuteContext(ctx)
	if i := (interruption{}); errors.As(err, &i) {
		fmt.Fprintln(os.Stderr, i)
	}
	if err != nil && !errors.Is(err, prompt.ErrAborted) && !errors.As(err, new(handedOver)) {
		err = forAPerson(err)
		fmt.Fprintln(os.Stderr, "Error:", err)
		// The one line SilenceErrors swallows beyond the error itself:
		// cobra's help pointer after an unrecognized command.
		if strings.HasPrefix(err.Error(), "unknown command ") {
			fmt.Fprintf(os.Stderr, "Run '%s --help' for usage.\n", rootCmd.CommandPath())
		}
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

// clientAt is the client for the home at address, holding the API key
// --token names, else CYFR_TOKEN. Nothing stored sends a credential, and
// the command line signs no one in: a person acts on the screen.
func clientAt(address string) *mcp.Client {
	client := mcp.NewClient(address)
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

	if flagToken != "" {
		client.SessionID = flagToken
	} else {
		client.SessionID = os.Getenv("CYFR_TOKEN")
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

// handleToolError maps a consent refusal to its explanation, otherwise
// falls back to a contextual or generic error that keeps the chain, so
// Execute still words an unreachable CYFR or a missing key (forAPerson).
// Commands return the result so Execute prints it and main exits non-zero.
// Pass an optional prefix string (e.g. "Register failed") for the fallback.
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
	if msg, ok := explainConsentError(err); ok {
		return errors.New(msg)
	}
	if len(prefix) > 0 && prefix[0] != "" {
		return fmt.Errorf("%s: %w", prefix[0], err)
	}
	return fmt.Errorf("Failed: %w", err)
}

// forAPerson words the two problems every command meets alike, whatever
// wrapped them on the way out: no CYFR answered at the address, and CYFR
// asked for a credential the call did not carry. It is the one place
// those sentences are chosen, so a command, a version lookup and whoami
// say the same thing. Every other error is returned as it is.
//
// Capitalized, punctuated messages are deliberate here (staticcheck
// ST1005 would object): these errors ARE the CLI's user-facing output —
// Execute prints them verbatim as the command's final line.
func forAPerson(err error) error {
	if unreachable := (*mcp.UnreachableError)(nil); errors.As(err, &unreachable) {
		return fmt.Errorf("CYFR could not be reached at %s (%s). Check that it is running there, or name the CYFR this command line uses: cyfr context add <name> <address> (or --url for one command).", unreachable.Address, unreachable.Cause())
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

// Render typed consent errors using the payload in error.data.
func explainConsentError(err error) (string, bool) {
	var ce *mcp.ConsentError
	if !errors.As(err, &ce) {
		return "", false
	}
	return formatConsentError(ce, func(ref string) string { return grantPage(ce, ref) }), true
}

// formatConsentError is ce as a person reads it. page answers the address
// that opens an entry's grant, "" when it cannot say (grantPage); only
// a refusal whose next step is that page asks it. A refusal that names
// no entry is the server's own sentence.
func formatConsentError(ce *mcp.ConsentError, page func(ref string) string) string {
	tag, payload := ce.Tag, ce.Payload
	switch tag {
	case "setup_required":
		ref, _ := payload["node_ref"].(string)
		need, _ := payload["need"].(string)
		switch {
		case ref == "":
			return ce.Message
		case need != "":
			return fmt.Sprintf("Setup required: %s needs a vault entry for %q.\n  %s", ref, need, grantHint(ref, ce.Profile, page))
		}
		return fmt.Sprintf("Setup required: %s is not ready.\n  %s", ref, grantHint(ref, ce.Profile, page))

	case "consent_required":
		// The payload names its cause and the entry (Sanctum.Consent's
		// errors), so each refusal reads as itself.
		ref, _ := payload["ref"].(string)
		if ref == "" {
			return ce.Message
		}
		switch cause, _ := payload["cause"].(string); cause {
		case "no_grant":
			return fmt.Sprintf("%s has not been granted.\n  %s", ref, grantHint(ref, ce.Profile, page))
		case "revoked":
			return fmt.Sprintf("Your grant for %s was revoked.\n  %s", ref, grantHint(ref, ce.Profile, page))
		default:
			rev, _ := payload["current_revision"].(json.Number)
			return fmt.Sprintf("%s asks for more than your grant holds (consent rev %s).\n  %s", ref, revision(rev), grantHint(ref, ce.Profile, page))
		}

	case "consent_conflict":
		cause, _ := payload["cause"].(string)
		actual, _ := payload["actual_revision"].(json.Number)
		return fmt.Sprintf("Consent changed while you were deciding (%s; current revision %s).\n  Re-run the grant to decide against what is true now.", cause, revision(actual))

	case "confirmation_required":
		// Never a success: nothing was changed. The payload's id is this
		// request's secret: the CLI repeats the change under it and never
		// shows it. The person confirms the record on a device of theirs,
		// which names it
		// by its ref and names this key or client as the one asking.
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

	return ""
}

// revision is a consent revision as a refusal names it, exactly as CYFR
// wrote it.
func revision(n json.Number) string {
	if n == "" {
		return "unknown"
	}
	return n.String()
}

// compendiumPage names the page that grants, for a person in either
// view: the everyday view's menu and Search leave the Compendium out.
const compendiumPage = "Compendium (a page of the dev view: Settings, Preferences, Mode)"

// grantHint is the next step for an entry the person has not granted:
// the grant sheet, on the screen, since the command line grants nothing.
// It gives the sheet's own address, which opens in either view, where that
// address opens this grant: a reference with no version, under the
// default profile. The page's Grant access grants what the newest
// installed version asks, as the default grant, so a reference pinned to
// a version and a profile named other than default are told what that
// button grants, with no address and no instruction to press it; a grant
// whose address page cannot say gets the page's name.
func grantHint(ref, profile string, page func(ref string) string) string {
	name, version := ref, ""
	if strings.Count(ref, ":") == 2 {
		at := strings.LastIndex(ref, ":")
		name, version = ref[:at], ref[at+1:]
	}
	switch {
	case profile != "" && profile != "default":
		return "No page grants a named profile yet: on " + compendiumPage + ", Grant access for " + name + " makes your default grant, not one for the profile " + profile + "."
	case version != "":
		return "On " + compendiumPage + ", Grant access for " + name + " grants what its newest version asks, which is this grant only if " + version + " is the newest."
	}
	if at := page(ref); at != "" {
		return "Grant it in CYFR: open " + at + " and choose what to grant."
	}
	return "Grant it in CYFR: on " + compendiumPage + ", open " + ref + " and choose Grant access."
}

// grantPageDeadline bounds the one read a refused grant's hint makes.
const grantPageDeadline = 5 * time.Second

// grantPage is the address that opens ref's grant sheet at the CYFR that
// refused: the Compendium page of the caller's athanor, whose route
// athanor.get answers there (ConsentError.Read). The address is that
// CYFR's scheme, host and port alone, never a URL's user information.
// "" when the route cannot be read.
func grantPage(ce *mcp.ConsentError, ref string) string {
	asked, err := url.Parse(ce.Address())
	if err != nil || asked.Host == "" {
		return ""
	}
	result, err := ce.Read(grantPageDeadline, ops.Athanor, ops.AthanorGetArgs{})
	if err != nil {
		return ""
	}
	route, _ := result["route"].(string)
	if route == "" {
		return ""
	}
	query := strings.ReplaceAll(url.Values{"ref": {ref}}.Encode(), "%3A", ":")
	return asked.Scheme + "://" + asked.Host + "/a/" + url.PathEscape(route) + "/compendium?" + query + "&setup=true"
}

// The terminal a wait for a fresh confirmation talks to: whether there is
// one to wait on (--no-interactive and CYFR_NO_INTERACTIVE say there is
// not), and the lines read from it. Tests stand in for both.
var (
	confirmationTerminal = func() bool { return prompt.IsInteractive(flagNoInteractive) }
	confirmationInput    = stdinLines
)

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

func (w *confirmationWait) wait(ctx context.Context, pending *mcp.ConsentError, again bool) error {
	expiresAt, expires := confirmationExpiry(pending.Payload)
	if !w.interactive() || (expires && !w.now().Before(expiresAt)) {
		return pending
	}

	id, _ := pending.Payload["id"].(string)
	if again {
		fmt.Fprintf(w.out, "Not confirmed yet: %s is still waiting.\n", confirmation.Ref(id))
	} else {
		fmt.Fprintln(w.out, formatConsentError(pending, nil))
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
// (mcp.ConsentError.Withdraw), within w.bound and until a second Ctrl-C,
// and one line says what became of it. Every way out exits 130, and none
// claims a cancel the CYFR did not report.
func (w *confirmationWait) leave(pending *mcp.ConsentError, expiresAt time.Time, expires bool) error {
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

// localTime is an instant as the person at the terminal reads it, in its
// own zone, named by its offset as the browser's pages name it (GMT+8,
// GMT-5, GMT+5:30, GMT): an abbreviation is ambiguous, CST being both
// Taipei's and US Central's.
func localTime(t time.Time) string {
	t = t.Local()
	_, offset := t.Zone()
	zone := "GMT"
	if offset != 0 {
		sign := "+"
		if offset < 0 {
			sign, offset = "-", -offset
		}
		zone += sign + strconv.Itoa(offset/3600)
		if minutes := offset % 3600 / 60; minutes != 0 {
			zone += fmt.Sprintf(":%02d", minutes)
		}
	}
	return t.Format("2006-01-02 15:04:05 ") + zone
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

// stdinLines is the person's lines on standard input, each its own byte
// slice that its reader may erase, read by one reader for the whole
// process: a read cannot be cancelled, so a second reader would race the
// first for the next line. The channel closes at end of input.
var stdinLines = sync.OnceValue(func() <-chan []byte {
	lines := make(chan []byte)
	go func() {
		defer close(lines)
		r := bufio.NewReaderSize(os.Stdin, 64<<10)
		for {
			line, err := r.ReadSlice('\n')
			if len(line) > 0 || err == nil {
				// A copy of the line alone, so the reader's buffer keeps
				// no secret once it is read.
				out := bytes.Clone(bytes.TrimRight(line, "\r\n"))
				clear(line)
				lines <- out
			}
			if err != nil && !errors.Is(err, bufio.ErrBufferFull) {
				return
			}
		}
	}()
	return lines
})

// refuseUnknown makes each command under c that only groups others refuse
// an argument naming none of them, as the root does, rather than print its
// help and exit 0: a command that is not there is unknown, a removed one
// included. Alone, such a command still prints its help.
func refuseUnknown(c *cobra.Command) {
	if c.HasParent() && c.HasSubCommands() && !c.Runnable() && c.Args == nil {
		c.Args = cobra.NoArgs
		c.RunE = func(cmd *cobra.Command, args []string) error { return cmd.Help() }
	}
	for _, sub := range c.Commands() {
		refuseUnknown(sub)
	}
}

// refuseUnknownSubcommands walks the tree once, after every command has
// registered.
var refuseUnknownSubcommands sync.Once
