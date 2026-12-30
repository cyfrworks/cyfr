// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"crypto/ed25519"
	"database/sql"
	"errors"

	"modernc.org/sqlite"
)

// TransferState is how far a home has come on its way to another node.
type TransferState string

const (
	TransferPreparing TransferState = "preparing"
	TransferDraining  TransferState = "draining"
	TransferShipped   TransferState = "shipped"
	TransferHandedOff TransferState = "handed_off"
	TransferClaimed   TransferState = "claimed"
	TransferRouted    TransferState = "routed"
	TransferDone      TransferState = "done"
	TransferAbandoned TransferState = "abandoned"
)

// Finished is whether nothing more comes of a transfer in the state.
func (s TransferState) Finished() bool { return s == TransferDone || s == TransferAbandoned }

// Transfer is one move of a home from a node to another, each of which has a
// row of it. The row stays when it is over: what was said of it once may be said
// again by whoever kept it, and begins nothing by that.
type Transfer struct {
	ID string
	// Home is the home's id, and Host its name.
	Home, Host string
	// From and To are the ids of the two nodes.
	From, To string
	State    TransferState
	// Predecessor is the last generation of the home on the node it leaves, and
	// Claimed the first on the one it comes to: 0 until each is known.
	Predecessor, Claimed int64
	// KID names the key that the home's keyring is sealed to on its way. It is
	// empty until there is one.
	KID string
	// Without is whether what the home's programs keep on the node it leaves may
	// be left behind, and is gone with the home there.
	Without bool
	// Started is when it began, in Unix milliseconds.
	Started int64
	// Restored is whether hostd.db was put back while it was under way.
	Restored Restored
}

// Restored is what the row of a transfer is by a hostd.db that was put back.
type Restored int

const (
	// Before is of a row that says what was so before. Nothing is done by it: whose the home is
	// by now is asked, and that takes its place (internal/restored).
	Before Restored = 1
	// Known is of one that is by that. What is here of the home is from before still.
	Known Restored = 2
)

// ErrTransferring is of a home that is in a transfer already.
var ErrTransferring = errors.New("the home is in a transfer that is not over: `cyfr-hostd transfer list` says which")

// notUnique is SQLite's code for a row that a unique index refuses, of which
// transfers and standbys each have one beside their key.
const notUnique = 2067

// unique is err, or is where that is of such an index.
func unique(err, is error) error {
	var of *sqlite.Error
	if errors.As(err, &of) && of.Code() == notUnique {
		return is
	}
	return err
}

// Transfers are all there are, the oldest first, those that are over too.
func (s *Store) Transfers() ([]Transfer, error) {
	rows, err := s.asks(`SELECT id, home_id, host, from_node, to_node, state, predecessor_generation, claimed_generation, kid, without_programs, started_at, restored
		FROM transfers ORDER BY rowid`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var transfers []Transfer
	for rows.Next() {
		var t Transfer
		if err := rows.Scan(&t.ID, &t.Home, &t.Host, &t.From, &t.To, &t.State, &t.Predecessor, &t.Claimed, &t.KID, &t.Without, &t.Started, &t.Restored); err != nil {
			return nil, err
		}
		transfers = append(transfers, t)
	}
	return transfers, rows.Err()
}

// AddTransfer writes a new transfer down. It is ErrTransferring while another
// of the same home is not over.
func (s *Store) AddTransfer(t Transfer) error {
	return s.write(func(tx *sql.Tx) error { return addTransfer(tx, t) })
}

func addTransfer(tx *sql.Tx, t Transfer) error {
	_, err := tx.Exec(`INSERT INTO transfers (id, home_id, host, from_node, to_node, state, predecessor_generation, claimed_generation, kid, without_programs, started_at, restored)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, t.ID, t.Home, t.Host, t.From, t.To, t.State, t.Predecessor, t.Claimed, t.KID, t.Without, t.Started, t.Restored)
	return unique(err, ErrTransferring)
}

// MoveTransfer writes down the state a transfer is in, and with it, in one
// step, the generations and the key that are known by then. The rest of the
// row is as it was made, and one that is over stays as it is.
//
// A home that is handed to this node by it is known to the Locus by no other's word from
// then on (gives).
//
// A home that was handed over by then is held for no restore any more, in the same step:
// nothing of it opens here again, so there is nothing to declare of it.
func (s *Store) MoveTransfer(t Transfer) error {
	return s.gives(t.Home, func(tx *sql.Tx) error { return moveTransfer(tx, t) })
}

func moveTransfer(tx *sql.Tx, t Transfer) error {
	if t.State == TransferHandedOff || t.State == TransferClaimed || t.State == TransferRouted {
		if _, err := tx.Exec("UPDATE homes SET held = 0 WHERE id = ? AND state = ?", t.Home, Moving); err != nil {
			return err
		}
	}
	return one(tx, "transfer "+t.ID+" that is under way", `UPDATE transfers SET state = ?2, predecessor_generation = ?3, claimed_generation = ?4, kid = ?5, restored = ?6
		WHERE id = ?1 AND state NOT IN ('done', 'abandoned')`, t.ID, t.State, t.Predecessor, t.Claimed, t.KID, t.Restored)
}

// isTrusted fails unless the node is trusted, by that key: a transfer begins with
// one that is, or not at all, and Untrust waits for its end from then on, unless the node is
// held for a restore.
func isTrusted(tx *sql.Tx, id string, public ed25519.PublicKey) error {
	if err := isNode(tx, id); err != nil {
		return err
	}
	var is bool
	err := tx.QueryRow("SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ? AND public_key = ?)", id, []byte(public)).Scan(&is)
	if err == nil && !is {
		err = ErrUntrusted
	}
	return err
}

// Send writes a transfer down that takes a home of this node's away, if the home
// may go: it is this node's to give, and no node stands by for it. Whether it is
// awake is no matter. The node it goes to is known by the key to, or it is
// ErrUntrusted.
func (s *Store) Send(t Transfer, to ed25519.PublicKey) error {
	return s.write(func(tx *sql.Tx) error {
		if err := isTrusted(tx, t.To, to); err != nil {
			return err
		}
		if err := isFree(tx, t.Home); err != nil {
			return err
		}
		if err := isAlone(tx, t.Home); err != nil {
			return err
		}
		return addTransfer(tx, t)
	})
}

// isFree fails unless the home is this node's to give to another: it is kept in
// object storage, its operator has nothing to see to, and nothing holds it here.
func isFree(tx *sql.Tx, home string) error {
	var is bool
	err := tx.QueryRow("SELECT EXISTS (SELECT 1 FROM homes WHERE id = ? AND replicated = 1 AND reported = 0 AND state IN ('closed', 'waking', 'open', 'draining'))", home).Scan(&is)
	if err == nil && !is {
		err = errors.New("the home is held here, waits for its operator, or is not kept in object storage")
	}
	return err
}

// Stays is ErrTransferring while a transfer of the home is not over here.
func (s *Store) Stays(home string) error {
	return s.write(func(tx *sql.Tx) error { return staysPut(tx, home) })
}

// staysPut fails while a transfer of the home is not over.
func staysPut(tx *sql.Tx, home string) error {
	return isNone(tx, ErrTransferring, "SELECT 1 FROM transfers WHERE home_id = ? AND state NOT IN ('done', 'abandoned')", home)
}

// isNone is why where there is any such row.
func isNone(tx *sql.Tx, why error, rows string, values ...any) error {
	var is bool
	err := tx.QueryRow("SELECT EXISTS ("+rows+")", values...).Scan(&is)
	if err == nil && is {
		err = why
	}
	return err
}

// Expect writes down, in one step, a home that is to come to this node and the
// transfer it comes by. Its users, its name and its folder are its own by that,
// and nobody opens it. The node it comes from is known by the key from, or it is
// ErrUntrusted. kept is whether something is kept here under its id, which the home has
// from then on, and shown are its handovers: it is *Elses where that is not by the word of
// the node it comes from. It is ErrStandby while this node has yet to be done with standing by
// for the home, which takes away whatever is here of it.
func (s *Store) Expect(h Home, kept bool, shown [][]byte, t Transfer, from ed25519.PublicKey) error {
	return s.write(func(tx *sql.Tx) error {
		if err := isTrusted(tx, t.From, from); err != nil {
			return err
		}
		if err := isAlone(tx, h.ID); err != nil {
			return err
		}
		if err := add(tx, h); err != nil {
			return err
		}
		if err := s.comes(tx, h.ID, t.To, t.From, kept, shown); err != nil {
			return err
		}
		return addTransfer(tx, t)
	})
}

// Shift moves a home from a state to another and its transfer with it, in one
// step: neither is ever on the disk without the other.
func (s *Store) Shift(t Transfer, from, to State) error {
	return s.gives(t.Home, func(tx *sql.Tx) error {
		if err := one(tx, "home "+t.Home+" that is "+string(from), "UPDATE homes SET state = ? WHERE id = ? AND state = ?", to, t.Home, from); err != nil {
			return err
		}
		return moveTransfer(tx, t)
	})
}

// Succeed has a transfer be over and another of the same home be in its place, in one step with
// the state that the home is in: what a transfer from before hostd.db was put back says is not
// what the home is by now (Transfer.Restored). from is empty where the home is not here.
func (s *Store) Succeed(over, next Transfer, from, to State) error {
	return s.gives(over.Home, func(tx *sql.Tx) error {
		if err := moveTransfer(tx, over); err != nil {
			return err
		}
		return resumes(tx, next, from, to)
	})
}

// Resume writes down a transfer that this node began and has no row of any more, since hostd.db
// was put back, in one step with the state that the home is in, as Succeed has it.
func (s *Store) Resume(t Transfer, from, to State) error {
	return s.write(func(tx *sql.Tx) error { return resumes(tx, t, from, to) })
}

func resumes(tx *sql.Tx, t Transfer, from, to State) error {
	if from != "" {
		if err := one(tx, "home "+t.Home+" that is "+string(from), "UPDATE homes SET state = ? WHERE id = ? AND state = ?", to, t.Home, from); err != nil {
			return err
		}
	}
	if err := addTransfer(tx, t); err != nil {
		return err
	}
	return moveTransfer(tx, t)
}
