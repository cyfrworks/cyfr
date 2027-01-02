// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/cyfr/codex/internal/prompt"
	"github.com/cyfr/codex/internal/version"
	"github.com/spf13/cobra"
	"golang.org/x/term"
)

var flagNoInteractive bool

var rootCmd = &cobra.Command{
	Use:   "cyfr",
	Short: "Set up CYFR on this computer, start it, reach it and keep it up to date",
	Long: `The cyfr command sets up a CYFR on this computer and looks after it: it starts,
stops and updates it, makes and restores backups, and says how it is reached.
To use your CYFR, open it in the CYFR app or in a browser.

Exit status: 0 on success; 1 on a failure; 3 when cyfr up, update,
restore or access started CYFR and Tailscale does not serve it, because the
tailnet machine is not ready (the message says what to do); 4 when cyfr up or
restore started CYFR but the part of it that runs reagents and programs is not
fully up (the message says what is missing, and why); 130 when interrupted at
a question.`,
	// Commands report failures by returning an error (Execute prints it as
	// "Error: …" on stderr); a failure is not a usage mistake, so no help
	// text dump rides along. Errors are printed by Execute rather than by
	// cobra so a prompt abort (prompt.ErrAborted) can exit 130 silently.
	SilenceUsage:  true,
	SilenceErrors: true,
	// wordRefused names the command a word that is none was meant for.
	DisableSuggestions: true,
	// A command that acts on CYFR's folder enters it first (enterFolder).
	// A command that starts the stack as .env stands refuses a .env naming
	// a device this machine does not have (refuseDevices), before Docker is
	// asked anything; a command that reaches Docker, in a terminal older
	// than the account's docker group, runs again through it
	// (withDockerGroup); that run printed its own outcome, and its status
	// is this one's. Once Docker is reached, a command that starts the stack
	// refuses one that CYFR does not run in (refuseSELinux); a first run, an
	// update and a restore refuse it themselves.
	PersistentPreRunE: func(cmd *cobra.Command, args []string) error {
		if err := enterFolder(cmd, args); err != nil {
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
		ran, err := withDockerGroup(ctx, cmd, args, cmd.OutOrStdout(), cmd.ErrOrStderr())
		if err != nil {
			return err
		}
		if ran {
			return handedOver{0}
		}
		if cmd.Annotations[startsAnnotation] != "" && folderHoldsCYFR() {
			return refuseSELinux(ctx, commandSaid(continued(cmd, args).said))
		}
		return nil
	},
}

func init() {
	rootCmd.AddGroup(&cobra.Group{ID: "server", Title: "Server:"})
	rootCmd.PersistentFlags().BoolVar(&flagNoInteractive, "no-interactive", false, "Disable interactive prompts")

	rootCmd.Version = version.Version
	rootCmd.SetUsageFunc(customUsage)
	rootCmd.SetFlagErrorFunc(flagRefused)
}

// The exit statuses of a cyfr process, apart from the watchdog's
// (`cyfr internal docker-run`), whose status is its docker call's.
const (
	exitFailure        = 1
	exitStartedLocally = 3
	exitWithoutLocus   = 4
	exitInterrupted    = 130
)

// ExitStatus is the exit status a command's failure ends the process with:
// 130 for the person's own Ctrl-C at a prompt, the status the shell
// reserves for it (128+SIGINT), which Execute prints nothing for; 3 for a
// start that left the home running with no Tailscale to serve it (its tailnet
// machine is not ready), which must read neither as a success
// nor as a start that failed; 4 for one that left CYFR open with its Locus
// not up as a whole (withoutLocus); the status of the updated cyfr a `cyfr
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
	if errors.As(err, new(withoutLocus)) {
		return exitWithoutLocus
	}
	return exitFailure
}

// interruption is a command the person interrupted at a question or a
// wait (Ctrl-C, or the terminal closing), which Execute prints as its
// sentence alone and which exits 130 (prompt.ErrAborted): the sentence
// says what was left as it was.
type interruption struct{ err error }

func (i interruption) Error() string { return i.err.Error() }

func (i interruption) Unwrap() []error { return []error{i.err, prompt.ErrAborted} }

// errQuestionInterrupted is a question interrupted before its command
// wrote or started anything.
var errQuestionInterrupted = errors.New("Interrupted; nothing was written.")

// Main is the cyfr process: Ctrl-C, SIGTERM and SIGHUP (the terminal
// closed) cancel the context every command runs under (signalled), so a command
// unwinds through its own cleanup, a waiting tailnet join cancelled and the
// lock released, rather than die with them; it answers the status the
// process exits with (Run).
func Main() int {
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
	ctx, stop := signalled()
	defer stop()
	return Run(ctx)
}

// takesCtrlC, while it is set, is asked of each Ctrl-C whether it took it: one it did
// take, as an answer (untilCtrlC), or as another process's that got it too
// (continueWithGroup), does not end the command.
var takesCtrlC atomic.Pointer[func() bool]

// signalled is the context of the cyfr process, which Ctrl-C, SIGTERM and SIGHUP end,
// but for a Ctrl-C that is taken (takesCtrlC), with what lets go of them.
func signalled() (context.Context, func()) {
	ctx, cancel := context.WithCancel(context.Background())
	signals := make(chan os.Signal, 8)
	signal.Notify(signals, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	go func() {
		for {
			select {
			case s := <-signals:
				if takes := takesCtrlC.Load(); s != os.Interrupt || takes == nil || !(*takes)() {
					cancel()
				}
			case <-ctx.Done():
				return
			}
		}
	}()
	return ctx, func() {
		signal.Stop(signals)
		cancel()
	}
}

// untilCtrlC has the next Ctrl-C call pressed in place of ending the command, until
// done: one alone, and another ends the command as ever.
func untilCtrlC(pressed func()) (done func()) {
	var was atomic.Bool
	takes := func() bool {
		if was.Swap(true) {
			return false
		}
		pressed()
		return true
	}
	takesCtrlC.Store(&takes)
	return func() { takesCtrlC.CompareAndSwap(&takes, nil) }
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
	c, err := rootCmd.ExecuteContextC(ctx)
	err = wordRefused(c, err)
	if i := (interruption{}); errors.As(err, &i) {
		fmt.Fprintln(os.Stderr, i)
	}
	if err != nil && !errors.Is(err, prompt.ErrAborted) && !errors.As(err, new(handedOver)) {
		sayError(err)
	}
	return err
}

// personAtTerminal is whether somebody types what this reads: standard input is a
// terminal, and nothing said otherwise (--no-interactive, CYFR_NO_INTERACTIVE).
// Input piped in is a script. Tests stand in for it.
var personAtTerminal = func() bool {
	return !prompt.IsForbidden(flagNoInteractive) && term.IsTerminal(int(os.Stdin.Fd()))
}

// personAt is the one rule for whether a person is asked on out: there is one
// (personAtTerminal), and they see what is asked there. Where out is piped
// elsewhere they are asked at the process's own terminal (askedAt), where it has one.
func personAt(out io.Writer) bool {
	f, ok := out.(*os.File)
	return personAtTerminal() && (!ok || term.IsTerminal(int(f.Fd())) || ownTerminal())
}

// ownTerminal is whether the process has a terminal to write to, wherever its
// output goes (terminalName). Tests stand in for it.
var ownTerminal = func() bool {
	terminal, err := os.OpenFile(terminalName, os.O_RDWR, 0)
	if err != nil {
		return false
	}
	terminal.Close()
	return true
}

// sayError prints err as the command's final line.
func sayError(err error) { fmt.Fprintln(os.Stderr, "Error:", err) }

// localTime is an instant as the person at the terminal reads it, in its
// own zone, named by its UTC offset (GMT+8, GMT-6, GMT+5:30, GMT), never by
// an abbreviation, which is ambiguous: CST is both Taipei's and US
// Central's.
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
