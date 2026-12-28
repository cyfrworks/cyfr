// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"database/sql"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// left is a file as whoever wrote it left it: by does what is done to a new
// one, and what is there in the middle of that is copied, as it is after a
// crash.
func left(t *testing.T, by func(*sql.DB)) (path string) {
	t.Helper()
	from, to := t.TempDir(), t.TempDir()
	db, err := sql.Open("sqlite", filepath.Join(from, "hostd.db"))
	must(t, err)
	defer db.Close()
	db.SetMaxOpenConns(1)
	by(db)
	there, err := os.ReadDir(from)
	must(t, err)
	for _, one := range there {
		text, err := os.ReadFile(filepath.Join(from, one.Name()))
		must(t, err)
		writes(t, filepath.Join(to, one.Name()), string(text))
	}
	return filepath.Join(to, "hostd.db")
}

// writes has a file be there of another mode than this release gives one,
// whatever the test runs under.
func writes(t *testing.T, path, text string) {
	t.Helper()
	must(t, os.WriteFile(path, []byte(text), 0o640))
	must(t, os.Chmod(path, 0o640))
}

func does(t *testing.T, db *sql.DB, statements ...string) {
	t.Helper()
	for _, one := range statements {
		if _, err := db.Exec(one); err != nil {
			t.Fatalf("%s: %v", one, err)
		}
	}
}

// file is all there is to a file that a change of it would change.
type file struct {
	mode    os.FileMode
	changed time.Time
	text    string
}

func folder(t *testing.T, path string) map[string]file {
	t.Helper()
	there, err := os.ReadDir(filepath.Dir(path))
	must(t, err)
	files := map[string]file{}
	for _, one := range there {
		about, err := one.Info()
		must(t, err)
		text, err := os.ReadFile(filepath.Join(filepath.Dir(path), one.Name()))
		must(t, err)
		files[one.Name()] = file{about.Mode(), about.ModTime(), string(text)}
	}
	return files
}

const (
	wal = "PRAGMA journal_mode = WAL"
	// fifty comes before a statement that reads fifty rows of n. What they are
	// is more than SQLite keeps in memory here: it is in the file before the
	// change is over.
	fifty = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 50) "
)

// A release that does not read a file has not touched it: not a byte, not a
// mode, and nothing of what SQLite has beside it.
func TestAFileThatIsRefusedIsAsItWas(t *testing.T) {
	third := []string{"CREATE TABLE homes (id TEXT) STRICT", "PRAGMA user_version = 3", "INSERT INTO homes VALUES ('one')"}
	for what, one := range map[string]struct {
		by     func(*sql.DB)
		beside []string
		why    string
	}{
		"of layout 3, with a log that is not in it yet": {
			func(db *sql.DB) {
				does(t, db, wal)
				does(t, db, third[:2]...)
				does(t, db, "PRAGMA wal_checkpoint(TRUNCATE)", third[2])
			}, []string{"hostd.db-shm", "hostd.db-wal"}, "layout is 3, and this release reads 4",
		},
		"of a layout that is in its log alone": {
			func(db *sql.DB) { does(t, db, wal); does(t, db, third...) },
			[]string{"hostd.db-shm", "hostd.db-wal"}, "layout is 3, and this release reads 4",
		},
		"of layout 3, with no log": {
			func(db *sql.DB) { does(t, db, third...) }, nil, "layout is 3, and this release reads 4",
		},
		"of layout 3, in the middle of a change": {
			func(db *sql.DB) {
				does(t, db, third...)
				does(t, db, "PRAGMA cache_size = 1", "BEGIN IMMEDIATE", "PRAGMA user_version = 4", "CREATE TABLE more (x BLOB)", fifty+"INSERT INTO more SELECT randomblob(4000) FROM n")
			}, []string{"hostd.db-journal"}, "layout is 3, and this release reads 4",
		},
		"of a later layout": {
			func(db *sql.DB) { does(t, db, wal, "PRAGMA user_version = 5") },
			[]string{"hostd.db-shm", "hostd.db-wal"}, "layout is 5, and this release reads 4",
		},
		"of no layout, with a table": {
			func(db *sql.DB) { does(t, db, "CREATE TABLE theirs (x)") }, nil, "layout is 0, and this release reads 4",
		},
		"of no layout, with a table in its log": {
			func(db *sql.DB) { does(t, db, wal, "CREATE TABLE theirs (x)") },
			[]string{"hostd.db-shm", "hostd.db-wal"}, "layout is 0, and this release reads 4",
		},
		"of no layout, with a page and no table": {
			func(db *sql.DB) { does(t, db, "CREATE TABLE theirs (x)", "DROP TABLE theirs") }, nil, "layout is 0, and this release reads 4",
		},
	} {
		t.Run(what, func(t *testing.T) {
			path := left(t, one.by)
			was := folder(t, path)
			if beside := slices.Sorted(maps.Keys(was)); !slices.Equal(beside, append([]string{"hostd.db"}, one.beside...)) {
				t.Fatalf("there is %v", beside)
			}
			for name, file := range was {
				if len(file.text) == 0 {
					t.Fatalf("%s is empty", name)
				}
			}
			for range 2 {
				if _, err := New(path); err == nil || !strings.Contains(err.Error(), one.why) || !strings.Contains(err.Error(), path) {
					t.Errorf("it is refused: %v", err)
				}
				if is := folder(t, path); !reflect.DeepEqual(is, was) {
					t.Errorf("it is another: %v, and was %v", slices.Sorted(maps.Keys(is)), slices.Sorted(maps.Keys(was)))
				}
			}
		})
	}
	// What is no database, and a log that nothing is there of.
	for what, files := range map[string]map[string]string{
		"no database":          {"hostd.db": strings.Repeat("no database", 100)},
		"a log of what is not": {"hostd.db-wal": "something"},
		"a log of nothing":     {"hostd.db": "", "hostd.db-wal": "something"},
	} {
		path := filepath.Join(t.TempDir(), "hostd.db")
		for name, text := range files {
			writes(t, filepath.Join(filepath.Dir(path), name), text)
		}
		was := folder(t, path)
		if _, err := New(path); err == nil {
			t.Errorf("%s: it opened", what)
		}
		if is := folder(t, path); !reflect.DeepEqual(is, was) {
			t.Errorf("%s: there is %v, and was %v", what, is, was)
		}
	}
}

// The other way around: what is of this layout is opened with all that was
// written, also what a crash left in its log, and is its user's alone then.
func TestAFileOfThisLayoutOpensAsItWasLeft(t *testing.T) {
	add := fmt.Sprintf("INSERT INTO homes (id, host, state, uid_cyfrd, uid_teller, folder) VALUES ('%s', 'home-01.example', 'standby', 20002, 20003, '/srv/homes/01')", home(1).ID)
	want := home(1)
	want.State = Standby
	for what, by := range map[string]func(*sql.DB){
		"with a log": func(db *sql.DB) { does(t, db, wal, schema, add) },
		"with none":  func(db *sql.DB) { does(t, db, schema, add) },
	} {
		path := left(t, by)
		s := open(t, path)
		if got := rows(t, s); !reflect.DeepEqual(got, []Home{want}) {
			t.Errorf("%s: it holds %+v", what, got)
		}
		must(t, s.Add(home(2)))
		if about, err := os.Stat(path); err != nil || about.Mode() != 0o600 {
			t.Errorf("%s: it has mode %v, %v", what, about.Mode(), err)
		}
		var mode string
		if err := s.db.QueryRow("PRAGMA journal_mode").Scan(&mode); err != nil || mode != "wal" {
			t.Errorf("%s: its journal is %s, %v", what, mode, err)
		}
	}
	// A name that leads to it is as good, and so is what is beside the file.
	path := left(t, func(db *sql.DB) { does(t, db, wal, schema, add) })
	link := filepath.Join(t.TempDir(), "hostd.db")
	must(t, os.Symlink(path, link))
	if got := rows(t, open(t, link)); !reflect.DeepEqual(got, []Home{want}) {
		t.Errorf("by a link it holds %+v", got)
	}
}

// A node that ends as it makes the file finds none of it the next time.
func TestAFileThatWasBegunIsMadeAnew(t *testing.T) {
	for what, by := range map[string]func(*sql.DB){
		"with nothing in it": func(db *sql.DB) { must(t, db.Ping()) },
		"in the middle": func(db *sql.DB) {
			does(t, db, "PRAGMA cache_size = 1", "BEGIN IMMEDIATE", schema, fifty+"INSERT INTO nodes SELECT hex(randomblob(2000)) || i, '', 0, 0, 0, 0, 0, 0, 0, 0, '', 0, 0 FROM n")
		},
	} {
		path := left(t, by)
		if was := folder(t, path); what == "in the middle" && (len(was["hostd.db"].text) == 0 || len(was["hostd.db-journal"].text) == 0) {
			t.Fatalf("%s: there is %v", what, was)
		} else if len(was) == 0 {
			must(t, os.WriteFile(path, nil, 0o600))
		}
		s := open(t, path)
		if got := nodes(t, s); len(got) != 0 {
			t.Errorf("%s: it holds %d nodes", what, len(got))
		}
		must(t, s.Add(home(1)))
		must(t, s.Close())
		if got := rows(t, open(t, path)); !reflect.DeepEqual(got, []Home{home(1)}) {
			t.Errorf("%s: it holds %+v", what, got)
		}
	}
}

// One is told that another has it, and by that nothing is changed of what the
// other has open: neither the file nor that it has it, whatever this process
// reads and closes of it meanwhile.
func TestAFileThatAnotherHasIsNotLookedInto(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	must(t, s.Add(home(1)))
	was := folder(t, path)
	program, err := os.Executable()
	must(t, err)
	for range 2 {
		said, err := exec.Command(program, "open", path).CombinedOutput()
		if err == nil || !strings.Contains(string(said), ErrLocked.Error()) {
			t.Errorf("another opened it: %v, %s", err, said)
		}
		if _, err := New(path); !errors.Is(err, ErrLocked) {
			t.Errorf("it was opened twice: %v", err)
		}
		if is := folder(t, path); !reflect.DeepEqual(is, was) {
			t.Errorf("there is %v, and was %v", is, was)
		}
	}
	must(t, s.Close())
	if said, err := exec.Command(program, "open", path).CombinedOutput(); err != nil {
		t.Errorf("closed, another did not open it: %v, %s", err, said)
	}
}

// An earlier release has a file by SQLite's lock and by no other.
func TestAFileThatAnEarlierReleaseHasIsLocked(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	db, err := sql.Open("sqlite", path+"?_pragma=locking_mode(EXCLUSIVE)&_pragma=journal_mode(WAL)")
	must(t, err)
	defer db.Close()
	db.SetMaxOpenConns(1)
	does(t, db, "CREATE TABLE homes (id TEXT) STRICT", "PRAGMA user_version = 3")
	if _, err := New(path); !errors.Is(err, ErrLocked) {
		t.Errorf("it is refused: %v", err)
	}
	must(t, db.Close())
	if _, err := New(path); err == nil || errors.Is(err, ErrLocked) || !strings.Contains(err.Error(), "layout is 3") {
		t.Errorf("closed, it is refused: %v", err)
	}
}

// Many that begin at once are one after another, whoever makes the file.
func TestOfManyThatOpenANewFileEachHasItOrIsToldThatAnotherDoes(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	program, err := os.Executable()
	must(t, err)
	var all sync.WaitGroup
	failed := make([]error, 6)
	for i := range failed {
		all.Go(func() {
			if said, err := exec.Command(program, "open", path).CombinedOutput(); err != nil {
				failed[i] = errors.New(string(said))
			}
		})
	}
	all.Wait()
	had := 0
	for _, err := range failed {
		if err == nil {
			had++
		} else if !strings.Contains(err.Error(), ErrLocked.Error()) {
			t.Error(err)
		}
	}
	if had == 0 {
		t.Error("none had it")
	}
	must(t, open(t, path).Add(home(1)))
	if there := slices.Sorted(maps.Keys(folder(t, path))); !slices.Equal(there, []string{"hostd.db", "hostd.db-wal"}) {
		t.Errorf("there is %v", there)
	}
}
