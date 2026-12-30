// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// backup is a hostd.db with two homes as a backup has it, once a later one was used here,
// and puts it back.
func backup(t *testing.T, change func(*Store)) (path string, puts func()) {
	t.Helper()
	path = filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	must(t, errors.Join(s.Add(home(1)), s.Add(home(2))))
	if change != nil {
		change(s)
	}
	must(t, s.Close())
	text, err := os.ReadFile(path)
	must(t, err)
	puts = func() { must(t, os.WriteFile(path, text, 0o600)) }
	// As it is left, and put where it is, it is the one that was left.
	puts()
	s = open(t, path)
	isHeld(t, s, "as it was left")
	must(t, s.Close())
	return path, puts
}

// isHeld fails unless these homes are held, and no other.
func isHeld(t *testing.T, s *Store, when string, held ...string) {
	t.Helper()
	restoring, err := s.Restoring()
	must(t, err)
	if restoring != (len(held) > 0) {
		t.Errorf("%s: a restore is under way: %v", when, restoring)
	}
	for _, row := range rows(t, s) {
		if is := strings.Contains(strings.Join(held, " "), row.ID); row.Held != is {
			t.Errorf("%s: %s is held: %v", when, row.ID, row.Held)
		}
	}
}

// A hostd.db that was put back is found out by whoever opens it, and each home of it is held
// until its own restore is declared. The same one put back again is found out again, and
// what was declared since counts for nothing.
func TestAFileThatWasPutBackHoldsEveryHomeOfIt(t *testing.T) {
	path, puts := backup(t, nil)
	one, two := home(1).ID, home(2).ID
	for _, when := range []string{"put back", "put back again"} {
		puts()
		for range 2 { // By the next too.
			s := open(t, path)
			isHeld(t, s, when, one, two)
			for _, row := range rows(t, s) {
				if row.State != Barred {
					t.Errorf("%s: one is %s", when, row.State)
				}
			}
			must(t, s.Close())
		}
		s := open(t, path)
		must(t, s.Declared(one))
		must(t, s.Close())
		s = open(t, path)
		isHeld(t, s, when+", and one is declared", two)
		if row := rows(t, s)[0]; row.State != Closed || !row.Declared {
			t.Errorf("%s: it is %+v", when, row)
		}
		must(t, s.Close())
	}
	s := open(t, path)
	must(t, s.Declared(two))
	isHeld(t, s, "all are declared")
	must(t, s.Close())
	s = open(t, path)
	isHeld(t, s, "all are declared, and it is opened again")
	must(t, s.Close())
	// Where nothing says what was left here, it was not this.
	must(t, os.Remove(numbersOf(path)))
	s = open(t, path)
	isHeld(t, s, "of a machine that has nothing else", one, two)
	must(t, s.Close())
}

// What a home is held in is what may open here by what was put back.
func TestWhatAHomeIsHeldIn(t *testing.T) {
	moves := func(state TransferState) func(*Store) error {
		return func(s *Store) error {
			by := transfer("t1", home(1).ID)
			by.State = state
			return errors.Join(s.AddTransfer(by), s.Move(home(1).ID, Moving))
		}
	}
	for what, one := range map[string]struct {
		change func(*Store) error
		is     State
		held   bool
	}{
		"open":                       {func(s *Store) error { return s.Move(home(1).ID, Open) }, Barred, true},
		"barred":                     {func(s *Store) error { return s.Move(home(1).ID, Barred) }, Barred, true},
		"removed":                    {func(s *Store) error { return s.Move(home(1).ID, Removed) }, Removed, false},
		"on standby":                 {func(s *Store) error { return s.Move(home(1).ID, Standby) }, Standby, false},
		"on its way":                 {moves(TransferDraining), Moving, true},
		"on its way, and maybe gone": {moves(TransferShipped), Moving, true},
		"to come":                    {moves(TransferPreparing), Moving, false},
		"handed over":                {moves(TransferHandedOff), Moving, false},
	} {
		path, puts := backup(t, func(s *Store) { must(t, one.change(s)) })
		puts()
		s := open(t, path)
		if row := rows(t, s)[0]; row.State != one.is || row.Held != one.held {
			t.Errorf("%s: it is %s, and held: %v", what, row.State, row.Held)
		}
		if one.held {
			must(t, s.Declared(home(1).ID))
			want := Closed
			if one.is == Moving {
				want = Moving
			}
			if row := rows(t, s)[0]; row.State != want || row.Held || !row.Declared {
				t.Errorf("%s: declared, it is %+v", what, row)
			}
		}
		must(t, s.Close())
	}
}

// Wherever it ends while the two are given another number, the next one finds out what was
// so: what was left here is not taken for put back, nor the other way about.
func TestAnEndInBetweenNeitherMakesARestoreNorHidesOne(t *testing.T) {
	for _, back := range []bool{false, true} {
		path, puts := backup(t, nil)
		at := numbersOf(path)
		var held []string
		if back {
			puts()
			held = []string{home(1).ID, home(2).ID}
		}
		before, err := os.ReadFile(path)
		must(t, err)
		had, err := os.ReadFile(at)
		must(t, err)
		s := open(t, path)
		must(t, s.Close())
		has, err := os.ReadFile(at)
		must(t, err)
		// The file says the next as well, and hostd.db the one before.
		must(t, errors.Join(os.WriteFile(path, before, 0o600), os.WriteFile(at, append(has, had...), 0o600)))
		s = open(t, path)
		isHeld(t, s, "the file alone was written", held...)
		must(t, s.Close())
		// The file says both, and hostd.db the next.
		has, err = os.ReadFile(at)
		must(t, err)
		must(t, os.WriteFile(at, append(has, had...), 0o600))
		s = open(t, path)
		isHeld(t, s, "hostd.db was written too", held...)
		must(t, s.Close())
	}
}

// Whoever does not get hold of hostd.db changes nothing beside it.
func TestWhoIsLockedOutChangesNothing(t *testing.T) {
	path, _ := backup(t, nil)
	s := open(t, path)
	before, err := os.ReadFile(numbersOf(path))
	must(t, err)
	if _, err := New(path); err == nil {
		t.Error("it is open twice")
	}
	if after, err := os.ReadFile(numbersOf(path)); err != nil || string(after) != string(before) {
		t.Errorf("the file says %q, and said %q, %v", after, before, err)
	}
	must(t, s.Close())
	s = open(t, path)
	isHeld(t, s, "opened by the next")
	must(t, s.Close())
}
