// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"database/sql"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"syscall"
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

// torn is a file whose last change was being written as its writer ended: all
// of that is in it, and what was there before is in its journal.
func torn(t *testing.T, before []string, change ...string) (path string) {
	t.Helper()
	path = left(t, func(db *sql.DB) {
		var none, at string
		does(t, db, before...)
		must(t, db.QueryRow("PRAGMA database_list").Scan(&none, &none, &at))
		does(t, db, "PRAGMA cache_size = 1", "BEGIN IMMEDIATE")
		does(t, db, change...)
		does(t, db, "CREATE TABLE more (x BLOB)", fifty+"INSERT INTO more SELECT randomblob(4000) FROM n")
		journal, err := os.ReadFile(at + "-journal")
		must(t, err)
		does(t, db, "COMMIT")
		must(t, os.WriteFile(at+"-journal", journal, 0o600))
	})
	// It is torn: by itself it says what it was to be.
	alone := filepath.Join(t.TempDir(), "hostd.db")
	text, err := os.ReadFile(path)
	must(t, err)
	must(t, os.WriteFile(alone, text, 0o600))
	db, err := sql.Open("sqlite", alone)
	must(t, err)
	defer db.Close()
	var tables int
	if err := db.QueryRow("SELECT count(*) FROM sqlite_schema WHERE name = 'more'").Scan(&tables); err != nil || tables != 1 {
		t.Fatalf("it is not torn: %d, %v", tables, err)
	}
	return path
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
			}, []string{"hostd.db-shm", "hostd.db-wal"}, "layout is 3, and this release reads 12",
		},
		"of a layout that is in its log alone": {
			func(db *sql.DB) { does(t, db, wal); does(t, db, third...) },
			[]string{"hostd.db-shm", "hostd.db-wal"}, "layout is 3, and this release reads 12",
		},
		"of layout 3, with no log": {
			func(db *sql.DB) { does(t, db, third...) }, nil, "layout is 3, and this release reads 12",
		},
		"of layout 3, in the middle of a change": {
			func(db *sql.DB) {
				does(t, db, third...)
				does(t, db, "PRAGMA cache_size = 1", "BEGIN IMMEDIATE", "PRAGMA user_version = 12", "CREATE TABLE more (x BLOB)", fifty+"INSERT INTO more SELECT randomblob(4000) FROM n")
			}, []string{"hostd.db-journal"}, "layout is 3, and this release reads 12",
		},
		"of a later layout": {
			func(db *sql.DB) { does(t, db, wal, "PRAGMA user_version = 13") },
			[]string{"hostd.db-shm", "hostd.db-wal"}, "layout is 13, and this release reads 12",
		},
		"of no layout, with a table": {
			func(db *sql.DB) { does(t, db, "CREATE TABLE theirs (x)") }, nil, "layout is 0, and this release reads 12",
		},
		"of no layout, with a table in its log": {
			func(db *sql.DB) { does(t, db, wal, "CREATE TABLE theirs (x)") },
			[]string{"hostd.db-shm", "hostd.db-wal"}, "layout is 0, and this release reads 12",
		},
		"of no layout, with tables that say it has one": {
			func(db *sql.DB) {
				does(t, db, "CREATE TABLE pragma_user_version (user_version)", "INSERT INTO pragma_user_version VALUES (9)", "CREATE TABLE pragma_page_count (page_count)", "INSERT INTO pragma_page_count VALUES (0)")
			}, nil, "layout is 0, and this release reads 12",
		},
		"of layout 3, with tables in its log that say it is new": {
			func(db *sql.DB) {
				does(t, db, wal)
				does(t, db, third...)
				does(t, db, "CREATE TABLE pragma_user_version (user_version)", "INSERT INTO pragma_user_version VALUES (0)", "CREATE TABLE pragma_page_count (page_count)", "INSERT INTO pragma_page_count VALUES (0)")
			}, []string{"hostd.db-shm", "hostd.db-wal"}, "layout is 3, and this release reads 12",
		},
		"that says it is of this layout, and is another's": {
			func(db *sql.DB) { does(t, db, "CREATE TABLE theirs (x)", "PRAGMA user_version = 12") }, nil, "is not as this release makes that",
		},
		"that has a table more than this layout": {
			func(db *sql.DB) { does(t, db, schema, "CREATE TABLE theirs (x)") }, nil, "is not as this release makes that",
		},
		"of no layout, with a page and no table": {
			func(db *sql.DB) { does(t, db, "CREATE TABLE theirs (x)", "DROP TABLE theirs") }, nil, "layout is 0, and this release reads 12",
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
}

// What is no database is not one that is new, however little there is of it.
// A log or a journal is the last there is of a file that is gone or empty.
func TestWhatIsNoDatabaseAndWhatIsLeftOfOneAreAsTheyWere(t *testing.T) {
	third := []string{"CREATE TABLE homes (id TEXT) STRICT", "PRAGMA user_version = 3"}
	journal, err := os.ReadFile(torn(t, third, "PRAGMA user_version = 12") + "-journal")
	must(t, err)
	log, err := os.ReadFile(left(t, func(db *sql.DB) { does(t, db, wal); does(t, db, third...) }) + "-wal")
	must(t, err)
	if len(journal) < 1024 || string(journal[:4]) != "\xd9\xd5\x05\xf9" || len(log) < 1024 {
		t.Fatalf("they are of %d and of %d bytes", len(journal), len(log))
	}
	for what, one := range map[string]struct {
		files map[string]string
		gone  bool
	}{
		"text":                         {map[string]string{"hostd.db": strings.Repeat("no database", 100)}, false},
		"one byte":                     {map[string]string{"hostd.db": "x"}, false},
		"one byte that is nothing":     {map[string]string{"hostd.db": "\x00"}, false},
		"a page of nothing":            {map[string]string{"hostd.db": strings.Repeat("\x00", 4096)}, false},
		"a name and no more":           {map[string]string{"hostd.db": "SQLite format 3\x00"}, false},
		"a journal, and no file":       {map[string]string{"hostd.db-journal": string(journal)}, true},
		"a journal, and an empty file": {map[string]string{"hostd.db": "", "hostd.db-journal": string(journal)}, true},
		"a log, and no file":           {map[string]string{"hostd.db-wal": string(log)}, true},
		"a log, and an empty file":     {map[string]string{"hostd.db": "", "hostd.db-wal": string(log)}, true},
		"both, and an empty file":      {map[string]string{"hostd.db": "", "hostd.db-wal": string(log), "hostd.db-journal": string(journal)}, true},
	} {
		path := filepath.Join(t.TempDir(), "hostd.db")
		for name, text := range one.files {
			writes(t, filepath.Join(filepath.Dir(path), name), text)
		}
		was := folder(t, path)
		if _, err := New(path); err == nil || errors.Is(err, errGone) != one.gone {
			t.Errorf("%s: %v", what, err)
		}
		if is := folder(t, path); !reflect.DeepEqual(is, was) {
			t.Errorf("%s: there is %v, and was %v", what, is, was)
		}
	}
	// What cannot be looked at is said to be that, and is not gone.
	for _, name := range beside {
		for _, empty := range []bool{true, false} {
			path := filepath.Join(t.TempDir(), "hostd.db")
			must(t, os.Symlink(path+name, path+name))
			if empty {
				writes(t, path, "")
			}
			if _, err := New(path); !errors.Is(err, syscall.ELOOP) || errors.Is(err, errGone) {
				t.Errorf("%s cannot be looked at, and beside it is an empty file: %v: %v", name, empty, err)
			}
			if _, err := os.Stat(path); (err == nil) != empty {
				t.Errorf("%s cannot be looked at, and a file was made or taken away: %v", name, err)
			}
		}
	}
}

// A change that was being written as its writer ended is undone before it is
// looked at what the file is. That is so of a file by another release: one that this
// makes has a log, and never a journal, so what is beside one that is not known here
// is none of it. Either is refused, and as it was.
func TestAFileIsWhatItWasBeforeAChangeThatIsNotWhole(t *testing.T) {
	for why, path := range map[string]string{
		"layout is 3, and this release reads 12":  torn(t, []string{"CREATE TABLE homes (id TEXT) STRICT", "PRAGMA user_version = 3"}, "PRAGMA user_version = 12"),
		"layout is 13, and this release reads 12": torn(t, []string{schema}, "PRAGMA user_version = 13"),
	} {
		was := folder(t, path)
		if _, err := New(path); err == nil || !strings.Contains(err.Error(), why) {
			t.Errorf("it is refused: %v, and not since its %s", err, why)
		}
		if is := folder(t, path); !reflect.DeepEqual(is, was) {
			t.Error("it is another")
		}
	}
}

// crashed is what there is of the file and beside it as whoever has it open ends at once,
// after change: in a folder of its own.
func crashed(t *testing.T, change func(*Store)) (path string) {
	t.Helper()
	from, to := t.TempDir(), t.TempDir()
	s := open(t, filepath.Join(from, "hostd.db"))
	change(s)
	there, err := os.ReadDir(from)
	must(t, err)
	for _, one := range there {
		text, err := os.ReadFile(filepath.Join(from, one.Name()))
		must(t, err)
		writes(t, filepath.Join(to, one.Name()), string(text))
	}
	must(t, s.Close())
	return filepath.Join(to, "hostd.db")
}

// The other way around: what is of this layout is opened with all that was
// written, also what a crash left in its log, and is its user's alone then.
func TestAFileOfThisLayoutOpensAsItWasLeft(t *testing.T) {
	adds := func(s *Store) { must(t, s.Add(home(1))) }
	logged := crashed(t, adds)
	if about, err := os.Stat(logged + "-wal"); err != nil || about.Size() == 0 {
		t.Fatalf("a crash leaves no log: %v", err)
	}
	for what, path := range map[string]string{
		"with a log": logged,
		"with none": left(t, func(db *sql.DB) {
			does(t, db, schema, fmt.Sprintf("INSERT INTO homes (id, host, state, uid_cyfrd, uid_teller, folder) VALUES ('%s', 'home-01.example', 'removed', 20002, 20003, '/srv/homes/01')", home(1).ID))
		}),
	} {
		want := home(1)
		if what == "with none" {
			want.State = Removed
		}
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
	// A name that leads to it is as good, and so is what is beside the file. What was left
	// here is said beside the name.
	path := crashed(t, adds)
	link := filepath.Join(t.TempDir(), "hostd.db")
	must(t, errors.Join(os.Symlink(path, link), os.Rename(numbersOf(path), numbersOf(link))))
	if got := rows(t, open(t, link)); !reflect.DeepEqual(got, []Home{home(1)}) {
		t.Errorf("by a link it holds %+v", got)
	}
}

// A node may end at any moment as it makes the file. What is there then is an
// empty file, with the one that was being made in a folder beside it, or that
// one in its place, which has no log yet.
func TestAFileThatWasBegunIsMadeAnew(t *testing.T) {
	for what, begun := range map[string]func(path string){
		"nothing":       func(string) {},
		"an empty file": func(path string) { writes(t, path, "") },
		"an empty file, and empty ones beside it": func(path string) {
			writes(t, path, "")
			writes(t, path+"-wal", "")
			writes(t, path+"-journal", "")
		},
		"one that is made in part": func(path string) {
			writes(t, path, "")
			must(t, os.Mkdir(filepath.Join(filepath.Dir(path), ".hostd.db.1"), 0o700))
			writes(t, filepath.Join(filepath.Dir(path), ".hostd.db.1", "hostd.db"), "SQLite format 3")
			writes(t, filepath.Join(filepath.Dir(path), ".hostd.db.1", "hostd.db-journal"), "something")
		},
		"one that is made": func(path string) {
			db, err := sql.Open("sqlite", path)
			must(t, err)
			does(t, db, schema)
			must(t, db.Close())
		},
		"a name that leads to an empty file": func(path string) {
			empty := filepath.Join(t.TempDir(), "elsewhere.db")
			writes(t, empty, "")
			must(t, os.Symlink(empty, path))
		},
		"a name that leads to none": func(path string) { must(t, os.Symlink(filepath.Join(t.TempDir(), "elsewhere.db"), path)) },
	} {
		path := filepath.Join(t.TempDir(), "hostd.db")
		begun(path)
		link, _ := os.Readlink(path)
		s, err := New(path)
		if err != nil {
			t.Errorf("%s: %v", what, err)
			continue
		}
		must(t, s.Add(home(1)))
		must(t, s.Close())
		if got := rows(t, open(t, path)); !reflect.DeepEqual(got, []Home{home(1)}) {
			t.Errorf("%s: it holds %+v", what, got)
		}
		if is, _ := os.Readlink(path); is != link {
			t.Errorf("%s: the name led to %q, and leads to %q", what, link, is)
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
	for range 2 {
		said, err := asAnother("open", path)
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
	if said, err := asAnother("open", path); err != nil {
		t.Errorf("closed, another did not open it: %v, %s", err, said)
	}
}

// Whoever opened the empty file, and holds it only once another has put a whole
// one in its place, holds what nothing leads to any more.
func TestAFileThatAnotherHasReplacedIsNotTheOneAtItsPath(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	writes(t, path, "")
	empty, err := os.OpenFile(path, os.O_RDWR, 0)
	must(t, err)
	defer empty.Close()
	must(t, isStill(empty, path))
	s := open(t, path)
	must(t, locks(empty))
	if err := isStill(empty, path); !errors.Is(err, ErrLocked) {
		t.Errorf("it is the one at the path: %v", err)
	}
	must(t, isStill(s.file, path))
}

// It is there with every table and with nothing beside it, and is one that has
// a log: SQLite has no more to change in it that could be cut off.
func TestAFileIsPutInItsPlaceWhole(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	file, err := holds(path)
	must(t, err)
	s := &Store{file: file}
	must(t, s.makes())
	is := folder(t, path)
	if len(is) != 1 || is["hostd.db"].mode != 0o600 || len(is["hostd.db"].text) < 4096 || is["hostd.db"].text[18:20] != "\x02\x02" {
		t.Errorf("there is %v, of mode %v", slices.Sorted(maps.Keys(is)), is["hostd.db"].mode)
	}
	must(t, lets(s.file))
	must(t, open(t, path).Add(home(1)))
}

func TestSQLiteCannotWriteToThePlaceholderBeforePublication(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	empty, err := holds(path)
	must(t, err)
	s := &Store{file: empty}
	t.Cleanup(func() { lets(s.file) })
	fresh, err := fits(empty, false)
	if !fresh || err != nil {
		t.Fatalf("empty file answered %v, %v", fresh, err)
	}

	// A separate SQLite process tries to commit after the layout check,
	// while the placeholder is still the file at path.
	if said, err := asAnother("write", path); err == nil || !strings.Contains(string(said), "SQLITE_BUSY") {
		t.Fatalf("the SQLite writer was not locked out: %v, %s", err, said)
	}
	about, err := os.Stat(path)
	must(t, err)
	if about.Size() != 0 {
		t.Fatalf("the writer left %d bytes in the placeholder", about.Size())
	}
	must(t, s.makes())
	if err := isStill(empty, path); !errors.Is(err, os.ErrClosed) {
		t.Errorf("the old descriptor remains open: %v", err)
	}
	must(t, lets(s.file))
	must(t, open(t, path).Add(home(1)))
}

func TestThePlaceholderIsCheckedAgainBeforePublication(t *testing.T) {
	for name, change := range map[string]func(*testing.T, string){
		"bytes arrived": func(t *testing.T, path string) { writes(t, path, "what was written") },
		"another name":  func(t *testing.T, path string) { must(t, os.Link(path, path+".link")) },
		"a journal":     func(t *testing.T, path string) { writes(t, path+"-journal", "what was written") },
		"another file": func(t *testing.T, path string) {
			must(t, os.Rename(path, path+".before"))
			writes(t, path, "")
		},
	} {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "hostd.db")
			empty, err := holds(path)
			must(t, err)
			s := &Store{file: empty}
			defer func() { lets(s.file) }()
			fresh, err := fits(empty, false)
			if !fresh || err != nil {
				t.Fatalf("empty file answered %v, %v", fresh, err)
			}
			change(t, path)
			before := folder(t, path)
			if err := s.makes(); err == nil {
				t.Fatal("the changed placeholder was replaced")
			}
			if got := folder(t, path); !reflect.DeepEqual(got, before) {
				t.Errorf("the refused publication changed the files: %v", slices.Sorted(maps.Keys(got)))
			}
		})
	}
}

func TestASidecarLinkedToAnOpenStoreKeepsItsLock(t *testing.T) {
	live := filepath.Join(t.TempDir(), "live.db")
	s := open(t, live)
	must(t, s.Add(home(1)))
	for _, name := range beside {
		t.Run(name, func(t *testing.T) {
			path := left(t, func(db *sql.DB) { does(t, db, "CREATE TABLE old (value TEXT)", "PRAGMA user_version = 3") })
			must(t, os.Link(live, path+name))
			if refused, err := New(path); !errors.Is(err, ErrLocked) {
				if refused != nil {
					refused.Close()
				}
				t.Errorf("the sidecar was not refused as locked: %v", err)
			}
			if said, err := asAnother("begin", live); err == nil || !strings.Contains(string(said), "SQLITE_BUSY") {
				t.Fatalf("the open store lost its SQLite lock: %v, %s", err, said)
			}
		})
	}
}

func TestAnEmptyFileWithTwoNamesIsRefused(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	writes(t, path, "")
	other := path + ".link"
	must(t, os.Link(path, other))
	if s, err := New(path); err == nil {
		s.Close()
		t.Fatal("the empty linked file was opened")
	}
	first, err := os.Stat(path)
	must(t, err)
	second, err := os.Stat(other)
	must(t, err)
	if first.Size() != 0 || !os.SameFile(first, second) {
		t.Fatal("the two names no longer lead to the same empty file")
	}
}

func TestANonRegularDatabaseOrSidecarIsRefusedUntouched(t *testing.T) {
	for _, c := range []struct {
		name, suffix string
		existing     bool
	}{
		{"database", "", false},
		{"wal of an existing database", "-wal", true},
		{"journal of an existing database", "-journal", true},
		{"wal without a database", "-wal", false},
		{"journal without a database", "-journal", false},
	} {
		t.Run(c.name, func(t *testing.T) {
			var path string
			if c.existing {
				path = left(t, func(db *sql.DB) { does(t, db, schema) })
			} else {
				path = filepath.Join(t.TempDir(), "hostd.db")
			}
			fifo := path + c.suffix
			must(t, syscall.Mkfifo(fifo, 0o600))
			before, err := os.Lstat(fifo)
			must(t, err)
			if said, err := asAnother("open", path); err == nil || !strings.Contains(string(said), "not a regular file") {
				t.Fatalf("the FIFO was not promptly refused: %v, %s", err, said)
			}
			after, err := os.Lstat(fifo)
			must(t, err)
			if !os.SameFile(before, after) || after.Mode()&os.ModeNamedPipe == 0 {
				t.Fatal("the FIFO was replaced")
			}
			if c.suffix != "" && !c.existing {
				if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("a database was made beside the FIFO: %v", err)
				}
			}
		})
	}
}

func TestADanglingLinkWithAnOrphanedSidecarCreatesNothing(t *testing.T) {
	for _, name := range beside {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			target := filepath.Join(dir, "target", "hostd.db")
			must(t, os.Mkdir(filepath.Dir(target), 0o700))
			writes(t, target+name, "part of the database")
			path := filepath.Join(dir, "link")
			must(t, os.Symlink("hop", path))
			must(t, os.Symlink("target/hostd.db", filepath.Join(dir, "hop")))
			before := folder(t, target)
			if s, err := New(path); !errors.Is(err, errGone) {
				if s != nil {
					s.Close()
				}
				t.Errorf("the orphaned sidecar was not refused: %v", err)
			}
			if got := folder(t, target); !reflect.DeepEqual(got, before) {
				t.Errorf("the target's directory changed: %v", slices.Sorted(maps.Keys(got)))
			}
		})
	}
}

func TestALoopOfLinksIsRefused(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "link")
	must(t, os.Symlink("hop", path))
	must(t, os.Symlink("link", filepath.Join(dir, "hop")))
	if _, err := New(path); !errors.Is(err, syscall.ELOOP) {
		t.Errorf("the symlink loop was not refused: %v", err)
	}
}

// Another that comes while one is being opened opens nothing of it before that
// is over: whatever it closed would take the lock from the first.
func TestAFileIsOpenedByOneAtATime(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	must(t, open(t, path).Close())
	opened := make(chan *Store, 1)
	ours.Lock()
	go func() {
		s, err := New(path)
		if err != nil {
			t.Error(err)
		}
		opened <- s
	}()
	select {
	case s := <-opened:
		opened <- s
		t.Error("it was opened beside another")
	case <-time.After(100 * time.Millisecond):
	}
	ours.Unlock()
	if s := <-opened; s != nil {
		must(t, s.Close())
	}
}

// SQLite's own lock is what others than cyfr-hostd go by, and a process loses
// that with any descriptor of the file that it closes. So one that asks for a
// file twice opens none, by whatever name it asks.
func TestAFileThatIsOpenedTwiceIsLockedStill(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	begins := func() string {
		said, _ := asAnother("begin", path)
		return strings.TrimSpace(string(said))
	}
	isLocked := func(what string) {
		t.Helper()
		if said := begins(); !strings.Contains(said, "SQLITE_BUSY") {
			t.Errorf("%s, another began to write in it: %q", what, said)
		}
	}
	var s *Store
	// The first time there is no file, and then there is one.
	for range 8 {
		if s != nil {
			must(t, s.Close())
			s = nil
		}
		var all sync.WaitGroup
		stores, failed := make([]*Store, 8), make([]error, 8)
		for i := range stores {
			all.Go(func() { stores[i], failed[i] = New(path) })
		}
		all.Wait()
		for i, one := range stores {
			if one != nil && s != nil {
				t.Fatal("two have it")
			} else if one != nil {
				s = one
				defer s.Close()
			} else if !errors.Is(failed[i], ErrLocked) {
				t.Errorf("it is refused: %v", failed[i])
			}
		}
		if s == nil {
			t.Fatal("none has it")
		}
		isLocked("asked for by many at once")
	}
	link, same := filepath.Join(t.TempDir(), "link"), filepath.Join(filepath.Dir(path), "same")
	must(t, errors.Join(os.Symlink(path, link), os.Link(path, same)))
	for _, name := range []string{path, link, same, filepath.Dir(path) + "/./hostd.db"} {
		if _, err := New(name); !errors.Is(err, ErrLocked) {
			t.Errorf("by %s: %v", name, err)
		}
		isLocked("asked for by " + name)
	}
	must(t, s.Add(home(1)))
	isLocked("written in")

	// Closed, it is anybody's, and this process's again.
	must(t, s.Close())
	if said := begins(); said != "" {
		t.Errorf("closed, another cannot begin: %q", said)
	}
	if got := rows(t, open(t, path)); len(got) != 1 {
		t.Errorf("it holds %+v", got)
	}
	isLocked("opened again")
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
	var all sync.WaitGroup
	failed := make([]error, 6)
	for i := range failed {
		all.Go(func() {
			if said, err := asAnother("open", path); err != nil {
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
	if there := slices.Sorted(maps.Keys(folder(t, path))); !slices.Equal(there, []string{"hostd.db", "hostd.db-wal", "hostd.run"}) {
		t.Errorf("there is %v", there)
	}
}

// Whose a home is the file alone says, and of a home that may have become another node's without
// a step of this one it says that. One that is not the file that was left here says nothing.
func TestWhoseAHomeIsByTheFile(t *testing.T) {
	const here, there = "0123456789abcdef0123456789abcdef", "fedcba9876543210fedcba9876543210"
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	states := []State{Closed, Waking, Open, Draining, Barred, Moving, Removed, Standby, Moving, Closed, Standby}
	for n := range states {
		must(t, s.Add(home(n+1)))
	}
	must(t, s.Close())
	db, err := sql.Open("sqlite", path)
	must(t, err)
	for n, state := range states {
		does(t, db, fmt.Sprintf("UPDATE homes SET state = '%s' WHERE id = '%s'", state, home(n+1).ID))
	}
	stands := "INSERT INTO standbys (id, home_id, host, primary_node, standby_node, state, pinned_version, started_at) VALUES ('%d', '%s', 'a.example', '%s', '%s', '%s', '%s', 1)"
	placed := "INSERT INTO credentials VALUES ('%s', '%s', '%s', 0, 1, 1, 0, 0)"
	does(t, db,
		fmt.Sprintf(stands, 8, home(8).ID, there, here, "standing", ""),
		fmt.Sprintf("INSERT INTO transfers (id, home_id, host, from_node, to_node, state, started_at) VALUES ('to', '%s', 'a.example', '%s', '%s', 'preparing', 1)", home(9).ID, there, here),
		fmt.Sprintf(stands, 10, home(10).ID, here, there, "named", ""),
		fmt.Sprintf(stands, 11, home(11).ID, there, here, "taking", "1"),
		// By the word of another node here, by this one's there, and of one that is this node's own by now.
		fmt.Sprintf(placed, home(20).ID, here, there), fmt.Sprintf(placed, home(21).ID, there, here), fmt.Sprintf(placed, home(1).ID, here, there))
	// Homes that have no row: one went from here, one did and came back, one went and came and went,
	// one was taken over, and one did not go.
	moves := "INSERT INTO transfers (id, home_id, host, from_node, to_node, state, started_at) VALUES ('%s', '%s', 'a.example', '%s', '%s', '%s', %d)"
	does(t, db,
		fmt.Sprintf(moves, "30", home(30).ID, here, there, "done", 1),
		fmt.Sprintf(moves, "31a", home(31).ID, here, there, "done", 1), fmt.Sprintf(moves, "31b", home(31).ID, there, here, "done", 2),
		fmt.Sprintf(moves, "32a", home(32).ID, here, there, "done", 1), fmt.Sprintf(moves, "32b", home(32).ID, there, here, "done", 2), fmt.Sprintf(moves, "32c", home(32).ID, here, there, "done", 3),
		fmt.Sprintf(stands, 33, home(33).ID, here, there, "taken", ""),
		fmt.Sprintf(moves, "34", home(34).ID, here, there, "abandoned", 1))
	must(t, db.Close())

	before := folder(t, path)
	is, err := OwnersIn(path, here)
	must(t, err)
	if want := []string{home(1).ID, home(2).ID, home(3).ID, home(4).ID}; !slices.Equal(is.Ours, want) {
		t.Errorf("this node's own are %q, and not %q", is.Ours, want)
	}
	if want := []string{home(8).ID, home(9).ID, home(20).ID, home(30).ID, home(32).ID, home(33).ID}; !slices.Equal(is.Theirs, want) {
		t.Errorf("another node's are %q, and not %q", is.Theirs, want)
	}
	if want := []string{home(5).ID, home(6).ID, home(7).ID, home(10).ID, home(11).ID}; !slices.Equal(slices.Sorted(maps.Keys(is.Open)), want) {
		t.Errorf("not known are %q, and not %q", is.Open, want)
	}
	if after := folder(t, path); !reflect.DeepEqual(after, before) {
		t.Errorf("the file was touched: %v, and not %v", after, before)
	}

	says := func(what string, want error) {
		t.Helper()
		if is, err := OwnersIn(path, here); err == nil || want != nil && !errors.Is(err, want) || !reflect.DeepEqual(is, Owners{}) {
			t.Errorf("one that %s says %+v, %v", what, is, err)
		}
	}
	// As a backup does that is put back, and the next one that opens it has not yet seen.
	backup, err := os.ReadFile(path)
	must(t, err)
	must(t, open(t, path).Close())
	must(t, os.WriteFile(path, backup, 0o600))
	says("was put back", ErrBefore)
	writes(t, path, strings.Repeat("no database ", 400))
	says("is damaged", nil)
	must(t, os.Remove(path))
	says("is gone", fs.ErrNotExist)
}
