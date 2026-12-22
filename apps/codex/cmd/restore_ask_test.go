// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// askedOf has cyfr restore meet a person at a terminal who types typed, or,
// with no terminal, a script, whose input nothing may read.
func askedOf(t *testing.T, terminal bool, typed io.Reader) {
	t.Helper()
	savedTerminal, savedInput := personAtTerminal, askInput
	t.Cleanup(func() { personAtTerminal, askInput = savedTerminal, savedInput })
	personAtTerminal = func() bool { return terminal }
	askInput = typed
}

// folderName is what cyfr restore asks a person to type.
func (r *restoreScenario) folderName() string { return filepath.Base(r.project) }

// held is what a restore replaces, as the project holds it.
func (r *restoreScenario) held() map[string]string {
	held := map[string]string{}
	for _, name := range []string{".env", "docker-compose.yml", "data/cyfr.db", "data/cyfr.db-wal", "data/compendium/acme/c.wasm"} {
		held[name] = read(r.t, filepath.Join(r.project, name))
	}
	return held
}

// asks is how often out holds the question.
func asks(out string) int { return strings.Count(out, "to go on: ") }

// At a terminal a restore says which snapshot it puts back, that what this
// CYFR holds is replaced and how to keep it, and asks for the name of
// CYFR's folder: anything else typed, or the end of the input, stops and
// changes nothing, and the name restores, asked once.
func TestRestoreAtATerminalReplacesOnlyOnTheNameTyped(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.edit(".env", editedEnv)
	r.edit("data/cyfr.db", migratedDatabase)
	before := r.held()
	for _, typed := range []string{"cyfrr\n", "yes\n", "\n", ""} {
		askedOf(t, true, strings.NewReader(typed))
		out, err := r.restore(true)
		if want := `Nothing was changed: "` + strings.TrimSpace(typed) + `" is not ` + r.folderName() + "."; err == nil || err.Error() != want {
			t.Fatalf("%q typed: the restore answered %v, want %q\n%s", typed, err, want, out)
		}
		for _, want := range []string{
			"This puts back the snapshot of release 0.8.0 taken at ", "(" + r.dir + ").\n",
			"It replaces everything this CYFR holds now: work made since that snapshot is gone.\n",
			"To keep what it holds now, stop here and run cyfr backup first.\n",
			"  Type " + r.folderName() + ", the name of CYFR's folder, to go on: ",
		} {
			if !strings.Contains(out, want) {
				t.Errorf("%q typed: the question does not say %q:\n%s", typed, want, out)
			}
		}
		if calls := r.dockerLog(); calls != nil {
			t.Errorf("%q typed: docker ran:\n%s", typed, strings.Join(calls, "\n"))
		}
		if slices.Contains(r.log(), "ENGINE resume") {
			t.Errorf("%q typed: recovery ran before the answer", typed)
		}
		for name, data := range before {
			if got := read(t, filepath.Join(r.project, name)); got != data {
				t.Errorf("%q typed: %s was changed", typed, name)
			}
		}
	}

	askedOf(t, true, strings.NewReader(r.folderName()+"\n"))
	out, err := r.restore(true)
	if err != nil || asks(out) != 1 || !strings.Contains(out, "Declared restore "+testRestored) {
		t.Fatalf("the name typed: %v, asked %d times:\n%s", err, asks(out), out)
	}
	if got := read(t, filepath.Join(r.project, "data/cyfr.db")); got != sqliteBytes {
		t.Errorf("the name typed: the database is %q", got)
	}
	// The snapshot's time reads one way from the question to the end.
	var m snapshotManifest
	if err := json.Unmarshal([]byte(read(t, filepath.Join(r.dir, "snapshot.json"))), &m); err != nil {
		t.Fatal(err)
	}
	at, err := time.Parse(time.RFC3339, m.TakenAt)
	if err != nil {
		t.Fatal(err)
	}
	for _, opening := range []string{"This puts back", "Restoring", "\nRestored"} {
		if want := opening + " the snapshot of release 0.8.0 taken at " + localTime(at); !strings.Contains(out, want) {
			t.Errorf("the restore does not say %q:\n%s", want, out)
		}
	}
}

// A hosting machine's restore replaces every CYFR it serves, and says so.
func TestRestoreOfAHostingMachineAsksForEveryCYFR(t *testing.T) {
	r := newHostingRestore(t, nil)
	askedOf(t, true, strings.NewReader("no\n"))
	out, err := r.restore(true)
	if err == nil || !strings.HasPrefix(err.Error(), `Nothing was changed: "no" is not `) ||
		!strings.Contains(out, "It replaces everything each CYFR on this machine holds now: work made since that snapshot is gone.\n") {
		t.Errorf("the restore answered %v:\n%s", err, out)
	}
}

// A script, which has no terminal, is asked nothing and restores as it is
// told.
func TestRestoreWithNoTerminalIsUnasked(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	askedOf(t, false, noInput{t})
	out, err := r.restore(true)
	if err != nil || strings.Contains(out, "to go on") || strings.Contains(out, "It replaces everything") {
		t.Errorf("the restore answered %v:\n%s", err, out)
	}
}

// A database in the folder beside CYFR's, which the compose file mounts, is
// this CYFR's work: the restore asks before it replaces it.
func TestRestoreOverADatabaseBesideTheFolderAsks(t *testing.T) {
	compose := strings.Replace(string(shippedCompose(t)), "      - ./data:/app/data\n", "      - ../data:/app/data\n", 1)
	var db string
	r := newRestoreScenario(t, []byte(compose), nil, func(s *updateScenario) {
		beside := filepath.Join(filepath.Dir(s.project), "data")
		if err := os.Rename(filepath.Join(s.project, "data"), beside); err != nil {
			t.Fatal(err)
		}
		db = filepath.Join(beside, "cyfr.db")
		s.editCyfr(func(c map[string]any) { c["volumes"].([]any)[0].(map[string]any)["source"] = beside })
		s.answer("eval.db", db)
	})
	if err := os.WriteFile(db, []byte(migratedDatabase), 0o600); err != nil {
		t.Fatal(err)
	}
	askedOf(t, true, strings.NewReader("no\n"))
	if out, err := r.restore(true); err == nil || asks(out) != 1 || read(t, db) != migratedDatabase {
		t.Errorf("the restore answered %v, asked %d times, the database %q:\n%s", err, asks(out), read(t, db), out)
	}
}

// While .env names an unfinished restore, this snapshot's or another's, the
// restore asks like any other, though CYFR runs and the line was written by
// hand. It says that it goes on with its own, and never to run the backup
// that is refused until a restore is declared.
func TestRestoreUnderAnUnfinishedOneAsksToo(t *testing.T) {
	for _, own := range []bool{true, false} {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		r.engine.status.Containers = []access.Container{{Service: "cyfr", Name: "cyfr", State: "running"}}
		r.edit("data/cyfr.db", migratedDatabase)
		bar := r.dir
		if !own {
			bar = filepath.Join(r.project, "backups", "20200101T000000Z")
		}
		r.edit(".env", string(r.live)+"\n"+restoreBarrier+"="+bar+"\n")
		askedOf(t, true, strings.NewReader("no\n"))
		out, err := r.restore(true)
		if err == nil || asks(out) != 1 || read(t, "data/cyfr.db") != migratedDatabase {
			t.Errorf("its own %t: the restore answered %v, asked %d times:\n%s", own, err, asks(out), out)
		}
		if strings.HasPrefix(out, "A restore of this snapshot was cut off half way. This one goes on with it: it puts every part back from the start.\n") != own {
			t.Errorf("its own %t: the restore said:\n%s", own, out)
		}
		if strings.Contains(out, "cyfr backup") {
			t.Errorf("its own %t: the restore names a backup that is refused:\n%s", own, out)
		}
	}
}

// The files in an S3 bucket are in no snapshot: the question does not say
// they are replaced.
func TestRestoreOnS3SaysTheBucketsFilesStay(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"}, nil)
	askedOf(t, true, strings.NewReader("no\n"))
	out, err := r.restore(true)
	if want := "It replaces everything this CYFR holds now but the files in the S3 bucket, which stay: other work made since that snapshot is gone.\n"; err == nil || !strings.Contains(out, want) {
		t.Errorf("the restore answered %v and does not say %q:\n%s", err, want, out)
	}
}

// What needs no person is refused before the question: another command
// that holds the lock, a .env CYFR does not start from, no docker on PATH
// and a Docker that does not answer.
func TestRestoreRefusesWhatItCanBeforeItAsks(t *testing.T) {
	for name, c := range map[string]struct {
		set  func(r *restoreScenario)
		want string
	}{
		"the lock": {func(r *restoreScenario) { r.engine.holder = "update" }, "Another cyfr command holds CYFR's lock (`update`)"},
		"a .env refused": {func(r *restoreScenario) {
			r.engine.headErr = access.Refuse("access_setting_invalid", map[string]string{"key": "CYFR_TAILNET_NODE_ID"})
		}, "CYFR_TAILNET_NODE_ID"},
		"no docker":              {func(r *restoreScenario) { r.t.Setenv("PATH", r.t.TempDir()) }, "needs docker on PATH"},
		"a Docker not answering": {func(r *restoreScenario) { r.engine.status = access.Status{Unobserved: errors.New("no daemon")} }, "no daemon"},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			c.set(r)
			askedOf(t, true, noInput{t})
			var out bytes.Buffer
			err := runRestore(context.Background(), r.dir, true, &out, &out)
			if err == nil || !strings.Contains(err.Error(), c.want) || asks(out.String()) != 0 {
				t.Errorf("the restore answered %v, want %q and no question:\n%s", err, c.want, out.String())
			}
		})
	}
}

// Ctrl-C at the question ends the restore with nothing changed, as every
// interrupted question ends.
func TestRestoreInterruptedAtTheQuestionChangesNothing(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	before := r.held()
	in, asked := blockAfter(t)
	askedOf(t, true, in)
	var out bytes.Buffer
	err := interruptAt(t, asked, func(ctx context.Context) error { return runRestore(ctx, r.dir, true, &out, &out) })
	wantInterrupted(t, err, "cyfr restore was interrupted before anything stopped; nothing was changed")
	if calls := r.dockerLog(); calls != nil {
		t.Errorf("docker ran:\n%s", strings.Join(calls, "\n"))
	}
	for name, data := range before {
		if got := read(t, filepath.Join(r.project, name)); got != data {
			t.Errorf("%s was changed", name)
		}
	}
}

// A restore ends on what its people do next; one that leaves the stack
// stopped says how to start it after that.
func TestARestoreEndsOnWhatAPersonDoesNext(t *testing.T) {
	const next = "Once CYFR runs, everyone signs in again. Where the snapshot held API keys, webhooks or saved credentials of theirs, their pages say which to re-enable and which to enter again.\n"
	for start, last := range map[bool]string{true: next, false: next + "The stack is left stopped (--no-start); start it with 'cyfr up'.\n"} {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		out, err := r.restore(start)
		if err != nil || !strings.HasSuffix(out, last) {
			t.Errorf("started %t, the restore answered %v and does not end on the next step:\n%s", start, err, out)
		}
	}
}
