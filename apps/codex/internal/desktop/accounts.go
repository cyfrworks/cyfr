// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/shell"
)

// Accounts is the CYFR app's folder (shell.AppDir): accounts/<identifier>/
// for each account signed in on this computer, its key's record
// (holder.json) and its list of CYFRs (homes.json); current, the identifier
// of the one signed in, absent with nobody signed in; and new/, the key and
// the attempt of an account the app is making or adding itself to
// (shell.SignIn). current is written last as an account signs in and removed
// first as it signs out, so a crash in between leaves nobody signed in, and
// signing out leaves the account's folder for its return. A folder with no
// holder.json is of an account whose last key here was taken off it (drop).
type Accounts string

func (a Accounts) folder(identifier string) string {
	return filepath.Join(string(a), "accounts", identifier)
}

// record is identifier's key's record, and homes its list of CYFRs.
func (a Accounts) record(identifier string) string {
	return filepath.Join(a.folder(identifier), "holder.json")
}

func (a Accounts) homes(identifier string) shell.Homes {
	return shell.Homes(filepath.Join(a.folder(identifier), "homes.json"))
}

// making is the record of the key new/ holds, its folder made.
func (a Accounts) making() (string, error) {
	dir := filepath.Join(string(a), "new")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	return filepath.Join(dir, "holder.json"), nil
}

func (a Accounts) currentFile() string { return filepath.Join(string(a), "current") }

// current is the account signed in, or nil: the one current names, as its
// folder keeps it.
func (a Accounts) current() (*holder.Record, error) {
	raw, err := os.ReadFile(a.currentFile())
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	identifier := strings.TrimSpace(string(raw))
	if !account.IsIdentifier(identifier) {
		return nil, fmt.Errorf("%s names no account", a.currentFile())
	}
	return a.load(identifier)
}

// load is identifier's key's record, which names it.
func (a Accounts) load(identifier string) (*holder.Record, error) {
	rec, err := holder.Load(a.record(identifier))
	if err == nil && rec.Identifier != identifier {
		err = fmt.Errorf("%s is another account's key", a.record(identifier))
	}
	if err != nil {
		return nil, err
	}
	return rec, nil
}

// kept is the key's record of every account kept here that can be read.
func (a Accounts) kept() []*holder.Record {
	entries, _ := os.ReadDir(filepath.Join(string(a), "accounts"))
	var kept []*holder.Record
	for _, e := range entries {
		if rec, err := a.load(e.Name()); err == nil {
			kept = append(kept, rec)
		}
	}
	return kept
}

// signIn keeps rec, whose account lists its key, and signs its account in.
// A key fresh to an account kept here takes the last one's place, and its
// CYFRs are to admit it anew (shell.Homes.Readmit), before it does, so that
// no entry names a client of another key's.
func (a Accounts) signIn(rec *holder.Record) error {
	dir := a.folder(rec.Identifier)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	if held, err := a.load(rec.Identifier); err != nil || !bytes.Equal(held.PublicKey, rec.PublicKey) {
		if err := a.homes(rec.Identifier).Readmit(); err != nil {
			return err
		}
	}
	if err := rec.Replace(a.record(rec.Identifier)); err != nil {
		return err
	}
	if err := replaceFile(a.currentFile(), rec.Identifier+"\n"); err != nil {
		return err
	}
	// The key new/ held is the account's now, kept in its folder.
	_ = os.RemoveAll(filepath.Join(string(a), "new"))
	return nil
}

// drop gives up the key kept here for identifier, which was taken off that
// account (errTakenOff). Its list of CYFRs stays for that account's return under another key
// (signIn).
func (a Accounts) drop(identifier string) error { return os.Remove(a.record(identifier)) }

// signOut signs the account in out.
func (a Accounts) signOut() error {
	if err := os.Remove(a.currentFile()); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}

// replaceFile writes text at path in one step, private to its owner.
func replaceFile(path, text string) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.WriteString(text)
	if err = errors.Join(err, tmp.Sync(), tmp.Close()); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}
