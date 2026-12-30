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
	// word the home is known there. At the node itself that becomes another only by the
	// word of the one it is (Hand), or of the node's own operator (Rebind): what a home
	// keeps there is known by its id, and is whoever's has a credential of it.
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

// ErrUnknown is of a home that was never known here by another node's word.
var ErrUnknown = errors.New("the home was never known to this node's Locus by another node's word")

// ErrOwn is of a home that this node has itself, whose credential here is by no
// other node's word.
var ErrOwn = errors.New("the home is this node's own")

// ErrRemoved is of a home that this node has no more.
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
		var has bool
		if err := tx.QueryRow("SELECT EXISTS (SELECT 1 FROM homes WHERE id = ? AND state <> ?)", home, Removed).Scan(&has); err != nil || !has {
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
// The first node by whose word a home is known here is the only one whose word counts,
// also once the home is known no more, until that is handed on (Hand, Rebind): any
// other's word is ErrOther. That two nodes are both trusted here does not have the one
// trust the other. A home that this node has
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

// Forgot takes away what is written down of a home of this node's at another: nothing of
// it is there any more, or that is another's to say. The other node's own row is not
// touched by it, and has the epoch that nothing older is heeded by.
func (s *Store) Forgot(home, node, by string) error {
	return s.write(func(tx *sql.Tx) error {
		_, err := tx.Exec("DELETE FROM credentials WHERE home_id = ? AND node_id = ? AND by_node = ?", home, node, by)
		return err
	})
}

// Inherit writes down that a home which has come to this node, by, may keep something at
// each of the nodes, whichever of them this one trusts. It is known at none by that.
func (s *Store) Inherit(home, by string, nodes []string) error {
	return s.write(func(tx *sql.Tx) error {
		for _, node := range nodes {
			if node == by {
				continue // What it keeps here is the home's own by now.
			}
			// The node says which epoch it heard last, once it is told something older.
			if _, err := tx.Exec(`INSERT INTO credentials (home_id, node_id, by_node, epoch, live) VALUES (?, ?, ?, 1, 0)
				ON CONFLICT (home_id, node_id) DO UPDATE SET by_node = excluded.by_node`, home, node, by); err != nil {
				return err
			}
		}
		return nil
	})
}

// Handed are the credentials that homes had elsewhere by the word of the node by, this one,
// which has them no more, or not yet again. Whose each is by now is for its claim to say:
// where that is another node, the node that it is at has yet to be told.
func (s *Store) Handed(by string) (all []Credential, err error) {
	rows, err := s.db.Query(`SELECT home_id, node_id, by_node, epoch, live FROM credentials WHERE by_node = ?1 AND node_id <> ?1
		AND NOT EXISTS (SELECT 1 FROM homes WHERE id = home_id AND state NOT IN ('moving', 'standby', 'removed'))
		ORDER BY home_id, node_id`, by)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var c Credential
		if err := rows.Scan(&c.Home, &c.Node, &c.By, &c.Epoch, &c.Live); err != nil {
			return nil, err
		}
		all = append(all, c)
	}
	return all, rows.Err()
}

// Hand writes down that a home is known at this node, c.Node, by the word of the node to
// from now on, and not by c.By's any more, which says so by an epoch as Heed has it. It is
// ErrUntrusted unless both are trusted, c.By by the key, ErrOther where the home is known
// by neither's word, and nothing changes where it is known by to's already.
func (s *Store) Hand(c Credential, key ed25519.PublicKey, to string) error {
	return s.write(func(tx *sql.Tx) error {
		if err := isTrusted(tx, c.By, key); err != nil {
			return err
		}
		was, err := boundTo(tx, c.Home, c.Node, to)
		if err != nil || was.By == to {
			return err
		}
		if was.By != c.By {
			return ErrOther
		}
		if c.Epoch <= was.Epoch {
			return &Behind{was.Epoch}
		}
		_, err = tx.Exec(written, c.Home, c.Node, to, c.Epoch, false)
		return err
	})
}

// Unbind has the home not be known at this node any more, node, before its word there is
// the node to's (Rebind), and is the credential as it was. One that is known by to's word
// already stays as it is.
func (s *Store) Unbind(home, node, to string) (was Credential, err error) {
	return was, s.write(func(tx *sql.Tx) error {
		if was, err = boundTo(tx, home, node, to); err != nil || was.By == to {
			return err
		}
		_, err = tx.Exec("UPDATE credentials SET live = 0 WHERE home_id = ? AND node_id = ?", home, node)
		return err
	})
}

// Rebind writes down that a home is known at this node, node, by the word of the node to
// from now on, whoever's it was: this node's operator says so. It is of a later epoch than
// any that was heeded, and is no more live than Unbind left it. It is ErrUntrusted for a
// node that is not trusted, ErrUnknown for a home that was never known here, and ErrOwn
// for one of this node's own, unless it is by the word of the node that it came from.
func (s *Store) Rebind(home, node, to string) error {
	return s.write(func(tx *sql.Tx) error {
		was, err := boundTo(tx, home, node, to)
		if err != nil || was.By == to {
			return err
		}
		if was.Live {
			return errors.New("the home may be known here still")
		}
		_, err = tx.Exec(written, home, node, to, was.Epoch+1, false)
		return err
	})
}

// Bind is Rebind of a home of which nothing is written down here, and something is kept.
func (s *Store) Bind(home, node, to string) error {
	return s.write(func(tx *sql.Tx) error {
		if _, err := boundTo(tx, home, node, to); !errors.Is(err, ErrUnknown) {
			return err
		}
		_, err := tx.Exec(written, home, node, to, 1, false)
		return err
	})
}

// boundTo is what is written down here of a home that is to be known by the word of the
// node to, if that may be.
func boundTo(tx *sql.Tx, home, node, to string) (was Credential, err error) {
	was = Credential{Home: home, Node: node}
	if err := isNode(tx, to); err != nil {
		return was, err
	}
	own, err := isOwn(tx, home)
	if err == nil && own {
		// Of one that came from that node this gives nobody anything.
		if err = tx.QueryRow("SELECT NOT "+camefrom, home, node, to).Scan(&own); err == nil && own {
			err = ErrOwn
		}
	}
	if err != nil {
		return was, err
	}
	was, is, err := bound(tx, home, node)
	if err == nil && !is {
		err = ErrUnknown
	}
	return was, err
}

// Known is the credential that a home has, or had, at the node, and whether there ever
// was one. A home that this node has a row of has none that is live by another's word.
func (s *Store) Known(home, node string) (c Credential, is bool, err error) {
	c = Credential{Home: home, Node: node}
	err = s.db.QueryRow(`SELECT by_node, epoch, live AND NOT EXISTS (SELECT 1 FROM homes WHERE id = home_id)
		FROM credentials WHERE home_id = ? AND node_id = ?`, home, node).Scan(&c.By, &c.Epoch, &c.Live)
	if errors.Is(err, sql.ErrNoRows) {
		return c, false, nil
	}
	return c, err == nil, err
}

// isOwn is whether this node has a row of the home. For as long as it does nobody else's word
// counts here for the home, nor for what it keeps: also of one that is removed, whose row
// goes once nothing is left that is to be deleted.
func isOwn(tx *sql.Tx, home string) (own bool, err error) {
	return own, tx.QueryRow("SELECT EXISTS (SELECT 1 FROM homes WHERE id = ?)", home).Scan(&own)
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
