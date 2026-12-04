// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
)

// backup runs `cyfr backup` in the scenario's project, and fails if the
// lock is still held afterwards.
func (s *updateScenario) backup() (string, error) {
	s.t.Helper()
	var out bytes.Buffer
	err := runBackup(context.Background(), &out, &out)
	if holder := s.engine.held(); holder != "" {
		s.t.Errorf("the lock is still held, by %s", holder)
	}
	return out.String(), err
}

// sqliteDatabase is a database file as restore recognises SQLite's: its
// header first.
const sqliteDatabase = "SQLite format 3\x00 the scenario's database"

// backupScaffold gives the scenario a SQLite database restore recognises,
// managed scaffold files beside its own, and a person's own Aqua crew
// member, which is no managed file.
func (s *updateScenario) backupScaffold() {
	s.edit("data/cyfr.db", sqliteDatabase)
	s.edit("wit/cyfr/a.wit", "package cyfr:a;\n")
	s.edit("aqua/aqua.md", "# soul\n")
	s.edit("aqua/crew/mine.md", "# the person's own\n")
}

// at answers the index of the first log line starting with prefix, -1 when
// none does.
func at(log []string, prefix string) int {
	return slices.IndexFunc(log, func(line string) bool { return strings.HasPrefix(line, prefix) })
}

// A running CYFR is stopped as cyfr update stops it, snapshotted into
// backups/<timestamp>/ in the update's layout with the managed scaffold
// files it holds, snapshot.json last, which cyfr restore reads, and
// started again; no release is fetched and docker-compose.yml is not
// written.
func TestBackupTakesTheUpdatesSnapshotAndStartsTheStackAgain(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	out, err := s.backup()
	if err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	dir := s.snapshotDir()
	for name, content := range map[string]string{
		"database":                        sqliteDatabase,
		"database-wal":                    "sqlite-wal",
		".env":                            scenarioEnv,
		"storage/compendium/acme/c.wasm":  "reagent-bytes",
		"storage/blobs/x":                 "blob",
		"compose":                         string(s.compose),
		"scaffold/keeper.seccomp.json":    oldScaffold["keeper.seccomp.json"],
		"scaffold/configuration-guide.md": oldScaffold["configuration-guide.md"],
		"scaffold/wit/cyfr/a.wit":         "package cyfr:a;\n",
		"scaffold/aqua/aqua.md":           "# soul\n",
	} {
		path := filepath.Join(dir, name)
		info, statErr := os.Lstat(path)
		if data, err := os.ReadFile(path); err != nil || string(data) != content || statErr != nil || info.Mode().Perm() != 0600 {
			t.Errorf("%s holds %q (error %v), mode %v, want %q at 0600", name, data, err, info, content)
		}
	}
	if _, err := os.Lstat(filepath.Join(dir, "scaffold", "aqua", "crew", "mine.md")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("the snapshot holds the person's own crew member as a scaffold file (%v)", err)
	}
	var snapshot map[string]any
	data, err := os.ReadFile(filepath.Join(dir, "snapshot.json"))
	if err != nil || json.Unmarshal(data, &snapshot) != nil {
		t.Fatalf("snapshot.json: %s (error %v)", data, err)
	}
	want := map[string]any{
		"version":         "0.8.0",
		"taken_at":        "2026-10-16T12:00:00Z",
		"parts":           []any{"database", "database-wal", "storage", "scaffold", "keyring", ".env", "compose"},
		"storage_adapter": "local",
		"scaffold":        []any{"aqua/aqua.md", "configuration-guide.md", "keeper.seccomp.json", "wit/cyfr/a.wit"},
		"complete":        true,
	}
	if !reflect.DeepEqual(snapshot, want) {
		t.Errorf("snapshot.json is %v, want %v", snapshot, want)
	}
	if _, err := readSnapshot(dir); err != nil {
		t.Errorf("cyfr restore refuses the backup: %v", err)
	}

	log := s.log()
	stopped, read, started := at(log, profiles+"stop caddy"), at(log, profiles+"run --rm --no-deps -T cyfr bin/cyfr eval"), at(log, "ENGINE start backup")
	if stopped < 0 || read < stopped || started < read {
		t.Errorf("cyfr backup did not stop the stack, read its release offline and start it again, in that order:\n%s", strings.Join(log, "\n"))
	}
	if s.scaffold != 0 || s.hasCall("SCAFFOLD") {
		t.Error("cyfr backup fetched a release's scaffold")
	}
	s.composeUnchanged()
	for _, line := range []string{"stopped caddy in ", "stopped cyfr in ", "The snapshot of release 0.8.0 is in " + dir + "; 'cyfr restore " + dir + "' puts it back.\n", "The stack runs again.\n"} {
		if !strings.Contains(out, line) {
			t.Errorf("cyfr backup's output lacks %q:\n%s", line, out)
		}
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

// A directory without docker-compose.yml is refused before the lock, with
// nothing run.
func TestBackupRefusesADirectoryWithoutCYFR(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	if err := os.Remove(filepath.Join(s.project, "docker-compose.yml")); err != nil {
		t.Fatal(err)
	}
	_, err := s.backup()
	if err == nil || err.Error() != "There is no CYFR in this directory to back up, so nothing was done: it holds no docker-compose.yml. Run 'cyfr backup' in CYFR's directory" {
		t.Fatalf("cyfr backup answered %v", err)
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
// and so does a directory managed files lie under (wit/, a shipped
// scroll's) that is a link or a file, its link not
// followed: a backup holds every managed file present or is not made.
func TestBackupRefusesALinkWhereAManagedFileIs(t *testing.T) {
	for _, c := range []struct {
		name, want string
		link       func(s *updateScenario)
	}{
		{"the seccomp profile", "keeper.seccomp.json, a scaffold file cyfr backup holds, is not a regular file, so the snapshot cannot hold it; nothing was changed",
			func(s *updateScenario) { s.relink("keeper.seccomp.json") }},
		{"a managed Aqua file", "aqua/aqua.md, a scaffold file cyfr backup holds, is not a regular file, so the snapshot cannot hold it; nothing was changed",
			func(s *updateScenario) { s.relink("aqua/aqua.md") }},
		{"wit/", "wit, which holds scaffold files cyfr backup holds, is not a directory, so the snapshot cannot hold them; nothing was changed",
			func(s *updateScenario) { s.relink("wit") }},
		{"a directory inside wit/", "wit/cyfr, a scaffold file cyfr backup holds, is not a regular file, so the snapshot cannot hold it; nothing was changed",
			func(s *updateScenario) { s.relink("wit/cyfr") }},
		{"CYFR's own pack's directory", "aqua/scrolls/cyfr, which holds scaffold files cyfr backup holds, is not a directory, so the snapshot cannot hold them; nothing was changed",
			func(s *updateScenario) {
				s.edit("aqua/scrolls/cyfr/skills/builder/SKILL.md", "# the shipped builder\n")
				s.relink("aqua/scrolls/cyfr")
			}},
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

// The refusals the backup shares with cyfr update name the command that
// meets them.
func TestSharedRefusalsNameTheirCommand(t *testing.T) {
	for _, command := range []string{"update", "backup"} {
		run := func(s *updateScenario) (string, error) {
			if command == "backup" {
				return s.backup()
			}
			return s.run(context.Background())
		}
		t.Run(command, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.setService("volumes_from", []string{"service:other"})
			want := "the cyfr service mounts the volumes of service:other (volumes_from), which cyfr " + command + " cannot place, so it cannot snapshot the storage root; nothing was changed"
			if out, err := run(s); err == nil || err.Error() != want {
				t.Errorf("volumes_from answered %v, want %q\n%s", err, want, out)
			}
			s.nothingStopped()

			s = newUpdateScenario(t, shippedCompose(t), map[string]string{restoreBarrier: "/p/backups/20261016T120000Z"})
			want = "A cyfr restore of /p/backups/20261016T120000Z has not finished (" + restoreBarrier + " is set in .env), so CYFR may hold the snapshot's data undeclared; run 'cyfr restore /p/backups/20261016T120000Z' again before cyfr " + command + "; nothing was changed"
			if out, err := run(s); err == nil || err.Error() != want {
				t.Errorf("an undeclared restore answered %v, want %q\n%s", err, want, out)
			}
			s.nothingStopped()
		})
	}
}

// A backup's snapshot.json carries the release the stack's image answers
// whole, a pre-release suffix included, for every version a release may
// carry (release_manifest.json's accepted versions); its closing line names
// it, and cyfr restore reads the snapshot.
func TestBackupKeepsTheReleaseVersionWhole(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "fixtures", "release_manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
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

// A backup of the owner-profile stack starts again exactly the services
// that ran: with the builder running and its guard, a dependency of its
// under the same profile, stopped, the builder starts alone after the
// head's services and nothing it depends on starts.
func TestBackupStartsNoServiceTheBuildsDependOn(t *testing.T) {
	s := newOwnerProfileScenario(t)
	s.withProfiles(ownerProfiles)
	s.answer("ps.out", "locus-guard\ncyfr\ncaddy\nlocus\nbuilder\n")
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
	s.answer("stop-cyfr.exit", "1")
	s.engine.startErr = errors.New("cyfr did not become healthy")
	out, err := s.backup()
	said := "; 'cyfr up' starts it. These services are not started, since .env selects none of their profiles: builder, builder-guard; 'docker compose --profile builds up -d builder builder-guard' starts them."
	if err == nil || !strings.Contains(err.Error(), "\nThe stack did not start again (") || !strings.HasSuffix(err.Error(), said) {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
}

// regionMount is the link service's volume as a read through the stack
// mounts it: read only, where the link service keeps its region.
func (s *updateScenario) regionMount() string {
	return "--mount type=volume,source=" + filepath.Base(s.linkVolume()) + ",target=" + filepath.Dir(link.RegionFile) + ",readonly"
}

// A snapshot holds the relay region the link service keeps, read through
// the stack from the volume that service alone mounts, mounted read only:
// the part link-region, after the storage, which cyfr restore reads as the
// link service reads its own.
func TestBackupHoldsTheLinksRegion(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	s.linkRegion("7\n")
	out, err := s.backup()
	if err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	dir := s.snapshotDir()
	file := filepath.Join(dir, linkRegionPart)
	if info, err := os.Lstat(file); err != nil || info.Mode().Perm() != 0600 || read(t, file) != "7\n" {
		t.Errorf("%s holds %q (%v, %v), want the region's file at 0600", linkRegionPart, read(t, file), info, err)
	}
	var manifest snapshotManifest
	if err := json.Unmarshal([]byte(read(t, filepath.Join(dir, "snapshot.json"))), &manifest); err != nil {
		t.Fatal(err)
	}
	if want := []string{"database", "database-wal", "storage", linkRegionPart, "scaffold", "keyring", ".env", "compose"}; !slices.Equal(manifest.Parts, want) {
		t.Errorf("snapshot.json lists %v, want %v", manifest.Parts, want)
	}
	if snap, err := readSnapshot(dir); err != nil || snap.region != 7 {
		t.Errorf("cyfr restore reads the backup's region as %v (%v), want 7", snap, err)
	}
	reads := slices.DeleteFunc(s.stackReads(), func(line string) bool { return !strings.Contains(line, "type=volume") })
	if len(reads) != 1 || !strings.Contains(reads[0], s.regionMount()+" "+stackImage+" -C / -cf - -- var/lib/cyfr-link") || !strings.Contains(reads[0], "--entrypoint tar") || !strings.Contains(reads[0], "--cap-add DAC_READ_SEARCH") {
		t.Errorf("the region was read through the stack by %q, want one read of the volume, read only:\n%s", reads, strings.Join(s.log(), "\n"))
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

// folderOf is every entry under dir by its path there: a file's bytes, a
// link as "-> " and its target, a directory empty; nil where dir is not
// there.
func folderOf(t *testing.T, dir string) map[string]string {
	t.Helper()
	if _, err := os.Lstat(dir); errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	got := map[string]string{}
	err := filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil || p == dir {
			return err
		}
		rel, _ := filepath.Rel(dir, p)
		switch {
		case d.IsDir():
			got[filepath.ToSlash(rel)] = ""
		case d.Type()&fs.ModeSymlink != 0:
			link, _ := os.Readlink(p)
			got[filepath.ToSlash(rel)] = "-> " + link
		default:
			data, _ := os.ReadFile(p)
			got[filepath.ToSlash(rel)] = string(data)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return got
}

// hostState is a host's state as the server keeps it under data/host:
// the controller's generation and an athanor's ledger entry.
var hostState = map[string]string{
	"controller.generation":  "7\n",
	"controller":             "",
	"controller/athanors":    "",
	"controller/athanors/a1": "ledger entry",
}

// On S3 storage, where the snapshot holds no storage root, the host's
// state is a part of its own, host, beside the folders programs keep: the
// folder as it stands, read through the stack, or an empty part where the
// folder is not there; cyfr restore reads the snapshot.
func TestBackupOnS3HoldsTheHostsState(t *testing.T) {
	for _, c := range []struct {
		name  string
		state map[string]string
	}{
		{"as it stands", hostState},
		{"not there", map[string]string{}},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"})
			s.backupScaffold()
			keptFile(t, s.addLocus(), signIn, "token-of-the-program")
			for rel, content := range c.state {
				if content != "" {
					s.edit(filepath.Join("data", "host", rel), content)
				}
			}
			out, err := s.backup()
			if err != nil {
				t.Fatalf("cyfr backup answered %v\n%s", err, out)
			}
			dir := s.snapshotDir()
			if got := folderOf(t, filepath.Join(dir, hostPart)); !maps.Equal(got, c.state) {
				t.Errorf("the snapshot's host part holds %q, want %q", got, c.state)
			}
			snap, err := readSnapshot(dir)
			if err != nil {
				t.Fatalf("cyfr restore refuses the backup: %v", err)
			}
			if want := []string{"database", "database-wal", hostPart, "homes", "scaffold", "keyring", ".env", "compose"}; !slices.Equal(snap.manifest.Parts, want) {
				t.Errorf("snapshot.json lists %v, want %v", snap.manifest.Parts, want)
			}
		})
	}
}

// The host's state on S3 storage is read through the stack from the bind
// the service keeps it on, so one on no bind is refused before anything
// stops, as a storage root on none is.
func TestBackupOnS3RefusesAHostsStateOnNoBind(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3", "CYFR_DATA_PATH": "/srv/cyfr", "CYFR_DATABASE_PATH": "/app/data/cyfr.db"})
	s.backupScaffold()
	out, err := s.backup()
	if err == nil || !strings.Contains(err.Error(), "The host's state /srv/cyfr/host is on no bind mount of the cyfr service, so cyfr backup cannot snapshot it; nothing was changed") {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	s.nothingStopped()
	s.noBackups()
}

// hostingData is a hosting machine's storage root (CYFR_ENTERPRISE=on):
// the host's state with the index, and two CYFRs under cyfrs/<id>/, each
// its database, with whatever -wal and -shm lie beside it, its storage and
// its secrets, the keyring among them.
var hostingData = map[string]string{
	"host/index.db":                               sqliteDatabase + " the index",
	"host/controller.generation":                  "7\n",
	"cyfrs/aaaaaaaaaaaaaaaa/cyfr.db":              sqliteDatabase + " of A",
	"cyfrs/aaaaaaaaaaaaaaaa/cyfr.db-wal":          "the log of A",
	"cyfrs/aaaaaaaaaaaaaaaa/cyfr.db-shm":          "the index of A's log",
	"cyfrs/aaaaaaaaaaaaaaaa/storage/blobs/x":      "a blob of A",
	"cyfrs/aaaaaaaaaaaaaaaa/secrets/keyring.json": `{"primary":"k","keys":{"k":"keyring-of-A"}}`,
	"cyfrs/aaaaaaaaaaaaaaaa/secrets/setup_token":  "setup-token-of-A",
	"cyfrs/bbbbbbbbbbbbbbbb/cyfr.db":              sqliteDatabase + " of B",
	"cyfrs/bbbbbbbbbbbbbbbb/storage/blobs/y":      "a blob of B",
	"cyfrs/bbbbbbbbbbbbbbbb/secrets/keyring.json": `{"primary":"k","keys":{"k":"keyring-of-B"}}`,
}

// hostingSecrets are hostingData's secrets folders.
var hostingSecrets = []string{"cyfrs/aaaaaaaaaaaaaaaa/secrets", "cyfrs/bbbbbbbbbbbbbbbb/secrets"}

// newHostingScenario is a scenario of a hosting machine: .env and the cyfr
// service set CYFR_ENTERPRISE=on, the service is given no keyring and no
// CYFR's id, and its storage root under data/ holds hostingData and no
// database of its own, each secrets folder 0700 and its files 0600; env
// is set on the service beside it.
func newHostingScenario(t *testing.T, env map[string]string) *updateScenario {
	t.Helper()
	s := newUpdateScenario(t, shippedCompose(t), env)
	s.editCyfr(func(cyfr map[string]any) {
		environment := cyfr["environment"].(map[string]any)
		delete(environment, keyringVar)
		delete(environment, instanceIDVar)
		environment[release.EnterpriseVar] = "on"
	})
	s.edit(".env", scenarioEnv+release.EnterpriseVar+"=on\n")
	s.edit("wit/cyfr/a.wit", "package cyfr:a;\n")
	for _, name := range []string{"cyfr.db", "cyfr.db-wal", "cyfr.db-shm"} {
		if err := os.Remove(filepath.Join(s.project, "data", name)); err != nil {
			t.Fatal(err)
		}
	}
	for rel, content := range hostingData {
		s.edit(filepath.Join("data", rel), content)
	}
	hostingModes(t, filepath.Join(s.project, "data"), 0700, 0600)
	return s
}

// hostingModes sets each of hostingSecrets under root to dir and the
// files in it to file.
func hostingModes(t *testing.T, root string, dir, file os.FileMode) {
	t.Helper()
	for _, secrets := range hostingSecrets {
		entries, err := os.ReadDir(filepath.Join(root, secrets))
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range entries {
			if err := os.Chmod(filepath.Join(root, secrets, e.Name()), file); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.Chmod(filepath.Join(root, secrets), dir); err != nil {
			t.Fatal(err)
		}
	}
}

// under answers the entries of folder (folderOf) under prefix, by their
// path below it.
func under(folder map[string]string, prefix string) map[string]string {
	got := map[string]string{}
	for rel, content := range folder {
		if rest, ok := strings.CutPrefix(rel, prefix+"/"); ok {
			got[rest] = content
		}
	}
	return got
}

// A hosting machine's backup holds every CYFR and the host's state, and no
// database or keyring of its own: on local storage the storage root whole,
// each CYFR's database with its -wal and -shm, its storage and its
// secrets together; on S3 storage the host's state and the CYFRs' folder
// as parts of their own. Nothing places, reads or copies one CYFR's
// database alone, and cyfr restore reads the snapshot as a hosting
// machine's.
func TestBackupOfAHostingMachineHoldsEveryCYFRAndTheHostsState(t *testing.T) {
	for _, c := range []struct {
		storage string
		parts   []string
		cyfrs   string
		host    string
	}{
		{"local", []string{"storage", "scaffold", ".env", "compose"}, "storage/cyfrs", "storage/host"},
		{"s3", []string{hostPart, cyfrsPart, "scaffold", ".env", "compose"}, cyfrsPart, hostPart},
	} {
		t.Run(c.storage, func(t *testing.T) {
			s := newHostingScenario(t, map[string]string{"CYFR_STORAGE": c.storage})
			out, err := s.backup()
			if err != nil {
				t.Fatalf("cyfr backup answered %v\n%s", err, out)
			}
			dir := s.snapshotDir()
			snap, err := readSnapshot(dir)
			if err != nil {
				t.Fatalf("cyfr restore refuses the backup: %v", err)
			}
			if !snap.enterprise || !slices.Equal(snap.manifest.Parts, c.parts) {
				t.Errorf("snapshot.json lists %v (a hosting machine's: %v), want %v", snap.manifest.Parts, snap.enterprise, c.parts)
			}
			taken := folderOf(t, dir)
			for rel, content := range hostingData {
				where, rest, _ := strings.Cut(rel, "/")
				part := map[string]string{"cyfrs": c.cyfrs, "host": c.host}[where]
				if got := under(taken, part)[rest]; got != content {
					t.Errorf("the snapshot's %s/%s holds %q, want %q", part, rest, got, content)
				}
			}
			for _, part := range []string{"database", "database-wal", "keyring"} {
				if _, there := taken[part]; there {
					t.Errorf("the snapshot holds %s, which a hosting machine has none of", part)
				}
			}
			for _, line := range s.log() {
				if strings.Contains(line, "cyfr.db") {
					t.Errorf("a CYFR's database was read on its own: docker %s", line)
				}
			}
			for _, secret := range []string{"keyring-of-A", "setup-token-of-A"} {
				if strings.Contains(out, secret) || strings.Contains(strings.Join(s.log(), "\n"), secret) {
					t.Errorf("a secret reached the output or a docker argv")
				}
			}
		})
	}
}

// A hosting machine one of whose CYFRs' secrets do not read refuses its
// backup before anything is snapshotted, in the release's own words.
// The machine's kind is .env's alone: a hosting .env whose cyfr service
// is not given the setting is backed up as a hosting machine, its CYFRs'
// and host's parts taken and no database of its own looked for.
func TestBackupReadsTheMachinesKindFromEnvAlone(t *testing.T) {
	s := newHostingScenario(t, map[string]string{"CYFR_STORAGE": "s3"})
	s.editCyfr(func(cyfr map[string]any) { delete(cyfr["environment"].(map[string]any), release.EnterpriseVar) })
	out, err := s.backup()
	if err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	snap, err := readSnapshot(s.snapshotDir())
	if err != nil || !snap.enterprise || !slices.Contains(snap.manifest.Parts, cyfrsPart) {
		t.Errorf("the backup of a hosting .env is read as %+v (%v), want a hosting machine's with its %s part", snap.manifest.Parts, err, cyfrsPart)
	}
}

func TestBackupOfAHostingMachineSaysTheReleasesRefusal(t *testing.T) {
	s := newHostingScenario(t, nil)
	said := "The hosted CYFR bbbbbbbbbbbbbbbb's secrets at /app/data/cyfrs/bbbbbbbbbbbbbbbb/secrets do not read (keyring: x), so this machine's CYFRs cannot be listed for a backup, an update or a restore; nothing was changed. Put that folder back from a backup, or remove the CYFR with Enterprise.Hosting.Operator.remove(\"bbbbbbbbbbbbbbbb\") while the stack runs, then run this again."
	s.answer("eval.out", "")
	s.answer("eval.err", "** (RuntimeError) "+said+"\n")
	s.answer("eval.exit", "1")
	out, err := s.backup()
	if err == nil || !strings.Contains(err.Error(), said) {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
}

// A hosting machine's backup, as an ordinary one's, refuses while a server
// outside the stack holds any CYFR's file, naming that CYFR, and takes no
// snapshot.
func TestBackupOfAHostingMachineRefusesALiveHolderNamingItsCYFR(t *testing.T) {
	s := newHostingScenario(t, nil)
	s.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"bbbbbbbbbbbbbbbb","node":"cyfr@elsewhere","owner":"o9","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
	out, err := s.backup()
	if err == nil || !strings.Contains(err.Error(), "A slot is still live") || !strings.Contains(err.Error(), "CYFR bbbbbbbbbbbbbbbb (held by cyfr@elsewhere, release 0.8.0)") {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	if _, err := os.Lstat(filepath.Join(s.snapshotDir(), "snapshot.json")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("a snapshot was taken (%v)", err)
	}
}
