// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/setup"
	"github.com/tailscale/tailcat"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

// No test waits for a link service: each looks once, unless it sets a
// wait of its own.
func init() { linkWait, linkPoll = 0, time.Millisecond }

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

// linkSaid is what sayLink prints for the link l: the line, and the QR
// code of the text it names.
func linkSaid(t *testing.T, line, text string) string {
	t.Helper()
	code, err := setup.QRText(text)
	if err != nil {
		t.Fatal(err)
	}
	return line + text + "\n" + code
}

const (
	reachLine      = "To reach this server from the CYFR app, scan this code there or paste this link: "
	setupLine      = "To set up its first person from the CYFR app, scan this code there or paste this setup link: "
	linkSetupToken = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	linkSecret     = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
	notSetUp       = "[Cyfr] Not set up: no one is set up on this CYFR yet. Its first person, who administers it, opens the setup link.\n"
	waitLine       = "Waiting up to a minute for the link for the CYFR app; Ctrl-C stops the wait, and `cyfr access link show` prints the link later.\n"
	linkStartedAt  = "2026-10-28T00:01:02.123456789Z"
)

// linkScenario is the update scenario's home with its link on and its
// setup token, the waits for the link a test's own: every look at once.
func linkScenario(t *testing.T, extra string) *updateScenario {
	t.Helper()
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(".env", scenarioEnv+"CYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\nCYFR_SETUP_TOKEN="+linkSetupToken+"\n"+extra)
	savedWait, savedPoll := linkWait, linkPoll
	t.Cleanup(func() { linkWait, linkPoll = savedWait, savedPoll })
	linkWait, linkPoll = 300*time.Millisecond, 10*time.Millisecond
	s.answer("ps.out", "c0ffee\n")
	s.answer("inspect.out", linkStartedAt+"\n")
	return s
}

// headSelection is the compose selection of the working directory's head,
// as the fake engine gives it, with the trailing space a log line has.
func headSelection(t *testing.T, s *updateScenario) string {
	t.Helper()
	head, err := (&fakeEngine{s: s.engine, dir: s.project}).Head()
	if err != nil {
		t.Fatal(err)
	}
	return strings.Join(composePrefixArgs(access.ProjectName(s.project), head), " ") + " "
}

// With the link on, `cyfr up` waits for the link service under the lock:
// the relay region it runs on, the last its log names, is written to .env
// the first time and kept after, so a later start reads no log for it and
// a region the log names later is never written over it; the link
// container, made before .env held the region, is made again over the
// .env that holds it before the link is read, so no restart of it by
// Docker probes for another region, and one made with it is left alone;
// then the link the endpoint holds is printed with its QR code. On a first start, no one set
// up, the browser's setup lines stay as they are and the application's
// setup link follows them, the link with /setup#<token>, and the QR code
// drawn is the setup link's, what a person scans to set CYFR up.
func TestUpPrintsTheLinkAndKeepsItsRegion(t *testing.T) {
	s := linkScenario(t, "")
	stubLauncher(t, true, nil)
	saved := machine.screenService
	t.Cleanup(func() { machine.screenService = saved })
	machine.screenService = func() (bool, bool, error) { return false, false, nil }
	l := serverLink(t)
	s.answer("rpc.out", "booting\n"+linkText(l))
	s.answer("logs.out", notSetUp)
	s.answer("logs-link.out", "cyfr-link: starting\nCYFR_LINK_REGION=3\ncyfr-link: restarting\nCYFR_LINK_REGION=7\n")
	s.answer("inspect-env.out", "running CYFR_LINK_REGION=\n")
	var out bytes.Buffer
	if err := runUp(context.Background(), &out); err != nil {
		t.Fatalf("cyfr up: %v", err)
	}
	setupText := l.String() + "/setup#" + linkSetupToken
	if parsed, err := link.ParseLink(setupText); err != nil || parsed.Role != link.Setup || parsed.Secret != linkSetupToken {
		t.Fatalf("the setup link %q reads as %+v (%v)", setupText, parsed, err)
	}
	want := "CYFR server started.\n  Prism on this computer: " + testPrivate + "/\n  Prism in a browser:     https://cyfr.example.com/\n" +
		"\nOpen https://cyfr.example.com/setup#" + linkSetupToken + " to set up its first person.\n" +
		linkSaid(t, setupLine, setupText)
	if out.String() != want {
		t.Errorf("cyfr up printed\n%s\nwant\n%s", out.String(), want)
	}
	if got := envAssignments(".env")[link.RegionVar]; got != "7" {
		t.Errorf(".env keeps the region %q, want 7, the current start's", got)
	}
	sel := headSelection(t, s)
	want0 := []string{"ENGINE lock up", "ENGINE resume", "ENGINE check-stack", "ENGINE start up", sel + "up -d", sel + "ps -q cyfr",
		"inspect --format {{.State.StartedAt}} c0ffee", sel + "logs --no-color --no-log-prefix --since " + linkStartedAt + " cyfr",
		sel + "logs --no-color --no-log-prefix link", sel + "ps -a -q link", "inspect --format " + heldRegionFormat + " c0ffee",
		sel + "up -d --no-deps link", sel + "exec -T cyfr bin/cyfr rpc " + linkExpr}
	if log := s.log(); !slices.Equal(log, want0) {
		t.Errorf("cyfr up ran\n%s\nwant\n%s", strings.Join(log, "\n"), strings.Join(want0, "\n"))
	}
	if got := envAssignments(filepath.Join(s.fake, "up-no-deps.env"))[link.RegionVar]; got != "7" {
		t.Errorf("the link container was made again over a .env holding the region %q, want 7", got)
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}

	// A later start: the region stays as it was written, and the link's
	// own QR code is drawn.
	s.answer("logs.out", "booting\n")
	s.answer("logs-link.out", "CYFR_LINK_REGION=9\n")
	s.answer("inspect-env.out", "running CYFR_LINK_REGION=7\n")
	before := len(s.log())
	out.Reset()
	if err := runUp(context.Background(), &out); err != nil {
		t.Fatalf("cyfr up: %v", err)
	}
	want = "CYFR server started.\n  Prism on this computer: " + testPrivate + "/\n  Prism in a browser:     https://cyfr.example.com/\n" +
		linkSaid(t, reachLine, l.String())
	if out.String() != want {
		t.Errorf("a later cyfr up printed\n%s\nwant\n%s", out.String(), want)
	}
	if got := envAssignments(".env")[link.RegionVar]; got != "7" {
		t.Errorf("a later start left the region %q, want 7 kept", got)
	}
	if slices.ContainsFunc(s.log()[before:], func(line string) bool {
		return strings.HasSuffix(line, " logs --no-color --no-log-prefix link") || strings.HasSuffix(line, " up -d --no-deps link")
	}) {
		t.Errorf("a later start read the link service's log for a region .env keeps, or made its container again:\n%s", strings.Join(s.log()[before:], "\n"))
	}
}

// A link that is not ready by the end of the wait never fails `cyfr up`:
// the start is said, then that it waits, for what and how long, then why
// the link is not ready yet and that `cyfr access link show` prints it
// once it is, and the command exits 0. A link
// service that has not reached its relay names no region, so nothing is
// written to .env and the endpoint is not asked; one that has, whose
// server holds no link yet, has its region kept all the same.
func TestUpSaysALinkThatIsNotReady(t *testing.T) {
	for _, c := range []struct {
		name, logs, rpc, rpcExit, why, region string
		asked                                 bool
	}{
		{name: "no relay", logs: "cyfr-link: cannot start: no relay answers\n", why: "the link service has not reached its relay"},
		{name: "no link yet", logs: "CYFR_LINK_REGION=7\n", rpc: linkMarker + "\n", why: "the link service has not given the server its link", region: "7", asked: true},
		{name: "a server that does not answer", logs: "CYFR_LINK_REGION=7\n", rpcExit: "1", why: "the server did not answer: exit status 1", region: "7", asked: true},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := linkScenario(t, "")
			s.answer("logs.out", "booting\n")
			s.answer("logs-link.out", c.logs)
			s.answer("rpc.out", c.rpc)
			s.answer("rpc.exit", cmp.Or(c.rpcExit, "0"))
			var out bytes.Buffer
			if err := runUp(context.Background(), &out); err != nil {
				t.Fatalf("cyfr up failed on a link that is not ready: %v", err)
			}
			want := "CYFR server started.\n  Prism on this computer: " + testPrivate + "/\n  Prism in a browser:     https://cyfr.example.com/\n" + waitLine +
				"The link for the CYFR app is not ready yet (" + c.why + "); `cyfr access link show` prints it once it is.\n"
			if out.String() != want {
				t.Errorf("cyfr up printed\n%s\nwant\n%s", out.String(), want)
			}
			if got := envAssignments(".env")[link.RegionVar]; got != c.region {
				t.Errorf(".env holds the region %q, want %q", got, c.region)
			}
			if asked := slices.ContainsFunc(s.log(), func(line string) bool { return strings.Contains(line, " rpc ") }); asked != c.asked {
				t.Errorf("the endpoint asked %v, want %v", asked, c.asked)
			}
			if holder := s.engine.held(); holder != "" {
				t.Errorf("the lock is still held, by %s", holder)
			}
		})
	}
}

// Ctrl-C, which ends the command's context, ends `cyfr up`'s wait for the
// link at once, whatever is left of its minute: the start is said, then the
// wait, then that the link is not ready because the wait was stopped, and
// the command exits 0 with the lock released, the stack as the start left
// it.
func TestUpsWaitForTheLinkEndsAtCtrlC(t *testing.T) {
	s := linkScenario(t, "")
	linkWait = time.Minute
	s.answer("logs.out", "booting\n")
	s.answer("logs-link.out", "cyfr-link: starting\n")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	out := &cancelAt{at: waitLine, cancel: cancel}
	began := time.Now()
	if err := runUp(ctx, out); err != nil {
		t.Fatalf("cyfr up stopped in its wait answered %v", err)
	}
	if took := time.Since(began); took > 10*time.Second {
		t.Errorf("cyfr up's wait ended %v after Ctrl-C's start, not at once", took)
	}
	want := "CYFR server started.\n  Prism on this computer: " + testPrivate + "/\n  Prism in a browser:     https://cyfr.example.com/\n" + waitLine +
		"The link for the CYFR app is not ready yet (the wait for it was stopped); `cyfr access link show` prints it once it is.\n"
	if out.String() != want {
		t.Errorf("cyfr up printed\n%s\nwant\n%s", out.String(), want)
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// cancelAt is output that ends a context once at is written to it, as
// Ctrl-C would end it once the person reads that line.
type cancelAt struct {
	bytes.Buffer
	at     string
	cancel func()
}

func (c *cancelAt) Write(p []byte) (int, error) {
	n, err := c.Buffer.Write(p)
	if strings.Contains(c.String(), c.at) {
		c.cancel()
	}
	return n, err
}

// A link is printed only once the link container holds the region .env
// keeps: a container that runs without it, as one made before .env held
// it, which a command interrupted between the two leaves, is made again
// with it by the next command that reads the link, here `cyfr access link
// show`, before the link is read; one that holds it, and one that is
// stopped, whose next start by cyfr makes it from .env, are left alone. A
// container that is not made again prints no link.
func TestTheLinkContainerHoldsTheKeptRegion(t *testing.T) {
	notReady := func(why string) string {
		return "The link for the CYFR app is not ready yet (" + why + "). Run `cyfr access link show` again in a minute; `cyfr up` starts CYFR if it is stopped."
	}
	for _, c := range []struct {
		name, container, upExit string
		remade, asked           bool
		err                     string
	}{
		{name: "running without the region", container: "running CYFR_LINK_REGION=", remade: true, asked: true},
		{name: "restarting without the region", container: "restarting CYFR_LINK_REGION=", remade: true, asked: true},
		{name: "holding the region", container: "running CYFR_LINK_REGION=7", asked: true},
		{name: "stopped without the region", container: "exited CYFR_LINK_REGION=", asked: true},
		{name: "not made again", container: "running CYFR_LINK_REGION=", upExit: "1", remade: true,
			err: notReady("the link service could not be started again on its relay region 7: exit status 1")},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := linkScenario(t, "CYFR_LINK_REGION=7\n")
			l := serverLink(t)
			s.answer("rpc.out", linkText(l))
			s.answer("logs.out", "booting\n")
			s.answer("inspect-env.out", c.container+"\n")
			s.answer("up-no-deps.exit", cmp.Or(c.upExit, "0"))
			var out bytes.Buffer
			err := runLink(context.Background(), "show", false, &out)
			switch {
			case c.err == "" && (err != nil || out.String() != linkSaid(t, reachLine, l.String())):
				t.Errorf("show answered %v:\n%s", err, out.String())
			case c.err != "" && (err == nil || err.Error() != c.err || out.Len() != 0):
				t.Errorf("show answered %v, want %q, and printed\n%s", err, c.err, out.String())
			}
			log := s.log()
			up := slices.Index(log, headSelection(t, s)+"up -d --no-deps link")
			rpc := slices.IndexFunc(log, func(line string) bool { return strings.Contains(line, " rpc ") })
			if remade := up >= 0; remade != c.remade || remade && rpc >= 0 && rpc < up {
				t.Errorf("the container was made again %v, want %v, and before the link was read:\n%s", remade, c.remade, strings.Join(log, "\n"))
			}
			if asked := rpc >= 0; asked != c.asked {
				t.Errorf("the endpoint asked %v, want %v", asked, c.asked)
			}
			if slices.ContainsFunc(log, func(line string) bool { return strings.HasSuffix(line, " logs --no-color --no-log-prefix link") }) {
				t.Errorf("show read the link service's log for a region .env keeps:\n%s", strings.Join(log, "\n"))
			}
			if got := envAssignments(".env")[link.RegionVar]; got != "7" {
				t.Errorf(".env holds the region %q, want 7 kept", got)
			}
			if holder := s.engine.held(); holder != "" {
				t.Errorf("the lock is still held, by %s", holder)
			}
		})
	}
}

// A command that sees the region for the first time leaves the link
// container holding it however the command ends: an end of its context,
// as Ctrl-C ends it, once .env holds the region and while the container is
// being read, neither cuts the read short nor keeps the container from
// being made again with the region.
func TestARegionSeenIsHeldThoughTheCommandEnds(t *testing.T) {
	s := linkScenario(t, "")
	s.answer("rpc.out", linkText(serverLink(t)))
	s.answer("logs.out", "booting\n")
	s.answer("logs-link.out", "CYFR_LINK_REGION=7\n")
	s.answer("inspect-env.out", "running CYFR_LINK_REGION=\n")
	s.answer("ps.block", "")
	sel := headSelection(t, s)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ended := make(chan error, 1)
	go func() { ended <- runLink(ctx, "show", false, &bytes.Buffer{}) }()
	deadline := time.Now().Add(20 * time.Second)
	for !slices.Contains(s.log(), sel+"ps -a -q link") {
		if time.Now().After(deadline) {
			t.Fatalf("show never read the link container:\n%s", strings.Join(s.log(), "\n"))
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: the poll of a wait bounded by deadline
	}
	if got := envAssignments(".env")[link.RegionVar]; got != "7" {
		t.Fatalf(".env holds the region %q as the container is read, want 7", got)
	}
	cancel()
	// A read the end cut short would end the command now; one that holds
	// waits for its answer.
	select {
	case err := <-ended:
		t.Fatalf("the command ended (%v) with its read of the container cut short", err)
	case <-time.After(2 * time.Second):
	}
	s.answer("ps.release", "")
	<-ended
	if !slices.Contains(s.log(), sel+"up -d --no-deps link") {
		t.Errorf("the link container was not made again with the region:\n%s", strings.Join(s.log(), "\n"))
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// `cyfr access link off|on` is a change of the link alone through the
// engine's switch, as `cyfr access browser` makes one: shown first, the
// browser address kept, CYFR_LINK=on written by on and removed by off.
// Once the link is on and CYFR runs it ends on the link; off says the
// application no longer reaches the server.
func TestAccessLinkTurnsOffAndOn(t *testing.T) {
	s := linkScenario(t, "CYFR_LINK_REGION=7\n")
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	s.answer("logs.out", "booting\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}}
	reached := "by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine"

	var out bytes.Buffer
	if err := runLink(context.Background(), "off", true, &out); err != nil {
		t.Fatalf("cyfr access link off: %v\n%s", err, out.String())
	}
	want := "CYFR will be reached " + reached + ".\n  Link for the CYFR app: on → off\n" +
		"Done. CYFR is reached " + reached + ".\n" +
		"The CYFR app no longer reaches this server through its link.\n"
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
	if err := runLink(context.Background(), "on", true, &out); err != nil {
		t.Fatalf("cyfr access link on: %v\n%s", err, out.String())
	}
	want = "CYFR will be reached " + reached + ".\n  Link for the CYFR app: off → on\n" +
		"Done. CYFR is reached " + reached + ".\n" + linkSaid(t, reachLine, l.String())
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
// not as cyfr init mints it, is refused before anything stops, with or
// without a terminal, naming the setting and how to set it: nothing is
// switched and .env is left as it was.
func TestAccessLinkOnRefusesAMissingControlKey(t *testing.T) {
	s := linkScenario(t, "")
	s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}}
	const refused = "The link for the CYFR app cannot be turned on: CYFR_LINK_SECRET in .env, the link service's key to cyfr's control channel, is not 64 lowercase hexadecimal digits. Nothing was changed. `cyfr init` mints it for a new CYFR; set it with `openssl rand -hex 32`, then run `cyfr access link on` again."
	for _, env := range []string{scenarioEnv, scenarioEnv + "CYFR_LINK_SECRET=" + strings.ToUpper(linkSecret) + "\n"} {
		s.edit(".env", env)
		for _, yes := range []bool{true, false} {
			var out bytes.Buffer
			if err := runLink(context.Background(), "on", yes, &out); err == nil || err.Error() != refused || out.Len() != 0 {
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
	err := runLink(context.Background(), "on", true, &bytes.Buffer{})
	if err == nil || err.Error() != "The link for the CYFR app is on already. Nothing was changed." {
		t.Errorf("a link on already answered %v", err)
	}
	var shown bytes.Buffer
	locks := s.engine.locks
	err = runLink(context.Background(), "off", false, &shown)
	if !errors.Is(err, errNoTerminal) || s.engine.locks != locks || !strings.HasSuffix(shown.String(), "  Link for the CYFR app: on → off\n") {
		t.Errorf("no terminal answered %v after\n%s", err, shown.String())
	}
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("no\n")
	var declined bytes.Buffer
	if err := runLink(context.Background(), "off", false, &declined); err != nil || !strings.HasSuffix(declined.String(), "Make this change? (yes/no) [no]: Nothing changed.\n") {
		t.Errorf("a declined change answered %v:\n%s", err, declined.String())
	}
	if len(s.engine.switches) != 0 || read(t, ".env") != before {
		t.Errorf("an unmade change switched %+v", s.engine.switches)
	}
	if err := runLink(context.Background(), "sideways", true, &bytes.Buffer{}); err == nil || !strings.Contains(err.Error(), `"sideways" is none of them`) {
		t.Errorf("an unknown verb answered %v", err)
	}
}

// `cyfr access link show` prints the link the endpoint holds with its QR
// code, read once under the lock; the setup link while no one is set up;
// and fails saying so for a link that is off or not ready yet.
func TestAccessLinkShow(t *testing.T) {
	s := linkScenario(t, "CYFR_LINK_REGION=7\n")
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	s.answer("logs.out", "booting\n")
	var out bytes.Buffer
	if err := runLink(context.Background(), "show", false, &out); err != nil || out.String() != linkSaid(t, reachLine, l.String()) {
		t.Errorf("show answered %v:\n%s", err, out.String())
	}
	s.answer("logs.out", notSetUp)
	out.Reset()
	if err := runLink(context.Background(), "show", false, &out); err != nil || out.String() != linkSaid(t, setupLine, l.String()+"/setup#"+linkSetupToken) {
		t.Errorf("show on a CYFR no one is set up on answered %v:\n%s", err, out.String())
	}
	s.answer("rpc.out", linkMarker+"\n")
	err := runLink(context.Background(), "show", false, &bytes.Buffer{})
	if err == nil || err.Error() != "The link for the CYFR app is not ready yet (the link service has not given the server its link). Run `cyfr access link show` again in a minute; `cyfr up` starts CYFR if it is stopped." {
		t.Errorf("show of a link not ready answered %v", err)
	}
	if n := strings.Count(strings.Join(s.log(), "\n"), " rpc "); n != 3 {
		t.Errorf("show asked the endpoint %d times over three shows, want once each", n)
	}
	s.edit(".env", scenarioEnv)
	err = runLink(context.Background(), "show", false, &bytes.Buffer{})
	if err == nil || !strings.HasPrefix(err.Error(), "The link for the CYFR app is off") {
		t.Errorf("show of a link that is off answered %v", err)
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// `cyfr access link rotate` mints a new tunnel key, as init does, and
// writes both halves to .env under the lock: a new public half, 64
// lowercase hex, whose private address the change named, beside the key
// it is the public half of, after what an address change breaks, this
// CYFR having booted with someone set up on it. A running CYFR is held
// before the write and started again after it, which closes the hold, and
// the new link is printed; a stopped one is left stopped.
func TestAccessLinkRotateMintsANewKey(t *testing.T) {
	s := linkScenario(t, "CYFR_LINK_REGION=7\nCYFR_LINK_KEY=privkey:"+strings.Repeat("1", 64)+",psk:"+strings.Repeat("2", 64)+"\n")
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	s.answer("logs.out", "booting\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}}
	oldKey := envAssignments(".env")[link.KeyVar]
	before := read(t, ".env")
	var out bytes.Buffer
	// With no terminal and no --yes the change is shown, the address it
	// would take unnamed, and not made.
	if err := runLink(context.Background(), "rotate", false, &out); !errors.Is(err, errNoTerminal) || read(t, ".env") != before ||
		out.String() != "This gives CYFR a new tunnel key. Its private address changes from "+testPrivate+" to a new one, and its link changes, so every installation of the CYFR app must be given the new link; each stays on the device list.\n"+addressBreaks() {
		t.Errorf("rotate with no terminal answered %v and printed\n%s", err, out.String())
	}
	out.Reset()
	if err := runLink(context.Background(), "rotate", true, &out); err != nil {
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
	p, _ := link.ParsePublic(public)
	next := p.Address(4000)
	want := "This gives CYFR a new tunnel key. Its private address changes from " + testPrivate + " to " + next + ", and its link changes, so every installation of the CYFR app must be given the new link; each stays on the device list.\n" +
		addressBreaks() + "Done. CYFR's private address is " + next + " now, and its link is new: give every installation of the CYFR app the new link.\n" +
		linkSaid(t, reachLine, l.String())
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
	if err := runLink(context.Background(), "rotate", true, &out); err != nil {
		t.Fatalf("cyfr access link rotate: %v", err)
	}
	if envAssignments(".env")[link.PublicVar] == public {
		t.Error("a second rotate kept the public half")
	}
	restarted := slices.ContainsFunc(s.log()[mark:], func(line string) bool {
		return strings.HasPrefix(line, "ENGINE hold") || strings.HasPrefix(line, "ENGINE start")
	})
	if restarted || !strings.Contains(out.String(), "CYFR is not running; `cyfr up` starts it and prints the link for the CYFR app.\n") {
		t.Errorf("a rotate of a stopped CYFR ran\n%s\nand printed\n%s", strings.Join(s.log()[mark:], "\n"), out.String())
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// A rotate is a change of the private address, so before it is made it
// lists what an address change breaks, the engine's own list cyfr access
// browser prints (access.AddressChanges), and what this computer's own
// screens do: unless no one can be signed in at the old address, a CYFR
// that never booted here or, read under the lock, one whose log says no
// one is set up on it. With no terminal, unlocked, the log is not read and
// the list is shown.
func TestAccessLinkRotateSaysWhatAnAddressChangeBreaks(t *testing.T) {
	s := linkScenario(t, "CYFR_LINK_REGION=7\n")
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	s.answer("logs.out", "booting\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}}
	if err := os.MkdirAll("data", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join("data", "cyfr.db"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	breaks := addressBreaks()
	if !strings.Contains(breaks, "Every browser and CYFR app signed in at the address that goes signs in again") {
		t.Fatalf("the engine's list says nothing of the sign-ins at the address that goes:\n%s", breaks)
	}
	from := envAssignments(".env")[link.PublicVar]
	shown := func(to string) string {
		return "This gives CYFR a new tunnel key. Its private address changes from " + testPrivate + " to " + to + ", and its link changes, so every installation of the CYFR app must be given the new link; each stays on the device list.\n"
	}

	var out bytes.Buffer
	if err := runLink(context.Background(), "rotate", false, &out); !errors.Is(err, errNoTerminal) || out.String() != shown("a new one")+breaks {
		t.Errorf("rotate with no terminal answered %v and printed\n%s", err, out.String())
	}
	out.Reset()
	if err := runLink(context.Background(), "rotate", true, &out); err != nil {
		t.Fatalf("cyfr access link rotate: %v\n%s", err, out.String())
	}
	p, _ := link.ParsePublic(envAssignments(".env")[link.PublicVar])
	if want := shown(p.Address(4000)) + breaks; !strings.HasPrefix(out.String(), want) || envAssignments(".env")[link.PublicVar] == from {
		t.Errorf("rotate printed\n%s\nwant it to begin\n%s", out.String(), want)
	}

	// No one set up: nothing is signed in at the old address.
	s.answer("logs.out", notSetUp)
	out.Reset()
	if err := runLink(context.Background(), "rotate", true, &out); err != nil {
		t.Fatalf("cyfr access link rotate: %v", err)
	}
	if strings.Contains(out.String(), "The address changes, so:") {
		t.Errorf("a rotate of a CYFR no one is set up on listed what an address change breaks:\n%s", out.String())
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// addressBreaks is what a rotate prints of what an address change breaks:
// the engine's list, the line on accounts, and this computer's screens.
func addressBreaks() string {
	breaks := "The address changes, so:\n"
	for i, change := range access.AddressChanges() {
		breaks += "  " + strconv.Itoa(i+1) + ". " + change + "\n"
	}
	return breaks + access.AccountsUnchanged + "\n" +
		"On this computer, a page open at the old address is signed out at its next request: the box's screen opens This box at the new one, and the CYFR app's entry for the old one names the new address to connect to.\n"
}

// `cyfr access status` says whether the link is on, and with it on no
// longer says only this computer reaches CYFR.
func TestAccessStatusSaysTheLink(t *testing.T) {
	s := newAccessProject(t)
	for _, c := range []struct {
		profiles []string
		who      string
		link     string
	}{
		{[]string{access.ProfileLink}, "this computer, and the CYFR app on the devices you approve", "on"},
		{[]string{}, "only this computer", "off"},
	} {
		head := access.Head{Browser: access.BrowserNone, Host: "localhost", Port: 4000, Profiles: c.profiles}
		s.status = access.Status{Head: head, Words: access.Describe(head, testPrivate)}
		var out bytes.Buffer
		if err := runAccessStatus(context.Background(), &out); err != nil {
			t.Fatal(err)
		}
		for _, line := range []string{"  Who can reach CYFR: " + c.who + "\n", "  Link for the CYFR app: " + c.link + "\n"} {
			if !strings.Contains(out.String(), line) {
				t.Errorf("the status lacks %q:\n%s", line, out.String())
			}
		}
	}
}
