// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"database/sql"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"syscall"

	"golang.org/x/sys/unix"
)

// errGone is of a log or a journal that is there and that no file is of. SQLite
// would delete it, and the last there is of the file with it.
var errGone = errors.New("there is a log or a journal of it, and nothing that this is of")

// another is why a file is not read that is there and is not of this layout.
func another(version int) error {
	return fmt.Errorf("its layout is %d, and this release reads %d", version, layout)
}

// errAnother is of a file that says it is of this layout and is not.
var errAnother = fmt.Errorf("it says that its layout is %d, and it is not as this release makes that", layout)

// place is where a file is on the disk, by whatever name it is known.
type place struct{ device, inode uint64 }

func placeOf(about fs.FileInfo) place {
	is := about.Sys().(*syscall.Stat_t)
	return place{is.Dev, is.Ino}
}

// ours are the files that this process has open. Closing another I/O
// descriptor of one releases SQLite's lock. The process checks this list
// first and opens one store at a time.
var ours = struct {
	sync.Mutex
	files map[place]bool
}{files: map[place]bool{}}

// destination follows links before a file or its journals are opened.
// The final name may be absent, but its parent directory must exist.
func destination(path string) (string, error) {
	if !filepath.IsAbs(path) {
		dir, err := os.Getwd()
		if err != nil {
			return "", err
		}
		path = dir + "/" + path
	}
	for range 40 {
		dir, name := filepath.Split(path)
		parent, err := filepath.EvalSymlinks(dir)
		if err != nil {
			return "", err
		}
		path = filepath.Join(parent, name)
		target, err := os.Readlink(path)
		switch {
		case errors.Is(err, unix.EINVAL), errors.Is(err, fs.ErrNotExist):
			return path, nil
		case err != nil:
			return "", err
		}
		path = target
		if !filepath.IsAbs(target) {
			path = parent + "/" + target
		}
	}
	return "", unix.ELOOP
}

func checkFile(path string, about fs.FileInfo) error {
	if !about.Mode().IsRegular() {
		return fmt.Errorf("%s is not a regular file", path)
	}
	if ours.files[placeOf(about)] {
		return ErrLocked
	}
	return nil
}

func checkEmptyLinks(about fs.FileInfo) error {
	if about.Size() == 0 && about.Sys().(*syscall.Stat_t).Nlink != 1 {
		return errors.New("the empty file must have a single link")
	}
	return nil
}

// openRegular checks ownership before opening for I/O. An O_PATH
// descriptor pins the inode across that check and does not release POSIX
// locks when closed. The I/O descriptor opens that same inode.
func openRegular(path string, flags int, check func(fs.FileInfo) error) (*os.File, error) {
	about, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	validate := func(about fs.FileInfo) error {
		if err := checkFile(path, about); err != nil {
			return err
		}
		if check != nil {
			return check(about)
		}
		return nil
	}
	if err := validate(about); err != nil {
		return nil, err
	}
	pin, err := os.OpenFile(path, unix.O_PATH, 0)
	if err != nil {
		return nil, err
	}
	defer pin.Close()
	about, err = pin.Stat()
	if err != nil {
		return nil, err
	}
	if err := validate(about); err != nil {
		return nil, err
	}
	fd, err := unix.Open(fmt.Sprintf("/proc/self/fd/%d", pin.Fd()), flags|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, &fs.PathError{Op: "open", Path: path, Err: err}
	}
	return os.NewFile(uintptr(fd), path), nil
}

// holds opens a file at its resolved path under both hostd's lock and the
// lock that keeps SQLite writers out. A new placeholder is private from
// its first byte.
func holds(path string) (*os.File, error) {
	file, err := openRegular(path, os.O_RDWR, checkEmptyLinks)
	if errors.Is(err, fs.ErrNotExist) {
		left, sidecarErr := isLeft(path)
		if sidecarErr != nil {
			return nil, sidecarErr
		}
		if left {
			if _, err := os.Lstat(path); errors.Is(err, fs.ErrNotExist) {
				return nil, errGone
			}
			return nil, ErrLocked
		}
		file, err = os.OpenFile(path, os.O_RDWR|os.O_CREATE|os.O_EXCL|unix.O_NONBLOCK, 0o600)
		if errors.Is(err, fs.ErrExist) {
			return nil, ErrLocked
		}
	}
	if err != nil {
		return nil, err
	}
	if err := locks(file); err != nil {
		return nil, errors.Join(err, file.Close())
	}
	if err := isStill(file, file.Name()); err != nil {
		return nil, errors.Join(err, lets(file))
	}
	if err := sqliteLock(file, unix.F_RDLCK); err != nil {
		return nil, errors.Join(err, lets(file))
	}
	return file, nil
}

// Idle has do done while no other process has the file at the path open, nor comes to have it,
// whatever is in the file, and also where there is none. It is ErrLocked where one has it.
func Idle(path string, do func() error) error {
	ours.Lock()
	defer ours.Unlock()
	path, err := destination(path)
	if err == nil {
		var file *os.File
		if file, err = openRegular(path, os.O_RDWR, nil); err == nil {
			if err = locks(file); err == nil {
				err = do()
			}
			return errors.Join(err, lets(file))
		}
	}
	if errors.Is(err, fs.ErrNotExist) {
		return do() // One that begins now makes it, and has no home.
	}
	return err
}

// Beside are the files that there are beside the one at the path and are of it, or of one
// that was there before.
func Beside(path string) (is []string) {
	for _, name := range []string{"-wal", "-journal", "-shm", "-wal.before", "-journal.before"} {
		if _, err := os.Lstat(path + name); err == nil {
			is = append(is, path+name)
		}
	}
	return is
}

// sqliteLock uses the byte range SQLite reserves for locking, past the end
// of the file. The read lock excludes writers through publication.
func sqliteLock(file *os.File, kind int16) error {
	const pending, bytes = 0x40000000, 512
	lock := unix.Flock_t{Type: kind, Whence: io.SeekStart, Start: pending, Len: bytes}
	err := unix.FcntlFlock(file.Fd(), unix.F_OFD_SETLK, &lock)
	if errors.Is(err, unix.EAGAIN) || errors.Is(err, unix.EACCES) {
		return ErrLocked
	}
	return err
}

func locks(file *os.File) error {
	err := unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB)
	if errors.Is(err, unix.EWOULDBLOCK) {
		return ErrLocked
	}
	return err
}

// isStill is ErrLocked where the file is not the one at path any more: another
// has put the one it made there (makes).
func isStill(file *os.File, path string) error {
	was, err := file.Stat()
	if err != nil {
		return err
	}
	if is, err := os.Lstat(path); err != nil || os.SameFile(was, is) {
		return err
	}
	return ErrLocked
}

// lets lets go of a file. It says so, and does not leave it to the last
// descriptor: a program that is being started has them all for a moment.
func lets(file *os.File) error {
	return errors.Join(unix.Flock(int(file.Fd()), unix.LOCK_UN), file.Close())
}

// beside are what SQLite has beside a file, with part of what is in it.
var beside = []string{"-wal", "-journal"}

// isLeft is whether any journal has data. Every existing sidecar must be
// a regular file that no store in this process has open.
func isLeft(path string) (bool, error) {
	left := false
	for _, one := range beside {
		name := path + one
		about, err := os.Stat(name)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return false, err
		}
		if err := checkFile(name, about); err != nil {
			return false, err
		}
		left = left || about.Size() > 0
	}
	return left, nil
}

func emptyAt(path string, about fs.FileInfo) error {
	if about.Size() != 0 {
		return ErrLocked
	}
	if err := checkEmptyLinks(about); err != nil {
		return err
	}
	left, err := isLeft(path)
	if err == nil && left {
		return errGone
	}
	return err
}

// fits checks the layout while the file is held against SQLite writers.
// Opening even a read-only database can replay a journal, so SQLite reads a
// copy of the file, and of its journals where they are its own (left).
func fits(file *os.File, left bool) (isNew bool, err error) {
	path := file.Name()
	about, err := file.Stat()
	if err != nil {
		return false, err
	}
	if err := checkFile(path, about); err != nil {
		return false, err
	}
	if about.Size() == 0 {
		return true, emptyAt(path, about)
	}
	if left {
		return false, reads(file, beside)
	}
	// What is beside one that is not known here is no part of it, and is looked at only for
	// why it is refused, as one of another layout says it in its log alone.
	err = reads(file, nil)
	if err != nil {
		if with := reads(file, beside); with != nil {
			err = with
		}
	}
	return false, err
}

// reads fails unless a copy of the file, with these beside it, is of this layout.
func reads(file *os.File, beside []string) error { return looks(file, beside, isOfThis) }

// looks has the question asked of a copy of the file, with these beside it: nothing of the
// file, nor of what is beside it, is changed by that.
func looks(file *os.File, beside []string, asks func(*sql.DB) error) error {
	path := file.Name()
	return aside(path, func(copied string) error {
		if err := copies(io.NewSectionReader(file, 0, 1<<62), copied); err != nil {
			return err
		}
		for _, name := range beside {
			one, err := openRegular(path+name, os.O_RDONLY, nil)
			if errors.Is(err, fs.ErrNotExist) {
				continue
			}
			if err != nil {
				return err
			}
			if err := errors.Join(copies(one, copied+name), one.Close()); err != nil {
				return err
			}
		}
		db, err := opens(copied, nil)
		if err != nil {
			return err
		}
		return errors.Join(asks(db), db.Close())
	})
}

// Owners is whose the homes are of which something may be kept here, by what hostd.db has
// written down. Of a home that is in none of these it has nothing.
type Owners struct {
	// Ours are this node's own, which nothing but a step of this node makes another's.
	Ours []string
	// Theirs are another node's, whether or not anything of them is here: this node stands by
	// for it or awaits it, its programs are here by that node's word, or it went from here and
	// has not come back.
	Theirs []string
	// Open are those with a row here that may be another node's by now, each with why.
	Open map[string]string
}

// ErrBefore is of a hostd.db that is not the one that was left here (runs): what it has
// written down was so before.
var ErrBefore = errors.New("hostd.db was put back, or hostd.run beside it is lost")

// OwnersIn is what the hostd.db at the path has written down, which whoever asks has idle
// (Idle), of this node by its id. Its error is one that says nothing of now: it is damaged or
// gone, or ErrBefore.
func OwnersIn(path, node string) (is Owners, err error) {
	said, err := numbersAt(numbersOf(path))
	if err != nil {
		return Owners{}, err
	}
	path, err = destination(path)
	if err != nil {
		return Owners{}, err
	}
	file, err := openRegular(path, os.O_RDONLY, nil)
	if err != nil {
		return Owners{}, err
	}
	defer file.Close()
	number, _, err := numbered(file, said)
	if err != nil {
		return Owners{}, err
	}
	with := beside
	if number == "" {
		with = nil // What is beside it is of another.
	}
	is.Open = map[string]string{}
	err = looks(file, with, func(db *sql.DB) error {
		if err := isOfThis(db); err != nil {
			return err
		}
		if number == "" {
			return ErrBefore
		}
		rows, err := db.Query("SELECT id, state, "+theirs+`, EXISTS (SELECT 1 FROM standbys WHERE home_id = homes.id AND standbys.state NOT IN ('taken', 'cleared')) FROM homes
			UNION SELECT home_id, '', 1, 0 FROM credentials WHERE node_id = ?1 AND home_id NOT IN (SELECT id FROM homes)
			UNION SELECT home_id, '', 1, 0 FROM (SELECT home_id, had, max(started_at) FROM (
				SELECT home_id, from_node AS had, started_at FROM transfers WHERE state = 'done'
				UNION ALL SELECT home_id, primary_node, started_at FROM standbys WHERE state = 'taken') GROUP BY home_id)
				WHERE had = ?1 AND home_id NOT IN (SELECT id FROM homes)
			ORDER BY 1`, node)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id string
			var state State
			var isTheirs, standsBy bool
			if err := rows.Scan(&id, &state, &isTheirs, &standsBy); err != nil {
				return err
			}
			switch why := (map[State]string{Moving: "it is on its way from one node to another", Removed: "it is removed, and something of it is still here",
				Barred: "it is barred, as one is that turned out to be another node's", Standby: "this node is taking it over"})[state]; {
			case isTheirs:
				is.Theirs = append(is.Theirs, id)
			case why != "":
				is.Open[id] = why
			case standsBy:
				is.Open[id] = "another node stands by for it, and may have taken it over"
			default:
				is.Ours = append(is.Ours, id)
			}
		}
		return rows.Err()
	})
	if err != nil {
		return Owners{}, err
	}
	return is, nil
}

// isOfThis is an error unless the database is of this layout: it says so, and
// all that is in it is as this release makes it. A PRAGMA is asked as one, and
// sqlite_schema is SQLite's own: a table may have any other name, and be read
// in the place of what is asked for.
func isOfThis(db *sql.DB) error {
	var version int
	if err := db.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
		return err
	}
	if version != layout {
		return another(version)
	}
	is, err := shape(db)
	if err != nil {
		return err
	}
	as, err := ofThis()
	if err == nil && !slices.Equal(is, as) {
		return errAnother
	}
	return err
}

// ofThis is the shape of what this release makes, which is one thing in each process.
var ofThis = sync.OnceValues(func() ([]string, error) {
	made, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		return nil, err
	}
	defer made.Close()
	made.SetMaxOpenConns(1) // Each has a database of its own.
	if _, err := made.Exec(schema); err != nil {
		return nil, err
	}
	return shape(made)
})

// shape is every table and index there is, as it was made.
func shape(db *sql.DB) (made []string, err error) {
	rows, err := db.Query("SELECT name || ': ' || sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY name")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var one string
		if err := rows.Scan(&one); err != nil {
			return nil, err
		}
		made = append(made, one)
	}
	return made, rows.Err()
}

// makes puts the whole database in the place of the empty file. Both files
// are held through rename, so no SQLite writer can change the placeholder
// between checking it and publishing the new database.
func (s *Store) makes() error {
	empty := s.file
	path := empty.Name()
	return aside(path, func(made string) error {
		db, err := opens(made, url.Values{"_pragma": {"journal_mode(WAL)", "synchronous(FULL)"}})
		if err != nil {
			return err
		}
		_, err = db.Exec(schema)
		if err := errors.Join(err, db.Close()); err != nil {
			return err
		}
		file, err := os.OpenFile(made, os.O_RDWR, 0)
		if err != nil {
			return err
		}
		if err := errors.Join(file.Chmod(0o600), file.Sync(), locks(file)); err != nil {
			return errors.Join(err, file.Close())
		}
		about, err := empty.Stat()
		if err != nil {
			return errors.Join(err, lets(file))
		}
		if err := emptyAt(path, about); err != nil {
			return errors.Join(err, lets(file))
		}
		if err := isStill(empty, path); err != nil {
			return errors.Join(err, lets(file))
		}
		if err := os.Rename(made, path); err != nil {
			return errors.Join(err, lets(file))
		}
		s.file = file
		return lets(empty)
	})
}

// aside has do be done with a file to be made in a folder of its own, which is
// gone after it. That is in the folder of the file at path, and is no more open
// to others.
func aside(path string, do func(string) error) error {
	folder, err := os.MkdirTemp(filepath.Dir(path), "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	return errors.Join(do(filepath.Join(folder, "hostd.db")), os.RemoveAll(folder))
}

func copies(from io.Reader, to string) error {
	file, err := os.OpenFile(to, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	_, err = io.Copy(file, from)
	return errors.Join(err, file.Close())
}
