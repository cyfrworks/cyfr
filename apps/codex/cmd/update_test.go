// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/version"
)

// The update ends on the command that goes back and what that costs, what is
// left to do where the app on another computer is behind, and, as its last line, the release that runs. The stop's
// timings are said once, as each service stopped, and not again.
func TestUpdateEndsOnTheWayBackAndTheRunningRelease(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	out, err := s.run(context.Background())
	if err != nil {
		t.Fatalf("update: %v\n%s", err, out)
	}
	_, end, done := strings.Cut(out, "\nUpdated to release 0.9.0.\n")
	want := "To go back to release 0.8.0, restore the copy this update took. That undoes everything done since, and everyone signs in and enters their Vault's credentials again:\n" +
		"  CYFR_FOLDER=" + s.project + " cyfr restore " + s.snapshotDir() + "\n" +
		filepath.Dir(s.snapshotDir()) + " holds 1 copy (1 MiB). No update removes it, so remove it once you do not need it.\n" +
		"Where the CYFR app on another computer is behind, press Update app at the bottom of its window.\n" +
		"CYFR is running on release 0.9.0.\n"
	if !done || end != want {
		t.Errorf("after \"Updated to release 0.9.0.\" the update ended on %q, want %q", end, want)
	}
	if n := strings.Count(out, "stopped cyfrd in "); n != 1 {
		t.Errorf("the update said %d times that cyfrd stopped, want once:\n%s", n, out)
	}
}

// pasted is the CYFR_FOLDER and the arguments the one restore command said
// gives cyfr, pasted into sh where another CYFR's folder is selected.
func pasted(t *testing.T, said string) (folder string, args []string) {
	t.Helper()
	lines := regexp.MustCompile(`(?m)^  (?:CYFR_FOLDER=.* )?cyfr restore .*$`).FindAllString(said, -1)
	if len(lines) != 1 {
		t.Fatalf("not one restore command, but %q in:\n%s", lines, said)
	}
	c := exec.Command("/bin/sh", "-c", `cyfr() { printf '%s\n' "$CYFR_FOLDER" "$@"; }`+"\n"+lines[0])
	c.Env = append(os.Environ(), folderVar+"=/another/cyfr")
	got, err := c.CombinedOutput()
	if err != nil {
		t.Fatalf("sh refused %q (%v): %s", lines[0], err, got)
	}
	words := strings.Split(strings.TrimSuffix(string(got), "\n"), "\n")
	return words[0], words[1:]
}

// The restore command an update prints, done or failed at its start,
// restores that update's snapshot into the CYFR it updated, wherever it is
// pasted: under another CYFR_FOLDER, and with a path a shell would split.
func TestUpdatesRestoreCommandGoesBackToTheCYFRItUpdated(t *testing.T) {
	for name, fails := range map[string]bool{"done": false, "failed at its start": true} {
		for _, folder := range []string{"cyfr", "CYFR Home", "Ada's $HOME"} {
			// The scenario's folders are made under TMPDIR.
			under := filepath.Join(t.TempDir(), folder)
			if err := os.MkdirAll(under, 0700); err != nil {
				t.Fatal(err)
			}
			t.Setenv("TMPDIR", under)
			t.Run(name+" in "+folder, func(t *testing.T) {
				s := newUpdateScenario(t, shippedCompose(t), nil)
				if fails {
					s.answer("up.exit", "1")
				}
				said, err := s.run(context.Background())
				if fails != (err != nil) {
					t.Fatalf("update answered %v:\n%s", err, said)
				}
				if fails {
					said = err.Error()
				}
				into, args := pasted(t, said)
				if want := []string{"restore", s.snapshotDir()}; into != s.project || !slices.Equal(args, want) {
					t.Errorf("pasted, it runs cyfr %q for the folder %q, want %q for %q:\n%s", args, into, want, s.project, said)
				}
			})
		}
	}
}

// The restore command is as short as it can be: it names the folder only
// where that is not the account's own cyfr, and quotes only a path the
// system's shell would not read as one word.
func TestRestoreCommandNamesTheFolderAndQuotesOnlyWhereNeeded(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	own := filepath.Join(home, "cyfr")
	s := standInMachine(t)
	for _, c := range []struct{ system, folder, snapshot, want string }{
		{"linux", "", own + "/backups/2026", "cyfr restore " + own + "/backups/2026"},
		{"linux", own, own + "/backups/2026", "cyfr restore " + own + "/backups/2026"},
		{"darwin", "/srv/cyfr", "/srv/cyfr/backups/2026", "CYFR_FOLDER=/srv/cyfr cyfr restore /srv/cyfr/backups/2026"},
		{"linux", "/srv/CYFR Home", "/srv/CYFR Home/backups/2026", "CYFR_FOLDER='/srv/CYFR Home' cyfr restore '/srv/CYFR Home/backups/2026'"},
		{"windows", "", `C:\Users\ada\cyfr\backups\2026`, `cyfr restore C:\Users\ada\cyfr\backups\2026`},
		{"windows", "", `C:\Users\Ada L\cyfr\backups\2026`, `cyfr restore 'C:\Users\Ada L\cyfr\backups\2026'`},
		{"windows", "/srv/cyfr", "/srv/cyfr/backups/2026", "$env:CYFR_FOLDER = '/srv/cyfr'; cyfr restore /srv/cyfr/backups/2026"},
	} {
		s.system = c.system
		t.Setenv(folderVar, c.folder)
		if got := restoreCommand(c.snapshot); got != c.want {
			t.Errorf("on %s with CYFR_FOLDER=%q the command is\n%s\nwant\n%s", c.system, c.folder, got, c.want)
		}
	}
}

// A live slot of a node outside this stack refuses before anything stops.
func TestUpdateRefusesAForeignLiveSlot(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("rpc.out", "CYFR_ROSTER="+`{"owners":["o1"],"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@abc","owner":"o1","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"},{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.7.9","lease_until":"2026-10-16T12:00:12Z"}]}`+"\n")
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "CYFR c1 (held by cyfr@other-host, release 0.7.9)") || !strings.Contains(err.Error(), "stop it first") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	if !s.hasCall(profiles + "exec -T cyfrd /usr/local/bin/cyfrd " + testRoster) {
		t.Errorf("the update never read the roster")
	}
	// The refusal writes no scaffold file.
	if s.hasCall("SCAFFOLD WRITE") {
		t.Errorf("the update refreshed the scaffold files before refusing:\n%s", strings.Join(s.log(), "\n"))
	}
	s.nothingStopped()
	s.composeUnchanged()
	s.noBackups()
}

// A successor that took this node's own row over, under the same node
// name, is a server outside this stack: the online read compares the owner
// the row names with the activation of the CYFR the running cyfr has open,
// and refuses before anything stops.
func TestUpdateRefusesASuccessorUnderTheSameNodeName(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("rpc.out", "CYFR_ROSTER="+`{"owners":["o1"],"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@abc","owner":"o9","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "CYFR c1 (held by cyfr@abc, release 0.8.0)") || !strings.Contains(err.Error(), "stop it first") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	s.nothingStopped()
	s.composeUnchanged()
	s.noBackups()
}

// One server runs on a database: a live server outside this stack is
// refused even on the release being installed, before the stop and in the
// offline read, naming it, since it could write the database during the
// snapshot.
func TestUpdateRefusesALiveServerOnTheTargetRelease(t *testing.T) {
	// Read once: each scenario moves the test into its own project.
	compose := shippedCompose(t)
	target := `{"instance":"c1","node":"cyfr@first-host","owner":"o2","release":"` + testVersion + `","lease_until":"2026-10-16T12:00:12Z"}`
	s := newUpdateScenario(t, compose, nil)
	s.answer("rpc.out", "CYFR_ROSTER="+`{"owners":["o1"],"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@abc","owner":"o1","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"},`+target+`]}`+"\n")
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "CYFR c1 (held by cyfr@first-host, release "+testVersion+")") || !strings.Contains(err.Error(), "stop it first") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	s.nothingStopped()
	s.composeUnchanged()
	s.noBackups()

	// Offline, the same live server is refused once the window closes, and
	// the old stack starts again.
	s = newUpdateScenario(t, compose, nil)
	s.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[`+target+`]}`+"\n")
	out, err = s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "CYFR c1 (held by cyfr@first-host, release "+testVersion+")") || !strings.Contains(err.Error(), "stop that server first") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	if !s.hasCall("ENGINE start update") {
		t.Errorf("the old stack was not started again:\n%s", strings.Join(s.log(), "\n"))
	}
	s.composeUnchanged()
	s.noBackups()
}

// A compose file that does not parse refuses; it never reads as one
// lacking nothing.
func TestUpdateRefusesAnUnreadableCompose(t *testing.T) {
	s := newUpdateScenario(t, []byte("services: [unclosed\n"), nil)
	_, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "not valid YAML") || s.dockerLog() != nil {
		t.Fatalf("update answered %v with docker calls %v", err, s.dockerLog())
	}
}

// A slot still live after the stop, past the lease window, restarts the old
// stack and refuses; the compose file is unchanged and no snapshot is taken.
func TestUpdateRestartsTheOldStackWhileASlotStaysLive(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("eval.live", "100000")
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "CYFR c1 (held by cyfr@abc, release 0.8.0)") || !strings.Contains(err.Error(), "old stack was started again") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	log := s.log()
	if !slices.Equal(log[len(log)-2:], started("update")) {
		t.Errorf("the update ended with %q, want the old stack's start", log[len(log)-2:])
	}
	if reads := strings.Count(strings.Join(log, "\n"), testLive); reads < 2 {
		t.Errorf("the offline read ran %d times, want it repeated within the window", reads)
	}
	s.composeUnchanged()
	s.noBackups()
}

// An offline read that errs or does not answer restarts the old stack; a
// roster read that errs or does not answer refuses before anything stops.
// Neither reads as an empty roster.
func TestUpdateReadsNoAnswerAsNoRoster(t *testing.T) {
	bad := map[string]struct{ out, exit string }{
		"error":     {"CYFR_LIVE_SLOTS={\"release\":\"0.8.0\",\"slots\":[]}\n", "1"},
		"no line":   {"cyfrd: no such command\n", "0"},
		"two lines": {"CYFR_LIVE_SLOTS={\"release\":\"0.8.0\",\"slots\":[]}\nCYFR_LIVE_SLOTS={\"release\":\"0.8.0\",\"slots\":[]}\n", "0"},
		"bad json":  {"CYFR_LIVE_SLOTS={\"release\":\"0.8.0\",\"slots\":\n", "0"},
		"no slots":  {"CYFR_LIVE_SLOTS={\"release\":\"0.8.0\"}\n", "0"},
	}
	for name, answer := range bad {
		t.Run("offline "+name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.answer("eval.out", answer.out)
			s.answer("eval.exit", answer.exit)
			out, err := s.run(context.Background())
			if err == nil || !strings.Contains(err.Error(), "offline roster read") {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			if log := s.log(); !slices.Equal(log[len(log)-2:], started("update")) {
				t.Errorf("the update did not restart the old stack:\n%s", strings.Join(log, "\n"))
			}
			s.composeUnchanged()
			s.noBackups()
		})
		t.Run("roster "+name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.answer("rpc.out", strings.ReplaceAll(strings.ReplaceAll(answer.out, "CYFR_LIVE_SLOTS=", "CYFR_ROSTER="), `"release"`, `"owners":["o1"],"release"`))
			s.answer("rpc.exit", answer.exit)
			out, err := s.run(context.Background())
			if err == nil || !strings.Contains(err.Error(), "roster") {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			s.nothingStopped()
			s.composeUnchanged()
			s.noBackups()
		})
	}
}

// A failed stop restarts the old stack.
func TestUpdateRestartsTheOldStackAfterAFailedStop(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("stop-locus.exit", "1")
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "stop locus failed") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	if log := s.log(); !slices.Equal(log[len(log)-2:], started("update")) || s.hasCall(profiles+"run") {
		t.Errorf("the update did not restart the old stack at once:\n%s", strings.Join(log, "\n"))
	}
	s.composeUnchanged()
	s.noBackups()
}

// A failed snapshot leaves the stack stopped and reports the reason and the
// partial snapshot: no start of the old stack, no switch.
func TestUpdateLeavesTheStackStoppedAfterAFailedSnapshot(t *testing.T) {
	t.Run("existing directory", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		if err := os.MkdirAll(s.snapshotDir(), 0700); err != nil {
			t.Fatal(err)
		}
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "The snapshot failed") || !strings.Contains(err.Error(), "file exists") {
			t.Fatalf("update answered %v\n%s", err, out)
		}
		if s.hasCall("ENGINE start") || s.hasCall(profiles+"up") {
			t.Errorf("the update started a stack after a failed snapshot")
		}
		if entries, _ := os.ReadDir(s.snapshotDir()); len(entries) != 0 {
			t.Errorf("the update wrote into an existing snapshot directory: %v", entries)
		}
		s.composeUnchanged()
	})
}

// A failed start or health check after the switch leaves the stack
// stopped, Serve closed before the stop, never the old images started, and
// prints the snapshot and the restore command.
func TestUpdateLeavesTheStackStoppedWhenTheNewReleaseFails(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("up.exit", "1")
	// The boot's refusal, whichever program of the stack logged it, is said.
	const fatal = "cyfrd: the home's database could not be read"
	s.answer("logs.out", "starting\n"+fatal+"\n")
	out, err := s.run(context.Background())
	if err == nil {
		t.Fatalf("update succeeded\n%s", out)
	}
	want := "Release 0.9.0 did not start (cyfr did not become healthy (docker compose up: exit status 1)); the stack is left stopped.\n" +
		"A service refused to boot, and its log says why:\n  " + fatal + "\n" +
		"The snapshot of release 0.8.0 is " + s.snapshotDir() + "; restore it with:\n  CYFR_FOLDER=" + s.project + " cyfr restore " + s.snapshotDir()
	if err.Error() != want {
		t.Errorf("the refusal is\n%v\nwant\n%s", err, want)
	}
	log := s.log()
	if n := len(log); n < 4 || !slices.Equal(log[n-4:], []string{profiles + "up -d", "ENGINE close-serve", profiles + "stop", profiles + "logs --no-color --no-log-prefix --tail 200"}) {
		t.Errorf("the update did not stop the stack after the failed start:\n%s", strings.Join(log, "\n"))
	}
	if n := strings.Count(strings.Join(log, "\n"), "ENGINE start update"); n != 1 {
		t.Errorf("the update started %d times, want only the new release's start, never the old stack over the switch", n)
	}
	if _, err := os.Stat(filepath.Join(s.snapshotDir(), "snapshot.json")); err != nil {
		t.Errorf("the snapshot is not complete: %v", err)
	}
	if got, _ := os.ReadFile("docker-compose.yml"); !bytes.Equal(got, switched(s.compose)) {
		t.Errorf("docker-compose.yml is not the switched file")
	}
}

// Every docker call update and restore make through the engine's runner
// carries the deadline its step allows, since the runner holds a call
// without one to 120 s: a pull 30 minutes, a stop ten minutes, a
// check of the whole home an hour, every other call two. None asks for a terminal, which the runner cannot give.
// Both start through StartWithin, waiting 900 s for cyfr's health.
func TestEveryDockerCallCarriesItsDeadline(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	if out, err := r.restore(true); err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	allowed := func(c access.Call) time.Duration {
		line := strings.Join(c.Args, " ")
		switch {
		case c.Args[0] == "pull":
			return pullTimeout
		case stackReadCall(c.Args):
			return stackReadBackstop
		case strings.Contains(line, testCheck):
			return homeCheckTimeout
		case slices.Contains(c.Args, "stop") || c.Args[0] == "network" || line == containerList(access.ProjectName(".")):
			return stopTimeout
		}
		return composeRunTimeout
	}
	seen := map[time.Duration]bool{}
	for _, c := range r.engine.calls {
		want := allowed(c)
		seen[want] = true
		if c.Deadline <= 0 || c.Deadline > want || want-c.Deadline > time.Minute {
			t.Errorf("docker %s ran under the deadline %v, want its step's %v", strings.Join(c.Args, " "), c.Deadline, want)
		}
		for _, arg := range c.Args {
			if arg == "-t" || arg == "-it" || arg == "-ti" || arg == "--tty" {
				t.Errorf("docker %s asks for a terminal", strings.Join(c.Args, " "))
			}
		}
	}
	for _, want := range []time.Duration{pullTimeout, stopTimeout, homeCheckTimeout, composeRunTimeout} {
		if !seen[want] {
			t.Errorf("no call of the update and the restore ran under %v", want)
		}
	}
	if len(r.engine.healths) != 2 || r.engine.healths[0] != startHealth || r.engine.healths[1] != startHealth || startHealth != 900*time.Second {
		t.Errorf("the update's and the restore's starts waited %v for cyfr's health, want 900s each", r.engine.healths)
	}
}

// A failed pull leaves the compose file unchanged and nothing stopped: the
// scaffold fetched is not written and no snapshot is taken.
func TestUpdateRefusesAFailedPull(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("pull.fail", "cyfr-locus@")
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "docker pull ghcr.io/cyfrworks/cyfr-locus@"+digestLocus+" failed") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	want := append(s.offerReads(), "ENGINE lock update", "ENGINE resume", profiles+"config --format json",
		"SCAFFOLD FETCH "+testVersion, "pull ghcr.io/cyfrworks/cyfr@"+digestCyfr, "pull ghcr.io/cyfrworks/cyfr-locus@"+digestLocus)
	// Beside these it reads what lies in the stack's folders, by containers
	// that write nothing.
	got := slices.DeleteFunc(s.log(), func(line string) bool {
		return strings.HasPrefix(line, "run ") && strings.Contains(line, " --read-only ") && strings.Contains(line, " --entrypoint find ")
	})
	if !slices.Equal(got, want) {
		t.Errorf("docker ran\n%s", strings.Join(got, "\n"))
	}
	s.composeUnchanged()
	s.noBackups()
}

// Of the release's compose file only image lines naming a manifest
// repository are pinned, the guards' and Caddy's among them; an override,
// an interpolated line and a look-alike repository are written byte for
// byte as the release ships them. The person's file's own such lines are
// reported, as the release's file does not keep them, and only the
// release's managed images are pulled.
func TestUpdateRewritesOnlyManagedImageLines(t *testing.T) {
	shipped := string(shippedCompose(t))
	replaceImage := func(compose, service, image string) string {
		at := strings.Index(compose, "\n  "+service+":\n")
		if at < 0 {
			t.Fatalf("the shipped compose has no %s", service)
		}
		line := strings.Index(compose[at:], "    image: ") + at
		end := strings.IndexByte(compose[line:], '\n') + line
		return compose[:line] + "    image: " + image + compose[end:]
	}
	// CYFR's own services take the one image line of x-program.
	compose := strings.Replace(shipped, "\n  image: ghcr.io/cyfrworks/cyfr:latest\n", "\n  image: myregistry.example/cyfr:custom\n", 1)
	if compose == shipped {
		t.Fatal("the shipped compose names CYFR's image otherwise")
	}
	compose = replaceImage(compose, "locus", `"${LOCUS_IMAGE:-ghcr.io/cyfrworks/cyfr-locus:latest}"`)
	compose = replaceImage(compose, "locus-guard", "'ghcr.io/cyfrworks/cyfr-locus:latest' # quoted")
	s := newUpdateScenario(t, []byte(compose), nil)
	s.composes = map[string]string{testVersion: compose}
	out, err := s.run(context.Background())
	if err != nil {
		t.Fatalf("update: %v\n%s", err, out)
	}
	want := replaceImage(compose, "locus-guard", "'ghcr.io/cyfrworks/cyfr-locus:"+testVersion+"@"+digestLocus+"' # quoted")
	_, caddyTag, _ := strings.Cut(string(regexp.MustCompile(`image: caddy:[^@\n]+`).Find([]byte(shipped))), "caddy:")
	want = replaceImage(want, "caddy", "caddy:"+caddyTag+"@"+digestCaddy)
	_, tailscaleTag, _ := strings.Cut(string(regexp.MustCompile(`image: tailscale/tailscale:[^@\n]+`).Find([]byte(shipped))), "tailscale/tailscale:")
	want = replaceImage(want, "tailscale", "tailscale/tailscale:"+tailscaleTag+"@"+digestTailscale)
	if got, _ := os.ReadFile("docker-compose.yml"); string(got) != want {
		t.Errorf("the switched docker-compose.yml is\n%s\nwant\n%s", got, want)
	}
	for _, line := range []string{
		"  cyfrd: myregistry.example/cyfr:custom\n",
		"  link: myregistry.example/cyfr:custom\n",
		"  locus: ${LOCUS_IMAGE:-ghcr.io/cyfrworks/cyfr-locus:latest}\n",
	} {
		if !strings.Contains(out, line) {
			t.Errorf("the output does not report %q:\n%s", line, out)
		}
	}
	if s.hasCall("pull ghcr.io/cyfrworks/cyfr@") || !s.hasCall("pull ghcr.io/cyfrworks/cyfr-locus@"+digestLocus) || !s.hasCall("pull caddy@"+digestCaddy) || !s.hasCall("pull tailscale/tailscale@"+digestTailscale) {
		t.Errorf("the pulls are\n%s", strings.Join(s.log(), "\n"))
	}
}

// A declined update says what it changed: where its program step replaced
// this cyfr (--continue-as), that cyfr itself is now this release, never
// that nothing changed.
func TestADeclinedUpdateSaysWhatItChanged(t *testing.T) {
	cases := []struct{ name, continueAs, closing string }{
		{"on its own", "", "Nothing changed"},
		{"after the program step", testVersion, "Nothing else changed (cyfr itself is now release " + testVersion + ")"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			askWith(t, true, strings.NewReader("no\n"))
			var out bytes.Buffer
			err := runHomeUpdate(context.Background(), &out, &out, updateOptions{continueAs: c.continueAs})
			if want := "Update this CYFR? (yes/no) [no]: " + c.closing + ". Run cyfr update again when you want this release.\n"; err != nil || !strings.HasSuffix(out.String(), want) {
				t.Fatalf("the declined update answered %v, want it to end %q:\n%s", err, want, out.String())
			}
			s.nothingStopped()
		})
	}
}

// An update the program step handed over to (--continue-as) has replaced
// cyfr already, so every refusal that can follow the handover says so in
// its own words, keeping what it says of stopping: one case per kind of
// path, a refusal in the offer (another schema, a newer release), in a free
// function its caller hands the clause to (a compose file that predates the
// stack), and in a step before the stop (a configuration that does not
// read).
func TestARefusedUpdateAfterTheProgramStepSaysCyfrItselfChanged(t *testing.T) {
	const replaced = " (cyfr itself is now release " + testVersion + ")"
	newer := strings.ReplaceAll(string(shippedCompose(t)), "image: ghcr.io/cyfrworks/cyfr:latest", "image: ghcr.io/cyfrworks/cyfr:1.0.0@"+digestOld)
	for name, c := range map[string]struct {
		compose string
		answers map[string]string
		yes     bool
		says    string
	}{
		"another schema": {string(shippedCompose(t)), map[string]string{"schema.out": "booting\nCYFR_SCHEMA=" + schemaOther + "\n"}, false,
			"there is no upgrade path between them, so nothing was stopped, and nothing else was changed" + replaced + ".\n"},
		"a newer release":  {newer, nil, false, "never moves a CYFR to an older release"},
		"no bundled stack": {"services:\n  web:\n    image: nginx\n", nil, false, "so this project predates the stack; nothing else was changed" + replaced + ".\n"},
		"a step before the stop": {string(shippedCompose(t)), map[string]string{"config.out": "not json"}, true,
			"docker compose's configuration did not read as JSON, so cyfr update cannot snapshot it; nothing else was changed" + replaced},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, []byte(c.compose), nil)
			for file, answer := range c.answers {
				s.answer(file, answer)
			}
			var out bytes.Buffer
			err := runHomeUpdate(context.Background(), &out, &out, updateOptions{continueAs: testVersion, yes: c.yes})
			if err == nil || !strings.Contains(err.Error(), c.says) || !strings.Contains(strings.ToLower(err.Error()), "nothing else was changed"+replaced) ||
				strings.Contains(strings.ToLower(err.Error()), "nothing was changed") || strings.Contains(err.Error(), "stopped or changed") {
				t.Fatalf("the refused update answered %v, want it to say %q, nothing else was changed and cyfr's release, never that nothing was changed:\n%s", err, c.says, out.String())
			}
			s.nothingStopped()
		})
	}
}

// answerNetworks answers the list of the scenario's project's networks
// with lines, each a network's id and compose name.
func (s *updateScenario) answerNetworks(lines ...string) {
	s.answer("network-ls-"+access.ProjectName(s.project)+".out", strings.Join(lines, "\n")+"\n")
}

// containerList is the list of the compose project's containers
// removeContainers reads, each container's id and compose service.
func containerList(project string) string {
	return `ps -a --no-trunc --format {{.ID}} {{.Label "com.docker.compose.service"}} --filter label=com.docker.compose.project=` + project
}

// answerContainers answers the list of the scenario's project's containers
// with lines, each a container's id and compose service.
func (s *updateScenario) answerContainers(lines ...string) {
	s.answer("containers-"+access.ProjectName(s.project)+".out", strings.Join(lines, "\n")+"\n")
}

// networkList is the list of the compose project's networks removeNetworks
// reads, each network's id and compose name.
func networkList(project string) string {
	return `network ls --format {{.ID}} {{.Label "com.docker.compose.network"}} --filter label=com.docker.compose.project=` + project
}

// ownerProfileServices are services of the owner's own, which this
// release's compose file does not ship, under a profile of theirs, builds,
// which no browser address selects: a builder and the guard it depends on,
// the guard on a network of the owner's.
const ownerProfileServices = `  builder:
    profiles: ["builds"]
    image: alpine:3.22
    depends_on: [builder-guard]
  builder-guard:
    profiles: ["builds"]
    image: alpine:3.22
    networks: [builds]
`

// ownerProfiles are the owner-profile stack's services under a profile,
// as its compose file declares them.
var ownerProfiles = map[string][]string{"builder": {"builds"}, "builder-guard": {"builds"}}

// releaseComposeAt is this release's compose file with its images on
// release version, as that release would have shipped it.
func releaseComposeAt(t *testing.T, version string) string {
	t.Helper()
	compose := string(shippedCompose(t))
	for _, edit := range []struct{ from, to string }{
		{"ghcr.io/cyfrworks/cyfr:latest", "ghcr.io/cyfrworks/cyfr:" + version + "@" + digestOld},
		{"ghcr.io/cyfrworks/cyfr-locus:latest", "ghcr.io/cyfrworks/cyfr-locus:" + version + "@" + digestOld},
	} {
		if !strings.Contains(compose, edit.from) {
			t.Fatalf("docker-compose.yml holds no %q", edit.from)
		}
		compose = strings.ReplaceAll(compose, edit.from, edit.to)
	}
	return compose
}

// newOwnerProfileScenario is an update of a stack of this release's
// layout, its images on release 0.8.0, whose owner added a builder and its
// guard under a profile of their own (ownerProfileServices), with a .env
// this release writes (scenarioEnv): every service running, the builder and
// its guard among them, the project's networks the release's and the
// owner's builds network, which the release does not declare. The update
// replaces the owner's compose file with the release's, asking first.
func newOwnerProfileScenario(t *testing.T) *updateScenario {
	shipped := releaseComposeAt(t, "0.8.0")
	owned := strings.Replace(shipped, "\nservices:\n", "\nservices:\n"+ownerProfileServices, 1)
	owned = strings.Replace(owned, "\nnetworks:\n", "\nnetworks:\n  builds: {}\n", 1)
	if owned == shipped || !strings.Contains(owned, "  builds: {}\n") {
		t.Fatal("docker-compose.yml has no services or networks key to add the owner's to")
	}
	s := newUpdateScenario(t, []byte(owned), nil)
	s.composes = map[string]string{"0.8.0": shipped}
	s.examples = map[string]string{"0.8.0": readShippedTemplate(t), testVersion: readShippedTemplate(t)}
	s.answer("ps.out", "locus-guard\ncyfrd\ncaddy\nlocus\nbuilder\nbuilder-guard\n")
	s.answer("network-ours-netb.out", "ctrnetb\n")
	s.answer("network-all-netb.out", "ctrnetb\n")
	s.answerNetworks("netd default", "nete edge", "netb builds")
	s.answerContainers("c0 cyfrd", "c1 locus", "c2 locus-guard", "c3 caddy", "c4 builder", "c5 builder-guard")
	askWith(t, true, strings.NewReader("yes\n"))
	return s
}

// withProfiles adds to the scenario's `compose config` answer each named
// service with its profiles, as compose writes the services its selection
// runs.
func (s *updateScenario) withProfiles(profiles map[string][]string) {
	s.t.Helper()
	raw, err := os.ReadFile(filepath.Join(s.fake, "config.out"))
	if err != nil {
		s.t.Fatal(err)
	}
	var config map[string]any
	if err := json.Unmarshal(raw, &config); err != nil {
		s.t.Fatal(err)
	}
	for name, p := range profiles {
		config["services"].(map[string]any)[name] = map[string]any{"profiles": p}
	}
	if raw, err = json.Marshal(config); err != nil {
		s.t.Fatal(err)
	}
	s.answer("config.out", string(raw))
}

// buildsSelection is the compose selection the owner-profile stack runs
// under: the scenario's head and the owner's own profile, builds.
func (s *updateScenario) buildsSelection() string {
	h := scenarioHead
	h.Profiles = []string{"domain", "builds"}
	return strings.Join(composePrefixArgs(access.ProjectName(s.project), h), " ") + " "
}

// The bundled stack is the services cyfrd and teller and a service running the
// Locus image, under any name: a compose file without either is refused
// before any docker call, naming `cyfr up --force`, and one with both
// and no other of the stack's names is updated to the release's file.
func TestUpdateRefusesAComposeWithoutTheStack(t *testing.T) {
	shipped := string(shippedCompose(t))
	for name, c := range map[string]struct{ from, to, lacks string }{
		"no cyfrd":       {"\n  cyfrd:\n", "\n  app:\n", "a service named cyfrd"},
		"no locus image": {"ghcr.io/cyfrworks/cyfr-locus:latest", "registry.example/locus:1", "a service running ghcr.io/cyfrworks/cyfr-locus"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, []byte(strings.ReplaceAll(shipped, c.from, c.to)), nil)
			out, err := s.run(context.Background())
			if err == nil || !strings.Contains(err.Error(), c.lacks) || !strings.Contains(err.Error(), "Run 'cyfr up --force' to lay docker-compose.yml down again (.env is kept) and start CYFR, then 'cyfr update' again.") {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			if log := s.dockerLog(); log != nil {
				t.Errorf("docker ran before the refusal:\n%s", strings.Join(log, "\n"))
			}
			s.composeUnchanged()
			s.noBackups()
		})
	}

	minimal := "services:\n  cyfrd:\n    image: ghcr.io/cyfrworks/cyfr:0.8.0@" + digestOld + "\n  teller:\n    image: ghcr.io/cyfrworks/cyfr:0.8.0@" + digestOld + "\n  workers:\n    image: ghcr.io/cyfrworks/cyfr-locus:0.8.0@" + digestOld + "\n"
	s := newUpdateScenario(t, []byte(minimal), nil)
	s.composes = map[string]string{"0.8.0": minimal}
	if out, err := s.run(context.Background()); err != nil {
		t.Fatalf("an update of the two and one Locus service answered %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(s.project, "docker-compose.yml")); got != string(switched(shippedCompose(t))) {
		t.Errorf("the switched docker-compose.yml is not the release's, pinned:\n%s", got)
	}
}

// The update is done when the stack it started is: a service that is not
// healthy (one with a health check) or running (one without) within the
// bound fails the update with its name and the command that shows why,
// the stack stopped, the snapshot and the restore command said, and never
// the update's done.
func TestUpdateFailsWhenAServiceDoesNotComeUp(t *testing.T) {
	for name, c := range map[string]struct {
		states map[string]string
		want   string
	}{
		"restart loop": {map[string]string{"locus": "restarting/starting"}, "locus (restarting)"},
		"unhealthy":    {map[string]string{"locus-guard": "running/unhealthy"}, "locus-guard (unhealthy)"},
		"no health":    {map[string]string{"locus": "exited/"}, "locus (exited)"},
		"two":          {map[string]string{"locus": "running/starting", "locus-guard": "restarting/"}, "locus (starting), locus-guard (restarting)"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			saved, savedPoll := stackHealthWindow, stackHealthPoll
			t.Cleanup(func() { stackHealthWindow, stackHealthPoll = saved, savedPoll })
			stackHealthWindow, stackHealthPoll = 300*time.Millisecond, 20*time.Millisecond
			s.stackAnswer(c.states)
			out, err := s.run(context.Background())
			if err == nil {
				t.Fatalf("update succeeded\n%s", out)
			}
			var services []string
			for svc := range c.states {
				services = append(services, svc)
			}
			slices.Sort(services)
			for _, want := range []string{
				"Release 0.9.0 did not start",
				c.want,
				"see why with 'docker compose logs " + strings.Join(services, " ") + "'",
				"the stack is left stopped",
				"The snapshot of release 0.8.0 is " + s.snapshotDir() + "; restore it with:\n  CYFR_FOLDER=" + s.project + " cyfr restore " + s.snapshotDir(),
			} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal lacks %q:\n%v", want, err)
				}
			}
			if strings.Contains(out, "Updated to release") {
				t.Errorf("the update said it was done:\n%s", out)
			}
			log := s.log()
			if at := slices.Index(log, profiles+"up -d"); at < 0 || !slices.Contains(log[at:], "ENGINE close-serve") || !slices.Contains(log[at:], profiles+"stop") {
				t.Errorf("the update did not stop the stack after the start:\n%s", strings.Join(log, "\n"))
			}
		})
	}
}

// A .env line holding the value the release being left shipped in its
// .env.example, where the new release's ships another, takes the new
// value, said once; a line the person changed that names a service the
// release no longer runs, in any form the setting takes (a URL, a host
// and port, an id=URL list), is reported by its key, its line and the
// host it names, never its value, with what to write there, and left; a
// key assigned more than once is the person's, none of its lines changed,
// and reported; every other line the person set, a commented example's
// included, stays as it is and is not named.
func TestUpdateRewritesTheReleasesDefaultsInEnv(t *testing.T) {
	legacy := strings.Replace(string(shippedCompose(t)), "\n  caddy:\n", "\n  locus-legacy:\n    image: ghcr.io/cyfrworks/cyfr-locus:0.8.0\n  caddy:\n", 1)
	s := newUpdateScenario(t, []byte(legacy), nil)
	s.composes = map[string]string{"0.8.0": legacy}
	s.examples = map[string]string{
		"0.8.0": "LOCUS_DEFAULTED=old\nLOCUS_CHANGED=old\nLOCUS_SAME=same\nLOCUS_LEGACY_URL=http://locus-legacy:4100\n# LOCUS_COMMENTED=old\nLOCUS_TWICE=old\n",
		"0.9.0": "LOCUS_DEFAULTED=new\nLOCUS_CHANGED=new\nLOCUS_SAME=same\nLOCUS_LEGACY_URL=http://locus:4100\nLOCUS_COMMENTED=new\nLOCUS_TWICE=new\n",
	}
	lines := "LOCUS_DEFAULTED=old\nLOCUS_CHANGED=mine\nLOCUS_SAME=same\nLOCUS_LEGACY_URL=http://locus-legacy:4200/?token=tok-secret-123\nLOCUS_COMMENTED=old\nLOCUS_PEER=locus-legacy:7\nLOCUS_OTHER=http://locus:1\nLOCUS_NAMED_URLS=wrk_one=http://locus:4201,wrk_locus=http://locus-legacy:4201\nLOCUS_TWICE=mine\nLOCUS_TWICE=old\n"
	env := scenarioEnv + lines
	s.edit(".env", env)
	out, err := s.run(context.Background())
	if err != nil {
		t.Fatalf("update: %v\n%s", err, out)
	}
	got, err := access.ReadEnvValues(filepath.Join(s.project, ".env"))
	if err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{
		"LOCUS_DEFAULTED":  "new",
		"LOCUS_CHANGED":    "mine",
		"LOCUS_SAME":       "same",
		"LOCUS_LEGACY_URL": "http://locus-legacy:4200/?token=tok-secret-123",
		"LOCUS_COMMENTED":  "old",
		"LOCUS_PEER":       "locus-legacy:7",
		"LOCUS_OTHER":      "http://locus:1",
	} {
		if got[name] != want {
			t.Errorf(".env's %s is %q, want %q", name, got[name], want)
		}
	}
	if held := read(t, filepath.Join(s.project, ".env")); !strings.Contains(held, "\nLOCUS_TWICE=mine\nLOCUS_TWICE=old\n") {
		t.Errorf("the update changed a line of a key assigned twice:\n%s", held)
	}
	said := "Set in .env to release 0.9.0's shipped values the settings that held release 0.8.0's: LOCUS_DEFAULTED=new.\n"
	if n := strings.Count(out, said); n != 1 {
		t.Errorf("the update said %d times %q:\n%s", n, said, out)
	}
	// The lines the test adds come after scenarioEnv's.
	line := func(n int) int { return strings.Count(scenarioEnv, "\n") + n }
	report := "These .env settings name a service release 0.9.0's docker-compose.yml no longer runs, and cyfr update left them as you set them:\n" +
		fmt.Sprintf("  LOCUS_LEGACY_URL, line %d, names locus-legacy: put locus in place of locus-legacy in its URL, keeping the rest of the line as it is\n"+
			"  LOCUS_NAMED_URLS, line %d, names locus-legacy: name a service release 0.9.0's docker-compose.yml runs there\n"+
			"  LOCUS_PEER, line %d, names locus-legacy: name a service release 0.9.0's docker-compose.yml runs there\n", line(4), line(8), line(6)) +
		"Until each of these lines is changed so and 'cyfr up' is run, CYFR cannot reach locus.\n"
	if n := strings.Count(out, report); n != 1 {
		t.Errorf("the update reported %d times %q:\n%s", n, report, out)
	}
	twice := "These .env settings are assigned more than once, so they are yours and cyfr update changed none of their lines:\n" +
		fmt.Sprintf("  LOCUS_TWICE, lines %d and %d: release 0.9.0 ships LOCUS_TWICE=new\n", line(9), line(10))
	if n := strings.Count(out, twice); n != 1 {
		t.Errorf("the update reported %d times %q:\n%s", n, twice, out)
	}
	withoutProject := strings.ReplaceAll(out, s.project, "<project>")
	for _, shown := range []string{"LOCUS_CHANGED", "LOCUS_SAME", "LOCUS_COMMENTED", "LOCUS_OTHER", "tok-secret-123", "4200", "locus-legacy:7", "wrk_"} {
		if strings.Contains(withoutProject, shown) {
			t.Errorf("the update said %q:\n%s", shown, out)
		}
	}
	if kept := read(t, filepath.Join(s.snapshotDir(), ".env")); kept != env {
		t.Errorf("the snapshot's .env is %q, not .env as it stood", kept)
	}
}

// editedOffer is what the update says of a docker-compose.yml other than
// the one release 0.8.0 shipped, before it asks anything.
const editedOffer = "docker-compose.yml is not the file release 0.8.0 shipped: these lines differ, image lines aside (- the release's, + yours):\n"

// editedRefusal is the update's refusal of an edited docker-compose.yml
// with no terminal to ask on, --yes or not.
const editedRefusal = "Nothing changed: docker-compose.yml is not the file release 0.8.0 shipped, and there is no terminal to ask on whether to replace it; --yes does not answer this question. Run 'cyfr update' at a terminal"

// A docker-compose.yml that is not the file the release being left
// shipped, its image lines aside, is said before anything stops: the lines
// that differ, no environment value among them, that going on writes the
// release's file and the snapshot keeps the person's, and a sentence of
// its own when a difference is a managed service's volumes. Then the
// update asks, --yes or not, the answer defaulting to no; declined, or
// with no terminal to ask on, nothing changes and the stack runs on; yes
// replaces the file, the person's kept in the snapshot.
func TestUpdateAsksBeforeReplacingAnEditedComposeFile(t *testing.T) {
	shipped := string(shippedCompose(t))
	edit := func(from, to string) string {
		t.Helper()
		if !strings.Contains(shipped, from) {
			t.Fatalf("the shipped docker-compose.yml holds no %q", from)
		}
		return strings.Replace(shipped, from, to, 1)
	}
	edited := edit("    environment:\n", "    environment:\n      - CYFR_MINE=secret-in-compose\n")
	question := "Replace docker-compose.yml with release 0.9.0's and update this CYFR? (yes/no) [no]: "
	going := "Going on writes release 0.9.0's docker-compose.yml in its place; the snapshot keeps yours, with your changes, for you to carry over by hand.\n"
	volumes := "The differences change the volumes of cyfrd: release 0.9.0's file mounts only its own, so the stack would start without the data the folders you mount there hold.\n"
	for name, c := range map[string]struct {
		compose  string
		terminal bool
		answer   string
		volumes  bool
	}{
		"declined":    {edited, true, "no\n", false},
		"no terminal": {edited, false, "", false},
		"data bind":   {edit("      - ./data/home:/srv/cyfr/home\n", "      - /srv/elsewhere:/srv/cyfr/home\n"), false, "", true},
		"nested bind": {edit("      - ./data/home:/srv/cyfr/home\n", "      - ./data/home:/srv/cyfr/home\n      - /srv/blobs:/srv/cyfr/home/blobs\n"), false, "", true},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, []byte(c.compose), nil)
			askWith(t, c.terminal, strings.NewReader(c.answer))
			out, err := s.run(context.Background())
			switch {
			case c.terminal && (err != nil || !strings.HasSuffix(out, question+"Nothing changed. Run cyfr update again when you want this release.\n")):
				t.Fatalf("a declined update answered %v:\n%s", err, out)
			case !c.terminal && (err == nil || err.Error() != editedRefusal):
				t.Fatalf("the update answered %v, want %q:\n%s", err, editedRefusal, out)
			}
			for _, line := range []string{editedOffer, going} {
				if !strings.Contains(out, line) {
					t.Errorf("the update did not say %q:\n%s", line, out)
				}
			}
			if strings.Contains(out, volumes) != c.volumes {
				t.Errorf("the update said the volumes sentence %v, want %v:\n%s", !c.volumes, c.volumes, out)
			}
			if strings.Contains(out, "secret-in-compose") {
				t.Errorf("the update printed an environment value:\n%s", out)
			}
			s.nothingStopped()
			s.composeUnchanged()
			s.noBackups()
		})
	}
	s := newUpdateScenario(t, []byte(edited), nil)
	askWith(t, true, strings.NewReader("yes\n"))
	out, err := s.run(context.Background())
	if err != nil || !strings.Contains(out, editedOffer+"  +       - CYFR_MINE=…\n") || !strings.Contains(out, question) {
		t.Fatalf("an accepted update answered %v:\n%s", err, out)
	}
	if got := read(t, filepath.Join(s.project, "docker-compose.yml")); got != string(switched(shippedCompose(t))) {
		t.Errorf("the accepted update did not write the release's file:\n%s", got)
	}
	if held := read(t, filepath.Join(s.snapshotDir(), "compose")); held != edited {
		t.Errorf("the snapshot does not hold the edited file")
	}
}

// The wait and the cleanup after it run under the head the start started:
// a .env change of the switch that moves cyfr's port changes the head, and
// the wait and the stop run under the new one.
func TestUpdateWaitsUnderTheHeadItStarted(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.examples = map[string]string{
		"0.8.0": "CYFR_PORT=4000\n",
		"0.9.0": "CYFR_PORT=4100\n",
	}
	saved, savedPoll := stackHealthWindow, stackHealthPoll
	t.Cleanup(func() { stackHealthWindow, stackHealthPoll = saved, savedPoll })
	stackHealthWindow, stackHealthPoll = 300*time.Millisecond, 20*time.Millisecond
	s.stackAnswer(map[string]string{"locus": "restarting/"})
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "locus (restarting)") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	env := envAssignments(filepath.Join(s.project, ".env"))
	b, err := access.ResolveBoot(access.BootInput{File: env, Process: env, Release: true})
	if err != nil || b.Head.Port != 4100 {
		t.Fatalf("the switched .env's head is %+v (error %v), want one on port 4100", b.Head, err)
	}
	started := strings.Join(composePrefixArgs(access.ProjectName(s.project), b.Head), " ") + " "
	log := s.log()
	for _, call := range []string{started + "up -d", started + "config --services", started + "ps --format json", started + "stop"} {
		if !slices.Contains(log, call) {
			t.Errorf("the update did not run %q:\n%s", call, strings.Join(log, "\n"))
		}
	}
}

// The wait has one deadline: a docker call that does not answer ends it
// there, with the services not seen up named, never a fresh allowance per
// read.
func TestUpdateBoundsItsWaitByOneDeadline(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	saved, savedPoll := stackHealthWindow, stackHealthPoll
	t.Cleanup(func() { stackHealthWindow, stackHealthPoll = saved, savedPoll })
	stackHealthWindow, stackHealthPoll = 300*time.Millisecond, 20*time.Millisecond
	s.answer("stack.block", "")
	t.Cleanup(func() { s.answer("stack.release", "") })
	done := make(chan error, 1)
	go func() {
		_, err := s.run(context.Background())
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "did not come up within 300ms") || !strings.Contains(err.Error(), "docker compose logs caddy cyfr") {
			t.Fatalf("update answered %v", err)
		}
	case <-time.After(20 * time.Second):
		s.answer("stack.release", "")
		<-done
		t.Fatal("the wait outlived its deadline")
	}
}

// An update of a CYFR on its release already starts it and waits for every
// service of the stack: an update run again after one whose services did
// not come up waits again, its matching pins no reason to skip the wait.
func TestUpdateWaitsAgainOnItsRelease(t *testing.T) {
	s := newUpdateScenario(t, switched(shippedCompose(t)), nil)
	saved, savedPoll := stackHealthWindow, stackHealthPoll
	t.Cleanup(func() { stackHealthWindow, stackHealthPoll = saved, savedPoll })
	stackHealthWindow, stackHealthPoll = 300*time.Millisecond, 20*time.Millisecond
	s.stackAnswer(map[string]string{"locus": "restarting/"})
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "locus (restarting)") || !strings.Contains(err.Error(), "docker compose logs locus") {
		t.Fatalf("an update on its release answered %v\n%s", err, out)
	}
	if !slices.Contains(s.log(), profiles+"ps --format json") {
		t.Errorf("the update did not wait for the stack:\n%s", strings.Join(s.log(), "\n"))
	}
	s.noBackups()
}

// A repository is managed exactly when Docker resolves it to a manifest
// repository: no prefix match, no service name.
func TestManagedRepositories(t *testing.T) {
	cases := map[string]bool{
		"ghcr.io/cyfrworks/cyfr:latest":            true,
		"ghcr.io/cyfrworks/cyfr":                   true,
		"ghcr.io/cyfrworks/cyfr-locus:1@sha256:00": true,
		"ghcr.io/cyfrworks/cyfr-locus-x":           false,
		"ghcr.io/cyfrworks/cyfr-locus-dev:1":       false,
		"ghcr.io/cyfrworks/cyfrx":                  false,
		"ghcr.io/cyfrworks/cyfr/sub":               false,
		"ghcr.io:443/cyfrworks/cyfr":               false,
		"caddy":                                    true,
		"caddy:2.11-alpine":                        true,
		"library/caddy:2":                          true,
		"docker.io/caddy:2":                        true,
		"docker.io/library/caddy@sha256:00":        true,
		"index.docker.io/library/caddy":            true,
		"caddy-custom:2":                           false,
		"someone/caddy:2":                          false,
		"localhost/caddy":                          false,
		"localhost:5000/caddy":                     false,
		"myregistry.example/cyfr:custom":           false,
		"tailscale/tailscale:v1.104.1@sha256:00":   true,
		"docker.io/tailscale/tailscale":            true,
		"tailscale":                                false,
		"tailscale/tailscale-extra:1":              false,
		"ghcr.io/tailscale/tailscale:1":            false,
	}
	for ref, want := range cases {
		repo, _, _ := splitImageReference(ref)
		if got := slices.Contains(managedRepositories, normalizeRepository(repo)); got != want {
			t.Errorf("%s managed %v, want %v (normalized %s)", ref, got, want, normalizeRepository(repo))
		}
	}
}

// A manifest that does not verify refuses before any docker call; so does
// one the network cannot reach, naming the release, and a development build.
func TestUpdateRefusesAnUnverifiedManifest(t *testing.T) {
	cases := []struct {
		name  string
		err   error
		build string
		want  string
	}{
		{"unverified", fmt.Errorf("%w: wrong identity", release.ErrUnverified), testVersion, "The manifest of release 0.9.0 did not verify"},
		{"offline", errors.New("dial tcp: lookup github.com: no such host"), testVersion, "cyfr update needs network access to release 0.9.0's manifest"},
		{"dev", nil, "dev", "development build"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			version.Version = c.build
			if c.err != nil {
				fetchManifest = func(context.Context, string) (*release.Manifest, error) { return nil, c.err }
			}
			out, err := s.run(context.Background())
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			if log := s.dockerLog(); log != nil {
				t.Errorf("docker ran:\n%s", strings.Join(log, "\n"))
			}
			s.composeUnchanged()
		})
	}
}

// A second update refuses while the first holds the lock, naming its
// holder, before any docker call; the first still holds the lock, and
// releases it at its end. A lock another command holds refuses the same.
func TestUpdateHoldsOneLock(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("pull.block", "")
	first := make(chan error, 1)
	go func() {
		err := homeStep(context.Background(), io.Discard, io.Discard)
		first <- err
	}()
	deadline := time.Now().Add(10 * time.Second)
	for !s.hasCall("pull ") {
		if time.Now().After(deadline) {
			t.Fatal("the first update never reached its pull")
		}
		time.Sleep(10 * time.Millisecond)
	}
	calls := len(s.log())
	var out bytes.Buffer
	err := homeStep(context.Background(), &out, &out)
	if err == nil || !strings.Contains(err.Error(), "Another cyfr command holds CYFR's lock (`update`)") || !strings.Contains(err.Error(), "Nothing was changed") {
		t.Errorf("the second update answered %v", err)
	}
	// The refused update ran the offer's reads alone, which write nothing.
	if got := s.log()[calls:]; !slices.Equal(got, s.offerReads()) {
		t.Errorf("the refused update ran %s", strings.Join(got, "\n"))
	}
	if holder := s.engine.held(); holder != "update" {
		t.Errorf("the refused update took the first one's lock from it (held by %q)", holder)
	}
	s.answer("pull.release", "")
	if err := <-first; err != nil {
		t.Fatalf("the first update: %v", err)
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
	if n := strings.Count(strings.Join(s.log(), "\n"), " up -d"); n != 1 {
		t.Errorf("the stack was switched %d times", n)
	}

	// The home is on the release now: its compose file goes back to the
	// one before, so the next update has a change to make.
	s.edit("docker-compose.yml", string(s.compose))
	s.engine.holder = "access browser tailnet"
	calls = len(s.log())
	err = homeStep(context.Background(), io.Discard, io.Discard)
	if err == nil || !strings.Contains(err.Error(), "(`access browser tailnet`)") {
		t.Errorf("an update beside a held lock answered %v", err)
	}
	// The refused update ran the offer's reads alone, which write nothing.
	if got := s.log()[calls:]; !slices.Equal(got, s.offerReads()) {
		t.Errorf("the refused update ran %s", strings.Join(got, "\n"))
	}
	s.engine.holder = ""
}

// A signal before the stop ends the update with nothing changed; from the
// stop on, the running step finishes and the old stack starts again, a
// snapshot the signal landed in kept complete and nothing switched. The
// snapshot's one docker call outside the stand-in of the stack is the
// listing of the link's volume, so that row is the one place the check
// after the snapshot is held (the Compose proof's update cases reach no
// further than the offline read).
func TestUpdateOnASignal(t *testing.T) {
	cases := []struct {
		at, want string
		restart  bool
		snapshot bool
	}{
		{"pull", "interrupted before anything stopped", false, false},
		{"rpc", "interrupted before anything stopped", false, false},
		{"stop-cyfrd", "interrupted during the stop", true, false},
		{"eval", "interrupted during the offline roster read", true, false},
		{"link-volume", "interrupted during the snapshot (complete at", true, true},
	}
	for _, c := range cases {
		t.Run(c.at, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
			defer stop()
			s.signalDuring(ctx, c.at)
			out, err := s.run(ctx)
			select {
			case <-ctx.Done():
			case <-time.After(10 * time.Second):
				t.Fatal("the signal never arrived")
			}
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			log := s.log()
			if c.restart {
				for _, svc := range []string{"caddy", "cyfrd", "locus", "locus-guard"} {
					if !slices.Contains(log, profiles+"stop "+svc) {
						t.Errorf("the stop step did not finish: no stop of %s", svc)
					}
				}
				if !slices.Equal(log[len(log)-2:], started("update")) {
					t.Errorf("the old stack was not started again:\n%s", strings.Join(log, "\n"))
				}
			} else {
				s.nothingStopped()
			}
			s.composeUnchanged()
			if c.snapshot {
				if _, err := os.Stat(filepath.Join(s.snapshotDir(), "snapshot.json")); err != nil {
					t.Errorf("the snapshot the signal landed in is not complete (%v)", err)
				}
			} else {
				s.noBackups()
			}
		})
	}
}

// The settings the release this CYFR runs shipped in its .env.example, set
// or commented, that the new release's .env.example no longer declares
// leave .env at the switch, named and never shown with their values: the
// new server refuses to boot on a name it does not read. A setting both
// releases declare stays, a commented one too, and so does every name the
// old .env.example never shipped, the person's own. The snapshot keeps .env
// as it stood, and a switch that fails puts it back.
func TestUpdateRemovesTheSettingsTheReleaseRetired(t *testing.T) {
	examples := map[string]string{
		"0.8.0": "# Shipped.\nLOCUS_KEPT=\nLOCUS_RETIRED=\n# LOCUS_RETIRED_COMMENTED=postgres\nLOCUS_NOW_COMMENTED=\n",
		"0.9.0": "LOCUS_KEPT=\n# LOCUS_NOW_COMMENTED=\nLOCUS_ADDED=\n",
	}
	env := scenarioEnv + "LOCUS_KEPT=1\nLOCUS_RETIRED=secret-value\nLOCUS_RETIRED_COMMENTED=2\nLOCUS_NOW_COMMENTED=3\nLOCUS_MINE=4\n"
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.examples = examples
	s.edit(".env", env)
	out, err := s.run(context.Background())
	if err != nil {
		t.Fatalf("update: %v\n%s", err, out)
	}
	got, err := access.ReadEnvValues(filepath.Join(s.project, ".env"))
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"LOCUS_RETIRED", "LOCUS_RETIRED_COMMENTED"} {
		if _, held := got[name]; held {
			t.Errorf("%s, retired by 0.9.0, is still in .env", name)
		}
	}
	for name, value := range map[string]string{"LOCUS_KEPT": "1", "LOCUS_NOW_COMMENTED": "3", "LOCUS_MINE": "4", "CYFR_BROWSER": "domain"} {
		if got[name] != value {
			t.Errorf("%s is %q, want %q kept", name, got[name], value)
		}
	}
	if !strings.Contains(out, "Removed from .env the settings release 0.8.0 shipped and release 0.9.0 no longer reads: LOCUS_RETIRED, LOCUS_RETIRED_COMMENTED.") ||
		strings.Contains(out, "secret-value") {
		t.Errorf("the update did not say what it removed, or showed a value:\n%s", out)
	}
	if kept := read(t, filepath.Join(s.snapshotDir(), ".env")); kept != env {
		t.Errorf("the snapshot's .env is %q, not .env as it stood", kept)
	}

	failed := newUpdateScenario(t, shippedCompose(t), nil)
	failed.examples = examples
	failed.edit(".env", env)
	failed.answer("stop-cyfrd.edit", "# edited while the update ran\n")
	if _, err := failed.run(context.Background()); err == nil {
		t.Fatal("a switch over an edited compose file did not fail")
	}
	if back := read(t, filepath.Join(failed.project, ".env")); back != env {
		t.Errorf("a failed switch left .env as %q, not put back", back)
	}

	same := newUpdateScenario(t, shippedCompose(t), nil)
	same.examples = map[string]string{"0.8.0": examples["0.9.0"], "0.9.0": examples["0.9.0"]}
	same.edit(".env", env)
	if out, err := same.run(context.Background()); err != nil || strings.Contains(out, "Removed from .env") {
		t.Fatalf("releases that ship the same names removed something: %v\n%s", err, out)
	}
}

func TestUpdateRemovesRetiredCYFRSettings(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.examples = map[string]string{
		"0.8.0": "CYFR_LOCUS_RETIRED=\n# CYFR_LOCUS_OPTIONAL=\nCYFR_PORT=4000\n",
		"0.9.0": "CYFR_PORT=4000\n",
	}
	extra := "CYFR_LOCUS_RETIRED=private-setting-value\nexport CYFR_LOCUS_OPTIONAL: another-private-value\n"
	s.edit(".env", scenarioEnv+extra)
	out, err := s.run(t.Context())
	if err != nil {
		t.Fatalf("update: %v\n%s", err, out)
	}
	if !strings.Contains(out, "Removed from .env the settings release 0.8.0 shipped and release 0.9.0 no longer reads: CYFR_LOCUS_OPTIONAL, CYFR_LOCUS_RETIRED.") ||
		strings.Contains(out, "private-setting-value") || strings.Contains(out, "another-private-value") {
		t.Errorf("the report names the wrong settings or exposes their values:\n%s", out)
	}
	path := filepath.Join(s.project, ".env")
	if err := access.CheckEnvFile(path); err != nil {
		t.Fatalf("the new release refuses .env: %v", err)
	}
	got, err := access.ReadEnvValues(path)
	if err != nil {
		t.Fatal(err)
	}
	before, err := access.EnvValues([]byte(scenarioEnv))
	if err != nil {
		t.Fatal(err)
	}
	for name, value := range before {
		if name != appArmorEnv && got[name] != value {
			t.Errorf("the live setting %s changed", name)
		}
	}
	if _, ok := got["CYFR_LOCUS_RETIRED"]; ok {
		t.Error("the retired setting remains in .env")
	}
	if _, ok := got["CYFR_LOCUS_OPTIONAL"]; ok {
		t.Error("the retired optional setting remains in .env")
	}
	if kept := read(t, filepath.Join(s.snapshotDir(), ".env")); kept != scenarioEnv+extra {
		t.Error("the snapshot did not keep the original .env")
	}
	instructions := restoreWithRelease(s.snapshotDir(), "0.8.0")
	if !strings.Contains(out, instructions) || !strings.Contains(instructions, "Install it with '"+putBack("0.8.0")+"'.") ||
		!strings.Contains(instructions, "Select CYFR's folder again before restoring.") ||
		!strings.Contains(instructions, restoreCommand(s.snapshotDir())) {
		t.Errorf("the update did not say how to restore the old snapshot:\n%s", out)
	}
	if _, err := readSnapshot(s.snapshotDir()); err == nil || !strings.Contains(err.Error(), instructions) ||
		!strings.Contains(err.Error(), "CYFR_LOCUS_OPTIONAL, CYFR_LOCUS_RETIRED") {
		t.Fatalf("the new CLI did not explain how to restore the old snapshot: %v", err)
	}

	failed := newUpdateScenario(t, shippedCompose(t), nil)
	failed.examples = s.examples
	failed.edit(".env", scenarioEnv+extra)
	failed.answer("stop-cyfrd.edit", "# edited while the update ran\n")
	out, err = failed.run(t.Context())
	if err == nil || !strings.Contains(out, "Removed from .env the settings") {
		t.Fatalf("the switch did not fail after editing .env: %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(failed.project, ".env")); got != scenarioEnv+extra {
		t.Fatal("rollback did not put back the retired settings")
	}
}

// The runtime's key, which the root in .env was all there was to, goes at the
// switch to a release that ships no such setting, and the root stays. The
// snapshot has both, and this release's cyfr puts it back: the stack in it is
// told of its Locus as its own release told it.
func TestUpdateRetiresTheRuntimesKey(t *testing.T) {
	const line = "LOCUS_RUNTIME_KEY=6f57f476c56fa5b23d3b6002a8d59c7866659a80e942550a69fe97f962822799\n"
	shipped := readShippedTemplate(t)
	if strings.Contains(shipped, "LOCUS_RUNTIME_KEY") {
		t.Fatal("the shipped template has a key of the runtime's")
	}
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.examples = map[string]string{"0.8.0": shipped + "LOCUS_RUNTIME_KEY=\n", testVersion: shipped}
	s.edit(".env", scenarioEnv+line)
	out, err := s.run(t.Context())
	if err != nil {
		t.Fatalf("update: %v\n%s", err, out)
	}
	if !strings.Contains(out, "Removed from .env the settings release 0.8.0 shipped and release 0.9.0 no longer reads: LOCUS_RUNTIME_KEY.") || strings.Contains(out, "6f57f476") {
		t.Errorf("the update did not say what it removed, or showed its value:\n%s", out)
	}
	got, before := envValuesOf(read(t, filepath.Join(s.project, ".env"))), envValuesOf(scenarioEnv)
	if _, held := got["LOCUS_RUNTIME_KEY"]; held || got[workerRootVar] == "" || got[workerRootVar] != before[workerRootVar] {
		t.Errorf("after the update .env has a key: %v, and the root it had: %v", held, got[workerRootVar] == before[workerRootVar])
	}
	if kept := read(t, filepath.Join(s.snapshotDir(), ".env")); kept != scenarioEnv+line {
		t.Error("the snapshot did not keep the .env there was")
	}
	if _, err := readSnapshot(s.snapshotDir()); err != nil || !strings.Contains(out, restoreCommand(s.snapshotDir())) || strings.Contains(out, "Use release 0.8.0") {
		t.Errorf("this cyfr does not put the snapshot back (%v), or says otherwise:\n%s", err, out)
	}
}

// A release that gave each of Locus's other roles a key of its own leaves both
// in .env, one of them empty where the person had that role off. They go at the
// switch, with nothing left for the person to do, and the one secret the home
// and its Locus hold stays.
func TestUpdateRetiresTheKeysOfLocussRoles(t *testing.T) {
	names := []string{"CYFR_LOCUS_BACKENDS_KEY", "CYFR_LOCUS_BUILDS_KEY"}
	shipped := readShippedTemplate(t)
	for _, name := range names {
		if strings.Contains(shipped, name) {
			t.Fatalf("the shipped template has %s", name)
		}
	}
	key := strings.Repeat("5c", 32)
	for name, lines := range map[string]string{
		"both set":  names[0] + "=" + key + "\n" + names[1] + "=" + key + "\n",
		"one empty": names[0] + "=\n" + names[1] + "=" + key + "\n",
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.examples = map[string]string{"0.8.0": shipped + names[0] + "=\n" + names[1] + "=\n", testVersion: shipped}
			s.edit(".env", scenarioEnv+lines)
			out, err := s.run(t.Context())
			if err != nil {
				t.Fatalf("update: %v\n%s", err, out)
			}
			if !strings.Contains(out, "Removed from .env the settings release 0.8.0 shipped and release 0.9.0 no longer reads: "+strings.Join(names, ", ")+".") ||
				strings.Contains(out, key) || strings.Contains(out, "remove every line of it") {
				t.Errorf("the update did not say what it removed, showed a value, or left it to the person:\n%s", out)
			}
			path := filepath.Join(s.project, ".env")
			if err := access.CheckEnvFile(path); err != nil {
				t.Fatalf("this release refuses .env: %v", err)
			}
			got, before := envValuesOf(read(t, path)), envValuesOf(scenarioEnv)
			for _, name := range names {
				if _, held := got[name]; held {
					t.Errorf("%s is still in .env", name)
				}
			}
			if got[workerRootVar] == "" || got[workerRootVar] != before[workerRootVar] {
				t.Error("the home and its Locus hold another secret")
			}
			if kept := read(t, filepath.Join(s.snapshotDir(), ".env")); kept != scenarioEnv+lines {
				t.Error("the snapshot did not keep the .env there was")
			}
		})
	}
}

func TestUpdateRefusesAnInvalidPlannedEnvBeforeTheOffer(t *testing.T) {
	for _, c := range []struct {
		name, old, next, env string
	}{
		{"an unknown retired name", "CYFR_OLD_HOST=\n", "CYFR_HOST=\n", "CYFR_OLD_HOST=cyfr.example.com\nCYFR_HOST=$CYFR_OLD_HOST\n"},
		{"a recognized retired name", "OLD_HOST=\n", "CYFR_HOST=\n", "OLD_HOST=cyfr.example.com\nCYFR_HOST=$OLD_HOST\n"},
		{"a changed default", "CYFR_PORT=4000\n", "CYFR_PORT=invalid\n", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.examples = map[string]string{"0.8.0": c.old, testVersion: c.next}
			s.edit(".env", scenarioEnv+c.env)
			var offered bytes.Buffer
			err := runHomeUpdate(t.Context(), &offered, &offered, updateOptions{offer: true})
			if err == nil || !strings.Contains(err.Error(), ".env would be invalid after the update") {
				t.Fatalf("offer answered %v\n%s", err, offered.String())
			}
			if _, err := s.run(t.Context()); err == nil || !strings.Contains(err.Error(), ".env would be invalid after the update") {
				t.Fatalf("update answered %v", err)
			}
			s.nothingStopped()
			s.noBackups()
			if s.hasCall("ENGINE lock") || read(t, filepath.Join(s.project, ".env")) != scenarioEnv+c.env {
				t.Fatal("the refusal touched the running project")
			}
		})
	}
}

func TestUpdateRestartsTheOldReleaseWithItsRetiredSettings(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.examples = map[string]string{"0.8.0": "CYFR_OLD=\nCYFR_OLD_OTHER=\n", testVersion: "CYFR_HOST=\n"}
	before := scenarioEnv + "CYFR_OLD=old-release-setting\n"
	s.edit(".env", before)
	s.scaffoldFail = "wit/cyfr/added.wit"
	// An edit made while the stack is stopped changes the plan used for
	// the switch and any restart under the old release.
	saved := openEngine
	t.Cleanup(func() { openEngine = saved })
	openEngine = func(dir string) (stackEngine, error) {
		e, err := saved(dir)
		if err != nil {
			return nil, err
		}
		return observedEngine{stackEngine: e, docker: observedDocker(func(ctx context.Context, call access.Call) (access.Result, error) {
			if slices.Contains(call.Args, liveSlotsExpr) {
				before += "CYFR_OLD_OTHER=second-old-release-setting\n"
				s.edit(".env", before)
			}
			return e.Docker().Run(ctx, call)
		})}, nil
	}
	out, err := s.run(t.Context())
	if err == nil || !strings.Contains(err.Error(), "The old stack was started again") ||
		!s.hasCall(profiles+"up -d") {
		t.Fatalf("the old stack did not start again: %v\n%s\n%v", err, out, s.log())
	}
	if !strings.Contains(before, "CYFR_OLD_OTHER=") {
		t.Fatal("the environment did not change during the offline read")
	}
	if got := read(t, filepath.Join(s.project, ".env")); got != before {
		t.Fatal("the failed switch changed the old release's settings")
	}
	s.composeUnchanged()
}

func TestUpdateRefusesCYFRSettingsWithoutARetirement(t *testing.T) {
	const assignment = "CYFR_FOO=private-setting-value\n"
	const declared = "CYFR_FOO=\n"
	const other = "OTHER=\n"
	for _, c := range []struct {
		name, old, next, env string
	}{
		{"local example only", other, other, assignment},
		{"new example only", other, declared, assignment},
		{"still declared", declared, "# " + declared, assignment},
		{"declared with a BOM and space", declared, "\uFEFF# CYFR_FOO =\n", assignment},
		{"declared with a required value", declared, "# CYFR_FOO=${CYFR_TEST_NEVER_SET:?required}\n", assignment},
		{"still declared as inherited", declared, "CYFR_FOO\n", assignment},
		{"missing new example", declared, "", assignment},
		{"inside a multiline value", "OTHER='\n" + declared + "# " + declared + "'\n", other, assignment},
		{"retired but assigned twice", declared, other, assignment + "export CYFR_FOO=another-value\n"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.examples = map[string]string{"0.8.0": c.old}
			if c.next != "" {
				s.examples["0.9.0"] = c.next
			}
			s.edit(".env.example", declared)
			s.edit(".env", scenarioEnv+c.env)
			out, err := s.run(t.Context())
			var unknown *access.UnknownSettingsError
			if !errors.As(err, &unknown) || !strings.Contains(err.Error(), "nothing of CYFR reads CYFR_FOO") ||
				strings.Contains(err.Error()+out, "private-setting-value") {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			if s.hasCall("ENGINE lock") {
				t.Error("the update took the lock before refusing .env")
			}
			s.nothingStopped()
			s.noBackups()
			s.composeUnchanged()
			if got := read(t, filepath.Join(s.project, ".env")); got != scenarioEnv+c.env {
				t.Error("the refused update edited .env")
			}
		})
	}
}

func TestUpdateRefusesAnUnknownSettingAddedAfterTheOffer(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	askWith(t, true, readerFunc(func(p []byte) (int, error) {
		s.edit(".env", scenarioEnv+"CYFR_FOO=bar\n")
		return copy(p, "yes\n"), io.EOF
	}))
	var out bytes.Buffer
	err := runHomeUpdate(t.Context(), &out, &out, updateOptions{})
	var unknown *access.UnknownSettingsError
	if !errors.As(err, &unknown) || s.hasCall("ENGINE resume") {
		t.Fatalf("the update answered %v and ran %v", err, s.log())
	}
	s.nothingStopped()
	s.noBackups()
}

// A restore that has not been declared refuses the update before anything
// is pulled or stopped.
func TestUpdateRefusesAnUndeclaredRestore(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), map[string]string{restoreBarrier: "/p/backups/20261016T120000Z"})
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "has not finished") || !strings.Contains(err.Error(), "cyfr restore /p/backups/20261016T120000Z") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	s.nothingStopped()
	s.noBackups()
	if s.hasCall("pull ") || s.hasCall("SCAFFOLD FETCH "+testVersion) {
		t.Errorf("the update pulled or fetched the scaffold before refusing:\n%s", strings.Join(s.log(), "\n"))
	}
}

// 'cyfr up' refuses while an update holds the lock, in the window where the
// update has stopped the stack and copies its data, and runs no docker.
func TestUpRefusesWhileAnUpdateHoldsTheLock(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("eval.block", "")
	done := make(chan error, 1)
	go func() { done <- homeStep(context.Background(), io.Discard, io.Discard) }()
	offline := profiles + "run --rm --no-deps -T cyfrd " + testLive
	deadline := time.Now().Add(10 * time.Second)
	for !s.hasCall(offline) {
		if time.Now().After(deadline) {
			s.answer("eval.release", "")
			t.Fatal("the update never reached its offline read")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !s.hasCall(profiles + "stop") {
		t.Fatalf("the update reached its offline read with nothing stopped:\n%s", strings.Join(s.log(), "\n"))
	}
	calls := len(s.log())
	err := upCmd.RunE(upCmd, nil)
	s.answer("eval.release", "")
	if err == nil || !strings.Contains(err.Error(), "Another cyfr command holds CYFR's lock (`update`)") || !strings.Contains(err.Error(), "Nothing was changed") {
		t.Errorf("cyfr up answered %v, want the refusal naming the lock's holder", err)
	}
	if got := s.log(); len(got) != calls {
		t.Errorf("cyfr up ran docker while the update held the lock: %s", strings.Join(got[calls:], "\n"))
	}
	if err := <-done; err != nil {
		t.Fatalf("the update: %v", err)
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock stands after the update (held by %s), so cyfr up would still refuse", holder)
	}
}

// An image line whose digest is the same before and after, its tag alone
// differing, changes no image: the offer does not list it, and where no
// image changes, it says so in place of the list.
func TestTheOfferListsNoImageWhoseDigestStays(t *testing.T) {
	cyfrChanges := strings.ReplaceAll(string(shippedCompose(t)), "image: ghcr.io/cyfrworks/cyfr:latest", "image: ghcr.io/cyfrworks/cyfr:0.8.0@"+digestOld)
	sameLocus := "image: ghcr.io/cyfrworks/cyfr-locus:0.8.0@" + digestLocus
	for name, c := range map[string]struct {
		compose string
		says    string
	}{
		"the locus image's tag alone": {strings.ReplaceAll(cyfrChanges, "image: ghcr.io/cyfrworks/cyfr-locus:latest", sameLocus),
			"and starts it. Its images change:\n  ghcr.io/cyfrworks/cyfr: 0.8.0@sha256:" + strings.Repeat("c", 12) + "… → 0.9.0@sha256:" + strings.Repeat("a", 12) + "…\n"},
		"every image's tag alone": {regexp.MustCompile(`(caddy|tailscale/tailscale):([^@\s]+)@sha256:[0-9a-f]{64}`).ReplaceAllStringFunc(
			strings.ReplaceAll(strings.ReplaceAll(string(shippedCompose(t)), "image: ghcr.io/cyfrworks/cyfr:latest", "image: ghcr.io/cyfrworks/cyfr:0.8.0@"+digestCyfr), "image: ghcr.io/cyfrworks/cyfr-locus:latest", sameLocus),
			func(line string) string {
				repository, _, _ := strings.Cut(line, ":")
				return strings.SplitN(line, "@", 2)[0] + "@" + map[string]string{"caddy": digestCaddy, "tailscale/tailscale": digestTailscale}[repository]
			}),
			"and starts it. Its images do not change.\nOnce release 0.9.0 has started, only the snapshot takes CYFR back. "},
	} {
		t.Run(name, func(t *testing.T) {
			newUpdateScenario(t, []byte(c.compose), nil)
			askWith(t, true, strings.NewReader("no\n"))
			var out bytes.Buffer
			if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{}); err != nil {
				t.Fatalf("the update answered %v:\n%s", err, out.String())
			}
			if !strings.Contains(out.String(), c.says) || strings.Contains(out.String(), "cyfr-locus: ") {
				t.Errorf("the offer lacks %q, or lists the locus image:\n%s", c.says, out.String())
			}
		})
	}
}

// nothingRan fails unless the update made no docker call and no engine
// call, the lock among them, and changed no file.
func (s *updateScenario) nothingRan() {
	s.t.Helper()
	if log := s.log(); len(log) != 0 {
		s.t.Errorf("the update ran:\n%s", strings.Join(log, "\n"))
	}
	s.composeUnchanged()
	s.noBackups()
}

// The home step shows what the update changes before it takes the lock:
// the release the home is on, that the release's compose file replaces
// its own, each managed image line that changes and where the release
// notes are; then it asks.
// No, or no answer, changes nothing and says so, as no failure; with no
// terminal and no --yes the change is shown and not made; yes makes it.
func TestUpdateShowsTheChangeAndAsks(t *testing.T) {
	compose := strings.ReplaceAll(string(shippedCompose(t)), "image: ghcr.io/cyfrworks/cyfr:latest", "image: ghcr.io/cyfrworks/cyfr:0.8.0@"+digestOld)
	for name, c := range map[string]struct {
		terminal bool
		answer   string
		says     string
	}{
		"no":          {true, "no\n", ""},
		"no answer":   {true, "", ""},
		"no terminal": {false, "yes\n", "Nothing changed: there is no terminal to confirm the update on. Run it again with --yes to make it, or at a terminal"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, []byte(compose), nil)
			askWith(t, c.terminal, strings.NewReader(c.answer))
			var out bytes.Buffer
			err := runHomeUpdate(context.Background(), &out, &out, updateOptions{})
			switch {
			case c.says == "" && (err != nil || !strings.HasSuffix(out.String(), "Update this CYFR? (yes/no) [no]: Nothing changed. Run cyfr update again when you want this release.\n")):
				t.Fatalf("a declined update answered %v:\n%s", err, out.String())
			case c.says != "" && (err == nil || err.Error() != c.says):
				t.Fatalf("the update answered %v, want %q:\n%s", err, c.says, out.String())
			}
			for _, line := range []string{
				"This CYFR is on release 0.8.0; this cyfr is release 0.9.0.\n",
				"Updating it keeps what is in it: its people, threads, files, keys and settings. It stops CYFR, takes a snapshot of it into backups/, puts release 0.9.0's own docker-compose.yml and Caddyfile in place of yours, which the snapshot keeps with any edits you made to them, and starts it. Its images change:\n",
				"  ghcr.io/cyfrworks/cyfr: 0.8.0@sha256:" + strings.Repeat("c", 12) + "… → 0.9.0@sha256:" + strings.Repeat("a", 12) + "…\n",
				"  ghcr.io/cyfrworks/cyfr-locus: latest → 0.9.0@sha256:" + strings.Repeat("b", 12) + "…\n",
				"Read the release notes first: https://github.com/cyfrworks/cyfr/releases/tag/0.9.0\n",
			} {
				if !strings.Contains(out.String(), line) {
					t.Errorf("the offer lacks %q:\n%s", line, out.String())
				}
			}
			if asked := strings.Contains(out.String(), "Update this CYFR? (yes/no) [no]: "); asked != c.terminal {
				t.Errorf("asked = %v on a terminal = %v:\n%s", asked, c.terminal, out.String())
			}
			s.onlyReadTheSchema()
		})
	}

	s := newUpdateScenario(t, []byte(compose), nil)
	askWith(t, true, strings.NewReader("yes\n"))
	var out bytes.Buffer
	if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{}); err != nil || !strings.Contains(out.String(), "Updated to release 0.9.0.") {
		t.Fatalf("a confirmed update answered %v:\n%s", err, out.String())
	}
	if got := read(t, filepath.Join(s.project, "docker-compose.yml")); got != string(switched([]byte(compose))) {
		t.Errorf("the confirmed update left docker-compose.yml as:\n%s", got)
	}
}

// The CYFR app asks the change --offer answers, which
// makes none, with its confirmation: the folder, the exact release and
// the compose file's bytes as the offer read them. A run confirmed with
// it makes the change with no terminal and no --yes where it reads the
// same three itself; a compose file rewritten since, even where the change
// it words is the same, and the same file in another folder are refused
// before anything stops. A home on its release already is answered as
// current.
func TestTheAppsConfirmedChangeIsMadeOnlyAsItWasRead(t *testing.T) {
	compose := strings.ReplaceAll(string(shippedCompose(t)), "image: ghcr.io/cyfrworks/cyfr:latest", "image: ghcr.io/cyfrworks/cyfr:0.8.0@"+digestOld)
	askWith(t, false, strings.NewReader(""))
	var out bytes.Buffer
	lastLine := func() []byte {
		return []byte(out.String()[strings.LastIndex(strings.TrimSuffix(out.String(), "\n"), "\n")+1:])
	}
	offer := func() shownChange {
		t.Helper()
		out.Reset()
		if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{offer: true}); err != nil {
			t.Fatalf("the offer answered %v:\n%s", err, out.String())
		}
		var shown shownChange
		if err := json.Unmarshal(lastLine(), &shown); err != nil || shown.Current != "" || shown.Confirmation == "" ||
			!strings.Contains(shown.Change, "This CYFR is on release 0.8.0; this cyfr is release 0.9.0.\n") {
			t.Fatalf("the offer is %q (%v)", out.String(), err)
		}
		return shown
	}
	refused := func(confirmation string) {
		t.Helper()
		out.Reset()
		err := runHomeUpdate(context.Background(), &out, &out, updateOptions{confirmed: confirmation})
		if err == nil || err.Error() != "What updating this CYFR changes is not the change the CYFR app showed, so nothing was changed. Press Update CYFR in the app again to see the change as it is now" {
			t.Fatalf("a change other than the one read answered %v:\n%s", err, out.String())
		}
	}

	s := newUpdateScenario(t, []byte(compose), nil)
	shown := offer()
	s.onlyReadTheSchema()
	s.composeUnchanged()
	// The same change in words, from a file that is not the one read.
	if err := os.WriteFile("docker-compose.yml", []byte(compose+"# edited after the offer\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	refused(shown.Confirmation)
	if err := os.WriteFile("docker-compose.yml", []byte(compose), 0o644); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{confirmed: shown.Confirmation}); err != nil ||
		!strings.Contains(out.String(), "Updated to release 0.9.0.") || strings.Contains(out.String(), "Update this CYFR?") {
		t.Fatalf("the change read, confirmed, answered %v:\n%s", err, out.String())
	}
	if got := read(t, filepath.Join(s.project, "docker-compose.yml")); got != string(switched([]byte(compose))) {
		t.Errorf("the confirmed change left docker-compose.yml as:\n%s", got)
	}

	// The same file in another folder.
	s = newUpdateScenario(t, []byte(compose), nil)
	refused(shown.Confirmation)
	s.onlyReadTheSchema()
	s.composeUnchanged()

	s = newUpdateScenario(t, switched(shippedCompose(t)), nil)
	out.Reset()
	shown = shownChange{}
	if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{offer: true}); err != nil ||
		json.Unmarshal(lastLine(), &shown) != nil || shown.Change != "" || shown.Confirmation != "" || !strings.HasPrefix(shown.Current, "This CYFR is on release 0.9.0 already") {
		t.Fatalf("a home on its release is offered %q (%v)", out.String(), err)
	}
	s.composeUnchanged()
}

// The CYFR app's page is the question a changed compose file is asked at:
// its offer shows the file's differences, no environment value among
// them, and a change confirmed with that offer's confirmation replaces the
// file, the person's kept in the snapshot, as a yes at a terminal does.
func TestTheAppsOfferShowsAChangedComposeFileAndItsConfirmationReplacesIt(t *testing.T) {
	edited := strings.Replace(string(shippedCompose(t)), "    environment:\n", "    environment:\n      - CYFR_MINE=secret-in-compose\n", 1)
	askWith(t, false, strings.NewReader(""))
	s := newUpdateScenario(t, []byte(edited), nil)
	var out bytes.Buffer
	if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{offer: true}); err != nil {
		t.Fatalf("the offer answered %v:\n%s", err, out.String())
	}
	text := strings.TrimSuffix(out.String(), "\n")
	var shown shownChange
	if err := json.Unmarshal([]byte(text[strings.LastIndex(text, "\n")+1:]), &shown); err != nil || shown.Confirmation == "" ||
		!strings.Contains(shown.Change, editedOffer+"  +       - CYFR_MINE=…\n") ||
		!strings.Contains(shown.Change, "Going on writes release 0.9.0's docker-compose.yml in its place") {
		t.Fatalf("the offer of a changed compose file is %q (%v)", out.String(), err)
	}
	if strings.Contains(out.String(), "secret-in-compose") {
		t.Errorf("the offer printed an environment value:\n%s", out.String())
	}
	s.composeUnchanged()
	out.Reset()
	if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{confirmed: shown.Confirmation}); err != nil ||
		!strings.Contains(out.String(), "Updated to release 0.9.0.") || strings.Contains(out.String(), "(yes/no)") {
		t.Fatalf("the confirmed change answered %v:\n%s", err, out.String())
	}
	if got := read(t, filepath.Join(s.project, "docker-compose.yml")); got != string(switched(shippedCompose(t))) {
		t.Errorf("the confirmed change left docker-compose.yml as:\n%s", got)
	}
}

// The schema read's refusal is said with .env's values blanked, as the
// engine redacts what docker says: a diagnostic of docker's can quote
// them.
func TestTheSchemaReadsRefusalSaysNoValueOfEnv(t *testing.T) {
	newUpdateScenario(t, shippedCompose(t), nil)
	if err := os.WriteFile(".env", []byte(scenarioEnv+link.SecretVar+"="+keyBase+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	saved := schemaDocker
	t.Cleanup(func() { schemaDocker = saved })
	schemaDocker = func(context.Context, []string, ...string) (string, error) {
		return "", fmt.Errorf("Error response from daemon: invalid env %s", keyBase)
	}
	var out bytes.Buffer
	err := runHomeUpdate(context.Background(), &out, &out, updateOptions{yes: true})
	if err == nil || !strings.HasPrefix(err.Error(), "cyfr update could not read which schema") {
		t.Fatalf("the update answered %v", err)
	}
	if strings.Contains(err.Error(), keyBase) || strings.Contains(out.String(), keyBase) {
		t.Fatalf("the refusal says .env's value: %v\n%s", err, out.String())
	}
}

// The change made is the one shown: a compose file rewritten between the
// offer and the lock refuses, nothing stopped.
func TestUpdateRefusesAComposeChangedAfterTheOffer(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	askWith(t, true, readerFunc(func(p []byte) (int, error) {
		if err := os.WriteFile(filepath.Join(s.project, "docker-compose.yml"), append(slices.Clone(s.compose), "# edited\n"...), 0640); err != nil {
			return 0, err
		}
		return copy(p, "yes\n"), io.EOF
	}))
	var out bytes.Buffer
	err := runHomeUpdate(context.Background(), &out, &out, updateOptions{})
	if err == nil || err.Error() != "docker-compose.yml changed after cyfr update showed what it changes; nothing was changed. Run 'cyfr update' again" {
		t.Fatalf("the update answered %v:\n%s", err, out.String())
	}
	s.nothingStopped()
	s.noBackups()
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

type readerFunc func(p []byte) (int, error)

func (f readerFunc) Read(p []byte) (int, error) { return f(p) }

// The whole verb in a home: the program is the newest release, and the
// update goes on to the home, confirmed by --yes.
func TestUpdateGoesOnToTheHome(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	saved := latestRelease
	t.Cleanup(func() { latestRelease = saved })
	latestRelease = func(context.Context) (string, error) { return testVersion, nil }
	var out bytes.Buffer
	if err := runUpdate(context.Background(), &out, &out, updateOptions{yes: true}); err != nil {
		t.Fatalf("cyfr update --yes: %v\n%s", err, out.String())
	}
	if text := out.String(); !strings.Contains(text, "cyfr 0.9.0 is the newest release.\n") || !strings.Contains(text, "Updated to release 0.9.0.") || strings.Contains(text, "Update this CYFR?") {
		t.Errorf("cyfr update --yes in a home said:\n%s", text)
	}
	if n := strings.Count(strings.Join(s.log(), "\n"), " up -d"); n != 1 {
		t.Errorf("the stack was switched %d times", n)
	}
}

// The cyfr an update installed writes the folder's screen files again
// where this machine's screen unit names the folder: an earlier release's
// launcher, which calls a command this program does not have, ends as this
// program writes it, with the rest of the files, and one line says so. On
// a machine with no screen unit, or one whose unit names another folder,
// it writes none and says nothing.
func TestUpdateRewritesTheScreensFiles(t *testing.T) {
	for _, c := range []struct {
		name     string
		unit     func(dir string) ([]byte, error)
		rewrites bool
	}{
		{"the unit names this folder", func(dir string) ([]byte, error) {
			return []byte("[Service]\nUser=alice\nWorkingDirectory=" + dir + "\nExecStart=" + dir + "/.cyfr/screen/session.sh\n"), nil
		}, true},
		{"no screen unit", func(string) ([]byte, error) { return nil, fs.ErrNotExist }, false},
		{"the unit names another folder", func(string) ([]byte, error) {
			return []byte("[Service]\nUser=alice\nWorkingDirectory=/home/alice/other\n"), nil
		}, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			savedLatest, savedUnit := latestRelease, readScreenUnit
			t.Cleanup(func() { latestRelease, readScreenUnit = savedLatest, savedUnit })
			latestRelease = func(context.Context) (string, error) { return testVersion, nil }
			readScreenUnit = func() ([]byte, error) { return c.unit(s.project) }
			if err := os.MkdirAll(screenDir, 0o700); err != nil {
				t.Fatal(err)
			}
			launcher := filepath.Join(screenDir, "launcher.sh")
			earlier := "#!/bin/sh\nwhile :; do\n    /opt/cyfr/resources/cyfr screen app " + s.project + "\n    sleep 1\ndone\n"
			if err := os.WriteFile(launcher, []byte(earlier), 0o755); err != nil {
				t.Fatal(err)
			}
			var out bytes.Buffer
			if err := runUpdate(context.Background(), &out, &out, updateOptions{yes: true}); err != nil {
				t.Fatalf("cyfr update --yes: %v\n%s", err, out.String())
			}
			said := strings.Count(out.String(), "Rewrote what shows CYFR on this machine's screen for release "+testVersion+"; the screen takes it at its next start, which 'sudo systemctl restart cyfr-screen' makes now.\n")
			entries, _ := os.ReadDir(screenDir)
			if !c.rewrites {
				if got := read(t, launcher); got != earlier || len(entries) != 1 || said != 0 {
					t.Errorf("wrote the screen's files (%d of them, the launcher %q) or said so %d times:\n%s", len(entries), got, said, out.String())
				}
				return
			}
			fresh := t.TempDir()
			t.Chdir(fresh)
			if _, err := writeScreenFiles(s.project, "alice"); err != nil {
				t.Fatal(err)
			}
			want, _ := os.ReadDir(screenDir)
			if len(entries) != len(want) || said != 1 {
				t.Errorf("the update left %d screen files of %d, saying so %d times:\n%s", len(entries), len(want), said, out.String())
			}
			for _, e := range want {
				if got, wrote := read(t, filepath.Join(s.project, screenDir, e.Name())), read(t, filepath.Join(screenDir, e.Name())); got != wrote {
					t.Errorf("the update left %s as\n%s\nwant\n%s", e.Name(), got, wrote)
				}
			}
		})
	}
}

// A home on release 1.0.0 is refused by a cyfr of 0.9.0 before anything
// stops, whatever its compose file's tags say: named 1.0.0, the offer
// refuses with nothing run; latest, or a set of cyfr tags that differ, the
// roster the running cyfr answers says 1.0.0 and the update refuses there.
// A home whose cyfr is not running is held to the release its image
// answers offline, before the snapshot, the old stack started again.
func TestUpdateRefusesAHomeOnANewerReleaseWhateverItsTags(t *testing.T) {
	askWith(t, true, strings.NewReader("yes\n"))
	shipped := string(shippedCompose(t))
	roster := "CYFR_ROSTER=" + `{"owners":["o1"],"release":"1.0.0","slots":[{"instance":"c1","node":"cyfr@abc","owner":"o1","release":"1.0.0","lease_until":"2026-10-16T12:00:10Z"}]}` + "\n"
	plain := strings.ReplaceAll(shipped, "image: ghcr.io/cyfrworks/cyfr:latest", "image: ghcr.io/cyfrworks/cyfr:1.0.0@"+digestOld)
	mixed := strings.Replace(plain, "\nservices:\n", "\nservices:\n  extra:\n    image: ghcr.io/cyfrworks/cyfr:0.8.0\n", 1)
	if plain == shipped || mixed == plain {
		t.Fatal("the planted composes changed nothing")
	}
	for name, compose := range map[string]string{"named": plain, "latest": shipped, "mixed": mixed} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, []byte(compose), nil)
			s.composes = map[string]string{"0.8.0": compose}
			s.answer("rpc.out", roster)
			out, err := s.run(context.Background())
			for _, part := range []string{"release 1.0.0, newer than this cyfr's 0.9.0, and cyfr update never moves a CYFR to an older release", "Nothing was changed"} {
				if err == nil || !strings.Contains(err.Error(), part) {
					t.Fatalf("a home on 1.0.0 answered %v, want %q:\n%s", err, part, out)
				}
			}
			if name == "named" {
				s.nothingRan()
				return
			}
			s.nothingStopped()
			s.noBackups()
			s.composeUnchanged()
		})
	}

	t.Run("not running", func(t *testing.T) {
		s := newUpdateScenario(t, []byte(shipped), nil)
		s.answer("ps.out", "locus\nlocus-guard\n")
		s.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"1.0.0","slots":[]}`+"\n")
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "This CYFR is on release 1.0.0, newer than this cyfr's 0.9.0") || !strings.Contains(err.Error(), "The old stack was started again") {
			t.Fatalf("a stopped home on 1.0.0 answered %v:\n%s", err, out)
		}
		s.noBackups()
		s.composeUnchanged()
		if s.hasCall("SCAFFOLD WRITE") {
			t.Error("the refused update wrote the scaffold")
		}
	})
}

// An interrupt while the update asks ends it there, without an answer,
// nothing run and nothing changed.
func TestUpdateQuestionEndsOnAnInterrupt(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	started, unblock := make(chan struct{}), make(chan struct{})
	var once sync.Once
	t.Cleanup(func() { close(unblock) })
	askWith(t, true, readerFunc(func([]byte) (int, error) {
		once.Do(func() { close(started) })
		<-unblock
		return 0, io.EOF
	}))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var out bytes.Buffer
	done := make(chan error, 1)
	go func() { done <- runHomeUpdate(ctx, &out, &out, updateOptions{}) }()
	select {
	case <-started:
	case <-time.After(10 * time.Second):
		t.Fatal("the update never asked")
	}
	cancel()
	select {
	case err := <-done:
		if !errors.Is(err, errUpdateInterrupted) || ExitStatus(err) != exitInterrupted {
			t.Errorf("the interrupted question answered %v (exit %d)", err, ExitStatus(err))
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the question did not end on the interrupt")
	}
	if !strings.Contains(out.String(), "Update this CYFR? (yes/no) [no]: ") {
		t.Errorf("the update did not ask:\n%s", out.String())
	}
	s.onlyReadTheSchema()
}

// The schema the running CYFR's database was built from is read before
// anything stops, through the running cyfr, and one other than the
// release's, or an answer that does not read, refuses with nothing pulled,
// stopped, snapshotted or written.
func TestUpdateRefusesAnotherSchemaBeforeAnythingStops(t *testing.T) {
	unreadable := func(reason string) string {
		return "cyfr update could not read which schema this CYFR's database was built from (" + reason + "), and release 0.9.0 runs only on a database built from its own schema; nothing was stopped or changed. Fix the cause and run 'cyfr update' again"
	}
	for name, c := range map[string]struct{ out, exit, want string }{
		"another schema": {"booting\nCYFR_SCHEMA=" + schemaOther + "\nCYFR_RELEASE=0.8.0\n", "0",
			"This CYFR's database was built from schema a0a0a0a0a0a0…, and release 0.9.0 runs only on a database built from schema 5e5e5e5e5e5e…: there is no upgrade path between them, so nothing was stopped or changed.\n" +
				"This CYFR works as it did. To keep it, put its own cyfr back: run 'cyfr update --version 0.8.0'.\n" + filesFirst +
				"To start over on release 0.9.0, keeping nothing of this CYFR: run 'cyfr uninstall', then delete CYFR's folder by hand (with sudo: CYFR's container owns data/) and remove the volumes it names, then install release 0.9.0 with: curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | CYFR_VERSION=0.9.0 sh"},
		"another schema, its release unread": {"CYFR_SCHEMA=" + schemaOther + "\n", "0",
			"This CYFR's database was built from schema a0a0a0a0a0a0…, and release 0.9.0 runs only on a database built from schema 5e5e5e5e5e5e…: there is no upgrade path between them, so nothing was stopped or changed.\n" +
				"This CYFR works as it did. To keep it, put its own cyfr back: run 'cyfr update --version <its release>'.\n" + filesFirst +
				"To start over on release 0.9.0, keeping nothing of this CYFR: run 'cyfr uninstall', then delete CYFR's folder by hand (with sudo: CYFR's container owns data/) and remove the volumes it names, then install release 0.9.0 with: curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | CYFR_VERSION=0.9.0 sh"},
		"no answer":         {"booting\n", "0", unreadable("0 lines starting CYFR_SCHEMA=, want one")},
		"two answers":       {"CYFR_SCHEMA=" + schemaRelease + "\nCYFR_SCHEMA=" + schemaRelease + "\n", "0", unreadable("2 lines starting CYFR_SCHEMA=, want one")},
		"not a fingerprint": {"CYFR_SCHEMA=sha256:" + schemaRelease + "\n", "0", unreadable(`the answer "sha256:` + schemaRelease + `" is not a schema fingerprint`)},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.answer("schema.out", c.out)
			s.answer("schema.exit", c.exit)
			out, err := s.run(context.Background())
			if err == nil || err.Error() != c.want {
				t.Fatalf("the update answered %v, want\n%s\n%s", err, c.want, out)
			}
			// Nothing before the refusal but the read: no lock, no
			// recovery, no configuration.
			if got, want := s.log(), s.schemaRead(true); !slices.Equal(got, want) {
				t.Errorf("docker ran\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
			}
			s.nothingStopped()
			s.composeUnchanged()
			s.noBackups()
		})
	}

	// A read that fails is no answer either.
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("schema.exit", "1")
	out, err := s.run(context.Background())
	if err == nil || !strings.HasPrefix(err.Error(), "cyfr update could not read which schema this CYFR's database was built from (") || !strings.HasSuffix(err.Error(), "), and release 0.9.0 runs only on a database built from its own schema; nothing was stopped or changed. Fix the cause and run 'cyfr update' again") {
		t.Fatalf("a failed read answered %v\n%s", err, out)
	}
	if s.hasCall("pull ") {
		t.Errorf("the update pulled after a failed schema read:\n%s", strings.Join(s.log(), "\n"))
	}
	s.nothingStopped()
	s.composeUnchanged()
	s.noBackups()
}

// With cyfr stopped, the schema is read offline in a one-off container of
// its image, and refuses as the running read does; the release's own
// schema goes on with the update.
func TestUpdateReadsTheSchemaOfAStoppedCyfrOffline(t *testing.T) {
	stopped := func(t *testing.T) *updateScenario {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.answer("cyfrps.out", "")
		s.answer("ps.out", "locus\nlocus-guard\n")
		return s
	}

	s := stopped(t)
	s.answer("schema.out", "CYFR_SCHEMA="+schemaOther+"\n")
	out, err := s.run(context.Background())
	if err == nil || !strings.HasPrefix(err.Error(), "This CYFR's database was built from schema a0a0a0a0a0a0…, and release 0.9.0 runs only on a database built from schema 5e5e5e5e5e5e…") {
		t.Fatalf("a stopped cyfr of another schema answered %v\n%s", err, out)
	}
	if got, want := s.log(), s.schemaRead(false); !slices.Equal(got, want) {
		t.Errorf("docker ran\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	s.nothingStopped()
	s.composeUnchanged()
	s.noBackups()

	// An image that is not on the machine is not pulled: the read fails,
	// and the update refuses.
	s = stopped(t)
	s.answer("schema.err", "Unable to find image 'ghcr.io/cyfrworks/cyfr:0.8.0' locally\n")
	s.answer("schema.exit", "125")
	if _, err := s.run(context.Background()); err == nil || !strings.HasPrefix(err.Error(), "cyfr update could not read which schema this CYFR's database was built from (docker run failed: exit status 125: Unable to find image") {
		t.Fatalf("a stopped cyfr whose image is missing answered %v", err)
	}
	if got, want := s.log(), s.schemaRead(false); !slices.Equal(got, want) {
		t.Errorf("docker ran\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}

	s = stopped(t)
	out, err = s.run(context.Background())
	if err != nil || !strings.Contains(out, "Updated to release 0.9.0.") {
		t.Fatalf("a stopped cyfr of the release's schema answered %v\n%s", err, out)
	}
	if got := s.log(); len(got) < 3 || !slices.Equal(got[:3], s.schemaRead(false)) {
		t.Errorf("the schema was not read offline first:\n%s", strings.Join(got, "\n"))
	}
}

// The offline read of a stopped CYFR changes none of its files: its data
// stays as it was, since the one-off container mounts nothing.
func TestUpdateOfflineReadLeavesTheDataAlone(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("cyfrps.out", "")
	s.answer("schema.out", "CYFR_SCHEMA="+schemaOther+"\n")
	before := treeOf(t, s.project)
	if _, err := s.run(context.Background()); err == nil {
		t.Fatal("the update of another schema went ahead")
	}
	if after := treeOf(t, s.project); !maps.Equal(after, before) {
		t.Errorf("the project changed:\nbefore %v\nafter  %v", before, after)
	}
	read := s.schemaRead(false)[1]
	for _, flag := range []string{" -v ", " --volume", " --mount", " --volumes-from"} {
		if strings.Contains(read, flag) {
			t.Errorf("the offline read mounts something (%s): %s", flag, read)
		}
	}
	if got := s.log(); !slices.Equal(got, s.schemaRead(false)) {
		t.Errorf("docker ran\n%s", strings.Join(got, "\n"))
	}
}

// A read cancelled while the offline container runs removes that
// container by its name, as every end of the read does: the docker client
// a cancellation stops leaves the container running.
func TestUpdateRemovesTheOfflineReadsContainerWhenCancelled(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("cyfrps.out", "")
	s.answer("schema.block", "")
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		_, err := s.run(ctx)
		done <- err
	}()
	deadline := time.Now().Add(10 * time.Second)
	for !s.hasCall("run --ulimit core=1:1 --rm --name " + testSchemaContainer) {
		if time.Now().After(deadline) {
			t.Fatal("the offline read never started")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	if err := <-done; err == nil {
		t.Fatal("a cancelled update went ahead")
	}
	s.answer("schema.release", "")
	if got := s.log(); !slices.Equal(got, s.schemaRead(false)) {
		t.Errorf("docker ran\n%s\nwant the read and the removal of its container by name\n%s", strings.Join(got, "\n"), strings.Join(s.schemaRead(false), "\n"))
	}
	s.nothingStopped()
	s.noBackups()
}

// A running stack's stop is held (the engine's Hold) until the switch: an
// update that leaves the old stack stopped on purpose before it, after a
// failed snapshot or under a compose file edited meanwhile, releases the
// hold and starts nothing; one that starts the old stack again closes it by
// that start; a release that fails before the switch starts the old stack
// again; a hold that cannot be recorded stops nothing.
func TestUpdateHoldsTheStackUntilItsSwitch(t *testing.T) {
	order := func(t *testing.T, s *updateScenario, lines ...string) {
		t.Helper()
		log, last := s.log(), -1
		for _, line := range lines {
			i := slices.Index(log, line)
			if i <= last {
				t.Fatalf("%q is not after %v in\n%s", line, lines, strings.Join(log, "\n"))
			}
			last = i
		}
	}
	t.Run("a failed snapshot", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		if err := os.MkdirAll(s.snapshotDir(), 0700); err != nil {
			t.Fatal(err)
		}
		if _, err := s.run(context.Background()); err == nil || !strings.HasPrefix(err.Error(), "The snapshot failed") {
			t.Fatalf("update answered %v", err)
		}
		order(t, s, "ENGINE hold update", "ENGINE close-serve", profiles+"stop caddy", "ENGINE release")
		if s.hasCall("ENGINE start") {
			t.Errorf("the update started a stack after a failed snapshot:\n%s", strings.Join(s.log(), "\n"))
		}
	})
	t.Run("a compose file edited during the stop", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.answer("stop-cyfrd.edit", "# edited while the update ran\n")
		s.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
		_, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "The old stack is left stopped: docker-compose.yml changed while cyfr update ran") {
			t.Fatalf("update answered %v", err)
		}
		order(t, s, "ENGINE hold update", profiles+"stop caddy", "ENGINE release")
		if s.hasCall("ENGINE start") {
			t.Errorf("the update started the old stack under an edited compose file:\n%s", strings.Join(s.log(), "\n"))
		}
	})
	// A release that fails where the update leaves the stack stopped on
	// purpose promises no stopped stack: its answer says the next cyfr
	// command may start CYFR. The engine's recovery does when the removal
	// failed (TestAHoldWhoseReleaseFailsIsStartedByTheNextCommand) and does
	// not when only the directory's sync failed after it
	// (TestAHoldWhoseReleaseSyncFailsStartsNothing).
	unreleased := "Clearing the record of the stop could not be confirmed (access: remove journal.json: input/output error), so the next cyfr command may start CYFR as .env and docker-compose.yml then hold it"
	t.Run("a failed snapshot whose release fails", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		if err := os.MkdirAll(s.snapshotDir(), 0700); err != nil {
			t.Fatal(err)
		}
		s.engine.releaseErr = errors.New("access: remove journal.json: input/output error")
		_, err := s.run(context.Background())
		want := "The snapshot failed: mkdir backups/20261016T120000Z: file exists.\n" + unreleased + "; docker-compose.yml is unchanged; no snapshot directory was made. Fix the cause and run 'cyfr update' again"
		if err == nil || err.Error() != want {
			t.Fatalf("update answered %v, want %q", err, want)
		}
		if s.hasCall("ENGINE start") {
			t.Errorf("the update started a stack after a failed snapshot:\n%s", strings.Join(s.log(), "\n"))
		}
	})
	t.Run("an edited compose file whose release fails", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.answer("stop-cyfrd.edit", "# edited while the update ran\n")
		s.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
		s.engine.releaseErr = errors.New("access: remove journal.json: input/output error")
		_, err := s.run(context.Background())
		want := "A slot is still live 400ms after the stop: CYFR c1 (held by cyfr@other, release 0.8.0). A server outside this stack holds it; stop that server first.\nThe old stack is stopped: docker-compose.yml changed while cyfr update ran and is kept as it is. " + unreleased
		if err == nil || err.Error() != want {
			t.Fatalf("update answered %v, want %q", err, want)
		}
		if s.hasCall("ENGINE start") {
			t.Errorf("the update started the old stack under an edited compose file:\n%s", strings.Join(s.log(), "\n"))
		}
	})
	t.Run("a release that fails", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.engine.releaseErr = errors.New("access: remove journal.json: input/output error")
		_, err := s.run(context.Background())
		want := "cyfr update could not release its record of the stop (access: remove journal.json: input/output error).\nThe old stack was started again; docker-compose.yml is unchanged"
		if err == nil || err.Error() != want {
			t.Fatalf("update answered %v, want %q", err, want)
		}
		order(t, s, "ENGINE hold update", "ENGINE release", "ENGINE start update")
		if s.hasCall("SCAFFOLD WRITE") {
			t.Errorf("the update switched after its release failed:\n%s", strings.Join(s.log(), "\n"))
		}
		s.composeUnchanged()
	})
	t.Run("a hold that cannot be recorded", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.engine.holdErr = errors.New("access: write journal.json: no space left on device")
		_, err := s.run(context.Background())
		want := "cyfr update could not record that it stops the running stack (access: write journal.json: no space left on device); the running stack was not touched, and docker-compose.yml is unchanged"
		if err == nil || err.Error() != want {
			t.Fatalf("update answered %v, want %q", err, want)
		}
		s.nothingStopped()
		s.noBackups()
	})
}

// The owner runs a builder and the builder's guard under a profile of
// their own, which .env's head does not name: the
// update lists and stops its stack under that profile beside the head's,
// so the network the builder's guard sits on is removed once both are
// stopped.
func TestUpdateStopsTheOwnersBuildsUnderTheirProfile(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	if out, err := s.run(context.Background()); err != nil {
		t.Fatalf("update: %v\n%s", err, out)
	}
	log, builds := s.log(), s.buildsSelection()
	for _, call := range []string{builds + "ps --services --status running", builds + "stop caddy", builds + "stop cyfrd", builds + "stop"} {
		if !slices.Contains(log, call) {
			t.Errorf("the update did not run %q:\n%s", call, strings.Join(log, "\n"))
		}
	}
	if stopped, removed := slices.Index(log, builds+"stop"), slices.Index(log, "network rm netb"); removed < 0 || removed < stopped || slices.Index(log, "rm ctrnetb") < stopped {
		t.Errorf("the network builds was not removed after the builds stopped:\n%s", strings.Join(log, "\n"))
	}
}

// A failure before the switch, after the stop, starts the old stack again
// as it ran: the head's services through the engine's start, then the
// builder and its guard under the builds' own profile.
func TestUpdateRecoveryStartsTheOwnersBuildsAgain(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.answer("network-rm-netb.exit", "1")
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "could not remove the network builds") || !strings.Contains(err.Error(), "The old stack was started again; docker-compose.yml is unchanged") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	s.composeUnchanged()
	want := append(started("update"), s.buildsSelection()+"up -d --no-deps builder builder-guard")
	if log := s.log(); len(log) < len(want) || !slices.Equal(log[len(log)-len(want):], want) {
		t.Errorf("the old stack was not started again as it ran:\n%s", strings.Join(log, "\n"))
	}
}

// The recovery after a failure before the switch starts exactly the
// services that ran: with the builder running and its guard, a dependency
// of its under the same profile, stopped, the builder starts alone and
// nothing it depends on starts.
func TestUpdateRecoveryStartsNoServiceTheBuildsDependOn(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.answer("ps.out", "locus-guard\ncyfrd\ncaddy\nlocus\nbuilder\n")
	s.answer("network-rm-netb.exit", "1")
	if out, err := s.run(context.Background()); err == nil || !strings.Contains(err.Error(), "The old stack was started again; docker-compose.yml is unchanged") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	want := append(started("update"), s.buildsSelection()+"up -d --no-deps builder")
	if log := s.log(); len(log) < len(want) || !slices.Equal(log[len(log)-len(want):], want) {
		t.Errorf("the recovery did not start the builder alone:\n%s", strings.Join(log, "\n"))
	}
}

// A recovery whose head's services started and whose builder did not says
// so, naming the services and the command that starts them, never that
// 'cyfr up' starts the old stack.
func TestUpdateRecoveryWhoseBuildsDoNotStartSaysWhatStartsThem(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.answer("network-rm-netb.exit", "1")
	s.answer("up-no-deps.exit", "1")
	out, err := s.run(context.Background())
	said := ".\nThe old stack was started again and docker-compose.yml is unchanged, but builder, builder-guard did not start ("
	starts := "); 'docker compose --profile builds up -d builder builder-guard' starts them"
	if err == nil || strings.Count(err.Error(), said) != 1 || !strings.HasSuffix(err.Error(), starts) || strings.Contains(err.Error(), "'cyfr up'") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
}

// A recovery whose own start fails says 'cyfr up' starts the old stack and,
// since that starts none of the services that ran beside it, which they
// are and what starts them.
func TestUpdateRecoveryWhoseStartFailsSaysTheBuildsStayStopped(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.answer("network-rm-netb.exit", "1")
	s.engine.startErr = errors.New("cyfr did not become healthy")
	out, err := s.run(context.Background())
	said := "; docker-compose.yml is unchanged, so 'cyfr up' starts it. These services are not started, since .env selects none of their profiles: builder, builder-guard; 'docker compose --profile builds up -d builder builder-guard' starts them."
	if err == nil || !strings.HasSuffix(err.Error(), said) || strings.Count(err.Error(), said) != 1 {
		t.Fatalf("update answered %v\n%s", err, out)
	}
}

// Wherever an update fails before its switch is done, the one start that
// follows is of the old stack as it stood: its docker-compose.yml, by which its
// home is told what its own release's cyfr told it
// (TestAnotherReleasesHomeIsToldWhatItWas), and its .env, a setting the new
// release retires with it.
func TestTheOldStackStartsAgainUnderItsOwnFiles(t *testing.T) {
	signalled := func(at string) func(t *testing.T, s *updateScenario) context.Context {
		return func(t *testing.T, s *updateScenario) context.Context {
			ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
			t.Cleanup(stop)
			s.signalDuring(ctx, at)
			return ctx
		}
	}
	failing := func(fail func(s *updateScenario)) func(t *testing.T, s *updateScenario) context.Context {
		return func(t *testing.T, s *updateScenario) context.Context { fail(s); return context.Background() }
	}
	for name, breaks := range map[string]func(t *testing.T, s *updateScenario) context.Context{
		"the stop":     signalled("stop-cyfrd"),
		"the roster":   signalled("eval"),
		"the snapshot": signalled("link-volume"),
		"the record of the stop": failing(func(s *updateScenario) {
			s.engine.releaseErr = errors.New("access: remove journal.json: input/output error")
		}),
		"the scaffold": failing(func(s *updateScenario) { s.scaffoldFail = "wit/cyfr/added.wit" }),
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.examples = map[string]string{"0.8.0": "LOCUS_RETIRED=\n", "0.9.0": "LOCUS_ADDED=\n"}
			s.edit(".env", scenarioEnv+"LOCUS_RETIRED=secret-value\n")
			before := readStackFiles(s.project)
			if out, err := s.run(breaks(t, s)); err == nil || !strings.Contains(err.Error(), "The old stack was started again") {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			if len(s.engine.under) != 1 || s.engine.under[0] != before {
				t.Errorf("%d starts, under %+v, want one under %+v", len(s.engine.under), s.engine.under, before)
			}
		})
	}
}

// Once the switch begins it is never cut short: a signal during the start
// lets the start finish, so the stack is not left half-switched, and the
// update reports the interrupt beside its outcome.
func TestUpdateFinishesTheSwitchOnASignal(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
	defer stop()
	s.signalDuring(ctx, "up")
	out, err := s.run(ctx)
	select {
	case <-ctx.Done():
	case <-time.After(10 * time.Second):
		t.Fatal("the signal never arrived")
	}
	if err != nil {
		t.Fatalf("update: %v\n%s", err, out)
	}
	log := s.log()
	if !slices.Equal(log[len(log)-4:], append(started("update"), profiles+"config --services", profiles+"ps --format json")) {
		t.Errorf("the start was not the last step:\n%s", strings.Join(log, "\n"))
	}
	if !strings.Contains(out, "An interrupt arrived during the switch") {
		t.Errorf("the update did not report the interrupt:\n%s", out)
	}
	if !strings.HasSuffix(out, "\nCYFR is running on release 0.9.0.\n") {
		t.Errorf("the interrupted update does not end on the running release:\n%s", out)
	}
	if got, err := os.ReadFile(filepath.Join(s.project, "docker-compose.yml")); err != nil || !bytes.Equal(got, switched(s.compose)) {
		t.Errorf("docker-compose.yml is not the switched file (error %v)", err)
	}
}

// A home whose compose file names this release's digests already gets no
// stop and no snapshot; one on a newer release than this cyfr is refused,
// nothing run; neither asks.
func TestUpdateLeavesAHomeOnItsReleaseAndRefusesANewerOne(t *testing.T) {
	askWith(t, true, strings.NewReader("yes\n"))
	s := newUpdateScenario(t, switched(shippedCompose(t)), nil)
	out, err := s.run(context.Background())
	if err != nil || !strings.Contains(out, "This CYFR is on release 0.9.0 already, so there is nothing to switch; cyfr update starts it and waits for every service of its stack.\nStarting release 0.9.0...\nCYFR is running on release 0.9.0.\n") || strings.Contains(out, "Update this CYFR?") {
		t.Fatalf("a home on its release answered %v:\n%s", err, out)
	}
	if log := s.log(); !slices.Equal(log, append([]string{"ENGINE lock update", "ENGINE resume"}, append(started("update"), profiles+"config --services", profiles+"ps --format json")...)) {
		t.Errorf("a home on its release ran:\n%s", strings.Join(log, "\n"))
	}
	s.noBackups()

	newer := strings.ReplaceAll(string(switched(shippedCompose(t))), "ghcr.io/cyfrworks/cyfr:"+testVersion+"@", "ghcr.io/cyfrworks/cyfr:1.0.0-rc.1@")
	s = newUpdateScenario(t, []byte(newer), nil)
	out, err = s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "This CYFR is on release 1.0.0-rc.1, newer than this cyfr's 0.9.0, and cyfr update never moves a CYFR to an older release") || !strings.Contains(err.Error(), "restore a snapshot taken on it with 'cyfr restore "+filepath.Join(s.project, "backups", "<timestamp>")+"'") {
		t.Fatalf("a home on a newer release answered %v:\n%s", err, out)
	}
	s.nothingRan()

	// A pre-release of this release is older than it: the home moves on.
	older := strings.ReplaceAll(string(switched(shippedCompose(t))), "ghcr.io/cyfrworks/cyfr:"+testVersion+"@", "ghcr.io/cyfrworks/cyfr:0.9.0-rc.1@")
	s = newUpdateScenario(t, []byte(older), nil)
	if out, err := s.run(context.Background()); err != nil || !strings.Contains(out, "This CYFR is on release 0.9.0-rc.1; this cyfr is release 0.9.0.") || !strings.Contains(out, "Updated to release 0.9.0.") {
		t.Fatalf("a home on this release's pre-release answered %v:\n%s", err, out)
	}
}

// A failure writing the scaffold files, or a switch that fails after them,
// puts every scaffold file back from the snapshot, the one the update
// created removed, and starts the old stack again under its own files.
func TestUpdatePutsTheScaffoldBackWhenTheSwitchFails(t *testing.T) {
	// A compose file edited while the update ran is the person's: the switch
	// refuses it and the old stack stays stopped rather than start under it.
	for name, c := range map[string]struct {
		prepare func(s *updateScenario)
		restart bool
		want    string
	}{
		"the scaffold write": {func(s *updateScenario) { s.scaffoldFail = "wit/cyfr/added.wit" }, true, "The old stack was started again"},
		"the switch":         {func(s *updateScenario) { s.answer("stop-cyfrd.edit", "# edited while the update ran\n") }, false, "The old stack is left stopped"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			c.prepare(s)
			out, err := s.run(context.Background())
			if err == nil || !strings.Contains(err.Error(), "the scaffold files were put back from the snapshot "+s.snapshotDir()) || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			starts := 0
			for _, line := range s.log() {
				if strings.HasPrefix(line, "ENGINE start") {
					starts++
				}
			}
			if c.restart != (starts == 1) || !c.restart && starts > 0 {
				t.Errorf("the stack was started %d times (the old stack again: %v, the new one never):\n%s", starts, c.restart, strings.Join(s.log(), "\n"))
			}
			if c.restart {
				s.composeUnchanged()
			}
			for name, content := range oldScaffold {
				if got := read(t, filepath.Join(s.project, name)); got != content {
					t.Errorf("%s holds %q, want it as it stood before the update", name, got)
				}
			}
			if got := read(t, filepath.Join(s.project, "wit", "cyfr", "added.wit")); got != "<absent>" {
				t.Errorf("the scaffold file the update created stayed: %q", got)
			}
		})
	}

	// Scaffold files that cannot be put back leave the stack stopped: the
	// old stack never starts under the release's files.
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.scaffoldFail = "wit/cyfr/added.wit"
	saved := fetchScaffold
	fetchScaffold = func(v string) (scaffoldRelease, error) {
		r, err := saved(v)
		return unreadableSnapshot{r, s}, err
	}
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "could not be put back from the snapshot") || !strings.Contains(err.Error(), "left stopped") || !strings.Contains(err.Error(), "cyfr restore "+s.snapshotDir()) {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	if s.hasCall("ENGINE start") || s.hasCall(profiles+"up") {
		t.Errorf("a stack was started under scaffold files not put back:\n%s", strings.Join(s.log(), "\n"))
	}
}

// unreadableSnapshot is a scaffold whose Write first turns the snapshot's
// copy of the seccomp profile into a directory, which does not read as the
// file, then writes as fakeScaffold does.
type unreadableSnapshot struct {
	scaffoldRelease
	s *updateScenario
}

func (u unreadableSnapshot) Write(overwriteManaged bool) error {
	held := filepath.Join(u.s.snapshotDir(), "scaffold", "keeper.seccomp.json")
	if err := os.Remove(held); err != nil {
		return err
	}
	if err := os.Mkdir(held, 0700); err != nil {
		return err
	}
	return u.scaffoldRelease.Write(overwriteManaged)
}

// A retired network another Compose project's container is attached to
// is not removed: the update fails before the switch, naming the network
// and the container, and the old stack starts again under its own file.
func TestUpdateRefusesARetiredNetworkAnotherProjectUses(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.answer("network-all-netb.out", "ctrnetb\n0123456789abcdef0123\n")
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "cyfr update could not remove the network builds, which release 0.9.0 does not use (container 0123456789ab of another Compose project is attached to it)") || !strings.Contains(err.Error(), "The old stack was started again; docker-compose.yml is unchanged") {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	s.composeUnchanged()
	for _, line := range s.log() {
		if strings.HasPrefix(line, "network rm") || strings.HasPrefix(line, "rm ctrnetb") || line == "SCAFFOLD WRITE" {
			t.Errorf("the refused update ran %q", line)
		}
	}
}
