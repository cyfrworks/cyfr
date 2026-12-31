// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

// The test's own program opens the file at its one argument, as a second
// cyfr-hostd would, or begins to write in it as whoever has SQLite would.
func TestMain(m *testing.M) {
	if len(os.Args) == 3 && (os.Args[1] == "begin" || os.Args[1] == "write") {
		db, err := sql.Open("sqlite", os.Args[2]+"?_txlock=immediate")
		if err == nil {
			var tx *sql.Tx
			tx, err = db.Begin()
			if err == nil && os.Args[1] == "write" {
				if _, err = tx.Exec("CREATE TABLE old (value TEXT); INSERT INTO old VALUES ('kept'); PRAGMA user_version = 3"); err == nil {
					err = tx.Commit()
				}
			}
		}
		if err != nil {
			fmt.Println(err)
			os.Exit(1)
		}
		os.Exit(0)
	}
	if len(os.Args) == 3 && os.Args[1] == "open" {
		if _, err := New(os.Args[2]); err != nil {
			fmt.Println(err)
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// asAnother is what the test's own program says, and how it ends, as another
// process that does something with the file at path.
func asAnother(does, path string) ([]byte, error) {
	program, err := os.Executable()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	another := exec.CommandContext(ctx, program, does, path)
	// With the race detector it waits for a second before it ends, or not.
	another.Env = append(os.Environ(), "GORACE=atexit_sleep_ms=0")
	return another.CombinedOutput()
}

func open(t *testing.T, path string) *Store {
	t.Helper()
	s, err := New(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	return s
}

func home(n int) Home {
	return Home{
		ID: fmt.Sprintf("abcdefghijklmn%02d", n), Host: fmt.Sprintf("home-%02d.example", n), State: Closed,
		UIDCyfrd: 20000 + 2*n, UIDTeller: 20001 + 2*n, Folder: fmt.Sprintf("/srv/homes/%02d", n),
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func rows(t *testing.T, s *Store) []Home {
	t.Helper()
	all, err := s.Homes()
	must(t, err)
	return all
}

func TestWhatIsWrittenIsThereAfterTheFileIsOpenedAgain(t *testing.T) {
	// Whatever a path may have in it is of the path, and no option.
	path := filepath.Join(t.TempDir(), "a folder?mode=ro&x=%41#1")
	must(t, os.Mkdir(path, 0o700))
	path = filepath.Join(path, "hostd.db")
	s := open(t, path)
	one, other := home(1), home(2)
	must(t, s.Add(one))
	must(t, s.Add(other))
	must(t, s.Move(one.ID, Waking))
	must(t, s.Opened(one.ID, "act_1"))
	one.State, one.Activation = Open, "act_1"
	if got := rows(t, s); !reflect.DeepEqual(got, []Home{one, other}) {
		t.Errorf("it holds %+v", got)
	}
	due := sql.Null[int64]{V: 1789305249602, Valid: true}
	must(t, s.Closed(one.ID, Closed, Said{Generation: 7, NextWake: &due}))
	must(t, s.Close())

	s = open(t, path)
	one.State, one.Generation, one.NextWake = Closed, 7, due
	if got := rows(t, s); !reflect.DeepEqual(got, []Home{one, other}) {
		t.Errorf("opened again, it holds %+v", got)
	}
	// The generation is the highest of all, whatever is said last, and where
	// nothing is said the home is due when it was.
	for _, generation := range []int64{0, 6} {
		must(t, s.Closed(one.ID, Closed, Said{Generation: generation}))
	}
	if got := rows(t, s); !reflect.DeepEqual(got, []Home{one, other}) {
		t.Errorf("it holds %+v", got)
	}
	must(t, s.Closed(one.ID, Closed, Said{NextWake: new(sql.Null[int64]), Reported: true}))
	one.NextWake, one.Reported = sql.Null[int64]{}, true
	if got := rows(t, s); !reflect.DeepEqual(got, []Home{one, other}) {
		t.Errorf("it holds %+v", got)
	}
}

// How far a home has come only rises, by each number for itself, whoever says what in
// which order, and is so after the file is opened again. No other home comes with it.
func TestHowFarAHomeHasComeNeverGoesDown(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	one, other := home(1), home(2)
	must(t, errors.Join(s.Add(one), s.Add(other)))
	for _, step := range []struct{ told, then Mark }{
		{Mark{}, Mark{}}, {Mark{1, 0}, Mark{1, 0}}, {Mark{1, 5}, Mark{1, 5}}, {Mark{4, 2}, Mark{4, 5}}, {Mark{3, 9}, Mark{4, 9}}, {Mark{4, 9}, Mark{4, 9}}, {Mark{2, 1}, Mark{4, 9}},
	} {
		if is, err := s.Witness(one.ID, step.told); err != nil || is != step.then {
			t.Errorf("told %+v it is %+v, %v", step.told, is, err)
		}
		must(t, s.Close())
		s = open(t, path)
		if is, err := s.Witnessed(one.ID); err != nil || is != step.then {
			t.Errorf("after %+v it is %+v, %v", step.told, is, err)
		}
	}
	// What it says as it ends raises the one and leaves the other.
	must(t, s.Closed(one.ID, Closed, Said{Generation: 6}))
	must(t, s.Closed(one.ID, Closed, Said{}))
	if all := rows(t, s); all[0].Mark != (Mark{6, 9}) || all[1].Mark != (Mark{}) {
		t.Errorf("they are %+v", all)
	}
	// Whoever writes the rows.
	for _, below := range []string{"witness_generation", "witness_authority_rev"} {
		if _, err := s.db.Exec("UPDATE homes SET " + below + " = -1"); err == nil {
			t.Errorf("%s is below none", below)
		}
	}
	// Many at once come to the greatest of each.
	var all sync.WaitGroup
	for i := range int64(20) {
		all.Go(func() {
			if is, err := s.Witness(other.ID, Mark{i, 19 - i}); err != nil || !is.Covers(Mark{i, 19 - i}) {
				t.Errorf("told %d it is %+v, %v", i, is, err)
			}
		})
	}
	all.Wait()
	if is, err := s.Witnessed(other.ID); err != nil || is != (Mark{19, 19}) {
		t.Errorf("it is %+v, %v", is, err)
	}
	if _, err := s.Witness("nobody", Mark{1, 1}); err == nil {
		t.Error("a home that is not there has come somewhere")
	}
	must(t, s.Close())
}

// A home that stands by, and one that is kept in the object storage too, are
// so whoever reads the file, and whatever becomes of them.
func TestAStandbyAndAReplicatedHomeAreSoAfterTheFileIsOpenedAgain(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	standby, one := home(1), home(2)
	standby.State, standby.Replicated = Standby, true
	must(t, s.Add(standby))
	must(t, s.Add(one))
	must(t, s.Replicate(standby.ID, false))
	must(t, s.Replicate(standby.ID, true))
	must(t, s.Replicate(one.ID, true))
	must(t, s.Move(one.ID, Waking))
	must(t, s.Opened(one.ID, "act_1"))
	must(t, s.Closed(one.ID, Closed, Said{}))
	must(t, s.Move(one.ID, Standby))
	must(t, s.Close())
	one.State, one.Activation, one.Replicated = Standby, "act_1", true
	if got := rows(t, open(t, path)); !reflect.DeepEqual(got, []Home{standby, one}) {
		t.Errorf("opened again, it holds %+v", got)
	}
}

// What an operator has to see to is so until one has, whoever reads the file.
func TestAHomeThatIsReportedIsSoUntilItIsReleased(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	one := home(1)
	must(t, s.Add(one))
	must(t, s.Closed(one.ID, Closed, Said{Reported: true}))
	must(t, s.Close())
	s = open(t, path)
	must(t, s.Move(one.ID, Closed)) // As a node does that finds it running.
	if got := rows(t, s); !got[0].Reported {
		t.Errorf("it holds %+v", got)
	}
	must(t, s.Release(one.ID))
	if got := rows(t, s); got[0].Reported {
		t.Errorf("it holds %+v", got)
	}
	if err := s.change(one.ID, "reported = 2"); err == nil {
		t.Error("it is reported twice")
	}
}

// Its row goes last, and only of a home that was removed.
func TestTheRowOfAHomeThatWasRemovedGoes(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	must(t, s.Add(home(1)))
	must(t, s.Add(home(2)))
	for _, state := range []State{Closed, Waking, Open, Draining, Barred, Moving, Standby} {
		must(t, s.Move(home(1).ID, state))
		if err := s.Remove(home(1).ID); err == nil {
			t.Fatalf("the row of a home that is %s went", state)
		}
	}
	must(t, s.Move(home(1).ID, Removed))
	must(t, s.Remove(home(1).ID))
	if err := s.Remove(home(1).ID); err == nil {
		t.Error("it went twice")
	}
	if got := rows(t, s); len(got) != 1 || got[0].ID != home(2).ID {
		t.Errorf("it holds %+v", got)
	}
	// What it had is another's to have.
	must(t, s.Add(home(1)))
}

// Whoever copies the file once it is closed has all that was written, and
// needs nothing of what was beside it. Elsewhere it is one that was put back.
func TestTheFileIsWholeOnceItIsClosed(t *testing.T) {
	folder := t.TempDir()
	path := filepath.Join(folder, "hostd.db")
	s := open(t, path)
	one := home(1)
	must(t, s.Add(one))
	due := sql.Null[int64]{V: 5, Valid: true}
	must(t, s.Closed(one.ID, Closed, Said{Leased: 9}))
	must(t, s.Due(one.ID, due))
	must(t, s.Move(one.ID, Barred))
	must(t, s.Close())
	text, err := os.ReadFile(path)
	must(t, err)
	copied := filepath.Join(t.TempDir(), "hostd.db")
	must(t, os.WriteFile(copied, text, 0o600))
	one.State, one.NextWake, one.Leased, one.Held = Barred, due, 9, true
	if got := rows(t, open(t, copied)); !reflect.DeepEqual(got, []Home{one}) {
		t.Errorf("a copy holds %+v", got)
	}
}

// The users that were given last are, whatever has become of their home.
func TestWhoseUsersWereGivenLastIsKept(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	is := func(want int) {
		t.Helper()
		if last, err := s.LastUser(); err != nil || last != want {
			t.Errorf("the last were %d, %v, and are to be %d", last, err, want)
		}
	}
	is(0)
	one, other := home(1), home(2)
	must(t, s.Add(one))
	must(t, s.Add(other))
	if err := s.Add(home(1)); !errors.Is(err, ErrTaken) {
		t.Errorf("it was added twice: %v", err)
	}
	must(t, s.Move(other.ID, Removed))
	must(t, s.Remove(other.ID))
	is(other.UIDCyfrd)
	must(t, s.Close())
	s = open(t, path)
	is(other.UIDCyfrd)
}

func TestEveryCommitIsOnTheDisk(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	for pragma, want := range map[string]string{"journal_mode": "wal", "synchronous": "2", "locking_mode": "exclusive"} {
		var is string
		must(t, s.db.QueryRow("PRAGMA "+pragma).Scan(&is))
		if is != want {
			t.Errorf("%s is %s", pragma, is)
		}
	}
	must(t, s.Add(home(1)))
	files, err := filepath.Glob(path + "*")
	must(t, err)
	if len(files) < 2 {
		t.Errorf("there is %v", files)
	}
	for _, file := range files {
		about, err := os.Stat(file)
		must(t, err)
		if about.Mode() != 0o600 {
			t.Errorf("%s has mode %v", file, about.Mode())
		}
	}
}

func TestNoOtherProcessOpensTheFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	if said, err := asAnother("open", path); err == nil || !strings.Contains(string(said), "locked") {
		t.Errorf("another opened it: %v, %s", err, said)
	}
	must(t, s.Close())
	if said, err := asAnother("open", path); err != nil {
		t.Errorf("closed, another did not open it: %v, %s", err, said)
	}
}

func TestTwoHomesShareNothing(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	must(t, s.Add(home(1)))
	for what, change := range map[string]func(*Home){
		"id":                             func(h *Home) { h.ID = home(1).ID },
		"name":                           func(h *Home) { h.Host = home(1).Host },
		"folder":                         func(h *Home) { h.Folder = home(1).Folder },
		"cyfrd's user":                   func(h *Home) { h.UIDCyfrd = home(1).UIDCyfrd },
		"teller's user":                  func(h *Home) { h.UIDTeller = home(1).UIDTeller },
		"cyfrd's user, for its teller":   func(h *Home) { h.UIDTeller = home(1).UIDCyfrd },
		"teller's user, for its cyfrd's": func(h *Home) { h.UIDCyfrd = home(1).UIDTeller },
	} {
		two := home(2)
		change(&two)
		if err := s.Add(two); !errors.Is(err, ErrTaken) {
			t.Errorf("a home with another's %s: %v", what, err)
		}
	}
	// What no home is, whoever it shares with.
	for what, change := range map[string]func(*Home){
		"root for a user":        func(h *Home) { h.UIDCyfrd = 0 },
		"root for its teller":    func(h *Home) { h.UIDTeller = 0 },
		"nobody for a user":      func(h *Home) { h.UIDCyfrd = 65_534 },
		"a user of the machine":  func(h *Home) { h.UIDTeller = 999 },
		"a user past the last":   func(h *Home) { h.UIDCyfrd = 1 << 32 },
		"no user for its teller": func(h *Home) { h.UIDTeller = 65_535 },
		"one user for both":      func(h *Home) { h.UIDTeller = h.UIDCyfrd },
		"a state there is not":   func(h *Home) { h.State = "asleep" },
		"no name":                func(h *Home) { h.Host = "" },
		"no id":                  func(h *Home) { h.ID = "" },
	} {
		two := home(2)
		change(&two)
		if err := s.Add(two); err == nil {
			t.Errorf("a home with %s was added", what)
		}
	}
	must(t, s.Add(home(2)))
	if got := rows(t, s); len(got) != 2 {
		t.Errorf("it holds %+v", got)
	}
}

func TestAHomeThatIsNotThereIsNotChanged(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	for what, err := range map[string]error{
		"Move": s.Move("nobody", Waking), "Opened": s.Opened("nobody", "act"),
		"Closed": s.Closed("nobody", Closed, Said{Generation: 1}), "Due": s.Due("nobody", sql.Null[int64]{}), "Release": s.Release("nobody"), "Replicate": s.Replicate("nobody", true),
	} {
		if err == nil {
			t.Errorf("%s said nothing", what)
		}
	}
	must(t, s.Add(home(1)))
	if s.Move(home(1).ID, "asleep") == nil {
		t.Error("it was moved to a state there is not")
	}
}

// A home whose restore is declared is closed, and known as that until it has
// opened, which the next node reads too.
func TestADeclaredRestoreIsWrittenDownUntilTheHomeOpens(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	one := home(1)
	one.State = Barred
	must(t, s.Add(one))
	is := func(state State, declared bool) {
		t.Helper()
		rows, err := s.Homes()
		if err != nil || len(rows) != 1 || rows[0].State != state || rows[0].Declared != declared {
			t.Fatalf("%+v, %v", rows, err)
		}
	}
	is(Barred, false)
	must(t, s.Declared(one.ID))
	is(Closed, true)
	// Closed and moved, it is declared still: it has not opened.
	must(t, s.Move(one.ID, Waking))
	must(t, s.Closed(one.ID, Closed, Said{}))
	must(t, s.Close())
	s = open(t, path)
	is(Closed, true)
	must(t, s.Opened(one.ID, "act_1"))
	is(Open, false)
	if s.Declared("nobody") == nil {
		t.Error("the restore of no home was declared")
	}
	two := home(2)
	two.Declared = true
	must(t, s.Add(two))
	if rows, err := s.Homes(); err != nil || len(rows) != 2 || !rows[1].Declared {
		t.Errorf("%+v, %v", rows, err)
	}
}

func TestAFileOfAnotherReleaseIsRefused(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	for _, earlier := range []string{"1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11"} {
		_, err := s.db.Exec("PRAGMA user_version = " + earlier)
		must(t, errors.Join(err, s.Close()))
		if s, err = New(path); err == nil || !strings.Contains(err.Error(), "layout is "+earlier+", and this release reads 12") {
			t.Fatalf("it opened: %v", err)
		}
		// Refused, and as it was: the release that made it reads it still.
		db, err := sql.Open("sqlite", path)
		must(t, err)
		_, err = db.Exec("PRAGMA user_version = 12")
		must(t, errors.Join(err, db.Close()))
		s = open(t, path)
	}
	must(t, s.Close())
	must(t, os.WriteFile(path, []byte(strings.Repeat("no database", 100)), 0o600))
	if _, err := New(path); err == nil {
		t.Error("it opened what is no database")
	}
}
