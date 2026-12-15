// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// askedOf has cyfr restore meet a person at a terminal who types typed, or,
// with no terminal, a script, whose input nothing may read.
func askedOf(t *testing.T, terminal bool, typed io.Reader) {
	t.Helper()
	savedTerminal, savedInput := destroyTerminal, askInput
	t.Cleanup(func() { destroyTerminal, askInput = savedTerminal, savedInput })
	destroyTerminal = func() bool { return terminal }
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

// Where CYFR never booted there is nothing to lose, and nothing is asked.
func TestRestoreOverACYFRThatNeverBootedIsUnasked(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	for _, name := range []string{"cyfr.db", "cyfr.db-wal", "cyfr.db-shm"} {
		if err := os.Remove(filepath.Join(r.project, "data", name)); err != nil && !errors.Is(err, os.ErrNotExist) {
			t.Fatal(err)
		}
	}
	askedOf(t, true, noInput{t})
	if out, err := r.restore(true); err != nil || asks(out) != 0 {
		t.Errorf("the restore answered %v:\n%s", err, out)
	}
}

// A restore run again after it was cut off half way goes on unasked and
// says so: its person answered, and CYFR is barred until it ends. The bar
// of another snapshot's restore answers nothing for this one, which asks,
// even where that restore left no database.
func TestRestoreRunAgainAfterItWasCutOffIsUnasked(t *testing.T) {
	for _, own := range []bool{true, false} {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		bar := r.dir
		if !own {
			bar = filepath.Join(r.project, "backups", "20200101T000000Z")
			if err := os.Remove(filepath.Join(r.project, "data", "cyfr.db")); err != nil {
				t.Fatal(err)
			}
		}
		env, err := withBarrier(r.live, bar)
		if err != nil {
			t.Fatal(err)
		}
		r.edit(".env", string(env))
		if !own {
			askedOf(t, true, strings.NewReader("no\n"))
			if out, err := r.restore(true); err == nil || asks(out) != 1 {
				t.Errorf("under another snapshot's bar the restore answered %v:\n%s", err, out)
			}
			continue
		}
		askedOf(t, true, noInput{t})
		out, err := r.restore(true)
		if err != nil || asks(out) != 0 || !strings.Contains(out, "A restore of this snapshot was cut off half way. This one goes on with it: it puts every part back from the start.\n") {
			t.Errorf("the restore run again answered %v:\n%s", err, out)
		}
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

// In a terminal older than the account's docker group the command runs
// itself again through sg, and only that second run asks: the first hands
// over before it reads the snapshot.
func TestRestoreThroughTheDockerGroupIsAskedByTheSecondRunAlone(t *testing.T) {
	s := standInMachine(t)
	s.member = []string{dockerGroup}
	record := sgStandIn(t, "0")
	dir := cyfrHere(t)
	askedOf(t, true, noInput{t})
	out, err := runCommand(t, t.Context(), "restore", filepath.Join(dir, "backups", "20261016T120000Z"))
	if !errors.As(err, new(handedOver)) || asks(out) != 0 {
		t.Fatalf("the first run answered %v:\n%s", err, out)
	}
	if got := sgRan(t, record); !slices.Contains(got, "restore") {
		t.Errorf("sg ran %q", got)
	}
}

// A restore ends on what its people do next; one that leaves the stack
// stopped says how to start it after that.
func TestARestoreEndsOnWhatAPersonDoesNext(t *testing.T) {
	const next = "Once CYFR runs, everyone signs in again and connects their devices again. Then the list \"This CYFR was restored from a backup\" on their pages shows the API keys and webhooks to re-enable, and the credentials to rotate and enter again.\n"
	for start, last := range map[bool]string{true: next, false: next + "The stack is left stopped (--no-start); start it with 'cyfr up'.\n"} {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		out, err := r.restore(start)
		if err != nil || !strings.HasSuffix(out, last) {
			t.Errorf("started %t, the restore answered %v and does not end on the next step:\n%s", start, err, out)
		}
	}
}
