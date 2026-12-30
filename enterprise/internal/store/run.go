// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"bytes"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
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
//
// What SQLite has beside a hostd.db, its log above all, is of the one that was left here, and
// may be there still beside another that was put in its place. SQLite would write it into
// that. So the number is looked for in the bytes of hostd.db alone, before SQLite has it, and
// what is beside one that was put back is put out of its way. The number is in those bytes
// from when it is given (folds), on a page that has nothing else and that nothing else
// changes: no log has it from then on, and none can bring it to another file.

// numbersOf is where the file is of the hostd.db at path, wherever that may lead.
func numbersOf(path string) string { return filepath.Join(filepath.Dir(path), "hostd.run") }

// numbersAt are what the file says: one, or two of which hostd.db has either, while it is given
// the second. What is in it and is none is no other than what hostd.db has.
func numbersAt(at string) ([]string, error) {
	text, err := os.ReadFile(at)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	return slices.DeleteFunc(strings.Fields(string(text)), func(one string) bool { return !isNumber.MatchString(one) }), err
}

// isNumber is one as it is drawn. Nothing shorter is looked for in a file.
var isNumber = regexp.MustCompile(`^[0-9a-f]{32}$`)

// numbered is where in the file one of the numbers is, and which, or that none is.
func numbered(file *os.File, said []string) (number string, at int64, err error) {
	about, err := file.Stat()
	if err != nil {
		return "", 0, err
	}
	text := make([]byte, about.Size())
	if _, err := file.ReadAt(text, 0); err != nil && !errors.Is(err, io.EOF) {
		return "", 0, err
	}
	for _, one := range said {
		if at := bytes.Index(text, []byte(one)); at >= 0 {
			return one, int64(at), nil
		}
	}
	return "", 0, nil
}

// clears puts what is beside a hostd.db that was put back out of its way: it is of the one
// that was here before, and is kept beside it by another name. What SQLite has there for
// processes to share goes.
func clears(path string) error {
	if _, err := isLeft(path); err != nil {
		return err
	}
	for _, name := range beside {
		if err := os.Rename(path+name, path+name+".before"); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
	}
	if err := os.Remove(path + "-shm"); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return syncFolder(filepath.Dir(path))
}

// folds has all that is in the log be in the file, and the log be empty.
func (s *Store) folds() error {
	var busy, inLog, moved int
	err := s.db.QueryRow("PRAGMA wal_checkpoint(TRUNCATE)").Scan(&busy, &inLog, &moved)
	if err == nil && busy != 0 {
		err = errors.New("what was written last is not in the file")
	}
	return err
}

// ErrReplaced is of a hostd.db in whose place another was put while it was open here.
var ErrReplaced = errors.New("another hostd.db was put in the place of the one that is open here, and nothing is written any more: end this cyfr-hostd (`cyfr-hostd node stop`), and start it again")

// isHere is ErrReplaced unless the file that is open is the one at its path still, and has
// the number that it was given. One that was copied over it is the same file by all else.
func (s *Store) isHere() error {
	was, err := s.file.Stat()
	if err != nil {
		return err
	}
	is, err := os.Stat(s.path)
	if errors.Is(err, fs.ErrNotExist) || err == nil && !os.SameFile(was, is) {
		return ErrReplaced
	}
	if err != nil {
		return err
	}
	number := make([]byte, len(s.number))
	if _, err := s.file.ReadAt(number, s.where); err != nil && !errors.Is(err, io.EOF) {
		return err
	}
	if string(number) != s.number {
		return ErrReplaced
	}
	return nil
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

// held is what each home is by a hostd.db that was put back: it is barred, whatever it was. One
// that was to go to another node is on its way, or is once it is closed here again, also where
// nothing had moved yet: whose it is by now is not known, so it opens for nobody before that is
// (olds). It may be this node's, with the files that were put back. A home that another node
// has, or that this one stands by for, opens here by what object storage has of it, and by
// nothing that was put back.
const held = `UPDATE homes SET held = 1, state = CASE WHEN EXISTS (SELECT 1 FROM transfers WHERE home_id = homes.id AND transfers.state IN ('preparing', 'draining', 'shipped'))
		THEN 'moving' ELSE 'barred' END
	WHERE state IN ('closed', 'waking', 'open', 'draining', 'barred')
	OR state = 'moving' AND EXISTS (SELECT 1 FROM transfers WHERE home_id = homes.id AND transfers.state IN ('draining', 'shipped'))`

// nobodys is what the other nodes are by such a hostd.db: whom its operator trusted then may
// be one that they trust no more, so nobody's word counts before they say so (Trusts). What
// homes were known here by such a word ends.
const nobodys = `UPDATE credentials SET live = 0 WHERE by_node IN (SELECT id FROM nodes);
UPDATE nodes SET held = 1`

// olds is what a transfer or a standby that is not over is by such a hostd.db: from before.
// Whatever became of it since, it says what was so then (Transfer.Restored). One whose home is
// on its way by held is that too.
const olds = `UPDATE transfers SET restored = 1, state = CASE WHEN state = 'preparing' AND EXISTS (SELECT 1 FROM homes WHERE id = home_id AND held = 1) THEN 'draining' ELSE state END
	WHERE state NOT IN ('done', 'abandoned');
UPDATE standbys SET restored = 1 WHERE state NOT IN ('taken', 'cleared')`

// Found is what is held of a hostd.db that was found to be put back.
type Found struct{ Homes, Nodes int }

// What is what is held, in words.
func (f Found) What() string {
	many := func(n int, one, more string) string {
		if n == 1 {
			return "1 " + one
		}
		return fmt.Sprintf("%d %s", n, more)
	}
	return many(f.Homes, "home", "homes") + " and the trust in " + many(f.Nodes, "other node", "other nodes")
}

func (f Found) String() string {
	const says = "hostd.db was put back, or hostd.run beside it is lost: "
	if f == (Found{}) {
		return says + "it has no home and no other node, and nothing is held"
	}
	return says + f.What() + " are held until `cyfr-hostd node unbar` ends that"
}

// Found is what is held where this hostd.db was found to be put back as it was opened, or nil.
func (s *Store) Found() *Found { return s.found }

// runs has the hostd.db that is open be the one that is here from now on, and holds every home
// of it unless it is the one that was left, which said is what the file beside it says of.
// Whatever ends it in between is found out by the next as it was: what was left here is one
// of the two that the file says, and what was put back is none.
func (s *Store) runs(at string, said []string, left, isNew bool) error {
	// What a crash left in the log first: whichever of the two it was, it is in the file then.
	if err := s.folds(); err != nil {
		return err
	}
	var drawn [16]byte
	_, _ = rand.Read(drawn[:]) // It never fails.
	next := hex.EncodeToString(drawn[:])
	both := []string{next}
	if left {
		was, _, err := numbered(s.file, said)
		if err != nil {
			return err
		}
		both = append(both, was)
	}
	if err := says(at, both...); err != nil {
		return err
	}
	var found *Found
	err := s.writes(func(tx *sql.Tx) error {
		if !left && !isNew {
			if _, err := tx.Exec(held + ";\n" + nobodys + ";\n" + olds + ";\nUPDATE run SET misses = 1"); err != nil {
				return err
			}
			found = new(Found)
			if err := tx.QueryRow(waited).Scan(&found.Homes, &found.Nodes); err != nil {
				return err
			}
		}
		_, err := tx.Exec("UPDATE run SET number = ?", next)
		return err
	})
	if err == nil {
		err = s.folds()
	}
	if err != nil {
		return err
	}
	if s.number, s.where, err = numbered(s.file, []string{next}); err != nil {
		return err
	}
	if s.number == "" {
		return errors.New("it was given a number, and does not have it")
	}
	s.found = found
	return says(at, next)
}

// waited are the homes and the nodes that are held yet. A home that is removed is not waited
// for, however much of it is left.
const waited = `SELECT (SELECT count(*) FROM homes WHERE held = 1 AND state <> 'removed'), (SELECT count(*) FROM nodes WHERE held = 1)`

// Held is what is held yet of a hostd.db that was put back, and Restoring whether anything is.
func (s *Store) Held() (is Found, err error) {
	return is, s.db.QueryRow(waited).Scan(&is.Homes, &is.Nodes)
}

func (s *Store) Restoring() (bool, error) {
	is, err := s.Held()
	return is != Found{}, err
}

// Trusts has the nodes be trusted again that are held, and is their ids. It is ErrHolds while a
// home is held yet: who is trusted is the last that a restore waits for.
func (s *Store) Trusts() (nodes []string, err error) {
	return nodes, s.write(func(tx *sql.Tx) error {
		var is Found
		if err := tx.QueryRow(waited).Scan(&is.Homes, &is.Nodes); err != nil {
			return err
		}
		if is.Homes > 0 {
			return ErrHolds
		}
		rows, err := tx.Query("UPDATE nodes SET held = 0 WHERE held = 1 RETURNING id")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				return err
			}
			nodes = append(nodes, id)
		}
		slices.Sort(nodes)
		return rows.Err()
	})
}

// ErrHolds is of a restore that homes wait for yet.
var ErrHolds = errors.New("homes are held for a restore yet, and no other node is trusted before `cyfr-hostd node unbar` has declared each, or `cyfr-hostd home remove` taken it away")

// Misses is whether this node may have homes by their claims of which nothing is here, since
// hostd.db was put back, and nobody was told of those yet. Missed is that they were.
func (s *Store) Misses() (is bool, err error) {
	return is, s.db.QueryRow("SELECT misses FROM run").Scan(&is)
}

func (s *Store) Missed() error { return s.one("run", "UPDATE run SET misses = 0") }

// LetsGo writes down of a home that no restore waits for it, though none is declared: it is not
// this node's by its claim. It stays barred, or on its way.
func (s *Store) LetsGo(id string) error { return s.change(id, "held = 0") }

// Declared writes down that the restore of a home is declared that was barred, or that is
// held and on its way: it is closed, if it was barred, and its next opening here runs the
// restore.
func (s *Store) Declared(id string) error {
	return s.change(id, "state = CASE state WHEN 'barred' THEN 'closed' ELSE state END, declared = 1, held = 0")
}
