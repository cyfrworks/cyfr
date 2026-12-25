// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// here is a host whose homes are this user's, and one new home of it.
func here(t *testing.T) (*Host, store.Home) {
	t.Helper()
	return &Host{OneUser: true}, store.Home{ID: "one", Folder: filepath.Join(t.TempDir(), "homes", "one"), UIDCyfrd: 20000, UIDTeller: 20001}
}

func TestAHomesFoldersAreEachItsUsersAlone(t *testing.T) {
	h, home := here(t)
	// Whatever this process takes away of a mode, they have the whole of it.
	defer syscall.Umask(syscall.Umask(0o077))
	if err := h.Make(home); err != nil {
		t.Fatal(err)
	}
	for path, mode := range map[string]fs.FileMode{
		"..": 0o711, ".": 0o711, "home": 0o700, "teller": 0o700, "run": 0o770 | fs.ModeSticky,
	} {
		about, err := os.Lstat(filepath.Join(home.Folder, path))
		if err != nil {
			t.Fatal(err)
		}
		if about.Mode() != mode|fs.ModeDir {
			t.Errorf("%s has mode %v", path, about.Mode())
		}
	}
	if err := place(home.Folder).check(h.owners(home)); err != nil {
		t.Error(err)
	}
	if err := h.Make(home); err == nil {
		t.Error("it was made over another")
	}
	if err := h.Unmake(home); err != nil {
		t.Error(err)
	}
	if _, err := os.Lstat(home.Folder); !os.IsNotExist(err) {
		t.Errorf("it is there still: %v", err)
	}
}

func TestEachFolderIsItsOwnersByNumber(t *testing.T) {
	home := store.Home{UIDCyfrd: 20000, UIDTeller: 20001}
	uid, gid := os.Geteuid(), os.Getegid()
	want := map[string][2]int{
		"/srv/homes/one": {uid, gid}, "/srv/homes/one/home": {20000, 20000},
		"/srv/homes/one/teller": {20001, 20000}, "/srv/homes/one/run": {uid, 20000},
	}
	for _, one := range place("/srv/homes/one").folders((&Host{}).owners(home)) {
		if got := [2]int{one.uid, one.group}; got != want[one.path] {
			t.Errorf("%s is of %v", one.path, got)
		}
		delete(want, one.path)
	}
	if len(want) != 0 {
		t.Errorf("there is no %v", want)
	}
}

func TestAHomeWhoseFoldersAreNotAsTheyWereMadeIsNotStarted(t *testing.T) {
	for what, change := range map[string]func(place) error{
		"open to another user":     func(p place) error { return os.Chmod(p.home(), 0o750) },
		"the teller's open too":    func(p place) error { return os.Chmod(p.teller(), 0o711) },
		"sockets anybody can take": func(p place) error { return os.Chmod(p.run(), 0o770) },
		"one that is gone":         func(p place) error { return os.Remove(p.teller()) },
		"a link in the place of one": func(p place) error {
			if err := os.Remove(p.home()); err != nil {
				return err
			}
			return os.Symlink(p.teller(), p.home())
		},
	} {
		h, home := here(t)
		if err := h.Make(home); err != nil {
			t.Fatal(err)
		}
		if err := change(place(home.Folder)); err != nil {
			t.Fatal(err)
		}
		if p, err := h.Start(home); err == nil {
			t.Errorf("%s: it started: %v", what, p)
		}
	}
	// And one that is another user's.
	h, home := here(t)
	if err := h.Make(home); err != nil {
		t.Fatal(err)
	}
	by := h.owners(home)
	by.teller++
	if err := place(home.Folder).check(by); err == nil || !strings.Contains(err.Error(), "is of user") {
		t.Errorf("one that is another user's: %v", err)
	}
}

func TestAHomeThatCannotHaveItsSocketsIsNotMade(t *testing.T) {
	h, home := here(t)
	home.Folder = filepath.Join(filepath.Dir(home.Folder), strings.Repeat("a", 107))
	if err := h.Make(home); err == nil || !strings.Contains(err.Error(), "longer") {
		t.Errorf("it was made: %v", err)
	}
	if _, err := os.Lstat(home.Folder); !os.IsNotExist(err) {
		t.Errorf("it left its folder: %v", err)
	}
}

func TestAHomesSocketIsThisUsersAloneAndListensBeforeAnybodyServesIt(t *testing.T) {
	defer syscall.Umask(syscall.Umask(0))
	path := filepath.Join(t.TempDir(), "http.sock")
	// One that a killed home left is in nobody's way.
	left, err := listen(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := left.Close(); err != nil {
		t.Fatal(err)
	}
	socket, err := listen(path)
	if err != nil {
		t.Fatal(err)
	}
	about, err := os.Lstat(path)
	if err != nil || about.Mode() != fs.ModeSocket|0o600 {
		t.Errorf("it has mode %v, %v", about.Mode(), err)
	}
	// Whoever comes waits, and is there once somebody serves it.
	early, err := net.Dial("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer early.Close()
	if _, err := early.Write([]byte("early")); err != nil {
		t.Fatal(err)
	}
	served, err := net.FileListener(socket)
	if err != nil {
		t.Fatal(err)
	}
	conn, err := served.Accept()
	if err != nil {
		t.Fatal(err)
	}
	said := make([]byte, 5)
	if _, err := conn.Read(said); err != nil || string(said) != "early" {
		t.Errorf("it had said %q, %v", said, err)
	}
	conn.Close()
	// With nobody left who listens, nobody is let wait.
	if served.Close(); socket.Close() != nil {
		t.Error("it did not close")
	}
	if conn, err := net.Dial("unix", path); err == nil {
		conn.Close()
		t.Error("it is listened at still")
	}
	if _, err := listen(filepath.Dir(path)); err == nil {
		t.Error("it took the place of a folder with something in it")
	}
}
