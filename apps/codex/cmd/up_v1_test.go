// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"context"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// After its start `cyfr up` reads cyfr's log through the engine, only the
// lines since the container's current start, so an earlier boot's notice
// is never said again. On a first start, the boot having logged that no
// one is set up yet, it says how the first person is set up: on this
// machine's screen when the cyfr-screen service runs, after a reboot when
// it is enabled and not running, otherwise through the setup link, from a
// phone or laptop with Tailscale on for a tailnet address. With no setup
// token in .env there is no link to open: off the screen it says nothing
// of setup. A setup link at no browser address is said as it opens on this
// computer, and over SSH with what brings that address to the person's own. Any
// later
// start, and a log that cannot be read, says the start and Prism's
// addresses alone. With no terminal it ends there, asking nothing.
func TestUpSaysHowTheFirstPersonIsSetUp(t *testing.T) {
	const startedAt = "2026-10-28T00:01:02.123456789Z"
	const line = "[Cyfr] Not set up: no one is set up on this CYFR yet. Its first person, who administers it, opens the setup link.\n"
	const token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	const local = "CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4123\n" + testLinkLine
	const tailnet = "CYFR_BROWSER=tailnet\nCYFR_HOST=cyfr.tail1234.ts.net\nCYFR_PUBLIC_URL=https://cyfr.tail1234.ts.net\nCYFR_TAILNET_NODE_ID=nTESTNODE1CNTRL\nCYFR_PORT=4000\n" + testLinkLine
	for _, c := range []struct {
		name, env, log, exit string
		enabled, active      bool
		display              bool
		container            bool
		noToken              bool
		remote               bool
		after                string
		// opens is whether the setup link is said as it opens on this computer.
		opens bool
	}{
		{name: "public", env: scenarioEnv, log: "booting\n" + line, exit: "0", container: true, display: true,
			after: "Open https://cyfr.example.com/setup#" + token + " to set up its first person.\n" + lostLink},
		{name: "public over SSH", env: scenarioEnv, log: "booting\n" + line, exit: "0", container: true, remote: true,
			after: "Open https://cyfr.example.com/setup#" + token + " to set up its first person.\n" + lostLink},
		{name: "tailnet", env: tailnet, log: line, exit: "0", container: true,
			after: "Open https://cyfr.tail1234.ts.net/setup#" + token + " on your phone or laptop, with Tailscale on, to set up its first person.\n" + lostLink},
		{name: "local with a display", env: local, log: line, exit: "0", container: true, display: true,
			opens: true},
		{name: "local with no display", env: local, log: line, exit: "0", container: true,
			opens: true},
		{name: "local over SSH", env: local, log: line, exit: "0", container: true, remote: true, opens: true},
		{name: "a screen to reboot into", env: local, log: line, exit: "0", container: true, enabled: true,
			after: "Now run sudo reboot. This screen opens setup at power-on.\n", opens: true},
		{name: "a screen to reboot into over SSH", env: local, log: line, exit: "0", container: true, enabled: true, remote: true,
			after: "Now run sudo reboot. This screen opens setup at power-on.\n", opens: true},
		{name: "a screen that runs", env: local, log: line, exit: "0", container: true, enabled: true, active: true,
			after: "Setup is on this screen (Ctrl+Alt+F1).\n", opens: true},
		{name: "public with no setup token", env: scenarioEnv, log: "booting\n" + line, exit: "0", container: true, display: true, noToken: true},
		{name: "tailnet with no setup token", env: tailnet, log: line, exit: "0", container: true, noToken: true},
		{name: "local with no display and no setup token", env: local, log: line, exit: "0", container: true, noToken: true},
		{name: "a screen that runs with no setup token", env: local, log: line, exit: "0", container: true, enabled: true, active: true, noToken: true,
			after: "Setup is on this screen (Ctrl+Alt+F1).\n"},
		{name: "a later start", env: scenarioEnv, log: "booting\n", exit: "0", container: true, enabled: true},
		{name: "a log unread", env: scenarioEnv, log: line, exit: "1", container: true},
		{name: "no cyfr container to read", env: scenarioEnv, log: line, exit: "0"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			env := c.env
			if !c.noToken {
				env += "CYFR_SETUP_TOKEN=" + token + "\n"
			}
			s.edit(".env", env)
			s.answer("logs.out", c.log)
			s.answer("logs.exit", c.exit)
			container := ""
			if c.container {
				container = "c0ffee"
			}
			s.answer("ps.out", container+"\n")
			s.answer("inspect.out", startedAt+"\n")
			stubLauncher(t, c.display, nil)
			saved := machine.screenService
			t.Cleanup(func() { machine.screenService = saved })
			machine.screenService = func() (bool, bool, error) { return c.enabled, c.active, nil }
			savedRemote := machine.remote
			t.Cleanup(func() { machine.remote = savedRemote })
			machine.remote = func() bool { return c.remote }
			overSSH(t)
			head, err := (&fakeEngine{s: s.engine, dir: s.project}).Head()
			if err != nil {
				t.Fatal(err)
			}
			var out bytes.Buffer
			if err := runUp(context.Background(), &out, false); err != nil {
				t.Fatalf("cyfr up: %v", err)
			}
			where := ""
			if !c.remote {
				where += "  Prism on this computer: " + testPrivateAt + strconv.Itoa(head.Port) + "/\n"
			}
			if head.PublicURL != "" {
				where += "  Prism in a browser:     " + head.PublicURL + "/\n"
			}
			want := "CYFR is running.\n"
			if where += c.after; where != "" {
				want += "\n" + where
			}
			if at := testPrivateAt + strconv.Itoa(head.Port); c.opens && c.remote {
				want += tunnelledTo(at, token)
			} else if c.opens {
				want += setHere(at, token)
			}
			if out.String() != want {
				t.Errorf("cyfr up printed\n%s\nwant\n%s", out.String(), want)
			}
			selection := strings.Join(composePrefixArgs(access.ProjectName(s.project), head), " ") + " "
			calls := []string{"ENGINE lock up", "ENGINE resume", "ENGINE check-stack", "ENGINE start up", selection + "up -d", selection + "ps -q cyfr"}
			if c.container {
				calls = append(calls, "inspect --format {{.State.StartedAt}} c0ffee",
					selection+"logs --no-color --no-log-prefix --since "+startedAt+" cyfr")
			}
			if log := s.log(); !slices.Equal(log, calls) {
				t.Errorf("cyfr up ran\n%s\nwant\n%s", strings.Join(log, "\n"), strings.Join(calls, "\n"))
			}
			if holder := s.engine.held(); holder != "" {
				t.Errorf("the lock is still held, by %s", holder)
			}
		})
	}
}
