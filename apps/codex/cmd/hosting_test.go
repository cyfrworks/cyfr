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
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
)

// hostingEnv is a hosting machine's .env as cyfr init --enterprise writes
// its access settings: proxy with no browser address of its own, one
// trusted hop, the link off by its line's absence, none of one CYFR's
// keys.
const hostingEnv = "CYFR_ENTERPRISE=on\nCYFR_BROWSER=proxy\nCYFR_HOST=localhost\nCYFR_PORT=4000\nCYFR_PROXY_PUBLISH=127.0.0.1:4001\nCYFR_TRUSTED_PROXY_HOPS=1\n"

// `cyfr init --enterprise` in a new folder writes a hosting machine's .env:
// CYFR_ENTERPRISE=on, the proxy head with no browser address of its own
// behind one trusted hop at the default publication, the link off (no
// CYFR_LINK line, which both sides read as off), the
// machine's keys and no line of one CYFR's (keyring, id, setup token,
// tunnel key), which the release boots; it asks nothing about the screen,
// ends on the create command with no setup link, and run again, as
// ensureEnvFileKeys, adds none of one CYFR's keys.
func TestInitEnterpriseWritesAHostingMachine(t *testing.T) {
	newInitProject(t)
	useFakeEngine(t)
	stubLauncher(t, true, nil)
	askInput = noInput{t}
	var out bytes.Buffer
	if err := runInit(context.Background(), initOptions{noPull: true, enterprise: true}, &out, &out); err != nil {
		t.Fatalf("init --enterprise: %v\n%s", err, out.String())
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
	text := out.String()
	if strings.Contains(text, "/setup#") || !strings.HasSuffix(text, "  "+hostingCreate+"\n") || !strings.Contains(text, "forwards it to http://"+access.DefaultPublish+".") {
		t.Errorf("init --enterprise printed:\n%s", text)
	}
	if changes, err := ensureEnvFileKeys(".env"); err != nil || len(changes) != 0 {
		t.Errorf("init run again over the hosting machine's .env adds %v (%v)", changes, err)
	}
}

// The create command init --enterprise ends on is bare docker, which a
// terminal older than the account's docker group cannot run: where init
// itself ran through the group (groupRunning), it says to log in again
// before that command, and in a terminal that holds the group it says
// nothing of it.
func TestInitEnterpriseSaysToLogInAgainWhereItRanThroughTheDockerGroup(t *testing.T) {
	const relogin = "Log in again first: the docker group applies from your next login.\n"
	for _, through := range []bool{true, false} {
		t.Run(fmt.Sprintf("through the group %v", through), func(t *testing.T) {
			newInitProject(t)
			useFakeEngine(t)
			stubLauncher(t, true, nil)
			askInput = noInput{t}
			saved := groupRunning
			t.Cleanup(func() { groupRunning = saved })
			groupRunning = through
			var out bytes.Buffer
			if err := runInit(context.Background(), initOptions{noPull: true, enterprise: true}, &out, &out); err != nil {
				t.Fatalf("init --enterprise: %v\n%s", err, out.String())
			}
			text := out.String()
			said := strings.Index(text, relogin)
			if through && (said < 0 || said > strings.Index(text, hostingCreate)) {
				t.Errorf("init --enterprise through the docker group does not say to log in again before the create command:\n%s", text)
			}
			if !through && said >= 0 {
				t.Errorf("init --enterprise in a terminal that holds the group says to log in again:\n%s", text)
			}
		})
	}
}

// A hosting machine serves no CYFR of its own at its loopback: cyfr status
// and cyfr whoami, calling there where CYFR's folder is a hosting
// machine's, from any directory, say so and how to name one, and ask it
// nothing; where it is an ordinary CYFR's they call it.
func TestStatusAndWhoamiOnAHostingMachineNameNoCYFROfItsOwn(t *testing.T) {
	for _, command := range []string{"status", "whoami"} {
		t.Run(command, func(t *testing.T) {
			srv := newCLIServer(t, "")
			folder := t.TempDir()
			t.Setenv(folderVar, folder)
			t.Chdir(t.TempDir())
			if err := os.WriteFile(filepath.Join(folder, ".env"), []byte(hostingEnv), 0o600); err != nil {
				t.Fatal(err)
			}
			_, err := runCLI(t, srv, command)
			if err == nil || err.Error() != "A hosting machine has no CYFR of its own: name one with --url https://<its address>." {
				t.Errorf("cyfr %s on a hosting machine answered %v", command, err)
			}
			if n := srv.count(); n != 0 {
				t.Errorf("cyfr %s on a hosting machine asked its loopback %d times", command, n)
			}
			if err := os.WriteFile(filepath.Join(folder, ".env"), []byte("CYFR_PORT=4000\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			_, _ = runCLI(t, srv, command)
			if srv.count() == 0 {
				t.Errorf("cyfr %s for an ordinary CYFR asked nothing", command)
			}
		})
	}
}

// A CYFR that exists does not become a hosting machine in place: init
// --enterprise over an ordinary CYFR's .env is refused, the .env as it was.
func TestInitEnterpriseRefusesAnOrdinaryCYFR(t *testing.T) {
	newInitProject(t)
	useFakeEngine(t)
	stubLauncher(t, true, nil)
	if err := runInit(context.Background(), initOptions{noPull: true}, &bytes.Buffer{}, &bytes.Buffer{}); err != nil {
		t.Fatalf("init: %v", err)
	}
	before, err := os.ReadFile(".env")
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	err = runInit(context.Background(), initOptions{noPull: true, enterprise: true}, &out, &out)
	if err == nil || !strings.Contains(err.Error(), "does not become a hosting machine in place") {
		t.Fatalf("init --enterprise over an ordinary CYFR answered %v\n%s", err, out.String())
	}
	if after, _ := os.ReadFile(".env"); !bytes.Equal(after, before) {
		t.Errorf("the refused init changed .env")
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
	if err := runUp(context.Background(), &out); err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out.String())
	}
	if want := "The hosting machine started: your proxy forwards each CYFR's address to http://" + access.DefaultPublish + ".\n"; out.String() != want {
		t.Errorf("cyfr up printed\n%s\nwant\n%s", out.String(), want)
	}
	for _, line := range s.log() {
		if strings.Contains(line, " logs ") {
			t.Errorf("cyfr up read the boot's log on a hosting machine: %s", line)
		}
	}
}
