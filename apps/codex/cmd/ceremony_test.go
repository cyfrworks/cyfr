// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"archive/tar"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// inOrder fails unless the log holds a line with each of steps in it, each
// after the one before.
func inOrder(t *testing.T, log []string, steps ...string) {
	t.Helper()
	from := 0
	for _, step := range steps {
		i := slices.IndexFunc(log[from:], func(line string) bool { return strings.Contains(line, step) })
		if i < 0 {
			t.Fatalf("no %q after line %d of\n%s", step, from, strings.Join(log, "\n"))
		}
		from += i + 1
	}
}

// The parts of the scenarios' home that a snapshot holds: its own folder and
// its teller's, whole.
var (
	homeFiles   = map[string]string{"home.db": sqliteBytes, "home.db-wal": "sqlite-wal", "home.json": scenarioDescription, "blobs": "", "blobs/ab": "", "blobs/ab/x": "blob", "current": "-> blobs/ab"}
	tellerFiles = map[string]string{"keyring.json": scenarioRing, "floor": scenarioFloor, "policy.json": `{"private_hosts":[],"certificate_roots":[]}`}
)

// `cyfr update` asks which schema the CYFR has before it takes the lock, pulls
// every image and asks who holds the home before it stops anything, stops
// whoever is in front of CYFR, then CYFR, then the teller it asks while it
// closes, asks once more with nobody serving, takes the snapshot, and starts
// the new release last.
func TestAnUpdateSnapshotsAStoppedHomeBeforeItSwitches(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	s.edit(databaseAt, sqliteBytes)
	s.answer("ps.out", "locus-guard\ncyfrd\ncaddy\nteller\nlocus\n")
	out, err := s.run(context.Background())
	if err != nil {
		t.Fatalf("cyfr update answered %v\n%s", err, out)
	}
	inOrder(t, s.log(),
		"exec c0ffee /usr/local/bin/cyfrd admin schema", "ENGINE lock update", "pull ghcr.io/cyfrworks/cyfr@"+digestCyfr, "pull ghcr.io/cyfrworks/cyfr-locus@"+digestLocus,
		"exec -T cyfrd /usr/local/bin/cyfrd "+testRoster, "ENGINE hold update", "ENGINE close-serve",
		"stop caddy", "stop cyfrd", "stop teller", "stop locus", "stop locus-guard",
		"run --rm --no-deps -T cyfrd "+testLive, "-cf - -- srv/cyfr/home", "-cf - -- srv/cyfr/teller", "SCAFFOLD WRITE", "ENGINE start update")
	if got := folderOf(t, filepath.Join(s.snapshotDir(), "home")); !maps.Equal(got, homeFiles) {
		t.Errorf("the backup's home holds %q, want %q", got, homeFiles)
	}
	if got := folderOf(t, filepath.Join(s.snapshotDir(), "teller")); !maps.Equal(got, tellerFiles) {
		t.Errorf("the backup's teller folder holds %q, want %q", got, tellerFiles)
	}
	if got := read(t, "docker-compose.yml"); got != string(switched(shippedCompose(t))) {
		t.Errorf("docker-compose.yml is not the release's:\n%s", got)
	}
	if !strings.Contains(out, "Updated the release's files in wit/.\n") {
		t.Errorf("the update does not say which files it wrote:\n%s", out)
	}
}

// A CYFR of another schema is refused before anything is locked, pulled,
// stopped or written; so is a home that another server holds, whose stack is
// left running.
func TestAnUpdateStopsNothingItCouldNotFinish(t *testing.T) {
	t.Run("another schema", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.answer("schema.out", "CYFR_SCHEMA="+schemaOther+"\nCYFR_RELEASE=0.8.0\n")
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "Release 0.9.0 cannot use the database of your CYFR, so nothing was stopped or changed") {
			t.Fatalf("cyfr update answered %v\n%s", err, out)
		}
		s.nothingStopped()
		s.noBackups()
		s.composeUnchanged()
	})
	t.Run("two openings of the home", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.answer("rpc.out", `CYFR_ROSTER={"owners":["o1"],"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@abc","owner":"o1","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"},{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "cyfr@other-host") {
			t.Fatalf("cyfr update answered %v\n%s", err, out)
		}
		s.nothingStopped()
		s.noBackups()
		s.composeUnchanged()
	})
	t.Run("one that takes it once CYFR has stopped", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "cyfr@other-host") {
			t.Fatalf("cyfr update answered %v\n%s", err, out)
		}
		s.composeUnchanged()
		if !slices.Contains(s.log(), "ENGINE start update") {
			t.Errorf("the stack it stopped was not started again:\n%s", strings.Join(s.log(), "\n"))
		}
	})
}

// `cyfr backup` copies the home's folder and its teller's whole, says so in
// snapshot.json, and starts again what it stopped. The keyring is in the
// teller's part alone: .env, its copy and what is printed hold none of it.
func TestABackupHoldsTheTellersFolder(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(databaseAt, sqliteBytes)
	out, err := s.backup()
	if err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	dir := s.snapshotDir()
	var m snapshotManifest
	if err := json.Unmarshal([]byte(read(t, filepath.Join(dir, "snapshot.json"))), &m); err != nil {
		t.Fatal(err)
	}
	if want := []string{"home", "teller", "homes", "scaffold", ".env", "compose", "Caddyfile"}; !slices.Equal(m.Parts, want) || m.StorageAdapter != "local" {
		t.Errorf("the backup says it holds %v of a home on %s, want %v on local", m.Parts, m.StorageAdapter, want)
	}
	if got := folderOf(t, filepath.Join(dir, "teller")); !maps.Equal(got, tellerFiles) {
		t.Errorf("the backup's teller folder holds %q, want %q", got, tellerFiles)
	}
	for name, content := range folderOf(t, dir) {
		if strings.Contains(content, scenarioMaster) && name != "teller/keyring.json" {
			t.Errorf("the backup's %s holds the keyring", name)
		}
	}
	if strings.Contains(out, scenarioMaster) {
		t.Errorf("cyfr backup printed the keyring:\n%s", out)
	}
	inOrder(t, s.log(), "stop cyfrd", "-cf - -- srv/cyfr/teller", "ENGINE start backup")
}

// A home without its database, its teller's keyring or the folder either is
// in is refused before anything stops, naming what is not there: a snapshot of
// it would hold data nobody reads, or none.
func TestABackupRefusesAHomeThatWouldNotReadAgain(t *testing.T) {
	for lost, says := range map[string]string{
		databaseAt:                 "CYFR's database is missing or empty at data/home/home.db",
		"data/home/home.json":      "CYFR's description is missing or empty at data/home/home.json",
		"data/home":                "CYFR's database is missing or empty at data/home/home.db",
		"data/teller/keyring.json": "CYFR's keyring is missing or empty at data/teller/keyring.json",
		"data/teller/floor":        "CYFR's record of the keys' version is missing or empty at data/teller/floor",
		"data/teller":              "CYFR's record of the keys' version is missing or empty at data/teller/floor",
	} {
		t.Run(lost, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.lose(lost)
			out, err := s.backup()
			if err == nil || !strings.HasPrefix(err.Error(), says) || !strings.HasSuffix(err.Error(), "nothing was changed") {
				t.Fatalf("cyfr backup answered %v, want it to say %q\n%s", err, says, out)
			}
			s.nothingStopped()
			s.noBackups()
		})
	}
}

// What was copied is held to what a restore would hold it to before it is a
// snapshot, by cyfr backup and by the update alike: a home whose teller, or
// whose description, no restore would take back leaves no snapshot.json, the
// stack that was stopped for it runs again as it was, and nothing of the
// release in the update's place is written.
func TestNoSnapshotIsLeftThatARestoreWouldRefuse(t *testing.T) {
	spoiled := map[string]struct{ at, content, says string }{
		"a description that is none": {"data/home/home.json", "{", "its description of CYFR could not be read"},
		"another home's description": {"data/home/home.json", strings.Replace(scenarioDescription, "scenarioscenario", otherHome, 1), `its data is of the CYFR "` + otherHome + `"`},
		"a database that is none":    {databaseAt, "text", "the database is not a SQLite file"},
	}
	for name, c := range spoiledTellers {
		spoiled[name] = struct{ at, content, says string }{"data/teller/" + c.file, c.content, c.says}
	}
	for name, c := range spoiled {
		for command, takes := range map[string]func(s *updateScenario) (string, error){
			"backup": (*updateScenario).backup,
			"update": func(s *updateScenario) (string, error) { return s.run(context.Background()) },
		} {
			t.Run(command+", "+name, func(t *testing.T) {
				s := newUpdateScenario(t, shippedCompose(t), nil)
				s.lose(c.at)
				s.edit(c.at, c.content)
				out, err := takes(s)
				if err == nil || !strings.HasPrefix(err.Error(), "The backup failed: the copy could not be restored, because "+c.says) {
					t.Fatalf("cyfr %s answered %v, want it to say %q\n%s", command, err, c.says, out)
				}
				if _, err := os.Lstat(filepath.Join(s.snapshotDir(), "snapshot.json")); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("a snapshot is left (%v)", err)
				}
				if _, err := readSnapshot(s.snapshotDir()); err == nil {
					t.Error("what was copied reads as a snapshot")
				}
				if strings.Contains(out+err.Error(), scenarioMaster) {
					t.Errorf("cyfr %s printed the keyring", command)
				}
				inOrder(t, s.log(), "stop cyfrd", "-cf - -- srv/cyfr/teller", "ENGINE start "+command)
				if s.hasCall("SCAFFOLD WRITE") {
					t.Error("the update went on without a snapshot")
				}
				s.composeUnchanged()
			})
		}
	}
}

// writes are the archives the scenario's restore wrote through the stack, by
// the folder at the top of each.
func (r *restoreScenario) writes(t *testing.T) map[string][]*tar.Header {
	t.Helper()
	got := map[string][]*tar.Header{}
	for part, folder := range map[string]string{homePart: access.HomeFolder, tellerPart: access.TellerFolder} {
		f := ownedFolders[slices.IndexFunc(ownedFolders, func(o owned) bool { return o.part == part })]
		root, err := os.OpenRoot(filepath.Join(r.dir, part))
		if err != nil {
			t.Fatal(err)
		}
		defer root.Close()
		var archive bytes.Buffer
		if err := ownedArchive(&archive, root, f); err != nil {
			t.Fatal(err)
		}
		for tr := tar.NewReader(&archive); ; {
			h, err := tr.Next()
			if errors.Is(err, io.EOF) {
				break
			}
			if err != nil {
				t.Fatal(err)
			}
			got[folder] = append(got[folder], h)
		}
	}
	return got
}

// `cyfr restore` puts the home's folder and its teller's back whole, as they
// were when the snapshot was taken, and nothing written since stays; it lifts
// its own bar only once the home has taken the declaration, and starts CYFR
// after that.
func TestARestorePutsTheHomeAndItsKeysBack(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.edit(databaseAt, migratedDatabase)
	r.edit("data/home/home.db-shm", "since")
	r.edit("data/home/blobs/cd/y", "since")
	r.edit("data/teller/keyring.json", tellerRing("k2", scenarioMaster, 2))
	r.edit("data/teller/floor", strings.Replace(scenarioFloor, "7", "9", 1))
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	if got := folderOf(t, filepath.Join(r.project, "data", "home")); !maps.Equal(got, homeFiles) {
		t.Errorf("the home holds %q, want %q", got, homeFiles)
	}
	if got := folderOf(t, filepath.Join(r.project, "data", "teller")); !maps.Equal(got, tellerFiles) {
		t.Errorf("the teller's folder holds %q, want %q", got, tellerFiles)
	}
	if _, barred := restoreBarred(filepath.Join(r.project, ".env")); barred {
		t.Error("the declared restore stays barred")
	}
	inOrder(t, r.log(), "stop cyfrd", testOffline+testLive, "--entrypoint rm", "--entrypoint tar", testOffline+testMark, "ENGINE start restore")
	if !strings.Contains(out, "Restored ("+testDeclared+"). CYFR's "+restoreTakesAway+".\n") {
		t.Errorf("the restore does not say what it declared:\n%s", out)
	}
}

// Each folder goes back as its own user's alone: folders 0700, files 0600, and
// 0400 the keyring, as the teller has it, and the two that tell a program what
// it is started with, which that program takes in no other mode.
func TestARestoreGivesEachFolderToItsUser(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	for folder, headers := range r.writes(t) {
		uid, closed := 10001, []string{"home/home.json"}
		if folder == access.TellerFolder {
			uid, closed = 10002, []string{"teller/policy.json", "teller/keyring.json"}
		}
		if len(headers) < 4 {
			t.Errorf("the archive of %s holds %d entries", folder, len(headers))
		}
		for _, h := range headers {
			mode := int64(0o600)
			switch {
			case h.Typeflag == tar.TypeDir:
				mode = 0o700
			case h.Typeflag == tar.TypeSymlink:
				mode = 0o777
			case slices.Contains(closed, h.Name):
				mode = 0o400
			}
			if h.Uid != uid || h.Gid != 10001 || h.Mode != mode {
				t.Errorf("%s goes back as %d:%d %o, want %d:10001 %o", h.Name, h.Uid, h.Gid, h.Mode, uid, mode)
			}
		}
	}
}

// A snapshot that would not open again is refused before anything stops, and
// says what is wrong with it.
func TestARestoreRefusesASnapshotThatWouldNotOpen(t *testing.T) {
	remove := func(name string) func(t *testing.T, r *restoreScenario) {
		return func(t *testing.T, r *restoreScenario) {
			if err := os.RemoveAll(filepath.Join(r.dir, name)); err != nil {
				t.Fatal(err)
			}
		}
	}
	write := func(name, content string) func(t *testing.T, r *restoreScenario) {
		return func(t *testing.T, r *restoreScenario) {
			if err := os.RemoveAll(filepath.Join(r.dir, name)); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(r.dir, name), []byte(content), 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	manifest := func(change func(*snapshotManifest)) func(t *testing.T, r *restoreScenario) {
		return func(t *testing.T, r *restoreScenario) {
			var m snapshotManifest
			if err := json.Unmarshal([]byte(read(t, filepath.Join(r.dir, "snapshot.json"))), &m); err != nil {
				t.Fatal(err)
			}
			change(&m)
			data, err := json.Marshal(m)
			if err != nil {
				t.Fatal(err)
			}
			write("snapshot.json", string(data))(t, r)
		}
	}
	cases := map[string]struct {
		spoil func(t *testing.T, r *restoreScenario)
		says  string
	}{
		"another CYFR's home":        {write("home/home.json", `{"version":1,"home_id":"anotheranotheran"}`), `its data is of the CYFR "anotheranotheran", and its .env names the CYFR "scenarioscenario" (CYFR_INSTANCE_ID)`},
		"a description that is none": {write("home/home.json", "{"), "its description of CYFR could not be read"},
		"no database":                {remove("home/home.db"), "the database could not be read"},
		"a database that is none":    {write("home/home.db", "text"), "the database is not a SQLite file"},
		"no keyring":                 {remove("teller/keyring.json"), "its folder teller has no keyring.json, without which its credentials cannot be opened"},
		"no floor":                   {remove("teller/floor"), "its folder teller has no floor, without which its credentials cannot be opened"},
		"an empty floor":             {write("teller/floor", ""), "its folder teller has no floor"},
		"a list without the keys' part": {manifest(func(m *snapshotManifest) {
			m.Parts = slices.DeleteFunc(m.Parts, func(p string) bool { return p == "teller" })
		}), "snapshot.json does not list teller"},
		"a list without the kept part": {manifest(func(m *snapshotManifest) {
			m.Parts = slices.DeleteFunc(m.Parts, func(p string) bool { return p == "homes" })
		}), "snapshot.json does not list homes"},
		"a home that is not on the host": {manifest(func(m *snapshotManifest) { m.StorageAdapter = "s3" }), "snapshot.json says that the data is kept in s3"},
	}
	for name, c := range spoiledTellers {
		cases[name] = struct {
			spoil func(t *testing.T, r *restoreScenario)
			says  string
		}{write("teller/"+c.file, c.content), c.says}
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			r.edit(databaseAt, migratedDatabase)
			c.spoil(t, r)
			before := treeOf(t, filepath.Join(r.project, "data"))
			compose, env := read(t, "docker-compose.yml"), read(t, ".env")
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("cyfr restore answered %v, want it to say %q\n%s", err, c.says, out)
			}
			r.nothingStopped()
			r.configAsBefore(compose, env)
			if !maps.Equal(before, treeOf(t, filepath.Join(r.project, "data"))) {
				t.Error("the refused restore wrote into data/")
			}
		})
	}
}

// The configuration a snapshot's docker-compose.yml gives is one a restore can
// write: a stack with no image to write through, or whose CYFR would not take
// the bar, is refused with everything put back as it was.
func TestARestoreRefusesAStackItCannotWrite(t *testing.T) {
	for name, c := range map[string]struct {
		change func(r *restoreScenario)
		says   string
	}{
		"no image to write through": {func(r *restoreScenario) {
			r.editService("locus", func(locus map[string]any) { locus["image"] = "" })
		}, "no locus service with an image"},
		"a CYFR that takes no bar": {func(r *restoreScenario) { r.answer("config.nobar", "") },
			"the cyfrd service reads CYFR_RESTORE_INCOMPLETE neither from .cyfr/restore.env nor from .env"},
		"no teller": {func(r *restoreScenario) { r.editService("teller", nil) },
			"docker-compose.yml has no teller service"},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			c.change(r)
			compose, env := read(t, "docker-compose.yml"), read(t, ".env")
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("cyfr restore answered %v, want it to say %q\n%s", err, c.says, out)
			}
			r.stoppedUndeclared()
			r.configAsBefore(compose, env)
		})
	}
}

// editService changes the service name of the configuration compose answers,
// or takes it away with no change to make.
func (s *updateScenario) editService(name string, edit func(service map[string]any)) {
	s.t.Helper()
	var config map[string]any
	if err := json.Unmarshal([]byte(read(s.t, filepath.Join(s.fake, "config.out"))), &config); err != nil {
		s.t.Fatal(err)
	}
	services := config["services"].(map[string]any)
	if edit == nil {
		delete(services, name)
	} else {
		edit(services[name].(map[string]any))
	}
	raw, err := json.Marshal(config)
	if err != nil {
		s.t.Fatal(err)
	}
	s.answer("config.out", string(raw))
}

// A home that does not take the declaration stays barred, with the snapshot
// put back whole and the command that goes on; cyfrd's own words say why.
func TestARestoreThatIsNotDeclaredStaysBarred(t *testing.T) {
	for name, c := range map[string]struct {
		answer func(r *restoreScenario)
		says   string
	}{
		"cyfrd refuses": {func(r *restoreScenario) {
			r.answer("mark.out", "")
			r.answer("mark.err", "cyfrd: the home's keyring is older than its floor\n")
			r.answer("mark.exit", "1")
		}, "the home's keyring is older than its floor"},
		"cyfrd names no restore": {func(r *restoreScenario) { r.answer("mark.out", "CYFR_RESTORE_DECLARED=1\n") }, `gave an answer that cyfr does not understand (it reported "1" restored CYFRs, but printed 0)`},
		"cyfrd declares it for no home": {func(r *restoreScenario) { r.answer("mark.out", "CYFR_RESTORE_DECLARED=0\n") },
			"cyfrd admin restore-declare took the restore as of no CYFR, and it was for the one CYFR in the backup alone"},
		"cyfrd declares it for another home": {func(r *restoreScenario) {
			r.answer("mark.out", "CYFR_RESTORE_ID="+otherHome+":"+testRestored+"\nCYFR_RESTORE_DECLARED=1\n")
		}, "cyfrd admin restore-declare took the restore as " + testRestored + " in CYFR " + otherHome + ", and it was for the one CYFR in the backup alone"},
		"cyfrd declares it for another beside it": {func(r *restoreScenario) {
			r.answer("mark.out", "CYFR_RESTORE_ID=scenarioscenario:"+testRestored+"\nCYFR_RESTORE_ID="+otherHome+":"+testRestored+"\nCYFR_RESTORE_DECLARED=2\n")
		}, "and it was for the one CYFR in the backup alone"},
		"cyfrd declares none": {func(r *restoreScenario) { r.answer("mark.out", "CYFR_RESTORE_ID=scenarioscenario:"+testRestored+"\n") }, "CYFR_RESTORE_DECLARED="},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			r.edit(databaseAt, migratedDatabase)
			c.answer(r)
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("cyfr restore answered %v, want it to say %q\n%s", err, c.says, out)
			}
			if r.hasCall("ENGINE start") {
				t.Errorf("an undeclared restore started CYFR:\n%s", strings.Join(r.log(), "\n"))
			}
			if got := read(t, databaseAt); got != sqliteBytes {
				t.Errorf("the database is %q, want the backup's", got)
			}
			r.barred()
		})
	}
}

// A keyring in .env is refused wherever a start would read it: the teller
// alone reads CYFR's, from its own folder.
func TestAKeyringInEnvIsRefused(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(".env", scenarioEnv+access.KeyringVar+"={}\n")
	before := treeOf(t, filepath.Join(s.project, "data"))
	e, err := access.Open(".", marked(&tailnetDocker{}))
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := e.Lock("up")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	_, err = e.PlaceHome(t.Context())
	if err == nil || !strings.Contains(err.Error(), "CYFR_CRYPTO_KEYRING is set in .env, but CYFR's keys are never read from there: they are in data/teller") {
		t.Fatalf("the start answered %v", err)
	}
	if !maps.Equal(before, treeOf(t, filepath.Join(s.project, "data"))) {
		t.Error("the refused start wrote into data/")
	}
	if _, err := os.Lstat(filepath.Join("data", "run")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("the refused start made data/run (%v)", err)
	}
}
