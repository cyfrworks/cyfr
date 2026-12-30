// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

// A restore of the machine puts hostd.db back, which then says what was so before, and cannot
// know that it does. So it carries a number, and a file beside it that no backup has says
// the same one. Each time that hostd.db is opened both are given another, by whoever holds
// it alone. Where the two agree it is the hostd.db that was left here. Where they do not, or
// there is no such file, it was put back, and what every home may do that is in it is what
// was so before: each is held until its own restore is declared. That is written down with
// the number, so that the same backup put back once more is seen to be, whatever was
// declared since.

// numbersOf is where the file is of the hostd.db at path, wherever that may lead.
func numbersOf(path string) string { return filepath.Join(filepath.Dir(path), "hostd.run") }

// numbers are what the file says: one, or two of which hostd.db has either, while it is given
// the second. What is in it and is none is no other than what hostd.db has.
func numbers(at string) ([]string, error) {
	text, err := os.ReadFile(at)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	return strings.Fields(string(text)), err
}

// says has the file say these, whole or not at all.
func says(at string, numbers ...string) error {
	file, err := os.OpenFile(at+".new", os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	_, err = file.WriteString(strings.Join(numbers, "\n") + "\n")
	if err := errors.Join(err, file.Sync(), file.Close()); err != nil {
		return err
	}
	if err := os.Rename(at+".new", at); err != nil {
		return err
	}
	return syncFolder(filepath.Dir(at))
}

// held is what each home is by a hostd.db that was put back: it is barred, whatever it was,
// or is once it is closed here again. That is so of one that is on its way to another node,
// and that has not been handed over: it may be this node's again, with the files that were
// put back. A home that another node has, or that this one stands by for, opens here by what
// object storage has of it, and by nothing that was put back.
const held = `UPDATE homes SET held = 1, state = CASE state WHEN 'moving' THEN state ELSE 'barred' END
	WHERE state IN ('closed', 'waking', 'open', 'draining', 'barred')
	OR state = 'moving' AND EXISTS (SELECT 1 FROM transfers WHERE home_id = homes.id AND transfers.state IN ('draining', 'shipped'))`

// runs finds out whether the hostd.db that is open now is the one that was left here, holds
// every home where it is not, and has it be this one from now on. Whatever ends it in between
// is found out by the next as it was: what was left here is one of the two that the file
// says, and what was put back is none.
func (s *Store) runs(at string) error {
	said, err := numbers(at)
	if err != nil {
		return err
	}
	var has string
	if err := s.db.QueryRow("SELECT number FROM run").Scan(&has); err != nil {
		return err
	}
	var drawn [16]byte
	_, _ = rand.Read(drawn[:]) // It never fails.
	next, left := hex.EncodeToString(drawn[:]), has != "" && slices.Contains(said, has)
	both := []string{next}
	if left {
		both = append(both, has)
	}
	if err := says(at, both...); err != nil {
		return err
	}
	err = s.write(func(tx *sql.Tx) error {
		if !left {
			if _, err := tx.Exec(held); err != nil {
				return err
			}
		}
		_, err := tx.Exec("UPDATE run SET number = ?", next)
		return err
	})
	if err != nil {
		return err
	}
	return says(at, next)
}

// Restoring is whether a home is held yet of a hostd.db that was put back.
func (s *Store) Restoring() (is bool, err error) {
	return is, s.db.QueryRow("SELECT EXISTS (SELECT 1 FROM homes WHERE held = 1)").Scan(&is)
}

// Declared writes down that the restore of a home is declared that was barred, or that is
// held and on its way: it is closed, if it was barred, and its next opening here runs the
// restore.
func (s *Store) Declared(id string) error {
	return s.change(id, "state = CASE state WHEN 'barred' THEN 'closed' ELSE state END, declared = 1, held = 0")
}
