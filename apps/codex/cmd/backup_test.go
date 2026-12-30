// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/repotest"
)

// A backup's snapshot.json carries the release the stack's image answers
// whole, a pre-release suffix included, for every version a release may
// carry (release_manifest.json's accepted versions); its closing line names
// it, and cyfr restore reads the snapshot.
func TestBackupKeepsTheReleaseVersionWhole(t *testing.T) {
	raw := repotest.Vector(t, "release_manifest.json")
	var fixture struct {
		Versions struct {
			Accepted []string `json:"accepted"`
		} `json:"versions"`
	}
	if err := json.Unmarshal(raw, &fixture); err != nil || len(fixture.Versions.Accepted) == 0 {
		t.Fatalf("release_manifest.json's accepted versions: %v", err)
	}
	for _, version := range fixture.Versions.Accepted {
		t.Run(version, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.backupScaffold()
			s.answer("eval.out", "booting\nCYFR_LIVE_SLOTS="+`{"release":"`+version+`","slots":[]}`+"\n")
			out, err := s.backup()
			if err != nil {
				t.Fatalf("cyfr backup answered %v\n%s", err, out)
			}
			var manifest struct {
				Version string `json:"version"`
			}
			data, err := os.ReadFile(filepath.Join(s.snapshotDir(), "snapshot.json"))
			if err != nil || json.Unmarshal(data, &manifest) != nil || manifest.Version != version {
				t.Errorf("snapshot.json holds version %q (%s, %v), want %q", manifest.Version, data, err, version)
			}
			if want := "The snapshot of release " + version + " is in " + s.snapshotDir() + ";"; !strings.Contains(out, want) {
				t.Errorf("cyfr backup's output lacks %q:\n%s", want, out)
			}
			snap, err := readSnapshot(s.snapshotDir())
			if err != nil {
				t.Fatalf("cyfr restore refuses the backup: %v", err)
			}
			if snap.manifest.Version != version {
				t.Errorf("cyfr restore read version %q, want %q", snap.manifest.Version, version)
			}
		})
	}
}

// A stopped CYFR is snapshotted and stays stopped: nothing is stopped or
// started.
func TestBackupOfAStoppedCYFRLeavesItStopped(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	s.answer("ps.out", "")
	out, err := s.backup()
	if err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	s.nothingStopped()
	if _, err := readSnapshot(s.snapshotDir()); err != nil {
		t.Errorf("cyfr restore refuses the backup: %v", err)
	}
	if !strings.HasSuffix(out, "The stack was not running, so it stays stopped.\n") {
		t.Errorf("cyfr backup ended\n%s", out)
	}
}

// A snapshot that fails starts the running stack again and says so; no
// snapshot.json is written.
func TestBackupThatFailsStartsTheStackAgain(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit("backups", "a file where backups/ goes")
	out, err := s.backup()
	if err == nil || !strings.HasPrefix(err.Error(), "The snapshot failed: ") || !strings.HasSuffix(err.Error(), ".\nThe stack was started again") {
		t.Fatalf("a failed snapshot answered %v\n%s", err, out)
	}
	if !s.hasCall("ENGINE start backup") {
		t.Errorf("the stack was not started again:\n%s", strings.Join(s.log(), "\n"))
	}
}

// A live slot of a server outside the stack after the stop, which may
// write the database, refuses the snapshot and starts the stack again.
func TestBackupRefusesWhileAnotherServerHoldsASlot(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
	out, err := s.backup()
	if err == nil || !strings.Contains(err.Error(), "A slot is still live") || !strings.Contains(err.Error(), "CYFR c1 (held by cyfr@other, release 0.8.0)") || !strings.HasSuffix(err.Error(), "The stack was started again") {
		t.Fatalf("cyfr backup with another server's slot answered %v\n%s", err, out)
	}
	if _, err := os.Lstat(filepath.Join(s.snapshotDir(), "snapshot.json")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("a snapshot was written (%v)", err)
	}
}

// A folder without docker-compose.yml is refused before the lock, as one
// that holds no CYFR, with nothing run.
func TestBackupRefusesAFolderWithoutCYFR(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	if err := os.Remove(filepath.Join(s.project, "docker-compose.yml")); err != nil {
		t.Fatal(err)
	}
	_, err := runCommand(t, t.Context(), "backup")
	if want := noCYFR(s.project); err == nil || err.Error() != want.Error() {
		t.Fatalf("cyfr backup answered %v, want %q", err, want)
	}
	if log := s.log(); len(log) != 0 {
		t.Errorf("cyfr backup ran:\n%s", strings.Join(log, "\n"))
	}
	s.noBackups()
}

// A running CYFR's stop is recorded first (the engine's Hold, before the
// stop's first call) and the backup's own start after the snapshot closes
// it; a stopped CYFR is held by nothing.
func TestBackupHoldsARunningStackBeforeItsStop(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	if out, err := s.backup(); err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	log := s.log()
	held, closed, stopped, started := at(log, "ENGINE hold backup"), at(log, "ENGINE close-serve"), at(log, profiles+"stop caddy"), at(log, "ENGINE start backup")
	if held < 0 || closed < held || stopped < closed || started < stopped {
		t.Errorf("cyfr backup did not hold the stack before it stopped it:\n%s", strings.Join(log, "\n"))
	}
	if s.hasCall("ENGINE release") {
		t.Errorf("cyfr backup released its hold instead of starting the stack:\n%s", strings.Join(log, "\n"))
	}

	stopped2 := newUpdateScenario(t, shippedCompose(t), nil)
	stopped2.backupScaffold()
	stopped2.answer("ps.out", "")
	if out, err := stopped2.backup(); err != nil {
		t.Fatalf("cyfr backup of a stopped CYFR answered %v\n%s", err, out)
	}
	if stopped2.hasCall("ENGINE hold") {
		t.Errorf("cyfr backup held a stopped CYFR:\n%s", strings.Join(stopped2.log(), "\n"))
	}
}

// A hold that cannot be recorded refuses the backup with the running
// stack untouched.
func TestBackupRefusesWhenItsHoldCannotBeRecorded(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.engine.holdErr = errors.New("access: write journal.json: no space left on device")
	out, err := s.backup()
	want := "cyfr backup could not record that it stops the running stack (access: write journal.json: no space left on device); the running stack was not touched"
	if err == nil || err.Error() != want {
		t.Fatalf("cyfr backup answered %v, want %q\n%s", err, want, out)
	}
	s.nothingStopped()
	s.noBackups()
}

// The next locked command after a backup that died holding the stack
// prints what the recovery did: CYFR was stopped by the interrupted backup
// and has been started again.
func TestTheNextCommandSaysAnInterruptedBackupsStackWasStartedAgain(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	s.engine.resume = []access.Receipt{{RequestID: "0123abcd", Op: "hold", Cause: "backup", State: "completed", Outcome: "ok"}}
	out, err := s.backup()
	if err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	want := "Recovered: CYFR was stopped by an interrupted cyfr backup and has been started again (request 0123abcd).\n"
	if !strings.HasPrefix(out, want) {
		t.Errorf("cyfr backup began\n%s\nwant %q", out, want)
	}
}

// A hold's receipt reads, for each way the start it owed went, as the
// command that stopped CYFR and what became of it.
func TestAHoldsReceiptNamesTheCommandThatStoppedCYFR(t *testing.T) {
	for _, c := range []struct {
		receipt access.Receipt
		want    string
	}{
		{access.Receipt{RequestID: "r1", Op: "hold", Cause: "update", State: "completed", Outcome: "ok"},
			"CYFR was stopped by an interrupted cyfr update and has been started again (request r1)."},
		{access.Receipt{RequestID: "r1", Op: "hold", Cause: "backup", State: "completed", Outcome: outcomeStartedLocal, Code: "tailnet_https_off", Payload: httpsOff()},
			"CYFR was stopped by an interrupted cyfr backup and has been started again, on this machine alone (request r1). " + access.Refuse("tailnet_https_off", httpsOff()).Message()},
		{access.Receipt{RequestID: "r1", Op: "hold", Cause: "backup", State: "completed", Outcome: "failed", Payload: map[string]string{"reason": "cyfr's health check failed"}},
			"CYFR was stopped by an interrupted cyfr backup and did not start again (request r1). cyfr's health check failed. 'cyfr up' starts it once that is fixed."},
		{access.Receipt{RequestID: "r1", Op: "hold", Cause: "backup", State: "accepted", Phase: "held"},
			"cyfr backup stopped CYFR, and whether it runs again is not recorded (request r1); `cyfr access status` shows whether it runs."},
		// A recovery whose start worked and whose receipt could not be
		// written, as TestAHoldWhoseRecoveryReceiptFailsStaysUnfinished
		// answers it: no claim that CYFR was not started again.
		{access.Receipt{RequestID: "r1", Op: "hold", Cause: "backup", State: "accepted", Phase: "held", Code: "access_outcome_unknown", Payload: map[string]string{"reason": "access: write receipts/r1.json: input/output error"}},
			"cyfr backup stopped CYFR, and whether it runs again is not recorded (request r1); `cyfr access status` shows whether it runs. " + access.Refuse("access_outcome_unknown", map[string]string{"reason": "access: write receipts/r1.json: input/output error"}).Message()},
	} {
		if got := describeReceipt(c.receipt); got != c.want {
			t.Errorf("%+v reads\n%q, want\n%q", c.receipt, got, c.want)
		}
	}
}

// A managed scaffold file that is there as a link refuses the backup
// before anything stops, in the words cyfr update's scaffold check uses,
// and so does a directory managed files lie under (wit/) that is a link or a
// file, its link not followed: a backup holds every managed file present or is not made.
func TestBackupRefusesALinkWhereAManagedFileIs(t *testing.T) {
	for _, c := range []struct {
		name, want string
		link       func(s *updateScenario)
	}{
		{"the seccomp profile", "keeper.seccomp.json, a scaffold file cyfr backup holds, is not a regular file, so the snapshot cannot hold it; nothing was changed",
			func(s *updateScenario) { s.relink("keeper.seccomp.json") }},
		{"wit/", "wit, which holds scaffold files cyfr backup holds, is not a directory, so the snapshot cannot hold them; nothing was changed",
			func(s *updateScenario) { s.relink("wit") }},
		{"a directory inside wit/", "wit/cyfr, a scaffold file cyfr backup holds, is not a regular file, so the snapshot cannot hold it; nothing was changed",
			func(s *updateScenario) { s.relink("wit/cyfr") }},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.backupScaffold()
			c.link(s)
			out, err := s.backup()
			if err == nil || err.Error() != c.want {
				t.Fatalf("cyfr backup answered %v, want %q\n%s", err, c.want, out)
			}
			s.nothingStopped()
			s.noBackups()
			if s.hasCall("ENGINE hold") {
				t.Errorf("cyfr backup held the stack before its refusal:\n%s", strings.Join(s.log(), "\n"))
			}
		})
	}
}

// relink moves the project's rel aside and puts a link to it in its place.
func (s *updateScenario) relink(rel string) {
	s.t.Helper()
	p := filepath.Join(s.project, rel)
	if err := os.Rename(p, p+".real"); err != nil {
		s.t.Fatal(err)
	}
	if err := os.Symlink(filepath.Base(p)+".real", p); err != nil {
		s.t.Fatal(err)
	}
}

// A backup of the owner-profile stack starts again exactly the services
// that ran: with the builder running and its guard, a dependency of its
// under the same profile, stopped, the builder starts alone after the
// head's services and nothing it depends on starts.
func TestBackupStartsNoServiceTheBuildsDependOn(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.answer("ps.out", "locus-guard\ncyfrd\ncaddy\nlocus\nbuilder\n")
	if out, err := s.backup(); err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	want := append(started("backup"), s.buildsSelection()+"up -d --no-deps builder")
	if log := s.log(); len(log) < len(want) || !slices.Equal(log[len(log)-len(want):], want) {
		t.Errorf("the backup did not start the builder alone:\n%s", strings.Join(log, "\n"))
	}
}

// A backup whose stack started again and whose builder did not says so,
// naming the services and the command that starts them, never that 'cyfr
// up' starts the stack.
func TestBackupWhoseBuildsDoNotStartSaysWhatStartsThem(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.answer("up-no-deps.exit", "1")
	out, err := s.backup()
	said := "The snapshot is whole and the stack runs again, but builder, builder-guard did not start ("
	starts := "); 'docker compose --profile builds up -d builder builder-guard' starts them"
	if err == nil || !strings.HasPrefix(err.Error(), said) || !strings.HasSuffix(err.Error(), starts) || strings.Contains(err.Error(), "'cyfr up'") {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
}

// The next locked command after an update that died holding the
// owner-profile stack says, after what the recovery did, that the
// builder and its guard, which its start of .env's head does not start,
// are not started, and the command that starts them.
func TestTheNextCommandSaysAnInterruptedUpdatesBuildsAreNotStarted(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.engine.resume = []access.Receipt{{RequestID: "0123abcd", Op: "hold", Cause: "update", State: "completed", Outcome: "ok"}}
	var out bytes.Buffer
	if err := runAccessResume(context.Background(), &out); err != nil {
		t.Fatalf("cyfr access --resume answered %v\n%s", err, out.String())
	}
	want := "Recovered: CYFR was stopped by an interrupted cyfr update and has been started again (request 0123abcd).\n" +
		"These services are not started, since .env selects none of their profiles: builder, builder-guard; 'docker compose --profile builds up -d builder builder-guard' starts them.\n"
	if out.String() != want {
		t.Errorf("cyfr access --resume said\n%s\nwant\n%s", out.String(), want)
	}
}

// A recovery of an interrupted update whose start failed says 'cyfr up'
// starts CYFR once the cause is fixed, and which services of the stack's
// own that leaves stopped.
func TestTheNextCommandSaysAFailedRecoverysBuildsStayStopped(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.engine.resume = []access.Receipt{{RequestID: "0123abcd", Op: "hold", Cause: "update", State: "completed", Outcome: "failed", Payload: map[string]string{"reason": "cyfr did not become healthy"}}}
	var out bytes.Buffer
	recovered := "CYFR was stopped by an interrupted cyfr update and did not start again (request 0123abcd). cyfr did not become healthy. 'cyfr up' starts it once that is fixed."
	if err := runAccessResume(context.Background(), &out); err == nil || err.Error() != recovered {
		t.Fatalf("cyfr access --resume answered %v\n%s", err, out.String())
	}
	want := "Recovered: " + recovered + "\n" +
		"These services are not started, since .env selects none of their profiles: builder, builder-guard; 'docker compose --profile builds up -d builder builder-guard' starts them.\n"
	if out.String() != want {
		t.Errorf("cyfr access --resume said\n%s\nwant\n%s", out.String(), want)
	}
}

// A backup whose start again fails says 'cyfr up' starts the stack and,
// since that starts none of the services that ran beside it, which they
// are and what starts them.
func TestBackupWhoseStartFailsSaysTheBuildsStayStopped(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.engine.startErr = errors.New("cyfr did not become healthy")
	out, err := s.backup()
	said := "; 'cyfr up' starts it. These services are not started, since .env selects none of their profiles: builder, builder-guard; 'docker compose --profile builds up -d builder builder-guard' starts them."
	if err == nil || !strings.HasSuffix(err.Error(), said) {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
}

// A backup whose stop fails starts the stack again; when that start fails
// too, it says 'cyfr up' starts the stack and which services of its own
// that leaves stopped.
func TestBackupWhoseStopAndStartFailSaysTheBuildsStayStopped(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.answer("stop-cyfrd.exit", "1")
	s.engine.startErr = errors.New("cyfr did not become healthy")
	out, err := s.backup()
	said := "; 'cyfr up' starts it. These services are not started, since .env selects none of their profiles: builder, builder-guard; 'docker compose --profile builds up -d builder builder-guard' starts them."
	if err == nil || !strings.Contains(err.Error(), "\nThe stack did not start again (") || !strings.HasSuffix(err.Error(), said) {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
}

// A CYFR whose link never started has no volume, and one whose volume
// holds no region has no region: the snapshot holds none, a restore of it
// puts none back, and no run mounts a volume that is not there, which
// docker would make.
func TestBackupWithNoRegionHoldsNone(t *testing.T) {
	for name, prepare := range map[string]func(*updateScenario){
		"no volume": func(*updateScenario) {},
		"no region": func(s *updateScenario) { s.linkRegion("") },
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.backupScaffold()
			prepare(s)
			out, err := s.backup()
			if err != nil {
				t.Fatalf("cyfr backup answered %v\n%s", err, out)
			}
			dir := s.snapshotDir()
			if got := read(t, filepath.Join(dir, linkRegionPart)); got != "<absent>" {
				t.Errorf("the snapshot holds a region, %q", got)
			}
			snap, err := readSnapshot(dir)
			if err != nil || snap.parts[linkRegionPart] || snap.region != 0 {
				t.Errorf("cyfr restore reads the backup as %v (%v), want no region part", snap, err)
			}
			if !s.hasCall("volume ls -q --filter label=com.docker.compose.project=" + access.ProjectName(s.project) + " --filter label=com.docker.compose.volume=" + linkStateVolume) {
				t.Errorf("the backup did not ask docker for the link's volume:\n%s", strings.Join(s.log(), "\n"))
			}
			mounted := slices.ContainsFunc(s.log(), func(line string) bool { return strings.Contains(line, "type=volume") })
			if mounted != (name == "no region") {
				t.Errorf("a run mounted a volume: %v:\n%s", mounted, strings.Join(s.log(), "\n"))
			}
		})
	}
}

// A region the link service would not start on never fails a backup: the
// snapshot is whole without the part, the command says in one line that
// the file does not read, that the link service will not start until it
// is removed and that this snapshot restores no region, and a restore
// takes the snapshot.
func TestBackupLeavesOutARegionThatDoesNotRead(t *testing.T) {
	for name, content := range map[string]string{"no number": "eu\n", "zero": "0\n", "padded": "07\n", "two lines": "7\n7\n"} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.backupScaffold()
			s.linkRegion(content)
			out, err := s.backup()
			if err != nil {
				t.Fatalf("cyfr backup answered %v\n%s", err, out)
			}
			if want := link.RegionFile + ", where the link keeps its relay region, does not read as a region's number: the link service will not start until it is removed, and this snapshot restores no region.\n"; !strings.Contains(out, want) {
				t.Errorf("cyfr backup's output lacks %q:\n%s", want, out)
			}
			dir := s.snapshotDir()
			if got := read(t, filepath.Join(dir, linkRegionPart)); got != "<absent>" {
				t.Errorf("the snapshot holds the region that does not read, %q", got)
			}
			snap, err := readSnapshot(dir)
			if err != nil || snap.parts[linkRegionPart] || snap.region != 0 {
				t.Errorf("cyfr restore reads the backup as %v (%v), want a whole snapshot with no region part", snap, err)
			}
			if !strings.Contains(out, "The stack runs again.\n") {
				t.Errorf("the stack was not started again:\n%s", out)
			}
		})
	}
}

// A snapshot copies Caddyfile, .env.locus and docker-compose.override.yml when
// they exist, leaves them out when absent, refuses a non-regular file before
// stopping anything, puts them back on restore with their modes, and rolls
// docker-compose.override.yml back on a refused restore.
func TestBackupAndRestoreKeepOperatorFiles(t *testing.T) {
	const (
		caddySnap    = "# snapshot caddy\n"
		locusSnap    = "LOCUS_API_KEY=secret-from-snapshot\n"
		overrideSnap = "services:\n  cyfrd:\n    labels:\n      cyfr.snap: '1'\n"
		overrideLive = "services:\n  cyfrd:\n    labels:\n      cyfr.live: '1'\n"
	)
	t.Run("present, restored onto a fresh folder", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
			s.edit("Caddyfile", caddySnap)
			s.edit(".env.locus", locusSnap)
			s.edit("docker-compose.override.yml", overrideSnap)
		})
		for _, name := range []string{"Caddyfile", ".env.locus", "docker-compose.override.yml"} {
			info, err := os.Stat(filepath.Join(r.dir, name))
			if err != nil {
				t.Fatalf("snapshot lacks %s: %v", name, err)
			}
			if info.Mode().Perm() != 0o600 {
				t.Errorf("snapshot/%s mode = %o, want 0600", name, info.Mode().Perm())
			}
		}
		// Simulate restoring on a new machine where the operator files are absent or default.
		r.edit("Caddyfile", "# default caddy\n")
		r.lose(".env.locus")
		r.lose("docker-compose.override.yml")

		out, err := r.restore(false)
		if err != nil {
			t.Fatalf("restore: %v\n%s", err, out)
		}
		if got := read(t, filepath.Join(r.project, "Caddyfile")); got != caddySnap {
			t.Errorf("Caddyfile = %q, want %q", got, caddySnap)
		}
		if got := read(t, filepath.Join(r.project, ".env.locus")); got != locusSnap {
			t.Errorf(".env.locus = %q, want %q", got, locusSnap)
		}
		if got := read(t, filepath.Join(r.project, "docker-compose.override.yml")); got != overrideSnap {
			t.Errorf("docker-compose.override.yml = %q, want %q", got, overrideSnap)
		}
		if info, err := os.Stat(filepath.Join(r.project, "Caddyfile")); err != nil || info.Mode().Perm() != 0o644 {
			t.Errorf("restored Caddyfile mode = %v (%v), want 0644", info, err)
		}
		if info, err := os.Stat(filepath.Join(r.project, ".env.locus")); err != nil || info.Mode().Perm() != 0o600 {
			t.Errorf("restored .env.locus mode = %v (%v), want 0600", info, err)
		}
		if info, err := os.Stat(filepath.Join(r.project, "docker-compose.override.yml")); err != nil || info.Mode().Perm() != 0o600 {
			t.Errorf("restored docker-compose.override.yml mode = %v (%v), want 0600", info, err)
		}
	})

	t.Run("refused after publish rolls back docker-compose.override.yml", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
			s.edit("Caddyfile", caddySnap)
			s.edit(".env.locus", locusSnap)
			s.edit("docker-compose.override.yml", overrideSnap)
		})
		r.edit("Caddyfile", "# live caddy\n")
		r.edit(".env.locus", "LOCUS_API_KEY=live\n")
		r.edit("docker-compose.override.yml", overrideLive)
		r.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:12Z"}]}`+"\n")
		out, err := r.restore(false)
		if err == nil || !strings.Contains(err.Error(), "cyfr@other-host") {
			t.Fatalf("restore answered %v\n%s", err, out)
		}
		if got := read(t, filepath.Join(r.project, "docker-compose.override.yml")); got != overrideLive {
			t.Errorf("refused restore left docker-compose.override.yml = %q, want %q", got, overrideLive)
		}
		if got := read(t, filepath.Join(r.project, "Caddyfile")); got != "# live caddy\n" {
			t.Errorf("refused restore changed Caddyfile to %q", got)
		}
		if got := read(t, filepath.Join(r.project, ".env.locus")); got != "LOCUS_API_KEY=live\n" {
			t.Errorf("refused restore changed .env.locus to %q", got)
		}
	})

	t.Run("conflict with another override filename refuses before landing", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
			s.edit("docker-compose.override.yml", overrideSnap)
		})
		r.lose("docker-compose.override.yml")
		r.edit("compose.override.yml", overrideLive)
		out, err := r.restore(false)
		if err == nil || !strings.Contains(err.Error(), "compose.override.yml") || !strings.Contains(err.Error(), "nothing of the snapshot was put back") {
			t.Fatalf("restore answered %v\n%s", err, out)
		}
		if got := read(t, filepath.Join(r.project, "docker-compose.override.yml")); got != "<absent>" {
			t.Errorf("refused restore wrote docker-compose.override.yml: %q", got)
		}
	})

	t.Run("symlink operator file refused before stop", func(t *testing.T) {
		for _, name := range []string{"Caddyfile", ".env.locus", "docker-compose.override.yml"} {
			t.Run(name, func(t *testing.T) {
				s := newUpdateScenario(t, shippedCompose(t), nil)
				s.backupScaffold()
				outside := filepath.Join(t.TempDir(), "secret")
				if err := os.WriteFile(outside, []byte("outside\n"), 0o600); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(outside, filepath.Join(s.project, name)); err != nil {
					t.Fatal(err)
				}
				out, err := s.backup()
				if err == nil || !strings.Contains(err.Error(), name) || !strings.Contains(err.Error(), "nothing was changed") {
					t.Fatalf("cyfr backup with symlink %s answered %v\n%s", name, err, out)
				}
				s.nothingStopped()
				s.noBackups()
			})
		}
	})
}
