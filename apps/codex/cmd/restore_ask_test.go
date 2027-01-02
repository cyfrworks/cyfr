// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"maps"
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
	for _, name := range []string{".env", "docker-compose.yml", databaseAt, databaseAt + "-wal", aBlob} {
		held[name] = read(r.t, filepath.Join(r.project, name))
	}
	return held
}

// asks is how often out holds the question.
func asks(out string) int { return strings.Count(out, "to continue: ") }

// At a terminal a restore says which snapshot it puts back, that what this
// CYFR holds is replaced and how to keep it, and asks for the name of
// CYFR's folder: anything else typed, or the end of the input, stops and
// changes nothing, and the name restores, asked once.
func TestRestoreAtATerminalReplacesOnlyOnTheNameTyped(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.edit(".env", editedEnv)
	r.edit(databaseAt, migratedDatabase)
	before := r.held()
	for _, typed := range []string{"cyfrr\n", "yes\n", "\n", ""} {
		askedOf(t, true, strings.NewReader(typed))
		out, err := r.restore(true)
		if want := `Nothing was changed: "` + strings.TrimSpace(typed) + `" is not ` + r.folderName() + "."; err == nil || err.Error() != want {
			t.Fatalf("%q typed: the restore answered %v, want %q\n%s", typed, err, want, out)
		}
		for _, want := range []string{
			"This restores the backup of release 0.8.0 from ", "(" + r.dir + ").\n",
			"It replaces everything in this CYFR: what was made since that backup is gone.\n",
			"To keep what is in it now, stop here and run 'cyfr backup' first.",
			"\nAfterwards everyone signs in again. Shared credentials and Always allow answers are gone, and credentials, connected chats and scripts, schedules, webhooks and feeds are suspended until each person presses Use again for their own, under Settings → Security.\n",
			"\nSomeone you removed after the backup was made can sign in again.\n",
			"  Type " + r.folderName() + ", the name of CYFR's folder, to continue: ",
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
	if err != nil || asks(out) != 1 || !strings.Contains(out, "Restored ("+testRestored) {
		t.Fatalf("the name typed: %v, asked %d times:\n%s", err, asks(out), out)
	}
	if got := read(t, filepath.Join(r.project, databaseAt)); got != sqliteBytes {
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
	for _, opening := range []string{"This restores", "Restoring", "\nRestored"} {
		if want := opening + " the backup of release 0.8.0 from " + localTime(at); !strings.Contains(out, want) {
			t.Errorf("the restore does not say %q:\n%s", want, out)
		}
	}
}

// A script, which has no terminal, is asked nothing and restores as it is
// told.
func TestRestoreWithNoTerminalIsUnasked(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	askedOf(t, false, noInput{t})
	out, err := r.restore(true)
	if err != nil || strings.Contains(out, "to continue") || strings.Contains(out, "It replaces everything") {
		t.Errorf("the restore answered %v:\n%s", err, out)
	}
}

// While .env names this snapshot's unfinished restore, the restore asks like any
// other, though CYFR runs and the line was written by hand. It says that it goes
// on with it, and never to run the backup that is refused until a restore is
// declared.
func TestRestoreUnderAnUnfinishedOneAsksToo(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.engine.status.Containers = []access.Container{{Service: access.CyfrService, Name: "cyfr", State: "running"}}
	r.edit(databaseAt, migratedDatabase)
	r.edit(".env", string(r.live)+"\n"+restoreBarrier+"="+r.dir+"\n")
	askedOf(t, true, strings.NewReader("no\n"))
	out, err := r.restore(true)
	if err == nil || asks(out) != 1 || read(t, databaseAt) != migratedDatabase {
		t.Errorf("the restore answered %v, asked %d times:\n%s", err, asks(out), out)
	}
	if !strings.HasPrefix(out, "A restore of this backup was cut short. This one starts it over.\n") {
		t.Errorf("the restore said:\n%s", out)
	}
	if strings.Contains(out, "cyfr backup") {
		t.Errorf("the restore names a backup that is refused:\n%s", out)
	}
}

// Under the bar of another snapshot's restore that was cut short nothing else is
// put back, though nobody holds the database and it reads: the restore is
// refused with nothing asked, stopped or written, and so is one whose bar went
// up only once it had asked.
func TestAnotherSnapshotsBarRefusesTheRestore(t *testing.T) {
	const other = "/elsewhere/backups/20200101T000000Z"
	for _, late := range []bool{false, true} {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		want := "A cyfr restore of " + other + " was cut short (CYFR_RESTORE_INCOMPLETE is set in .cyfr/restore.env), so CYFR may be half restored, and no other backup can be restored over it. Nothing was changed. Run `" + restoreCommand(other) + "` again, which starts that restore over"
		r.edit(databaseAt, migratedDatabase)
		if err := os.MkdirAll(filepath.Dir(access.RestoreRecord), 0o700); err != nil {
			t.Fatal(err)
		}
		barred := restoreBarrier + "=" + other + "\n"
		var answers io.Reader = noInput{t}
		if late {
			answers = &onRead{Reader: strings.NewReader(r.folderName() + "\n"), then: func() { r.edit(access.RestoreRecord, barred) }}
		} else {
			r.edit(access.RestoreRecord, barred)
		}
		askedOf(t, true, answers)
		before := treeOf(t, filepath.Join(r.project, "data"))
		out, err := r.restore(true)
		if err == nil || err.Error() != want {
			t.Fatalf("late %t: the restore answered %v, want %q\n%s", late, err, want, out)
		}
		if calls := r.dockerLog(); calls != nil {
			t.Errorf("late %t: docker ran:\n%s", late, strings.Join(calls, "\n"))
		}
		if slices.Contains(r.log(), "ENGINE resume") || read(t, access.RestoreRecord) != barred || read(t, ".env") != string(r.live) || !maps.Equal(before, treeOf(t, filepath.Join(r.project, "data"))) {
			t.Errorf("late %t: the refused restore changed something", late)
		}
	}
}

// onRead is an input that calls then before its first read.
type onRead struct {
	io.Reader
	then func()
}

func (o *onRead) Read(p []byte) (int, error) {
	if o.then != nil {
		o.then()
		o.then = nil
	}
	return o.Reader.Read(p)
}

// What needs no person is refused before the question: another command
// that holds the lock, a .env CYFR does not start from, no docker on PATH
// and a Docker that does not answer.
func TestRestoreRefusesWhatItCanBeforeItAsks(t *testing.T) {
	for name, c := range map[string]struct {
		set  func(r *restoreScenario)
		want string
	}{
		"the lock": {func(r *restoreScenario) { r.engine.holder = "update" }, "Another cyfr command is running (`update`)"},
		"a .env refused": {func(r *restoreScenario) {
			r.engine.headErr = access.Refuse("access_setting_invalid", map[string]string{"key": "CYFR_TAILNET_NODE_ID"})
		}, "CYFR_TAILNET_NODE_ID"},
		"no docker":              {func(r *restoreScenario) { r.t.Setenv("PATH", r.t.TempDir()) }, "needs the docker command, which was not found"},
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
	for start, last := range map[bool]string{true: afterRestore, false: afterRestore + "CYFR is left stopped (--no-start). Start it with 'cyfr up'.\n"} {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		out, err := r.restore(start)
		if err != nil || !strings.HasSuffix(out, last) {
			t.Errorf("started %t, the restore answered %v and does not end on the next step:\n%s", start, err, out)
		}
	}
}
