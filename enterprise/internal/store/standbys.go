// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"crypto/ed25519"
	"database/sql"
	"errors"
)

// StandbyState is how far it has come that a node stands by for a home. The node
// that has the home has it be one of the first three, and the one that stands by
// has it be standing, taking, or leaving.
type StandbyState string

const (
	// StandbyNaming is until the home's claim names the node, and StandbyNamed
	// from then on. StandbyClearing is until the claim names nobody any more.
	StandbyNaming   StandbyState = "naming"
	StandbyNamed    StandbyState = "named"
	StandbyClearing StandbyState = "clearing"
	StandbyStanding StandbyState = "standing"
	// StandbyTaking is from before the node first tries to take the home over until it
	// has, or until nothing that it wrote for that can be done any more.
	StandbyTaking StandbyState = "taking"
	// StandbyLeaving is from before the node first takes away what it made for the home,
	// which it is not to stand by for any more, until all of that is gone.
	StandbyLeaving StandbyState = "leaving"
	// StandbyTaken is over since the node took the home over, and StandbyCleared
	// since it is not to stand by any more.
	StandbyTaken   StandbyState = "taken"
	StandbyCleared StandbyState = "cleared"
)

// Finished is whether nothing more comes of one in the state.
func (s StandbyState) Finished() bool { return s == StandbyTaken || s == StandbyCleared }

// Custody is what a home's teller keeps, as it says it: the last generation it
// served, and what it is known by, which is another for any change of it.
type Custody struct {
	Generation int64
	Revision   string
}

// Stand is a node that may take a home over from the one that has it, each of
// which has a row of that. The row stays when it is over, as a transfer's does.
type Stand struct {
	ID string
	// Home is the home's id, and Host its name.
	Home, Host string
	// Primary is the id of the node that has the home, and Node that of the one
	// that stands by.
	Primary, Node string
	State         StandbyState
	// KID names the key that the node waits for the home's keyring by, or is empty
	// where it waits by none.
	KID string
	// Holds is what the node has of the home's teller, and Now what that keeps where
	// the home is, by the last each of the two heard. Covers is the last opening of
	// the home, by its claim, that Now was so after.
	Holds, Now Custody
	Covers     int64
	// Seq counts what the two have of Now and Covers: another is a greater one, and
	// what is said by one that is not greater is old.
	Seq int64
	// WitnessSeq counts, in the same way, what is said of how far the home has come.
	WitnessSeq int64
	// Pinned is the version of the home's claim that the node takes the home over in
	// the place of, while it is taking, and empty else.
	Pinned string
	// Started is when it began, in Unix milliseconds.
	Started int64
	// Restored is as a Transfer has it: Known is of a takeover that this node's operator said is
	// this node's own, since hostd.db was put back, and that is gone on with.
	Restored Restored
}

// Current is whether the node has what the home's teller keeps now, as far as it
// was told.
func (s Stand) Current() bool { return s.Now.Revision != "" && s.Holds == s.Now }

var (
	// ErrStandby is of a home that a node stands by for.
	ErrStandby = errors.New("a node stands by for the home: `cyfr-hostd standby clear` ends that")
	// ErrStands is of a node that stands by for a home of this one's, or that has
	// one which this node stands by for.
	ErrStands = errors.New("it stands by for a home of this node, or this node for one of its: `cyfr-hostd standby list` says which")
)

// Standbys are all there are, the oldest first, those that are over too.
func (s *Store) Standbys() ([]Stand, error) {
	rows, err := s.asks(`SELECT id, home_id, host, primary_node, standby_node, state, kid, holds_generation, holds_revision, now_generation, now_revision, covers_generation, seq, witness_seq, pinned_version, started_at, restored
		FROM standbys ORDER BY rowid`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var all []Stand
	for rows.Next() {
		var b Stand
		if err := rows.Scan(&b.ID, &b.Home, &b.Host, &b.Primary, &b.Node, &b.State, &b.KID, &b.Holds.Generation, &b.Holds.Revision, &b.Now.Generation, &b.Now.Revision, &b.Covers, &b.Seq, &b.WitnessSeq, &b.Pinned, &b.Started, &b.Restored); err != nil {
			return nil, err
		}
		all = append(all, b)
	}
	return all, rows.Err()
}

// AddStand writes one down that is over before anything was made by it.
func (s *Store) AddStand(b Stand) error {
	return s.write(func(tx *sql.Tx) error { return addStand(tx, b) })
}

func addStand(tx *sql.Tx, b Stand) error {
	_, err := tx.Exec(`INSERT INTO standbys (id, home_id, host, primary_node, standby_node, state, kid, holds_generation, holds_revision, now_generation, now_revision, covers_generation, seq, witness_seq, pinned_version, started_at, restored)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, b.ID, b.Home, b.Host, b.Primary, b.Node, b.State, b.KID, b.Holds.Generation, b.Holds.Revision, b.Now.Generation, b.Now.Revision, b.Covers, b.Seq, b.WitnessSeq, b.Pinned, b.Started, b.Restored)
	return unique(err, ErrStandby)
}

// MoveStand writes down the state that one is in, and with it, in one step, what
// the node has and is to have of the home's teller. The rest of the row is as it
// was made, and one that is over stays as it is.
//
// A home that this node takes over by it is known to the Locus by no other's word from then
// on (gives).
func (s *Store) MoveStand(b Stand) error {
	return s.gives(b.Home, func(tx *sql.Tx) error { return moveStand(tx, b) })
}

// ShiftStand is MoveStand in one step with the state that the home is in.
func (s *Store) ShiftStand(b Stand, from, to State) error {
	return s.gives(b.Home, func(tx *sql.Tx) error {
		if err := one(tx, "home "+b.Home+" that is "+string(from), "UPDATE homes SET state = ? WHERE id = ? AND state = ?", to, b.Home, from); err != nil {
			return err
		}
		return moveStand(tx, b)
	})
}

func moveStand(tx *sql.Tx, b Stand) error {
	return one(tx, "standby "+b.ID+" that is not over", `UPDATE standbys SET state = ?2, kid = ?3, holds_generation = ?4, holds_revision = ?5, now_generation = ?6, now_revision = ?7, covers_generation = ?8, seq = ?9, witness_seq = ?10, pinned_version = ?11, restored = ?12
		WHERE id = ?1 AND state NOT IN ('taken', 'cleared')`, b.ID, b.State, b.KID, b.Holds.Generation, b.Holds.Revision, b.Now.Generation, b.Now.Revision, b.Covers, b.Seq, b.WitnessSeq, b.Pinned, b.Restored)
}

// Appoint writes down that the node is to stand by for a home of this node's, if
// the home may have one: as one that may go to another node, and that is not on its
// way to one. The node is known by the key, or it is ErrUntrusted.
func (s *Store) Appoint(b Stand, key ed25519.PublicKey) error {
	return s.write(func(tx *sql.Tx) error {
		if err := isTrusted(tx, b.Node, key); err != nil {
			return err
		}
		if err := isFree(tx, b.Home); err != nil {
			return err
		}
		if err := staysPut(tx, b.Home); err != nil {
			return err
		}
		return addStand(tx, b)
	})
}

// StandBy writes down, in one step, a home of another node's that this one stands
// by for, and that it does. Its users, its name and its folder are its own by that,
// and nobody opens it. The node that has the home is known by the key, or it is
// ErrUntrusted. kept and shown are as Expect has them. It is ErrTransferring while a transfer
// of the home is not over here: one by which it does not come takes away whatever is here of it.
func (s *Store) StandBy(h Home, kept bool, shown [][]byte, b Stand, key ed25519.PublicKey) error {
	return s.write(func(tx *sql.Tx) error {
		if err := isTrusted(tx, b.Primary, key); err != nil {
			return err
		}
		if err := staysPut(tx, h.ID); err != nil {
			return err
		}
		if err := add(tx, h); err != nil {
			return err
		}
		if err := s.comes(tx, h.ID, b.Node, b.Primary, kept, shown); err != nil {
			return err
		}
		return addStand(tx, b)
	})
}

// Alone is ErrStandby while a node stands by for the home, or this one does: also while this
// one is leaving it.
func (s *Store) Alone(home string) error {
	return s.write(func(tx *sql.Tx) error { return isAlone(tx, home) })
}

// isAlone fails while a node stands by for the home, or this one does.
func isAlone(tx *sql.Tx, home string) error {
	return isNone(tx, ErrStandby, "SELECT 1 FROM standbys WHERE home_id = ? AND state NOT IN ('taken', 'cleared')", home)
}
