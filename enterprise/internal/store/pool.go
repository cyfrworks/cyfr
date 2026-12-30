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
	// Term counts how often the home came to be known at the node by another's word than
	// before, or by its operator's. The node that has the Locus alone counts it. So what a
	// node said while its word counted there is not taken for what it, or the next one, says
	// now, by whatever number.
	Term int64
	// Epoch counts what the one says to the other of it within the term, from the start in
	// each. It only rises, also once the home is known there no more: what is said by one that
	// is not greater is old, and is not heeded.
	Epoch int64
	// Live is whether the home may be known there.
	Live bool
	// Opening is the last opening of the home that By has said is its own, as the node that has
	// the Locus heard: 0 where it has said none, and on the node that has the home.
	Opening int64
	// Silent is whether the home is known by By's word since something else than that word said
	// so, as the node's operator, and By has yet to say of which opening it is. No handover that
	// it signed counts until then: which are from before is not known.
	Silent bool
}

// MostEpoch is later than any term or epoch by which anything is said of a home's credential,
// by any node, so that each can be counted on and has room in the text that says it.
const MostEpoch = 1 << 52

// next is what the next thing is said by, where the node said last what it has heard: nil where
// it said nothing. Where it counts in another term by now, that is the one. If there is no later
// epoch it is the first: then the node says again how far it counts.
func (c Credential) next(heard *Behind) (term, epoch int64) {
	term, epoch = c.Term, c.Epoch
	switch {
	case heard != nil && heard.Term != term:
		term, epoch = heard.Term, heard.Epoch
	case heard != nil:
		epoch = max(epoch, heard.Epoch)
	}
	if epoch >= MostEpoch-1 {
		return term, 1
	}
	return term, epoch + 1
}

// Behind is of what is said of a home's credential in another term than the node is in, or by
// an epoch that is no later than the last that was heeded in it. It is what that node is at.
type Behind struct{ Term, Epoch int64 }

func (b *Behind) Error() string {
	return fmt.Sprintf("it is of epoch %d of term %d at the latest by now", b.Epoch, b.Term)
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
	rows, err := s.asks("SELECT home_id, node_id, by_node, term, epoch, live, opening, silent FROM credentials ORDER BY home_id, node_id")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var all []Credential
	for rows.Next() {
		var c Credential
		if err := rows.Scan(&c.Home, &c.Node, &c.By, &c.Term, &c.Epoch, &c.Live, &c.Opening, &c.Silent); err != nil {
			return nil, err
		}
		all = append(all, c)
	}
	return all, rows.Err()
}

// writes has c be what is written down.
func (c Credential) writes(tx *sql.Tx) error {
	_, err := tx.Exec("INSERT OR REPLACE INTO credentials (home_id, node_id, by_node, term, epoch, live, opening, silent) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
		c.Home, c.Node, c.By, c.Term, c.Epoch, c.Live, c.Opening, c.Silent)
	return err
}

// Draw is the term and the epoch by which the node by, which is this one and has the home, says
// the next thing of the home's credential at the node: later than every one before
// it, and than what that one says that it heard. It is on the disk before anything is
// said by it, and from then on the home may be known there, until Ended. It is
// ErrUntrusted for a node that is not trusted, and ErrRemoved for a home that is on its way, that this node stands by for,
// or that is removed: where such a one keeps something is written down for the next node.
func (s *Store) Draw(home, node, by string, heard *Behind) (term, epoch int64, err error) {
	return term, epoch, s.write(func(tx *sql.Tx) error {
		if err := isNode(tx, node); err != nil {
			return err
		}
		var has bool
		if err := tx.QueryRow("SELECT EXISTS (SELECT 1 FROM homes WHERE id = ? AND state NOT IN (?, ?, ?))", home, Moving, Standby, Removed).Scan(&has); err != nil || !has {
			return errors.Join(ErrRemoved, err)
		}
		was, _, err := bound(tx, home, node)
		if err != nil {
			return err
		}
		term, epoch = was.next(heard)
		return Credential{Home: home, Node: node, By: by, Term: term, Epoch: epoch, Live: true}.writes(tx)
	})
}

// Withdraw is the term and the epoch by which this node says that the home, whoever has it by
// now, is to be known at the node no more. It may be known there until Ended.
func (s *Store) Withdraw(home, node string, heard *Behind) (term, epoch int64, err error) {
	return term, epoch, s.write(func(tx *sql.Tx) error {
		was, is, err := bound(tx, home, node)
		if err != nil {
			return err
		}
		if !is {
			return fmt.Errorf("the credential of %s at %s: %w", home, node, sql.ErrNoRows)
		}
		term, epoch = was.next(heard)
		_, err = tx.Exec("UPDATE credentials SET term = ?, epoch = ? WHERE home_id = ? AND node_id = ?", term, epoch, home, node)
		return err
	})
}

// Ended writes down that the home is not known at the node any more. The epoch
// stays, and nothing older is heeded or said again.
func (s *Store) Ended(home, node string) error {
	return s.one("credential of "+home+" at "+node, "UPDATE credentials SET live = 0 WHERE home_id = ? AND node_id = ?", home, node)
}

// Heed writes down what the node c.By says of a home's credential at this node,
// c.Node, before anything comes of it: from then on nothing of the same epoch or an
// earlier one is heeded, whoever says it again, nor anything of another term, which is *Behind.
// It is ErrUntrusted unless By is trusted by the key.
//
// As another node's word comes to count than before, the next term begins, and what that node
// says has to be of it: it is told so by *Behind. What the one before said by whatever number,
// of an epoch or an opening, is nothing to it.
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
		was, err := heedable(tx, c, key, kept, shown)
		if own = errors.Is(err, ErrOwn); own {
			_, err := tx.Exec("UPDATE credentials SET live = 0, epoch = CASE term WHEN ? THEN max(epoch, ?) ELSE epoch END WHERE home_id = ? AND node_id = ? AND by_node = ? AND NOT ?",
				c.Term, c.Epoch, c.Home, c.Node, c.By, c.Live)
			return err
		}
		if err != nil {
			return err
		}
		// One that says no opening has not said which is its own.
		says := c
		says.Silent = was.Silent && c.Opening == 0
		// It says less of itself than it did where its hostd.db was put back.
		says.Opening = max(c.Opening, was.Opening)
		return says.writes(tx)
	})
	if err == nil && own {
		return ErrOwn
	}
	return err
}

// Heedable fails as Heed would, and writes nothing down.
func (s *Store) Heedable(c Credential, key ed25519.PublicKey, kept bool, shown [][]byte) error {
	return s.write(func(tx *sql.Tx) error {
		_, err := heedable(tx, c, key, kept, shown)
		return err
	})
}

// heedable fails unless what the node c.By says is to be heeded, and is what comes before it: what
// that one said last, or that nothing is heard of it yet (passes).
func heedable(tx *sql.Tx, c Credential, key ed25519.PublicKey, kept bool, shown [][]byte) (was Credential, err error) {
	if err := isTrusted(tx, c.By, key); err != nil {
		return was, err
	}
	own, has, err := whose(tx, c.Home)
	is := false
	switch {
	case err != nil:
	case own:
		err = ErrOwn
	case has == c.By:
		// Nothing is kept here but by its word, since the home was to come here from it.
		was, is, err = bound(tx, c.Home, c.Node)
	case has != "":
		err = &Elses{c.Home, has}
	default:
		was, is, err = word(tx, c.Home, c.Node, c.By, kept, shown)
	}
	if err != nil {
		return was, err
	}
	if is && was.By != c.By {
		was = was.passes(c.By)
	}
	if c.Term != was.Term || c.Epoch <= was.Epoch {
		return was, &Behind{was.Term, was.Epoch}
	}
	return was, nil
}

// passes is the credential as the word of the node to comes to count in the place of c.By's:
// nothing is heard of that one yet, and the home is known by nothing.
func (c Credential) passes(to string) Credential {
	return Credential{Home: c.Home, Node: c.Node, By: to, Term: c.Term + 1, Silent: true}
}

// While has do done if what was heeded of a home's credential is what counts here still, and
// before anything else is written down: neither does the home come to this node meanwhile, nor
// is another's word heeded. So what was allowed before the home came does nothing to it
// after. It is ErrOwn once the home is this node's own (whose), *Elses where another's word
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
		case is.Term != c.Term || is.Epoch != c.Epoch || c.Live && !is.Live:
			return &Behind{is.Term, is.Epoch}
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
			// The node says which term it is in, once it is told something of another.
			if _, err := tx.Exec(`INSERT INTO credentials (home_id, node_id, by_node, term, epoch, live, opening, silent) VALUES (?1, ?2, ?3, 0, 0, EXISTS (SELECT 1 FROM nodes WHERE id = ?2), 0, 0)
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
// from now on, whoever's it was: this node's operator says so. The next term begins by that, and
// until to has said of which opening it is no handover that it signed counts (Silent). The home
// is no more live than Unbind left it. One that is known by to's word already stays as it is,
// but for the term, where its epoch leaves no later one.
//
// It is ErrUntrusted for a node that is not trusted, ErrUnknown for a home that was never known
// here, and ErrOwn for one of this node's own. One that is another node's yet is that one's
// alone.
func (s *Store) Rebind(home, node, to string) error {
	return s.write(func(tx *sql.Tx) error {
		was, err := boundTo(tx, home, node, to)
		switch {
		case err != nil || was.By == to && was.Epoch < MostEpoch-1:
			return err
		case was.By == to:
			was.Term, was.Epoch = was.Term+1, 0
			return was.writes(tx)
		case was.Live:
			return errors.New("the home may be known here still")
		}
		return was.passes(to).writes(tx)
	})
}

// Bind is Rebind of a home of which nothing is written down here, and something is kept.
func (s *Store) Bind(home, node, to string) error {
	return s.write(func(tx *sql.Tx) error {
		if _, err := boundTo(tx, home, node, to); !errors.Is(err, ErrUnknown) {
			return err
		}
		return Credential{Home: home, Node: node, By: to, Silent: true}.writes(tx)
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
	return fmt.Sprintf("the home is on its way here from the node %s, by whose word alone it is placed here until then: `cyfr-hostd transfer abandon %s`, typed here or there, has it stay there", a.By, a.Transfer)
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
	err = s.asksOne(`SELECT by_node, term, epoch, live AND NOT EXISTS (SELECT 1 FROM homes WHERE id = credentials.home_id AND NOT `+theirs+`), opening, silent
		FROM credentials WHERE home_id = ? AND node_id = ?`, []any{home, node}, &c.By, &c.Term, &c.Epoch, &c.Live, &c.Opening, &c.Silent)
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
		(SELECT primary_node FROM standbys WHERE home_id = homes.id AND standbys.state IN ('standing', 'leaving')),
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
	return is, s.asksOne("SELECT drain FROM pool", nil, &is)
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
