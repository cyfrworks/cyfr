// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// errGone is of a log that is there and that no file is of. SQLite would delete
// it.
var errGone = errors.New("there is a log of it, and nothing that the log is of")

// another is why a file is not read that is there and is not of this layout.
func another(version int) error {
	return fmt.Errorf("its layout is %d, and this release reads %d", version, layout)
}

// holds opens the file at path, made empty when there is none, and has it be
// this process's until it is let go of (lets), or is ErrLocked. It is held
// before SQLite has any of it: of two that SQLite has take one file at once,
// each may be in the other's way, and neither gets it. And SQLite's own lock is
// lost as this process closes any descriptor of the file, which this is not.
func holds(path string) (*os.File, error) {
	file, err := os.OpenFile(path, os.O_RDWR, 0)
	if errors.Is(err, fs.ErrNotExist) {
		if logged, err := isLogged(path); err != nil {
			return nil, err
		} else if _, err := os.Stat(path); logged && errors.Is(err, fs.ErrNotExist) {
			return nil, errGone // And not of one that another made meanwhile.
		}
		// It is nobody else's to read from its first byte.
		file, err = os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	}
	if err != nil {
		return nil, err
	}
	if err := unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		if errors.Is(err, unix.EWOULDBLOCK) {
			err = ErrLocked
		}
		return nil, errors.Join(err, file.Close())
	}
	return file, nil
}

// lets lets go of the file. It says so, and does not leave it to the last
// descriptor: a program that is being started has them all for a moment.
func (s *Store) lets() error {
	return errors.Join(unix.Flock(int(s.file.Fd()), unix.LOCK_UN), s.file.Close())
}

func isLogged(path string) (bool, error) {
	about, err := os.Stat(path + "-wal")
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil
	}
	return err == nil && about.Size() > 0, err
}

// fits is an error unless the file is of this layout, or nothing is in it yet.
//
// SQLite has part of a file in what is beside it, its layout too, and brings
// that into the file as it opens or closes it, and be it to read. So it opens
// a copy, and the file is only read.
func fits(file *os.File) (err error) {
	// What is beside it is beside the file itself, by whatever name it came.
	path, err := filepath.EvalSymlinks(file.Name())
	if err != nil {
		return err
	}
	// Whoever has it by SQLite alone, as an earlier release does, writes nothing
	// in it meanwhile, or is writing now. It is held by the bytes that SQLite
	// holds a file by, which are past its end.
	const pending, bytes = 0x40000000, 512
	lock := unix.Flock_t{Type: unix.F_RDLCK, Whence: io.SeekStart, Start: pending, Len: bytes}
	if err := unix.FcntlFlock(file.Fd(), unix.F_OFD_SETLK, &lock); errors.Is(err, unix.EAGAIN) || errors.Is(err, unix.EACCES) {
		return ErrLocked
	} else if err != nil {
		return err
	}
	defer func() {
		lock.Type = unix.F_UNLCK
		err = errors.Join(err, unix.FcntlFlock(file.Fd(), unix.F_OFD_SETLK, &lock))
	}()

	// The copy is in the same folder, which is no more open to others than it.
	folder, err := os.MkdirTemp(filepath.Dir(path), "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, os.RemoveAll(folder)) }()
	copied := filepath.Join(folder, "copy")
	if err := copies(file, copied); err != nil {
		return err
	}
	for _, beside := range []string{"-wal", "-journal"} {
		one, err := os.Open(path + beside)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		if err := errors.Join(copies(one, copied+beside), one.Close()); err != nil {
			return err
		}
	}
	db, err := opens(copied, nil)
	if err != nil {
		return err
	}
	var version, pages int
	err = db.QueryRow("SELECT user_version, page_count FROM pragma_user_version, pragma_page_count").Scan(&version, &pages)
	if err := errors.Join(err, db.Close()); err != nil {
		return err
	}
	if version == layout {
		return nil
	}
	if version != 0 || pages > 0 {
		return another(version)
	}
	if logged, err := isLogged(path); err != nil || logged {
		return errors.Join(err, errGone)
	}
	return nil
}

func copies(from io.Reader, to string) error {
	file, err := os.OpenFile(to, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	_, err = io.Copy(file, from)
	return errors.Join(err, file.Close())
}
