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

// What the programs of a home keep on a node is found there by the home's id. Whose it is
// is no matter of that id: it is there by the word of one node (Credential.By), and that is
// asked before anybody is given it, before it is deleted, and before the home itself comes
// to be the node's (word).
//
// A home of this node's own is nobody else's to place here, so whatever is kept under its id
// is what was found to be the home's as it came, or was made by it since. One that this node
// stands by for, or that is yet to be handed to it, is placed here by the node that has it and
// by no other: what comes to be kept meanwhile is the home's too.

// Elses is of what is kept on a node under a home's id and is not there by the word of the
// node that asks for it. By is the node by whose word it is, or empty where nothing says
// whose it is.
type Elses struct{ Home, By string }

func (e *Elses) Error() string {
	const says = "`cyfr-hostd node rebind %s NODE`, typed on the node that keeps it"
	if e.By == "" {
		return fmt.Sprintf("something is kept under the home's id, and nothing says whose it is: it stays, and the home does not get it. If it is the home's, "+says+" with the node that the home comes from, says so", e.Home)
	}
	return fmt.Sprintf("the home is known there by the word of the node %s, which has not signed it over to the one that asks: what is kept stays, and nobody else gets it. "+says+", says whose it is", e.By, e.Home)
}

// bound is what is written down of the home at the node, if anything is.
func bound(tx *sql.Tx, home, node string) (c Credential, is bool, err error) {
	c = Credential{Home: home, Node: node}
	err = tx.QueryRow("SELECT by_node, term, epoch, live, opening, silent FROM credentials WHERE home_id = ? AND node_id = ?", home, node).Scan(&c.By, &c.Term, &c.Epoch, &c.Live, &c.Opening, &c.Silent)
	if errors.Is(err, sql.ErrNoRows) {
		return c, false, nil
	}
	return c, err == nil, err
}

// word fails, by *Elses, unless the word of the node by, another one, is what counts at the
// node, this one, for the home and for what is kept here under its id: it does already; or
// nobody's does, and nothing is kept; or the one whose word it is has signed the home over
// to by, itself or by way of others, as the handovers shown have it. It is what is written
// down, if anything is, and with no By where that is nobody's.
//
// Each handover counts for the one that signed it, whom this node has to trust, and only
// where nothing of a later opening was heard from that one since. None does of one of which it
// is yet to be heard which opening is its own (Credential.Silent).
func word(tx *sql.Tx, home, node, by string, kept bool, shown [][]byte) (was Credential, is bool, err error) {
	was, is, err = bound(tx, home, node)
	switch {
	case err != nil || is && was.By == by:
		return was, is, err
	case !is && kept:
		return was, is, &Elses{Home: home}
	case !is:
		return was, is, nil
	case !kept && !was.Live:
		// Of one that is trusted no more, and by whose word nothing is here, there is
		// nothing to hold on to.
		if err := isNode(tx, was.By); !errors.Is(err, ErrUntrusted) {
			if err != nil {
				return was, is, err
			}
			break
		}
		was.By = ""
		return was, is, nil
	}
	if was.Silent {
		return was, is, &Elses{home, was.By}
	}
	signed, err := signedOver(tx, home, shown)
	if err != nil {
		return was, is, err
	}
	for now, opening := was.By, was.Opening; ; {
		next, has := signed[now]
		if !has || next.Opening < opening {
			return was, is, &Elses{home, was.By}
		}
		delete(signed, now) // Nobody's is followed twice.
		if now, opening = next.To, next.Opening; now == by {
			return was, is, nil
		}
	}
}

// signedOver are the handovers of the home among those shown that a node signed which this
// one trusts, the last of each.
func signedOver(tx *sql.Tx, home string, shown [][]byte) (map[string]identity.Handover, error) {
	signed := map[string]identity.Handover{}
	if len(shown) > identity.MostHandovers {
		return signed, nil
	}
	for _, text := range shown {
		var failed error
		one, err := identity.ReadHandover(text, func(from string) (key ed25519.PublicKey, is bool) {
			var public []byte
			err := tx.QueryRow("SELECT public_key FROM nodes WHERE id = ? AND held = 0", from).Scan(&public)
			if err != nil && !errors.Is(err, sql.ErrNoRows) {
				failed = err
			}
			return public, err == nil
		})
		if failed != nil {
			return nil, failed
		}
		if err == nil && one.Home == home && one.Opening > signed[one.From].Opening {
			signed[one.From] = one
		}
	}
	return signed, nil
}

// Whose fails, by *Elses, unless the word of the node by, another one, is what counts at the
// node, this one, for a home and for what is kept here under its id, by what is written down
// and by the handovers that it shows.
func (s *Store) Whose(home, node, by string, kept bool, shown [][]byte) error {
	return s.write(func(tx *sql.Tx) error {
		_, has, err := whose(tx, home)
		if err == nil && has != "" && has != by {
			err = &Elses{home, has}
		}
		if err == nil && has == "" {
			_, _, err = word(tx, home, node, by, kept, shown)
		}
		return err
	})
}

// comes fails, by *Elses, where a home is to come to the node, this one, from another by
// whose word what is kept here is not. Where that one had it signed over to it, that is
// written down. Nothing else is: a home that does not come after all leaves whose word
// counts here as it was. What the Locus knew the home by from anybody but the one that it
// comes from is gone before that.
func (s *Store) comes(tx *sql.Tx, home, node, from string, kept bool, shown [][]byte) error {
	was, _, err := word(tx, home, node, from, kept, shown)
	if err != nil || was.By == from {
		return err
	}
	if err := s.unknown(home); err != nil || was.By == "" {
		return err
	}
	return was.passes(from).writes(tx)
}

// gives does what may make a home this node's own that is another's yet (Home.Theirs). Where
// it does, the home is known to the Locus here no more by that one's word: that is gone before
// the step is written, and where it does not go nothing is. So whoever opens the home finds
// nothing of the other's, and that one may take what it withdraws for ended, whether or not
// the home comes to open here. Where the step is not on the disk in the end, the Locus knows
// less than hostd.db says: the home is not placed here then before the other node says so anew.
func (s *Store) gives(home string, step func(*sql.Tx) error) error {
	return s.write(func(tx *sql.Tx) error {
		_, has, err := whose(tx, home)
		if err != nil {
			return err
		}
		if err := step(tx); err != nil || has == "" {
			return err
		}
		own, _, err := whose(tx, home)
		if err != nil || !own {
			return err
		}
		if err := s.unknown(home); err != nil {
			return err
		}
		_, err = tx.Exec("UPDATE credentials SET live = 0 WHERE home_id = ? AND by_node = ?", home, has)
		return err
	})
}

func (s *Store) unknown(home string) error {
	if s.Unknown == nil {
		return nil
	}
	if err := s.Unknown(home); err != nil {
		return fmt.Errorf("the home is known to this node's Locus by another node's word still: %w", err)
	}
	return nil
}

// Follows writes down, of a home that this node has a row of and that is the node to's since
// that opening, that it is known here by to's word once the row is gone. Whoever has the home
// after that shows it by what to signs, after an opening that is no earlier than the last here:
// that much this node knows itself. The next term begins, so nothing that was said before the
// home was here is heeded any more, also where it goes back to the node it came from. Where the
// home was never known here by another's word the next is the first, and nothing is written: but
// with kept, which is of a home that may keep something here still after its row is gone.
func (s *Store) Follows(home, node, to string, last int64, kept bool) error {
	return s.write(func(tx *sql.Tx) error {
		if kept {
			if _, err := tx.Exec(`INSERT INTO credentials (home_id, node_id, by_node, term, epoch, live, opening, silent) SELECT ?1, ?2, ?3, 0, 0, 0, ?4, 0 WHERE EXISTS (SELECT 1 FROM homes WHERE id = ?1)
				ON CONFLICT (home_id, node_id) DO NOTHING`, home, node, to, last); err != nil {
				return err
			}
		}
		_, err := tx.Exec(`UPDATE credentials SET by_node = ?3, term = term + 1, epoch = 0, live = 0, opening = ?4, silent = 0
			WHERE home_id = ?1 AND node_id = ?2 AND (by_node <> ?3 OR live OR silent OR opening <> ?4) AND EXISTS (SELECT 1 FROM homes WHERE id = ?1)`, home, node, to, last)
		return err
	})
}
