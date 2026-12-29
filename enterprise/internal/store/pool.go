// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"crypto/ed25519"
	"database/sql"
	"errors"
	"fmt"
)

// Credential is that a home is known, or was, to the Locus of a node which is not
// the one that has the home. Both nodes have a row of that. The secret is in
// neither, and nor is what the home has there or whose it is.
type Credential struct {
	Home string
	// Node is the one whose Locus it is, and By the one that has the home, by whose
	// word the home is known there. At the node itself that never becomes another: what
	// a home keeps there is known by its id, and is whoever's has a credential of it.
	Node, By string
	// Epoch counts what the one says to the other of it. It only rises, also once
	// the home is known there no more: what is said by one that is not greater is
	// old, and is not heeded.
	Epoch int64
	// Live is whether the home may be known there.
	Live bool
}

// Behind is of what is said of a home's credential by an epoch that is no later
// than the last that was heeded.
type Behind struct{ Epoch int64 }

func (b *Behind) Error() string {
	return fmt.Sprintf("it is of epoch %d at the latest by now", b.Epoch)
}

// ErrOther is of a home that is known here by another node's word, or was.
var ErrOther = errors.New("the home is another node's")

// ErrOwn is of a home that this node has itself, whose credential here is by no
// other node's word.
var ErrOwn = errors.New("the home is this node's own")

// ErrRemoved is of a home that is this node's no more.
var ErrRemoved = errors.New("the home is not this node's")

// Credentials are all there are, those too that are live no more.
func (s *Store) Credentials() ([]Credential, error) {
	rows, err := s.db.Query("SELECT home_id, node_id, by_node, epoch, live FROM credentials ORDER BY home_id, node_id")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var all []Credential
	for rows.Next() {
		var c Credential
		if err := rows.Scan(&c.Home, &c.Node, &c.By, &c.Epoch, &c.Live); err != nil {
			return nil, err
		}
		all = append(all, c)
	}
	return all, rows.Err()
}

const written = `INSERT INTO credentials (home_id, node_id, by_node, epoch, live) VALUES (?, ?, ?, ?, ?)
	ON CONFLICT (home_id, node_id) DO UPDATE SET by_node = excluded.by_node, epoch = excluded.epoch, live = excluded.live`

// Draw is the epoch by which the node by, which is this one and has the home, says
// the next thing of the home's credential at the node: later than every one before
// it and than after. It is on the disk before anything is said by it, and from then
// on the home may be known there, until Ended. It is ErrUntrusted for a node that is
// not trusted.
func (s *Store) Draw(home, node, by string, after int64) (epoch int64, err error) {
	return epoch, s.write(func(tx *sql.Tx) error {
		if err := isNode(tx, node); err != nil {
			return err
		}
		if own, err := isOwn(tx, home); err != nil || !own {
			return errors.Join(ErrRemoved, err)
		}
		if err := tx.QueryRow("SELECT coalesce((SELECT max(epoch) FROM credentials WHERE home_id = ? AND node_id = ?), 0)", home, node).Scan(&epoch); err != nil {
			return err
		}
		epoch = max(epoch, after) + 1
		_, err := tx.Exec(written, home, node, by, epoch, true)
		return err
	})
}

// Withdraw is the epoch by which this node says that the home, whoever has it by
// now, is to be known at the node no more. It may be known there until Ended.
func (s *Store) Withdraw(home, node string, after int64) (epoch int64, err error) {
	return epoch, s.write(func(tx *sql.Tx) error {
		return tx.QueryRow("UPDATE credentials SET epoch = max(epoch, ?) + 1 WHERE home_id = ? AND node_id = ? RETURNING epoch", after, home, node).Scan(&epoch)
	})
}

// Ended writes down that the home is not known at the node any more. The epoch
// stays, and nothing older is heeded or said again.
func (s *Store) Ended(home, node string) error {
	return s.one("credential of "+home+" at "+node, "UPDATE credentials SET live = 0 WHERE home_id = ? AND node_id = ?", home, node)
}

// Heed writes down what the node c.By says of a home's credential at this node,
// c.Node, before anything comes of it: from then on nothing of the same epoch or an
// earlier one is heeded, whoever says it again, which is *Behind. It is ErrUntrusted
// unless By is trusted by the key.
//
// The first node by whose word a home is known here is the only one there ever is,
// also once the home is known no more: any other's word is ErrOther. That two nodes are
// both trusted here does not have the one trust the other. A home that this node has
// itself is ErrOwn: what is said to be live of one is not written down, and what is said
// to have ended is.
func (s *Store) Heed(c Credential, key ed25519.PublicKey) (err error) {
	var own bool
	err = s.write(func(tx *sql.Tx) error {
		if err := isTrusted(tx, c.By, key); err != nil {
			return err
		}
		if own, err = isOwn(tx, c.Home); err != nil {
			return err
		}
		if own && c.Live {
			return ErrOwn
		}
		var last Behind
		var by string
		err := tx.QueryRow("SELECT epoch, by_node FROM credentials WHERE home_id = ? AND node_id = ?", c.Home, c.Node).Scan(&last.Epoch, &by)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		switch {
		case by != "" && by != c.By:
			return ErrOther
		case c.Epoch <= last.Epoch:
			return &last
		case own && by == "":
			return ErrOwn // Nothing of it was ever live.
		}
		_, err = tx.Exec(written, c.Home, c.Node, c.By, c.Epoch, c.Live)
		return err
	})
	if err == nil && own {
		return ErrOwn
	}
	return err
}

// Known is the credential that a home has, or had, at the node, and whether there ever
// was one. A home that this node has itself has none that is live by another's word.
func (s *Store) Known(home, node string) (c Credential, is bool, err error) {
	c = Credential{Home: home, Node: node}
	err = s.db.QueryRow(`SELECT by_node, epoch, live AND NOT EXISTS (SELECT 1 FROM homes WHERE id = home_id AND state <> ?)
		FROM credentials WHERE home_id = ? AND node_id = ?`, Removed, home, node).Scan(&c.By, &c.Epoch, &c.Live)
	if errors.Is(err, sql.ErrNoRows) {
		return c, false, nil
	}
	return c, err == nil, err
}

// isOwn is whether this node has the home.
func isOwn(tx *sql.Tx, home string) (own bool, err error) {
	return own, tx.QueryRow("SELECT EXISTS (SELECT 1 FROM homes WHERE id = ? AND state <> ?)", home, Removed).Scan(&own)
}

// isNode fails unless the node has a row: its operator trusts it.
func isNode(tx *sql.Tx, id string) error {
	var is bool
	if err := tx.QueryRow("SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?)", id).Scan(&is); err != nil {
		return err
	}
	if !is {
		return ErrUntrusted
	}
	return nil
}

// Drain is whether this node, as one that runs virtual machines for the group's
// homes, is to be rid of all it has of them.
type Drain string

const (
	DrainReady    Drain = "ready"
	DrainDraining Drain = "draining"
	// Drained is one that had nothing left, and has nothing come to it: it may have
	// said so to whoever takes the machine away.
	Drained Drain = "drained"
)

// Drain is how this node stands.
func (s *Store) Drain() (is Drain, err error) {
	return is, s.db.QueryRow("SELECT drain FROM pool").Scan(&is)
}

// SetDrain writes down how this node stands.
func (s *Store) SetDrain(to Drain) error {
	return s.one("pool", "UPDATE pool SET drain = ?", to)
}

// NextEpoch is the epoch that this node's reports are of from now on, later than
// every one before it and no earlier than least, which has one whose hostd.db was
// put back be heard again.
func (s *Store) NextEpoch(least int64) (epoch int64, err error) {
	return epoch, s.write(func(tx *sql.Tx) error {
		return tx.QueryRow("UPDATE pool SET report_epoch = max(report_epoch + 1, ?) RETURNING report_epoch", least).Scan(&epoch)
	})
}
