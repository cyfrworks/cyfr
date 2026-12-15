// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
)

// hostingEnv is a hosting machine's .env as cyfr up --enterprise writes
// its access settings: proxy with no browser address of its own, one
// trusted hop, the link off by its line's absence, none of one CYFR's
// keys.
const hostingEnv = "CYFR_ENTERPRISE=on\nCYFR_BROWSER=proxy\nCYFR_HOST=localhost\nCYFR_PORT=4000\nCYFR_PROXY_PUBLISH=127.0.0.1:4001\nCYFR_TRUSTED_PROXY_HOPS=1\n"

// `cyfr up --enterprise` where no CYFR is set up writes a hosting
// machine's .env:
// CYFR_ENTERPRISE=on, the proxy head with no browser address of its own
// behind one trusted hop at the default publication, the link off (no
// CYFR_LINK line, which both sides read as off), the
// machine's keys and no line of one CYFR's (keyring, id, setup token,
// tunnel key), which the release boots; it asks nothing, starts the
// machine and ends on the create command with no setup link, and run again, as ensureEnvFileKeys, adds none of one
// CYFR's keys.
func TestUpEnterpriseWritesAHostingMachine(t *testing.T) {
	scenario := newFirstRunScenario(t)
	askTerminal = func() bool { return true }
	askInput = noInput{t}
	text, err := runCommand(t, t.Context(), "up", "--no-pull", "--enterprise")
	if err != nil {
		t.Fatalf("up --enterprise: %v\n%s", err, text)
	}
	env := projectEnv(t)
	for key, want := range map[string]string{
		release.EnterpriseVar: "on", "CYFR_BROWSER": access.BrowserProxy, "CYFR_HOST": "localhost",
		"CYFR_PROXY_PUBLISH": access.DefaultPublish, "CYFR_TRUSTED_PROXY_HOPS": "1",
	} {
		if got, _ := env.value(key); got != want {
			t.Errorf(".env's %s is %q, want %q", key, got, want)
		}
	}
	for _, key := range append([]string{"CYFR_PUBLIC_URL", "CYFR_LINK"}, cyfrKeys...) {
		if n := len(env.assignments(key)); n != 0 {
			t.Errorf("a hosting machine's .env assigns %s on %d lines, want none", key, n)
		}
	}
	for _, key := range []string{secretKeyBaseVar, backendsKeyVar, workerRootVar, serviceKeyVar, buildsKeyVar} {
		if v, _ := env.value(key); v == "" {
			t.Errorf("a hosting machine's .env has no %s", key)
		}
	}
	values := envAssignments(".env")
	boot, err := access.ResolveBoot(access.BootInput{File: values, Process: values, Release: true})
	if err != nil {
		t.Fatalf("the hosting machine's .env does not boot: %v", engineFailure(err))
	}
	if boot.Head.Browser != access.BrowserProxy || boot.BrowserAddress != "" || boot.Published == nil || boot.Head.Link() {
		t.Errorf("the hosting machine boots as %+v at %q, want proxy with no browser address, its listener published, the link off", boot.Head, boot.BrowserAddress)
	}
	if strings.Contains(text, "/setup#") || !strings.HasSuffix(text, "  "+hostingCreate(scenario.project)+"\n") || !strings.Contains(text, "The hosting machine started: your proxy forwards each CYFR's address to http://"+access.DefaultPublish+".") {
		t.Errorf("up --enterprise printed:\n%s", text)
	}
	if changes, err := ensureEnvFileKeys(".env"); err != nil || len(changes) != 0 {
		t.Errorf("cyfr up over the hosting machine's .env adds %v (%v)", changes, err)
	}
}

// Every cyfr up that starts a hosting machine ends on the command that
// makes each CYFR, so one whose first run ended before its start (an
// interrupt) is told its next step when cyfr up goes on. The command
// enters CYFR's folder first, so it runs as printed from anywhere, the
// home a new login lands in included.
func TestUpOnAHostingMachineEndsOnTheCreateCommand(t *testing.T) {
	s := newFirstRunScenario(t)
	if _, err := runCommand(t, t.Context(), "up", "--no-pull", "--enterprise"); err != nil {
		t.Fatalf("up --enterprise: %v", err)
	}
	_ = upCmd.Flags().Set("enterprise", "false")
	text, err := runCommand(t, t.Context(), "up")
	if err != nil {
		t.Fatalf("up on the hosting machine: %v\n%s", err, text)
	}
	if !strings.HasSuffix(text, "Next: make each CYFR at the address your proxy serves it; the answer is its setup link:\n  "+hostingCreate(s.project)+"\n") {
		t.Errorf("up on the hosting machine printed:\n%s", text)
	}
	if !strings.Contains(text, "Starting the hosting machine...\nThe hosting machine started: ") {
		t.Errorf("up on the hosting machine does not say its start as it begins:\n%s", text)
	}
	if want := "\n  cd " + s.project + " && docker compose exec cyfr bin/cyfr rpc "; !strings.Contains(text, want) {
		t.Errorf("the create command does not enter CYFR's folder, %s:\n%s", s.project, text)
	}
}

// A folder a shell would split is quoted in the create command.
func TestTheCreateCommandQuotesTheFolder(t *testing.T) {
	if got := hostingCreate("/home/ann/my cyfr"); !strings.HasPrefix(got, "cd '/home/ann/my cyfr' && docker compose exec cyfr ") {
		t.Errorf("the create command is %s", got)
	}
}

// The create command up --enterprise ends on is bare docker, which a
// terminal older than the account's docker group cannot run: where the
// first run itself ran through the group (groupRunning), it says to log in
// again before that command, and in a terminal that holds the group it
// says nothing of it.
func TestUpEnterpriseSaysToLogInAgainWhereItRanThroughTheDockerGroup(t *testing.T) {
	const relogin = "Log in again first: the docker group applies from your next login.\n"
	for _, through := range []bool{true, false} {
		t.Run(fmt.Sprintf("through the group %v", through), func(t *testing.T) {
			newFirstRunScenario(t)
			askInput = noInput{t}
			saved := groupRunning
			t.Cleanup(func() { groupRunning = saved })
			groupRunning = through
			var out bytes.Buffer
			if err := firstRunHere(context.Background(), initOptions{noPull: true, enterprise: true}, &out, &out); err != nil {
				t.Fatalf("up --enterprise: %v\n%s", err, out.String())
			}
			text := out.String()
			said := strings.Index(text, relogin)
			if through && (said < 0 || said > strings.Index(text, "docker compose exec cyfr")) {
				t.Errorf("up --enterprise through the docker group does not say to log in again before the create command:\n%s", text)
			}
			if !through && said >= 0 {
				t.Errorf("up --enterprise in a terminal that holds the group says to log in again:\n%s", text)
			}
		})
	}
}

// A hosting machine serves no CYFR of its own at its loopback: a command
// that calls there where CYFR's folder is a hosting machine's, from any
// directory, says so and how to name one, and asks it nothing; where it is
// an ordinary CYFR's it calls it.
func TestACommandOnAHostingMachineNamesNoCYFROfItsOwn(t *testing.T) {
	for _, command := range []string{"status", "whoami", "log list", "decision list", "athanor", "programs list", "key list"} {
		t.Run(command, func(t *testing.T) {
			argv := strings.Fields(command)
			srv := newCLIServer(t, "")
			folder := t.TempDir()
			t.Setenv(folderVar, folder)
			t.Chdir(t.TempDir())
			if err := os.WriteFile(filepath.Join(folder, ".env"), []byte(hostingEnv), 0o600); err != nil {
				t.Fatal(err)
			}
			_, err := runCLI(t, srv, argv...)
			if err == nil || err.Error() != "A hosting machine has no CYFR of its own: name one with --url https://<its address>." {
				t.Errorf("cyfr %s on a hosting machine answered %v", command, err)
			}
			if n := srv.count(); n != 0 {
				t.Errorf("cyfr %s on a hosting machine asked its loopback %d times", command, n)
			}
			if err := os.WriteFile(filepath.Join(folder, ".env"), []byte("CYFR_PORT=4000\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			_, _ = runCLI(t, srv, argv...)
			if srv.count() == 0 {
				t.Errorf("cyfr %s for an ordinary CYFR asked nothing", command)
			}
		})
	}
}

// A CYFR that exists does not become a hosting machine in place: cyfr up
// --enterprise where an ordinary CYFR is set up is refused, the .env as it
// was and nothing started.
func TestUpEnterpriseRefusesAnOrdinaryCYFR(t *testing.T) {
	s := newFirstRunScenario(t)
	if out, err := firstUp(t, false); err != nil {
		t.Fatalf("the first run: %v\n%s", err, out)
	}
	before, err := os.ReadFile(".env")
	if err != nil {
		t.Fatal(err)
	}
	starts := s.engine.starts
	out, err := runCommand(t, t.Context(), "up", "--enterprise")
	dir, _ := os.Getwd()
	if err == nil || err.Error() != enterpriseInPlace(dir) || !strings.Contains(err.Error(), "take this CYFR off with cyfr uninstall (to keep its data, run cyfr backup first and move the snapshot it writes in "+filepath.Join(dir, "backups")+" out of that folder), remove what it leaves, its folder "+dir+" and its volumes, by the commands it prints, then install again with --enterprise: "+installScript+" | sh -s -- --enterprise") {
		t.Fatalf("up --enterprise over an ordinary CYFR answered %v\n%s", err, out)
	}
	if after, _ := os.ReadFile(".env"); !bytes.Equal(after, before) || s.engine.starts != starts {
		t.Errorf("the refused up --enterprise changed .env or started the stack")
	}
}

// pinHosting writes the cyfr and link lines of the release's compose file
// to the enterprise image by the verified manifest's digest, every other
// line as the release ships it; a manifest that does not verify is refused
// with the file as it was, and a file of another release, or one already
// on the enterprise image, is left alone with no manifest fetched.
func TestPinHostingPinsTheReleasesComposeToTheEnterpriseImage(t *testing.T) {
	t.Chdir(t.TempDir())
	shipped := strings.ReplaceAll(string(shippedCompose(t)), "image: ghcr.io/cyfrworks/cyfr:latest", "image: ghcr.io/cyfrworks/cyfr:"+testVersion+"@"+digestCyfr)
	saved := fetchManifest
	t.Cleanup(func() { fetchManifest = saved })
	fetched := 0
	var answer error
	fetchManifest = func(_ context.Context, v string) (*release.Manifest, error) {
		fetched++
		if answer != nil {
			return nil, answer
		}
		return &release.Manifest{Version: v, Images: testImages}, nil
	}
	// Set apart from the umask, so the pin is seen to keep the mode.
	write := func(text string) {
		t.Helper()
		if err := os.WriteFile("docker-compose.yml", []byte(text), 0o640); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod("docker-compose.yml", 0o640); err != nil {
			t.Fatal(err)
		}
	}
	read := func() string {
		t.Helper()
		data, err := os.ReadFile("docker-compose.yml")
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}

	write(shipped)
	answer = fmt.Errorf("%w: wrong identity", release.ErrUnverified)
	if err := pinHosting(context.Background(), "docker-compose.yml", testVersion); err == nil || !strings.Contains(err.Error(), "did not verify") {
		t.Errorf("an unverified manifest made pinHosting answer %v", err)
	}
	if read() != shipped {
		t.Errorf("a refused pin changed docker-compose.yml")
	}

	answer = nil
	if err := pinHosting(context.Background(), "docker-compose.yml", testVersion); err != nil {
		t.Fatalf("pinHosting: %v", err)
	}
	pinned := strings.ReplaceAll(shipped, "image: ghcr.io/cyfrworks/cyfr:"+testVersion+"@"+digestCyfr, "image: ghcr.io/cyfrworks/cyfr-enterprise:"+testVersion+"@"+digestHosting)
	pinned = strings.ReplaceAll(pinned, "image: ghcr.io/cyfrworks/cyfr-locus:latest", "image: ghcr.io/cyfrworks/cyfr-locus:"+testVersion+"@"+digestLocus)
	// Caddy and Tailscale keep their tags, at the manifest's digests.
	pinned = regexp.MustCompile(`(image: caddy:[^@\n]+)@sha256:[0-9a-f]{64}`).ReplaceAllString(pinned, "${1}@"+digestCaddy)
	pinned = regexp.MustCompile(`(image: tailscale/tailscale:[^@\n]+)@sha256:[0-9a-f]{64}`).ReplaceAllString(pinned, "${1}@"+digestTailscale)
	if got := read(); got != pinned || strings.Count(got, "cyfr-enterprise:"+testVersion+"@"+digestHosting) != 2 {
		t.Errorf("the pinned docker-compose.yml is\n%s", got)
	}
	if info, err := os.Stat("docker-compose.yml"); err != nil || info.Mode().Perm() != 0o640 {
		t.Errorf("the pinned docker-compose.yml's mode is %v (%v), want 0640", info.Mode().Perm(), err)
	}

	fetched = 0
	for _, text := range []string{pinned, strings.ReplaceAll(shipped, testVersion, "0.8.0")} {
		write(text)
		if err := pinHosting(context.Background(), "docker-compose.yml", testVersion); err != nil || read() != text {
			t.Errorf("pinHosting changed a file it leaves alone (%v)", err)
		}
	}
	if fetched != 0 {
		t.Errorf("pinHosting fetched the manifest %d times for files it leaves alone", fetched)
	}
	if err := os.Remove("docker-compose.yml"); err != nil || pinHosting(context.Background(), "docker-compose.yml", testVersion) != nil {
		t.Errorf("pinHosting refuses a folder with no docker-compose.yml")
	}
}

// `cyfr up` on a hosting machine says where the operator's proxy forwards
// to, and neither an address of the machine's own nor a setup link, and
// reads no boot log for one: each CYFR's setup link is its create's
// answer.
func TestUpOnAHostingMachinePrintsNoSetupLink(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(".env", hostingEnv)
	s.answer("ps.out", "c0ffee\n")
	var out bytes.Buffer
	if err := runUp(context.Background(), &out, false); err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out.String())
	}
	if want := "Starting the hosting machine...\nThe hosting machine started: your proxy forwards each CYFR's address to http://" + access.DefaultPublish + ".\n"; out.String() != want {
		t.Errorf("cyfr up printed\n%s\nwant\n%s", out.String(), want)
	}
	for _, line := range s.log() {
		if strings.Contains(line, " logs ") {
			t.Errorf("cyfr up read the boot's log on a hosting machine: %s", line)
		}
	}
}

// A hosting machine has no CYFR of its own to reach or show: each command
// that changes or prints how this machine's CYFR is reached or shown is
// refused there in one sentence, before it asks, writes or starts
// anything, its engine never opened and nothing run as root; cyfr access
// status still answers.
func TestAccessOnAHostingMachineIsRefused(t *testing.T) {
	dir := cyfrHere(t)
	if err := os.WriteFile(filepath.Join(dir, ".env"), []byte(hostingEnv), 0o600); err != nil {
		t.Fatal(err)
	}
	s := standInMachine(t)
	askInput = noInput{t}
	dirs := openedDirs(t)
	before := folderFiles(t, dir)
	t.Chdir(t.TempDir())
	for _, args := range [][]string{
		{"access", "browser", "none", "--yes"},
		{"access", "browser", "tailnet"},
		{"access", "browser", "proxy", "--domain", "acme.example.com", "--proxy-hops", "1", "--yes"},
		{"access", "link", "show"},
		{"access", "link", "on", "--yes"},
		{"access", "link", "rotate", "--yes"},
		{"access", "screen", "on"},
		{"access", "screen", "off"},
	} {
		command := "cyfr " + strings.Join(args[:2], " ")
		want := "A hosting machine has no CYFR of its own for " + command + " to act on: each CYFR it holds is reached at the address its proxy serves."
		if err := runCommandLine(t, args...); err == nil || err.Error() != want {
			t.Errorf("%s answered %v, want %q", strings.Join(args, " "), err, want)
		}
	}
	if len(*dirs) != 0 || s.applied != nil || s.authenticated != 0 {
		t.Errorf("a refused command opened the engine in %q, applied %q, asked sudo %d times", *dirs, s.applied, s.authenticated)
	}
	if after := folderFiles(t, dir); !slices.Equal(after, before) {
		t.Errorf("a refused command changed the folder:\n%q\nwas\n%q", after, before)
	}
	if err := runCommandLine(t, "access", "status"); err != nil && strings.Contains(err.Error(), "A hosting machine") {
		t.Errorf("cyfr access status was refused: %v", err)
	}
}

// cyfr up's ending, where the run went through the docker group
// (groupRunning), says last that docker in this terminal needs a new
// login, and in a terminal that holds the group says nothing of it.
func TestUpSaysToLogInAgainWhereItRanThroughTheDockerGroup(t *testing.T) {
	const relogin = "\nBefore you run docker yourself, log in again: the docker group applies from your next login.\n"
	for _, through := range []bool{true, false} {
		t.Run(fmt.Sprintf("through the group %v", through), func(t *testing.T) {
			newFirstRunScenario(t)
			askInput = noInput{t}
			saved := groupRunning
			t.Cleanup(func() { groupRunning = saved })
			groupRunning = through
			var out bytes.Buffer
			if err := firstRunHere(context.Background(), initOptions{noPull: true}, &out, &out); err != nil {
				t.Fatalf("up: %v\n%s", err, out.String())
			}
			text := out.String()
			if through && !strings.HasSuffix(text, relogin) {
				t.Errorf("up through the docker group does not end by saying to log in again:\n%s", text)
			}
			if !through && strings.Contains(text, "log in again") {
				t.Errorf("up in a terminal that holds the group says to log in again:\n%s", text)
			}
		})
	}
}
