// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/qr"
	"github.com/tailscale/tailcat"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

// No test waits for a link service: each looks once, unless it sets a
// wait of its own.
func init() { linkWait, linkGrace, linkPoll = 0, 0, time.Millisecond }

// serverLink is a link as a running server's endpoint holds it: a
// self-contained tailcat address naming a new server key, a pre-shared key
// and region 7's relay, on port 4000.
func serverLink(t *testing.T) link.Link {
	t.Helper()
	ci := tailcat.ConnInfo{
		ServerPublic: tailcat.NodePublic{NodePublic: key.NewNode().Public()},
		PresharedKey: tailcat.NewPresharedKey(),
		Region: []*tailcfg.DERPRegion{{RegionID: 7, RegionCode: "7", Nodes: []*tailcfg.DERPNode{
			{Name: "7a", RegionID: 7, HostName: "derp7.example.com"},
		}}},
	}
	l, err := link.ParseLink(link.Link{Port: 4000, Tailcat: ci.Addr()}.String())
	if err != nil {
		t.Fatal(err)
	}
	return l
}

// linkText is what the server's endpoint answers the link read with.
func linkText(l link.Link) string { return linkMarker + l.String() + "\n" }

// linkSaid is what sayLink prints for the link l at a terminal: the line,
// the QR code of the text, then the text.
func linkSaid(t *testing.T, line, text string) string {
	t.Helper()
	code, err := qr.Text(text)
	if err != nil {
		t.Fatal(err)
	}
	return line + "\n" + code + text + "\n"
}

const (
	linkLine   = "CYFR's private link, which the CYFR app opens and no browser does (`cyfr access browser` gives CYFR an address that one does):"
	linkSecret = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
	waitLine   = "Waiting up to a minute for CYFR's private link; Ctrl-C stops the wait, and `cyfr access link show` prints the link later.\n"
	// upRest is what follows the link in the ending of cyfr up in
	// linkScenario, on this machine's own terminal: CYFR's two addresses.
	upRest = "\n  Prism on this computer: " + testPrivate + "/\n  Prism in a browser:     https://cyfr.example.com/\n"
	// lostLink follows the setup link of a first start.
	lostLink = "Should you lose this link, run `cyfr setup-link` to make its setup link.\n"
)

// notReady is what is said of a link that is not ready yet, for why.
func notReady(why string) string {
	return "CYFR's private link is not ready yet (" + why + "). It goes on connecting by itself: `cyfr access link show` prints it once it is ready, and `cyfr access link off` turns it off.\n"
}

// setHere is how a first start with no browser address says its setup link, at
// private, the address on this computer.
func setHere(private, token string) string {
	return "\nOpen " + private + "/setup#" + token + " to set up its first person.\n" + lostLink
}

// linkScenario is the update scenario's home with its link on, the waits for
// the link a test's own: every look at once.
func linkScenario(t *testing.T, extra string) *updateScenario {
	t.Helper()
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(".env", scenarioEnv+"CYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\n"+extra)
	savedWait, savedGrace, savedPoll := linkWait, linkGrace, linkPoll
	t.Cleanup(func() { linkWait, linkGrace, linkPoll = savedWait, savedGrace, savedPoll })
	linkWait, linkGrace, linkPoll = 300*time.Millisecond, 100*time.Millisecond, 10*time.Millisecond
	return s
}

// linkLog gives the scenario's link service, which runs, the log text, none for
// "".
func (s *updateScenario) linkLog(text string) {
	s.t.Helper()
	s.engine.status = access.Status{Containers: []access.Container{{Service: linkService, Name: "p-link-1", State: "running"}}}
	s.answer("container-logs.err", text)
}

// `cyfr access status` says why the link is not connected in the link service's
// own last words, and what turns it off; of one that serves it says nothing.
func TestStatusSaysWhyTheLinkIsNotConnected(t *testing.T) {
	const down = "CYFR's private link is not connected; the link service last said: cannot start: no relay answers. It goes on trying by itself, and `cyfr access link off` turns it off.\n"
	for name, c := range map[string]struct {
		log  string
		down bool
	}{
		"started over and over": {"cyfr-link: 2026/12/27 10:01:00 cannot start: no relay answers\n", true},
		"serving":               {"cyfr-link: 2026/12/27 10:00:00 cannot start: no relay answers\ncyfr-link: 2026/12/27 10:01:00 the control channel is open\n", false},
		"silent":                {"", false},
	} {
		t.Run(name, func(t *testing.T) {
			s := linkScenario(t, "")
			s.linkLog(c.log)
			var out bytes.Buffer
			if err := runAccessStatus(context.Background(), &out); err != nil {
				t.Fatal(err)
			}
			if strings.Contains(out.String(), "not connected") != c.down || c.down && !strings.Contains(out.String(), "  link (p-link-1): running\n"+down) {
				t.Errorf("cyfr access status printed\n%s", out.String())
			}
			if s.engine.locks != 0 {
				t.Error("it took the lock")
			}
		})
	}
}

// headSelection is the compose selection of the working directory's head,
// as the fake engine gives it, with the trailing space a log line has.
func headSelection(t *testing.T, s *updateScenario) string {
	t.Helper()
	head, err := (&fakeEngine{s: s.engine, dir: s.project}).Head()
	if err != nil {
		t.Fatal(err)
	}
	return strings.Join(composePrefixArgs(projectName(s.project), head), " ") + " "
}

// With the link on, `cyfr up` reads the link the endpoint holds under the
// lock, and nothing of the link service itself (it keeps its own relay
// region), and prints it with its QR code, then CYFR's addresses. A first
// start, no one set up, says the setup link for the CYFR app in the link's
// place, after CYFR's addresses, and waits for it as long as a change does; then
// it in a browser, whether the link is ready or not: over SSH with the command
// that brings CYFR's address to the person's own computer, and at its browser
// address where it has one.
func TestUpPrintsTheLink(t *testing.T) {
	const none = "the link service has not given the server its link"
	overSSH(t)
	l := serverLink(t)
	first := "Open https://cyfr.example.com/setup#" + madeToken + " to set up its first person.\n" + lostLink
	here, there := strings.TrimPrefix(setHere(testPrivate, madeToken), "\n"), strings.TrimPrefix(tunnelledTo(testPrivate, madeToken), "\n")
	for _, c := range []struct {
		name          string
		local, remote bool
		later         bool
		ready         bool
		where, rest   string
	}{
		{name: "a first start", ready: true, where: upRest, rest: first},
		{name: "a first start, the link not ready", where: upRest, rest: first},
		{name: "a first start on this computer alone", local: true, ready: true, where: "\n  Prism on this computer: " + testPrivate + "/\n", rest: here},
		{name: "a first start on this computer alone, over SSH", local: true, remote: true, ready: true, rest: there},
		{name: "a first start on this computer alone, over SSH, the link not ready", local: true, remote: true, rest: there},
		{name: "a later start", later: true, ready: true, where: upRest},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := linkScenario(t, "")
			if c.local {
				s.edit(".env", "CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\n"+testLinkLine+scenarioKeys+"CYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\n")
			}
			terminal := !c.local
			askTerminal = func() bool { return terminal }
			stubLauncher(t, true, nil)
			saved := machine.remote
			t.Cleanup(func() { machine.remote = saved })
			machine.remote = func() bool { return c.remote }
			answer, said := linkMarker+"\n", notReady(none)
			if c.ready {
				answer, said = "booting\n"+linkText(l), linkPasted(linkLine, l.String())
				if terminal {
					said = linkSaid(t, linkLine, l.String())
				}
			}
			s.answer("rpc.out", answer)
			if !c.later {
				s.fresh()
			}
			var out bytes.Buffer
			if err := runUp(context.Background(), &out, false); err != nil {
				t.Fatalf("cyfr up: %v", err)
			}
			want := "CYFR is running.\n\n" + said + c.where
			switch {
			case !c.later && c.ready:
				want = "CYFR is running.\n" + c.where + appSetup(l, madeToken) + c.rest
			case !c.later:
				wait := waitLine
				if !terminal {
					wait = strings.Replace(wait, " Ctrl-C stops the wait, and", "", 1)
				}
				want = "CYFR is running.\n" + wait + c.where + "\nCYFR's private link is not ready yet (" + none + "), so there is no setup link for the CYFR app. `cyfr setup-link` makes one once `cyfr access link show` prints the link.\n\nOr, in a browser:\n" + c.rest
			}
			if out.String() != want {
				t.Errorf("cyfr up printed\n%s\nwant\n%s", out.String(), want)
			}
			if c.ready {
				sel := headSelection(t, s)
				want := []string{"ENGINE lock up", "ENGINE resume", "ENGINE check-stack"}
				if !c.later {
					want = append(want, mintCall)
				}
				want = append(want, "ENGINE start up", sel+"up -d", sel+linkReadLine)
				if log := s.log(); !slices.Equal(log, want) {
					t.Errorf("cyfr up ran\n%s\nwant\n%s", strings.Join(log, "\n"), strings.Join(want, "\n"))
				}
			}
			if holder := s.engine.held(); holder != "" {
				t.Errorf("the lock is still held, by %s", holder)
			}
		})
	}
}

// With no terminal the link is printed as a line to paste, with no QR code
// to scan, and the wait of a link turned on names no Ctrl-C: neither is
// anything to anyone who reads the output elsewhere.
func TestUpWithNoTerminalPrintsTheLinkAlone(t *testing.T) {
	s := linkScenario(t, "")
	askTerminal = func() bool { return false }
	stubLauncher(t, true, nil)
	started := "CYFR is running.\n"
	s.answer("rpc.out", linkMarker+"\n")
	var out bytes.Buffer
	if err := runUp(context.Background(), &out, false); err != nil {
		t.Fatalf("cyfr up: %v", err)
	}
	if want := started + "\n" + notReady("the link service has not given the server its link") + upRest; out.String() != want {
		t.Errorf("cyfr up with no terminal and no link printed\n%s\nwant\n%s", out.String(), want)
	}
	l := serverLink(t)
	s.answer("rpc.out", "booting\n"+linkText(l))
	out.Reset()
	if err := runUp(context.Background(), &out, false); err != nil {
		t.Fatalf("cyfr up: %v", err)
	}
	if want := started + "\n" + linkPasted(linkLine, l.String()) + upRest; out.String() != want {
		t.Errorf("cyfr up with no terminal printed\n%s\nwant\n%s", out.String(), want)
	}
	s.answer("rpc.out", linkMarker+"\n")
	turnLinkOff(s)
	out.Reset()
	if err := runLink(context.Background(), "on", true, "", &out); err != nil {
		t.Fatalf("cyfr access link on: %v", err)
	}
	if want := "\nWaiting up to a minute for CYFR's private link; `cyfr access link show` prints the link later.\n" + notReady("the link service has not given the server its link"); !strings.HasSuffix(out.String(), want) {
		t.Errorf("cyfr access link on with no terminal and no link printed\n%s\nwant it to end\n%s", out.String(), want)
	}
}

// turnLinkOff has the scenario's CYFR, which runs, with its link off.
func turnLinkOff(s *updateScenario) {
	s.t.Helper()
	s.edit(".env", scenarioEnv+"CYFR_LINK_SECRET="+linkSecret+"\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
}

// linkPasted is the link as sayLink prints it with no terminal: the line,
// which names no code to scan, and the link, with no QR code.
func linkPasted(line, text string) string {
	return strings.Replace(line, "scan this code or ", "", 1) + "\n" + text + "\n"
}

// A link that is not ready never fails `cyfr up`. A start looks for it a
// few seconds and says nothing of a wait; then it says why the link is not
// ready yet, in the link service's own last words where it serves none, that
// it connects by itself, and what turns it off, and the command exits 0.
func TestUpSaysALinkThatIsNotReady(t *testing.T) {
	const none = "the link service has not given the server its link"
	for _, c := range []struct{ name, rpc, rpcExit, log, why string }{
		{name: "no link yet", rpc: linkMarker + "\n", why: none},
		{name: "a server that does not answer", rpcExit: "1", why: "the server did not answer: exit status 1"},
		{name: "a relay out of reach", rpc: linkMarker + "\n", log: "cyfr-link: 2026/12/27 10:00:00 serving tunnel port 4000 on relay region 7\ncyfr-link: 2026/12/27 10:01:00 cannot start: no relay answers\n",
			why: none + "; the link service last said: cannot start: no relay answers"},
		{name: "a link service that serves", rpc: linkMarker + "\n", log: "cyfr-link: 2026/12/27 10:00:00 cannot start: no relay answers\ncyfr-link: 2026/12/27 10:01:00 serving tunnel port 4000 on relay region 7\n", why: none},
		{name: "lines of no link service's", rpc: linkMarker + "\n", log: "a line\n", why: none},
		{name: "a key in its words", rpc: linkMarker + "\n", log: "cyfr-link: 2026/12/27 10:01:00 refused " + linkSecret + "\n", why: none + "; the link service last said: refused <redacted>"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := linkScenario(t, "")
			askTerminal = func() bool { return true }
			s.answer("rpc.out", c.rpc)
			s.answer("rpc.exit", cmp.Or(c.rpcExit, "0"))
			s.linkLog(c.log)
			var out bytes.Buffer
			if err := runUp(context.Background(), &out, false); err != nil {
				t.Fatalf("cyfr up failed on a link that is not ready: %v", err)
			}
			want := "CYFR is running.\n\n" + notReady(c.why) + upRest
			if out.String() != want {
				t.Errorf("cyfr up printed\n%s\nwant\n%s", out.String(), want)
			}
			if !slices.ContainsFunc(s.log(), func(line string) bool { return strings.HasSuffix(line, linkReadLine) }) {
				t.Errorf("the endpoint was not asked:\n%s", strings.Join(s.log(), "\n"))
			}
			if holder := s.engine.held(); holder != "" {
				t.Errorf("the lock is still held, by %s", holder)
			}
		})
	}
}

// Ctrl-C, which ends the command's context, ends the wait of `cyfr access link
// on` for the link at once, whatever is left of its minute: the wait is said,
// then that the link is not ready because the wait was stopped; the command
// exits 0 with the lock released, the link left on.
func TestTheWaitForTheLinkEndsAtCtrlC(t *testing.T) {
	s := linkScenario(t, "")
	turnLinkOff(s)
	askTerminal = func() bool { return true }
	linkWait = time.Minute
	s.answer("rpc.out", linkMarker+"\n")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	out := &doneAt{at: waitLine, then: cancel}
	began := time.Now()
	if err := runLink(ctx, "on", true, "", out); err != nil {
		t.Fatalf("cyfr access link on stopped in its wait answered %v", err)
	}
	if took := time.Since(began); took > 10*time.Second {
		t.Errorf("the wait ended %v after Ctrl-C's start, not at once", took)
	}
	if want := waitLine + notReady("the wait for it was stopped"); !strings.HasSuffix(out.String(), want) {
		t.Errorf("cyfr access link on printed\n%s\nwant it to end\n%s", out.String(), want)
	}
	if got := envAssignments(".env")["CYFR_LINK"]; got != access.LinkOn {
		t.Errorf("the stopped wait left CYFR_LINK=%q", got)
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// At a terminal, the line that says `cyfr access link on` waits for the link is
// erased once the link is ready, since it no longer says anything true: the
// cursor goes back up the rows the line took at the terminal's width, to
// the start of the first, and the screen is cleared from there; then the
// link is said.
func TestTheWaitForTheLinkIsErasedOnceItIsReady(t *testing.T) {
	s := linkScenario(t, "")
	turnLinkOff(s)
	askTerminal = func() bool { return true }
	s.answer("rpc.out", linkMarker+"\n")
	l := serverLink(t)
	out := &doneAt{at: waitLine, then: func() { s.answer("rpc.out", linkText(l)) }}
	if err := runLink(context.Background(), "on", true, "", out); err != nil {
		t.Fatalf("cyfr access link on: %v", err)
	}
	// The wait's line, 113 characters, takes two rows of a terminal 80
	// wide, the width taken where the output's does not read.
	if want := waitLine + "\x1b[2A\r\x1b[J" + linkSaid(t, linkLine, l.String()); !strings.HasSuffix(out.String(), want) {
		t.Errorf("cyfr access link on printed\n%q\nwant it to end\n%q", out.String(), want)
	}
}

// doneAt is output that calls then once at is written to it, as Ctrl-C
// would end a context once the person reads that line.
type doneAt struct {
	bytes.Buffer
	at   string
	then func()
}

func (c *doneAt) Write(p []byte) (int, error) {
	n, err := c.Buffer.Write(p)
	if strings.Contains(c.String(), c.at) {
		c.then()
	}
	return n, err
}

// `cyfr access link off|on` is a change of the link alone through the
// engine's switch, as `cyfr access browser` makes one: shown first, the
// browser address kept, CYFR_LINK=on written by on and removed by off.
// Once the link is on and CYFR runs it ends on the link; off says the
// application no longer reaches the server.
func TestAccessLinkTurnsOffAndOn(t *testing.T) {
	s := linkScenario(t, "")
	askTerminal = func() bool { return true }
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	const app = "by the CYFR app, through its private link, and "
	reached := "by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine"

	var out bytes.Buffer
	if err := runLink(context.Background(), "off", true, "", &out); err != nil {
		t.Fatalf("cyfr access link off: %v\n%s", err, out.String())
	}
	want := "CYFR will be reached " + reached + ".\n  CYFR's private link: on → off\n" +
		"Done. CYFR is reached " + reached + ".\n" +
		"Nothing reaches this CYFR through its private link any more.\n"
	if out.String() != want {
		t.Errorf("cyfr access link off printed\n%s\nwant\n%s", out.String(), want)
	}
	if _, on := envAssignments(".env")["CYFR_LINK"]; on {
		t.Errorf("off left CYFR_LINK in .env:\n%s", read(t, ".env"))
	}
	domain := access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com"}
	if len(s.engine.switches) != 1 || s.engine.switches[0].Target != (access.Target{Browser: domain.Browser, Domain: domain.Domain, Link: access.LinkOff}) {
		t.Errorf("off switched %+v, want one switch of the link alone", s.engine.switches)
	}

	out.Reset()
	if err := runLink(context.Background(), "on", true, "", &out); err != nil {
		t.Fatalf("cyfr access link on: %v\n%s", err, out.String())
	}
	want = "CYFR will be reached " + app + reached + ".\n  CYFR's private link: off → on\n" +
		"Done. CYFR is reached " + app + reached + ".\n" + linkSaid(t, linkLine, l.String())
	if out.String() != want {
		t.Errorf("cyfr access link on printed\n%s\nwant\n%s", out.String(), want)
	}
	if got := envAssignments(".env")["CYFR_LINK"]; got != access.LinkOn {
		t.Errorf("on left CYFR_LINK=%q", got)
	}
	if len(s.engine.switches) != 2 || s.engine.switches[1].Target.Link != access.LinkOn || s.engine.switches[1].Target.Browser != access.BrowserDomain {
		t.Errorf("on switched %+v", s.engine.switches)
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// `cyfr access link on` over a .env with no control channel key, or one
// not as the first run mints it, is refused before anything stops, with or
// without a terminal, naming the setting and how to set it: nothing is
// switched and .env is left as it was.
func TestAccessLinkOnRefusesAMissingControlKey(t *testing.T) {
	s := linkScenario(t, "")
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	const refused = "CYFR's private link cannot be turned on: CYFR_LINK_SECRET in .env, the link service's key to cyfr's control channel, is not 64 lowercase hexadecimal digits. Nothing was changed. `cyfr up` mints it for a new CYFR; set it with `openssl rand -hex 32`, then run `cyfr access link on` again."
	for _, env := range []string{scenarioEnv, scenarioEnv + "CYFR_LINK_SECRET=" + strings.ToUpper(linkSecret) + "\n"} {
		s.edit(".env", env)
		for _, yes := range []bool{true, false} {
			var out bytes.Buffer
			if err := runLink(context.Background(), "on", yes, "", &out); err == nil || err.Error() != refused || out.Len() != 0 {
				t.Errorf("on with --yes %v answered %v after\n%s", yes, err, out.String())
			}
		}
		if len(s.engine.switches) != 0 || read(t, ".env") != env {
			t.Errorf("a refused link on switched %+v or changed .env", s.engine.switches)
		}
	}
	if slices.ContainsFunc(s.log(), func(line string) bool {
		return strings.HasPrefix(line, "ENGINE stop") || strings.HasPrefix(line, "ENGINE switch")
	}) {
		t.Errorf("a refused link on stopped or switched:\n%s", strings.Join(s.log(), "\n"))
	}
}

// A link that is already as asked is refused, nothing switched; no
// terminal and no --yes shows the change and makes none, before the lock;
// no answered at the terminal changes nothing and is no failure.
func TestAccessLinkChangesNothingUnasked(t *testing.T) {
	s := linkScenario(t, "")
	before := read(t, ".env")
	err := runLink(context.Background(), "on", true, "", &bytes.Buffer{})
	if err == nil || err.Error() != "CYFR's private link is on already. Nothing was changed." {
		t.Errorf("a link on already answered %v", err)
	}
	var shown bytes.Buffer
	locks := s.engine.locks
	err = runLink(context.Background(), "off", false, "", &shown)
	if !errors.Is(err, errNoTerminal) || s.engine.locks != locks || !strings.HasSuffix(shown.String(), "  CYFR's private link: on → off\n") {
		t.Errorf("no terminal answered %v after\n%s", err, shown.String())
	}
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("no\n")
	var declined bytes.Buffer
	if err := runLink(context.Background(), "off", false, "", &declined); err != nil || !strings.HasSuffix(declined.String(), "Make this change? (yes/no) [no]: Nothing changed.\n") {
		t.Errorf("a declined change answered %v:\n%s", err, declined.String())
	}
	if len(s.engine.switches) != 0 || read(t, ".env") != before {
		t.Errorf("an unmade change switched %+v", s.engine.switches)
	}
}

// `cyfr access link show` prints the link the endpoint holds with its QR
// code, read once under the lock, and fails saying so for a link that is off or not ready yet.
func TestAccessLinkShow(t *testing.T) {
	s := linkScenario(t, "")
	askTerminal = func() bool { return true }
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	var out bytes.Buffer
	if err := runLink(context.Background(), "show", false, "", &out); err != nil || out.String() != linkSaid(t, linkLine, l.String()) {
		t.Errorf("show answered %v:\n%s", err, out.String())
	}
	s.answer("rpc.out", linkMarker+"\n")
	err := runLink(context.Background(), "show", false, "", &bytes.Buffer{})
	if err == nil || err.Error() != "CYFR's private link is not ready yet (the link service has not given the server its link). Run `cyfr access link show` again in a minute; `cyfr up` starts CYFR if it is stopped, and `cyfr access link off` turns the link off." {
		t.Errorf("show of a link not ready answered %v", err)
	}
	if n := strings.Count(strings.Join(s.log(), "\n"), linkReadLine); n != 2 {
		t.Errorf("show asked the endpoint %d times over two shows, want once each", n)
	}
	s.edit(".env", scenarioEnv)
	err = runLink(context.Background(), "show", false, "", &bytes.Buffer{})
	if err == nil || !strings.HasPrefix(err.Error(), "CYFR's private link is off") {
		t.Errorf("show of a link that is off answered %v", err)
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// `cyfr access link rotate` mints a new tunnel key, as the first run does, and
// writes both halves to .env under the lock: a new public half, 64
// lowercase hex, beside the key it is the public half of, after what the
// change says of itself (rotateSays), this CYFR having booted with someone
// set up on it. A running CYFR is held
// before the write and started again after it, which closes the hold, and
// the new link is printed; a stopped one is left stopped.
func TestAccessLinkRotateMintsANewKey(t *testing.T) {
	s := linkScenario(t, "CYFR_LINK_KEY=privkey:"+strings.Repeat("1", 64)+",psk:"+strings.Repeat("2", 64)+"\n")
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	oldKey := envAssignments(".env")[link.KeyVar]
	before := read(t, ".env")
	var out bytes.Buffer
	// With no terminal and no --yes the change is shown and not made.
	if err := runLink(context.Background(), "rotate", false, "", &out); !errors.Is(err, errNoTerminal) || read(t, ".env") != before ||
		out.String() != rotateSays {
		t.Errorf("rotate with no terminal answered %v and printed\n%s", err, out.String())
	}
	out.Reset()
	if err := runLink(context.Background(), "rotate", true, "", &out); err != nil {
		t.Fatalf("cyfr access link rotate: %v\n%s", err, out.String())
	}
	env := envAssignments(".env")
	public := env[link.PublicVar]
	if !regexp.MustCompile(`^[0-9a-f]{64}$`).MatchString(public) || public == testLinkPublic {
		t.Fatalf("rotate left CYFR_LINK_PUBLIC %q", public)
	}
	if _, _, err := link.ParseKey(env[link.KeyVar]); err != nil || env[link.KeyVar] == oldKey {
		t.Errorf("rotate left CYFR_LINK_KEY unread (%v) or unchanged", err)
	}
	want := rotateSays + rotateEnds + linkPasted(linkLine, l.String())
	if out.String() != want {
		t.Errorf("rotate printed\n%s\nwant\n%s", out.String(), want)
	}
	log := s.log()
	hold, start := slices.Index(log, "ENGINE hold "+rotateCause), slices.Index(log, "ENGINE start "+rotateCause)
	if hold < 0 || start < hold {
		t.Errorf("rotate did not hold the running stack before its start:\n%s", strings.Join(log, "\n"))
	}

	// A stopped CYFR gets the key in .env and no start.
	s.engine.status = access.Status{}
	mark := len(s.log())
	out.Reset()
	if err := runLink(context.Background(), "rotate", true, "", &out); err != nil {
		t.Fatalf("cyfr access link rotate: %v", err)
	}
	if envAssignments(".env")[link.PublicVar] == public {
		t.Error("a second rotate kept the public half")
	}
	restarted := slices.ContainsFunc(s.log()[mark:], func(line string) bool {
		return strings.HasPrefix(line, "ENGINE hold") || strings.HasPrefix(line, "ENGINE start")
	})
	if restarted || !strings.Contains(out.String(), "CYFR is not running; `cyfr up` starts it and prints the link.\n") {
		t.Errorf("a rotate of a stopped CYFR ran\n%s\nand printed\n%s", strings.Join(s.log()[mark:], "\n"), out.String())
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// `cyfr access status` says whether the link is on, and whom it lets through.
func TestAccessStatusSaysTheLink(t *testing.T) {
	s := newAccessProject(t)
	for _, c := range []struct {
		profiles []string
		says     string
	}{
		{[]string{access.ProfileLink}, "on. Only people who are let in get through."},
		{[]string{}, "off."},
	} {
		head := access.Head{Browser: access.BrowserNone, Host: "localhost", Port: 4000, Profiles: c.profiles}
		s.status = access.Status{Head: head, Words: access.Describe(head, testPrivate)}
		var out bytes.Buffer
		if err := runAccessStatus(context.Background(), &out); err != nil {
			t.Fatal(err)
		}
		if line := "  The CYFR app, by a private link: " + c.says + "\n"; !strings.Contains(out.String(), line) {
			t.Errorf("the status lacks %q:\n%s", line, out.String())
		}
	}
}

const (
	// rotateSays is what a rotate prints before it is made: that the link
	// changes, that whoever comes by the new one is let in anew, and that no
	// address a browser opens changes.
	rotateSays = "This gives CYFR a new tunnel key, and with it a new link, so every installation that reaches it by its link must be given the new link. By it each is a new installation to CYFR, which somebody there has to let in again before it opens. The addresses a browser opens CYFR at stay as they are, " + testPrivate + " on this computer among them.\n"
	// rotateEnds is what it prints once made, before the new link.
	rotateEnds = "Done. CYFR's private link is new: give every installation that reaches it by its link the new link.\n"
)

// The tunnel key names the link and no address: the one CYFR has on this
// computer is the same with another key, and so is what the command says of
// itself. Its show promises no setup link, which CYFR tells once.
func TestARotateIsOfTheLinkAlone(t *testing.T) {
	s := linkScenario(t, "")
	private := func() string {
		t.Helper()
		e, err := openEngine(s.project)
		if err != nil {
			t.Fatal(err)
		}
		words, err := e.Words()
		if err != nil {
			t.Fatal(err)
		}
		return words.Private
	}
	before := private()
	if err := runLink(t.Context(), "rotate", true, "", &strings.Builder{}); err != nil {
		t.Fatal(err)
	}
	if now := private(); now != before || now != testPrivate {
		t.Errorf("a rotate moved CYFR from %s to %s", before, now)
	}
	for _, wrong := range []string{"private address", "signs in again", "stays on the device list", "/setup#"} {
		if strings.Contains(accessLinkCmd.Long, wrong) {
			t.Errorf("cyfr access link says %q of itself", wrong)
		}
	}
	for _, says := range []string{"rotate  gives CYFR a new tunnel key", "has to let in again before it opens"} {
		if !strings.Contains(accessLinkCmd.Long, says) {
			t.Errorf("cyfr access link does not say %q of its rotate", says)
		}
	}
}

// `cyfr access link relay` has the link go through a relay of one's own, once
// that answers, and back through Tailscale's: shown first, in one line of .env,
// a CYFR whose link is on held before it and started after it, and it ends on
// the new link. What is already so, and what is no relay, change nothing.
func TestAccessLinkRelay(t *testing.T) {
	savedLookup, saved := lookupRelay, relayFault
	t.Cleanup(func() { lookupRelay, relayFault = savedLookup, saved })
	at := "192.0.2.7"
	lookupRelay = func(context.Context, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("10.0.0.5"), netip.MustParseAddr(at)}, nil
	}
	var fault error
	var asked []string
	relayFault = func(_ context.Context, relay link.OwnRelay) error {
		asked = append(asked, relay.String())
		return fault
	}
	s := linkScenario(t, "")
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	before := read(t, ".env")
	to := func(relay string, yes bool) (string, error) {
		var out bytes.Buffer
		err := runLinkRelay(t.Context(), relay, yes, "", &out)
		return out.String(), err
	}

	fault = errors.New("no such host")
	for relay, says := range map[string]string{
		"relay.example.com": "relay.example.com does not answer as a relay from this computer (no such host). Nothing was changed.",
		"192.0.2.7":         "192.0.2.7 is not the name of a relay",
		relayOfTailscale:    "goes through Tailscale's relays already. Nothing was changed.",
	} {
		if _, err := to(relay, true); err == nil || !strings.Contains(err.Error(), says) {
			t.Errorf("%s answered %v, want %q", relay, err, says)
		}
	}
	fault = nil
	if out, err := to("relay.example.com", false); !errors.Is(err, errNoTerminal) || !strings.Contains(out, "will go through relay.example.com alone, and asks tailcat.dev and Tailscale for nothing.") {
		t.Errorf("with no terminal it answered %v:\n%s", err, out)
	}
	if read(t, ".env") != before || s.engine.starts != 0 {
		t.Fatalf("nothing was to change, and .env is\n%s", read(t, ".env"))
	}

	out, err := to("RELAY.example.com:443", true)
	if err != nil || !strings.HasSuffix(out, "Done. CYFR's private link goes through relay.example.com: give every installation that reaches it by its link the new link.\n"+linkPasted(linkLine, l.String())) {
		t.Errorf("it answered %v:\n%s", err, out)
	}
	if env := read(t, ".env"); !strings.Contains(env, "\nCYFR_LINK_RELAY=relay.example.com\n") {
		t.Errorf(".env is\n%s", env)
	}
	inOrder(t, s.log(), "ENGINE lock access link relay", "ENGINE hold access link relay", "ENGINE start access link relay")
	if !strings.Contains(ways(), "1. With the CYFR app, by a private link. There is nothing to set up. It goes through your own relay, relay.example.com.\n") || strings.Contains(ways(), "goes through relays that Tailscale") {
		t.Errorf("the question is\n%s", ways())
	}
	if _, err := to("relay.example.com", true); err == nil || !strings.Contains(err.Error(), "goes through relay.example.com already") {
		t.Errorf("the same again answered %v", err)
	}
	// One whose name leads into one's own network alone is given with its address.
	at = "10.0.0.6"
	out, err = to("derp.lan:8443", true)
	if err != nil || !strings.Contains(read(t, ".env"), "\nCYFR_LINK_RELAY=derp.lan:8443@10.0.0.5\n") || !strings.Contains(out, "That relay is at 10.0.0.5, in your own network, and the link says so: the CYFR app reaches it there and nowhere else.") || !strings.Contains(out, "goes through derp.lan:8443: give") {
		t.Errorf("one in one's own network answered %v, with .env\n%s\n%s", err, read(t, ".env"), out)
	}
	if out, err := to(relayOfTailscale, true); err != nil || read(t, ".env") != before || !strings.Contains(out, "one of Tailscale's relays, which see who connects") {
		t.Errorf("back to Tailscale's answered %v, .env as it was: %v\n%s", err, read(t, ".env") == before, out)
	}
	if len(asked) != 4 {
		t.Errorf("asked %q", asked)
	}
}

// With the link off a relay of one's own is written and nothing that runs is
// touched.
func TestARelayForALinkThatIsOffRestartsNothing(t *testing.T) {
	saved := relayFault
	t.Cleanup(func() { relayFault = saved })
	relayFault = func(context.Context, link.OwnRelay) error { return nil }
	savedLookup := lookupRelay
	t.Cleanup(func() { lookupRelay = savedLookup })
	lookupRelay = func(context.Context, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("192.0.2.7")}, nil
	}
	s := linkScenario(t, "")
	turnLinkOff(s)
	var out bytes.Buffer
	if err := runLinkRelay(t.Context(), "relay.example.com", true, "", &out); err != nil || s.engine.starts != 0 || !strings.HasSuffix(out.String(), "The link is off; `cyfr access link on` turns it on and prints it.\n") {
		t.Errorf("it answered %v and started %d times:\n%s", err, s.engine.starts, out.String())
	}
	if env := read(t, ".env"); !strings.Contains(env, "\nCYFR_LINK_RELAY=relay.example.com\n") {
		t.Errorf(".env is\n%s", env)
	}
}

// The address the link is to give is none where the name has a public one, else
// the first in one's own network. A name that leads to this computer alone, or
// to what only its cable leads to, is none of a relay's.
func TestRelayAt(t *testing.T) {
	saved := lookupRelay
	t.Cleanup(func() { lookupRelay = saved })
	for of, want := range map[string]string{
		"192.0.2.7": "invalid IP", "10.0.0.5 2001:db8::7": "invalid IP", "::ffff:10.0.0.5 10.0.0.6": "10.0.0.5", "127.0.0.1 fd00::5": "fd00::5",
		"127.0.0.1": "refused", "169.254.169.254 fe80::1": "refused",
	} {
		lookupRelay = func(context.Context, string) (all []netip.Addr, err error) {
			for _, at := range strings.Fields(of) {
				all = append(all, netip.MustParseAddr(at))
			}
			return all, nil
		}
		if at, err := relayAt(t.Context(), "relay"); (err != nil) != (want == "refused") || err == nil && at.String() != want {
			t.Errorf("%s: %v, %v; want %s", of, at, err, want)
		}
	}
}

// A relay answers where a program asks one whether it is there, by a
// certificate this computer trusts.
func TestRelayFault(t *testing.T) {
	for name, c := range map[string]struct {
		status int
		fault  string
	}{"a relay": {200, ""}, "another site": {404, "it answered 404 Not Found"}} {
		t.Run(name, func(t *testing.T) {
			var path string
			site := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { path = r.URL.Path; w.WriteHeader(c.status) }))
			defer site.Close()
			at, _ := url.Parse(site.URL)
			port, _ := strconv.Atoi(at.Port())
			relay := link.OwnRelay{Host: at.Hostname(), Port: port}
			if err := relayFault(t.Context(), relay); err == nil || !strings.Contains(err.Error(), "certificate") {
				t.Errorf("a certificate nobody trusts answered %v", err)
			}
			saved := http.DefaultClient
			t.Cleanup(func() { http.DefaultClient = saved })
			http.DefaultClient = site.Client()
			err := relayFault(t.Context(), relay)
			if path != "/derp/probe" || (err == nil) != (c.fault == "") || err != nil && err.Error() != c.fault {
				t.Errorf("asked at %q it answered %v, want %q", path, err, c.fault)
			}
		})
	}
}
