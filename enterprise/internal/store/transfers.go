// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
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
// row of it.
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
	// Started is when it began, in Unix milliseconds.
	Started int64
}

// ErrTransferring is of a home that is in a transfer already.
var ErrTransferring = errors.New("the home is in another transfer, which is not over")

// notUnique is SQLite's code for a row that a unique index refuses, of which
// transfers has one beside its key.
const notUnique = 2067

func transferring(err error) error {
	var is *sqlite.Error
	if errors.As(err, &is) && is.Code() == notUnique {
		return ErrTransferring
	}
	return err
}

// Transfers are all there are, the oldest first, those that are over too.
func (s *Store) Transfers() ([]Transfer, error) {
	rows, err := s.db.Query(`SELECT id, home_id, host, from_node, to_node, state, predecessor_generation, claimed_generation, kid, started_at
		FROM transfers ORDER BY rowid`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var transfers []Transfer
	for rows.Next() {
		var t Transfer
		if err := rows.Scan(&t.ID, &t.Home, &t.Host, &t.From, &t.To, &t.State, &t.Predecessor, &t.Claimed, &t.KID, &t.Started); err != nil {
			return nil, err
		}
		transfers = append(transfers, t)
	}
	return transfers, rows.Err()
}

// AddTransfer writes a new transfer down. It is ErrTransferring while another
// of the same home is not over.
func (s *Store) AddTransfer(t Transfer) error {
	return s.write(func(tx *sql.Tx) error {
		_, err := tx.Exec(`INSERT INTO transfers (id, home_id, host, from_node, to_node, state, predecessor_generation, claimed_generation, kid, started_at)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, t.ID, t.Home, t.Host, t.From, t.To, t.State, t.Predecessor, t.Claimed, t.KID, t.Started)
		return transferring(err)
	})
}

// MoveTransfer writes down the state a transfer is in, and with it, in one
// step, the generations and the key that are known by then. The rest of the
// row is as it was made, and one that is over stays as it is.
func (s *Store) MoveTransfer(t Transfer) error {
	return s.one("transfer "+t.ID+" that is under way", `UPDATE transfers SET state = ?2, predecessor_generation = ?3, claimed_generation = ?4, kid = ?5
		WHERE id = ?1 AND state NOT IN ('done', 'abandoned')`, t.ID, t.State, t.Predecessor, t.Claimed, t.KID)
}

// RemoveTransfer takes the row of a transfer away that is over.
func (s *Store) RemoveTransfer(id string) error {
	return s.one("transfer "+id+" that is over", "DELETE FROM transfers WHERE id = ? AND state IN ('done', 'abandoned')", id)
}
