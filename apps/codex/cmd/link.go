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
	"os"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/setup"
	"github.com/spf13/cobra"
	"golang.org/x/term"
)

var accessLinkCmd = &cobra.Command{
	Use:         "link <on|off|show|rotate>",
	Annotations: map[string]string{startsAnnotation: "yes", hostingAnnotation: "yes"},
	Short:       "Turn on or off the link the CYFR app reaches CYFR through, print it, or give it a new one",
	Long: `The link is how the CYFR app reaches CYFR from any network, through a relay, with no browser address: cyfr://link/1/<port>/<address>. Only the installations on its device list get through; while no one is set up on it, an installation reaches its setup page alone.

  on      turns the link on (CYFR_LINK=on in .env, as the first run writes it): the link service starts beside cyfr, and once it serves, the link is printed, with its QR code at a terminal
  off     turns it off (CYFR_LINK leaves .env) and stops the link service: the CYFR app no longer reaches this server
` + linkShowHow + linkRotateHow + `
on, off and rotate show the change first and make it once confirmed, or with --yes; with no terminal to confirm on and no --yes they show it and change nothing. on and off change .env and restart what was running as 'cyfr access browser' does, and 'cyfr access --resume' finishes a change an interruption left. The link service keeps the relay region it first chose in a volume of its own, so the link stays the same across its restarts. show exits 1 when the link is off or not ready yet.`,
	Example: `  cyfr access link show
  cyfr access link off
  cyfr access link rotate --yes`,
	// The word is refused before CYFR's folder is looked for (enterFolder):
	// cobra checks Args first.
	Args: func(cmd *cobra.Command, args []string) error {
		return oneWord("cyfr access link", []string{access.LinkOn, access.LinkOff, "show", "rotate"}, args)
	},
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		yes, _ := cmd.Flags().GetBool("yes")
		return runLink(ctx, args[0], yes, continued(cmd, args).typed(), cmd.OutOrStdout())
	},
}

// runLink is `cyfr access link <verb>`, verb one its command line
// (Args) lets through; again is the command as the person typed it, which
// a root step's sentence says to run again.
func runLink(ctx context.Context, verb string, yes bool, again string, out io.Writer) error {
	switch verb {
	case access.LinkOn, access.LinkOff:
		return runLinkSwitch(ctx, verb, yes, again, out)
	case "show":
		return runLinkShow(ctx, out)
	default:
		return runLinkRotate(ctx, yes, again, out)
	}
}

// errNoTerminal is a change with no terminal to confirm it on and no
// --yes, shown and not made, in showUnconfirmed's words.
var errNoTerminal = errors.New("Nothing changed: there is no terminal to confirm the change on. Run it again with --yes to make the change, or at a terminal")

// askConfirmed asks on the terminal whether to make the change just
// shown: yes makes it; anything else says nothing changed and answers
// errDeclined.
func askConfirmed(ctx context.Context, in *bufio.Reader, out io.Writer) error {
	a, err := ask(ctx, in, out, "Make this change? (yes/no)", "no")
	if err != nil {
		return interruption{errQuestionInterrupted}
	}
	if a = strings.ToLower(a); a != "yes" && a != "y" {
		fmt.Fprintln(out, "Nothing changed.")
		return errDeclined
	}
	return nil
}

// runLinkSwitch is `cyfr access link on|off`: the change of the link alone
// (linkChange), shown, confirmed and made on the confirmed path of every
// change of how CYFR is reached (confirmedChange), ending on the link once
// it is on and CYFR runs.
func runLinkSwitch(ctx context.Context, value string, yes bool, again string, out io.Writer) error {
	id, err := newRequestID()
	if err != nil {
		return err
	}
	if !yes && !askTerminal() {
		e, err := openEngine(".")
		if err != nil {
			return engineFailure(err)
		}
		c, err := linkChange(ctx, e, value)
		if err != nil {
			return err
		}
		printPreview(out, c.p, false)
		return errNoTerminal
	}
	in := bufio.NewReader(askInput)
	err = confirmedChange(ctx, "access link "+value, again, id, out, false, func(e stackEngine) (accessChange, error) {
		c, err := linkChange(ctx, e, value)
		if err != nil {
			return accessChange{}, err
		}
		printPreview(out, c.p, false)
		if yes {
			return c, nil
		}
		return c, askConfirmed(ctx, in, out)
	}, linkSwitched(ctx, out, false))
	if errors.Is(err, errDeclined) {
		return nil
	}
	return err
}

// linkSwitched is what a change of the link ends on once made, under its
// lock, after its closing sentence (sayDone): turned off, that the CYFR
// app no longer reaches this server; turned on, the link once the server
// holds it (readyLink). At a terminal the link is printed with its QR
// code (sayLink), or how to start a CYFR that is not running; the app's
// Ways in (app) prints nothing of it, since the look that follows shows
// the link or why there is none, and only waits.
func linkSwitched(ctx context.Context, out io.Writer, app bool) func(stackEngine, accessChange, bool) {
	return func(e stackEngine, c accessChange, done bool) {
		if done {
			sayDone(ctx, e, c, out)
		}
		head := c.p.New
		switch {
		case !head.Link():
			fmt.Fprintln(out, "The CYFR app no longer reaches this server through its link.")
		case !stackRuns(ctx, e, endpointService):
			if !app {
				fmt.Fprintln(out, "CYFR is not running; `cyfr up` starts it and prints the link for the CYFR app.")
			}
		case app:
			_, _ = readyLink(ctx, e, head, linkWait, io.Discard)
		default:
			l, err := readyLink(ctx, e, head, linkWait, out)
			sayLink(out, l, err, setupTokenFor(ctx, e, head))
		}
	}
}

// linkChange is the change of e's link to value ("on" or "off") alone, its
// browser address kept (access.Kept), worked out as a preview from the head
// .env holds; a link that is value already is refused, and so is a link
// turned on with no control channel key in .env, which the boot would
// refuse once the stack had stopped.
func linkChange(ctx context.Context, e stackEngine, value string) (accessChange, error) {
	head, err := e.Head()
	if err != nil {
		return accessChange{}, engineFailure(err)
	}
	if head.Link() == (value == access.LinkOn) {
		return accessChange{}, fmt.Errorf("The link for the CYFR app is %s already. Nothing was changed.", value)
	}
	if values, _ := access.ReadEnvValues(".env"); value == access.LinkOn && !link.ValidSecret(values[link.SecretVar]) {
		return accessChange{}, fmt.Errorf("The link for the CYFR app cannot be turned on: %s in .env, the link service's key to cyfr's control channel, is not 64 lowercase hexadecimal digits. Nothing was changed. `cyfr up` mints it for a new CYFR; set it with `openssl rand -hex 32`, then run `cyfr access link on` again.", link.SecretVar)
	}
	target := access.Kept(head, value)
	p, err := e.Preview(ctx, target, "")
	if err != nil {
		return accessChange{}, engineFailure(err)
	}
	return accessChange{target: target, p: p}, nil
}

// runLinkShow is `cyfr access link show`: under the lock, the link the
// server holds, read once (readyLink), as sayLink prints it; a link that is
// off or not ready yet is a failure that says so.
func runLinkShow(ctx context.Context, out io.Writer) error {
	e, unlock, _, err := openLocked(ctx, "access link show", out)
	if err != nil {
		return err
	}
	defer unlock()
	head, err := e.Head()
	if err != nil {
		return engineFailure(err)
	}
	if !head.Link() {
		return errors.New("The link for the CYFR app is off, so the application does not reach this server. `cyfr access link on` turns it on.")
	}
	l, err := readyLink(ctx, e, head, 0, io.Discard)
	if err != nil {
		return fmt.Errorf("The link for the CYFR app is not ready yet (%v). Run `cyfr access link show` again in a minute; `cyfr up` starts CYFR if it is stopped, and `cyfr access link off` turns the link off.", err)
	}
	sayLink(out, l, nil, setupTokenFor(ctx, e, head))
	return nil
}

// rotateCause names `cyfr access link rotate` in the hold it takes and the
// receipt recovery writes for it.
const rotateCause = "access link rotate"

// runLinkRotate is `cyfr access link rotate`: a new tunnel key, minted as
// the first run (cyfr up) mints one (link.Mint), shown with what it changes and, once
// confirmed, written to .env under the lock through the engine's editor
// (CYFR_LINK_KEY and CYFR_LINK_PUBLIC in one write). A stack that runs is
// held before the write (Hold) and started again after it, which recreates
// cyfr and the link service, the two that read the key; a rotate
// interrupted between the two leaves that start to the next command's
// recovery. It ends on the new link once the link is on and CYFR runs.
func runLinkRotate(ctx context.Context, yes bool, again string, out io.Writer) error {
	key, public, err := link.Mint()
	if err != nil {
		return fmt.Errorf("generate %s: %w", link.KeyVar, err)
	}
	// The change as shown (rotateShown): the new private address by name
	// where this key is the one written, a new one where the change is not
	// made; then, where that address is the key's (rotateMovesAddress),
	// what changes with an address, as the engine lists it, unless no one
	// can be signed in at the old one (accessChange.consequences: CYFR
	// never booted here, or, read under the lock, its log says no one is
	// set up on it); then what this computer's own screens do.
	change := func(e stackEngine, made bool) (access.Head, string, error) {
		head, err := e.Head()
		if err != nil {
			return head, "", engineFailure(err)
		}
		words, err := e.Words()
		if err != nil {
			return head, "", engineFailure(err)
		}
		next, shown := public.Address(head.Port), "a new one"
		if made {
			shown = next
		}
		fmt.Fprintln(out, rotateShown(words.Private, shown))
		if !rotateMovesAddress {
			return head, next, nil
		}
		c := accessChange{fresh: neverBooted(), read: setUpUnknown}
		if made && !c.fresh {
			c.read = readSetUp(ctx, e, head)
		}
		if c.consequences() {
			printAddressChanges(out, access.AddressChanges(), true)
			fmt.Fprintln(out, "On this computer, the CYFR app and the box's screen send nothing more to the old address: press this CYFR in the list, on a box's screen This box, to open it at the new one.")
		}
		return head, next, nil
	}
	if !yes && !askTerminal() {
		e, err := openEngine(".")
		if err != nil {
			return engineFailure(err)
		}
		if _, _, err := change(e, false); err != nil {
			return err
		}
		return errNoTerminal
	}
	if err := ensureAppArmor(ctx, out, again); err != nil {
		return err
	}
	e, unlock, receipts, err := openLocked(ctx, rotateCause, out)
	if err != nil {
		return err
	}
	defer unlock()
	if err := refuseUnfinished(receipts); err != nil {
		return err
	}
	head, next, err := change(e, true)
	if err != nil {
		return err
	}
	if !yes {
		if err := askConfirmed(ctx, bufio.NewReader(askInput), out); err != nil {
			if errors.Is(err, errDeclined) {
				return nil
			}
			return err
		}
	}
	running := stackRuns(ctx, e, endpointService, "link")
	if running {
		if err := e.Hold(rotateCause); err != nil {
			return fmt.Errorf("cyfr access link rotate could not record that it starts CYFR again (%v). Nothing was changed.", engineFailure(err))
		}
	}
	written := access.EditEnvFile(".env", map[string]string{link.KeyVar: key, link.PublicVar: public.String()}, nil)
	if !running {
		if written != nil {
			return fmt.Errorf("The new tunnel key could not be written to .env (%v). Nothing was changed.", written)
		}
		fmt.Fprintf(out, "Done. %s. CYFR is not running; `cyfr up` starts it and prints the link for the CYFR app.\n", rotateMade(next))
		return nil
	}
	// The start closes the hold whatever it answers.
	started := answerFailure(e.Start(context.WithoutCancel(ctx), rotateCause))
	local := startedLocally{}
	switch {
	case written != nil && started != nil:
		return fmt.Errorf("The new tunnel key could not be written to .env (%v), so nothing was changed, but CYFR did not start again (%v); `cyfr up` starts it.", written, started)
	case written != nil:
		return fmt.Errorf("The new tunnel key could not be written to .env (%v), so nothing was changed; CYFR was started again as it was.", written)
	case started != nil && !errors.As(started, &local):
		return fmt.Errorf("CYFR has its new tunnel key in .env, but it did not start again (%v); `cyfr up` starts it with the new key.", started)
	}
	fmt.Fprintf(out, "Done. %s: give %s the new link.\n", rotateMade(next), linkTakers)
	if head.Link() {
		l, err := readyLink(ctx, e, head, linkWait, out)
		sayLink(out, l, err, setupTokenFor(ctx, e, head))
	}
	return started
}

// stackRuns reports whether one of services runs, as the engine's status
// reads Docker: no answer from Docker is none running.
func stackRuns(ctx context.Context, e stackEngine, services ...string) bool {
	st, err := e.Status(ctx)
	return err == nil && st.Unobserved == nil && slices.ContainsFunc(st.Containers, func(c access.Container) bool {
		return slices.Contains(services, c.Service) && c.Running()
	})
}

// linkWait bounds how long a first start and a change of the link wait for
// the link service to serve and for the server's endpoint to hold its link
// (readyLink), the minute its line says; linkGrace is how long any other
// start looks for it, which one that connects as it should takes; linkPoll is
// how often each looks again. Variables so a test waits less.
var (
	linkWait  = time.Minute
	linkGrace = 5 * time.Second
	linkPoll  = 2 * time.Second
)

// lasting is a reason the link is not ready that no wait mends: an answer
// that does not read.
type lasting struct{ error }

func (l lasting) Unwrap() error { return l.error }

// readyLink is the link the endpoint of the CYFR at head holds
// (endpointLink), read under e's lock, so from the stack the command
// started. It looks again every linkPoll until wait has passed or ctx
// ends, once with no wait, and its error says why there is no link yet, the
// link service's own last words among it (linkSays).
// Before it first waits it says so on out, what for and how long, and at
// a terminal erases that line once the link is ready, when it no longer
// says anything true; an end of ctx, as Ctrl-C ends it, ends the wait at
// once.
func readyLink(ctx context.Context, e stackEngine, head access.Head, wait time.Duration, out io.Writer) (link.Link, error) {
	until := time.Now().Add(wait)
	said := ""
	for {
		l, err := endpointLink(ctx, e, head)
		if err == nil {
			if said != "" && askTerminal() {
				fmt.Fprint(out, erased(out, said))
			}
			return l, nil
		}
		if ctx.Err() != nil {
			return link.Link{}, errWaitStopped
		}
		if errors.As(err, new(lasting)) {
			return link.Link{}, err
		}
		if time.Now().Add(linkPoll).After(until) {
			if st, unread := e.Status(ctx); unread == nil {
				if said := linkSays(ctx, e, st.Containers); said != "" {
					err = fmt.Errorf("%w; the link service last said: %s", err, said)
				}
			}
			return link.Link{}, err
		}
		if said == "" {
			// Ctrl-C is a terminal's key: with no terminal it is not named.
			stop := ""
			if askTerminal() {
				stop = " Ctrl-C stops the wait, and"
			}
			said = "Waiting up to a minute for the link for the CYFR app;" + stop + " `cyfr access link show` prints the link later."
			fmt.Fprintln(out, said)
		}
		select {
		case <-ctx.Done():
			return link.Link{}, errWaitStopped
		case <-time.After(linkPoll):
		}
	}
}

// linkLogLine is a line the link service logs, with what it says after its name
// and the time.
var linkLogLine = regexp.MustCompile(`(?m)^cyfr-link: \d{4}/\d\d/\d\d \d\d:\d\d:\d\d (.+?)\s*$`)

// linkServes are what the link service says once it serves.
var linkServes = []string{"serving tunnel port ", "the control channel is open"}

// linkSays is why the link service among containers serves no link, by the
// last line of its log, which Docker keeps through its restarts: "" for one
// that serves, for none there, and where Docker does not say.
func linkSays(ctx context.Context, e stackEngine, containers []access.Container) string {
	at := slices.IndexFunc(containers, func(c access.Container) bool { return c.Service == linkService })
	if at < 0 {
		return ""
	}
	ctx, cancel := context.WithTimeout(ctx, linkLogTimeout)
	defer cancel()
	res, err := e.Docker().Run(ctx, access.Call{Args: []string{"logs", "--tail", "20", containers[at].Name}, Deadline: linkLogTimeout})
	if err != nil || res.ExitCode != 0 {
		return ""
	}
	lines := linkLogLine.FindAllStringSubmatch(string(res.Stdout)+"\n"+string(res.Stderr), -1)
	if len(lines) == 0 {
		return ""
	}
	last := lines[len(lines)-1][1]
	if slices.ContainsFunc(linkServes, func(serves string) bool { return strings.HasPrefix(last, serves) }) {
		return ""
	}
	return e.Redactor().Text(last)
}

// linkLogTimeout bounds the read of the link service's log.
const linkLogTimeout = 10 * time.Second

// erased is what erases line, printed last on out with its newline, from
// out's terminal: the cursor up the rows the line took at the terminal's
// width (80 where out's width does not read), to the start of the first,
// then the screen cleared from there.
func erased(out io.Writer, line string) string {
	columns := 80
	if f, ok := terminalOf(out).(*os.File); ok {
		if width, _, err := term.GetSize(int(f.Fd())); err == nil && width > 0 {
			columns = width
		}
	}
	rows := max(1, (utf8.RuneCountInString(line)+columns-1)/columns)
	return fmt.Sprintf("\x1b[%dA\r\x1b[J", rows)
}

// errWaitStopped is a wait for the link ended before the link was ready.
var errWaitStopped = errors.New("the wait for it was stopped")

// linkMarker begins the line the endpoint's link read prints (linkRead):
// the link the endpoint holds for its one open CYFR, empty before the CYFR
// is open or the link service has sent it.
const linkMarker = "CYFR_LINK_TEXT="

// endpointLink is the link the running cyfr holds, read from the server
// itself: a link with no role, which carries the server's pre-shared key, so
// nothing of the answer is logged.
func endpointLink(ctx context.Context, e stackEngine, head access.Head) (link.Link, error) {
	answer, err := composeRead(ctx, e, head, append([]string{"exec", "-T", endpointService}, linkRead...)...)
	if err != nil {
		return link.Link{}, fmt.Errorf("the server did not answer: %v", err)
	}
	text, err := markedLine(answer, linkMarker)
	switch {
	case err != nil:
		return link.Link{}, fmt.Errorf("the server's answer does not read: %v", err)
	case text == "":
		return link.Link{}, errors.New("the link service has not given the server its link")
	}
	l, err := link.ParseLink(text)
	if err == nil && l.Role != link.Reach {
		err = errors.New("it carries a role")
	}
	if err != nil {
		return link.Link{}, lasting{fmt.Errorf("the server's link does not read: %v", err)}
	}
	return l, nil
}

// composeRead runs the compose command args of head through the engine's
// runner under its lock, answering its standard output.
func composeRead(ctx context.Context, e stackEngine, head access.Head, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, composeRunTimeout)
	defer cancel()
	full, err := e.ComposeArgs(ctx, head, args...)
	if err != nil {
		return "", err
	}
	res, err := e.Docker().Run(ctx, access.Call{Args: full, Deadline: composeRunTimeout})
	return string(res.Stdout), callFailure(e.Redactor(), res, err)
}

// setupTokenFor is the setup token .env holds while the log of the CYFR at
// head says no one is set up on it (readSetUp), "" otherwise.
func setupTokenFor(ctx context.Context, e stackEngine, head access.Head) string {
	if readSetUp(ctx, e, head) != setUpNone {
		return ""
	}
	return setupToken()
}

// setupToken is the setup token .env holds, as setupLink reads it.
func setupToken() string {
	values, _ := access.ReadEnvValues(".env")
	return strings.TrimSpace(values[setupTokenVar])
}

// sayLink prints the link l, as readyLink answered it with err, for the
// CYFR app: the sentence that says what to do with it (linkShown), at a
// terminal its QR code (askTerminal), which no one scans from anywhere
// else, then the link on a line of its own: with token, the setup token
// of a CYFR no one is set up on, its setup link, the link with
// /setup#<token>, which is what a person scans or pastes to set it up;
// otherwise the link. With err it says the link is not ready yet, why,
// that it connects by itself, where it is printed later and what turns it off.
func sayLink(out io.Writer, l link.Link, err error, token string) {
	if err != nil {
		fmt.Fprintf(out, "The link for the CYFR app is not ready yet (%v). It goes on connecting by itself: `cyfr access link show` prints it once it is ready, and `cyfr access link off` turns it off.\n", err)
		return
	}
	terminal := askTerminal()
	line, text := linkShown(l, token, terminal)
	fmt.Fprintln(out, line)
	if terminal {
		if code, err := setup.QRText(text); err == nil {
			fmt.Fprint(out, code)
		}
	}
	fmt.Fprintln(out, text)
}

// linkShown is the link l as it is shown to a person, and the sentence
// that says what to do with it in the CYFR app, which every place that
// shows the link says (cyfr up's ending, cyfr access link, the app's Ways
// in), scanning its code too where one is shown (code): with token, the
// setup token of a CYFR no one is set up on, its setup link; otherwise
// the link. Connect takes either.
func linkShown(l link.Link, token string, code bool) (line, text string) {
	line = "In the CYFR app, under Connect to CYFR Server, paste the link:"
	if code {
		line = "In the CYFR app, under Connect to CYFR Server, scan this code or paste the link:"
	}
	if token != "" {
		l.Role, l.Secret = link.Setup, token
	}
	return line, l.String()
}

// waysInFolder is setup's work's access step of the app's Ways in for the
// CYFR in dir (setup_project.go): a way that names the link is shown or
// made as cyfr access link on|off makes it (linkInFolder), any other as
// cyfr access browser does (accessInFolder); a look, and a change that
// was made, then carry the link as Ways in shows it (waysLink). A change
// refused or stopped carries the link's on or off alone, as .env says it
// then (linkSetting), and takes no lock: a quit before the lock leaves
// nothing recovered, and a link that moved since the preview is said as
// it is.
func waysInFolder(ctx context.Context, dir, step string, asked []string) (*desktop.WaysAnswer, error) {
	var way desktop.WaysAsk
	if len(asked) == 1 {
		dec := json.NewDecoder(strings.NewReader(asked[0]))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&way); err != nil {
			return nil, fmt.Errorf("The way asked does not read (%v). Nothing was changed.", err)
		}
	}
	var a *desktop.WaysAnswer
	var err error
	if way.Link != "" {
		a, err = linkInFolder(ctx, dir, step, way)
	} else {
		a, err = accessInFolder(ctx, dir, step, asked)
	}
	switch {
	case err != nil:
	case step == desktop.WaysLook || step == desktop.WaysChange && a.Error == "":
		a.Link = waysLink(ctx)
	case step == desktop.WaysChange:
		a.Link = linkSetting()
	}
	return a, err
}

// linkInFolder is the change of the link to way.Link, on or off, in dir:
// shown (preview) as cyfr access link on|off shows it, its two digests
// kept for the change, or made (change) on the command's confirmed path
// once Docker answers here, worked out again under the lock and made only
// with the digests and lines shown, otherwise the engine's stale refusal
// and nothing changed. Each answers how CYFR is reached as it is then.
func linkInFolder(ctx context.Context, dir, step string, way desktop.WaysAsk) (*desktop.WaysAnswer, error) {
	if err := os.Chdir(dir); err != nil {
		return nil, fmt.Errorf("CYFR cannot use the folder %s (%v). Nothing was changed.", dir, err)
	}
	e, err := openEngine(dir)
	if err != nil {
		return nil, engineFailure(err)
	}
	a := &desktop.WaysAnswer{}
	var out bytes.Buffer
	switch step {
	case desktop.WaysPreview:
		c, err := linkChange(ctx, e, way.Link)
		if err != nil {
			a.Error = err.Error()
			break
		}
		printPreview(&out, c.p, false)
		a.Preview, a.Old, a.New = printedLines(&out), c.p.OldDigest, c.p.NewDigest
	case desktop.WaysChange:
		if err := linkChangeInFolder(ctx, way, &out); err != nil {
			a.Error = err.Error()
		}
		a.Said = printedLines(&out)
		_ = reachedNow(e, a)
		return a, nil
	}
	return a, reachedNow(e, a)
}

// linkChangeInFolder makes the change of the link the app showed (way: its
// value, its digests and its lines) on the command's confirmed path.
func linkChangeInFolder(ctx context.Context, way desktop.WaysAsk, out io.Writer) error {
	if err := dockerAnswersHere(ctx); err != nil {
		return err
	}
	id, err := newRequestID()
	if err != nil {
		return err
	}
	return confirmedChange(ctx, "access link "+way.Link, "cyfr access link "+way.Link, id, out, true, func(e stackEngine) (accessChange, error) {
		c, err := linkChange(ctx, e, way.Link)
		if err != nil {
			return accessChange{}, err
		}
		var now bytes.Buffer
		printPreview(&now, c.p, false)
		if c.p.OldDigest != way.Old || c.p.NewDigest != way.New || !slices.Equal(printedLines(&now), way.Lines) {
			return accessChange{}, refusalError{access.Stale(c.p.OldWords)}
		}
		return c, nil
	}, linkSwitched(ctx, out, true))
}

// linkSetting is the link's on or off as .env says it, read without the
// lock; what cannot be read is said in Why, with no state.
func linkSetting() *desktop.WaysLink {
	e, err := openEngine(".")
	if err != nil {
		return linkUnread(engineFailure(err))
	}
	head, err := e.Head()
	switch {
	case err != nil:
		return linkUnread(engineFailure(err))
	case head.Link():
		return &desktop.WaysLink{State: access.LinkOn}
	}
	return &desktop.WaysLink{State: access.LinkOff}
}

// linkUnread is a link whose setting could not be read, and why.
func linkUnread(err error) *desktop.WaysLink {
	return &desktop.WaysLink{Why: "How the link is set could not be read (" + err.Error() + ")."}
}

// waysLink is the link for the CYFR app as Ways in shows it: its setting
// (linkSetting), and while it is on the link the server holds now, read
// once under the lock as cyfr access link show reads it, or why it holds
// none. The lock is taken without recovery, as a look for the setup token
// takes it (lookForToken): opening Ways in finishes no change a command
// lost, which only a command does, saying what it recovered.
func waysLink(ctx context.Context) *desktop.WaysLink {
	if w := linkSetting(); w.State != access.LinkOn {
		return w
	}
	e, err := openEngine(".")
	if err != nil {
		return linkUnread(engineFailure(err))
	}
	unlock, err := e.Lock("access link show")
	if err != nil {
		return linkUnread(engineFailure(err))
	}
	defer unlock()
	head, err := e.Head()
	switch {
	case err != nil:
		return linkUnread(engineFailure(err))
	case !head.Link():
		return &desktop.WaysLink{State: access.LinkOff}
	}
	w := &desktop.WaysLink{State: access.LinkOn}
	l, err := readyLink(ctx, e, head, 0, io.Discard)
	if err != nil {
		w.Why = "The link is on, but not connected yet (" + err.Error() + "). Open Ways in again in a minute; Open CYFR starts CYFR if it is stopped."
		return w
	}
	w.Line, w.Text = linkShown(l, setupTokenFor(ctx, e, head), true)
	if w.Size, w.Path, err = setup.QRPath(w.Text); err != nil {
		w.Size, w.Path = 0, ""
	}
	return w
}
