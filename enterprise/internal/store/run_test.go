// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"errors"
	"os"
	"path/filepath"
	"reflect"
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
		"about to go": {func(s *Store) error {
			by := transfer("t1", home(1).ID)
			by.State = TransferPreparing
			return errors.Join(s.AddTransfer(by), s.Move(home(1).ID, Open))
		}, Moving, true},
		"handed over": {moves(TransferHandedOff), Moving, false},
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

// The number is in the bytes of hostd.db for as long as that is open, and in no log of it:
// what is written since brings it to no other file.
func TestTheNumberIsInTheFileAndInNoLog(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	for i := range 40 {
		must(t, s.Add(home(i+1)))
		must(t, s.Move(home(i+1).ID, Open))
	}
	said, err := os.ReadFile(numbersOf(path))
	must(t, err)
	number := strings.TrimSpace(string(said))
	has, err := os.ReadFile(path)
	must(t, err)
	log, err := os.ReadFile(path + "-wal")
	must(t, err)
	if !isNumber.MatchString(number) || strings.Count(string(has), number) != 1 || len(log) == 0 || strings.Contains(string(log), number) {
		t.Errorf("%q is in the file %d times, and in its log of %d bytes %d times", number, strings.Count(string(has), number), len(log), strings.Count(string(log), number))
	}
}

// puts are the ways in which a hostd.db comes to be in the place of another.
var puts = map[string]func(path string, text []byte) error{
	"copied over it": func(path string, text []byte) error { return os.WriteFile(path, text, 0o600) },
	"renamed to it": func(path string, text []byte) error {
		return errors.Join(os.WriteFile(path+".tmp", text, 0o600), os.Rename(path+".tmp", path))
	},
}

// The machine went down, and hostd.db is put back. What the last one had in its log is there
// still, whatever became of that file: it is not played into the one that is put back, which
// is what the backup had, and each home of it is held. The log is kept beside it.
func TestTheLogOfTheLastFileIsNotPlayedIntoTheOneThatIsPutBack(t *testing.T) {
	for what, damages := range map[string]func(string) error{
		"it is well":    func(string) error { return nil },
		"it is damaged": func(path string) error { return os.WriteFile(path, []byte("no database any more"), 0o600) },
		"it is gone":    os.Remove,
	} {
		for how, puts := range puts {
			for _, shared := range []bool{false, true} {
				var backup []byte
				path := crashed(t, func(s *Store) {
					must(t, errors.Join(s.Add(home(1)), s.Add(home(2)), s.folds()))
					var err error
					backup, err = os.ReadFile(s.path)
					must(t, err)
					// It was opened since, as it is after a backup.
					must(t, s.runs(numbersOf(s.path), []string{s.number}, true, false))
					must(t, errors.Join(s.Add(home(3)), s.Move(home(1).ID, Removed), s.Remove(home(1).ID)))
				})
				log, err := os.ReadFile(path + "-wal")
				must(t, err)
				if shared {
					writes(t, path+"-shm", strings.Repeat("shared", 1000))
				}
				must(t, errors.Join(damages(path), puts(path, backup)))
				s := open(t, path)
				when := what + ", " + how
				isHeld(t, s, when, home(1).ID, home(2).ID)
				if got := rows(t, s); len(got) != 2 || got[0].State != Barred || got[1].State != Barred {
					t.Errorf("%s: it holds %+v", when, got)
				}
				if kept, err := os.ReadFile(path + "-wal.before"); err != nil || string(kept) != string(log) {
					t.Errorf("%s: the log is of %d bytes, and was of %d, %v", when, len(kept), len(log), err)
				}
				must(t, s.Close())
				s = open(t, path)
				isHeld(t, s, when+", and opened again", home(1).ID, home(2).ID)
				must(t, s.Close())
			}
		}
	}
}

// Another is put in its place while it is open here. Nothing is written any more, neither into
// that one nor for nobody to read, and as this one ends the other is as it was put there: whoever
// opens it next holds each home of it.
func TestAFileThatIsPutBackWhileItIsOpenIsNotWrittenTo(t *testing.T) {
	for how, puts := range puts {
		path := filepath.Join(t.TempDir(), "hostd.db")
		s := open(t, path)
		must(t, errors.Join(s.Add(home(1)), s.Close()))
		backup, err := os.ReadFile(path)
		must(t, err)
		s = open(t, path)
		must(t, s.Add(home(2)))
		must(t, puts(path, backup))
		for range 2 {
			if err := s.Add(home(3)); !errors.Is(err, ErrReplaced) {
				t.Errorf("%s: something is written: %v", how, err)
			}
			if _, err := s.Witness(home(1).ID, Mark{Generation: 9}); !errors.Is(err, ErrReplaced) {
				t.Errorf("%s: how far a home has come is written: %v", how, err)
			}
		}
		if err := s.Close(); !errors.Is(err, ErrReplaced) {
			t.Errorf("%s: it ends as any: %v", how, err)
		}
		if is, err := os.ReadFile(path); err != nil || string(is) != string(backup) {
			t.Errorf("%s: it is another than was put there, %v", how, err)
		}
		// The old one is open for as long as this process is there, so the next one's is a copy.
		to := filepath.Join(t.TempDir(), "hostd.db")
		for _, name := range []string{"hostd.db", "hostd.run"} {
			text, err := os.ReadFile(filepath.Join(filepath.Dir(path), name))
			must(t, err)
			writes(t, filepath.Join(filepath.Dir(to), name), string(text))
		}
		next := open(t, to)
		isHeld(t, next, how, home(1).ID)
		must(t, next.Close())
	}
}

// Nobody has the file, or somebody does, whatever is in it.
func TestWhetherAnybodyHasTheFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	fails := errors.New("what is done fails")
	idle := func(what string) {
		t.Helper()
		if err := Idle(path, func() error { return fails }); !errors.Is(err, fails) {
			t.Errorf("%s: %v", what, err)
		}
	}
	idle("there is none")
	must(t, os.WriteFile(path, []byte("no database"), 0o600))
	idle("it is none")
	must(t, os.Remove(path))
	s := open(t, path)
	if err := Idle(path, func() error { t.Error("it is done"); return nil }); !errors.Is(err, ErrLocked) {
		t.Errorf("it is open, and nobody has it: %v", err)
	}
	must(t, s.Add(home(1)))
	must(t, s.Close())
	idle("it is closed")
	// Nobody comes to have it meanwhile.
	must(t, Idle(path, func() error {
		if said, err := asAnother("open", path); err == nil || !strings.Contains(string(said), ErrLocked.Error()) {
			t.Errorf("another opens it: %v: %s", err, said)
		}
		return nil
	}))
	// It is as it was by that.
	if got := rows(t, open(t, path)); len(got) != 1 {
		t.Errorf("it holds %+v", got)
	}
}

// A home that is removed holds up no restore, however much of it is left.
func TestAHomeThatIsRemovedHoldsUpNoRestore(t *testing.T) {
	path, puts := backup(t, nil)
	puts()
	s := open(t, path)
	must(t, s.Delete(home(1).ID))
	if is, err := s.Restoring(); err != nil || !is {
		t.Errorf("the other is held, and nothing waits for it: %v", err)
	}
	must(t, s.Delete(home(2).ID))
	if is, err := s.Restoring(); err != nil || is {
		t.Errorf("both are removed, and one is waited for: %v", err)
	}
}

// Whom the operator trusted as the backup was made may be one that they trust no more. So no
// other node's word counts by a hostd.db that was put back, nor what was known here by it,
// before they say so: that is the last thing a restore waits for, also where there is no home.
func TestWhoIsTrustedIsHeldWithTheHomes(t *testing.T) {
	one, two := node("one").ID, node("two").ID
	path, puts := backup(t, func(s *Store) {
		trusts(t, s, "one", "two")
		must(t, errors.Join(heeds(s, other, "one", 3, true), s.Dial(one, "10.0.0.1:7443")))
	})
	puts()
	s := open(t, path)
	if is := s.Found(); is == nil || *is != (Found{2, 2}) || !strings.Contains(is.String(), "2 homes and the trust in 2 other nodes") {
		t.Errorf("it is found to hold %v", is)
	}
	isUntrusted := func(when string) {
		t.Helper()
		if _, err := s.Trusted(one); !errors.Is(err, ErrHeld) || !errors.Is(err, ErrUntrusted) {
			t.Errorf("%s: it is trusted: %v", when, err)
		}
		if err := heeds(s, other, "one", 9, true); !errors.Is(err, ErrUntrusted) {
			t.Errorf("%s: it is heeded: %v", when, err)
		}
		if is, _, err := s.Known(other, "here"); err != nil || is.Live || is.By != one {
			t.Errorf("%s: what was known by it is %+v, %v", when, is, err)
		}
	}
	isUntrusted("put back")
	must(t, s.Close())
	s = open(t, path)
	if is := s.Found(); is != nil {
		t.Errorf("it is found once more: %v", is)
	}
	isUntrusted("opened again")
	// The second is trusted no more, as it was since the backup.
	must(t, s.Untrust(two))
	if _, err := s.Trusts(); !errors.Is(err, ErrHolds) {
		t.Errorf("it is trusted before the homes are declared: %v", err)
	}
	must(t, errors.Join(s.Declared(home(1).ID), s.Declared(home(2).ID)))
	if is, err := s.Held(); err != nil || is != (Found{0, 1}) {
		t.Errorf("it holds %+v, %v", is, err)
	}
	isUntrusted("the homes are declared")
	if got, err := s.Trusts(); err != nil || len(got) != 1 || got[0] != one {
		t.Errorf("%v are trusted again, %v", got, err)
	}
	if _, err := s.Trusted(one); err != nil {
		t.Error(err)
	}
	if is, err := s.Restoring(); err != nil || is {
		t.Errorf("it waits for something still, %v", err)
	}
	if all, err := s.Nodes(); err != nil || len(all) != 1 || all[0].Held || all[0].Dials == "" {
		t.Errorf("it knows of %+v, %v", all, err)
	}
	if got, err := s.Trusts(); err != nil || len(got) != 0 {
		t.Errorf("asked again: %v, %v", got, err)
	}
	must(t, s.Close())
	// One that the operator says is trusted is, by that alone.
	puts()
	s = open(t, path)
	must(t, s.Trust(one, public("one")))
	if _, err := s.Trusted(one); err != nil {
		t.Error(err)
	}
	if err := s.Trust(two, public("one")); err == nil {
		t.Error("it is trusted by another's key")
	}
	if _, err := s.Trusted(two); !errors.Is(err, ErrHeld) {
		t.Errorf("the other is trusted: %v", err)
	}
	must(t, s.Close())
}

// A file that is new, or was left here, is not said to have been put back.
func TestOnlyAFileThatWasPutBackIsSaidToBe(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	for _, when := range []string{"new", "left here"} {
		s := open(t, path)
		if is := s.Found(); is != nil {
			t.Errorf("%s: it is found to be put back: %v", when, is)
		}
		must(t, s.Close())
	}
	must(t, os.Remove(numbersOf(path)))
	s := open(t, path)
	if is := s.Found(); is == nil || *is != (Found{}) || !strings.Contains(is.String(), "nothing is held") {
		t.Errorf("one with nothing in it: %v", is)
	}
	must(t, s.Close())
}

// What is under way as the backup was made is known to be from before, once it is put back, and
// what is over is not. A home that was about to go is on its way by that, in the same step.
func TestWhatIsFromBeforeIsKnownToBe(t *testing.T) {
	under, over := transfer("t1", home(1).ID), transfer("t2", home(2).ID)
	under.State, over.State = TransferPreparing, TransferDone
	named, cleared := stand("s1", home(2).ID), stand("s2", home(1).ID)
	named.State, cleared.State = StandbyNamed, StandbyCleared
	path, puts := backup(t, func(s *Store) {
		must(t, errors.Join(s.AddTransfer(under), s.AddTransfer(over), s.AddStand(named), s.AddStand(cleared)))
	})
	puts()
	s := open(t, path)
	under.State, under.Restored, named.Restored = TransferDraining, Before, Before
	if got := transfers(t, s); !reflect.DeepEqual(got, []Transfer{under, over}) {
		t.Errorf("it holds %+v", got)
	}
	if got := stands(t, s); !reflect.DeepEqual(got, []Stand{named, cleared}) {
		t.Errorf("it holds %+v", got)
	}
	// Another takes its place, in one step with the state of the home.
	next := transfer("t3", home(1).ID)
	next.State, next.Restored = TransferHandedOff, Known
	ended := under
	ended.State, ended.Restored = TransferAbandoned, Known
	if err := s.Succeed(ended, next, Closed, Moving); err == nil || !reflect.DeepEqual(transfers(t, s), []Transfer{under, over}) {
		t.Errorf("of a home that is in another state: %v, and it holds %+v", err, transfers(t, s))
	}
	must(t, s.Succeed(ended, next, Moving, Moving))
	if got := transfers(t, s); !reflect.DeepEqual(got, []Transfer{ended, over, next}) || rows(t, s)[0].Held {
		t.Errorf("it holds %+v, and %+v", got, rows(t, s)[0])
	}
	if err := s.Resume(next, "", Moving); err == nil {
		t.Error("it is there twice")
	}
	must(t, s.Close())
}

// Whatever is under way with a node as the backup was made, its operator takes it out while it is
// held: that is from before. Once it is trusted again it is as with any other.
func TestANodeThatIsHeldIsTakenOutWhateverIsUnderWay(t *testing.T) {
	for what, add := range map[string]func(s *Store, by string) error{
		"a home goes to it": func(s *Store, by string) error {
			one := transfer("t1", home(1).ID)
			one.State, one.From, one.To = TransferDraining, "here", by
			return errors.Join(s.AddTransfer(one), s.Move(home(1).ID, Moving))
		},
		"it stands by for one": func(s *Store, by string) error {
			one := stand("s1", home(1).ID)
			one.State, one.Primary, one.Node = StandbyNamed, "here", by
			return s.AddStand(one)
		},
	} {
		one := node("one").ID
		path, puts := backup(t, func(s *Store) {
			trusts(t, s, "one", "two")
			must(t, add(s, one))
			if err := s.Untrust(one); err == nil {
				t.Errorf("%s: it is trusted no more", what)
			}
		})
		puts()
		s := open(t, path)
		must(t, s.Untrust(one))
		if _, err := s.Trusted(one); !errors.Is(err, ErrUntrusted) || errors.Is(err, ErrHeld) {
			t.Errorf("%s: it is held still: %v", what, err)
		}
		must(t, errors.Join(s.Declared(home(1).ID), s.Declared(home(2).ID)))
		if got, err := s.Trusts(); err != nil || len(got) != 1 || got[0] != node("two").ID {
			t.Errorf("%s: %v are trusted again, %v", what, got, err)
		}
		if len(transfers(t, s))+len(stands(t, s)) != 1 {
			t.Errorf("%s: what is under way is gone", what)
		}
		must(t, s.Close())
	}
}

// A home that was handed over is held no more in the very step that writes that down, and not
// where that is not written.
func TestAHomeThatIsHandedOverIsHeldNoMoreByThat(t *testing.T) {
	one := transfer("t1", home(1).ID)
	path, puts := backup(t, func(s *Store) {
		one.State = TransferDraining
		must(t, errors.Join(s.AddTransfer(one), s.Move(home(1).ID, Moving)))
	})
	puts()
	s := open(t, path)
	handed := one
	handed.ID, handed.State = "t2", TransferHandedOff
	if err := s.MoveTransfer(handed); err == nil || !rows(t, s)[0].Held {
		t.Errorf("by one that is not there: %v, and it is held: %v", err, rows(t, s)[0].Held)
	}
	handed.ID = one.ID
	must(t, s.MoveTransfer(handed))
	if row := rows(t, s)[0]; row.Held || row.State != Moving || !rows(t, s)[1].Held {
		t.Errorf("it is %+v", row)
	}
	must(t, s.Close())
}

// A hostd.db that was put back is to be looked through once for what is on the wrong one of two
// nodes, however often it is opened before that. And a home that no restore waits for any more
// stays barred.
func TestWhatIsMissedIsLookedForOnce(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "hostd.db")
	is := func(s *Store, want bool) {
		t.Helper()
		if got, err := s.Misses(); err != nil || got != want {
			t.Errorf("it is to be looked for: %v, %v", got, err)
		}
	}
	s := open(t, path)
	is(s, false)
	one := home(1)
	must(t, errors.Join(s.Add(one), s.Close()))
	was, err := os.ReadFile(path)
	must(t, err)
	s = open(t, path)
	is(s, false)
	must(t, errors.Join(s.Close(), os.WriteFile(path, was, 0o600)))
	for range 2 {
		s = open(t, path)
		is(s, true)
		must(t, s.Close())
	}
	s = open(t, path)
	must(t, s.LetsGo(one.ID))
	if held, err := s.Held(); err != nil || held.Homes != 0 {
		t.Errorf("a restore waits for %+v, %v", held, err)
	}
	if rows, err := s.Homes(); err != nil || len(rows) != 1 || rows[0].State != Barred || rows[0].Declared {
		t.Errorf("it is %+v, %v", rows, err)
	}
	must(t, errors.Join(s.Missed(), s.Close()))
	is(open(t, path), false)
}
