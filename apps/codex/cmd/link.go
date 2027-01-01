// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/qr"
	"github.com/spf13/cobra"
	"github.com/tailscale/tailcat"
	"golang.org/x/term"
	"tailscale.com/tailcfg"
)

var accessLinkCmd = &cobra.Command{
	Use:         "link <on|off|show|rotate|relay <relay>|expect [name]>",
	Annotations: map[string]string{startsAnnotation: "yes"},
	Short:       "The private link, by which the CYFR app reaches your CYFR: turn it on or off, print it, make a new one, choose its relay, or expect someone's new computer",
	Long: `The private link is how the CYFR app reaches your CYFR from any network. It goes through a relay: one of Tailscale's, or your own. A relay sees who connects, from where and how much, but never what is sent. Tailscale promises neither the speed of its relays nor that they stay. Only computers that are let in get through. Invited or expected ones can only ask to be let in, and before CYFR is set up only its setup page opens. A browser cannot open the link; 'cyfr access browser' gives CYFR an address for one.

  on      turns the link on and prints it, with its QR code at a terminal
  off     turns it off: nothing reaches this CYFR by its link any longer
` + linkShowHow + linkRotateHow + linkRelayHow + linkExpectHow + `
on, off, rotate and relay show the change and ask; --yes does not ask, and without a terminal and without --yes nothing changes. CYFR is started again if it was running. 'cyfr access --resume' finishes a change that was interrupted. show exits with status 1 if the link is off or not ready yet.`,
	Example: `  cyfr access link show
  cyfr access link off
  cyfr access link rotate --yes
  cyfr access link relay relay.example.com
  cyfr access link expect alice`,
	// The word is refused before CYFR's folder is looked for (enterFolder):
	// cobra checks Args first.
	Args: func(cmd *cobra.Command, args []string) error {
		words := []string{access.LinkOn, access.LinkOff, "show", "rotate", linkRelay, linkExpect}
		if len(args) > 0 && args[0] == linkRelay {
			if len(args) != 2 {
				return errors.New("cyfr access link relay takes one relay: the name of your own, such as relay.example.com, or " + relayOfTailscale + " for Tailscale's")
			}
			return nil
		}
		if len(args) == 2 && args[0] == linkExpect {
			args = args[:1]
		}
		return oneWord("cyfr access link", words, args)
	},
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		if args[0] == linkExpect {
			named := ""
			if len(args) == 2 {
				named = args[1]
			}
			return runLinkExpect(ctx, named, cmd.OutOrStdout())
		}
		yes, _ := cmd.Flags().GetBool("yes")
		again := continued(cmd, args).typed()
		if args[0] == linkRelay {
			return runLinkRelay(ctx, args[1], yes, again, cmd.OutOrStdout())
		}
		return runLink(ctx, args[0], yes, again, cmd.OutOrStdout())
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
var errNoTerminal = errors.New("Nothing changed: there is no terminal to ask at. Run it again at a terminal, or with --yes to make the change without asking")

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
	err = confirmedChange(ctx, "access link "+value, again, id, out, func(e stackEngine) (accessChange, error) {
		if value == access.LinkOff {
			decided, err := decideLinkOff(out)
			if err != nil {
				return accessChange{}, err
			}
			if decided {
				return accessChange{}, errNothingMore
			}
		}
		c, err := linkChange(ctx, e, value)
		if err != nil {
			return accessChange{}, err
		}
		printPreview(out, c.p, false)
		if yes {
			return c, nil
		}
		return c, askConfirmed(ctx, in, out)
	}, linkSwitched(ctx, out))
	if errors.Is(err, errDeclined) || errors.Is(err, errNothingMore) {
		return nil
	}
	return err
}

// errNothingMore ends a change that is made already, and whose head stays as it is.
var errNothingMore = errors.New("nothing more to change")

// decideLinkOff writes down that the private link of the CYFR in the working
// directory, which has never started, stays off, where it is off because nobody has
// decided it yet: a way chosen later would bring it (defaultLink). It answers whether
// it did. The folder is held.
func decideLinkOff(out io.Writer) (bool, error) {
	env, values, err := readEnv()
	if err != nil || !neverBooted() || !access.LinkUndecided(values) {
		return false, err
	}
	if err := env.edit(map[string]string{"CYFR_LINK": access.LinkOff}, nil); err != nil {
		return false, err
	}
	fmt.Fprintln(out, "Done. CYFR's private link stays off when CYFR starts. `cyfr access link on` turns it on.")
	return true, nil
}

// linkSwitched is what a change of the link ends on once made, under its
// lock, after its closing sentence (sayDone), or that the link is on or off where
// Tailscale does not serve CYFR, which the command's failure then says: turned off, that nothing
// reaches this CYFR through it any more; turned on, the link once the server
// holds it (readyLink), at a terminal with its QR code (sayLink), or how to
// start a CYFR that is not running.
func linkSwitched(ctx context.Context, out io.Writer) func(stackEngine, accessChange, bool) {
	return func(e stackEngine, c accessChange, done bool) {
		if done {
			sayDone(ctx, e, c, out)
		} else {
			sayLinkIs(out, c.p.New)
		}
		linkTurned(ctx, e, c.p.New, out)
	}
}

// sayLinkIs says that a change made the private link of the CYFR at head on or off.
func sayLinkIs(out io.Writer, head access.Head) {
	is := "off"
	if head.Link() {
		is = "on"
	}
	fmt.Fprintln(out, "Done. CYFR's private link is "+is+".")
}

// linkTurned says what a change that turned the private link of the CYFR at
// head on or off comes to.
func linkTurned(ctx context.Context, e stackEngine, head access.Head, out io.Writer) {
	if !head.Link() {
		fmt.Fprintln(out, "Nothing reaches this CYFR by its private link any longer.")
		return
	}
	switch runs, err := stackRuns(ctx, e, endpointService); {
	case err != nil:
		fmt.Fprintf(out, "%v. `cyfr access link show` prints the link once it is ready.\n", err)
	case !runs:
		fmt.Fprintln(out, "CYFR is not running. `cyfr up` starts it and prints the link.")
	default:
		l, err := readyLink(ctx, e, head, linkWait, out)
		sayLink(out, l, err)
	}
}

// linkable refuses to turn the private link on with no control channel key in
// .env, which the boot would refuse once the stack had stopped. again is the
// command to run once it has one.
func linkable(again string) error {
	if values, _ := access.ReadEnvValues(".env"); !link.ValidSecret(values[link.SecretVar]) {
		return fmt.Errorf("CYFR's private link cannot be turned on: %s in .env is not 64 lowercase hexadecimal digits. Nothing was changed. Set it to the output of `openssl rand -hex 32`, then run `%s` again.", link.SecretVar, again)
	}
	return nil
}

// linkChange is the change of e's link to value ("on" or "off") alone, its
// browser address kept (access.LinkTarget), worked out as a preview from the head
// .env holds; a link that is value already is refused, and so is one that
// cannot be turned on (linkable).
func linkChange(ctx context.Context, e stackEngine, value string) (accessChange, error) {
	head, err := e.Head()
	if err != nil {
		return accessChange{}, engineFailure(err)
	}
	if head.Link() == (value == access.LinkOn) {
		return accessChange{}, fmt.Errorf("CYFR's private link is %s already. Nothing was changed.", value)
	}
	if value == access.LinkOn {
		if err := linkable("cyfr access link on"); err != nil {
			return accessChange{}, err
		}
	}
	target := access.LinkTarget(value)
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
		return errors.New("CYFR's private link is off. `cyfr access link on` turns it on.")
	}
	l, err := readyLink(ctx, e, head, 0, io.Discard)
	if err != nil {
		return fmt.Errorf("CYFR's private link is not ready yet (%v). Run `cyfr access link show` again in a minute. `cyfr up` starts CYFR if it is stopped, and `cyfr access link off` turns the link off.", err)
	}
	sayLink(out, l, nil)
	return nil
}

// linkExpect is the word of `cyfr access link expect`.
const linkExpect = "expect"

// expectMarker begins the line that cyfrd admin expect answers on.
const expectMarker = "CYFR_EXPECTED="

// expected is that answer: whose computer may ask to come in, by which link, the
// page of the account directory's that hands that out, and until when, or,
// where nobody was named, who is here.
type expected struct {
	Whose string   `json:"whose"`
	Link  string   `json:"link"`
	Page  string   `json:"page"`
	Until string   `json:"until"`
	Here  []string `json:"here"`
}

// askExpected asks the CYFR at head, which runs with its link on, to expect a computer
// of whoever is named, "" for the one person there is.
func askExpected(ctx context.Context, e stackEngine, head access.Head, named string) (expected, error) {
	var is expected
	ask := append([]string{"exec", "-T", endpointService, access.Cyfrd}, access.Ask(linkExpect)...)
	if named != "" {
		ask = append(ask, "--whose", named)
	}
	answer, err := composeRead(ctx, e, head, ask...)
	if err != nil {
		return is, fmt.Errorf("CYFR did not answer (%v), so no computer is expected. `cyfr up` starts CYFR if it is stopped.", err)
	}
	text, err := markedLine(answer, expectMarker)
	if err == nil {
		err = json.Unmarshal([]byte(text), &is)
	}
	if err != nil {
		return is, fmt.Errorf("CYFR's answer could not be read: %v", err)
	}
	return is, nil
}

// nobodysName is a name that no person and no account can have.
const nobodysName = "."

// hasMembers is whether the CYFR at head, which runs with its link on, says that
// somebody is a member of it, its administrator first of all. Asked for a computer of
// nobodysName it expects none, and answers with who is here.
func hasMembers(ctx context.Context, e stackEngine, head access.Head) bool {
	is, err := askExpected(ctx, e, head, nobodysName)
	return err == nil && len(is.Here) > 0
}

// runLinkExpect is `cyfr access link expect [name]`: under the lock, the running
// CYFR has a computer of whoever is named ask to be let in by its link for a
// while, and the link is printed. It lets nobody in.
func runLinkExpect(ctx context.Context, named string, out io.Writer) error {
	e, unlock, _, err := openLocked(ctx, "access link expect", out)
	if err != nil {
		return err
	}
	defer unlock()
	head, err := e.Head()
	if err != nil {
		return engineFailure(err)
	}
	if !head.Link() {
		return errors.New("CYFR's private link is off, so no computer can ask to be let in by it. `cyfr access link on` turns it on.")
	}
	is, err := askExpected(ctx, e, head, named)
	if err != nil {
		return err
	}
	if is.Whose == "" {
		if len(is.Here) == 0 {
			return errors.New("This CYFR has no members yet, so no computer can be expected. `cyfr setup-link` makes the link that sets up its first administrator.")
		}
		says := "Say whose computer it is"
		if named != "" {
			says = "No member, or more than one, is called " + strconv.Quote(named) + ". Say whose computer it is"
		}
		return fmt.Errorf("%s: `cyfr access link expect <name>`. The members are: %s. No computer is expected.", says, strings.Join(is.Here, ", "))
	}
	until, err := time.Parse(time.RFC3339, is.Until)
	if err != nil {
		return fmt.Errorf("CYFR's answer could not be read: %v", err)
	}
	// Who is expected already is so until the time that was said first.
	can := fmt.Sprintf("Until %s a computer of %s's can ask to be let in by CYFR's private link", until.Local().Format(time.TimeOnly), is.Whose)
	again := []string{"access", "link", linkExpect}
	if named != "" {
		again = append(again, named)
	}
	if _, err := link.ParseLink(is.Link); err != nil || is.Page == "" {
		return fmt.Errorf("CYFR's private link is not ready yet. Run `%s` again in a minute. %s.", commandSaid(again), can)
	}
	if !time.Now().Before(until) {
		can += ". By this computer's clock that time is over: run `" + commandSaid(again) + "` again"
	}
	fmt.Fprintf(out, "%s. This lets nobody in: %s does that on that computer, with their passkey. Have them open this there, or add CYFR with it in the app:\n", can, is.Whose)
	sayText(out, is.Page)
	return nil
}

// toldMarker begins the line that cyfrd admin link-moves answers on.
const toldMarker = "CYFR_LINK_TOLD="

// tellMoved has the running CYFR at head tell its devices that its tunnel is
// about to be at to, and answers how many say that they have that. The address goes by
// standard input: it carries the pre-shared key, and a process list shows
// arguments.
func tellMoved(ctx context.Context, e stackEngine, head access.Head, to tailcat.Addr) (linkTold, error) {
	var told linkTold
	ctx, cancel := context.WithTimeout(ctx, composeRunTimeout)
	defer cancel()
	ask := append([]string{"exec", "-T", endpointService, access.Cyfrd}, access.Ask("link-moves")...)
	args, err := e.ComposeArgs(ctx, head, ask...)
	if err != nil {
		return told, err
	}
	res, err := e.Docker().Run(ctx, access.Call{Args: args, Deadline: composeRunTimeout, Stdin: strings.NewReader(string(to) + "\n")})
	if err := callFailure(e.Redactor(), res, err); err != nil {
		return told, err
	}
	text, err := markedLine(string(res.Stdout), toldMarker)
	if err != nil {
		return told, err
	}
	return told, json.Unmarshal([]byte(text), &told)
}

// The causes of the two changes of what the link is, as the hold each takes
// names it and the receipt recovery writes for it.
const (
	rotateCause = "access link rotate"
	relayCause  = "access link relay"
)

// linkEdit is a change of what the private link is, which .env has and a start
// reads: another tunnel key, or another relay.
type linkEdit struct {
	cause string
	// shown is the change before it is made, of the CYFR whose address on this
	// computer is private.
	shown func(private string) string
	// what is the thing that is new, as the failures say it.
	what    string
	set     map[string]string
	removed []string
	// linkAlone is a change the link service alone reads, so that with the
	// link off nothing that runs is touched.
	linkAlone bool
	// moved is where the tunnel is once CYFR has started with the change, which
	// its devices are told before.
	moved func(ctx context.Context, e stackEngine, head access.Head, old link.Link) (tailcat.Addr, error)
	done  string
	// from reads what the change is made from, the settings .env holds under the
	// lock: it refuses one that changes nothing, and answers the command that
	// gives the link that was before again, "" where none does. nil is a change
	// that asks for nothing of them.
	from func(values map[string]string) (back string, err error)
}

// runLinkRotate is `cyfr access link rotate`: a new tunnel key, minted as
// the first run (cyfr up) mints one (link.Mint).
func runLinkRotate(ctx context.Context, yes bool, again string, out io.Writer) error {
	key, err := link.Mint()
	if err != nil {
		return fmt.Errorf("generate %s: %w", link.KeyVar, err)
	}
	return editLink(ctx, linkEdit{
		cause: rotateCause, shown: rotateShown, what: "tunnel key",
		set: map[string]string{link.KeyVar: key},
		moved: func(_ context.Context, _ stackEngine, _ access.Head, old link.Link) (tailcat.Addr, error) {
			return old.Moved(key)
		},
		done: "Done. CYFR's private link is new.",
	}, yes, again, out)
}

// linkRelay is the word of `cyfr access link relay`.
const linkRelay = "relay"

// relayOfTailscale is the word by which `cyfr access link relay` takes
// Tailscale's relays again.
const relayOfTailscale = "tailscale"

// runLinkRelay is `cyfr access link relay <relay>`: the link through a relay of
// the operator's own, which has to answer first (relayFault), or through
// Tailscale's again. The link names its relay, so it is another link either way,
// which CYFR's devices are told as they are of a new key.
func runLinkRelay(ctx context.Context, to string, yes bool, again string, out io.Writer) error {
	edit := linkEdit{cause: relayCause, what: "relay", linkAlone: true}
	if to == relayOfTailscale {
		edit.from = relayFrom("", "Tailscale's relays")
		edit.removed = []string{link.RelayVar}
		edit.shown = func(string) string {
			return relayShown("one of Tailscale's relays, which see who connects and from where, but never what")
		}
		edit.moved = func(ctx context.Context, e stackEngine, head access.Head, old link.Link) (tailcat.Addr, error) {
			region, err := keptRegion(ctx, e, head)
			if err != nil {
				return "", err
			}
			return old.Through(region)
		}
		edit.done = "Done. CYFR's private link goes through Tailscale's relays."
		return editLink(ctx, edit, yes, again, out)
	}
	relay, ok := link.ParseRelay(strings.ToLower(to))
	if !ok {
		return fmt.Errorf("%s is not %s. Nothing was changed.", to, link.RelayRule)
	}
	if !relay.At.IsValid() {
		at, err := relayAt(ctx, relay.Host)
		if err != nil {
			return fmt.Errorf("%s was not found from this computer (%v). Nothing was changed.", relay.Host, err)
		}
		relay.At = at
	}
	if fault := relayFault(ctx, relay); fault != nil {
		return fmt.Errorf("%s does not answer as a relay from this computer (%v). Nothing was changed. It has to run Tailscale's derper, with a certificate that computers trust.", relay.Name(), fault)
	}
	edit.from = relayFrom(relay.String(), relay.Name())
	edit.set = map[string]string{link.RelayVar: relay.String()}
	edit.shown = func(string) string {
		through := relay.Name() + " only, and CYFR asks tailcat.dev and Tailscale for nothing"
		if link.IsPrivate(relay.At) {
			through += ". That relay is at " + relay.At.String() + ", in your own network, and the link says so: the CYFR app reaches CYFR only from there"
		}
		return relayShown(through)
	}
	edit.moved = func(_ context.Context, _ stackEngine, _ access.Head, old link.Link) (tailcat.Addr, error) {
		return old.Through(relay.Region())
	}
	edit.done = "Done. CYFR's private link goes through " + relay.Name() + "."
	return editLink(ctx, edit, yes, again, out)
}

// relayFrom is a change of the relay to the one that .env is to name as to, ""
// for Tailscale's, called name, from the one it names then (linkEdit.from). One
// that is no relay's name is given back by no command.
func relayFrom(to, name string) func(map[string]string) (string, error) {
	return func(values map[string]string) (string, error) {
		had := strings.TrimSpace(values[link.RelayVar])
		if had == to {
			return "", fmt.Errorf("CYFR's private link goes through %s already. Nothing was changed.", name)
		}
		if _, reads := link.ParseRelay(had); had != "" && !reads {
			return "", nil
		}
		return "cyfr access link relay " + cmp.Or(had, relayOfTailscale), nil
	}
}

// relayShown is what a link through other relays changes, which are through.
func relayShown(through string) string {
	return "CYFR's private link will go through " + through + ".\nThe link names its relay, so you get a new link, and the old one stops working. " + toldOfNew
}

// relayAt is the address the link is to give beside the name host of a relay:
// its first private one, where the name leads the CYFR app to none (link.MayName),
// and none where it does lead there.
func relayAt(ctx context.Context, host string) (netip.Addr, error) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	all, err := lookupRelay(ctx, host)
	if err != nil {
		return netip.Addr{}, err
	}
	var own netip.Addr
	for _, at := range all {
		switch at = at.Unmap(); {
		case link.MayName(at):
			return netip.Addr{}, nil
		case !own.IsValid() && link.IsPrivate(at) && link.MayLead(at):
			own = at
		}
	}
	if !own.IsValid() {
		return own, errors.New("its name leads to no address that the CYFR app can use")
	}
	return own, nil
}

// lookupRelay finds the addresses of a name as this machine does; tests stand
// in for it.
var lookupRelay = func(ctx context.Context, host string) ([]netip.Addr, error) {
	return net.DefaultResolver.LookupNetIP(ctx, "ip", host)
}

// relayFault is why relay, asked from this machine, does not answer as a relay;
// nil where it does. A relay refuses whoever asks for its service and takes it up
// by no upgrade, in words of its own. A site that answers every path, or leads
// elsewhere, as to where one signs in, is none. Tests stand in for it.
var relayFault = func(ctx context.Context, relay link.OwnRelay) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	asked, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+relay.Name()+"/derp", nil)
	if err != nil {
		return err
	}
	client := &http.Client{Transport: relayTransport, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	if relay.At.IsValid() {
		// At its own address, past any proxy.
		by := &http.Transport{DisableKeepAlives: true}
		by.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
			return new(net.Dialer).DialContext(ctx, network, netip.AddrPortFrom(relay.At, uint16(relay.Port)).String())
		}
		client.Transport = by
	}
	answer, err := client.Do(asked)
	if err != nil {
		var of *url.Error
		if errors.As(err, &of) {
			err = of.Err
		}
		return err
	}
	defer answer.Body.Close()
	said, err := io.ReadAll(io.LimitReader(answer.Body, 4096))
	if err != nil {
		return err
	}
	if answer.StatusCode != http.StatusUpgradeRequired || !strings.Contains(string(said), "DERP requires connection upgrade") {
		return fmt.Errorf("it answered %s, which is not a valid relay response", answer.Status)
	}
	return nil
}

// relayTransport is how relayFault asks a relay that is found by its name.
var relayTransport = http.DefaultTransport

// keptRegion is the relay region of Tailscale's that the link service of the
// CYFR at head goes back to, which it alone knows (cyfr-link region): asked of a
// container of its own, since the one that runs may be out of reach of its
// relay and start over and over.
func keptRegion(ctx context.Context, e stackEngine, head access.Head) (*tailcfg.DERPRegion, error) {
	answer, err := composeRead(ctx, e, head, "run", "--rm", "--no-deps", "-T", linkService, link.RegionWord)
	if err != nil {
		return nil, err
	}
	text, err := markedLine(answer, link.RegionMarker)
	if err != nil {
		return nil, err
	}
	if text == "" {
		return nil, errors.New("it was on none of Tailscale's relays before, and chooses one as it starts")
	}
	region := new(tailcfg.DERPRegion)
	return region, json.Unmarshal([]byte(text), region)
}

// tellEdit has the running CYFR at head tell its devices where its tunnel is
// once it starts with edit.
func tellEdit(ctx context.Context, e stackEngine, head access.Head, edit linkEdit) (linkTold, error) {
	old, err := endpointLink(ctx, e, head)
	if err != nil {
		return linkTold{}, err
	}
	to, err := edit.moved(ctx, e, head, old)
	if err != nil {
		return linkTold{}, err
	}
	return tellMoved(ctx, e, head, to)
}

// editLink makes the change edit: shown, and once confirmed written to .env
// under the lock through the engine's editor, in one write, where nobody saved it
// since it was read for what is shown. A stack that runs
// what reads it is held before the write (Hold), tells its devices the new link
// after it and is started again, which recreates that; a change interrupted
// between the two leaves that start to the next command's recovery. It ends on
// the new link once the link is on and CYFR runs.
func editLink(ctx context.Context, edit linkEdit, yes bool, again string, out io.Writer) error {
	var env folderFile
	back := ""
	change := func(e stackEngine) (access.Head, error) {
		head, err := e.Head()
		if err != nil {
			return head, engineFailure(err)
		}
		var values map[string]string
		if env, values, err = readEnv(); err != nil {
			return head, err
		}
		if edit.from != nil {
			if back, err = edit.from(values); err != nil {
				return head, err
			}
		}
		words, err := e.Words()
		if err != nil {
			return head, engineFailure(err)
		}
		fmt.Fprintln(out, edit.shown(words.Private))
		return head, nil
	}
	if !yes && !askTerminal() {
		e, err := openEngine(".")
		if err != nil {
			return engineFailure(err)
		}
		if _, err := change(e); err != nil {
			return err
		}
		return errNoTerminal
	}
	if err := ensureAppArmor(ctx, out, again); err != nil {
		return err
	}
	e, unlock, receipts, err := openLocked(ctx, edit.cause, out)
	if err != nil {
		return err
	}
	defer unlock()
	if err := refuseUnfinished(receipts); err != nil {
		return err
	}
	head, err := change(e)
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
	if saved := savedSince(env); len(saved) > 0 {
		return errors.New(".env was saved while the question was open. Nothing was changed. Run the command again")
	}
	if err := e.Take(ctx); err != nil {
		return engineFailure(err)
	}
	// Taking the project writes its name where .env has none.
	if env, _, err = readEnv(); err != nil {
		return err
	}
	// With the link off nothing that runs reads a change that the link service
	// alone does. Whether CYFR runs is what tells whether the former link is led
	// nowhere, so a Docker that does not say has nothing written.
	running := false
	if head.Link() || !edit.linkAlone {
		if running, err = stackRuns(ctx, e, endpointService, linkService); err != nil {
			return fmt.Errorf("%w. Nothing was changed. Once `docker ps` answers, run the command again.", err)
		}
	}
	if running {
		if err := e.Hold(edit.cause); err != nil {
			return fmt.Errorf("cyfr %s could not note that it starts CYFR again (%v). Nothing was changed.", edit.cause, engineFailure(err))
		}
	}
	// One that is in .env is made, also where the disk did not confirm it: a start
	// reads it there, and it leads the former link nowhere.
	written, unsure := env.edit(edit.set, edit.removed), ""
	if disk := (unkept{}); errors.As(written, &disk) {
		unsure = fmt.Sprintf("\nThe disk did not confirm that it keeps the new %s (%v). If this computer loses its power now, CYFR may have its former link again: `cyfr access link show` prints the one it has.", edit.what, disk.why)
		written = nil
	}
	unknown := errors.As(written, new(unclear))
	if !running {
		switch {
		case unknown:
			return fmt.Errorf("CYFR's new %s: %w. %s", edit.what, written, linkAgain)
		case written != nil:
			return fmt.Errorf("The new %s could not be written to .env (%v). Nothing was changed.", edit.what, written)
		case !head.Link():
			fmt.Fprintln(out, edit.done+linkOffToldNone+unsure)
		default:
			fmt.Fprintln(out, edit.done+" CYFR is not running, so no computer was told. Open the new link in the CYFR app on each one that uses it. `cyfr up` starts CYFR and prints the link."+unsure)
		}
		return nil
	}
	// Whoever is connected hears of the new link before the old one ends, and not
	// before the key it is of is kept: a link that nothing leads to would be all
	// they have. What keeps them from it keeps nobody from a new key: the old one
	// may be in somebody else's hands.
	var says string
	if written == nil && head.Link() {
		told, err := tellEdit(ctx, e, head, edit)
		if says = told.says(head.PublicURL); err != nil {
			says = fmt.Sprintf("No computer could be told the new link (%v). Open it in the CYFR app on each one that uses it.", err)
		}
	}
	// The start closes the hold whatever it answers.
	started := answerFailure(e.Start(context.WithoutCancel(ctx), edit.cause))
	local := startedLocally{}
	switch {
	case unknown:
		again := "CYFR was started again"
		if started != nil {
			again = fmt.Sprintf("CYFR did not start again (%v). `cyfr up` starts it", started)
		}
		return fmt.Errorf("CYFR's new %s: %w. %s. %s", edit.what, written, again, linkAgain)
	case written != nil && started != nil:
		return fmt.Errorf("The new %s could not be written to .env (%v), so nothing was changed, but CYFR did not start again (%v). `cyfr up` starts it.", edit.what, written, started)
	case written != nil:
		return fmt.Errorf("The new %s could not be written to .env (%v), so nothing was changed. CYFR was started again as it was.", edit.what, written)
	case started != nil && !errors.As(started, &local):
		// The computers were told already, and no later command knows which.
		if says != "" {
			says += "\nThe new link leads to CYFR once CYFR runs."
		}
		if now := strings.TrimPrefix(says+unsure, "\n"); now != "" {
			fmt.Fprintln(out, now)
		}
		return fmt.Errorf("CYFR has its new %s in .env, but it did not start again (%v). `cyfr up` starts it with the new one.", edit.what, started)
	}
	if !head.Link() {
		fmt.Fprintln(out, edit.done+linkOffToldNone+unsure)
		return started
	}
	fmt.Fprintln(out, edit.done+"\n"+says+unsure)
	l, err := readyLink(ctx, e, head, linkWait, out)
	sayLink(out, l, err)
	if err != nil && back != "" {
		fmt.Fprintf(out, "`%s` gives CYFR the link it had before.\n", back)
	}
	return started
}

// linkOffToldNone is what a new link of a CYFR comes to whose link is off.
const linkOffToldNone = " The link is off, so no computer was told. `cyfr access link on` turns it on and prints it. Then open it in the CYFR app on each computer that uses it."

// linkAgain is what follows for the computers where the link may be another
// than the one they have, and cyfr cannot say which of them have it.
const linkAgain = "If a computer can no longer reach CYFR, open the link in the CYFR app there again. `cyfr access link show` prints it once CYFR runs."

// stackRuns reports whether one of services runs, as the engine's status
// reads Docker. Where Docker does not say, that is the error.
func stackRuns(ctx context.Context, e stackEngine, services ...string) (bool, error) {
	st, err := e.Status(ctx)
	if err == nil {
		err = st.Unobserved
	}
	if err != nil {
		return false, fmt.Errorf("Docker could not say whether CYFR runs (%w)", engineFailure(err))
	}
	return slices.ContainsFunc(st.Containers, func(c access.Container) bool {
		return slices.Contains(services, c.Service) && c.Running()
	}), nil
}

// linkWait bounds how long a change of the link waits for the link service to
// serve and for the server's endpoint to hold its link (readyLink), the
// minute its line says; linkGrace is how long a start looks for it, which one
// that connects as it should takes; linkPoll is how often each looks again.
// Variables so a test waits less.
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
					err = fmt.Errorf("%w; its service last said: %s", err, said)
				}
			}
			return link.Link{}, err
		}
		if said == "" {
			// Ctrl-C is a terminal's key: with no terminal it is not named.
			stop := ""
			if askTerminal() {
				stop = " Ctrl-C stops waiting, and"
			}
			said = "Waiting up to a minute for CYFR's private link;" + stop + " `cyfr access link show` prints the link later."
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

// linkSays is why the link service among containers serves no link, by what it
// last logged of how it stands (link.Down), which Docker keeps through its
// restarts: "" for one that serves, for none there, and where neither its log
// nor Docker says.
func linkSays(ctx context.Context, e stackEngine, containers []access.Container) string {
	at := slices.IndexFunc(containers, func(c access.Container) bool { return c.Service == linkService })
	if at < 0 {
		return ""
	}
	ctx, cancel := context.WithTimeout(ctx, linkLogTimeout)
	defer cancel()
	res, err := e.Docker().Run(ctx, access.Call{Args: []string{"logs", "--tail", "200", containers[at].Name}, Deadline: linkLogTimeout})
	if err != nil || res.ExitCode != 0 {
		return ""
	}
	var lines []string
	for _, line := range linkLogLine.FindAllStringSubmatch(string(res.Stdout)+"\n"+string(res.Stderr), -1) {
		lines = append(lines, line[1])
	}
	return e.Redactor().Text(link.Down(lines))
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
var errWaitStopped = errors.New("waiting for it was stopped")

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
		return link.Link{}, fmt.Errorf("CYFR did not answer: %v", err)
	}
	text, err := markedLine(answer, linkMarker)
	switch {
	case err != nil:
		return link.Link{}, fmt.Errorf("CYFR's answer could not be read: %v", err)
	case text == "":
		return link.Link{}, errors.New("it is not connected yet")
	}
	l, err := link.ParseLink(text)
	if err == nil && l.Role != link.Reach {
		err = errors.New("it is a setup link or an invitation")
	}
	if err != nil {
		return link.Link{}, lasting{fmt.Errorf("CYFR's link could not be read: %v", err)}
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

// sayLink prints the link l, as readyLink answered it with err: a line that
// says no browser opens it and what gives an address one does, at a terminal
// its QR code (askTerminal), which no one scans from anywhere else, then the
// link on a line of its own. With err it says the link is not ready yet, why,
// that it connects by itself, where it is printed later and what turns it off.
func sayLink(out io.Writer, l link.Link, err error) {
	if err != nil {
		fmt.Fprintf(out, "CYFR's private link is not ready yet (%v). It keeps trying by itself. `cyfr access link show` prints it once it is ready, and `cyfr access link off` turns it off.\n", err)
		return
	}
	fmt.Fprintln(out, "CYFR's private link, for the CYFR app. A browser cannot open it; `cyfr access browser` gives CYFR an address for one:")
	sayText(out, l.String())
}

// sayText prints text on a line of its own, at a terminal its QR code before it.
func sayText(out io.Writer, text string) {
	code := ""
	if askTerminal() {
		// A text no code holds is printed alone.
		code, _ = qr.Text(text)
	}
	fmt.Fprint(out, code+text+"\n")
}
