// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"database/sql"
	"errors"
	"fmt"
)

// What the programs of a home keep on a node is found there by the home's id. Whose it is
// is no matter of that id: it is written down, and asked before a home is given it and
// before it is deleted.
//
// It is there by the word of the node that had the home be known here (Credential.By), or
// is of a home that was made here, which came by nobody's. A home that comes from another
// node has what is here by that node's word, which is written down with its row (comes).
// Nobody else's word changes that for as long as the home has a row.

// Elses is of what is kept on a node under a home's id and is not that home's, as far as
// is written down there. By is the node by whose word it is there, or empty where nothing
// says whose it is.
type Elses struct{ Home, By string }

func (e *Elses) Error() string {
	const says = "`cyfr-hostd node rebind %s NODE`, typed on the node that keeps it"
	if e.By == "" {
		return fmt.Sprintf("something is kept under the home's id, and nothing says whose it is: it stays, and the home does not get it. If it is the home's, "+says+" with the node that the home comes from, says so", e.Home)
	}
	return fmt.Sprintf("what is kept under the home's id is there by the word of the node %s: it stays, and this home does not get it. That node hands it on where the home is another's by now. Where it cannot, "+says+", says whose it is", e.By, e.Home)
}

// bound is what is written down of the home at the node, if anything is.
func bound(tx *sql.Tx, home, node string) (c Credential, is bool, err error) {
	c = Credential{Home: home, Node: node}
	err = tx.QueryRow("SELECT by_node, epoch, live FROM credentials WHERE home_id = ? AND node_id = ?", home, node).Scan(&c.By, &c.Epoch, &c.Live)
	if errors.Is(err, sql.ErrNoRows) {
		return c, false, nil
	}
	return c, err == nil, err
}

// Whose fails, by *Elses, unless the word of the node by, another one, is what counts at the
// node, this one, for a home and for what is kept here under its id: it is written down, or
// nothing is, and nothing is kept.
func (s *Store) Whose(home, node, by string, kept bool) error {
	return s.write(func(tx *sql.Tx) error {
		c, is, err := bound(tx, home, node)
		if err == nil && (is && c.By != by || !is && kept) {
			err = &Elses{home, c.By}
		}
		return err
	})
}

// comes writes down that a home comes to the node, this one, from another, by whose word is
// what it has here from then on. Where another's word is written down it is *Elses, unless
// nothing is here by that.
func comes(tx *sql.Tx, home, node, from string, kept bool) error {
	c, is, err := bound(tx, home, node)
	switch {
	case err != nil || is && c.By == from:
		return err
	case kept || c.Live:
		return &Elses{home, c.By}
	}
	_, err = tx.Exec(written, home, node, from, c.Epoch+1, false)
	return err
}

// camefrom is whether the home came to the node, this one, from the other: by a transfer, or
// by being taken over, or it is to by either.
const camefrom = `(EXISTS (SELECT 1 FROM transfers WHERE home_id = ?1 AND to_node = ?2 AND from_node = ?3 AND state <> 'abandoned')
	OR EXISTS (SELECT 1 FROM standbys WHERE home_id = ?1 AND standby_node = ?2 AND primary_node = ?3 AND state <> 'cleared'))`

// Owns fails, by *Elses, unless what is kept at the node, this one, under the id of a home
// that this one has a row of is the home's: it was made here, and nobody's word is written
// down, or it came from the node by whose word that is.
func (s *Store) Owns(home, node string) error {
	return s.write(func(tx *sql.Tx) error {
		c, is, err := bound(tx, home, node)
		if err != nil {
			return err
		}
		asks, values := "SELECT "+camefrom, []any{home, node, c.By}
		if !is {
			asks = `SELECT NOT EXISTS (SELECT 1 FROM transfers WHERE home_id = ?1 AND to_node = ?2 AND state <> 'abandoned')
				AND NOT EXISTS (SELECT 1 FROM standbys WHERE home_id = ?1 AND standby_node = ?2 AND state <> 'cleared')`
			values = values[:2]
		}
		var own bool
		if err := tx.QueryRow(asks, values...).Scan(&own); err != nil {
			return err
		}
		if !own {
			return &Elses{home, c.By}
		}
		return nil
	})
}
