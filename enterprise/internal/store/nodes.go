// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"crypto/ed25519"
	"database/sql"
	"errors"
	"fmt"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
)

// NodeState is what a node says of itself in one word.
type NodeState string

const (
	NodeReady    NodeState = "ready"
	NodeDraining NodeState = "draining"
	// NodeOffline is also one that has said nothing yet.
	NodeOffline NodeState = "offline"
)

// Node is a node of the hosting group that this one's operator trusts, and what
// it said last of itself: how much it has, and how many of what. What any of it
// is for is not said, and is not known here.
type Node struct {
	// ID is of Public, by which the node is known. Neither ever changes.
	ID     string
	Public ed25519.PublicKey
	// Dials is where this node's operator says that its cyfr-hostd is asked, a host
	// and a port, or empty where they did not. It is nothing that the node says.
	Dials string
	// Held is one that was trusted by a hostd.db that was put back, and is not before this
	// node's operator says so again (Trusts).
	Held bool

	// Address is the host at which homes of other nodes dial its Locus.
	Address string
	// KVM is whether virtual machines run on it.
	KVM bool
	// Capacity is how much memory it has for them, in bytes, Available what is
	// left of that, and Reserved what is promised and not in use yet.
	Capacity, Available, Reserved int64
	// Processors are how many it has for them, and DiskFree how many bytes.
	Processors, DiskFree int64
	// Active are how many run, and Hibernated how many are on its disk alone,
	// where they have HibernatedBytes. KeptDisks are the disks it keeps.
	Active, Hibernated, HibernatedBytes, KeptDisks int64
	State                                          NodeState
	// Epoch and At place what it says among all it ever said: At is in Unix
	// milliseconds by its own clock, which counts within one epoch. A node that
	// has said nothing has 0 for both.
	Epoch, At int64
}

// ErrUntrusted is of a node that has no row, or another key than the one it has
// there: whoever it is, the operator of this node has not said that it is trusted.
var ErrUntrusted = errors.New("this node does not trust it: `cyfr-hostd node trust` has it do so")

// ErrHeld is ErrUntrusted, of a node that was trusted by a hostd.db that was put back.
var ErrHeld error = heldNode{}

type heldNode struct{}

func (heldNode) Error() string {
	return "hostd.db was put back, and whether this node trusts it still is for its operator to say: `cyfr-hostd node unbar` has every such node be trusted again, and `cyfr-hostd node untrust` this one be no more"
}
func (heldNode) Is(err error) bool { return err == ErrUntrusted }

// ErrMoves is of a node that a home is on its way to or from.
var ErrMoves = errors.New("a home is on its way to it or from it: `cyfr-hostd transfer list` says which")

// said are the columns that a node says of itself, all but its id and its key.
const said = "address, kvm, capacity_bytes, available_bytes, cpu_capacity, active_vms, reserved_bytes, hibernated_vms, hibernated_bytes, kept_disks, disk_free_bytes, state, report_epoch, reported_at"

// Nodes are all there are, by their ids.
func (s *Store) Nodes() ([]Node, error) {
	rows, err := s.db.Query("SELECT id, public_key, dials, held, " + said + " FROM nodes ORDER BY id")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var nodes []Node
	for rows.Next() {
		var n Node
		var public []byte
		if err := rows.Scan(&n.ID, &public, &n.Dials, &n.Held, &n.Address, &n.KVM, &n.Capacity, &n.Available, &n.Processors, &n.Active, &n.Reserved, &n.Hibernated, &n.HibernatedBytes, &n.KeptDisks, &n.DiskFree, &n.State, &n.Epoch, &n.At); err != nil {
			return nil, err
		}
		n.Public = public
		if err := n.is(); err != nil {
			return nil, err
		}
		nodes = append(nodes, n)
	}
	return nodes, rows.Err()
}

// is fails unless the node's id is that of its key.
func (n Node) is() error {
	if len(n.Public) != ed25519.PublicKeySize || identity.IDOf(n.Public) != n.ID {
		return fmt.Errorf("the key is not that of the node %q", n.ID)
	}
	return nil
}

// Trust writes down that the node of that id is known by the key, which is its
// own. It has said nothing of itself by that. One that is trusted already is as
// it was, and one that was held is trusted again.
func (s *Store) Trust(id string, public ed25519.PublicKey) error {
	if err := (Node{ID: id, Public: public}).is(); err != nil {
		return err
	}
	return s.write(func(tx *sql.Tx) error {
		_, err := tx.Exec(`INSERT INTO nodes (id, public_key, address, kvm, capacity_bytes, available_bytes, cpu_capacity, active_vms, reserved_bytes, hibernated_vms, disk_free_bytes, state, report_epoch, reported_at)
			VALUES (?, ?, '', 0, 0, 0, 0, 0, 0, 0, 0, ?, 0, 0) ON CONFLICT (id) DO UPDATE SET held = 0 WHERE public_key = excluded.public_key`, id, []byte(public), NodeOffline)
		if err != nil {
			return err
		}
		var same bool
		if err := tx.QueryRow("SELECT public_key = ? FROM nodes WHERE id = ?", []byte(public), id).Scan(&same); err != nil || !same {
			return errors.Join(fmt.Errorf("the node %s is known by another key", id), err)
		}
		return nil
	})
}

// Dial writes down where the cyfr-hostd of a node that is trusted is asked.
func (s *Store) Dial(id, at string) error {
	return s.one("node "+id, "UPDATE nodes SET dials = ? WHERE id = ?", at, id)
}

// Trusted is the key that the node of that id is known by, or ErrUntrusted.
func (s *Store) Trusted(id string) (ed25519.PublicKey, error) {
	var public []byte
	var held bool
	err := s.db.QueryRow("SELECT public_key, held FROM nodes WHERE id = ?", id).Scan(&public, &held)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrUntrusted
	}
	if err == nil && held {
		return nil, ErrHeld
	}
	if err == nil {
		err = Node{ID: id, Public: public}.is()
	}
	return public, err
}

// emptied are the credentials at a node which said last that it drains and has nothing.
const emptied = `node_id = ?1 AND EXISTS (SELECT 1 FROM nodes WHERE id = ?1
	AND state = 'draining' AND kept_disks = 0 AND active_vms = 0 AND hibernated_vms = 0 AND reserved_bytes = 0)`

// Emptied are the homes that are kept in object storage and of which nothing is written down
// as kept at the node any more once it is trusted no more (Untrust).
func (s *Store) Emptied(id string) (homes []string, err error) {
	rows, err := s.db.Query("SELECT home_id FROM credentials WHERE "+emptied+" AND EXISTS (SELECT 1 FROM homes WHERE id = home_id AND replicated = 1) ORDER BY home_id", id)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var home string
		if err := rows.Scan(&home); err != nil {
			return nil, err
		}
		homes = append(homes, home)
	}
	return homes, rows.Err()
}

// Untrust takes the row of a node away that is of the group no more. It is
// ErrMoves while a home is on its way to the node or from it, and ErrStands while
// one of the two stands by for a home of the other's: each has yet to hear from the
// other then. It is ErrUntrusted for one that has no row.
//
// Each credential that a home of this node's had there, or that a home had here by
// that node's word, is live no more: whoever calls this takes away what is here. Where
// the last it said is that it drains and has nothing, nothing of this node's homes is
// written down as kept there any more: its machine may be gone.
//
// One that is held for a restore goes whatever is under way with it: that is from before, and
// the operator may have trusted it no more since. What there is of it goes on without that
// one's word (internal/transfer, internal/standby).
func (s *Store) Untrust(id string) error {
	return s.write(func(tx *sql.Tx) error {
		// What is under way with one that is trusted no more is no reason not to say so: the
		// first time that it was asked for it was held.
		if err := isNode(tx, id); errors.Is(err, ErrHeld) {
			return untrusts(tx, id)
		} else if err != nil {
			return fmt.Errorf("the node %s: %w", id, err)
		}
		if err := isNone(tx, ErrMoves, "SELECT 1 FROM transfers WHERE ? IN (from_node, to_node) AND state NOT IN ('done', 'abandoned')", id); err != nil {
			return err
		}
		if err := isNone(tx, ErrStands, "SELECT 1 FROM standbys WHERE ? IN (primary_node, standby_node) AND state NOT IN ('taken', 'cleared')", id); err != nil {
			return err
		}
		return untrusts(tx, id)
	})
}

func untrusts(tx *sql.Tx, id string) error {
	if _, err := tx.Exec("UPDATE credentials SET live = 0 WHERE ? IN (node_id, by_node)", id); err != nil {
		return err
	}
	if _, err := tx.Exec("DELETE FROM credentials WHERE "+emptied, id); err != nil {
		return err
	}
	return one(tx, "node "+id, "DELETE FROM nodes WHERE id = ?", id)
}

// Report writes down what a node says of itself, in the place of what it said
// before, and answers whether that is what is written down of it now. What
// comes after something later is passed over, and so is what is of the same
// moment and says something else. The same may be said again.
//
// It is ErrUntrusted for a node that has no row, or that another key has: no
// report makes a node trusted, and none changes what it is known by.
func (s *Store) Report(n Node) (written bool, err error) {
	if err := n.is(); err != nil {
		return false, err
	}
	err = s.write(func(tx *sql.Tx) error {
		if err := isTrusted(tx, n.ID, n.Public); err != nil {
			return err
		}
		const values = "(?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)"
		done, err := tx.Exec("UPDATE nodes SET ("+said+") = "+values+" WHERE id = ?1 AND ((?14, ?15) > (report_epoch, reported_at) OR ("+said+") = "+values+")",
			n.ID, n.Address, n.KVM, n.Capacity, n.Available, n.Processors, n.Active, n.Reserved, n.Hibernated, n.HibernatedBytes, n.KeptDisks, n.DiskFree, n.State, n.Epoch, n.At)
		if err != nil {
			return err
		}
		rows, err := done.RowsAffected()
		written = rows == 1
		return err
	})
	return written && err == nil, err
}
