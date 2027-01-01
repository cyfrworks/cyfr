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
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// testReadsApart is the time between two reads of the access engine's that
// must agree, which every test waits out: shorter than cyfr's own
// (access.ReadsApart), and still a real wait. The product's value is held by
// the access engine's own tests, and by the runs of this binary that the tests
// of real Docker Compose (requireCompose) start. TestMain sets it once, before
// any test begins.
const testReadsApart = 50 * time.Millisecond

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
// terminal for sudo, no port of a domain's taken, and every root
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
		selinux:        func(context.Context) (bool, error) { return false, nil },
		installed:      func(string) bool { return false },
		there:          func(string) bool { return false },
		installedByRPM: func(string) bool { return false },
		localData:      func() (string, error) { return testAccountFolder("Local") },
		localCache:     func() (string, error) { return testAccountFolder("Cache") },
		running:        func() bool { return false },
		groups:         func(context.Context, string) []string { return nil },
		portTaken:      func(int) bool { return false },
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

// testAccountFolder is a folder of the test's own account, the one its home
// names now.
func testAccountFolder(name string) (string, error) {
	home, err := os.UserHomeDir()
	return filepath.Join(home, name), err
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
	// No test takes a lock of this computer's, nor does a cyfr that one runs.
	access.ProjectLocks = func() string { return cmp.Or(os.Getenv("CYFR_TEST_LOCKS"), os.TempDir()) }
	// No test opens the browser of the machine it runs on: a test that
	// opens one stands in for both.
	hasDisplay = func() bool { return false }
	launchBrowser = func(string) error { return errors.New("a test launched the browser without standing in for it") }
	// Nor does one ask GitHub which release is the newest: a test whose command
	// does says which it is.
	latestRelease = func(context.Context) (string, error) {
		return "", errors.New("a test asked for the newest release without standing in for it")
	}
	// Nor does a test observe or change the machine it runs on: every test,
	// and every run of this binary as cyfr, stands on testMachine unless
	// it stands in for a machine of its own (standInMachine).
	machine = testMachine(cmp.Or(os.Getenv(testSystem), "linux"))
	if os.Getenv(realBounds) == "" {
		access.ReadsApart = testReadsApart
	}
	// Under the race detector every program this binary begins sleeps a
	// second at its exit (GORACE atexit_sleep_ms) for reports that come
	// late, and the suite begins hundreds of them. A race found still sets the exit status.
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
	// Run as the cyfr process, it is the process main runs (Run), its exit
	// status the one cyfr exits with, over a fake engine.
	if scenario := os.Getenv(asCyfr); scenario == "real-mismatch" {
		openEngine = func(dir string) (stackEngine, error) {
			e, err := access.Open(dir, marked(&tailnetDocker{node: "cyfr-1.tail1234.ts.net", id: "nBBBBBBBBBCNTRL"}))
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
			e, err := access.Open(dir, marked(docker))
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
			s.startReceipt = startedLocalFor("start", "tailnet_https_off", unservedHTTPSOff())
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
	os.Setenv("CYFR_TEST_LOCKS", home)
	os.Setenv("APPDATA", filepath.Join(home, "AppData", "Roaming"))
	os.Setenv("LOCALAPPDATA", filepath.Join(home, "AppData", "Local"))
	// Nor does a test reach a CYFR of the machine's: CYFR's folder is the
	// one in that account's folder unless a test names one of its own.
	os.Unsetenv(folderVar)
	// Nor does a cyfr a test runs ask GitHub for a release by itself.
	os.Setenv("CYFR_NO_UPDATE_CHECK", "1")
	code := m.Run()
	os.RemoveAll(home)
	os.Exit(code)
}
