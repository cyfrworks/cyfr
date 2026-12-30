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
	// word the home is known there. At the node itself that becomes another only by what
	// the one it is has signed (word), or by the node's own operator (Rebind): what a home
	// keeps there is known by its id, and is whoever's has a credential of it.
	Node, By string
	// Epoch counts what the one says to the other of it. It only rises, also once
	// the home is known there no more: what is said by one that is not greater is
	// old, and is not heeded.
	Epoch int64
	// Live is whether the home may be known there.
	Live bool
	// Opening is the last opening of the home that the node has heard of from By, which it
	// has for itself: 0 on the node that has the home.
	Opening int64
}

// MostEpoch is later than any epoch that is said of a home's credential, by any node. What this
// node counts on by itself, as a home changes hands, has room above it, and so has the number
// in the text that says it.
const MostEpoch = 1 << 52

// last is the epoch that the word of another node than c.By has to be later than, as the home
// comes to be known by that one's. It is c's own, by which nothing that was heeded before is
// taken for what is now. One that leaves no later one was said by a node that is not to be
// relied on, and says nothing to the next: the count begins anew.
func (c Credential) last() int64 {
	if c.Epoch >= MostEpoch-1 {
		return 0
	}
	return c.Epoch
}

// Behind is of what is said of a home's credential by an epoch that is no later
// than the last that was heeded.
type Behind struct{ Epoch int64 }

func (b *Behind) Error() string {
	return fmt.Sprintf("it is of epoch %d at the latest by now", b.Epoch)
}

// ErrUnknown is of a home that was never known here by another node's word.
var ErrUnknown = errors.New("the home was never known to this node's Locus by another node's word")

// ErrOwn is of a home that this node has itself, whose credential here is by no
// other node's word.
var ErrOwn = errors.New("the home is this node's own")

// ErrRemoved is of a home that this node has no more.
var ErrRemoved = errors.New("the home is not this node's")

// Credentials are all there are, those too that are live no more.
func (s *Store) Credentials() ([]Credential, error) {
	rows, err := s.db.Query("SELECT home_id, node_id, by_node, epoch, live, opening FROM credentials ORDER BY home_id, node_id")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var all []Credential
	for rows.Next() {
		var c Credential
		if err := rows.Scan(&c.Home, &c.Node, &c.By, &c.Epoch, &c.Live, &c.Opening); err != nil {
			return nil, err
		}
		all = append(all, c)
	}
	return all, rows.Err()
}

const written = `INSERT INTO credentials (home_id, node_id, by_node, epoch, live, opening) VALUES (?, ?, ?, ?, ?, ?)
	ON CONFLICT (home_id, node_id) DO UPDATE SET by_node = excluded.by_node, epoch = excluded.epoch, live = excluded.live, opening = excluded.opening`

// Draw is the epoch by which the node by, which is this one and has the home, says
// the next thing of the home's credential at the node: later than every one before
// it and than after. It is on the disk before anything is said by it, and from then
// on the home may be known there, until Ended. It is ErrUntrusted for a node that is
// not trusted, and ErrRemoved for a home that is on its way, that this node stands by for,
// or that is removed: where such a one keeps something is written down for the next node.
func (s *Store) Draw(home, node, by string, after int64) (epoch int64, err error) {
	return epoch, s.write(func(tx *sql.Tx) error {
		if err := isNode(tx, node); err != nil {
			return err
		}
		var has bool
		if err := tx.QueryRow("SELECT EXISTS (SELECT 1 FROM homes WHERE id = ? AND state NOT IN (?, ?, ?))", home, Moving, Standby, Removed).Scan(&has); err != nil || !has {
			return errors.Join(ErrRemoved, err)
		}
		if err := tx.QueryRow("SELECT coalesce((SELECT max(epoch) FROM credentials WHERE home_id = ? AND node_id = ?), 0)", home, node).Scan(&epoch); err != nil {
			return err
		}
		epoch = max(epoch, after) + 1
		_, err := tx.Exec(written, home, node, by, epoch, true, 0)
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
// also once the home is known no more, until that one has signed the home over (word) or
// this node's operator says otherwise (Rebind): any other's word is *Elses. kept and shown
// are as Whose has them. That two nodes are both trusted here does not have the one
// trust the other.
//
// A home of this node's own is ErrOwn, and nobody's word changes whose it is: that what By
// had there has ended is written down. Of one that is another node's yet (Home.Theirs) that
// one's word alone counts, whatever others show.
func (s *Store) Heed(c Credential, key ed25519.PublicKey, kept bool, shown [][]byte) error {
	own := false
	err := s.write(func(tx *sql.Tx) error {
		err := isTrusted(tx, c.By, key)
		var has string
		if err == nil {
			own, has, err = whose(tx, c.Home)
		}
		if err != nil {
			return err
		}
		if has != "" && has != c.By {
			return &Elses{c.Home, has}
		}
		if own {
			_, err := tx.Exec("UPDATE credentials SET live = 0, epoch = max(epoch, ?) WHERE home_id = ? AND node_id = ? AND by_node = ? AND NOT ?", c.Epoch, c.Home, c.Node, c.By, c.Live)
			return err
		}
		var was Credential
		if has == c.By {
			// Nothing is kept here but by its word, since the home was to come here from it.
			was, _, err = bound(tx, c.Home, c.Node)
		} else {
			was, err = word(tx, c.Home, c.Node, c.By, kept, shown)
		}
		if err != nil {
			return err
		}
		last, opening := was.Epoch, max(was.Opening, c.Opening)
		if was.By != c.By {
			last = was.last()
		} else if was.begins() {
			opening = c.Opening
		}
		if c.Epoch <= last {
			return &Behind{last}
		}
		_, err = tx.Exec(written, c.Home, c.Node, c.By, c.Epoch, c.Live, opening)
		return err
	})
	if err == nil && own {
		return ErrOwn
	}
	return err
}

// While has do done if what was heeded of a home's credential is what counts here still, and
// before anything else is written down: neither does the home come to this node meanwhile, nor
// is another's word heeded. So what was allowed before the home came does nothing to it
// after. It is ErrOwn once this node has a row of the home, *Elses where another's word
// counts by now, and *Behind where something later was heeded. Of one that is another node's
// yet (Home.Theirs) nothing is given by any but that one's word. What the home was known by
// before it came may be taken away still.
//
// The whole of hostd.db waits for do.
func (s *Store) While(c Credential, do func() error) error {
	return s.write(func(tx *sql.Tx) error {
		own, has, err := whose(tx, c.Home)
		switch {
		case err != nil:
			return err
		case own:
			return ErrOwn
		case c.Live && has != "" && has != c.By:
			return &Elses{c.Home, has}
		}
		is, _, err := bound(tx, c.Home, c.Node)
		switch {
		case err != nil:
			return err
		case is.By != c.By:
			return &Elses{c.Home, is.By}
		case is.Epoch != c.Epoch || c.Live && !is.Live:
			return &Behind{is.Epoch}
		}
		return do()
	})
}

// Unplaced has do done unless the home is known at the node, this one, by the word of another
// that has it, and before it comes to be: so whoever clears up after a home of this node's
// takes nothing away of one that is placed here.
func (s *Store) Unplaced(home, node string, do func()) error {
	return s.write(func(tx *sql.Tx) error {
		own, _, err := whose(tx, home)
		if err != nil {
			return err
		}
		is, _, err := bound(tx, home, node)
		if err == nil && (own || !is.Live) {
			do()
		}
		return err
	})
}

// Forgot takes away what is written down of a home of this node's at another: that one has
// said that nothing of it is there any more. The other node's own row is not touched by it,
// and has the epoch that nothing older is heeded by.
func (s *Store) Forgot(home, node, by string) error {
	return s.write(func(tx *sql.Tx) error {
		_, err := tx.Exec("DELETE FROM credentials WHERE home_id = ? AND node_id = ? AND by_node = ?", home, node, by)
		return err
	})
}

// Inherit writes down that a home which has come to this node, by, may keep something at
// each of the nodes, and may be known still at those that this one trusts: each of them is
// to hear whose it is by now. What is written down of an earlier stay of the home here goes,
// but where it may be known still by that.
func (s *Store) Inherit(home, by string, nodes []string) error {
	return s.write(func(tx *sql.Tx) error {
		if _, err := tx.Exec("DELETE FROM credentials WHERE home_id = ? AND by_node = ? AND live = 0", home, by); err != nil {
			return err
		}
		for _, node := range nodes {
			if node == by {
				continue // What it keeps here is the home's own by now.
			}
			// The node says which epoch it heard last, once it is told something older.
			if _, err := tx.Exec(`INSERT INTO credentials (home_id, node_id, by_node, epoch, live) VALUES (?1, ?2, ?3, 1, EXISTS (SELECT 1 FROM nodes WHERE id = ?2))
				ON CONFLICT (home_id, node_id) DO NOTHING`, home, node, by); err != nil {
				return err
			}
		}
		return nil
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
// from now on, whoever's it was: this node's operator says so. What is said of it is counted
// anew by that, so that no node before has a say in it by the number it left. Of the opening
// that was heard of last that is so once the node to has said one (begins): no handover that it
// signed before counts meanwhile. It is no more live than Unbind left it. One that is known by
// to's word already stays as it is, unless its epoch leaves no later one.
//
// It is ErrUntrusted for a node that is not trusted, ErrUnknown for a home that was never known
// here, and ErrOwn for one of this node's own. One that is another node's yet is that one's
// alone.
func (s *Store) Rebind(home, node, to string) error {
	return s.write(func(tx *sql.Tx) error {
		was, err := boundTo(tx, home, node, to)
		if err != nil || was.By == to && was.last() == was.Epoch {
			return err
		}
		if was.Live && was.By != to {
			return errors.New("the home may be known here still")
		}
		_, err = tx.Exec(written, home, node, to, 1, was.Live, was.Opening)
		return err
	})
}

// begins is whether the home is known by c.By's word since the operator said so, and nothing was
// heard of that one yet.
func (c Credential) begins() bool { return c.Epoch == 1 && !c.Live }

// Bind is Rebind of a home of which nothing is written down here, and something is kept.
func (s *Store) Bind(home, node, to string) error {
	return s.write(func(tx *sql.Tx) error {
		if _, err := boundTo(tx, home, node, to); !errors.Is(err, ErrUnknown) {
			return err
		}
		_, err := tx.Exec(written, home, node, to, 1, false, 0)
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
	own, has, err := whose(tx, home)
	switch {
	case err != nil:
	case own:
		err = ErrOwn
	case has != "" && has != to:
		err = awaited(tx, home, has)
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

// Awaited is of a home that this node stands by for, or that is on its way here: who has it
// alone says what is done with it here, and nobody makes it another's before that is over.
type Awaited struct {
	Home, By string
	// Transfer is the one that the home comes by, or empty where this node stands by for it.
	Transfer string
}

func (a *Awaited) Error() string {
	if a.Transfer == "" {
		return fmt.Sprintf("this node stands by for the home, which the node %s has: it is placed here by that one's word alone for as long as it does. `cyfr-hostd standby clear %s` ends that, and `cyfr-hostd standby takeover %s` has the home be this node's", a.By, a.Home, a.Home)
	}
	return fmt.Sprintf("the home is on its way here from the node %s, by whose word alone it is placed here until then: `cyfr-hostd transfer abandon %s`, typed there, has it stay there", a.By, a.Transfer)
}

func awaited(tx *sql.Tx, home, has string) error {
	is := &Awaited{Home: home, By: has}
	err := tx.QueryRow("SELECT id FROM transfers WHERE home_id = ? AND state = 'preparing'", home).Scan(&is.Transfer)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	return is
}

// Known is the credential that a home has, or had, at the node, and whether there ever
// was one. A home of this node's own (Home.Theirs) has none that is live by another's word.
func (s *Store) Known(home, node string) (c Credential, is bool, err error) {
	c = Credential{Home: home, Node: node}
	err = s.db.QueryRow(`SELECT by_node, epoch, live AND NOT EXISTS (SELECT 1 FROM homes WHERE id = credentials.home_id AND NOT `+theirs+`), opening
		FROM credentials WHERE home_id = ? AND node_id = ?`, home, node).Scan(&c.By, &c.Epoch, &c.Live, &c.Opening)
	if errors.Is(err, sql.ErrNoRows) {
		return c, false, nil
	}
	return c, err == nil, err
}

// whose is whether the home is this node's own, and where it is another's yet, though this one
// has a row of it (Home.Theirs), which node has it. Of one that is this node's own nobody
// else's word counts here, nor for what it keeps: also where it is removed, whose row goes once
// nothing is left that is to be deleted.
func whose(tx *sql.Tx, home string) (own bool, has string, err error) {
	err = tx.QueryRow(`SELECT NOT `+theirs+`, coalesce(
		(SELECT primary_node FROM standbys WHERE home_id = homes.id AND standbys.state = 'standing'),
		(SELECT from_node FROM transfers WHERE home_id = homes.id AND transfers.state = 'preparing'), '') FROM homes WHERE id = ?`, home).Scan(&own, &has)
	if errors.Is(err, sql.ErrNoRows) {
		return false, "", nil
	}
	if own {
		has = ""
	}
	return own, has, err
}

// isNode fails unless the node has a row: its operator trusts it.
func isNode(tx *sql.Tx, id string) error {
	var held bool
	err := tx.QueryRow("SELECT held FROM nodes WHERE id = ?", id).Scan(&held)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		return ErrUntrusted
	case err == nil && held:
		return ErrHeld
	}
	return err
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
