// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
)

// madeToken is the token of the link the scenarios' home makes.
var madeToken = strings.Repeat("5e", 32)

const (
	mintCall = "run --ulimit core=1:1 --rm --log-driver none " + stackImage + " admin setup-link --description /srv/cyfr/home/home.json"
	stopCall = "stop cyfrd"
)

// count is how many of the scenario's calls hold text.
func (s *updateScenario) count(text string) int {
	n := 0
	for _, line := range s.log() {
		if strings.Contains(line, text) {
			n++
		}
	}
	return n
}

// The first `cyfr up` has the home make its setup link before anybody serves
// it, says it once at the address a person opens, and keeps it nowhere; the
// next asks for none and says none.
func TestTheFirstUpMakesTheSetupLinkOnce(t *testing.T) {
	s := newFirstRunScenario(t)
	out, err := firstUp(t, false)
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if !strings.Contains(out, setHere("http://localhost:4000", madeToken)) {
		t.Errorf("the first run printed\n%s\nwant the setup link", out)
	}
	inOrder(t, s.log(), mintCall, "ENGINE start up")
	for name, content := range folderOf(t, s.project) {
		if strings.Contains(content, madeToken) {
			t.Errorf("%s holds the setup token", name)
		}
	}

	bootedHere(t)
	if out, err = firstUp(t, false); err != nil {
		t.Fatalf("cyfr up again: %v\n%s", err, out)
	}
	if n := s.count(mintCall); n != 1 || strings.Contains(out, "/setup#") {
		t.Errorf("two starts made %d setup links, and the second printed\n%s", n, out)
	}
}

// A home that makes no setup link is not started, since nobody could set it
// up; cyfrd's own words say why.
func TestAFirstUpThatMakesNoSetupLinkStartsNothing(t *testing.T) {
	for name, c := range map[string]struct{ out, err, exit, says string }{
		"cyfrd refuses":  {"", "cyfrd: the home is held by another\n", "1", "CYFR did not start: its setup link could not be made (the home is held by another)"},
		"no link in it":  {"http://localhost/setup\n", "", "0", "CYFR did not start: its setup link could not be made (CYFR answered with no setup link)"},
		"a short token":  {"http://localhost/setup#5e5e\n", "", "0", "CYFR answered with no setup link"},
		"another's page": {"see http://localhost/setup#" + madeToken + "\n", "", "0", "CYFR answered with no setup link"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.answer("setup-link.out", c.out)
			s.answer("setup-link.err", c.err)
			s.answer("setup-link.exit", c.exit)
			s.fresh()
			err := runUp(context.Background(), &bytes.Buffer{}, false)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("cyfr up answered %v, want it to say %q", err, c.says)
			}
			if s.hasCall("ENGINE start") {
				t.Errorf("CYFR started:\n%s", strings.Join(s.log(), "\n"))
			}
		})
	}
}

// The first `cyfr up` says how the first person is set up: through the setup
// link as it opens on this computer, over SSH with what brings that address to
// the person's own computer, and beside it at its browser address where it has
// one, from a phone or laptop with Tailscale on for a tailnet's: a proxy that is
// set may serve nothing yet. Any later start says the start and Prism's
// addresses alone.
func TestTheFirstUpSaysHowTheFirstPersonIsSetUp(t *testing.T) {
	const local = "CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4123\n" + testHomeLine + scenarioKeys
	const tailnet = "CYFR_BROWSER=tailnet\nCYFR_HOST=cyfr.tail1234.ts.net\nCYFR_PUBLIC_URL=https://cyfr.tail1234.ts.net\nCYFR_TAILNET_NODE_ID=nTESTNODE1CNTRL\nCYFR_PORT=4000\n" + testHomeLine + scenarioKeys
	const proxy = "CYFR_BROWSER=proxy\nCYFR_HOST=cyfr.example.com\nCYFR_PUBLIC_URL=https://cyfr.example.com\nCYFR_PROXY_PUBLISH=127.0.0.1:4001\nCYFR_TRUSTED_PROXY_HOPS=1\nCYFR_PORT=4123\n" + testHomeLine + scenarioKeys
	overSSH(t)
	for _, c := range []struct {
		name, env     string
		display       bool
		later, remote bool
		after         string
		// opens is whether the setup link is said as it opens on this computer.
		opens bool
	}{
		{name: "public", env: scenarioEnv, display: true, after: hereAnd("http://localhost:4000", "https://cyfr.example.com", madeToken, "")},
		{name: "a proxy that serves nothing yet", env: proxy, after: hereAnd("http://localhost:4123", "https://cyfr.example.com", madeToken, "")},
		{name: "public over SSH", env: scenarioEnv, remote: true, after: besides("http://localhost:4000", "https://cyfr.example.com", madeToken, "")},
		{name: "a proxy that serves nothing yet, over SSH", env: proxy, remote: true, after: besides("http://localhost:4123", "https://cyfr.example.com", madeToken, "")},
		{name: "tailnet over SSH", env: tailnet, remote: true, after: besides("http://localhost:4000", "https://cyfr.tail1234.ts.net", madeToken, " on your phone or laptop, with Tailscale on,")},
		{name: "tailnet", env: tailnet, after: hereAnd("http://localhost:4000", "https://cyfr.tail1234.ts.net", madeToken, " on your phone or laptop, with Tailscale on,")},
		{name: "local with a display", env: local, display: true, opens: true},
		{name: "local with no display", env: local, opens: true},
		{name: "local over SSH", env: local, remote: true, opens: true},
		{name: "a later start", env: scenarioEnv, later: true},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.edit(".env", c.env+appArmorEnv+"="+apparmor.ProfileName+"\n")
			if !c.later {
				s.fresh()
			}
			s.answer("setup-link.out", "http://localhost/setup#"+madeToken+"\n")
			stubLauncher(t, c.display, nil)
			savedRemote := machine.remote
			t.Cleanup(func() { machine.remote = savedRemote })
			machine.remote = func() bool { return c.remote }
			head, err := (&fakeEngine{s: s.engine, dir: s.project}).Head()
			if err != nil {
				t.Fatal(err)
			}
			var out bytes.Buffer
			if err := runUp(context.Background(), &out, false); err != nil {
				t.Fatalf("cyfr up: %v", err)
			}
			want := "CYFR is running.\n" + c.after
			if at := "http://localhost:" + strconv.Itoa(head.Port); c.opens && c.remote {
				want += tunnelledTo(at, madeToken)
			} else if c.opens {
				want += setHere(at, madeToken)
			}
			where := ""
			if !c.remote {
				where += "  Open on this computer: http://localhost:" + strconv.Itoa(head.Port) + "/\n"
			}
			if head.PublicURL != "" {
				where += "  Open in a browser:     " + head.PublicURL + "/\n"
			}
			if where != "" && !c.later {
				want += onceSetUp
			}
			if where != "" {
				want += "\n" + where
			}
			if head.Browser == access.BrowserProxy {
				// No site for nginx is in this folder, so none is spoken of.
				want += "\nYour proxy still has to serve " + head.PublicURL + " and forward to " + head.Publish + ".\n"
			}
			if out.String() != want {
				t.Errorf("cyfr up printed\n%s\nwant\n%s", out.String(), want)
			}
		})
	}
}

// setupLinkScenario is a CYFR that has started, running unless stopped, whose
// home makes a link of madeToken.
func setupLinkScenario(t *testing.T, state string) *updateScenario {
	t.Helper()
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("setup-link.out", "http://localhost/setup#"+madeToken+"\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfrd-1", State: state}, {Service: "teller", Name: "p-teller-1", State: "running"}}}
	return s
}

const madeLink = "Open https://cyfr.example.com/setup#5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e to become an administrator of this CYFR.\n"

// madeLinks is how cyfr setup-link says the link for a CYFR that runs: at its address,
// and on this computer for as long as that one does not open it.
var madeLinks = madeLink + "\nUntil that address works, use this instead:\nOpen http://localhost:4000/setup#" + madeToken + " to become an administrator of this CYFR.\n"

// `cyfr setup-link` stops CYFR alone, since it makes a link only while nobody
// serves it, has it make one, starts it again, and prints the link last. It
// says first what the link does, and asks; --yes does not.
func TestSetupLinkMakesOneOfAStoppedCYFR(t *testing.T) {
	const asked = "This stops CYFR for a few seconds. Whoever opens the new link becomes an administrator, and the old link stops working.\n"
	for name, yes := range map[string]bool{"asked": false, "--yes": true} {
		t.Run(name, func(t *testing.T) {
			s := setupLinkScenario(t, "running")
			askTerminal = func() bool { return true }
			askInput = strings.NewReader("yes\n")
			var out bytes.Buffer
			if err := runSetupLink(t.Context(), yes, &out); err != nil {
				t.Fatalf("cyfr setup-link answered %v\n%s", err, out.String())
			}
			inOrder(t, s.log(), "ENGINE lock setup-link", "ENGINE hold setup-link", stopCall, mintCall, "ENGINE start setup-link")
			if got := s.count(" stop"); got != 1 {
				t.Errorf("cyfr setup-link ran %d stops, want CYFR's alone:\n%s", got, strings.Join(s.log(), "\n"))
			}
			if strings.Contains(out.String(), asked) == yes || !strings.HasSuffix(out.String(), "Starting CYFR...\n"+madeLinks) {
				t.Errorf("cyfr setup-link printed\n%s", out.String())
			}
			if holder := s.engine.held(); holder != "" {
				t.Errorf("the lock is still held, by %s", holder)
			}
		})
	}
}

// With the private link on, the link made is said for the CYFR app too, by
// that link and as the key it is, with what the link goes through, after a browser
// where CYFR has an address for one; where the link is not ready yet it says what
// makes one.
func TestSetupLinkIsSaidForTheAppToo(t *testing.T) {
	for name, ready := range map[string]bool{"ready": true, "not ready": false} {
		t.Run(name, func(t *testing.T) {
			s := setupLinkScenario(t, "running")
			s.edit(".env", scenarioEnv+"CYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\n")
			l := serverLink(t)
			want := setupAgain(l, madeToken)
			if ready {
				s.answer("rpc.out", linkText(l))
			} else {
				s.answer("rpc.out", linkMarker+"\n")
				want = "\nCYFR's private link is not ready yet (it is not connected yet), so there is no setup link for the CYFR app. Once `cyfr access link show` prints the link, `cyfr setup-link` makes one.\n" + throughTailscale + "\n"
			}
			var out bytes.Buffer
			if err := runSetupLink(t.Context(), true, &out); err != nil || !strings.HasSuffix(out.String(), "Starting CYFR...\n"+madeLinks+want) {
				t.Errorf("cyfr setup-link answered %v and printed\n%s\nwant it to end\n%s", err, out.String(), madeLinks+want)
			}
		})
	}
}

// A CYFR that is stopped already is left so, its link made for once it runs. The
// CYFR app takes none then, since the private link is up with CYFR alone: where
// that is on, what makes one for it is said, and what the link goes through: whoever
// sets CYFR up in the browser is told of it here alone.
func TestSetupLinkLeavesAStoppedCYFRStopped(t *testing.T) {
	for name, c := range map[string]struct{ link, more string }{
		"the private link off": {},
		"the private link on": {"CYFR_LINK=on\nCYFR_LINK_SECRET=" + linkSecret + "\n",
			"For a link for the CYFR app, on any computer, run `cyfr setup-link` again once CYFR runs. This one then stops working.\n" + throughTailscale + "\n"},
	} {
		t.Run(name, func(t *testing.T) {
			s := setupLinkScenario(t, "exited")
			s.edit(".env", scenarioEnv+c.link)
			var out bytes.Buffer
			if err := runSetupLink(t.Context(), false, &out); err != nil {
				t.Fatalf("cyfr setup-link answered %v\n%s", err, out.String())
			}
			if out.String() != madeLink+"It opens once CYFR runs. Start it with cyfr up.\n"+c.more {
				t.Errorf("cyfr setup-link printed\n%s", out.String())
			}
			s.nothingStopped()
		})
	}
}

// Unconfirmed, with nobody to ask, on a CYFR that never started or whose
// containers Docker does not tell of, cyfr setup-link does nothing at all.
func TestSetupLinkDoesNothingUnconfirmed(t *testing.T) {
	for name, c := range map[string]struct {
		set  func(s *updateScenario)
		says string
	}{
		"declined": {func(*updateScenario) {
			askTerminal = func() bool { return true }
			askInput = strings.NewReader("no\n")
		}, ""},
		"no terminal":   {func(*updateScenario) {}, "Nothing was done. Run it again at a terminal, or with --yes"},
		"never started": {func(s *updateScenario) { s.lose(databaseAt) }, "CYFR has never started here, so nothing was done. Run `cyfr up`, which prints its setup link"},
		"Docker does not answer": {func(s *updateScenario) { s.engine.status = access.Status{Unobserved: errors.New("docker ps failed")} },
			"Docker could not say whether CYFR runs (docker ps failed), so nothing was done. Once `docker ps` answers, run `cyfr setup-link` again"},
		"an unfinished restore": {func(s *updateScenario) { s.edit(".env", scenarioEnv+"CYFR_RESTORE_INCOMPLETE=/tmp/copy\n") }, "was cut short"},
	} {
		t.Run(name, func(t *testing.T) {
			s := setupLinkScenario(t, "running")
			askTerminal = func() bool { return false }
			c.set(s)
			var out bytes.Buffer
			err := runSetupLink(t.Context(), false, &out)
			if c.says == "" && err != nil || c.says != "" && (err == nil || !strings.Contains(err.Error(), c.says)) {
				t.Fatalf("cyfr setup-link answered %v, want %q", err, c.says)
			}
			s.nothingStopped()
			if s.count(mintCall) != 0 || strings.Contains(out.String(), "/setup#") {
				t.Errorf("cyfr setup-link made a link:\n%s\n%s", out.String(), strings.Join(s.log(), "\n"))
			}
		})
	}
}

// Whatever becomes of the link, a CYFR that ran is started again; a link that
// was made is never lost to a start that failed.
func TestSetupLinkStartsCYFRAgainWhateverHappens(t *testing.T) {
	t.Run("no link", func(t *testing.T) {
		s := setupLinkScenario(t, "running")
		s.answer("setup-link.out", "")
		s.answer("setup-link.err", "cyfrd: the database is held by another\n")
		s.answer("setup-link.exit", "1")
		var out bytes.Buffer
		err := runSetupLink(t.Context(), true, &out)
		if err == nil || err.Error() != "No link was made: the database is held by another" {
			t.Fatalf("cyfr setup-link answered %v", err)
		}
		inOrder(t, s.log(), stopCall, mintCall, "ENGINE start setup-link")
	})
	t.Run("CYFR does not stop", func(t *testing.T) {
		s := setupLinkScenario(t, "running")
		s.answer("stop-cyfrd.exit", "1")
		var out bytes.Buffer
		if err := runSetupLink(t.Context(), true, &out); err == nil || !strings.HasPrefix(err.Error(), "CYFR could not be stopped (") {
			t.Fatalf("cyfr setup-link answered %v", err)
		}
		if s.count(mintCall) != 0 || !slices.Contains(s.log(), "ENGINE start setup-link") {
			t.Errorf("cyfr setup-link ran\n%s", strings.Join(s.log(), "\n"))
		}
	})
	t.Run("CYFR does not start", func(t *testing.T) {
		s := setupLinkScenario(t, "running")
		s.answer("up.exit", "1")
		s.engine.ended.service, s.engine.ended.why = access.CyfrService, "the home's folder is another user's"
		var out bytes.Buffer
		err := runSetupLink(t.Context(), true, &out)
		if err == nil || !strings.Contains(err.Error(), "cyfrd: the home's folder is another user's") {
			t.Fatalf("cyfr setup-link answered %v", err)
		}
		if !strings.HasSuffix(out.String(), "The link is made, and it opens once CYFR runs: https://cyfr.example.com/setup#"+madeToken+"\n") {
			t.Errorf("cyfr setup-link printed\n%s", out.String())
		}
	})
}

// `cyfr setup-link` in the stand-in's home is the command itself: --yes asks
// nothing.
func TestTheSetupLinkCommand(t *testing.T) {
	setupLinkScenario(t, "running")
	askTerminal = func() bool { return false }
	out, err := runCommand(t, t.Context(), "setup-link", "--yes")
	if err != nil || !strings.HasSuffix(out, madeLinks) {
		t.Fatalf("cyfr setup-link --yes answered %v\n%s", err, out)
	}
	if _, err := os.Stat(filepath.Join("backups")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("cyfr setup-link made backups/ (%v)", err)
	}
}

// A CYFR on a tailnet whose machine cannot serve it yet starts on this machine
// alone. What the first start and cyfr setup-link then say opens here: the
// link at the address CYFR has on this computer, and never the tailnet's, with
// the start's own sentence and exit status. Whoever is here over SSH is told
// how to bring that address to their own computer.
func TestASetupLinkOfACYFROnThisMachineAloneOpensHere(t *testing.T) {
	const tailnet = "CYFR_BROWSER=tailnet\nCYFR_HOST=cyfr.tail1234.ts.net\nCYFR_PUBLIC_URL=https://cyfr.tail1234.ts.net\nCYFR_TAILNET_NODE_ID=nTESTNODE1CNTRL\nCYFR_PORT=4000\n" + testHomeLine + scenarioKeys
	refusal := access.Refuse("tailnet_node_mismatch", mismatch()).Message()
	here := "http://localhost:4000/setup#" + madeToken + " to become an administrator of this CYFR.\n" + hereAlone
	runs := map[string]func(s *updateScenario, out *bytes.Buffer) error{
		"cyfr up": func(s *updateScenario, out *bytes.Buffer) error {
			s.fresh()
			return runUp(t.Context(), out, false)
		},
		"cyfr setup-link": func(_ *updateScenario, out *bytes.Buffer) error { return runSetupLink(t.Context(), true, out) },
	}
	for command, run := range runs {
		for _, remote := range []bool{false, true} {
			t.Run(command+", remote "+strconv.FormatBool(remote), func(t *testing.T) {
				s := setupLinkScenario(t, "running")
				s.edit(".env", tailnet)
				s.engine.startReceipt = startedLocalReceipt("start")
				saved := machine.remote
				t.Cleanup(func() { machine.remote = saved })
				machine.remote = func() bool { return remote }
				overSSH(t)
				var out bytes.Buffer
				err := run(s, &out)
				if err == nil || err.Error() != refusal || ExitStatus(err) != exitStartedLocally {
					t.Fatalf("%s answered %v (exit %d), want the start's own refusal and exit 3", command, err, ExitStatus(err))
				}
				if strings.Contains(out.String(), "ts.net/setup#") {
					t.Errorf("%s gives a link where nothing answers:\n%s", command, out.String())
				}
				want := "\nOpen " + here
				if command == "cyfr up" {
					want = strings.TrimSuffix(setHere("http://localhost:4000", madeToken), lostLink)
				}
				if remote {
					want = "\n" + sshLine + "\nThen open http://localhost:4000/setup#" + madeToken + " in a browser there to "
				}
				if !strings.Contains(out.String(), want) || command == "cyfr up" && !strings.HasSuffix(out.String(), "\n"+hereAlone+lostLink) {
					t.Errorf("%s printed\n%s\nwant %q", command, out.String(), want)
				}
			})
		}
	}
	t.Run("no link either", func(t *testing.T) {
		s := setupLinkScenario(t, "running")
		s.edit(".env", tailnet)
		s.answer("setup-link.out", "")
		s.engine.startReceipt = startedLocalReceipt("start")
		err := runSetupLink(t.Context(), true, &bytes.Buffer{})
		if err == nil || !strings.Contains(err.Error(), "No link was made") || !strings.Contains(err.Error(), refusal) || ExitStatus(err) != exitStartedLocally {
			t.Errorf("cyfr setup-link answered %v (exit %d)", err, ExitStatus(err))
		}
	})
}

// setupLinkTellsOfTheRelays has the CYFR of s, whose first start ended without
// saying what its private link goes through, run: cyfr setup-link,
// which that end names, says it.
func setupLinkTellsOfTheRelays(t *testing.T, s *updateScenario) {
	t.Helper()
	bootedHere(t)
	s.answer("rpc.out", linkText(serverLink(t)))
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfrd-1", State: "running"}}}
	var out bytes.Buffer
	if err := runSetupLink(t.Context(), true, &out); err != nil || strings.Count(out.String(), throughTailscale+"\n") != 1 {
		t.Errorf("cyfr setup-link answered %v and does not say once what the link goes through:\n%s", err, out.String())
	}
}

// A first start that fails has made its link, and the next makes none: the
// failure says how to make another, and the link itself nowhere. What makes another
// also says what the private link goes through, which the start did not.
func TestAFailedFirstUpSaysHowTheLinkIsMadeAgain(t *testing.T) {
	s := setupLinkScenario(t, "exited")
	s.edit(".env", scenarioEnv+"CYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\n")
	s.fresh()
	s.answer("up.exit", "1")
	var out bytes.Buffer
	err := runUp(t.Context(), &out, false)
	if err == nil || !strings.HasSuffix(out.String(), "\nThis CYFR has no administrator yet. Once it runs and you can reach it, `cyfr setup-link` makes its setup link.\n") {
		t.Fatalf("cyfr up answered %v and printed\n%s", err, out.String())
	}
	if strings.Contains(out.String()+err.Error(), madeToken) {
		t.Error("a CYFR that does not run is given a link")
	}
	if strings.Contains(out.String(), throughTailscale) {
		t.Errorf("it speaks of a link that it does not give:\n%s", out.String())
	}
	s.answer("up.exit", "0")
	setupLinkTellsOfTheRelays(t, s)
}

// The first setup link is a line of what cyfr up prints for each address, whole
// and with nothing of a terminal's in it where there is none, so that a program
// that runs cyfr up reads it there. It is on no other stream.
func TestTheFirstSetupLinkIsALineOfTheOutput(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.fresh()
	stdout, stderr, status := runAsCyfr(t, "plain", s.project, "up", "--no-pull")
	if status != 0 {
		t.Fatalf("cyfr up exited %d:\n%s\n%s", status, stdout, stderr)
	}
	var links []string
	for _, line := range strings.Split(stdout, "\n") {
		if strings.Contains(line, "/setup#") {
			links = append(links, line)
		}
	}
	if want := strings.Split(hereAnd("http://localhost:4000", "https://cyfr.example.com", madeToken, ""), "\n"); !slices.Equal(links, []string{want[1], want[4]}) {
		t.Errorf("cyfr up prints the link as %q, want %q", links, want)
	}
	if strings.Contains(stderr, madeToken) {
		t.Errorf("the link is on standard error:\n%s", stderr)
	}
}

// A link at an address this computer alone answers at is said over SSH with
// what brings it to the person's own, and that address only in the link; one at a
// browser address, which opens anywhere, comes before it.
func TestASetupLinkOverSSH(t *testing.T) {
	const local = "CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\n" + testHomeLine + scenarioKeys
	const tunnel = "The link below opens only on the machine CYFR runs on. On your own computer, run this with the name you reached that machine by, and leave it open:\n" + sshLine + "\n"
	saved := machine.remote
	t.Cleanup(func() { machine.remote = saved })
	machine.remote = func() bool { return true }
	overSSH(t)
	for name, c := range map[string]struct{ env, state, want string }{
		"running":                  {local, "running", tunnel + "Then open http://localhost:4000/setup#" + madeToken + " in a browser there to become an administrator of this CYFR.\n"},
		"stopped":                  {local, "exited", tunnel + "Then open http://localhost:4000/setup#" + madeToken + " in a browser there to become an administrator of this CYFR.\nIt opens once CYFR runs. Start it with cyfr up.\n"},
		"with a browser's address": {scenarioEnv, "running", "Starting CYFR...\n" + madeLink + "\nUntil that address works, use this instead:\n" + tunnel + "Then open http://localhost:4000/setup#" + madeToken + " in a browser there to become an administrator of this CYFR.\n"},
	} {
		t.Run(name, func(t *testing.T) {
			s := setupLinkScenario(t, c.state)
			s.edit(".env", c.env)
			var out bytes.Buffer
			if err := runSetupLink(t.Context(), true, &out); err != nil || !strings.HasSuffix(out.String(), c.want) {
				t.Errorf("cyfr setup-link answered %v and printed\n%s\nwant it to end\n%s", err, out.String(), c.want)
			}
		})
	}
}

// Between a declared restore and the start that takes it in, a setup link would
// be taken away again, so cyfrd makes none: cyfr setup-link says what comes
// first, in no words of cyfrd's.
func TestNoSetupLinkIsMadeBeforeARestoreIsTakenIn(t *testing.T) {
	s := setupLinkScenario(t, "exited")
	s.answer("setup-link.out", "")
	s.answer("setup-link.err", "cyfrd: a restore of this home is declared, and takes away what is made before the home opens\n")
	s.answer("setup-link.exit", "78")
	err := runSetupLink(t.Context(), false, &bytes.Buffer{})
	const want = "No link was made: CYFR was restored and has not started since. Its first start ends every setup link made before. Run `cyfr up`, then `cyfr setup-link` again"
	if err == nil || err.Error() != want {
		t.Fatalf("cyfr setup-link answered %v, want %q", err, want)
	}
	s.nothingStopped()
}
