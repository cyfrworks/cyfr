// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/cyfr/codex/internal/prompt"
	"github.com/cyfr/codex/internal/version"
	"github.com/spf13/cobra"
	"golang.org/x/term"
)

var (
	flagJSON          bool
	flagNoInteractive bool
)

var rootCmd = &cobra.Command{
	Use:   "cyfr",
	Short: rootShort,
	Long:  rootLong,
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
	rootCmd.PersistentFlags().BoolVar(&flagNoInteractive, "no-interactive", false, "Disable interactive prompts")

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
		err = sayFailure(err)
	}
	return err
}

// clientAt is the client for the home at address, holding the API key
// --token names, else CYFR_TOKEN. Nothing stored sends a credential, and
// the command line signs no one in: a person acts on the screen.
// personAtTerminal is the one rule for whether a call that destroys, and an
// update, is asked about: standard input is a terminal and nothing said
// otherwise (--no-interactive, CYFR_NO_INTERACTIVE). Output piped elsewhere
// is still a person at a terminal, asked there (askedAt); input piped in is
// a script. Tests stand in for it.
var personAtTerminal = func() bool {
	return !flagNoInteractive && os.Getenv("CYFR_NO_INTERACTIVE") == "" &&
		term.IsTerminal(int(os.Stdin.Fd()))
}

// sayError prints err as the command's final line, and after it the one line
// SilenceErrors swallows beyond the error itself: cobra's help pointer after
// an unrecognized command.
func sayError(err error) {
	fmt.Fprintln(os.Stderr, "Error:", err)
	if strings.HasPrefix(err.Error(), "unknown command ") {
		fmt.Fprintf(os.Stderr, "Run '%s --help' for usage.\n", rootCmd.CommandPath())
	}
}

// str is value as text, "" for none.
func str(value any) string {
	if value == nil {
		return ""
	}
	return fmt.Sprintf("%v", value)
}

// The terminal a wait for a fresh confirmation talks to: whether there is
// one to wait on (--no-interactive and CYFR_NO_INTERACTIVE say there is
// not), and the lines read from it. Tests stand in for both.
var (
	confirmationTerminal = func() bool { return prompt.IsInteractive(flagNoInteractive) }
	confirmationInput    = stdinLines
)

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
