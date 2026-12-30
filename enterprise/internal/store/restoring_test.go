// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The mark of a restore is there before any hostd.db, and whichever is put beside it
// finds its homes held, but those that were declared since.
func TestARestoreIsUnderWayWhicheverFileIsPutBack(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	must(t, BeginRestore(path))
	is := func(when string, s *Store, held ...bool) {
		t.Helper()
		if s.Restoring() != (len(held) > 0) {
			t.Errorf("%s: a restore is under way: %v", when, s.Restoring())
		}
		for i, held := range append(held, make([]bool, 2-len(held))...) {
			if id := home(i + 1).ID; s.Held(id) != held {
				t.Errorf("%s: %s is held: %v", when, id, !held)
			}
		}
	}
	s := open(t, path)
	is("of a file that was not there", s, true, true)
	must(t, s.Add(home(1)))
	must(t, s.Add(home(2)))
	must(t, s.EndRestore())
	is("over", s)
	must(t, s.Declared(home(1).ID))
	is("over, and one is declared", s)
	must(t, s.Close())
	before, err := os.ReadFile(path)
	must(t, err)

	s = open(t, path)
	is("over, and opened again", s)
	must(t, s.BeginRestore())
	is("begun anew", s, true, true)
	must(t, s.Declared(home(1).ID))
	must(t, s.Declared(home(1).ID))
	is("one is declared", s, false, true)
	must(t, s.Close())
	must(t, os.WriteFile(path, before, 0o600))
	s = open(t, path)
	is("one is declared, and the file is another", s, false, true)
	must(t, s.Close())

	// Begun anew nobody's is declared, also where nobody has the file open.
	must(t, BeginRestore(path))
	s = open(t, path)
	is("begun anew by its path", s, true, true)
	must(t, s.EndRestore())
	must(t, s.EndRestore())
	must(t, s.Close())
}

// A mark that does not read holds everybody: nothing is opened, before it is made anew.
func TestAMarkThatDoesNotReadIsNotTakenForNone(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	must(t, open(t, path).Close())
	for _, text := range []string{"", "{", `{"declared":1}`} {
		must(t, os.WriteFile(filepath.Join(filepath.Dir(path), "restoring.json"), []byte(text), 0o600))
		if s, err := New(path); err == nil || !strings.Contains(err.Error(), "node bar") {
			t.Errorf("%q: it is opened: %v, %v", text, s, err)
		}
	}
	must(t, BeginRestore(path))
	s := open(t, path)
	if !s.Held(home(1).ID) {
		t.Error("nobody is held")
	}
	must(t, s.Close())
}
