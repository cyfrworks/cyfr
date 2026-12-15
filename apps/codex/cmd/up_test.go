// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// bootSentence is the sentence the boot refuses the .env text env with, as
// the release prints it after `[Cyfr] FATAL:`.
func bootSentence(t *testing.T, env string) string {
	t.Helper()
	values := envAssignments(writeTemp(t, ".env", env))
	_, err := access.ResolveBoot(access.BootInput{File: values, Process: values, Release: true})
	if err == nil {
		t.Fatalf("the boot accepts %q", env)
	}
	return engineFailure(err).Error()
}

// `cyfr up` refuses a .env whose access settings contradict each other with
// the boot's own sentence, under the lock, before the stack is checked or
// anything starts: a missing kind, a server with no browser address at another host, a domain
// URL that is not the host's, and the compose file's assertion from .env.
func TestUpRefusesAnIncoherentEnvBeforeAnythingStarts(t *testing.T) {
	for name, env := range map[string]string{
		"a missing mode":                      "CYFR_HOST=localhost\nCYFR_PORT=4000\n",
		"no browser address, at another host": "CYFR_BROWSER=none\nCYFR_HOST=cyfr.example.com\n",
		"a public URL of another":             "CYFR_BROWSER=domain\nCYFR_HOST=cyfr.example.com\nCYFR_PUBLIC_URL=https://other.example.com\n",
		"the assertion from .env":             scenarioEnv + "CYFR_LOCAL_INGRESS_ASSERTED=true\n",
		"a mode that is none":                 "CYFR_BROWSER=tls\n",
		"an email for a local one":            "CYFR_BROWSER=none\nCADDY_ACME_EMAIL=ops@example.com\n",
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.edit(".env", env)
			want := bootSentence(t, env)
			err := runUp(context.Background(), &bytes.Buffer{}, false)
			if err == nil || err.Error() != want {
				t.Fatalf("cyfr up answered %v, want the boot's %q", err, want)
			}
			if log := s.log(); !slices.Equal(log, []string{"ENGINE lock up", "ENGINE resume"}) {
				t.Errorf("cyfr up went on past the refusal:\n%s", strings.Join(log, "\n"))
			}
		})
	}
}

// An undeclared setting passes the access coherence check, which reads
// only access settings. The release refuses it at boot; `cyfr up` reads
// the boot's refusal from cyfr's log through the engine and prints it,
// rather than a bare failed start.
func TestUpSurfacesTheBootRefusal(t *testing.T) {
	const unknownSetting = "CYFR_UNKNOWN_TEST_SETTING"
	const fatal = "[Cyfr] FATAL: " + unknownSetting + " is not a variable this server reads: no platform setting, deployment variable or compose-only name declares it. Remove it, or use the name `.env.example` gives."
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(".env", scenarioEnv+unknownSetting+"=true\n")
	s.answer("up.exit", "1")
	s.answer("logs.out", "ERROR! Config provider Config.Reader failed with:\n** (RuntimeError) "+fatal+"\n    (elixir 1.19.0) lib/config/provider.ex:137\n")
	err := runUp(context.Background(), &bytes.Buffer{}, false)
	if err == nil || !strings.Contains(err.Error(), "A service refused to boot, and its log says why:\n  "+fatal) {
		t.Fatalf("cyfr up answered %v, want the boot's FATAL line", err)
	}
	want := []string{"ENGINE lock up", "ENGINE resume", "ENGINE check-stack", "ENGINE start up", profiles + "up -d", profiles + "logs --no-color --no-log-prefix --tail 200"}
	if log := s.log(); !slices.Equal(log, want) {
		t.Errorf("cyfr up ran\n%s\nwant\n%s", strings.Join(log, "\n"), strings.Join(want, "\n"))
	}

	// Any part of cyfr's refusal is read, Arca's for a database another
	// schema built among them.
	const arcaFatal = "[Arca] FATAL: /app/data/cyfr.db was made by another version of CYFR: it was built from a different schema (dabfbe9e), and this release's schema is 208aba2f. There is no upgrade path between them."
	s.answer("logs.out", "12:00:00.000 [error] "+arcaFatal+"\n")
	err = runUp(context.Background(), &bytes.Buffer{}, false)
	if err == nil || !strings.HasSuffix(err.Error(), "\nA service refused to boot, and its log says why:\n  "+arcaFatal) {
		t.Fatalf("cyfr up answered %v, want Arca's FATAL line", err)
	}

	// A Locus service's refusal, in its own container's log, is read too.
	const locusFatal = "[Locus] FATAL: a server holding LOCUS_RUNTIME_KEY serves the runtime alone."
	s.answer("logs.out", "locus starting\n"+locusFatal+"\n")
	err = runUp(context.Background(), &bytes.Buffer{}, false)
	if err == nil || !strings.HasSuffix(err.Error(), "\nA service refused to boot, and its log says why:\n  "+locusFatal) {
		t.Fatalf("cyfr up answered %v, want Locus's FATAL line", err)
	}

	// A log that holds no refusal leaves the start's own failure.
	s.answer("logs.out", "cyfr is starting\n")
	err = runUp(context.Background(), &bytes.Buffer{}, false)
	if err == nil || strings.Contains(err.Error(), "FATAL") || !strings.Contains(err.Error(), "cyfr did not become healthy") {
		t.Errorf("cyfr up answered %v", err)
	}
}

// After its start `cyfr up` reads cyfr's log through the engine, only the
// lines since the container's current start, so an earlier boot's notice
// is never said again. On a first start, the boot having logged that no
// one is set up yet, it says how the first person is set up: on this
// machine's screen when the cyfr-screen service runs, after a reboot when
// it is enabled and not running, otherwise through the setup link, from a
// phone or laptop with Tailscale on for a tailnet address. With no setup
// token in .env there is no link to open: off the screen it says nothing
// of setup. Over SSH the private address, which opens nothing where the
// person sits, is said nowhere, the setup link at it neither. With no
// browser address, every start then names cyfr access browser among the
// other ways in, with a display or none. Any later start, and a log that
// cannot be read, says the start and Prism's addresses alone besides.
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
	}{
		{name: "public", env: scenarioEnv, log: "booting\n" + line, exit: "0", container: true, display: true,
			after: "Open https://cyfr.example.com/setup#" + token + " to set up its first person.\n"},
		{name: "public over SSH", env: scenarioEnv, log: "booting\n" + line, exit: "0", container: true, remote: true,
			after: "Open https://cyfr.example.com/setup#" + token + " to set up its first person.\n"},
		{name: "tailnet", env: tailnet, log: line, exit: "0", container: true,
			after: "Open https://cyfr.tail1234.ts.net/setup#" + token + " on your phone or laptop, with Tailscale on, to set up its first person.\n"},
		{name: "local with a display", env: local, log: line, exit: "0", container: true, display: true,
			after: "Open " + testPrivateAt + "4123/setup#" + token + " to set up its first person.\n"},
		{name: "local with no display", env: local, log: line, exit: "0", container: true,
			after: "Open " + testPrivateAt + "4123/setup#" + token + " to set up its first person.\n"},
		{name: "local over SSH", env: local, log: line, exit: "0", container: true, remote: true},
		{name: "a screen to reboot into", env: local, log: line, exit: "0", container: true, enabled: true,
			after: "Now run sudo reboot. This screen opens setup at power-on.\n"},
		{name: "a screen to reboot into over SSH", env: local, log: line, exit: "0", container: true, enabled: true, remote: true,
			after: "Now run sudo reboot. This screen opens setup at power-on.\n"},
		{name: "a screen that runs", env: local, log: line, exit: "0", container: true, enabled: true, active: true,
			after: "Setup is on this screen (Ctrl+Alt+F1).\n"},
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
			if head.PublicURL == "" {
				want += "\nOther ways in, any time:\n  cyfr access browser      use a web browser instead of the app\n"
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

// `cyfr up` starts through the engine's one start path, under the lock,
// after the stack's check, and prints the home's address from its head; a
// start that answers a refusal, as a tailnet node that is not .env's, is
// that refusal's sentence and a failure, and a stack the check refuses
// starts nothing.
func TestUpStartsThroughTheEngine(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	var out bytes.Buffer
	if err := runUp(context.Background(), &out, false); err != nil {
		t.Fatalf("cyfr up: %v", err)
	}
	want := []string{"ENGINE lock up", "ENGINE resume", "ENGINE check-stack", "ENGINE start up", profiles + "up -d", profiles + "ps -q cyfr"}
	if log := s.log(); !slices.Equal(log, want) {
		t.Errorf("cyfr up ran\n%s\nwant\n%s", strings.Join(log, "\n"), strings.Join(want, "\n"))
	}
	if !strings.Contains(out.String(), "  Prism on this computer: "+testPrivate+"/\n  Prism in a browser:     https://cyfr.example.com/\n") || strings.Contains(out.String(), "CYFR_HOST") {
		t.Errorf("cyfr up does not print the home's address:\n%s", out.String())
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}

	s.engine.startReceipt = startedLocalReceipt("start")
	out.Reset()
	before := len(s.log())
	err := runUp(context.Background(), &out, false)
	if err == nil || err.Error() != access.Refuse("tailnet_node_mismatch", mismatch()).Message() || ExitStatus(err) != exitStartedLocally {
		t.Errorf("a start on this machine only made cyfr up answer %v (exit %d)", err, ExitStatus(err))
	}
	if strings.Contains(out.String(), "started") || slices.ContainsFunc(s.log()[before:], func(line string) bool { return strings.Contains(line, " logs ") }) {
		t.Errorf("cyfr up reported a start on this machine only as a start, or read the boot's log for it:\n%s", out.String())
	}

	s.engine.startReceipt = okReceipt("start")
	refused := access.Refuse("compose_env_refused", map[string]string{"key": "COMPOSE_FILE"})
	s.engine.checkErr = refused
	before = len(s.log())
	if err := runUp(context.Background(), &bytes.Buffer{}, false); err == nil || err.Error() != refused.Message() {
		t.Errorf("a stack the check refuses made cyfr up answer %v", err)
	}
	if log := s.log()[before:]; slices.Contains(log, "ENGINE start up") {
		t.Errorf("cyfr up started a stack the check refused:\n%s", strings.Join(log, "\n"))
	}
}

// `cyfr down` where CYFR's folder holds no compose file refuses as no CYFR
// set up on this computer, and takes no lock and runs no stop: the engine
// names the stack after the folder, so a stack started elsewhere is not
// the one it would stop, and a stop of nothing reported as "stopped" is
// what an operator would believe.
func TestDownRefusesAFolderWithNoComposeFile(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	if err := os.Remove("docker-compose.yml"); err != nil {
		t.Fatal(err)
	}
	folder, _ := os.Getwd()
	t.Setenv(folderVar, folder)
	out, err := runCommand(t, t.Context(), "down")
	if want := noCYFR(folder); err == nil || err.Error() != want.Error() {
		t.Fatalf("cyfr down with no compose file in the folder answered %v, want %q:\n%s", err, want, out)
	}
	if strings.Contains(out, "stopped") || len(s.log()) != 0 {
		t.Errorf("cyfr down with no compose file in the folder reported a stop or ran the engine:\n%s\n%s", out, strings.Join(s.log(), "\n"))
	}
}

// A directory that holds two main compose files, or two override files,
// is one a start refuses to choose between, and one `cyfr down` stops
// all the same: the stop reaches the project's containers by their label
// whichever file compose would load, so a stack that ran before a second
// file was laid beside its own is not left running by its own command.
func TestDownStopsAStackWhoseComposeFilesAreAmbiguous(t *testing.T) {
	for _, extra := range []string{"compose.yaml", "docker-compose.override.yml"} {
		t.Run(extra, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			if extra == "docker-compose.override.yml" {
				if err := os.WriteFile("compose.override.yml", []byte("services: {}\n"), 0640); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.WriteFile(extra, []byte("services: {}\n"), 0640); err != nil {
				t.Fatal(err)
			}
			s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}}
			var out bytes.Buffer
			if err := runDown(context.Background(), &out); err != nil || !strings.Contains(out.String(), "CYFR server stopped.") {
				t.Fatalf("cyfr down beside %s answered %v:\n%s", extra, err, out.String())
			}
			if log := s.log(); !slices.Contains(log, "ENGINE stop down all=true") {
				t.Errorf("cyfr down beside %s ran no stop:\n%s", extra, strings.Join(log, "\n"))
			}
		})
	}
}

// A folder the first run never wrote, holding only a docker-compose.yml and
// a .env, as a source checkout does: with the engine's start answered,
// `cyfr down` stops what `cyfr up` started there, as in any home.
func TestDownStopsTheSourceCheckoutUpStarted(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.engine.startReceipt = okReceipt("start")
	var out bytes.Buffer
	if err := runUp(context.Background(), &out, false); err != nil {
		t.Fatalf("cyfr up in a source checkout answered %v:\n%s", err, out.String())
	}
	out.Reset()
	s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}}
	if err := runDown(context.Background(), &out); err != nil || !strings.Contains(out.String(), "CYFR server stopped.") {
		t.Fatalf("cyfr down in the source checkout cyfr up started answered %v:\n%s", err, out.String())
	}
	if log := s.log(); !slices.Contains(log, "ENGINE stop down all=true") {
		t.Errorf("cyfr down in the source checkout ran no stop:\n%s", strings.Join(log, "\n"))
	}
}

// `cyfr down` stops every service of the project through the engine, under
// the lock, saying so before the stop's wait; a stop it cannot verify is access_uncertain's sentence and a
// failure, never "stopped". A CYFR already stopped is stopped all the
// same, and said as nothing of CYFR running, read before the stop.
func TestDownStopsEverythingUnderTheLock(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}}
	var out bytes.Buffer
	if err := runDown(context.Background(), &out); err != nil || out.String() != "Stopping the CYFR server...\nCYFR server stopped.\n" {
		t.Fatalf("cyfr down answered %v:\n%s", err, out.String())
	}
	if log := s.log(); !slices.Equal(log, []string{"ENGINE lock down", "ENGINE resume", "ENGINE runs", "ENGINE stop down all=true"}) {
		t.Errorf("cyfr down ran\n%s", strings.Join(log, "\n"))
	}
	s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "exited"}}}
	out.Reset()
	if err := runDown(context.Background(), &out); err != nil || out.String() != "Stopping the CYFR server...\nNothing of CYFR runs.\n" {
		t.Fatalf("cyfr down of a CYFR already stopped answered %v:\n%s", err, out.String())
	}
	payload := map[string]string{"observed": "caddy"}
	s.engine.stopReceipt = access.Receipt{Op: "stop", State: "accepted", Phase: "uncertain", Code: "access_uncertain", Payload: payload}
	out.Reset()
	if err := runDown(context.Background(), &out); err == nil || err.Error() != access.Refuse("access_uncertain", payload).Message() || strings.Contains(out.String(), "stopped") {
		t.Errorf("an unverified stop made cyfr down answer %v:\n%s", err, out.String())
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// A COMPOSE_* name in .env is refused, with its sentence, by every command
// that runs compose, before any docker call: compose would read it to
// choose the stack's files, project or services behind cyfr's back. The
// engine refuses it at recovery, under the lock, so the lock and the
// recovery are the only engine calls; init, which runs no compose, refuses
// an existing .env naming one, and `cyfr access status` shows the refusal.
func TestComposeKeysInEnvAreRefusedBeforeAnyDockerCall(t *testing.T) {
	want := access.Refuse("compose_env_refused", map[string]string{"key": "COMPOSE_PROFILES"}).Message()
	engineOnly := func(t *testing.T, name string, log []string) {
		t.Helper()
		for _, line := range log {
			if !strings.HasPrefix(line, "ENGINE lock ") && line != "ENGINE resume" {
				t.Errorf("cyfr %s ran %q before the refusal:\n%s", name, line, strings.Join(log, "\n"))
			}
		}
	}
	for name, command := range map[string]func(r *restoreScenario) error{
		"up":   func(*restoreScenario) error { return runUp(context.Background(), &bytes.Buffer{}, false) },
		"down": func(*restoreScenario) error { return runDown(context.Background(), &bytes.Buffer{}) },
		// The scenario's home is on the release its update installed: its
		// compose file goes back to the one before, so this update has a
		// change to make.
		"update": func(r *restoreScenario) error {
			r.edit("docker-compose.yml", string(r.compose))
			return homeStep(context.Background(), &bytes.Buffer{}, &bytes.Buffer{})
		},
		"restore": func(r *restoreScenario) error {
			return runRestore(context.Background(), r.dir, true, &bytes.Buffer{}, &bytes.Buffer{})
		},
		"access": func(*restoreScenario) error {
			return runAccess(context.Background(), access.BrowserNone, accessOptions{}, true, &bytes.Buffer{})
		},
		"access resume": func(*restoreScenario) error { return runAccessResume(context.Background(), &bytes.Buffer{}) },
		"up where CYFR is set up": func(*restoreScenario) error {
			return upSetUp(context.Background(), initOptions{}, &bytes.Buffer{}, &bytes.Buffer{})
		},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			r.edit(".env", scenarioEnv+"export COMPOSE_PROFILES=domain,tailnet\n")
			before := read(t, filepath.Join(r.project, ".env"))
			if err := command(r); err == nil || err.Error() != want {
				t.Fatalf("cyfr %s answered %v, want %q", name, err, want)
			}
			engineOnly(t, name, r.log())
			if got := read(t, filepath.Join(r.project, ".env")); got != before {
				t.Errorf("cyfr %s changed .env:\n%s", name, got)
			}
		})
	}
	// The cyfr process prints the sentence and exits 1, from a start and
	// from recovery alike.
	t.Run("the cyfr process", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		r.edit(".env", scenarioEnv+"COMPOSE_PROFILES=public\n")
		for _, args := range [][]string{{"up"}, {"access", "--resume"}} {
			_, stderr, status := runAsCyfr(t, "plain", r.project, args...)
			if wantErr := "Error: " + access.Refuse("compose_env_refused", map[string]string{"key": "COMPOSE_PROFILES"}).Message() + "\n"; status != exitFailure || stderr != wantErr {
				t.Errorf("cyfr %v exited %d, printing %q; want exit 1 and %q", args, status, stderr, wantErr)
			}
		}
	})
	t.Run("access status", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		r.edit(".env", scenarioEnv+"COMPOSE_PROFILES: public\n")
		var out bytes.Buffer
		if err := runAccessStatus(context.Background(), &out); err != nil || !strings.Contains(out.String(), want) {
			t.Errorf("cyfr access status answered %v, printing:\n%s", err, out.String())
		}
	})
}

// Through the access engine itself: `cyfr up` on an incoherent .env answers
// the boot's sentence, and on a COMPOSE_* name in .env refuses before any
// docker call.
func TestUpRefusesThroughTheRealEngine(t *testing.T) {
	for _, c := range []struct{ name, env, want string }{
		{"no browser address, at another host", "CYFR_BROWSER=none\nCYFR_HOST=cyfr.example.com\n", ""},
		{"a missing mode", "CYFR_PORT=4000\n", ""},
		{"COMPOSE_PROFILES", "CYFR_BROWSER=none\nCOMPOSE_PROFILES=domain,tailnet\n", access.Refuse("compose_env_refused", map[string]string{"key": "COMPOSE_PROFILES"}).Message()},
	} {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			t.Chdir(dir)
			if err := os.WriteFile(".env", []byte(c.env), 0600); err != nil {
				t.Fatal(err)
			}
			want := c.want
			if want == "" {
				want = bootSentence(t, c.env)
			}
			docker := &stoppedDocker{}
			useRealEngine(t, docker)
			err := runUp(context.Background(), &bytes.Buffer{}, false)
			if err == nil || err.Error() != want {
				t.Fatalf("cyfr up answered %v, want %q", err, want)
			}
			if c.want != "" && len(docker.calls) != 0 {
				t.Errorf("docker ran before the refusal: %v", docker.calls)
			}
		})
	}
}

// Every docker child a command starts runs through the engine's runner
// (access.Engine.Docker), under the lock with the watchdog and the
// sanitized environment, but for the launchers listed here with their
// reasons. A new exec of docker anywhere else in the commands fails here.
func TestEveryDockerCallRunsThroughTheEngine(t *testing.T) {
	allowed := map[string]string{
		// The pull of the images a first run, a start of cyfr up or a
		// change of how CYFR is reached needs and this machine lacks, said
		// as it goes, at a terminal with docker's own progress: a pull
		// changes nothing of the stack. initProject, upWith and
		// runAccess call it.
		"warmPull": "the pull of the images a run needs, through warmPull",
		// Whether this account reaches Docker and where that Docker runs
		// containers, before any project exists; it changes nothing.
		"askDocker": "the look at the machine before a project",
	}
	sources, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	found := map[string]int{}
	fset := token.NewFileSet()
	for _, name := range sources {
		if strings.HasSuffix(name, "_test.go") {
			continue
		}
		file, err := parser.ParseFile(fset, name, nil, 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, decl := range file.Decls {
			fn, ok := decl.(*ast.FuncDecl)
			if !ok || fn.Body == nil {
				continue
			}
			ast.Inspect(fn.Body, func(node ast.Node) bool {
				call, ok := node.(*ast.CallExpr)
				if !ok {
					return true
				}
				sel, ok := call.Fun.(*ast.SelectorExpr)
				if !ok || sel.Sel.Name != "Command" && sel.Sel.Name != "CommandContext" {
					return true
				}
				for _, arg := range call.Args {
					if lit, ok := arg.(*ast.BasicLit); ok && lit.Kind == token.STRING {
						if value, _ := strconv.Unquote(lit.Value); value == "docker" {
							found[fn.Name.Name]++
							if _, ok := allowed[fn.Name.Name]; !ok {
								t.Errorf("%s: %s starts docker itself, not through the engine's runner", fset.Position(call.Pos()), fn.Name.Name)
							}
						}
					}
				}
				return true
			})
		}
	}
	for fn, reason := range allowed {
		if found[fn] != 1 {
			t.Errorf("%s starts docker %d times, and the exception (%s) is for one", fn, found[fn], reason)
		}
	}
}

// imagesHere puts the docker stand-in first on PATH (dockerStandIn),
// logging into a folder of its own and answering every call 0, so every
// image a start names is on this machine and nothing is pulled: a run of
// cyfr over the fake engine reaches no registry.
func imagesHere(t *testing.T) {
	t.Helper()
	bin := t.TempDir()
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("FAKE_DOCKER_DIR", t.TempDir())
	dockerStandIn(t, bin)
}

// runAsCyfr runs this test binary as the cyfr process (TestMain) for the
// CYFR in dir, its folder (CYFR_FOLDER), started in another directory,
// args its command line and scenario how the fake engine answers each
// start and switch, and answers the process's stdout, its stderr and the
// status it exited with: Run's, the status main exits with.
func runAsCyfr(t *testing.T, scenario, dir string, args ...string) (string, string, int) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	process := exec.CommandContext(ctx, os.Args[0], args...)
	process.Dir = t.TempDir()
	process.Env = append(os.Environ(), asCyfr+"="+scenario, folderVar+"="+dir)
	var stdout, stderr bytes.Buffer
	process.Stdout, process.Stderr = &stdout, &stderr
	err := process.Run()
	status := 0
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		status = exit.ExitCode()
	} else if err != nil {
		t.Fatal(err)
	}
	return stdout.String(), stderr.String(), status
}

// A start that leaves the home running on this machine only, its tailnet
// machine not ready to serve it, is no success and no failed start: the
// cyfr process prints its refusal's sentence, Prima.Refusal's word for
// word, and exits 3, from cyfr up, cyfr restore and the switch of cyfr
// access alike, a machine not .env's and HTTPS off alike; a failed start
// exits 1.
func TestStartedOnThisMachineOnlyExitsThree(t *testing.T) {
	want := "Error: " + access.Refuse("tailnet_node_mismatch", mismatch()).Message() + "\n"
	check := func(t *testing.T, name, stdout, stderr string, status int) {
		t.Helper()
		if status != exitStartedLocally || stderr != want {
			t.Errorf("cyfr %s exited %d, printing %q; want exit 3 and %q", name, status, stderr, want)
		}
		if strings.Contains(stdout, "CYFR is running") || strings.Contains(stdout, "Done.") {
			t.Errorf("cyfr %s reported a start on this machine only as a success:\n%s", name, stdout)
		}
	}

	t.Run("up", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		stdout, stderr, status := runAsCyfr(t, "started-local", s.project, "up")
		check(t, "up", stdout, stderr, status)
		if _, stderr, status := runAsCyfr(t, "failed-start", s.project, "up"); status != exitFailure || !strings.Contains(stderr, "cyfr did not become healthy") {
			t.Errorf("a failed start made cyfr up exit %d, printing %q; want exit 1", status, stderr)
		}
		// Every start on this machine only exits 3 by its outcome, its own
		// refusal's sentence printed: here the tailnet's HTTPS is off.
		https := "Error: " + access.Refuse("tailnet_https_off", httpsOff()).Message() + "\n"
		if _, stderr, status := runAsCyfr(t, "https-off", s.project, "up"); status != exitStartedLocally || stderr != https {
			t.Errorf("a start with the tailnet's HTTPS off made cyfr up exit %d, printing %q; want exit 3 and %q", status, stderr, https)
		}
	})
	t.Run("restore", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		stdout, stderr, status := runAsCyfr(t, "started-local", r.project, "restore", r.dir)
		check(t, "restore", stdout, stderr, status)
		if !strings.Contains(stdout, "Declared restore "+testRestored) {
			t.Errorf("cyfr restore does not say the restore is declared:\n%s", stdout)
		}
	})
	t.Run("access", func(t *testing.T) {
		newAccessProject(t)
		imagesHere(t)
		dir, err := os.Getwd()
		if err != nil {
			t.Fatal(err)
		}
		stdout, stderr, status := runAsCyfr(t, "started-local", dir, "access", "browser", "tailnet", "--yes")
		check(t, "access browser tailnet", stdout, stderr, status)
		if !strings.Contains(stdout, "CYFR will be reached by your devices on Tailscale at ") {
			t.Errorf("cyfr access browser tailnet showed no change before making it:\n%s", stdout)
		}
		// Recovery's start is a start path too: a switch it finished on
		// this machine only exits 3.
		stdout, stderr, status = runAsCyfr(t, "resumed-local", dir, "access", "--resume")
		check(t, "access --resume", stdout, stderr, status)
		if !strings.Contains(stdout, "Recovered: ") {
			t.Errorf("cyfr access --resume does not report the recovered change:\n%s", stdout)
		}
	})
}

// A hangup, the terminal cyfr runs in closing, ends cyfr as an interrupt
// does: a join waiting for its approval is cancelled, through the engine,
// and cyfr exits 1 with tailnet_join_cancelled's sentence.
func TestAHangupCancelsAWaitingJoin(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Windows sends no SIGHUP")
	}
	newAccessProject(t)
	imagesHere(t)
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	logDir := t.TempDir()
	process := exec.Command(os.Args[0], "access", "browser", "tailnet", "--yes")
	process.Dir = dir
	process.Env = append(os.Environ(), asCyfr+"=waiting-join", "FAKE_DOCKER_DIR="+logDir)
	stdout, err := process.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	var stderr bytes.Buffer
	process.Stderr = &stderr
	if err := process.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = process.Process.Kill() })
	waiting := make(chan bool, 1)
	var printed bytes.Buffer
	go func() {
		lines := bufio.NewScanner(stdout)
		for lines.Scan() {
			printed.WriteString(lines.Text() + "\n")
			if strings.HasPrefix(lines.Text(), "Waiting for the approval") {
				waiting <- true
				break
			}
		}
		_, _ = io.Copy(io.Discard, stdout)
		close(waiting)
	}()
	select {
	case ok := <-waiting:
		if !ok {
			t.Fatalf("cyfr ended before its join waited:\n%s%s", printed.String(), stderr.String())
		}
	case <-time.After(time.Minute):
		t.Fatal("the join never waited for its approval")
	}
	if err := process.Process.Signal(syscall.SIGHUP); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- process.Wait() }()
	var exit *exec.ExitError
	select {
	case err := <-done:
		if !errors.As(err, &exit) || exit.ExitCode() != exitFailure {
			t.Fatalf("a hangup during a waiting join ended cyfr with %v, want exit 1", err)
		}
	case <-time.After(time.Minute):
		t.Fatal("a hangup did not end a waiting join")
	}
	if want := "Error: " + access.Refuse("tailnet_join_cancelled", nil).Message() + "\n"; stderr.String() != want {
		t.Errorf("a hangup during a waiting join printed %q, want %q", stderr.String(), want)
	}
	if log, _ := os.ReadFile(filepath.Join(logDir, "log")); !strings.Contains(string(log), "ENGINE cancel-waiting-join\n") {
		t.Errorf("the waiting join was not cancelled through the engine:\n%s", log)
	}
}

// Every stop of update's own, which restore's stop is too, closes Serve
// first (the engine's CloseServe), so no tailnet request reaches a stack
// that is going away: at each `docker compose stop` Serve's configuration
// is the empty one.
func TestUpdateClosesServeBeforeItStops(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	serve := filepath.Join(s.project, ".cyfr", "tailscale-serve", "serve.json")
	if err := os.MkdirAll(filepath.Dir(serve), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(serve, []byte(`{"TCP":{"443":{"HTTPS":true}},"Web":{"${TS_CERT_DOMAIN}:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4401"}}}}}`), 0644); err != nil {
		t.Fatal(err)
	}
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := e.Lock("update")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	stops := 0
	docker := observedDocker(func(ctx context.Context, c access.Call) (access.Result, error) {
		if slices.Contains(c.Args, "stop") {
			stops++
			if got, err := os.ReadFile(serve); err != nil || strings.TrimSpace(string(got)) != "{}" {
				t.Errorf("at docker compose stop #%d Serve was %q (%v), want {}", stops, got, err)
			}
		}
		return access.Result{}, nil
	})
	u := &updater{ctx: context.Background(), out: io.Discard, errOut: io.Discard, engine: observedEngine{e, docker},
		head: access.Head{Browser: access.BrowserTailnet, Host: "cyfr.tail1234.ts.net", NodeID: "nAAAAAAAAACNTRL", PublicURL: "https://cyfr.tail1234.ts.net", Port: 4000, Profiles: []string{access.BrowserTailnet}}, running: []string{"tailscale", "cyfr"}}
	if err := u.stop(); err != nil {
		t.Fatal(err)
	}
	if stops == 0 {
		t.Fatal("no docker compose stop ran")
	}
}

// A failed start can leave Serve's open configuration published (written,
// then its directory sync failed), so the stop after a failed switch
// closes Serve first as every other stop does: at its `docker compose
// stop` Serve's configuration is the empty one, and the failure is
// reported whole.
func TestUpdateClosesServeBeforeTheStopAfterAFailedStart(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	serve := filepath.Join(s.project, ".cyfr", "tailscale-serve", "serve.json")
	if err := os.MkdirAll(filepath.Dir(serve), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(serve, []byte(`{"TCP":{"443":{"HTTPS":true}},"Web":{"${TS_CERT_DOMAIN}:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4401"}}}}}`), 0644); err != nil {
		t.Fatal(err)
	}
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := e.Lock("update")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	stops := 0
	docker := observedDocker(func(ctx context.Context, c access.Call) (access.Result, error) {
		if slices.Contains(c.Args, "stop") {
			stops++
			if got, err := os.ReadFile(serve); err != nil || strings.TrimSpace(string(got)) != "{}" {
				t.Errorf("at the failure cleanup's docker compose stop Serve was %q (%v), want {}", got, err)
			}
		}
		return access.Result{}, nil
	})
	u := &updater{ctx: context.Background(), version: "0.9.0", oldRelease: "0.8.0", snapshot: "backups/snapshot", out: io.Discard, errOut: io.Discard, engine: observedEngine{e, docker},
		head: access.Head{Browser: access.BrowserTailnet, Host: "cyfr.tail1234.ts.net", NodeID: "nAAAAAAAAACNTRL", PublicURL: "https://cyfr.tail1234.ts.net", Port: 4000, Profiles: []string{access.BrowserTailnet}}}
	err = u.stopAfterSwitch(errors.New("Serve configuration directory sync failed"))
	want := "Release 0.9.0 did not start (Serve configuration directory sync failed); the stack is left stopped.\nThe snapshot of release 0.8.0 is backups/snapshot; restore it with:\n  cyfr restore backups/snapshot"
	if err == nil || err.Error() != want {
		t.Errorf("the failure cleanup answered %v, want %q", err, want)
	}
	if stops != 1 {
		t.Fatalf("the failure cleanup ran %d docker compose stops, want 1", stops)
	}
}

// Serve that does not close stops nothing after a failed start, since no
// stop leaves Serve's open configuration behind: no docker call runs, and
// the failure says the stack was not stopped and how to stop it.
func TestUpdateStopsNothingAfterAFailedStartWhileServeDoesNotClose(t *testing.T) {
	newUpdateScenario(t, shippedCompose(t), nil)
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := e.Lock("update")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	var calls [][]string
	docker := observedDocker(func(ctx context.Context, c access.Call) (access.Result, error) {
		calls = append(calls, c.Args)
		return access.Result{}, nil
	})
	u := &updater{ctx: context.Background(), version: "0.9.0", oldRelease: "0.8.0", snapshot: "backups/snapshot", out: io.Discard, errOut: io.Discard,
		engine: closeServeFails{observedEngine{e, docker}, errors.New("no space left on device")},
		head:   access.Head{Browser: access.BrowserTailnet, Host: "cyfr.tail1234.ts.net", NodeID: "nAAAAAAAAACNTRL", PublicURL: "https://cyfr.tail1234.ts.net", Port: 4000, Profiles: []string{access.BrowserTailnet}}}
	err = u.stopAfterSwitch(errors.New("cyfr did not become healthy"))
	want := "Release 0.9.0 did not start (cyfr did not become healthy), and Tailscale Serve could not be closed (no space left on device), so nothing was stopped and the stack may still be running with Serve open; stop it with 'cyfr down'.\nThe snapshot of release 0.8.0 is backups/snapshot; restore it with:\n  cyfr restore backups/snapshot"
	if err == nil || err.Error() != want {
		t.Errorf("the failure cleanup answered %v, want %q", err, want)
	}
	if len(calls) != 0 {
		t.Errorf("the failure cleanup ran docker with Serve not closed: %q", calls)
	}
}

// closeServeFails is an engine whose CloseServe fails with err.
type closeServeFails struct {
	observedEngine
	err error
}

func (e closeServeFails) CloseServe(ctx context.Context) error { return e.err }

// observedEngine is an engine whose docker calls run through docker.
type observedEngine struct {
	stackEngine
	docker access.Docker
}

func (e observedEngine) Docker() access.Docker { return e.docker }

// observedDocker is a docker answering each call with its function.
type observedDocker func(context.Context, access.Call) (access.Result, error)

func (f observedDocker) Run(ctx context.Context, c access.Call) (access.Result, error) {
	return f(ctx, c)
}

// tailnetDocker is a docker the real engine starts a tailnet server through:
// the configuration compose gives it is the real Docker Compose's, the
// stack starts and cyfr is healthy, and the tailscale service reports the
// machine node, id; it records each call.
type tailnetDocker struct {
	mu       sync.Mutex
	node, id string
	calls    [][]string
}

func (d *tailnetDocker) Run(ctx context.Context, c access.Call) (access.Result, error) {
	d.mu.Lock()
	d.calls = append(d.calls, c.Args)
	d.mu.Unlock()
	line := strings.Join(c.Args, " ")
	switch {
	case c.Args[0] == "compose" && slices.Contains(c.Args, "config"):
		process := exec.CommandContext(ctx, "docker", c.Args...)
		for _, entry := range os.Environ() {
			if !strings.HasPrefix(entry, "COMPOSE_") {
				process.Env = append(process.Env, entry)
			}
		}
		var stdout, stderr bytes.Buffer
		process.Stdout, process.Stderr = &stdout, &stderr
		err := process.Run()
		res := access.Result{Stdout: stdout.Bytes(), Stderr: stderr.Bytes()}
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			res.ExitCode = exit.ExitCode()
			return res, fmt.Errorf("exit status %d", res.ExitCode)
		}
		return res, err
	case (c.Args[0] == "exec" || c.Args[0] == "compose" && slices.Contains(c.Args, "exec")) && strings.Contains(line, "tailscale status --json"):
		status := fmt.Sprintf(`{"BackendState":"Running","Self":{"DNSName":%q,"ID":%q},"CertDomains":[%q]}`, d.node+".", d.id, d.node)
		return access.Result{Stdout: []byte(status)}, nil
	case c.Args[0] == "ps" && strings.Contains(line, "label=com.docker.compose.project="):
		project := access.ProjectName(".")
		return access.Result{Stdout: []byte(`{"name":"` + project + `-cyfr-1","service":"cyfr","state":"running"}` + "\n" + `{"name":"` + project + `-tailscale-1","service":"tailscale","state":"running"}` + "\n")}, nil
	case c.Args[0] == "inspect":
		return access.Result{Stdout: []byte(`{"Status":"running","ExitCode":0,"Health":{"Status":"healthy"}}`)}, nil
	}
	return access.Result{}, nil
}

// newTailnetHome makes the working directory a project of the shipped
// compose file whose .env, init's, holds the tailnet head of the machine
// cyfr.tail1234.ts.net (node nAAAAAAAAACNTRL), and answers its directory.
func newTailnetHome(t *testing.T) string {
	t.Helper()
	compose := shippedCompose(t)
	dir := filepath.Join(t.TempDir(), "home")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	text, _ := newEnvFromTemplate(t)
	t.Chdir(dir)
	d, err := access.Derive(access.Target{Browser: access.BrowserTailnet}, access.Current{Port: 4000}, &access.Join{Name: "cyfr.tail1234.ts.net", NodeID: "nAAAAAAAAACNTRL"})
	if err != nil {
		t.Fatal(err)
	}
	env, err := access.EditEnv([]byte(text), d.Assignments, d.Removals)
	if err != nil {
		t.Fatal(err)
	}
	for name, content := range map[string][]byte{"docker-compose.yml": compose, ".env": env} {
		if err := os.WriteFile(name, content, 0600); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

// Through the real engine and Docker Compose's own configuration: a
// tailnet server whose Serve is closed, its machine now the one .env names,
// is served on the tailnet again by `cyfr access browser tailnet --yes`: the switch
// of the head .env holds, its start only, opens Serve.
func TestAccessTailnetServesAClosedHomeAgainThroughTheRealEngine(t *testing.T) {
	requireCompose(t)
	newTailnetHome(t)
	before := read(t, ".env")
	serve := filepath.Join(".cyfr", "tailscale-serve", "serve.json")
	if err := os.MkdirAll(filepath.Dir(serve), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(serve, []byte("{}"), 0644); err != nil {
		t.Fatal(err)
	}
	docker := &tailnetDocker{node: "cyfr.tail1234.ts.net", id: "nAAAAAAAAACNTRL"}
	useRealEngine(t, docker)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	var out bytes.Buffer
	if err := runAccess(ctx, access.BrowserTailnet, accessOptions{}, true, &out); err != nil {
		t.Fatalf("cyfr access browser tailnet answered %v\n%s", err, out.String())
	}
	for _, want := range []string{"CYFR answers on this computer only right now. Once the tailnet machine checks out,", "Done. CYFR is reached by your devices on Tailscale at https://cyfr.tail1234.ts.net.\n", "  Serve: open\n"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("the reopen lacks %q:\n%s", want, out.String())
		}
	}
	if got, err := os.ReadFile(serve); err != nil || strings.TrimSpace(string(got)) == "{}" {
		t.Errorf("Serve's configuration is %q (%v), want it open", got, err)
	}
	if read(t, ".env") != before {
		t.Error("the reopen rewrote .env")
	}
	for _, call := range docker.calls {
		if slices.Contains(call, "stop") || slices.Contains(call, "down") {
			t.Errorf("the reopen stopped something: %v", call)
		}
	}
}

// Through the real engine and Docker Compose's own configuration: `cyfr up`
// of a tailnet server whose machine is another node starts the server on this
// machine only, Serve closed, and answers that refusal's sentence with
// exit status 3, never a failed start (the engine answers the receipt with
// its refusal as the error).
func TestUpStartsOnThisMachineOnlyThroughTheRealEngine(t *testing.T) {
	requireCompose(t)
	dir := newTailnetHome(t)
	docker := &tailnetDocker{node: "cyfr-1.tail1234.ts.net", id: "nBBBBBBBBBCNTRL"}
	useRealEngine(t, docker)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	var out bytes.Buffer
	err := runUp(ctx, &out, false)
	var refusal *access.Refusal
	if !errors.As(err, &refusal) || refusal.Code != "tailnet_node_mismatch" || err.Error() != refusal.Message() || ExitStatus(err) != exitStartedLocally {
		t.Fatalf("cyfr up answered %v (exit %d), want tailnet_node_mismatch's sentence and exit 3\n%s", err, ExitStatus(err), out.String())
	}
	if serve, err := os.ReadFile(filepath.Join(".cyfr", "tailscale-serve", "serve.json")); err != nil || strings.TrimSpace(string(serve)) != "{}" {
		t.Errorf("Serve's configuration is %q (%v), want it closed", serve, err)
	}
	for _, call := range docker.calls {
		if slices.Contains(call, "logs") {
			t.Errorf("cyfr up read the boot's log for a home that started: %v", call)
		}
	}

	// The cyfr process itself, over the same engine and docker, exits 3.
	_, stderr, status := runAsCyfr(t, "real-mismatch", dir, "up", "--no-pull")
	if want := "Error: " + refusal.Message() + "\n"; status != exitStartedLocally || stderr != want {
		t.Errorf("cyfr up exited %d, printing %q; want exit 3 and %q", status, stderr, want)
	}
}

// A start whose pull of an image this machine lacks fails cannot start:
// it ends there, before the start, naming the image in Docker's words,
// said once, and the next step, cyfr up's or the CYFR app's Try again,
// where it went on to a start that failed with nothing to do next. An
// image a service builds is warned of instead, and the start goes on to
// build it.
func TestAStartWhosePullFailsStartsNothing(t *testing.T) {
	for _, c := range []struct {
		name      string
		withLink  bool
		buildable bool
		again     string
	}{
		{"cyfr up", true, false, "run cyfr up again"},
		{"the CYFR app's Set up and start", false, false, "press Try again"},
		{"an image a service builds", true, true, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.engine.startReceipt = okReceipt("start")
			// cyfr's image no service builds; locus's, the shipped file builds.
			image := pulledImage(t, "ghcr.io/cyfrworks/cyfr:")
			if c.buildable {
				image = pulledImage(t, "ghcr.io/cyfrworks/cyfr-locus:")
			}
			s.answer("image.absent", image+"\n")
			s.answer("pull.err", "Error response from daemon:\n  manifest unknown\n")
			s.answer("pull.exit", "1")
			e, err := openEngine(".")
			if err != nil {
				t.Fatal(err)
			}
			var out bytes.Buffer
			err = upWith(context.Background(), e, &out, c.withLink, true)
			log := s.log()
			if c.buildable {
				warned := "Warning: the image " + shortDigest(image) + " could not be pulled (Error response from daemon: manifest unknown), and this computer does not have it; the start builds it\n"
				if err != nil || !strings.Contains(out.String(), warned) || !slices.Contains(log, "ENGINE start up") {
					t.Fatalf("a failed pull of a built image answered %v, want a warning and the start:\n%s", err, out.String())
				}
				return
			}
			want := "CYFR did not start: the image " + shortDigest(image) + " could not be pulled (Error response from daemon: manifest unknown), and this computer does not have it. Check that this computer reaches the network, then " + c.again
			if err == nil || err.Error() != want {
				t.Fatalf("the start answered %v, want %q:\n%s", err, want, out.String())
			}
			if strings.Contains(out.String(), "manifest unknown") || strings.Contains(out.String(), "continuing anyway") {
				t.Errorf("the start said Docker's words beside its refusal, or went on:\n%s", out.String())
			}
			if slices.Contains(log, "ENGINE start up") {
				t.Errorf("the start went on past the failed pull:\n%s", strings.Join(log, "\n"))
			}
		})
	}
}

// pulledImage is the image of the scenario's compose file whose reference
// begins with prefix.
func pulledImage(t *testing.T, prefix string) string {
	t.Helper()
	for _, image := range imagesFromCompose("docker-compose.yml", existingSelection(".env").profiles) {
		if strings.HasPrefix(image, prefix) {
			return image
		}
	}
	t.Fatalf("the scenario's start runs no image %s…", prefix)
	return ""
}

// A start looks for and pulls the images the stack's configuration runs,
// docker-compose.override.yml's included: an override naming another
// image for cyfr is the one looked for and pulled, never the base file's,
// which compose would not run.
func TestAStartPullsTheImageAnOverrideNames(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.engine.startReceipt = okReceipt("start")
	base := pulledImage(t, "ghcr.io/cyfrworks/cyfr:")
	const local = "proof/cyfr:local"
	if err := os.WriteFile("docker-compose.override.yml", []byte("services:\n  cyfr:\n    image: "+local+"\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	s.answer("image.absent", local+"\n"+base+"\n")
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := upWith(context.Background(), e, &out, true, true); err != nil {
		t.Fatalf("the start answered %v:\n%s", err, out.String())
	}
	var pulls, looks []string
	for _, line := range s.log() {
		line, _, _ = strings.Cut(line, " {")
		switch {
		case strings.HasPrefix(line, "pull "):
			pulls = append(pulls, line)
		case strings.HasPrefix(line, "image inspect "):
			looks = append(looks, line)
		}
	}
	if !slices.Equal(pulls, []string{"pull --quiet " + local}) {
		t.Errorf("the start pulled %q, want the override's image alone", pulls)
	}
	if slices.ContainsFunc(looks, func(l string) bool { return strings.HasSuffix(l, " "+base) }) {
		t.Errorf("the start looked for the base file's image %s, which compose does not run:\n%s", base, strings.Join(looks, "\n"))
	}
}

// A start of a CYFR that is set up pulls the images its compose file
// starts that this machine lacks, that one alone, before the start, as the
// first run says it; with every image there it pulls nothing, and with
// --no-pull it does not look.
func TestUpPullsOnlyTheImagesThisMachineLacks(t *testing.T) {
	for _, c := range []struct {
		name   string
		absent bool
		noPull bool
	}{{"one absent", true, false}, {"all present", false, false}, {"one absent, --no-pull", true, true}} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.engine.startReceipt = okReceipt("start")
			images := imagesFromCompose("docker-compose.yml", existingSelection(".env").profiles)
			if len(images) < 2 {
				t.Fatalf("the scenario's start names %d images", len(images))
			}
			if c.absent {
				s.answer("image.absent", images[1]+"\n")
			}
			var out bytes.Buffer
			if err := upSetUp(context.Background(), initOptions{noPull: c.noPull}, &out, &out); err != nil {
				t.Fatalf("cyfr up answered %v:\n%s", err, out.String())
			}
			log := s.log()
			var pulls, looks []string
			for _, line := range log {
				// The pull runs in this process's group, as the first
				// run's does, so Ctrl-C reaches it: the stand-in notes that.
				line, _, _ = strings.Cut(line, " {")
				switch {
				case strings.HasPrefix(line, "pull "):
					pulls = append(pulls, line)
				case strings.HasPrefix(line, "image inspect "):
					looks = append(looks, line)
				}
			}
			var want []string
			if c.absent && !c.noPull {
				want = []string{"pull --quiet " + images[1]}
				if !strings.Contains(out.String(), "Pulling "+shortDigest(images[1])+"\n") {
					t.Errorf("the start did not say its pull:\n%s", out.String())
				}
				if slices.IndexFunc(log, func(l string) bool { return strings.HasPrefix(l, want[0]) }) > slices.Index(log, "ENGINE start up") {
					t.Errorf("the pull came after the start:\n%s", strings.Join(log, "\n"))
				}
			}
			if !slices.Equal(pulls, want) {
				t.Errorf("docker pulled %q, want %q", pulls, want)
			}
			if wantLooks := len(images); c.noPull && len(looks) != 0 || !c.noPull && len(looks) != wantLooks {
				t.Errorf("docker looked at %d images (--no-pull %v), want one look each unless --no-pull:\n%s", len(looks), c.noPull, strings.Join(looks, "\n"))
			}
			if !slices.Contains(log, "ENGINE start up") {
				t.Errorf("cyfr up did not start:\n%s", strings.Join(log, "\n"))
			}
		})
	}
}
