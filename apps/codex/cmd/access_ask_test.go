// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/coder/websocket"
	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/repotest"
)

// appSetup is how a first start says its setup link, with token, for the CYFR
// app, by the private link l, and what that link goes through, where the app is the
// way that was chosen: before a browser.
func appSetup(l link.Link, token string) string {
	return "\nIn " + inTheApp(l, token) + "\nOr, in a browser:\n"
}

// appAfter is the same after a browser, which was chosen.
func appAfter(l link.Link, token string) string { return "\nOr in " + inTheApp(l, token) }

func inTheApp(l link.Link, token string) string {
	return "the CYFR app, on any computer, paste this under Add a CYFR to set up its first administrator:\n\n" + l.String() + "/setup#" + token + "\n\nKeep it to yourself: the first person to use it becomes an administrator of this CYFR, from anywhere. It is good for an hour.\nThe app: https://github.com/cyfrworks/cyfr#the-cyfr-app\n" + throughTailscale + "\n"
}

// setupAgain is how cyfr setup-link says the setup link, with token, for the CYFR
// app, by the private link l, after a browser.
func setupAgain(l link.Link, token string) string {
	return strings.Replace(appAfter(l, token), "set up its first administrator", "become an administrator of this CYFR", 1)
}

// throughTailscale is what is said, beside the setup link, of a private link
// through Tailscale's relays.
const throughTailscale = "The private link goes through Tailscale's relays, which see who connects and from where, but never what. Turn it off with `cyfr access link off`."

// Each answer to the question of a CYFR's first start is what it starts with,
// the private link on with every one: .env has it before anything runs, so CYFR
// starts once, and the setup link is said for the CYFR app and at the address
// chosen. The link is said there and nowhere before. Enter is no browser. A
// wrong number is asked again, an address pasted whole is read as its domain,
// and only what joins a tailnet asks once more.
func TestEachAnswerOfTheFirstStartIsWhatItStartsWith(t *testing.T) {
	for _, c := range []struct {
		name    string
		answers []string
		target  access.Target
		host    string
		joins   int
	}{
		{"Enter", []string{""}, access.Target{Browser: access.BrowserNone, Link: access.LinkOn}, "localhost", 0},
		{"only the app", []string{"1"}, access.Target{Browser: access.BrowserNone, Link: access.LinkOn}, "localhost", 0},
		{"Tailscale", []string{"2", "yes"}, access.Target{Browser: access.BrowserTailnet, Link: access.LinkOn}, "cyfr.tail1234.ts.net", 1},
		{"a domain", []string{"9", "3", "cyfr", "https://CYFR.example.com/"}, access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com", Link: access.LinkOn}, "cyfr.example.com", 0},
		{"their own proxy", []string{"4", "cyfr.example.com:8443"}, access.Target{Browser: access.BrowserProxy, Domain: "cyfr.example.com:8443", Hops: "1", Link: access.LinkOn}, "cyfr.example.com:8443", 0},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			l := serverLink(t)
			s.answer("rpc.out", linkText(l))
			out, err := firstUp(t, true, c.answers...)
			if err != nil {
				t.Fatalf("cyfr up: %v\n%s", err, out)
			}
			if s.engine.starts != 1 || len(s.engine.joins) != c.joins || len(s.engine.switches) != 1 || s.engine.switches[0].Target != c.target {
				t.Fatalf("started %d times, joined %v and switched %+v, want one switch to %+v\n%s", s.engine.starts, s.engine.joins, s.engine.switches, c.target, out)
			}
			if env := s.engine.under[0].env; !strings.Contains(env, "\nCYFR_LINK=on\n") || !strings.Contains(env, "\nCYFR_BROWSER="+c.target.Browser+"\n") || !strings.Contains(env, "\nCYFR_HOST="+c.host+"\n") {
				t.Errorf("it started under\n%s", env)
			}
			// The way that was chosen comes first, and nothing that opens before it.
			at := appSetup(l, setupTokenOf(t)) + strings.TrimPrefix(setHere(projectPrivate(t), setupTokenOf(t)), "\n")
			if c.target.Browser != access.BrowserNone {
				on := ""
				if c.target.Browser == access.BrowserTailnet {
					on = " on your phone or laptop, with Tailscale on,"
				}
				at = strings.TrimSuffix(hereAnd(projectPrivate(t), "https://"+c.host, setupTokenOf(t), on), lostLink) + appAfter(l, setupTokenOf(t)) + lostLink
			}
			if !strings.Contains(out, "CYFR is running.\n"+at+onceSetUp+"\n  Open on this computer: "+projectPrivate(t)+"/\n") {
				t.Errorf("the setup link is not said as\n%s\nbut:\n%s", at, out)
			}
			if n := strings.Count(out, waysAsked); n != 1 {
				t.Errorf("it asked %d times", n)
			}
			if before, _, _ := strings.Cut(out, "CYFR is running."); strings.Contains(before, "private link") {
				t.Errorf("it speaks of the link before it has one:\n%s", before)
			}
			if holder := s.engine.held(); holder != "" {
				t.Errorf("the lock is still held, by %s", holder)
			}
		})
	}
}

// No terminal, and an input that ends before an answer, each leave CYFR to this
// computer alone, and its link, which speaks to somebody else's servers, off.
func TestWithoutAnAnswerTheLinkStaysOff(t *testing.T) {
	for name, c := range map[string]struct {
		terminal bool
		input    io.Reader
	}{
		"no terminal":        {false, noInput{t}},
		"an input that ends": {true, strings.NewReader("")},
	} {
		t.Run(name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			askTerminal, askInput = func() bool { return c.terminal }, c.input
			out, err := runCommand(t, t.Context(), "up", "--no-pull")
			if err != nil || s.engine.starts != 1 || len(s.engine.switches) != 0 {
				t.Fatalf("cyfr up answered %v, started %d times and switched %+v\n%s", err, s.engine.starts, s.engine.switches, out)
			}
			if on, _ := projectEnv(t).value("CYFR_LINK"); on != "" || accessOf(t) != access.BrowserNone || strings.Contains(out, "cyfr://") {
				t.Errorf(".env has CYFR_LINK=%s at %s:\n%s", on, accessOf(t), out)
			}
			if asked := strings.Contains(out, waysAsked); asked != c.terminal {
				t.Errorf("asked: %v, want %v\n%s", asked, c.terminal, out)
			}
		})
	}
}

// The question is the first start's alone, and only where no way is on: a CYFR
// that started once, and one whose .env has a way, are asked nothing and start
// as they are. One whose first start failed is asked again.
func TestOnlyAFirstStartWithNoWayAsks(t *testing.T) {
	for name, c := range map[string]struct {
		started bool
		env     map[string]string
		asks    bool
	}{
		"started before, no way on":    {started: true},
		"never started, its link on":   {env: map[string]string{"CYFR_LINK": "on"}},
		"never started, at a domain":   {env: map[string]string{"CYFR_BROWSER": "domain", "CYFR_HOST": "cyfr.example.com", "CYFR_PUBLIC_URL": "https://cyfr.example.com"}},
		"never started, no way on yet": {asks: true},
	} {
		t.Run(name, func(t *testing.T) {
			s := newAccessProject(t)
			if c.started {
				if err := os.MkdirAll("data/home", 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(databaseFile, nil, 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if c.env != nil {
				if err := access.EditEnvFile(".env", c.env, nil); err != nil {
					t.Fatal(err)
				}
			}
			before := read(t, ".env")
			askTerminal = func() bool { return true }
			askInput = noInput{t}
			if c.asks {
				askInput = strings.NewReader("")
			}
			var out bytes.Buffer
			if err := askFirstWay(t.Context(), &out, false); err != nil {
				t.Fatal(err)
			}
			if asked := out.Len() > 0; asked != c.asks || read(t, ".env") != before || len(s.switches) != 0 {
				t.Errorf("asked: %v, want %v; switched %+v, .env changed: %v\n%s", asked, c.asks, s.switches, read(t, ".env") != before, out.String())
			}
		})
	}
}

// A way that did not come to be is said in its own words, and the question
// is asked again. An input that ends there starts CYFR as it is.
func TestAWayThatFailsIsAskedAgain(t *testing.T) {
	const again = "\n" + waysAsked + "Choose [1]: "
	for _, c := range []struct {
		name    string
		set     func(s *fakeStack)
		answers []string
		said    string
	}{
		{"a change that fails", func(s *fakeStack) { s.switchErr = errors.New("the address could not be installed") }, []string{"3", "cyfr.example.com"}, "the address could not be installed\n" + again},
		{"a tailnet not joined", func(*fakeStack) {}, []string{"2", "no"}, "Nothing changed.\n" + again},
		{"no domain given", func(*fakeStack) {}, []string{"3", ""}, "Nothing changed.\n" + again},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			c.set(s.engine)
			askTerminal, askInput = func() bool { return true }, strings.NewReader(answersText(c.answers))
			out, err := runCommand(t, t.Context(), "up", "--no-pull")
			if err != nil || s.engine.starts != 1 || accessOf(t) != access.BrowserNone || !strings.Contains(out, c.said) {
				t.Errorf("cyfr up answered %v and started %d times, at %s; want it to say\n%s\nit said\n%s", err, s.engine.starts, accessOf(t), c.said, out)
			}
		})
	}
}

// A Ctrl-C at the wait for Tailscale's approval before CYFR's first start is an
// answer, as the waiting line says: the join is cancelled, and CYFR starts once as it
// does with no browser, its link on unless somebody turned it off. Only the first is
// one. Anything else that ends the command there ends it, and starts nothing.
func TestCtrlCAtTheApprovalLeavesTailscaleOut(t *testing.T) {
	const waits = "Waiting for the approval. Ctrl-C leaves Tailscale out: CYFR then starts without it, and `cyfr access` adds it any time later.\n"
	for name, c := range map[string]struct {
		off, joined, ends bool
		link, said        string
	}{
		"left out":                    {link: access.LinkOn},
		"left out, the link off":      {off: true, link: access.LinkOff, said: linkIsOff},
		"left out as it was approved": {joined: true, link: access.LinkOn, said: "This machine had joined your tailnet as cyfr.tail1234.ts.net just before.\n"},
		"the command ended":           {ends: true},
	} {
		t.Run(name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			s.answer("rpc.out", linkText(serverLink(t)))
			stubLauncher(t, false, nil)
			askTerminal, askInput = func() bool { return true }, typed(t, "2", "yes")
			ctx, end := context.WithCancel(t.Context())
			defer end()
			s.engine.join = func(waits context.Context, r access.JoinRequest) (access.Receipt, error) {
				if takesCtrlC.Load() != nil {
					t.Error("a Ctrl-C is an answer before anything waits for one")
				}
				if c.off {
					if err := access.EditEnvFile(".env", map[string]string{"CYFR_LINK": access.LinkOff}, nil); err != nil {
						t.Error(err)
					}
				}
				r.OnAuthURL("https://login.tailscale.com/a/approve-test")
				if takes := *takesCtrlC.Load(); c.ends {
					end()
				} else if !takes() || takes() {
					t.Error("not the first Ctrl-C alone is taken")
				}
				<-waits.Done()
				if c.joined {
					rec := okReceipt("join")
					rec.Payload = map[string]string{"join_id": "j1", "name": "cyfr.tail1234.ts.net"}
					return rec, nil
				}
				return access.Receipt{}, waits.Err()
			}
			out, err := runCommand(t, ctx, "up", "--no-pull")
			if !strings.Contains(out, waits) || takesCtrlC.Load() != nil {
				t.Errorf("it waits with other words, or a Ctrl-C is an answer still:\n%s", out)
			}
			if c.ends {
				if ExitStatus(err) != exitInterrupted || s.engine.starts != 0 || len(s.engine.switches) != 0 {
					t.Errorf("the ended command answered %v, started %d times and switched %+v", err, s.engine.starts, s.engine.switches)
				}
				return
			}
			if link, _ := projectEnv(t).value("CYFR_LINK"); err != nil || s.engine.starts != 1 || accessOf(t) != access.BrowserNone || link != c.link || (s.engine.cancels == 0) != c.joined {
				t.Errorf("cyfr up answered %v, started %d times at %s with the link %q, and cancelled %d joins:\n%s", err, s.engine.starts, accessOf(t), link, s.engine.cancels, out)
			}
			if !strings.Contains(out, c.said) || !strings.Contains(out, "\nTailscale is left out, and CYFR starts without it. `cyfr access` adds it any time later.\n") || strings.Count(out, waysAsked) != 1 {
				t.Errorf("it said\n%s", out)
			}
		})
	}
}

// An interrupt at the question starts nothing and changes nothing of how CYFR
// is reached, and the next cyfr up goes on from there.
func TestAnInterruptAtTheFirstQuestionStartsNothing(t *testing.T) {
	s := newFirstRunScenario(t)
	in, asked := blockAfter(t)
	askTerminal = func() bool { return true }
	askInput = in
	err := interruptAt(t, asked, func(ctx context.Context) error {
		_, err := runCommand(t, ctx, "up", "--no-pull")
		return err
	})
	if ExitStatus(err) != exitInterrupted || !strings.Contains(fmt.Sprint(err), "has not started. Run 'cyfr up' to start it.") || s.engine.starts != 0 || len(s.engine.switches) != 0 {
		t.Errorf("the interrupted question answered %v, started %d times and switched %+v", err, s.engine.starts, s.engine.switches)
	}
}

// An interrupt at cyfr access's question leaves CYFR reached as it was.
func TestTheQuestionOfAccessEndsOnAnInterrupt(t *testing.T) {
	s := newAccessProject(t)
	in, asked := blockAfter(t)
	askInput = in
	err := interruptAt(t, asked, func(ctx context.Context) error { return runAccessAsk(ctx, &bytes.Buffer{}) })
	wantInterrupted(t, err, "Interrupted. How CYFR is reached was not changed.")
	if len(s.switches) != 0 {
		t.Errorf("the interrupted question switched %+v", s.switches)
	}
}

// cyfr access alone says how CYFR is reached and whom each way lets through,
// then asks the first start's question, where Enter keeps what is. The answer is
// the browser's way alone, shown and asked about first: of a CYFR that has started, a link that is off stays
// off, which is said where the app is to be the only way, and one that is on
// stays on.
func TestAccessAloneSaysHowCYFRIsReachedAndAsks(t *testing.T) {
	s := newAccessProject(t)
	bootedHere(t)
	askTerminal = func() bool { return true }
	at := func(answers ...string) string {
		t.Helper()
		askInput = typed(t, answers...)
		out, err := runCommand(t, t.Context(), "access")
		if err != nil {
			t.Fatalf("cyfr access, answered %q: %v\n%s", answers, err, out)
		}
		return out
	}
	want := "How this CYFR is reached, as .env says:\n  The CYFR app, by a private link: off.\n  A browser on other devices: off.\n  Address on this computer: " + projectPrivate(t) + "\n"
	if out := at(""); !strings.HasPrefix(out, want) || !strings.HasSuffix(out, "\n\n"+waysAsked+"Choose, or press Enter to keep it as it is: ") || len(s.switches) != 0 {
		t.Errorf("cyfr access switched %+v and said:\n%s", s.switches, out)
	}
	if out := at("1"); !strings.Contains(out, linkIsOff+"CYFR is already reached that way") || len(s.switches) != 0 {
		t.Errorf("what is already so switched %+v and said:\n%s", s.switches, out)
	}
	for _, c := range []struct {
		link    string
		answers []string
		browser string
		shown   string
	}{
		{"", []string{"3", "cyfr.example.com", "no"}, access.BrowserNone, "CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com"},
		{"", []string{"3", "cyfr.example.com", "yes"}, access.BrowserDomain, "Make this change? (yes/no) [no]: "},
		{"", []string{"1", "yes"}, access.BrowserNone, "  1. " + linkIsOff},
		{"on", []string{"3", "cyfr.example.com", "yes"}, access.BrowserDomain, "CYFR will be reached by the CYFR app, through its private link, and by anyone on the internet, who still has to sign in, at https://cyfr.example.com"},
		{"on", []string{"1", "yes"}, access.BrowserNone, "CYFR will be reached by the CYFR app, through its private link, and from this computer at "},
	} {
		if on, _ := projectEnv(t).value("CYFR_LINK"); on != c.link {
			if err := runLink(t.Context(), c.link, true, "", &bytes.Buffer{}); err != nil {
				t.Fatal(err)
			}
		}
		// What the engine lists of an address that goes has that sentence of the link, which is not said before it too.
		s.addressChanges = nil
		if strings.Contains(c.shown, linkIsOff) {
			s.addressChanges = []string{access.LinkStaysOff}
		}
		out := at(c.answers...)
		if on, _ := projectEnv(t).value("CYFR_LINK"); accessOf(t) != c.browser || on != c.link || !strings.Contains(out, c.shown) || strings.Contains(out, "CYFR's private link: ") || strings.Count(out, linkIsOff) != strings.Count(c.shown, linkIsOff) {
			t.Errorf("answered %q, CYFR is at %s with its link %q, want %s and %q, and it to show %q:\n%s", c.answers, accessOf(t), on, c.browser, c.link, c.shown, out)
		}
	}
}

// The private link comes with a way that is chosen at a terminal before CYFR's first
// start, by whichever command, where nobody has decided it yet. Turned off before that
// start, also where it was off all along, it stays off whatever is chosen later.
// Without a terminal nothing is turned on, and nor is it for a CYFR that has started.
func TestTheLinkComesWithAWayChosenBeforeTheFirstStart(t *testing.T) {
	browser := []string{"access", "browser", "domain", "--domain", "cyfr.example.com", "--yes"}
	for name, c := range map[string]struct {
		first    [][]string
		command  []string
		answers  []string
		terminal bool
		started  bool
		link     string
		browser  string
	}{
		"by the command":                     {nil, browser, nil, true, false, access.LinkOn, access.BrowserDomain},
		"by cyfr access":                     {nil, []string{"access"}, []string{"3", "cyfr.example.com", "yes"}, true, false, access.LinkOn, access.BrowserDomain},
		"by cyfr access, only the app":       {nil, []string{"access"}, []string{"1", "yes"}, true, false, access.LinkOn, access.BrowserNone},
		"with no terminal":                   {nil, browser, nil, false, false, "", access.BrowserDomain},
		"a CYFR that has started":            {nil, browser, nil, true, true, "", access.BrowserDomain},
		"turned off before":                  {[][]string{{"access", "link", "off", "--yes"}}, browser, nil, true, false, access.LinkOff, access.BrowserDomain},
		"turned on and off before":           {[][]string{{"access", "link", "on", "--yes"}, {"access", "link", "off", "--yes"}}, browser, nil, true, false, access.LinkOff, access.BrowserDomain},
		"turned off before, then asked":      {[][]string{{"access", "link", "off", "--yes"}}, []string{"up", "--no-pull"}, []string{"1"}, true, false, access.LinkOff, access.BrowserNone},
		"turned off before, then the domain": {[][]string{{"access", "link", "off", "--yes"}}, []string{"up", "--no-pull"}, []string{"3", "cyfr.example.com"}, true, false, access.LinkOff, access.BrowserDomain},
	} {
		t.Run(name, func(t *testing.T) {
			s := newAccessProject(t)
			if err := access.EditEnvFile(".env", map[string]string{"CYFR_LINK_SECRET": linkSecret}, nil); err != nil {
				t.Fatal(err)
			}
			if c.started {
				bootedHere(t)
			}
			askTerminal, askInput = func() bool { return c.terminal }, typed(t, c.answers...)
			for _, args := range c.first {
				if out, err := runCommand(t, t.Context(), args...); err != nil {
					t.Fatalf("cyfr %q: %v\n%s", args, err, out)
				}
			}
			out, err := runCommand(t, t.Context(), c.command...)
			if got := envAssignments(".env")["CYFR_LINK"]; err != nil && c.command[0] != "up" || got != c.link || accessOf(t) != c.browser {
				t.Errorf("it answered %v, the link is said %q and CYFR at %s, want %q and %s:\n%s", err, got, accessOf(t), c.link, c.browser, out)
			}
			if said := strings.Contains(out, "CYFR's private link: off → on\n"); said != (c.link == access.LinkOn) || len(s.switches) == 0 && c.browser != access.BrowserNone {
				t.Errorf("it says that it turns the link on: %v; switched %+v\n%s", said, s.switches, out)
			}
			if said := strings.Contains(out, linkIsOff); said != (c.link == access.LinkOff && c.browser == access.BrowserNone) {
				t.Errorf("it says that the link stays off: %v\n%s", said, out)
			}
		})
	}
}

// linkIsOff is what cyfr access says before CYFR is left to the CYFR app alone
// while its private link is off.
const linkIsOff = "CYFR's private link is off, so the CYFR app reaches CYFR only on this computer. `cyfr access link on` turns it on.\n"

// Enter at the address asked for keeps the one CYFR has, its certificate's email
// with it, so that nothing is changed.
func TestEnterKeepsTheDomainThatIs(t *testing.T) {
	s := newAccessProject(t)
	bootedHere(t)
	if err := runAccess(t.Context(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com", acmeEmail: "ops@example.com"}, true, io.Discard); err != nil {
		t.Fatal(err)
	}
	askTerminal = func() bool { return true }
	askInput = typed(t, "3", "")
	out, err := runCommand(t, t.Context(), "access")
	if err != nil || len(s.switches) != 1 || !strings.Contains(out, "CYFR is already reached that way, at https://cyfr.example.com") {
		t.Errorf("cyfr access answered %v and switched %+v:\n%s", err, s.switches, out)
	}
}

// A domain asked for while another program holds port 80 or 443 says so
// and offers the person's own proxy: yes makes that change, no changes
// nothing. Confirmed by --yes it says so and goes on, as Docker decides.
// CYFR's own Caddy on those ports is no such program. The private link comes with
// either, as this CYFR has never started (defaultLink).
func TestADomainWhosePortsAreTakenOffersTheProxy(t *testing.T) {
	const said = "Port 443 is used by another program on this machine, and to serve a domain itself CYFR needs ports 80 and 443.\n"
	for _, c := range []struct {
		name    string
		answers []string
		yes     bool
		caddy   bool
		said    bool
		target  *access.Target
	}{
		{"a proxy of theirs", []string{"yes", "yes", "no"}, false, false, true, &access.Target{Browser: access.BrowserProxy, Domain: "cyfr.example.com", Hops: "1", Link: access.LinkOn}},
		{"something else", []string{"no"}, false, false, true, nil},
		{"--yes", nil, true, false, true, &access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com", Link: access.LinkOn}},
		{"CYFR's own Caddy", []string{"yes"}, false, true, false, &access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com", Link: access.LinkOn}},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newAccessProject(t)
			saved := machine.portTaken
			t.Cleanup(func() { machine.portTaken = saved })
			machine.portTaken = func(port int) bool { return port == 443 }
			if c.caddy {
				s.status.Containers = []access.Container{{Service: "caddy", Name: "p-caddy-1", State: "running"}}
			}
			askTerminal = func() bool { return true }
			askInput = typed(t, c.answers...)
			var out bytes.Buffer
			if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com", again: "cyfr access"}, c.yes, &out); err != nil {
				t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
			}
			if strings.HasPrefix(out.String(), said) != c.said {
				t.Errorf("said the port is taken: %v, want %v:\n%s", !c.said, c.said, out.String())
			}
			var want []access.Target
			if c.target != nil {
				want = append(want, *c.target)
			}
			var got []access.Target
			for _, sw := range s.switches {
				got = append(got, sw.Target)
			}
			if !slices.Equal(got, want) {
				t.Errorf("switched to %+v, want %+v:\n%s", got, want, out.String())
			}
		})
	}
}

// The ports a domain is served on are .env's wherever they are named: what is
// looked at, what is said of a taken one, the menu, and what to free. A public
// certificate's need of 80 and 443 is said with them.
func TestADomainsPortsAreEnvs(t *testing.T) {
	s := newAccessProject(t)
	env := read(t, ".env")
	if err := os.WriteFile(".env", []byte(env+"CYFR_HTTP_PORT=8080\nCYFR_HTTPS_PORT=8443\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	saved := machine.portTaken
	t.Cleanup(func() { machine.portTaken = saved })
	machine.portTaken = func(port int) bool { return port == 443 || port == 8443 }
	askTerminal = func() bool { return true }
	askInput = typed(t, "no")
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com", again: "cyfr access"}, false, &out); err != nil {
		t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
	}
	for _, said := range []string{
		"Port 8443 is used by another program on this machine, and to serve a domain itself CYFR needs ports 8080 and 8443.\n",
		"Nothing changed. Free ports 8080 and 8443, then run `cyfr access` again.\n",
	} {
		if !strings.Contains(out.String(), said) {
			t.Errorf("it does not say %q:\n%s", said, out.String())
		}
	}
	if len(s.switches) != 0 {
		t.Errorf("it switched to %+v", s.switches)
	}
	askInput = typed(t, "3", "")
	out.Reset()
	if err := runAccessAsk(context.Background(), &out); err != nil || !strings.Contains(out.String(), "CYFR serves the domain on ports 8080 and 8443 of this machine. The domain's DNS has to name this machine.\n") {
		t.Errorf("cyfr access answered %v:\n%s", err, out.String())
	}
	out.Reset()
	printPreview(&out, access.Preview{New: access.Head{Browser: access.BrowserDomain, Host: "cyfr.example.com"}, NewWords: access.Words{Certificate: "What a certificate needs."}}, false)
	if !strings.Contains(out.String(), "\n  What a certificate needs.\n") {
		t.Errorf("the change is shown as\n%s", out.String())
	}
}

// Once no proxy serves CYFR, nginx's site in CYFR's folder goes, as cyfr wrote
// it. One the person changed is theirs, and is named. nginx's own copy is theirs
// either way.
func TestTheSiteOfAProxyThatIsNoMoreGoes(t *testing.T) {
	proxied := access.Head{Browser: access.BrowserProxy, Host: "cyfr.example.com", Publish: access.DefaultPublish}
	own := siteFile(nginxSite(proxied))
	const theirs = "nginx-site.conf, nginx's site for the address CYFR had, is still in CYFR's folder. Delete it once you no longer need it. Remove the copy in nginx's own folder yourself.\n"
	for name, c := range map[string]struct {
		held, said string
		stays      bool
	}{
		"as cyfr wrote it":          {own, "Removed nginx-site.conf, nginx's site for the address CYFR had. Remove the copy in nginx's own folder yourself.\n", false},
		"a line added":              {own + "# mine\n", theirs, true},
		"another name":              {strings.ReplaceAll(own, "cyfr.example.com", "mine.example.org"), theirs, true},
		"another way to it":         {strings.ReplaceAll(own, access.DefaultPublish, "127.0.0.1:5001"), theirs, true},
		"another port":              {strings.ReplaceAll(own, "listen 443", "listen 8443"), theirs, true},
		"its first line taken away": {own[strings.Index(own, "\n")+1:], theirs, true},
		"none":                      {"", "", false},
	} {
		t.Run(name, func(t *testing.T) {
			newAccessProject(t)
			if err := os.WriteFile(".env", []byte(scenarioEnv+"CYFR_TRUSTED_PROXY_HOPS=1\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := access.EditEnvFile(".env", map[string]string{"CYFR_BROWSER": access.BrowserProxy, "CYFR_PROXY_PUBLISH": access.DefaultPublish}, nil); err != nil {
				t.Fatal(err)
			}
			if c.held != "" {
				if err := os.WriteFile(nginxSiteFile, []byte(c.held), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			var out bytes.Buffer
			if err := runAccess(context.Background(), access.BrowserNone, accessOptions{}, true, &out); err != nil {
				t.Fatalf("cyfr access browser none: %v\n%s", err, out.String())
			}
			if strings.Contains(out.String(), nginxSiteFile) != (c.said != "") || !strings.Contains(out.String(), c.said) {
				t.Errorf("it said\n%s\nwant %q", out.String(), c.said)
			}
			if fileExists(nginxSiteFile) != c.stays {
				t.Errorf("the site is there: %v, want %v", !c.stays, c.stays)
			}
		})
	}
}

// A site that cyfr cannot tell to be gone is not said to be.
func TestASiteThatMayBeThereIsNotSaidToBeRemoved(t *testing.T) {
	t.Chdir(t.TempDir())
	if err := os.WriteFile(nginxSiteFile, []byte("a site\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	held := theFile(t, folderFile{name: nginxSiteFile})
	t.Cleanup(func() { looking = func(string) {} })
	looking = func(name string) {
		if err := errors.Join(os.Remove(name), os.Mkdir(name, 0o700)); err != nil {
			t.Fatal(err)
		}
	}
	var out strings.Builder
	dropNginxSite(&out, held, true)
	if !strings.Contains(out.String(), "is still in CYFR's folder") || strings.Contains(out.String(), "Removed") {
		t.Errorf("it said\n%s", out.String())
	}
}

// The site in CYFR's folder is for the CYFR that a proxy serves now, whichever way
// it came there: by the change, by a change that is finished later, and by the same
// change again. What the person changed in it stays, and the site is printed beside.
func TestTheSiteIsOfTheProxyThatIs(t *testing.T) {
	change := func(t *testing.T, name string) string {
		t.Helper()
		var out bytes.Buffer
		err := runAccess(t.Context(), access.BrowserProxy, accessOptions{domain: name, proxyHops: "1"}, true, &out)
		if r := (*access.Refusal)(nil); err != nil && !(errors.As(err, &r) && r.Code == "access_unchanged") {
			t.Fatalf("cyfr access browser proxy: %v\n%s", err, out.String())
		}
		return out.String()
	}
	site := func(name string) string {
		return nginxSite(access.Head{Host: name, Publish: access.DefaultPublish})
	}
	resumed := func(t *testing.T, s *updateScenario) string {
		t.Helper()
		s.engine.resume = []access.Receipt{okReceipt("switch")}
		defer func() { s.engine.resume = nil }()
		var out bytes.Buffer
		if err := runAccessResume(t.Context(), &out); err != nil {
			t.Fatalf("cyfr access --resume: %v\n%s", err, out.String())
		}
		return out.String()
	}
	const serve = "Your proxy must serve https://second.example.com and forward to 127.0.0.1:4001.\n"
	s := newUpdateScenario(t, shippedCompose(t), nil)
	change(t, "first.example.com")
	change(t, "second.example.com")
	own := siteFile(site("second.example.com"))
	if read(t, nginxSiteFile) != own {
		t.Errorf("a second proxy left the site\n%s", read(t, nginxSiteFile))
	}
	for name, was := range map[string]string{"none": "", "of the address before": siteFile(site("first.example.com"))} {
		if was == "" {
			s.lose(nginxSiteFile)
		} else {
			s.edit(nginxSiteFile, was)
		}
		if out := resumed(t, s); read(t, nginxSiteFile) != own || !strings.Contains(out, serve) || !strings.Contains(out, site("second.example.com")) {
			t.Errorf("with %s there, a change that was finished later printed\n%s\nand left\n%s", name, out, read(t, nginxSiteFile))
		}
	}
	if out := resumed(t, s); strings.Contains(out, "proxy_pass") {
		t.Errorf("of a site that is there already it printed\n%s", out)
	}
	if out := change(t, "second.example.com"); !strings.Contains(out, serve) || !strings.Contains(out, site("second.example.com")) {
		t.Errorf("the same change again printed\n%s", out)
	}
	// A person's own, for the same address or another.
	for i, name := range []string{"first.example.com", "second.example.com", "third.example.com", "second.example.com"} {
		// A certificate of their own, or the name alone.
		edited := strings.Replace(own, "/path/to/your/certificate.pem", "/etc/ssl/mine.pem", 1)
		if i > 1 {
			edited = strings.ReplaceAll(own, "second.example.com", "mine.example.org")
		}
		s.edit(nginxSiteFile, edited)
		if out := change(t, name); read(t, nginxSiteFile) != edited || !strings.Contains(out, site(name)) || !strings.Contains(out, nginxSiteFile+", so it stays as it is. Take from above what it lacks.") {
			t.Errorf("a change to %s of a folder with an edited site printed\n%s\nand left\n%s", name, out, read(t, nginxSiteFile))
		}
	}
	s.edit(nginxSiteFile, own+"# mine\n")
	if out := resumed(t, s); strings.Contains(out, "proxy_pass") {
		t.Errorf("of an edited site for the same address it printed\n%s", out)
	}
}

// The question of a first start goes by nothing that is asked while it is open: a
// CYFR that another terminal gave an address, or started, keeps what it has, and the
// start goes on with that.
func TestAFirstQuestionLeavesWhatWasChosenMeanwhile(t *testing.T) {
	for name, meanwhile := range map[string]func(t *testing.T){
		"another way": func(t *testing.T) {
			if err := access.EditEnvFile(".env", map[string]string{"CYFR_BROWSER": "domain", "CYFR_HOST": "first.example.com", "CYFR_PUBLIC_URL": "https://first.example.com"}, nil); err != nil {
				t.Fatal(err)
			}
		},
		"started as it was": bootedHere,
	} {
		t.Run(name, func(t *testing.T) {
			s := newAccessProject(t)
			if err := access.EditEnvFile(".env", map[string]string{"CYFR_LINK_SECRET": linkSecret}, nil); err != nil {
				t.Fatal(err)
			}
			askWith(t, true, typed(t, "1"))
			var kept string
			out := &doneAt{at: "Choose"}
			out.then = sync.OnceFunc(func() { meanwhile(t); kept = read(t, ".env") })
			if err := askFirstWay(t.Context(), out, false); err != nil {
				t.Fatal(err)
			}
			if kept == "" || read(t, ".env") != kept || len(s.switches) != 0 {
				t.Errorf("the answer made %d changes and left .env\n%s", len(s.switches), read(t, ".env"))
			}
			if said := out.String(); !strings.Contains(said, "How CYFR is reached was chosen elsewhere while this question was open, and it stays that way. `cyfr access` changes it.\n") || strings.Count(said, "Choose") != 1 {
				t.Errorf("it said\n%s", said)
			}
		})
	}
}

// README.md shows the question as cyfr asks it.
func TestTheReadmeAsksWhatCyfrAsks(t *testing.T) {
	if !strings.Contains(string(repotest.File(t, "README.md")), "\n```\n"+waysAsked+"```\n") {
		t.Errorf("README.md does not show the question as it is asked:\n%s", waysAsked)
	}
}

// README.md's nginx block is nginx's site as cyfr fills it in for the
// address the guide gives.
func TestTheReadmesNginxSiteIsTheTemplates(t *testing.T) {
	readme := string(repotest.File(t, "README.md"))
	site := nginxSite(access.Head{Host: "cyfr.example.com:8443", Publish: access.DefaultPublish})
	if strings.Count(readme, "```nginx\n") != 1 || !strings.Contains(readme, "```nginx\n"+site+"```\n") {
		t.Errorf("README.md's nginx block is not the template's; it must be:\n%s", site)
	}
}

// The site names no certificate that is there, and nginx loads nothing while it does
// not: the file says so at its top and at the two lines, whoever copies it without
// having read the terminal. The first start, before whose pulls the site was printed,
// ends on what is left to do, by the site's own path; one with no proxy says none of it.
func TestTheSiteSaysWhereTheCertificateGoes(t *testing.T) {
	const lines = "    # Put the paths of your own certificate and its key here.\n    ssl_certificate     /path/to/your/certificate.pem;\n    ssl_certificate_key /path/to/your/certificate.key;\n"
	for name, c := range map[string]struct {
		answers []string
		proxy   bool
	}{
		"their own proxy": {[]string{"4", "cyfr.example.com:8443"}, true},
		"a domain":        {[]string{"3", "cyfr.example.com"}, false},
	} {
		t.Run(name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			s.answer("rpc.out", linkText(serverLink(t)))
			out, err := firstUp(t, true, c.answers...)
			if err != nil {
				t.Fatalf("cyfr up: %v\n%s", err, out)
			}
			if !c.proxy {
				if strings.Contains(out, "ssl_certificate") || strings.Contains(out, "Your proxy") {
					t.Errorf("without a proxy it says\n%s", out)
				}
				return
			}
			top, rest, _ := strings.Cut(read(t, nginxSiteFile), "map ")
			if !strings.Contains(top, "put the paths of your own") || !strings.Contains(top, "'nginx -t'") || !strings.Contains(rest, lines) {
				t.Errorf("the file is\n%s", read(t, nginxSiteFile))
			}
			want := "\n  Open in a browser:     https://cyfr.example.com:8443/\n\nYour proxy still has to serve https://cyfr.example.com:8443 and forward to " + access.DefaultPublish + ". For nginx, the site is in " + filepath.Join(s.project, nginxSiteFile) + ": " + siteNext + "\n"
			if !strings.HasSuffix(out, want) {
				t.Errorf("cyfr up ends\n%s\nwant\n%s", out, want)
			}
		})
	}
}

// The site passes on the address as the browser says it, with its port, which
// nginx's $host leaves out: a CYFR that hears another one signs nobody in.
func TestNginxsSitePassesOnTheWholeAddress(t *testing.T) {
	site := nginxSite(access.Head{Host: "cyfr.example.com:8443", Publish: access.DefaultPublish})
	for _, line := range []string{"proxy_set_header Host $http_host;", "proxy_set_header X-Forwarded-Proto $scheme;"} {
		if !strings.Contains(site, "        "+line+"\n") {
			t.Errorf("nginx's site lacks %q:\n%s", line, site)
		}
	}
}

// personsProxy stands a person's proxy in for cyfr.example.com:8443,
// serving handler over HTTPS, for every request the check makes. Its
// certificate is trusted here alone, as one a person made is; receipt is the
// public logs' receipt served beside it, as a public authority's has.
func personsProxy(t *testing.T, handler http.Handler, receipt ...[]byte) {
	t.Helper()
	srv := httptest.NewUnstartedServer(handler)
	srv.StartTLS()
	srv.TLS.Certificates[0].SignedCertificateTimestamps = receipt
	t.Cleanup(srv.Close)
	client := srv.Client()
	transport := client.Transport.(*http.Transport).Clone()
	transport.TLSClientConfig.ServerName = "example.com"
	transport.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, srv.Listener.Addr().String())
	}
	saved := proxyClient
	t.Cleanup(func() { proxyClient = saved })
	proxyClient = &http.Client{Transport: transport}
}

// forwards is a proxy to the CYFR at to that passes on what CYFR asks for: the
// Host as the browser says it, and the scheme.
func forwards(to *url.URL) http.Handler {
	return &httputil.ReverseProxy{Rewrite: func(r *httputil.ProxyRequest) {
		r.SetURL(to)
		r.SetXForwarded()
		r.Out.Host = r.In.Host
	}}
}

// cyfrBehind is a CYFR's proxy listener as a proxy reaches it: its sign-in
// page, and the live connection for a page at its own address alone, by the
// scheme the proxy says. Where it says none, or where it goes to as the host,
// nothing is answered.
func cyfrBehind(t *testing.T) *url.URL {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("/login", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`<!doctype html><div data-account-directory="https://cyfr.run"></div>`))
	})
	mux.HandleFunc(strings.SplitN(livePath, "?", 2)[0], func(w http.ResponseWriter, r *http.Request) {
		scheme, host, _ := strings.Cut(r.Header.Get("Origin"), "://")
		if told := r.Header.Get("X-Forwarded-Proto"); host != r.Host || told != scheme {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		if ws, err := websocket.Accept(w, r, nil); err == nil {
			_, _, _ = ws.Read(r.Context())
		}
	})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reason := ""
		if r.Host == r.Context().Value(http.LocalAddrContextKey).(net.Addr).String() {
			reason = "host_unsaid"
		} else if r.Header.Get("X-Forwarded-Proto") == "" {
			reason = "scheme_unsaid"
		}
		if reason != "" {
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"class":"unavailable","reason":"` + reason + `"}`))
			return
		}
		mux.ServeHTTP(w, r)
	}))
	t.Cleanup(srv.Close)
	at, _ := url.Parse(srv.URL)
	return at
}

// Their own proxy's change prints nginx's site and leaves it in CYFR's
// folder, then checks the address once they say it is served: a proxy
// that does not pass the WebSocket upgrade, the port or the scheme, one that cannot reach CYFR,
// another site, and an address this machine cannot reach are each said,
// and asked again; a proxy that passes both ends it.
func TestOwnProxyGetsItsSiteAndIsChecked(t *testing.T) {
	const home = "https://cyfr.example.com:8443"
	for _, c := range []struct {
		name  string
		serve func(t *testing.T)
		said  string
	}{
		{"it serves CYFR", func(t *testing.T) {
			personsProxy(t, forwards(cyfrBehind(t)), []byte("a public log's receipt"))
		}, "A CYFR answers at " + home + ": its sign-in page and its live connection both work.\n"},
		{"a certificate trusted here alone", func(t *testing.T) {
			personsProxy(t, forwards(cyfrBehind(t)))
		}, "CYFR answers at " + home + ", but with a certificate that only this computer trusts. " +
			"A browser on another computer shows a warning and stops."},
		{"it does not say the scheme", func(t *testing.T) {
			to := cyfrBehind(t)
			personsProxy(t, &httputil.ReverseProxy{Rewrite: func(r *httputil.ProxyRequest) {
				r.SetURL(to)
				r.Out.Host = r.In.Host
			}}, []byte("a public log's receipt"))
		}, "Your proxy forwards " + home + " to CYFR, but does not pass on X-Forwarded-Proto, so CYFR refuses everyone there. Have it pass that header on, as the config above does.\n"},
		{"it writes where it goes to as the host", func(t *testing.T) {
			to := cyfrBehind(t)
			personsProxy(t, &httputil.ReverseProxy{Rewrite: func(r *httputil.ProxyRequest) {
				r.SetURL(to)
				r.SetXForwarded()
			}}, []byte("a public log's receipt"))
		}, "Your proxy forwards " + home + " to CYFR, but sends its own address as the Host header, so CYFR refuses everyone there. Have it pass on the Host header that the browser asked for, as the config above does: nginx needs `proxy_set_header Host $http_host`.\n"},
		{"it says another scheme", func(t *testing.T) {
			next := forwards(cyfrBehind(t)).(*httputil.ReverseProxy)
			says := next.Rewrite
			next.Rewrite = func(r *httputil.ProxyRequest) {
				says(r)
				r.Out.Header.Set("X-Forwarded-Proto", "http")
			}
			personsProxy(t, next, []byte("a public log's receipt"))
		}, "CYFR's sign-in page loads at " + home + ", but the live connection that its pages need failed ("},
		{"it loses the port", func(t *testing.T) {
			to := cyfrBehind(t)
			personsProxy(t, &httputil.ReverseProxy{Rewrite: func(r *httputil.ProxyRequest) {
				r.SetURL(to)
				r.SetXForwarded()
				r.Out.Host, _, _ = strings.Cut(r.In.Host, ":")
			}}, []byte("a public log's receipt"))
		}, "CYFR's sign-in page loads at " + home + ", but the live connection that its pages need failed ("},
		{"it drops the upgrade", func(t *testing.T) {
			next := forwards(cyfrBehind(t))
			personsProxy(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				r.Header.Del("Upgrade")
				next.ServeHTTP(w, r)
			}))
		}, "CYFR's sign-in page loads at " + home + ", but the live connection that its pages need failed ("},
		{"it cannot reach CYFR", func(t *testing.T) {
			personsProxy(t, http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusBadGateway) }))
		}, "CYFR's sign-in page was not served at " + home + " (the sign-in page at " + home + " answered HTTP 502)."},
		{"another site", func(t *testing.T) {
			personsProxy(t, http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("Welcome to nginx!")) }))
		}, "CYFR's sign-in page was not served at " + home + " (the sign-in page at " + home + " names no directory of accounts (missing))."},
		{"a certificate for another name", func(t *testing.T) {
			personsProxy(t, http.NotFoundHandler())
			proxyClient.Transport.(*http.Transport).TLSClientConfig.ServerName = "elsewhere.test"
		}, "CYFR's sign-in page was not served at " + home + " (tls: failed to verify certificate"},
		{"an address this machine cannot reach", func(t *testing.T) {
			personsProxy(t, http.NotFoundHandler())
			proxyClient.Transport.(*http.Transport).DialContext = func(context.Context, string, string) (net.Conn, error) {
				return nil, &net.OpError{Op: "dial", Net: "tcp", Err: &net.DNSError{Err: "no such host", Name: "cyfr.example.com", IsNotFound: true}}
			}
		}, home + " could not be checked from here ("},
	} {
		t.Run(c.name, func(t *testing.T) {
			newAccessProject(t)
			bootedHere(t)
			c.serve(t)
			answers := []string{"yes", "yes"}
			if c.name != "it serves CYFR" {
				answers = append(answers, "no")
			}
			askTerminal = func() bool { return true }
			askInput = typed(t, answers...)
			var out bytes.Buffer
			if err := runAccess(context.Background(), access.BrowserProxy, accessOptions{domain: "cyfr.example.com:8443", proxyHops: "1"}, false, &out); err != nil {
				t.Fatalf("cyfr access browser proxy: %v\n%s", err, out.String())
			}
			site := nginxSite(access.Head{Host: "cyfr.example.com:8443", Publish: access.DefaultPublish})
			if !strings.Contains(out.String(), "\n\n"+site+"\n") || read(t, nginxSiteFile) != siteFile(site) {
				t.Errorf("nginx's site was not printed and written:\n%s", out.String())
			}
			const question = "Once your proxy serves " + home + ", check it from here? (yes/no) [yes]: "
			_, checked, _ := strings.Cut(out.String(), question)
			if strings.Contains(checked, "everywhere") {
				t.Errorf("the check speaks for other computers:\n%s", checked)
			}
			if !strings.HasPrefix(checked, c.said) || strings.Count(out.String(), question) != len(answers)-1 {
				t.Errorf("the check said:\n%s\nwant:\n%s", checked, c.said)
			}
		})
	}
}

// A certificate with a public log's receipt in it, or served beside it, is a
// public authority's; any other is not, however it is trusted here.
func TestACertificateIsPublicByItsLogsReceipt(t *testing.T) {
	with := func(ids ...asn1.ObjectIdentifier) *x509.Certificate {
		cert := &x509.Certificate{}
		for _, id := range ids {
			cert.Extensions = append(cert.Extensions, pkix.Extension{Id: id})
		}
		return cert
	}
	receipt, names := asn1.ObjectIdentifier{1, 3, 6, 1, 4, 1, 11129, 2, 4, 2}, asn1.ObjectIdentifier{2, 5, 29, 17}
	for name, c := range map[string]struct {
		state  *tls.ConnectionState
		public bool
	}{
		"a receipt in it":             {&tls.ConnectionState{PeerCertificates: []*x509.Certificate{with(names, receipt)}}, true},
		"a receipt beside it":         {&tls.ConnectionState{PeerCertificates: []*x509.Certificate{with(names)}, SignedCertificateTimestamps: [][]byte{{1}}}, true},
		"none":                        {&tls.ConnectionState{PeerCertificates: []*x509.Certificate{with(names)}}, false},
		"a receipt in its issuer's":   {&tls.ConnectionState{PeerCertificates: []*x509.Certificate{with(names), with(receipt)}}, false},
		"no certificate, nor any TLS": {nil, false},
	} {
		if got := publicly(c.state); got != c.public {
			t.Errorf("%s: public %v", name, got)
		}
	}
}
