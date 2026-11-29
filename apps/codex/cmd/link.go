// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/setup"
	"github.com/spf13/cobra"
)

var accessLinkCmd = &cobra.Command{
	Use:         "link <on|off|show|rotate>",
	Annotations: map[string]string{startsAnnotation: "yes"},
	Short:       "Turn on or off the link the CYFR app reaches CYFR through, print it, or give it a new one",
	Long: `The link is how the CYFR app reaches the CYFR in the current directory from any network, through a relay, with no browser address: cyfr://link/1/<port>/<address>. Only the installations on its device list get through; while no one is set up on it, an installation reaches its setup page alone.

  on      turns the link on (CYFR_LINK=on in .env, as cyfr init writes it): the link service starts beside cyfr, and once it serves, the link and its QR code are printed
  off     turns it off (CYFR_LINK leaves .env) and stops the link service: the CYFR app no longer reaches this server
  show    prints the link and its QR code, or while no one is set up on CYFR its setup link, the link with /setup#<token>, which sets up its first person from the CYFR app
  rotate  gives CYFR a new tunnel key (CYFR_LINK_KEY and CYFR_LINK_PUBLIC): its private address and its link change, so every installation of the CYFR app must be given the new link, and everyone signed in at the old address signs in again, as the change lists first; a running CYFR starts again with it

on, off and rotate show the change first and make it once confirmed, or with --yes; with no terminal to confirm on and no --yes they show it and change nothing. on and off change .env and restart what was running as 'cyfr access browser' does, and 'cyfr access --resume' finishes a change an interruption left. The first time the link serves, the relay region it chose is written to .env (CYFR_LINK_REGION) and the link service started again with it, so the link stays the same across restarts. show exits 1 when the link is off or not ready yet.`,
	Example: `  cyfr access link show
  cyfr access link off
  cyfr access link rotate --yes`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		yes, _ := cmd.Flags().GetBool("yes")
		return runLink(ctx, args[0], yes, cmd.OutOrStdout())
	},
}

// runLink is `cyfr access link <verb>`.
func runLink(ctx context.Context, verb string, yes bool, out io.Writer) error {
	switch verb {
	case access.LinkOn, access.LinkOff:
		return runLinkSwitch(ctx, verb, yes, out)
	case "show":
		return runLinkShow(ctx, out)
	case "rotate":
		return runLinkRotate(ctx, yes, out)
	}
	return fmt.Errorf("cyfr access link takes on, off, show or rotate; %q is none of them", verb)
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
func runLinkSwitch(ctx context.Context, value string, yes bool, out io.Writer) error {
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
	err = confirmedChange(ctx, "access link "+value, id, out, false, func(e stackEngine) (accessChange, error) {
		c, err := linkChange(ctx, e, value)
		if err != nil {
			return accessChange{}, err
		}
		printPreview(out, c.p, false)
		if yes {
			return c, nil
		}
		return c, askConfirmed(ctx, in, out)
	}, func(e stackEngine, c accessChange, _ bool) {
		head := c.p.New
		switch {
		case !head.Link():
			fmt.Fprintln(out, "The CYFR app no longer reaches this server through its link.")
		case !stackRuns(ctx, e, "cyfr"):
			fmt.Fprintln(out, "CYFR is not running; `cyfr up` starts it and prints the link for the CYFR app.")
		default:
			l, err := readyLink(ctx, e, head, linkWait, out)
			sayLink(out, l, err, setupTokenFor(ctx, e, head))
		}
	})
	if errors.Is(err, errDeclined) {
		return nil
	}
	return err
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
		return accessChange{}, fmt.Errorf("The link for the CYFR app cannot be turned on: %s in .env, the link service's key to cyfr's control channel, is not 64 lowercase hexadecimal digits. Nothing was changed. `cyfr init` mints it for a new CYFR; set it with `openssl rand -hex 32`, then run `cyfr access link on` again.", link.SecretVar)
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
		return fmt.Errorf("The link for the CYFR app is not ready yet (%v). Run `cyfr access link show` again in a minute; `cyfr up` starts CYFR if it is stopped.", err)
	}
	sayLink(out, l, nil, setupTokenFor(ctx, e, head))
	return nil
}

// rotateCause names `cyfr access link rotate` in the hold it takes and the
// receipt recovery writes for it.
const rotateCause = "access link rotate"

// runLinkRotate is `cyfr access link rotate`: a new tunnel key, minted as
// cyfr init mints one (link.Mint), shown with what it changes and, once
// confirmed, written to .env under the lock through the engine's editor
// (CYFR_LINK_KEY and CYFR_LINK_PUBLIC in one write). A stack that runs is
// held before the write (Hold) and started again after it, which recreates
// cyfr and the link service, the two that read the key; a rotate
// interrupted between the two leaves that start to the next command's
// recovery. It ends on the new link once the link is on and CYFR runs.
func runLinkRotate(ctx context.Context, yes bool, out io.Writer) error {
	key, public, err := link.Mint()
	if err != nil {
		return fmt.Errorf("generate %s: %w", link.KeyVar, err)
	}
	// The change as shown: the new private address by name where this
	// key is the one written, a new one where the change is not made; then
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
		fmt.Fprintf(out, "This gives CYFR a new tunnel key. Its private address changes from %s to %s, and its link changes, so every installation of the CYFR app must be given the new link; each stays on the device list.\n", words.Private, shown)
		c := accessChange{fresh: neverBooted(), read: setUpUnknown}
		if made && !c.fresh {
			c.read = readSetUp(ctx, e, head)
		}
		if c.consequences() {
			printAddressChanges(out, access.AddressChanges())
			fmt.Fprintln(out, "On this computer, a page open at the old address is signed out at its next request: the box's screen opens This box at the new one, and the CYFR app's entry for the old one names the new address to connect to.")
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
	if err := ensureAppArmor(ctx, out, "cyfr "+rotateCause); err != nil {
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
	running := stackRuns(ctx, e, "cyfr", "link")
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
		fmt.Fprintf(out, "Done. CYFR's private address is %s now, and its link is new. CYFR is not running; `cyfr up` starts it and prints the link for the CYFR app.\n", next)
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
	fmt.Fprintf(out, "Done. CYFR's private address is %s now, and its link is new: give every installation of the CYFR app the new link.\n", next)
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

// linkWait bounds how long a start waits for the link service to serve
// and for the server's endpoint to hold its link (readyLink), the minute
// its line says; linkPoll is how often it looks again. Variables so a test
// waits less.
var (
	linkWait = time.Minute
	linkPoll = 2 * time.Second
)

// lasting is a reason the link is not ready that no wait mends: an answer
// that does not read, or a .env that does not take the region.
type lasting struct{ error }

func (l lasting) Unwrap() error { return l.error }

// readyLink is the link the endpoint of the CYFR at head holds, read under
// e's lock: first the relay region the link service chose is kept
// (keepRegion), once, then the link is read (endpointLink). It looks again
// every linkPoll until wait has passed or ctx ends, once with no wait, and
// its error says why there is no link yet. Before it first waits it says
// so on out, what for and how long; an end of ctx, as Ctrl-C ends it, ends
// the wait at once.
func readyLink(ctx context.Context, e stackEngine, head access.Head, wait time.Duration, out io.Writer) (link.Link, error) {
	until := time.Now().Add(wait)
	kept, said := false, false
	for {
		var err error
		if !kept {
			err = keepRegion(ctx, e, head)
			kept = err == nil
		}
		if err == nil {
			var l link.Link
			if l, err = endpointLink(ctx, e, head); err == nil {
				return l, nil
			}
		}
		if ctx.Err() != nil {
			return link.Link{}, errWaitStopped
		}
		if errors.As(err, new(lasting)) || time.Now().Add(linkPoll).After(until) {
			return link.Link{}, err
		}
		if !said {
			fmt.Fprintln(out, "Waiting up to a minute for the link for the CYFR app; Ctrl-C stops the wait, and `cyfr access link show` prints the link later.")
			said = true
		}
		select {
		case <-ctx.Done():
			return link.Link{}, errWaitStopped
		case <-time.After(linkPoll):
		}
	}
}

// errWaitStopped is a wait for the link ended before the link was ready.
var errWaitStopped = errors.New("the wait for it was stopped")

// regionMarker begins the one line the link service prints once it serves
// (cmd/cyfr-link): the relay region it runs on.
const regionMarker = link.RegionVar + "="

// keepRegion keeps the relay region the link service runs on, under the
// lock. The first time the service's log names one, the last it names (its
// current start's), it is written to .env through the engine's editor. A link container that runs without it is then made
// again with it: Docker restarts a container with the environment it was
// made with, and a start with no region probes every region again and may
// choose another, which would change the link. Once .env names the region
// the container is read and made again uncancelled, so a command that sees
// the region leaves the container holding it however the command ends, and
// no make is cut short to leave no container.
func keepRegion(ctx context.Context, e stackEngine, head access.Head) error {
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		return lasting{fmt.Errorf(".env does not read: %v", engineFailure(err))}
	}
	region := values[link.RegionVar]
	if region == "" {
		log, err := composeRead(ctx, e, head, "logs", "--no-color", "--no-log-prefix", "link")
		if err != nil {
			return fmt.Errorf("the link service's log does not read: %v", err)
		}
		for _, line := range strings.Split(log, "\n") {
			if rest, ok := strings.CutPrefix(strings.TrimRight(line, "\r"), regionMarker); ok {
				region = rest
			}
		}
		if region == "" {
			return errors.New("the link service has not reached its relay")
		}
	}
	if n, err := strconv.Atoi(region); err != nil || n < 1 || strconv.Itoa(n) != region {
		return lasting{fmt.Errorf("the link service names no relay region it can keep (%q)", region)}
	}
	if values[link.RegionVar] == "" {
		if err := access.EditEnvFile(".env", map[string]string{link.RegionVar: region}, nil); err != nil {
			return lasting{fmt.Errorf("the relay region could not be written to .env: %v", err)}
		}
	}
	hold := context.WithoutCancel(ctx)
	held, running, err := linkContainer(hold, e, head)
	if err != nil {
		return err
	}
	if running && held != region {
		if _, err := composeRead(hold, e, head, "up", "-d", "--no-deps", "link"); err != nil {
			return lasting{fmt.Errorf("the link service could not be started again on its relay region %s: %v", region, err)}
		}
	}
	return nil
}

// heldRegionFormat is what Docker answers of a container: its state, then
// the one CYFR_LINK_REGION= entry of the environment it was made with, and
// nothing else of that environment, which holds the tunnel key.
const heldRegionFormat = `{{.State.Status}} {{range .Config.Env}}{{if eq (index (split . "=") 0) "` + link.RegionVar + `"}}{{.}}{{end}}{{end}}`

// linkContainer is the relay region the link container was made with, ""
// for none, and whether it runs, in any state but created, exited and dead,
// as the engine reads a container's state; no container is none running.
func linkContainer(ctx context.Context, e stackEngine, head access.Head) (string, bool, error) {
	ids, err := composeRead(ctx, e, head, "ps", "-a", "-q", "link")
	if err != nil {
		return "", false, fmt.Errorf("the link service's container does not read: %v", err)
	}
	id, _, _ := strings.Cut(strings.TrimSpace(ids), "\n")
	if id == "" {
		return "", false, nil
	}
	ctx, cancel := context.WithTimeout(ctx, composeRunTimeout)
	defer cancel()
	res, err := e.Docker().Run(ctx, access.Call{Args: []string{"inspect", "--format", heldRegionFormat, id}, Deadline: composeRunTimeout})
	if err := callFailure(e.Redactor(), res, err); err != nil {
		return "", false, fmt.Errorf("the link service's container does not read: %v", err)
	}
	state, env, _ := strings.Cut(strings.TrimSpace(string(res.Stdout)), " ")
	if state == "" {
		return "", false, nil
	}
	return strings.TrimPrefix(env, regionMarker), access.Container{State: state}.Running(), nil
}

// linkMarker begins the line linkExpr prints: the link the endpoint holds
// (Sanctum.Link.link/0), empty before the link service has sent it.
const (
	linkMarker = "CYFR_LINK_TEXT="
	linkExpr   = `IO.puts("CYFR_LINK_TEXT=" <> (Sanctum.Link.link() || ""))`
)

// endpointLink is the link the running cyfr holds, read through its own
// node: a link with no role, which carries the server's pre-shared key, so
// nothing of the answer is logged.
func endpointLink(ctx context.Context, e stackEngine, head access.Head) (link.Link, error) {
	answer, err := composeRead(ctx, e, head, "exec", "-T", "cyfr", "bin/cyfr", "rpc", linkExpr)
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
// CYFR app, with its QR code: with token, the setup token of a
// CYFR no one is set up on, its setup link, the link with /setup#<token>,
// which is what a person scans to set it up; otherwise the link. With err
// it says the link is not ready yet, why, and where it is printed later.
func sayLink(out io.Writer, l link.Link, err error, token string) {
	if err != nil {
		fmt.Fprintf(out, "The link for the CYFR app is not ready yet (%v); `cyfr access link show` prints it once it is.\n", err)
		return
	}
	line := "To reach this server from the CYFR app, scan this code there or paste this link: "
	if token != "" {
		l.Role, l.Secret = link.Setup, token
		line = "To set up its first person from the CYFR app, scan this code there or paste this setup link: "
	}
	text := l.String()
	fmt.Fprintln(out, line+text)
	if code, err := setup.QRText(text); err == nil {
		fmt.Fprint(out, code)
	}
}
