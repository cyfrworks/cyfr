// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package store is hostd.db: a row for each home of this node, and in it the
// state the home is in; one for each node of its hosting group that its operator
// trusts; one for each move of a home between two of them; one for each home
// that one of them stands by for; and one for each home that is known to the Locus
// of another node than its own. A row is on the disk before
// cyfr-hostd acts on it. It names no person and nothing of what is in a home. A file beside
// it says whether it is the one that was left here, or was put back (run.go).
package store

import (
	"database/sql"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sync"

	"golang.org/x/sys/unix"
	"modernc.org/sqlite" // With the driver "sqlite".
)

// State is one of the states a home may be in.
type State string

const (
	Closed   State = "closed"
	Waking   State = "waking"
	Open     State = "open"
	Draining State = "draining"
	Barred   State = "barred"
	Moving   State = "moving"
	Standby  State = "standby"
	Removed  State = "removed"
)

// Mark is how far a home has come, which neither number of ever goes down: how
// often it was opened, and how many of its commits took authority away. It says
// neither what was done nor whose it was.
type Mark struct{ Generation, AuthorityRev int64 }

// Covers is whether the mark is as far as the other in both.
func (m Mark) Covers(other Mark) bool {
	return m.Generation >= other.Generation && m.AuthorityRev >= other.AuthorityRev
}

// Home is one row.
type Home struct {
	ID string
	// Host is the one name the home is reached at.
	Host  string
	State State
	// UIDCyfrd and UIDTeller are the home's two users, whom nothing else on
	// the node runs as.
	UIDCyfrd, UIDTeller int
	// Folder is the parent of the home's folders.
	Folder string
	// NextWake is when something of the home's own is due, in Unix
	// milliseconds, if anything is.
	NextWake sql.Null[int64]
	// Activation is the id of the home's last opening, empty before one.
	Activation string
	// Mark is the furthest that the home is known to have come.
	Mark
	// Reported is a home that ended in a way its operator has to see to, and
	// that nobody else opens.
	Reported bool
	// Leased is how long, in Unix milliseconds, a lease of the home's may
	// stand that it did not give back, or 0.
	Leased int64
	// Declared is a home whose restore is declared, and that has not opened
	// since: its next opening is the one that runs the restore.
	Declared bool
	// Held is a home whose files were put back with hostd.db, and whose restore is not
	// declared yet. It is barred, or on its way to another node.
	Held bool
	// Replicated is a home that is kept in the group's object storage as well.
	Replicated bool
	// Theirs is a home that is another node's, whatever is made of it here: this one
	// stands by for it, or it is yet to be handed to this one. It is this node's from
	// then on, and where it goes from here until all of it is gone. It is so as the row was
	// read: it changes with the standby and the transfer.
	Theirs bool
	// Standby is the node that is to stand by for the home, by the home's next claim
	// too, or empty where none is: what standbys has of that.
	Standby string
}

// layout is the version of the schema, which the file carries.
const layout = 12

// node_id is written by nothing yet: it is of a node that is one of several. A
// home is in one transfer at a time and has one node stand by for it, which
// one_transfer and one_standby hold whoever writes the rows. A node has a row once
// its operator trusts it, and by nothing it says itself: dials is where that says it
// is reached. A home has one credential at a node, whoever of it is there and for
// however much. pool is this node itself, as one that runs virtual machines.
const schema = `
CREATE TABLE homes (
	id TEXT PRIMARY KEY CHECK (length(id) = 16),
	host TEXT NOT NULL UNIQUE CHECK (host <> ''),
	state TEXT NOT NULL CHECK (state IN ('closed', 'waking', 'open', 'draining', 'barred', 'moving', 'standby', 'removed')),
	uid_cyfrd INTEGER NOT NULL UNIQUE CHECK (uid_cyfrd BETWEEN 1000 AND 4294967293 AND uid_cyfrd NOT IN (65534, 65535)),
	uid_teller INTEGER NOT NULL UNIQUE CHECK (uid_teller BETWEEN 1000 AND 4294967293 AND uid_teller NOT IN (65534, 65535, uid_cyfrd)),
	folder TEXT NOT NULL UNIQUE,
	next_wake INTEGER,
	activation TEXT NOT NULL DEFAULT '',
	reported INTEGER NOT NULL DEFAULT 0 CHECK (reported IN (0, 1)),
	leased INTEGER NOT NULL DEFAULT 0,
	declared INTEGER NOT NULL DEFAULT 0 CHECK (declared IN (0, 1)),
	held INTEGER NOT NULL DEFAULT 0 CHECK (held IN (0, 1)),
	replicated INTEGER NOT NULL DEFAULT 0 CHECK (replicated IN (0, 1)),
	node_id TEXT,
	witness_generation INTEGER NOT NULL DEFAULT 0 CHECK (witness_generation >= 0),
	witness_authority_rev INTEGER NOT NULL DEFAULT 0 CHECK (witness_authority_rev >= 0)
) STRICT;
CREATE TABLE users (
	one INTEGER PRIMARY KEY CHECK (one = 1),
	last INTEGER NOT NULL
) STRICT;
INSERT INTO users VALUES (1, 0);
CREATE TABLE nodes (
	id TEXT PRIMARY KEY CHECK (id <> ''),
	public_key BLOB NOT NULL CHECK (length(public_key) = 32),
	dials TEXT NOT NULL DEFAULT '',
	address TEXT NOT NULL,
	kvm INTEGER NOT NULL CHECK (kvm IN (0, 1)),
	capacity_bytes INTEGER NOT NULL CHECK (capacity_bytes >= 0),
	available_bytes INTEGER NOT NULL CHECK (available_bytes >= 0),
	cpu_capacity INTEGER NOT NULL CHECK (cpu_capacity >= 0),
	active_vms INTEGER NOT NULL CHECK (active_vms >= 0),
	reserved_bytes INTEGER NOT NULL CHECK (reserved_bytes >= 0),
	hibernated_vms INTEGER NOT NULL CHECK (hibernated_vms >= 0),
	hibernated_bytes INTEGER NOT NULL DEFAULT 0 CHECK (hibernated_bytes >= 0),
	kept_disks INTEGER NOT NULL DEFAULT 0 CHECK (kept_disks >= 0),
	disk_free_bytes INTEGER NOT NULL CHECK (disk_free_bytes >= 0),
	state TEXT NOT NULL CHECK (state IN ('ready', 'draining', 'offline')),
	report_epoch INTEGER NOT NULL CHECK (report_epoch >= 0),
	reported_at INTEGER NOT NULL CHECK (reported_at >= 0),
	held INTEGER NOT NULL DEFAULT 0 CHECK (held IN (0, 1))
) STRICT;
CREATE TABLE transfers (
	id TEXT PRIMARY KEY CHECK (id <> ''),
	home_id TEXT NOT NULL CHECK (home_id <> ''),
	host TEXT NOT NULL CHECK (host <> ''),
	from_node TEXT NOT NULL CHECK (from_node <> ''),
	to_node TEXT NOT NULL CHECK (to_node NOT IN ('', from_node)),
	state TEXT NOT NULL CHECK (state IN ('preparing', 'draining', 'shipped', 'handed_off', 'claimed', 'routed', 'done', 'abandoned')),
	predecessor_generation INTEGER NOT NULL DEFAULT 0,
	claimed_generation INTEGER NOT NULL DEFAULT 0,
	kid TEXT NOT NULL DEFAULT '',
	without_programs INTEGER NOT NULL DEFAULT 0 CHECK (without_programs IN (0, 1)),
	started_at INTEGER NOT NULL,
	restored INTEGER NOT NULL DEFAULT 0 CHECK (restored IN (0, 1, 2))
) STRICT;
CREATE UNIQUE INDEX one_transfer ON transfers (home_id) WHERE state NOT IN ('done', 'abandoned');
CREATE TABLE standbys (
	id TEXT PRIMARY KEY CHECK (id <> ''),
	home_id TEXT NOT NULL CHECK (home_id <> ''),
	host TEXT NOT NULL CHECK (host <> ''),
	primary_node TEXT NOT NULL CHECK (primary_node <> ''),
	standby_node TEXT NOT NULL CHECK (standby_node NOT IN ('', primary_node)),
	state TEXT NOT NULL CHECK (state IN ('naming', 'named', 'clearing', 'standing', 'taking', 'leaving', 'taken', 'cleared')),
	kid TEXT NOT NULL DEFAULT '',
	holds_generation INTEGER NOT NULL DEFAULT 0,
	holds_revision TEXT NOT NULL DEFAULT '',
	now_generation INTEGER NOT NULL DEFAULT 0,
	now_revision TEXT NOT NULL DEFAULT '',
	covers_generation INTEGER NOT NULL DEFAULT 0,
	seq INTEGER NOT NULL DEFAULT 0,
	witness_seq INTEGER NOT NULL DEFAULT 0 CHECK (witness_seq >= 0),
	pinned_version TEXT NOT NULL DEFAULT '' CHECK ((state = 'taking') = (pinned_version <> '')),
	started_at INTEGER NOT NULL,
	restored INTEGER NOT NULL DEFAULT 0 CHECK (restored IN (0, 1, 2))
) STRICT;
CREATE UNIQUE INDEX one_standby ON standbys (home_id) WHERE state NOT IN ('taken', 'cleared');
CREATE TABLE credentials (
	home_id TEXT NOT NULL CHECK (length(home_id) = 16),
	node_id TEXT NOT NULL CHECK (node_id <> ''),
	by_node TEXT NOT NULL CHECK (by_node NOT IN ('', node_id)),
	term INTEGER NOT NULL CHECK (term >= 0),
	epoch INTEGER NOT NULL CHECK (epoch >= 0),
	live INTEGER NOT NULL CHECK (live IN (0, 1)),
	opening INTEGER NOT NULL CHECK (opening >= 0),
	silent INTEGER NOT NULL CHECK (silent IN (0, 1) AND NOT (silent AND opening > 0)),
	PRIMARY KEY (home_id, node_id)
) STRICT;
CREATE TABLE pool (
	one INTEGER PRIMARY KEY CHECK (one = 1),
	drain TEXT NOT NULL CHECK (drain IN ('ready', 'draining', 'drained')),
	report_epoch INTEGER NOT NULL CHECK (report_epoch >= 0)
) STRICT;
INSERT INTO pool VALUES (1, 'ready', 0);
CREATE TABLE run (
	one INTEGER PRIMARY KEY CHECK (one = 1),
	number TEXT NOT NULL,
	misses INTEGER NOT NULL DEFAULT 0 CHECK (misses IN (0, 1))
) STRICT;
INSERT INTO run (one, number) VALUES (1, '');
PRAGMA user_version = 12;`

// theirs is Home.Theirs of a row of homes. One of which something is left, as it was to
// be taken away, is whose it was until then. One that is moving by a transfer that is preparing
// is the other node's: on the node that a home leaves it is moving only from draining on, which
// the same step writes (Shift, held).
const theirs = `(state IN ('standby', 'removed') AND EXISTS (SELECT 1 FROM standbys WHERE home_id = homes.id AND standbys.state IN ('standing', 'leaving'))
	OR state IN ('moving', 'removed') AND EXISTS (SELECT 1 FROM transfers WHERE home_id = homes.id AND transfers.state = 'preparing'))`

// ErrTaken is of a home whose id, name, folder or user another has.
var ErrTaken = errors.New("another home has its id, its name, its folder or one of its users")

// ErrLocked is of a file that another process has open.
var ErrLocked = errors.New("another cyfr-hostd has it open, or a command of one: it is locked")

// busy is SQLite's code for that.
const busy = 5

// Store is the open file, which no other process can open meanwhile.
type Store struct {
	db *sql.DB
	// file is the same, by which this process holds it (holds), and at where it
	// is on the disk.
	file *os.File
	at   place
	// path leads to it, number is the one that it was given as it was opened, and where the
	// place that this has in it.
	path   string
	number string
	where  int64
	// found is what was held as it was opened, where it had been put back.
	found *Found

	// Unknown has the node's Locus know a home no more, by whomever's word it did, and fails
	// while it may. It is asked in the very step by which that word counts no more (gives),
	// and is nil where the node has no Locus. It is there before anything is written.
	Unknown func(home string) error
	// closes has it be given back once, and closed is how that went.
	closes sync.Once
	closed error

	// apart is each question that was asked of the file, as SQLite has taken it apart (asks).
	asking sync.Mutex
	apart  map[string]*sql.Stmt
}

// New opens the file at path, made when there is none. One of another layout,
// or that holds something and says no layout, is refused, and neither it nor
// anything beside it is changed by that.
func New(path string) (*Store, error) {
	ours.Lock()
	defer ours.Unlock()
	s, err := begin(path)
	if err == nil {
		ours.files[s.at] = true
	} else {
		var is *sqlite.Error
		if errors.As(err, &is) && is.Code()&0xff == busy {
			err = ErrLocked
		}
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return s, nil
}

// begin is called with ours.
func begin(path string) (_ *Store, err error) {
	numbers := numbersOf(path)
	path, err = destination(path)
	if err != nil {
		return nil, err
	}
	file, err := holds(path)
	if err != nil {
		return nil, err
	}
	s := &Store{file: file, path: path}
	defer func() {
		if err != nil {
			if s.db != nil {
				err = errors.Join(err, s.db.Close())
			}
			err = errors.Join(err, lets(s.file))
		}
	}()
	said, err := numbersAt(numbers)
	if err != nil {
		return nil, err
	}
	was, _, err := numbered(file, said)
	if err != nil {
		return nil, err
	}
	left := was != ""
	isNew, err := fits(file, left)
	if err != nil {
		return nil, err
	}
	if isNew {
		if err := s.makes(); err != nil {
			return nil, err
		}
	} else {
		if !left {
			if err := clears(path); err != nil {
				return nil, err
			}
		}
		if err := sqliteLock(file, unix.F_UNLCK); err != nil {
			return nil, err
		}
	}
	// It is nobody else's to read. What SQLite puts beside it has its mode.
	if err := s.file.Chmod(0o600); err != nil {
		return nil, err
	}
	about, err := s.file.Stat()
	if err != nil {
		return nil, err
	}
	s.at = placeOf(about)
	// The lock is one process's from the first read on, and FULL has every
	// commit on the disk before it is answered.
	if s.db, err = opens(path, url.Values{"_pragma": {"locking_mode(EXCLUSIVE)", "synchronous(FULL)"}, "_txlock": {"immediate"}}); err != nil {
		return nil, err
	}
	if err := errors.Join(s.prepare(), syncFolder(filepath.Dir(path))); err != nil {
		return nil, err
	}
	return s, s.runs(numbers, said, left, isNew)
}

// opens has SQLite open the file at path, by one connection: a lock is a
// connection's.
func opens(path string, by url.Values) (*sql.DB, error) {
	db, err := sql.Open("sqlite", (&url.URL{Scheme: "file", Path: path, RawQuery: by.Encode()}).String())
	if err == nil {
		db.SetMaxOpenConns(1)
	}
	return db, err
}

// prepare has SQLite take the file, and has it have a log.
func (s *Store) prepare() error {
	err := s.writes(func(tx *sql.Tx) error {
		var version int
		if err := tx.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
			return err
		}
		if version != layout {
			return another(version)
		}
		return nil
	})
	if err != nil {
		return err
	}
	var mode string
	if err := s.db.QueryRow("PRAGMA journal_mode = WAL").Scan(&mode); err != nil {
		return err
	}
	if mode != "wal" {
		return fmt.Errorf("its journal is of mode %s, and not a log", mode)
	}
	return nil
}

// syncFolder has what was made in the folder be there after a power cut.
func syncFolder(path string) error {
	folder, err := os.Open(path)
	if err != nil {
		return err
	}
	return errors.Join(folder.Sync(), folder.Close())
}

// Close gives the file back, with all that was written in it: whoever copies
// it then needs no other file beside it.
//
// Where another was put in its place it is ErrReplaced, and what was written since is in
// nothing. SQLite writes its log into the file as it lets go of that, and nothing keeps it
// from doing so: it does not let go of it before this process ends.
func (s *Store) Close() error {
	s.closes.Do(func() {
		if err := s.isHere(); errors.Is(err, ErrReplaced) {
			s.closed = errors.Join(err, lets(s.file))
			return
		}
		s.closed = errors.Join(s.folds(), s.db.Close(), lets(s.file))
		// Only now may this process open it again, or anything of it.
		ours.Lock()
		defer ours.Unlock()
		delete(ours.files, s.at)
	})
	return s.closed
}

// asks is what the file has to the question. A node asks the same few each time that it looks at
// something, so SQLite takes each apart once: that is most of what one costs. The file has one
// connection, and what is taken apart is its for as long as it is open.
func (s *Store) asks(question string, by ...any) (*sql.Rows, error) {
	is, err := s.takesApart(question)
	if err != nil {
		return nil, err
	}
	return is.Query(by...)
}

// asksOne has into be what the file has to a question with one answer, or is sql.ErrNoRows.
func (s *Store) asksOne(question string, by []any, into ...any) error {
	is, err := s.takesApart(question)
	if err != nil {
		return err
	}
	return is.QueryRow(by...).Scan(into...)
}

func (s *Store) takesApart(question string) (is *sql.Stmt, err error) {
	s.asking.Lock()
	defer s.asking.Unlock()
	if is = s.apart[question]; is != nil {
		return is, nil
	}
	if is, err = s.db.Prepare(question); err != nil {
		return nil, err
	}
	if s.apart == nil {
		s.apart = map[string]*sql.Stmt{}
	}
	s.apart[question] = is
	return is, nil
}

// write changes something, unless the file is another by now.
func (s *Store) write(change func(*sql.Tx) error) error {
	if err := s.isHere(); err != nil {
		return err
	}
	return s.writes(change)
}

func (s *Store) writes(change func(*sql.Tx) error) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	if err := change(tx); err != nil {
		return errors.Join(err, tx.Rollback())
	}
	return tx.Commit()
}

// Homes are all there are, the oldest first.
func (s *Store) Homes() ([]Home, error) {
	rows, err := s.asks(`SELECT id, host, state, uid_cyfrd, uid_teller, folder, next_wake, activation, witness_generation, witness_authority_rev, reported, leased, declared, held, replicated, ` + theirs + `,
		coalesce((SELECT standby_node FROM standbys WHERE home_id = homes.id AND standbys.state IN ('naming', 'named')), '')
		FROM homes ORDER BY rowid`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var homes []Home
	for rows.Next() {
		var h Home
		if err := rows.Scan(&h.ID, &h.Host, &h.State, &h.UIDCyfrd, &h.UIDTeller, &h.Folder, &h.NextWake, &h.Activation, &h.Generation, &h.AuthorityRev, &h.Reported, &h.Leased, &h.Declared, &h.Held, &h.Replicated, &h.Theirs, &h.Standby); err != nil {
			return nil, err
		}
		homes = append(homes, h)
	}
	return homes, rows.Err()
}

// Witnessed is the furthest that a home is known to have come.
func (s *Store) Witnessed(id string) (is Mark, err error) {
	return is, s.asksOne("SELECT witness_generation, witness_authority_rev FROM homes WHERE id = ?", []any{id}, &is.Generation, &is.AuthorityRev)
}

// Witness writes down how far a home has come, and is the furthest that is known
// then: of each number the greater of the one that is told and the one there was,
// both of which are on the disk once this is answered.
func (s *Store) Witness(id string, told Mark) (is Mark, err error) {
	err = s.write(func(tx *sql.Tx) error {
		return tx.QueryRow(`UPDATE homes SET witness_generation = max(witness_generation, ?), witness_authority_rev = max(witness_authority_rev, ?)
			WHERE id = ? RETURNING witness_generation, witness_authority_rev`, told.Generation, told.AuthorityRev, id).Scan(&is.Generation, &is.AuthorityRev)
	})
	if errors.Is(err, sql.ErrNoRows) {
		err = fmt.Errorf("there is no home %s", id)
	}
	if err != nil {
		return Mark{}, err
	}
	return is, nil
}

// LastUser is the first of the two users that were given last, whatever has
// become of their home, or 0 before any were.
func (s *Store) LastUser() (last int, err error) {
	return last, s.asksOne("SELECT last FROM users", nil, &last)
}

// Add writes a new home down, and that its users were given.
func (s *Store) Add(h Home) error {
	return s.write(func(tx *sql.Tx) error { return add(tx, h) })
}

func add(tx *sql.Tx, h Home) error {
	var taken bool
	// The users too, whichever of another home's one of them is.
	err := tx.QueryRow(`SELECT EXISTS (SELECT 1 FROM homes WHERE id = ?1 OR host = ?2 OR folder = ?3
		OR uid_cyfrd IN (?4, ?5) OR uid_teller IN (?4, ?5))`, h.ID, h.Host, h.Folder, h.UIDCyfrd, h.UIDTeller).Scan(&taken)
	if err != nil {
		return err
	}
	if taken {
		return ErrTaken
	}
	if _, err := tx.Exec("UPDATE users SET last = ?", h.UIDCyfrd); err != nil {
		return err
	}
	_, err = tx.Exec(`INSERT INTO homes (id, host, state, uid_cyfrd, uid_teller, folder, next_wake, activation, witness_generation, witness_authority_rev, reported, leased, declared, replicated)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, h.ID, h.Host, h.State, h.UIDCyfrd, h.UIDTeller, h.Folder, h.NextWake, h.Activation, h.Generation, h.AuthorityRev, h.Reported, h.Leased, h.Declared, h.Replicated)
	return err
}

// one changes or deletes one row, which is there: what is said to be missing
// where it is not.
func (s *Store) one(what, change string, values ...any) error {
	return s.write(func(tx *sql.Tx) error { return one(tx, what, change, values...) })
}

func one(tx *sql.Tx, what, change string, values ...any) error {
	done, err := tx.Exec(change, values...)
	if err != nil {
		return err
	}
	if rows, err := done.RowsAffected(); err != nil || rows != 1 {
		return errors.Join(fmt.Errorf("there is no %s", what), err)
	}
	return nil
}

// change writes the row of a home anew.
func (s *Store) change(id, set string, values ...any) error {
	return s.one("home "+id, "UPDATE homes SET "+set+" WHERE id = ?", append(values, id)...)
}

// Move writes down the state a home is in.
func (s *Store) Move(id string, to State) error {
	return s.change(id, "state = ?", to)
}

// Delete writes down that a home which is closed or barred is removed, and may be asked
// again of one that is, and of which something is left. It is ErrTransferring while a transfer of
// the home is not over: what the home has is what is moved, or came by that. And it is
// ErrStandby while this node stands by for the home, or another does, which would take
// it for one that is silent. One whose files may have been put back is known as that still.
func (s *Store) Delete(id string) error {
	return s.write(func(tx *sql.Tx) error {
		if err := staysPut(tx, id); err != nil {
			return err
		}
		if err := isAlone(tx, id); err != nil {
			return err
		}
		return one(tx, "home "+id+" that is closed", "UPDATE homes SET state = ?1, held = (held = 1 OR declared = 1 OR state = ?4) WHERE id = ?2 AND state IN (?1, ?3, ?4)", Removed, id, Closed, Barred)
	})
}

// Due writes down when something of a home's own is due, if anything is.
func (s *Store) Due(id string, at sql.Null[int64]) error {
	return s.change(id, "next_wake = ?", at)
}

// Replicate writes down whether a home is kept in the group's object storage
// as well from now on.
func (s *Store) Replicate(id string, is bool) error {
	return s.change(id, "replicated = ?", is)
}

// Opened writes down that a home is open, and the id of the opening. A
// restore that was declared of it is run by then.
func (s *Store) Opened(id, activation string) error {
	return s.change(id, "state = ?, activation = ?, declared = 0", Open, activation)
}

// Remove takes the row of a home away, of which nothing else is left.
func (s *Store) Remove(id string) error {
	return s.one("home "+id+" that was removed", "DELETE FROM homes WHERE id = ? AND state = ?", id, Removed)
}

// Release writes down that a home its operator had to see to may be opened.
func (s *Store) Release(id string) error {
	return s.change(id, "reported = 0")
}

// Said is what a home said last, before it was closed, and how it ended.
type Said struct {
	// Generation is the highest it held, or 0 when it said none.
	Generation int64
	// NextWake is when something of its own is due, if anything is, and nil
	// when it said nothing of that.
	NextWake *sql.Null[int64]
	// Reported is whether its operator has to see to it now, and Leased how
	// long a lease of its may stand, as the row has them.
	Reported bool
	Leased   int64
}

// Closed writes down that nothing of a home runs, that it is in the state to by
// that, and what it said last. Of the generations the row keeps the highest of
// all, and of when the home is due what it has where nothing was said.
func (s *Store) Closed(id string, to State, said Said) error {
	const set = "state = ?, reported = ?, leased = ?, witness_generation = max(witness_generation, ?)"
	if said.NextWake == nil {
		return s.change(id, set, to, said.Reported, said.Leased, said.Generation)
	}
	return s.change(id, set+", next_wake = ?", to, said.Reported, said.Leased, said.Generation, *said.NextWake)
}
