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

// ours are the files that this process has open. SQLite's lock on one is gone
// as this process closes any descriptor of it, so it opens no other: a file is
// looked for here first, and one is opened at a time.
var ours = struct {
	sync.Mutex
	files map[place]bool
}{files: map[place]bool{}}

// holds opens the file at path, made empty when there is none, and has it be
// this process's until it is let go of (lets), or is ErrLocked. It is held
// before SQLite has any of it: of two that SQLite has take one file at once,
// each may be in the other's way, and neither gets it.
func holds(path string) (*os.File, error) {
	file, err := os.OpenFile(path, os.O_RDWR, 0)
	if errors.Is(err, fs.ErrNotExist) {
		if left, err := isLeft(path); err != nil {
			return nil, err
		} else if _, err := os.Stat(path); left && errors.Is(err, fs.ErrNotExist) {
			return nil, errGone // And not of one that another made meanwhile.
		}
		// It is nobody else's to read from its first byte.
		file, err = os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	}
	if err != nil {
		return nil, err
	}
	if err = locks(file); err == nil {
		err = isStill(file, path)
	}
	if err != nil {
		return nil, errors.Join(err, file.Close())
	}
	return file, nil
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
	if is, err := os.Stat(path); err != nil || os.SameFile(was, is) {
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

// isLeft is whether anything is in either of them.
func isLeft(path string) (bool, error) {
	for _, one := range beside {
		about, err := os.Stat(path + one)
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return false, err
		}
		if err == nil && about.Size() > 0 {
			return true, nil
		}
	}
	return false, nil
}

// fits is an error unless the file is of this layout, or is new: not a byte is
// in it, nor in what is beside it.
//
// SQLite has part of a file in what is beside it, its layout too, and brings
// that into the file as it opens or closes it, and be it to read. So it opens
// a copy, and the file is only read.
func fits(file *os.File) (isNew bool, err error) {
	// What is beside it is beside the file itself, by whatever name it came.
	path, err := filepath.EvalSymlinks(file.Name())
	if err != nil {
		return false, err
	}
	// Whoever has it by SQLite alone, as an earlier release does, writes nothing
	// in it meanwhile, or is writing now. It is held by the bytes that SQLite
	// holds a file by, which are past its end.
	const pending, bytes = 0x40000000, 512
	lock := unix.Flock_t{Type: unix.F_RDLCK, Whence: io.SeekStart, Start: pending, Len: bytes}
	if err := unix.FcntlFlock(file.Fd(), unix.F_OFD_SETLK, &lock); errors.Is(err, unix.EAGAIN) || errors.Is(err, unix.EACCES) {
		return false, ErrLocked
	} else if err != nil {
		return false, err
	}
	defer func() {
		lock.Type = unix.F_UNLCK
		err = errors.Join(err, unix.FcntlFlock(file.Fd(), unix.F_OFD_SETLK, &lock))
	}()

	about, err := file.Stat()
	if err != nil {
		return false, err
	}
	if about.Size() == 0 {
		left, err := isLeft(path)
		if err != nil {
			return false, err
		}
		if left {
			return false, errGone
		}
		return true, nil
	}
	return false, aside(path, func(copied string) error {
		if err := copies(file, copied); err != nil {
			return err
		}
		for _, name := range beside {
			one, err := os.Open(path + name)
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
		return errors.Join(isOfThis(db), db.Close())
	})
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
	made, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		return err
	}
	defer made.Close()
	made.SetMaxOpenConns(1) // Each has a database of its own.
	if _, err := made.Exec(schema); err != nil {
		return err
	}
	as, err := shape(made)
	if err == nil && !slices.Equal(is, as) {
		return errAnother
	}
	return err
}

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

// makes puts a file with every table in the place of the store's, which is
// empty, and has the store have that. It is whole before it is there, and held
// too: whatever ends this process, an empty file is there or a whole one.
func (s *Store) makes() error {
	path, err := filepath.EvalSymlinks(s.file.Name())
	if err != nil {
		return err
	}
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
		if err := os.Rename(made, path); err != nil {
			return errors.Join(err, lets(file))
		}
		empty := s.file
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
