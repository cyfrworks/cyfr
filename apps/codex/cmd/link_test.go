// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/qr"
	"github.com/tailscale/tailcat"
	"go4.org/mem"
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
	minted, err := link.Mint()
	if err != nil {
		t.Fatal(err)
	}
	return linkOf(t, minted)
}

// shutLink is a link that nobody ever gets in by (link.IsShut).
func shutLink(t *testing.T) link.Link {
	return linkOf(t, "privkey:e83b208c1facde41ee059849857febbf3440473641017dc8cb52480a25d29d59,psk:"+strings.Repeat("7", 64))
}

// linkOf is the link of a server whose tunnel key is keyText's.
func linkOf(t *testing.T, keyText string) link.Link {
	t.Helper()
	private, psk, err := link.ParseKey(keyText)
	if err != nil {
		t.Fatal(err)
	}
	ci := tailcat.ConnInfo{
		ServerPublic: tailcat.NodePublic{NodePublic: key.NodePrivateFromRaw32(mem.B(private[:])).Public()},
		PresharedKey: psk,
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
	linkLine   = "CYFR's private link, for the CYFR app. A browser cannot open it; `cyfr access browser` gives CYFR an address for one:"
	linkSecret = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
	waitLine   = "Waiting up to a minute for CYFR's private link; Ctrl-C stops waiting, and `cyfr access link show` prints the link later.\n"
	// upRest is what follows the link in the ending of cyfr up in
	// linkScenario, on this machine's own terminal: CYFR's two addresses.
	upRest = "\n  Open on this computer: " + testPrivate + "/\n  Open in a browser:     https://cyfr.example.com/\n"
	// lostLink follows the setup link of a first start, and onceSetUp comes before
	// CYFR's addresses after it.
	lostLink  = "\nThe setup link works once, wherever it is opened. If you lose it, run `cyfr setup-link` to make a new one.\n"
	onceSetUp = "\nOnce CYFR is set up:"
)

// notReady is what is said of a link that is not ready yet, for why.
func notReady(why string) string {
	return "CYFR's private link is not ready yet (" + why + "). It keeps trying by itself. `cyfr access link show` prints it once it is ready, and `cyfr access link off` turns it off.\n"
}

// setHere is how a first start with no browser address says its setup link, at
// private, the address on this computer.
func setHere(private, token string) string {
	return "\nOpen " + private + "/setup#" + token + " to set up its first administrator.\n" + lostLink
}

// thenHere is what follows the setup link of a first start of a CYFR at private, its
// address on this computer alone.
func thenHere(private string) string {
	return onceSetUp + "\n  Open on this computer: " + private + "/\n"
}

// linkScenario is the update scenario's home with its link on, the waits for
// the link a test's own: every look at once.
func linkScenario(t *testing.T, extra string) *updateScenario {
	t.Helper()
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(".env", scenarioEnv+appArmorEnv+"="+apparmor.ProfileName+"\nCYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\n"+extra)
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
	const down = "CYFR's private link is not connected. Its service last said: cannot start: no relay answers. It keeps trying by itself. `cyfr access link off` turns it off.\n"
	for name, c := range map[string]struct {
		log  string
		down bool
	}{
		"started over and over":  {"cyfr-link: 2026/12/27 10:01:00 cannot start: no relay answers\n", true},
		"serving":                {"cyfr-link: 2026/12/27 10:00:00 cannot start: no relay answers\ncyfr-link: 2026/12/27 10:01:00 the control channel is open\n", false},
		"silent":                 {"", false},
		"one request failed":     {"cyfr-link: 2026/12/27 10:00:00 the control channel is open\ncyfr-link: 2026/12/27 10:01:00 a peer's request was not answered: context canceled\n", false},
		"a request failed since": {"cyfr-link: 2026/12/27 10:01:00 cannot start: no relay answers\ncyfr-link: 2026/12/27 10:01:01 a peer's request was not answered: context canceled\n", true},
		"requests alone":         {"cyfr-link: 2026/12/27 10:01:00 a peer's request was not answered: context canceled\n", false},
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
// place, and waits for it as long as a change does, and then CYFR's addresses. The way
// that was chosen comes first: a browser at CYFR's address where it has one, or the app,
// and a browser on this computer where that has no link yet, over SSH with the command
// that brings that address to the person's own computer.
func TestUpPrintsTheLink(t *testing.T) {
	const none = "it is not connected yet"
	overSSH(t)
	l := serverLink(t)
	first := strings.TrimPrefix(hereAnd(testPrivate, "https://cyfr.example.com", madeToken, ""), "\n")
	here, there := strings.TrimPrefix(setHere(testPrivate, madeToken), "\n"), strings.TrimPrefix(tunnelledTo(testPrivate, madeToken), "\n")
	for _, c := range []struct {
		name          string
		local, remote bool
		later         bool
		ready         bool
		where, rest   string
	}{
		{name: "a first start", ready: true, where: onceSetUp + upRest, rest: first},
		{name: "a first start, the link not ready", where: onceSetUp + upRest, rest: first},
		{name: "a first start on this computer alone", local: true, ready: true, where: thenHere(testPrivate), rest: here},
		{name: "a first start on this computer alone, over SSH", local: true, remote: true, ready: true, rest: there},
		{name: "a first start on this computer alone, over SSH, the link not ready", local: true, remote: true, rest: there},
		{name: "a later start", later: true, ready: true, where: upRest},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := linkScenario(t, "")
			if c.local {
				s.edit(".env", "CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\n"+testHomeLine+scenarioKeys+appArmorEnv+"="+apparmor.ProfileName+"\nCYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\n")
			}
			terminal := !c.local
			atTerminal(terminal)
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
				want = "CYFR is running.\n\n" + strings.TrimSuffix(c.rest, lostLink) + appAfter(l, madeToken) + lostLink + c.where
				if c.local {
					want = "CYFR is running.\n" + appSetup(l, madeToken) + c.rest + c.where
				}
			case !c.later:
				wait := waitLine
				if !terminal {
					wait = strings.Replace(wait, " Ctrl-C stops waiting, and", "", 1)
				}
				want = "CYFR is running.\n" + wait + "\n" + strings.TrimSuffix(c.rest, lostLink) + "\nCYFR's private link is not ready yet (" + none + "), so there is no setup link for the CYFR app. Once `cyfr access link show` prints the link, `cyfr setup-link` makes one.\n" + throughTailscale + "\n" + lostLink + c.where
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

// A CYFR whose tailnet cannot serve it yet runs on this computer alone, and the
// private link leads to it all the same. So each start, and `cyfr setup-link`,
// says the link where it is on, as it does of any other CYFR; the
// start keeps its own sentence and exit status.
func TestTheLinkOfACYFRWhoseTailnetIsNotReadyIsSaid(t *testing.T) {
	const tailnet = "CYFR_BROWSER=tailnet\nCYFR_HOST=cyfr.tail1234.ts.net\nCYFR_PUBLIC_URL=https://cyfr.tail1234.ts.net\nCYFR_TAILNET_NODE_ID=nTESTNODE1CNTRL\nCYFR_PORT=4000\n"
	refusal := access.Refuse("tailnet_https_off", unservedHTTPSOff()).Message()
	l := serverLink(t)
	here := strings.TrimSuffix(setHere(testPrivate, madeToken), lostLink) + hereAlone
	up := func(out *bytes.Buffer) error { return runUp(t.Context(), out, false) }
	for name, c := range map[string]struct {
		first bool
		run   func(out *bytes.Buffer) error
		want  string
	}{
		"a first start":   {true, up, here + appAfter(l, madeToken) + lostLink},
		"a later start":   {false, up, "\n" + linkPasted(linkLine, l.String())},
		"cyfr setup-link": {false, func(out *bytes.Buffer) error { return runSetupLink(t.Context(), true, out) }, "\nOpen " + testPrivate + "/setup#" + madeToken + " to become an administrator of this CYFR.\n" + hereAlone + setupAgain(l, madeToken)},
	} {
		t.Run(name, func(t *testing.T) {
			s := linkScenario(t, "")
			s.edit(".env", tailnet+testHomeLine+scenarioKeys+appArmorEnv+"="+apparmor.ProfileName+"\nCYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\n")
			s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfrd-1", State: "running"}}}
			s.engine.startReceipt = startedLocalFor("start", "tailnet_https_off", unservedHTTPSOff())
			s.answer("setup-link.out", "http://localhost/setup#"+madeToken+"\n")
			s.answer("rpc.out", linkText(l))
			atTerminal(false)
			saved := machine.remote
			t.Cleanup(func() { machine.remote = saved })
			machine.remote = func() bool { return false }
			if c.first {
				s.fresh()
			}
			var out bytes.Buffer
			err := c.run(&out)
			if err == nil || err.Error() != refusal || ExitStatus(err) != exitStartedLocally {
				t.Errorf("it answered %v (exit %d), want the start's own refusal and exit 3", err, ExitStatus(err))
			}
			if !strings.HasSuffix("\n"+out.String(), c.want) {
				t.Errorf("it printed\n%s\nwant it to end\n%s", out.String(), c.want)
			}
		})
	}
}

// With no terminal the link is printed as a line to paste, with no QR code
// to scan, and the wait of a link turned on names no Ctrl-C: neither is
// anything to anyone who reads the output elsewhere.
func TestUpWithNoTerminalPrintsTheLinkAlone(t *testing.T) {
	s := linkScenario(t, "")
	atTerminal(false)
	stubLauncher(t, true, nil)
	started := "CYFR is running.\n"
	s.answer("rpc.out", linkMarker+"\n")
	var out bytes.Buffer
	if err := runUp(context.Background(), &out, false); err != nil {
		t.Fatalf("cyfr up: %v", err)
	}
	if want := started + "\n" + notReady("it is not connected yet") + upRest; out.String() != want {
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
	if want := "\nWaiting up to a minute for CYFR's private link; `cyfr access link show` prints the link later.\n" + notReady("it is not connected yet"); !strings.HasSuffix(out.String(), want) {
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
	const none = "it is not connected yet"
	for _, c := range []struct{ name, rpc, rpcExit, log, why string }{
		{name: "no link yet", rpc: linkMarker + "\n", why: none},
		{name: "a server that does not answer", rpcExit: "1", why: "CYFR did not answer: exit status 1"},
		{name: "a relay out of reach", rpc: linkMarker + "\n", log: "cyfr-link: 2026/12/27 10:00:00 serving tunnel port 4000 on relay region 7\ncyfr-link: 2026/12/27 10:01:00 cannot start: no relay answers\n",
			why: none + "; its service last said: cannot start: no relay answers"},
		{name: "a link service that serves", rpc: linkMarker + "\n", log: "cyfr-link: 2026/12/27 10:00:00 cannot start: no relay answers\ncyfr-link: 2026/12/27 10:01:00 serving tunnel port 4000 on relay region 7\n", why: none},
		{name: "lines of no link service's", rpc: linkMarker + "\n", log: "a line\n", why: none},
		{name: "a key in its words", rpc: linkMarker + "\n", log: "cyfr-link: 2026/12/27 10:01:00 cannot start: refused " + linkSecret + "\n", why: none + "; its service last said: cannot start: refused <redacted>"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := linkScenario(t, "")
			atTerminal(true)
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
	atTerminal(true)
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
	if want := waitLine + notReady("waiting for it was stopped"); !strings.HasSuffix(out.String(), want) {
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
	atTerminal(true)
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
	atTerminal(true)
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
		"Nothing reaches this CYFR by its private link any longer.\n"
	if out.String() != want {
		t.Errorf("cyfr access link off printed\n%s\nwant\n%s", out.String(), want)
	}
	if got := envAssignments(".env")["CYFR_LINK"]; got != access.LinkOff {
		t.Errorf("off wrote CYFR_LINK=%s:\n%s", got, read(t, ".env"))
	}
	if len(s.engine.switches) != 1 || s.engine.switches[0].Target != access.LinkTarget(access.LinkOff) {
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
	if len(s.engine.switches) != 2 || s.engine.switches[1].Target != access.LinkTarget(access.LinkOn) {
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
	const refused = "CYFR's private link cannot be turned on: CYFR_LINK_SECRET in .env is not 64 lowercase hexadecimal digits. Nothing was changed. Set it to the output of `openssl rand -hex 32`, then run `cyfr access link on` again."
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
	atTerminal(true)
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
	atTerminal(true)
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	var out bytes.Buffer
	if err := runLink(context.Background(), "show", false, "", &out); err != nil || out.String() != linkSaid(t, linkLine, l.String()) {
		t.Errorf("show answered %v:\n%s", err, out.String())
	}
	s.answer("rpc.out", linkMarker+"\n")
	err := runLink(context.Background(), "show", false, "", &bytes.Buffer{})
	if err == nil || err.Error() != "CYFR's private link is not ready yet (it is not connected yet). Run `cyfr access link show` again in a minute. `cyfr up` starts CYFR if it is stopped, and `cyfr access link off` turns the link off." {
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

// A link that nobody ever gets in by is handed out nowhere: each place that would
// print it says so, and what gives the CYFR another.
func TestALinkNobodyGetsInByIsNotHandedOut(t *testing.T) {
	const says = "CYFR's private link does not work and never will: nobody can connect by the key it has. Run `cyfr access link rotate` for a new link"
	dead := shutLink(t)
	for name, c := range map[string]struct {
		answers string
		run     func(out io.Writer) error
		fails   bool
	}{
		"show": {linkText(dead), func(out io.Writer) error { return runLink(context.Background(), "show", false, "", out) }, true},
		"expect": {expectMarker + `{"whose":"Alice","link":"` + dead.String() + `","page":"https://cyfr.run/open#1","until":"2100-01-01T00:00:00Z"}` + "\n",
			func(out io.Writer) error { return runLinkExpect(context.Background(), "", out) }, true},
		"up": {linkText(dead), func(out io.Writer) error { return runUp(context.Background(), out, false) }, false},
		"a setup link": {linkText(dead), func(out io.Writer) error {
			l, err := link.Link{}, errShut
			fmt.Fprint(out, setupInApp(l, err, firstPerson).says)
			return nil
		}, false},
	} {
		t.Run(name, func(t *testing.T) {
			s := linkScenario(t, "")
			s.answer("rpc.out", c.answers)
			var out bytes.Buffer
			err := c.run(&out)
			said := out.String()
			if err != nil {
				said += err.Error()
			}
			if (err != nil) != c.fails || !strings.Contains(said, says) || strings.Contains(said, "cyfr://") || strings.Contains(said, "not ready yet") {
				t.Errorf("it answered %v:\n%s", err, said)
			}
		})
	}
}

// `cyfr access link rotate` mints a new tunnel key, as the first run does, and
// writes it to .env under the lock, after what the change says of itself
// (rotateSays). A running CYFR is held before the write. Once the key is kept it
// tells its devices where its tunnel is about to be, by standard input, and is
// started again, which closes the hold, and how many were told and the new link
// are printed, which leads where they were told; a stopped one is left stopped.
func TestAccessLinkRotateMintsANewKey(t *testing.T) {
	s := linkScenario(t, "CYFR_LINK_KEY=privkey:"+strings.Repeat("1", 64)+",psk:"+strings.Repeat("2", 64)+"\n")
	l := serverLink(t)
	s.answer("rpc.out", linkText(l)+toldMarker+`{"told":3,"later":0,"by_hand":1}`+"\n")
	moved := s.movesAsTold(l)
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
	key := env[link.KeyVar]
	if _, _, err := link.ParseKey(key); err != nil || key == oldKey {
		t.Errorf("rotate left CYFR_LINK_KEY unread (%v) or unchanged", err)
	}
	want := rotateSays + rotateEnds +
		"3 computers have the new link.\n1 computer was off or locked and has no other way to CYFR. Open the new link in the CYFR app there.\n" +
		linkPasted(linkLine, moved().String())
	if out.String() != want {
		t.Errorf("rotate printed\n%s\nwant\n%s", out.String(), want)
	}
	if to, err := l.Moved(key); err != nil || s.told() != string(to)+"\n" {
		t.Errorf("the devices were told %q, and the new key's is %q (%v)", s.told(), to, err)
	}
	log := s.log()
	tell := slices.IndexFunc(log, func(line string) bool { return strings.Contains(line, " admin link-moves ") })
	hold, start := slices.Index(log, "ENGINE hold "+rotateCause), slices.Index(log, "ENGINE start "+rotateCause)
	if hold < 0 || tell < hold || start < tell {
		t.Errorf("rotate did not hold the running stack, then tell the devices, then start it:\n%s", strings.Join(log, "\n"))
	}
	if tell >= 0 && strings.Contains(log[tell], "tc") {
		t.Errorf("the address is an argument: %s", log[tell])
	}

	// A stopped CYFR gets the key in .env and no start.
	s.engine.status = access.Status{}
	mark := len(s.log())
	out.Reset()
	if err := runLink(context.Background(), "rotate", true, "", &out); err != nil {
		t.Fatalf("cyfr access link rotate: %v", err)
	}
	if envAssignments(".env")[link.KeyVar] == key {
		t.Error("a second rotate kept the key")
	}
	restarted := slices.ContainsFunc(s.log()[mark:], func(line string) bool {
		return strings.HasPrefix(line, "ENGINE hold") || strings.HasPrefix(line, "ENGINE start")
	})
	if restarted || !strings.Contains(out.String(), "CYFR is not running, so no computer was told. Open the new link in the CYFR app on each one that uses it. `cyfr up` starts CYFR and prints the link.\n") {
		t.Errorf("a rotate of a stopped CYFR ran\n%s\nand printed\n%s", strings.Join(s.log()[mark:], "\n"), out.String())
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// movesAsTold has the scenario's CYFR, whose link is l, be as the real one is when
// it starts again: the link that it holds leads where it was last told that its
// tunnel is about to be. It answers what gives that link.
func (s *updateScenario) movesAsTold(l link.Link) func() link.Link {
	now := func() link.Link {
		if told := strings.Fields(s.told()); len(told) > 0 {
			l.Tailcat = tailcat.Addr(told[len(told)-1])
		}
		return l
	}
	s.engine.started = func() {
		answers := read(s.t, filepath.Join(s.fake, "rpc.out"))
		s.answer("rpc.out", regexp.MustCompile(`(?m)^`+linkMarker+`.*\n`).ReplaceAllString(answers, linkText(now())))
	}
	return now
}

// told is what the scenario's CYFR was told of where its tunnel is about to be.
func (s *updateScenario) told() string {
	s.t.Helper()
	told, err := os.ReadFile(filepath.Join(s.fake, "told"))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		s.t.Fatal(err)
	}
	return string(told)
}

// A rotate whose devices cannot be told is made all the same and says so, since
// the old key may be in somebody else's hands. One that cannot record its start
// or keep the key tells them nothing: they would be left with a link that nothing
// leads to.
func TestARotateThatTellsNobody(t *testing.T) {
	running := access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	for name, answer := range map[string]string{
		"no link yet": linkMarker + "\n",
		"no numbers":  linkText(serverLink(t)),
	} {
		t.Run(name, func(t *testing.T) {
			s := linkScenario(t, "")
			s.answer("rpc.out", answer)
			s.engine.status = running
			var out strings.Builder
			if err := runLink(t.Context(), "rotate", true, "", &out); err != nil {
				t.Fatal(err)
			}
			if _, _, err := link.ParseKey(envAssignments(".env")[link.KeyVar]); err != nil || !strings.Contains(out.String(), "No computer could be told the new link (") {
				t.Errorf("the rotate left the key unread (%v) and printed\n%s", err, out.String())
			}
		})
	}
	for name, fails := range map[string]func(*testing.T, *updateScenario){
		"no hold": func(_ *testing.T, s *updateScenario) { s.engine.holdErr = errors.New("no room") },
		"no key kept": func(t *testing.T, _ *updateScenario) {
			// What .env is written by has its name taken.
			if err := os.Chmod(".", 0o500); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.Chmod(".", 0o700) })
		},
	} {
		t.Run(name, func(t *testing.T) {
			s, l := linkScenario(t, ""), serverLink(t)
			s.answer("rpc.out", linkText(l)+toldMarker+`{"told":1,"later":0,"by_hand":0}`+"\n")
			s.engine.status = running
			before := read(t, ".env")
			fails(t, s)
			err := runLink(t.Context(), "rotate", true, "", &strings.Builder{})
			if err == nil || !strings.Contains(strings.ToLower(err.Error()), "nothing was changed") || read(t, ".env") != before {
				t.Errorf("the rotate answered %v", err)
			}
			if told := s.told(); told != "" {
				t.Errorf("its devices were told %q", told)
			}
		})
	}
}

// Where Docker does not say whether CYFR runs, neither a new key nor another relay
// is written: what runs would go on with the former link, and be called stopped.
func TestANewLinkNeedsToKnowWhetherCYFRRuns(t *testing.T) {
	standInRelays(t, "192.0.2.7")
	for name, change := range map[string]func(out io.Writer) error{
		"rotate": func(out io.Writer) error { return runLink(t.Context(), "rotate", true, "", out) },
		"relay":  func(out io.Writer) error { return runLinkRelay(t.Context(), "relay.example.com", true, "", out) },
	} {
		t.Run(name, func(t *testing.T) {
			s := linkScenario(t, "")
			s.engine.status.Unobserved = errors.New("Docker did not answer in time")
			before := read(t, ".env")
			var out strings.Builder
			err := change(&out)
			if err == nil || err.Error() != "Docker could not say whether CYFR runs (Docker did not answer in time). Nothing was changed. Once `docker ps` answers, run the command again." || strings.Contains(out.String(), "not running") {
				t.Errorf("it answered %v and printed\n%s", err, out.String())
			}
			if read(t, ".env") != before || s.engine.starts != 0 {
				t.Errorf("it changed .env or started CYFR %d times", s.engine.starts)
			}
		})
	}
	// Nor is a link that was turned on said to be of a CYFR that is stopped.
	s := linkScenario(t, "")
	turnLinkOff(s)
	s.engine.status.Unobserved = errors.New("Docker did not answer in time")
	var out strings.Builder
	if err := runLink(t.Context(), "on", true, "", &out); err != nil || strings.Contains(out.String(), "is not running") || !strings.Contains(out.String(), "Docker could not say whether CYFR runs (Docker did not answer in time). `cyfr access link show` prints the link once it is ready.\n") {
		t.Errorf("turning the link on answered %v and printed\n%s", err, out.String())
	}
}

// A new link goes by .env as it is under the lock. What was saved while the
// question was open is not written over, and nobody's CYFR is started again for it.
func TestANewLinkLeavesWhatWasSavedMeanwhile(t *testing.T) {
	s, l := linkScenario(t, ""), serverLink(t)
	s.answer("rpc.out", linkText(l)+toldMarker+`{"told":1,"later":0,"by_hand":0}`+"\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	askWith(t, true, typed(t, "yes"))
	saved := read(t, ".env") + "# mine\n"
	out := &doneAt{at: "Make this change?"}
	out.then = sync.OnceFunc(func() { s.edit(".env", saved) })
	err := runLink(t.Context(), "rotate", false, "", out)
	if err == nil || !strings.Contains(err.Error(), ".env was saved while the question was open. Nothing was changed.") {
		t.Errorf("the rotate answered %v", err)
	}
	if read(t, ".env") != saved || s.engine.starts != 0 || s.told() != "" {
		t.Errorf("it started CYFR %d times, told %q and left .env\n%s", s.engine.starts, s.told(), read(t, ".env"))
	}
}

// The command that gives the former link back names the relay that .env had under
// the lock, where another terminal changed it while this one asked the new relay.
func TestTheWayBackNamesTheRelayOfLast(t *testing.T) {
	standInRelays(t, "192.0.2.7")
	s := linkScenario(t, "CYFR_LINK_RELAY=first.example.com\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	s.answer("rpc.out", linkMarker+"\n")
	beforeTheLock(t, func() { s.edit(".env", strings.Replace(read(t, ".env"), "first.example.com", "second.example.com", 1)) })
	if out, err := relayTo(t, "third.example.com", true); err != nil || !strings.HasSuffix(out, "`cyfr access link relay second.example.com` gives CYFR the link it had before.\n") {
		t.Errorf("it answered %v and printed\n%s", err, out)
	}
	// And what another terminal made so already is so.
	beforeTheLock(t, func() { s.edit(".env", strings.Replace(read(t, ".env"), "third.example.com", "fourth.example.com", 1)) })
	if _, err := relayTo(t, "fourth.example.com", true); err == nil || !strings.Contains(err.Error(), "goes through fourth.example.com already. Nothing was changed.") {
		t.Errorf("the same relay again answered %v", err)
	}
}

// A new link that an interruption left is taken up by whichever command comes next,
// which says what it cannot know and how a computer has the link again.
func TestARecoveredNewLinkSaysHowItIsHadAgain(t *testing.T) {
	for _, cause := range []string{rotateCause, relayCause, "backup"} {
		s := linkScenario(t, "")
		hold := okReceipt("hold")
		hold.RequestID, hold.Cause = "r1", cause
		s.engine.resume = []access.Receipt{hold}
		var out strings.Builder
		if err := runAccessResume(t.Context(), &out); err != nil {
			t.Fatal(err)
		}
		want := "Recovered: cyfr " + cause + " was interrupted, and CYFR has been started again (request r1).\n"
		if cause != "backup" {
			want += "cyfr cannot tell whether CYFR has its new private link, or which computers were told of it. " + linkAgain + "\n"
		}
		if out.String() != want {
			t.Errorf("%s: it said\n%s\nwant\n%s", cause, out.String(), want)
		}
	}
}

// What came of the write of a new key decides what follows, and not that it failed.
// One that is in .env, which the disk did not confirm, is told and started with, and
// that is said. One that is not changes nothing and tells nobody. Where .env does not
// read, neither is claimed.
func TestARotateGoesByWhatCameOfItsWrite(t *testing.T) {
	failed := errors.New("no such disk")
	for name, c := range map[string]struct {
		replaces     func(from, to string) error
		syncs        func(string) error
		isNew, tells bool
		says         string
		answers      string
	}{
		"in place, the disk unsure": {nil, func(string) error { return failed }, true, true,
			"\nThe disk did not confirm that it keeps the new tunnel key (no such disk). If this computer loses its power now, CYFR may have its former link again: `cyfr access link show` prints the one it has.\n", ""},
		"in place, and the step failed": {func(from, to string) error { return errors.Join(access.ReplaceFile(from, to), failed) }, nil, true, true, "", ""},
		"not in place": {func(string, string) error { return failed }, nil, false, false, "",
			"The new tunnel key could not be written to .env (write .env: write "},
	} {
		t.Run(name, func(t *testing.T) {
			s, l := linkScenario(t, "CYFR_LINK_KEY="+testLinkKey+"\n"), serverLink(t)
			s.answer("rpc.out", linkText(l)+toldMarker+`{"told":1,"later":0,"by_hand":2}`+"\n")
			s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
			t.Cleanup(func() { replaceFile, syncDir = access.ReplaceFile, access.SyncDir })
			if c.replaces != nil {
				replaceFile = c.replaces
			}
			if c.syncs != nil {
				syncDir = c.syncs
			}
			var out strings.Builder
			err := runLink(t.Context(), "rotate", true, "", &out)
			if isNew := envAssignments(".env")[link.KeyVar] != testLinkKey; isNew != c.isNew || (s.told() != "") != c.tells || s.engine.starts != 1 {
				t.Errorf("the key is new: %v, its devices were told %q and CYFR was started %d times", isNew, s.told(), s.engine.starts)
			}
			if c.answers == "" && err != nil || c.answers != "" && (err == nil || !strings.HasPrefix(err.Error(), c.answers) || !strings.HasSuffix(err.Error(), "so nothing was changed. CYFR was started again as it was.")) {
				t.Errorf("it answered %v", err)
			}
			if strings.Contains(out.String(), "1 computer has the new link.\n2 computers were off or locked") != c.tells || !strings.Contains(out.String(), c.says) || strings.Contains(out.String(), "The disk did not") != (c.says != "") {
				t.Errorf("it printed\n%s", out.String())
			}
		})
	}
	t.Run("does not read", func(t *testing.T) {
		s, l := linkScenario(t, "CYFR_LINK_KEY="+testLinkKey+"\n"), serverLink(t)
		s.answer("rpc.out", linkText(l)+toldMarker+`{"told":1,"later":0,"by_hand":2}`+"\n")
		s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
		t.Cleanup(func() { replaceFile = access.ReplaceFile })
		replaceFile = func(_, to string) error { return errors.Join(os.Remove(to), os.Mkdir(to, 0o700), failed) }
		err := runLink(t.Context(), "rotate", true, "", io.Discard)
		if err == nil || !strings.HasPrefix(err.Error(), "CYFR's new tunnel key: ") || !strings.Contains(err.Error(), "cyfr cannot tell whether .env was changed (") || !strings.HasSuffix(err.Error(), linkAgain) || strings.Contains(err.Error(), "nothing was changed") || s.told() != "" {
			t.Errorf("it told its devices %q and answered %v", s.told(), err)
		}
	})
}

// A new key whose start failed says who was told of it and who has to be given the
// link before it says that CYFR does not run: no later command knows.
func TestARotateWhoseStartFailsSaysWhoWasTold(t *testing.T) {
	s, l := linkScenario(t, ""), serverLink(t)
	s.answer("rpc.out", linkText(l)+toldMarker+`{"told":1,"later":0,"by_hand":2}`+"\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	s.engine.startErr = errors.New("the link service did not come up")
	var out strings.Builder
	err := runLink(t.Context(), "rotate", true, "", &out)
	if want := "CYFR has its new tunnel key in .env, but it did not start again (the link service did not come up). `cyfr up` starts it with the new one."; err == nil || err.Error() != want {
		t.Errorf("it answered %v, want %s", err, want)
	}
	if want := "1 computer has the new link.\n2 computers were off or locked and have no other way to CYFR. Open the new link in the CYFR app on each.\nThe new link leads to CYFR once CYFR runs.\n"; !strings.HasSuffix(out.String(), want) {
		t.Errorf("it printed\n%s\nwant it to end\n%s", out.String(), want)
	}
}

// What the disk did not confirm is said whether or not CYFR starts again, also where
// the link is off and nobody was told anything.
func TestAKeyTheDiskDidNotConfirmIsSaidWhateverTheStartCameTo(t *testing.T) {
	const unsure = "The disk did not confirm that it keeps the new tunnel key (no such disk). If this computer loses its power now, CYFR may have its former link again: `cyfr access link show` prints the one it has.\n"
	for name, c := range map[string]struct {
		isOn  bool
		start error
		ends  string
	}{
		"off, it starts":   {false, nil, "Done. CYFR's private link is new." + linkOffToldNone + "\n" + unsure},
		"off, it does not": {false, errors.New("no"), "\n" + unsure},
		"on, it does not":  {true, errors.New("no"), "\nThe new link leads to CYFR once CYFR runs.\n" + unsure},
	} {
		t.Run(name, func(t *testing.T) {
			s, l := linkScenario(t, ""), serverLink(t)
			s.answer("rpc.out", linkText(l)+toldMarker+`{"told":1,"later":0,"by_hand":2}`+"\n")
			if !c.isOn {
				turnLinkOff(s)
			}
			s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
			s.engine.startErr = c.start
			t.Cleanup(func() { syncDir = access.SyncDir })
			syncDir = func(string) error { return errors.New("no such disk") }
			var out strings.Builder
			if err := runLink(t.Context(), "rotate", true, "", &out); (err == nil) != (c.start == nil) {
				t.Errorf("it answered %v", err)
			}
			if !strings.HasSuffix(out.String(), c.ends) || strings.Count(out.String(), unsure) != 1 {
				t.Errorf("it printed\n%s\nwant it to end\n%s", out.String(), c.ends)
			}
		})
	}
}

// A link that was turned on or off is said to be so also where Tailscale does not
// serve CYFR, which is a sentence of its own, after it, and claims nothing of what
// was changed.
func TestALinkThatIsTurnedIsSaidWithoutTailscaleToo(t *testing.T) {
	for code, payload := range map[string]map[string]string{
		"tailnet_not_joined":    {"started": "local"},
		"tailnet_https_off":     unservedHTTPSOff(),
		"tailnet_node_mismatch": mismatch(),
	} {
		for turned, says := range map[string]string{
			access.LinkOn:  "Done. CYFR's private link is on.\n",
			access.LinkOff: "Done. CYFR's private link is off.\nNothing reaches this CYFR by its private link any longer.\n",
		} {
			t.Run(code+" "+turned, func(t *testing.T) {
				s := linkScenario(t, "")
				if turned == access.LinkOn {
					turnLinkOff(s)
				}
				s.answer("rpc.out", linkText(serverLink(t)))
				made := startedLocalFor("switch", code, payload)
				s.engine.switchReceipt = &made
				var out strings.Builder
				err := runLink(t.Context(), turned, true, "", &out)
				if err == nil || err.Error() != access.Refuse(code, payload).Message() || ExitStatus(err) != exitStartedLocally {
					t.Errorf("it answered %v (exit %d)", err, ExitStatus(err))
				}
				if said := err.Error(); strings.Contains(said, "changed") || !strings.Contains(said, "so Tailscale does not serve CYFR") {
					t.Errorf("it ends on %q", said)
				}
				if !strings.Contains(out.String(), says) {
					t.Errorf("it printed\n%s\nwant %q", out.String(), says)
				}
			})
		}
	}
}

func TestWhatARotateSaysOfTheComputers(t *testing.T) {
	for want, told := range map[string]linkTold{
		"No computer that is let in needs it.": {},
		"1 computer has the new link.":         {Told: 1},
		"3 computers have the new link.\n2 computers were off or locked and get it when they next connect through https://cyfr.example.com. If one cannot, open the new link there.": {Told: 3, Later: 2},
		"1 computer was off or locked and gets it when it next connects through https://cyfr.example.com. If it cannot, open the new link there.":                                    {Later: 1},
		"2 computers were off or locked and have no other way to CYFR. Open the new link in the CYFR app on each.":                                                                   {ByHand: 2},
	} {
		if says := told.says("https://cyfr.example.com"); says != want {
			t.Errorf("%+v is said as %q, want %q", told, says, want)
		}
	}
}

// `cyfr access link expect` has whoever is named knock until the time that CYFR
// says, which a second one puts off no further, and ends on the link; with nobody named it is of the one person there is, and else says
// who is here. It lets nobody in and says so.
func TestAccessLinkExpect(t *testing.T) {
	s, l := linkScenario(t, ""), serverLink(t)
	expect := func(args ...string) (string, error) {
		t.Helper()
		var out strings.Builder
		if err := accessLinkCmd.Args(accessLinkCmd, append([]string{"expect"}, args...)); err != nil {
			t.Fatal(err)
		}
		err := runLinkExpect(t.Context(), strings.Join(args, ""), &out)
		return out.String(), err
	}
	answers := func(until time.Time, link, page string) {
		s.answer("rpc.out", expectMarker+`{"whose":"alice","link":`+link+`,"page":`+page+`,"until":"`+until.UTC().Format(time.RFC3339)+`"}`+"\n")
	}
	theirs, page := `"`+l.String()+`"`, `"https://cyfr.run/open#1/4000/tc"`
	for left, over := range map[time.Duration]string{
		45 * time.Second: "",
		-5 * time.Second: ". By this computer's clock that time is over: run `cyfr access link expect alice` again",
	} {
		until := time.Now().Add(left)
		answers(until, theirs, page)
		said := "Until " + until.Format("15:04:05") + " a computer of alice's can ask to be let in by CYFR's private link" + over + ". This lets nobody in: alice does that on that computer, with their passkey. Have them open this there, or add CYFR with it in the app:\nhttps://cyfr.run/open#1/4000/tc\n"
		if out, err := expect("alice"); err != nil || out != said {
			t.Errorf("expect alice answered %v and printed\n%s\nwant\n%s", err, out, said)
		}
	}
	// What is to be run again is of the same person, whose time goes on meanwhile.
	until := time.Now().Add(9 * time.Minute)
	answers(until, "null", "null")
	for _, c := range []struct{ named, again string }{{"alice", "cyfr access link expect alice"}, {"Ada L", "cyfr access link expect 'Ada L'"}, {"", "cyfr access link expect"}} {
		want := "CYFR's private link is not ready yet. Run `" + c.again + "` again in a minute. Until " + until.Format("15:04:05") + " a computer of alice's can ask to be let in by CYFR's private link."
		if out, err := expect(c.named); err == nil || err.Error() != want || out != "" {
			t.Errorf("expect %q with no link yet answered %v and printed %q, want %s", c.named, err, out, want)
		}
	}
	asked := func() bool {
		return slices.ContainsFunc(s.log(), func(line string) bool {
			return strings.Contains(line, " admin expect ") && strings.HasSuffix(line, " --whose alice")
		})
	}
	if !asked() {
		t.Errorf("CYFR was not asked for alice:\n%s", strings.Join(s.log(), "\n"))
	}
	for _, c := range []struct{ here, named, says string }{
		{`["alice","bob"]`, "", "Say whose computer it is: `cyfr access link expect <name>`. The members are: alice, bob. No computer is expected."},
		{`["alice","bob"]`, "carol", "No member, or more than one, is called \"carol\". Say whose computer it is: `cyfr access link expect <name>`. The members are: alice, bob. No computer is expected."},
		{`[]`, "", "This CYFR has no members yet, so no computer can be expected. `cyfr setup-link` makes the link that sets up its first administrator."},
	} {
		s.answer("rpc.out", expectMarker+`{"here":`+c.here+"}\n")
		if out, err := expect(c.named); err == nil || err.Error() != c.says || out != "" {
			t.Errorf("expect %q answered %v and printed %q", c.named, err, out)
		}
	}
	s.answer("rpc.exit", "4")
	if _, err := expect("alice"); err == nil || !strings.Contains(err.Error(), "no computer is expected") {
		t.Errorf("a CYFR that does not answer: %v", err)
	}
	s.edit(".env", scenarioEnv)
	mark := len(s.log())
	if _, err := expect("alice"); err == nil || !strings.Contains(err.Error(), "`cyfr access link on` turns it on.") || strings.Contains(strings.Join(s.log()[mark:], "\n"), " admin expect ") {
		t.Errorf("with the link off: %v", err)
	}
	for _, wrong := range [][]string{{"expect", "a", "b"}, {"rotate", "alice"}, {}} {
		if accessLinkCmd.Args(accessLinkCmd, wrong) == nil {
			t.Errorf("cyfr access link takes %q", wrong)
		}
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
		{[]string{access.ProfileLink}, "on. Only members and people who were invited get through."},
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
	// changes, that whoever is let in stays so and who is told, and that no
	// address a browser opens changes.
	rotateSays = "This gives CYFR a new private link, and the old one stops working. Every computer that is let in stays let in. The ones that are connected are told the new link first. One that is off or locked is not told: send it the new link, unless it has another address of CYFR's. CYFR's addresses for a browser stay as they are, " + testPrivate + " on this computer included.\n"
	// rotateEnds is what it prints once made, before how many were told and the
	// new link.
	rotateEnds = "Done. CYFR's private link is new.\n"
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
	for _, says := range []string{"rotate  gives CYFR a new link, and the old one stops working", "Every computer that is let in stays let in"} {
		if !strings.Contains(accessLinkCmd.Long, says) {
			t.Errorf("cyfr access link does not say %q of its rotate", says)
		}
	}
}

// ownRelays has each relay answer as fault says, which is nil at first, and its
// name lead to at, and keeps whom was asked.
type ownRelays struct {
	at    []string
	fault error
	asked []string
}

func standInRelays(t *testing.T, at ...string) *ownRelays {
	r := &ownRelays{at: at}
	lookup, fault := lookupRelay, relayFault
	t.Cleanup(func() { lookupRelay, relayFault = lookup, fault })
	lookupRelay = func(context.Context, string) (all []netip.Addr, err error) {
		for _, at := range r.at {
			all = append(all, netip.MustParseAddr(at))
		}
		return all, nil
	}
	relayFault = func(_ context.Context, relay link.OwnRelay) error {
		r.asked = append(r.asked, relay.String())
		return r.fault
	}
	return r
}

// relayTo is `cyfr access link relay <to>`, and what it prints.
func relayTo(t *testing.T, to string, yes bool) (string, error) {
	t.Helper()
	var out bytes.Buffer
	err := runLinkRelay(t.Context(), to, yes, "", &out)
	return out.String(), err
}

// asText is region as the link service says it.
func asText(t *testing.T, region *tailcfg.DERPRegion) []byte {
	t.Helper()
	text, err := json.Marshal(region)
	if err != nil {
		t.Fatal(err)
	}
	return text
}

// toldThrough is where the devices of the CYFR at l hear its tunnel is about to
// be: on the relay that CYFR_LINK_RELAY names as relay.
func toldThrough(t *testing.T, l link.Link, relay string) string {
	t.Helper()
	own, ok := link.ParseRelay(relay)
	to, err := l.Through(own.Region())
	if !ok || err != nil {
		t.Fatalf("%s: %v", relay, err)
	}
	return string(to) + "\n"
}

// `cyfr access link relay` has the link go through a relay of one's own, once
// that answers, and back through Tailscale's: shown first, in one line of .env,
// a CYFR whose link is on held before it, its devices told where the tunnel is
// about to be after it and before it is started again, and it ends on how many
// were and the new link. Nobody is said to be let in again. What is already so,
// and what is no relay, change nothing and tell nobody.
func TestAccessLinkRelay(t *testing.T) {
	relays := standInRelays(t, "10.0.0.5", "192.0.2.7")
	s := linkScenario(t, "")
	l := serverLink(t)
	moved := s.movesAsTold(l)
	const told = "2 computers have the new link.\n1 computer was off or locked and has no other way to CYFR. Open the new link in the CYFR app there.\n"
	s.answer("rpc.out", linkText(l)+toldMarker+`{"told":2,"later":0,"by_hand":1}`+"\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	before := read(t, ".env")

	relays.fault = errors.New("no such host")
	for relay, says := range map[string]string{
		"relay.example.com":        "relay.example.com does not answer as a relay from this computer (no such host). Nothing was changed.",
		"192.0.2.7":                "192.0.2.7 is not the name of a relay",
		"derp.lan@100.100.100.200": "derp.lan@100.100.100.200 is not the name of a relay",
		relayOfTailscale:           "goes through Tailscale's relays already. Nothing was changed.",
	} {
		if _, err := relayTo(t, relay, true); err == nil || !strings.Contains(err.Error(), says) {
			t.Errorf("%s answered %v, want %q", relay, err, says)
		}
	}
	relays.fault = nil
	const shown = "CYFR's private link will go through relay.example.com only, and CYFR asks tailcat.dev and Tailscale for nothing.\nThe link names its relay, so you get a new link, and the old one stops working. " + toldOfNew + "\n"
	if out, err := relayTo(t, "relay.example.com", false); !errors.Is(err, errNoTerminal) || out != shown {
		t.Errorf("with no terminal it answered %v:\n%s", err, out)
	}
	if read(t, ".env") != before || s.engine.starts != 0 || s.told() != "" {
		t.Fatalf("nothing was to change, and .env is\n%s", read(t, ".env"))
	}

	out, err := relayTo(t, "RELAY.example.com:443", true)
	if want := shown + "Done. CYFR's private link goes through relay.example.com.\n" + told + linkPasted(linkLine, moved().String()); err != nil || out != want {
		t.Errorf("it answered %v:\n%s\nwant\n%s", err, out, want)
	}
	if env := read(t, ".env"); !strings.Contains(env, "\nCYFR_LINK_RELAY=relay.example.com\n") {
		t.Errorf(".env is\n%s", env)
	}
	heard := toldThrough(t, l, "relay.example.com")
	if s.told() != heard {
		t.Errorf("its devices were told %q, want %q", s.told(), heard)
	}
	inOrder(t, s.log(), "ENGINE lock access link relay", "ENGINE hold access link relay", "link-moves", "ENGINE start access link relay")
	if said := relaySaid(); said != "The private link goes through your own relay, relay.example.com. Turn it off with `cyfr access link off`." {
		t.Errorf("a first start says of it %q", said)
	}
	if _, err := relayTo(t, "relay.example.com", true); err == nil || !strings.Contains(err.Error(), "goes through relay.example.com already") {
		t.Errorf("the same again answered %v", err)
	}
	// One whose name leads into one's own network alone, a tailnet among them, is
	// given with its address.
	for _, at := range []string{"10.0.0.5", "100.64.0.7"} {
		relays.at = []string{"127.0.0.1", at}
		out, err = relayTo(t, "derp.lan:8443", true)
		if err != nil || !strings.Contains(read(t, ".env"), "\nCYFR_LINK_RELAY=derp.lan:8443@"+at+"\n") || !strings.Contains(out, "That relay is at "+at+", in your own network, and the link says so: the CYFR app reaches CYFR only from there.") || !strings.Contains(out, "goes through derp.lan:8443.\n"+told) {
			t.Errorf("one in one's own network answered %v, with .env\n%s\n%s", err, read(t, ".env"), out)
		}
		heard += toldThrough(t, l, "derp.lan:8443@"+at)
	}
	// Back on Tailscale's it is on the region that its link service kept.
	region := &tailcfg.DERPRegion{RegionID: 7, Nodes: []*tailcfg.DERPNode{{Name: "7a", RegionID: 7, HostName: "derp7.example.com"}}}
	s.answer("link-region.out", link.RegionMarker+string(asText(t, region))+"\n")
	if out, err := relayTo(t, relayOfTailscale, true); err != nil || read(t, ".env") != before || !strings.Contains(out, "one of Tailscale's relays, which see who connects") || !strings.Contains(out, "Tailscale's relays.\n"+told) {
		t.Errorf("back to Tailscale's answered %v, .env as it was: %v\n%s", err, read(t, ".env") == before, out)
	}
	back, err := l.Through(region)
	if heard += string(back) + "\n"; err != nil || s.told() != heard {
		t.Errorf("its devices were told\n%s\nwant\n%s (%v)", s.told(), heard, err)
	}
	// Each is asked before .env is read under the lock, one it has already too.
	if len(relays.asked) != 6 {
		t.Errorf("asked %q", relays.asked)
	}
}

// A CYFR that was on none of Tailscale's relays before chooses one as it starts,
// so its devices cannot be told where: each is given the new link by hand, and
// that is said. Where a link is not ready on its new relays, it is said how the
// one before is had again.
func TestARelayThatTellsNobody(t *testing.T) {
	standInRelays(t, "192.0.2.7")
	s := linkScenario(t, "CYFR_LINK_RELAY=relay.example.com\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	s.answer("rpc.out", linkText(serverLink(t)))
	s.answer("link-region.out", link.RegionMarker+"\n")
	const byHand = "Open it in the CYFR app on each one that uses it.\n"
	out, err := relayTo(t, relayOfTailscale, true)
	if err != nil || !strings.Contains(out, "No computer could be told the new link (it was on none of Tailscale's relays before, and chooses one as it starts). "+byHand) || s.told() != "" {
		t.Errorf("it answered %v, told %q and printed\n%s", err, s.told(), out)
	}
	if strings.Contains(out, "the link it had before") {
		t.Errorf("of a link that is ready it says\n%s", out)
	}
	s.answer("rpc.out", linkMarker+"\n")
	for to, back := range map[string]string{"other.example.com": "tailscale", "relay.example.com": "other.example.com"} {
		if back != "tailscale" {
			s.edit(".env", strings.Replace(read(t, ".env"), "CYFR_LINK_RELAY=", "WAS=", 1)+"CYFR_LINK_RELAY="+back+"\n")
		} else {
			s.edit(".env", regexp.MustCompile(`(?m)^CYFR_LINK_RELAY=.*\n`).ReplaceAllString(read(t, ".env"), ""))
		}
		out, err := relayTo(t, to, true)
		if err != nil || !strings.Contains(out, "No computer could be told the new link (") || !strings.HasSuffix(out, "`cyfr access link relay "+back+"` gives CYFR the link it had before.\n") {
			t.Errorf("%s answered %v and printed\n%s", to, err, out)
		}
	}
}

// With the link off a relay of one's own is written and nothing that runs is
// touched, and a new key tells nobody: both say that nobody was told.
func TestANewLinkWhileItIsOffTellsNobody(t *testing.T) {
	standInRelays(t, "192.0.2.7")
	s := linkScenario(t, "")
	turnLinkOff(s)
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	out, err := relayTo(t, "relay.example.com", true)
	if err != nil || s.engine.starts != 0 || !strings.HasSuffix(out, "relay.example.com."+linkOffToldNone+"\n") {
		t.Errorf("it answered %v and started %d times:\n%s", err, s.engine.starts, out)
	}
	if env := read(t, ".env"); !strings.Contains(env, "\nCYFR_LINK_RELAY=relay.example.com\n") {
		t.Errorf(".env is\n%s", env)
	}
	var said bytes.Buffer
	if err := runLink(t.Context(), "rotate", true, "", &said); err != nil || s.engine.starts != 1 || !strings.HasSuffix(said.String(), "is new."+linkOffToldNone+"\n") || s.told() != "" {
		t.Errorf("a rotate answered %v, started %d times and told %q:\n%s", err, s.engine.starts, s.told(), said.String())
	}
}

// The address the link is to give is none where the name leads the app to one,
// else the first in one's own network, by the one rule of both (link.MayName,
// link.MayLead). A name that leads nowhere the app goes is none of a relay's.
func TestRelayAt(t *testing.T) {
	for of, want := range map[string]string{
		"192.0.2.7": "invalid IP", "10.0.0.5 2001:db8::7": "invalid IP", "198.18.0.1": "invalid IP",
		"::ffff:10.0.0.5 10.0.0.6": "10.0.0.5", "127.0.0.1 fd00::5": "fd00::5", "100.64.0.7": "100.64.0.7",
		"127.0.0.1": "refused", "169.254.169.254 fe80::1": "refused", "100.100.100.200": "refused", "192.0.0.192": "refused", "240.0.0.1": "refused", "fec0::1": "refused",
	} {
		standInRelays(t, strings.Fields(of)...)
		if at, err := relayAt(t.Context(), "relay"); (err != nil) != (want == "refused") || err == nil && at.String() != want {
			t.Errorf("%s: %v, %v; want %s", of, at, err, want)
		}
	}
}

// A relay says so to whoever asks for its service by no upgrade, by a certificate
// this computer trusts. A site that answers everything, one that leads to where
// one signs in, and one that wants an upgrade to something else are none.
func TestRelayFault(t *testing.T) {
	const asks = "DERP requires connection upgrade\n"
	for name, c := range map[string]struct {
		status        int
		says, leadsTo string
		fault         string
	}{
		"a relay":              {426, asks, "", ""},
		"a site without it":    {404, "", "", "it answered 404 Not Found, which is not a valid relay response"},
		"one that takes all":   {200, asks, "", "it answered 200 OK, which is not a valid relay response"},
		"one to sign in at":    {302, "", "/", "it answered 302 Found, which is not a valid relay response"},
		"one that wants HTTP2": {426, "Use HTTP/2", "", "it answered 426 Upgrade Required, which is not a valid relay response"},
	} {
		t.Run(name, func(t *testing.T) {
			var asked []string
			site := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if asked = append(asked, r.URL.Path); r.URL.Path != "/derp" {
					w.WriteHeader(426)
					io.WriteString(w, asks)
					return
				}
				if c.leadsTo != "" {
					w.Header().Set("Location", c.leadsTo)
				}
				w.WriteHeader(c.status)
				io.WriteString(w, c.says)
			}))
			defer site.Close()
			at, _ := url.Parse(site.URL)
			port, _ := strconv.Atoi(at.Port())
			relay := link.OwnRelay{Host: at.Hostname(), Port: port}
			if err := relayFault(t.Context(), relay); err == nil || !strings.Contains(err.Error(), "certificate") {
				t.Errorf("a certificate nobody trusts answered %v", err)
			}
			saved := relayTransport
			t.Cleanup(func() { relayTransport = saved })
			relayTransport = site.Client().Transport
			err := relayFault(t.Context(), relay)
			if !slices.Equal(asked, []string{"/derp"}) || (err == nil) != (c.fault == "") || err != nil && err.Error() != c.fault {
				t.Errorf("asked at %q it answered %v, want %q", asked, err, c.fault)
			}
		})
	}
}
