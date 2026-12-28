// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"slices"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/idle"
)

// bounds are the waits a person meets in seconds that the tests wait out
// in real time: the access engine's time between two reads that must
// agree, how long a reading's work runs on after it was told to stop, and
// the screen's wait before it starts its watches again, how often a watch
// shows it works and how long it has to.
type bounds struct {
	readsApart, workEnds, watchesAgain, checkEvery, answerWithin time.Duration
}

func (b bounds) set() {
	access.ReadsApart, workEndsWithin, watchesAgain = b.readsApart, b.workEnds, b.watchesAgain
	idle.CheckEvery, idle.AnswerWithin = b.checkEvery, b.answerWithin
}

// productBounds are the bounds as cyfr holds them; testBounds the short
// ones every test waits out, each still a real wait. The screen's wait
// before it tries again is half its own, not less: each try starts the
// watches and the keyboard afresh, and a test that sees tries more often
// meets the races between them more often. The bounds' own behaviour is
// held at the product's values by the access engine's and the idle
// watch's own tests, and by the runs of this binary that the tests of
// real Docker Compose (requireCompose) start. TestMain sets them once,
// before any test begins.
var (
	productBounds = bounds{access.ReadsApart, workEndsWithin, watchesAgain, idle.CheckEvery, idle.AnswerWithin}
	testBounds    = bounds{50 * time.Millisecond, 500 * time.Millisecond, 500 * time.Millisecond, 400 * time.Millisecond, time.Second}
)

// realBounds marks a run of this test binary that a test keeping the
// product's bounds started, so it keeps them too.
const realBounds = "CYFR_CMD_TEST_REAL_BOUNDS"

// watchdogChild marks a run of this test binary that a test started as the
// engine's watchdog: one the dispatch below does not take exits at once
// rather than run the suite.
const watchdogChild = "CYFR_CMD_TEST_WATCHDOG_CHILD"

// asCyfr marks a run of this test binary that a test started as the cyfr
// process (runAsCyfr), its value how the fake engine answers each start
// and switch: started-local, every one started on this machine only, the
// machine's tailnet node not .env's; https-off, every start on this machine
// only, the tailnet's HTTPS off; resumed-local, recovery finishing a switch
// whose start was on this machine only; waiting-join, a join that waits for
// its approval until the command's context ends; failed-start, every start
// failing; handover, `cyfr update` installing a release whose program is
// this test binary, the handover real (runHandover); plain, the fake
// engine as it answers by default; real-mismatch, the real engine over a docker whose tailnet machine is
// another node (tailnetDocker); real-state, the real engine over the
// stateDocker in CYFR_CMD_TEST_DOCKER_STATE, and real-state-kill the same,
// killed at its first `compose up`.
const asCyfr = "CYFR_CMD_TEST_AS_CYFR"

// testSystem names the system testMachine is, linux unless set: a run of
// the suite with it set to darwin or windows takes those systems' paths
// wherever a test does not name its own.
const testSystem = "CYFR_CMD_TEST_SYSTEM"

// realMachine is the machine as cyfr observes it, for the one test that
// runs its real sudo calls against a stand-in sudo program.
var realMachine = machine

// testMachine is the machine the package's tests stand on: system, not
// Ubuntu 26.04, its Docker answering, nothing installed or running, no
// display manager, monitor, screen service or terminal for sudo, no port
// of a domain's taken, and every root
// step refused. No test depends on the host's system, its Docker or its
// sudo.
func testMachine(system string) machineSeams {
	refused := errors.New("a test reached the machine's root step without standing in for the machine")
	return machineSeams{
		supported:      func() bool { return false },
		arch:           func() string { return "amd64" },
		reachable:      func(context.Context) bool { return true },
		refusal:        realMachine.refusal, // asks the docker the test puts on PATH
		dockerHere:     func(context.Context) (bool, error) { return true, nil },
		installed:      func(string) bool { return false },
		appRelease:     func() string { return "" },
		appPresent:     func() bool { return false },
		running:        func() bool { return false },
		groups:         func(context.Context, string) []string { return nil },
		displayManager: func() bool { return false },
		monitor:        func() bool { return false },
		portTaken:      func(int) bool { return false },
		screenService:  func() (bool, bool, error) { return false, false, nil },
		system:         func() string { return system },
		passwordless:   func() bool { return false },
		terminal:       func() bool { return false },
		remote:         func() bool { return false },
		appArmor:       func() bool { return false },
		appArmorLoaded: func(string) (bool, bool) { return false, false },
		devices:        func() bool { return false },
		authenticate:   func() error { return refused },
		apply:          func(io.Writer, []string) error { return refused },
		applyInput:     func([]string, []byte) error { return refused },
		forget:         func() {},
	}
}

// TestMain runs the package's tests under a home of their own: the first run and
// the commands that sign in save the CLI's config under ~/.cyfr, and no
// test reads or writes the home of the person running it, nor opens its
// browser.
//
// The access engine runs each docker call through `cyfr internal
// docker-run`, a re-exec of the running binary, which under go test is
// this test binary: run so, it serves the call through the command tree as
// cyfr does, and the command exits with the call's status.
func TestMain(m *testing.M) {
	// No test opens the browser of the machine it runs on: a test that
	// opens one stands in for both.
	hasDisplay = func() bool { return false }
	launchBrowser = func(string) error { return errors.New("a test launched the browser without standing in for it") }
	// Nor does a test observe or change the machine it runs on: every test,
	// and every run of this binary as cyfr, stands on testMachine unless
	// it stands in for a machine of its own (standInMachine).
	machine = testMachine(cmp.Or(os.Getenv(testSystem), "linux"))
	keepStandInControls()
	if os.Getenv(realBounds) == "" {
		testBounds.set()
	}
	// Nor does a test reach a computer beyond this one, the account
	// service's pages a setup page reads among them: such a request ends
	// at once, as one from a computer offline does.
	computersProxy = func(r *http.Request) (*url.URL, error) {
		if host := r.URL.Hostname(); host == "localhost" || net.ParseIP(host).IsLoopback() {
			return nil, nil
		}
		return nil, errors.New("no test of the cyfr command reaches a computer beyond this one")
	}
	// Under the race detector every program this binary begins sleeps a
	// second at its exit (GORACE atexit_sleep_ms) for reports that come
	// late; setup's work's stderr goes to no test, and the suite begins
	// hundreds of them. A race found still sets the exit status.
	if os.Getenv("GORACE") == "" {
		os.Setenv("GORACE", "atexit_sleep_ms=0")
	}
	if status, ok := runStandIn(); ok {
		os.Exit(status)
	}
	// A second run through the docker group takes its command line as
	// Main does (takeGroupRun).
	if len(os.Args) == 2 && os.Args[1] == groupWord {
		args, _, err := takeGroupRun(os.Args[1:])
		if os.Getenv(fakeGroupDump) != "" {
			_, left := os.LookupEnv(groupRunVar)
			out, _ := json.Marshal(map[string]any{"args": args, "error": fmt.Sprint(err), "left": left})
			fmt.Println(string(out))
			os.Exit(0)
		}
		os.Args = append(os.Args[:1], args...)
	}
	// The program a handover started (TestUpdateHandsOverForReal), which
	// carries the handover scenario's environment on.
	if os.Getenv(handoverDir) != "" && slices.Contains(os.Args, "--continue-as") {
		os.Exit(recordHandover())
	}
	if os.Getenv(asCyfr) == "handover" {
		os.Exit(runHandover())
	}
	if len(os.Args) > 2 && os.Args[1] == internalCmd.Name() && os.Args[2] == dockerRunCmd.Name() {
		rootCmd.SetArgs(os.Args[1:])
		_ = rootCmd.Execute()
		os.Exit(2)
	}
	// Begun as setup's work (startWorkProcess), it is that work, never the
	// suite again.
	if len(os.Args) > 2 && os.Args[1] == internalCmd.Name() && os.Args[2] == setupProjectCmd.Name() {
		os.Exit(workStandIn())
	}
	// Run as the cyfr process, it is the process main runs (Run), its exit
	// status the one cyfr exits with, over a fake engine.
	if scenario := os.Getenv(asCyfr); scenario == "real-mismatch" {
		openEngine = func(dir string) (stackEngine, error) {
			e, err := access.Open(dir, &tailnetDocker{node: "cyfr-1.tail1234.ts.net", id: "nBBBBBBBBBCNTRL"})
			if err != nil {
				return nil, err
			}
			return e, nil
		}
		os.Exit(Main())
	}
	if scenario := os.Getenv(asCyfr); scenario == "real-state" || scenario == "real-state-kill" {
		docker := &stateDocker{dir: os.Getenv(stateDockerDir), killAtUp: scenario == "real-state-kill"}
		openEngine = func(dir string) (stackEngine, error) {
			e, err := access.Open(dir, docker)
			if err != nil {
				return nil, err
			}
			return e, nil
		}
		os.Exit(Main())
	}
	if scenario := os.Getenv(asCyfr); scenario != "" {
		s := installFakeEngine(nil)
		switch scenario {
		case "started-local":
			local := startedLocalReceipt("switch")
			s.startReceipt, s.switchReceipt = startedLocalReceipt("start"), &local
		case "https-off":
			s.startReceipt = startedLocalFor("start", "tailnet_https_off", httpsOff())
		case "resumed-local":
			s.resume = []access.Receipt{startedLocalReceipt("switch")}
		case "waiting-join":
			s.join = func(ctx context.Context, r access.JoinRequest) (access.Receipt, error) {
				r.OnAuthURL("https://login.tailscale.com/a/approve-test")
				<-ctx.Done()
				return access.Receipt{}, ctx.Err()
			}
		case "failed-start":
			s.startErr = errors.New("cyfr did not become healthy")
		}
		os.Exit(Main())
	}
	if os.Getenv(watchdogChild) != "" {
		fmt.Fprintln(os.Stderr, "the test binary was run as the watchdog, and the dispatch did not take it")
		os.Exit(99)
	}
	home, err := os.MkdirTemp("", "cyfr-cmd-test-home-")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Setenv("HOME", home)
	os.Setenv("USERPROFILE", home)
	// Nor does a test reach a CYFR of the machine's: CYFR's folder is the
	// one in that account's folder unless a test names one of its own.
	os.Unsetenv(folderVar)
	// Nor does an app a test serves ask GitHub for a release by itself.
	os.Setenv("CYFR_NO_UPDATE_CHECK", "1")
	code := m.Run()
	os.RemoveAll(home)
	os.Exit(code)
}
