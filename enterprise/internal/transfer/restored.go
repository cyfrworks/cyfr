// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"slices"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// A transfer that hostd.db has from before it was put back (store.Before) is not gone on with.
// What the home is by now is asked of its claim and of what this node signed itself, and what
// that says takes the place of the row (internal/restored). enterprise.md §4.7 has a line for
// each case.

// whose is what the home of a transfer is by now.
func (e *Transfers) whose(ctx context.Context, row store.Transfer) (is restored.Is, err error) {
	claim, _, err := e.Group.Claim(ctx, row.Home)
	if err != nil {
		return is, fmt.Errorf("whose the home is by now is not known: %w", err)
	}
	signed, err := e.Book.Signed(ctx, row.Home)
	if err != nil {
		return is, fmt.Errorf("whom this node signed the home over to is not known: %w", err)
	}
	// Nothing is known of a home that is not here.
	var kept store.Mark
	if here, err := e.here(row.Home); err != nil {
		return is, err
	} else if here != "" {
		if kept, err = e.Witness.Kept(row.Home); err != nil {
			return is, err
		}
	}
	was, other := restored.Had, row.To
	if row.To == e.self {
		was, other = restored.Came, row.From
	}
	return restored.Of(e.self, was, other, max(kept.Generation, row.Predecessor), claim, signed), nil
}

// settles has the transfer be what the home is by now. Where that is not to be told, or nothing
// is left that has the home open here, it fails, with what the claim says and what ends it. That
// is `transfer abandon`: with word it is that. It is what the operator is told of the home then.
func (e *Transfers) settles(ctx context.Context, t *under, row store.Transfer, word bool) (told string, err error) {
	is, err := e.whose(ctx, row)
	if err != nil {
		return "", err
	}
	here, err := e.here(row.Home)
	if err != nil {
		return "", err
	}
	next := row
	next.Restored = store.Known
	switch is.What {
	case restored.Ours:
		// What this node wrote to hand the home over may be on its way still.
		if err := e.Group.Back(ctx, row.Home, ""); err != nil {
			return "", err
		}
		e.since(row, "hostd.db was put back since, and the home is this node's by its claim")
		return e.ends(ctx, t, next, here, homes.Closed)
	case restored.Theirs:
		// Nothing is signed for it: that is done. It is gone from here from this moment on.
		next.From, next.To, next.State, next.Predecessor, next.Claimed, next.KID = e.self, is.Node, store.TransferRouted, is.Opening, 0, ""
		if err := e.becomes(ctx, t, row, next, here); err != nil {
			return "", err
		}
		return "", replica.ErrHanded
	case restored.Offered:
		id, sent, err := e.sent(ctx, row, is)
		if err != nil {
			return "", err
		}
		if sent == nil {
			is.Why += ", and what it sent to that one is not there"
			break
		}
		next.ID, next.From, next.To, next.State, next.Predecessor, next.Claimed, next.KID = id, e.self, is.Node, store.TransferHandedOff, is.Opening, 0, sent.KID
		if err := e.becomes(ctx, t, row, next, here); err != nil {
			return "", err
		}
		return "", replica.ErrHanded
	case restored.Coming:
		return e.comes(ctx, t, row, is, here, word)
	case restored.Elsewhere:
		if row.To != e.self {
			break // Nothing of the home is given away, or deleted, by the claim alone.
		}
		if here != "" && here != store.Moving {
			// It came, and has been open here: it is another's by something else.
			next.State = store.TransferDone
			return NotOurs, e.is(t, next, e.Rows.MoveTransfer)
		}
		return NotHere, e.stops(ctx, t, next, false, "hostd.db of the node that it was to come to was put back, and the home had not been handed over")
	}
	if !word {
		return "", fmt.Errorf("hostd.db was put back, and whose the home is by now is not to be told: %s. It opens here for nobody before `cyfr-hostd transfer abandon %s`, which has it be this node's if the claim names this one, and ends the transfer in any case", is.Why, row.ID)
	}
	e.since(row, "by its operator's word, since hostd.db was put back: "+is.Why)
	as := homes.Closed
	if err := e.Group.Back(ctx, row.Home, ""); errors.Is(err, replica.ErrElsewhere) {
		as = homes.Barred
	} else if err != nil {
		return "", err
	}
	return e.ends(ctx, t, next, here, as)
}

// comes is of a home that its claim offers to this node, or names it for: the transfer goes on
// where its teller has what that needs, or gets it by what the other node sent. It is opened by
// what object storage has of it then, as any home that comes.
func (e *Transfers) comes(ctx context.Context, t *under, row store.Transfer, is restored.Is, here store.State, word bool) (told string, err error) {
	mine, has := is.Node == e.self, row.State != store.TransferPreparing
	sent, err := e.hears(ctx, row, bundle)
	if err != nil {
		return "", err
	}
	next := row
	next.Restored = store.Known
	switch {
	case word && !mine:
		// The node that sent it has it back.
		return NotHere, e.stops(ctx, t, next, true, "its operator has it not come")
	case !word && (has || sent != nil && row.KID != "" && sent.KID == row.KID):
		// The next step finds what is left to do, by the claim.
		if has {
			next.State = store.TransferHandedOff
		}
		return "", e.is(t, next, e.Rows.MoveTransfer)
	case mine && !has && sent != nil:
		// The other node has all that opens it still, and is to know that nothing of that is
		// here: its operator has the home open there again.
		e.since(row, "hostd.db of that node was put back to before it had the home, and nothing there opens it")
		if err := e.refuses(ctx, row); err != nil {
			return "", err
		}
		return NotHere, e.withdraws(ctx, t, next)
	case mine:
		// It has been open here since the backup, and its teller had what is not here any more.
		e.since(row, "hostd.db was put back since, and the home is this node's by its claim. A backup from before it came has nothing that opens it")
		next.State = store.TransferDone
		if here != store.Moving {
			return Stays, e.is(t, next, e.Rows.MoveTransfer)
		}
		return IsBarred, e.Homes.Reclaim(ctx, row.Home, homes.Barred, func(from, to store.State) error {
			return e.is(t, next, func(next store.Transfer) error { return e.Rows.Shift(next, from, to) })
		})
	}
	return "", fmt.Errorf("hostd.db was put back, and %s: what is here does not open it, since the key to what the node %s sent was made after the backup, or that node is not heard here. `cyfr-hostd node trust` has it be heard, and `cyfr-hostd transfer abandon %s` gives the home back to it", is.Why, row.From, row.ID)
}

// here is the state that a home is in on this node, or empty where there is no more of it than
// is to be deleted.
func (e *Transfers) here(home string) (store.State, error) {
	all, err := e.Rows.Homes()
	for _, row := range all {
		if row.ID == home && row.State != store.Removed {
			return row.State, err
		}
	}
	return "", err
}

// ends has the transfer be over, and the home be as it is said, if it is here. It is what the
// operator is told of that.
func (e *Transfers) ends(ctx context.Context, t *under, row store.Transfer, here store.State, as homes.Stays) (told string, err error) {
	if here == store.Moving {
		if err := e.stays(ctx, t, row, as); err != nil {
			return "", err
		}
		if here, err = e.here(row.Home); here != store.Barred {
			return Stays, err
		}
		if as == homes.Barred {
			return NotOurs, nil
		}
		return IsBarred, nil
	}
	was := row
	row.State = store.TransferAbandoned
	if err := e.is(t, row, e.Rows.MoveTransfer); err != nil {
		return "", err
	}
	if err := e.says(ctx, was, abandon, said{}); err != nil {
		e.Log.Warn("the other node is told later that a home does not come", "transfer", row.ID, "why", err)
	}
	if as == homes.Barred {
		return NotOurs, nil
	}
	return Stays, nil
}

// becomes has next be in the place of a row that says what was so before, of a home that was
// handed over, whatever that is here. A transfer to another node than the one of the row is
// another transfer: that one is over, and its other node is told so.
func (e *Transfers) becomes(ctx context.Context, t *under, row, next store.Transfer, here store.State) error {
	e.Log.Warn("a home was handed over before hostd.db was put back", "transfer", row.ID, "home", row.Home, "to", next.To, "state", row.State)
	gone := func(written func(from store.State) error) error {
		if here == "" {
			return written("")
		}
		return e.Homes.Gone(ctx, row.Home, written)
	}
	if next.To == row.To && next.ID == row.ID {
		return gone(func(from store.State) error {
			return e.is(t, next, func(next store.Transfer) error {
				if from == "" || from == store.Moving {
					return e.Rows.MoveTransfer(next)
				}
				return e.Rows.Shift(next, from, store.Moving)
			})
		})
	}
	if next.ID == row.ID {
		next.ID = newID()
	}
	next.Started = time.Now().UnixMilli()
	over := row
	over.State, over.Restored = store.TransferAbandoned, store.Known
	if row.To == e.self {
		over.State = store.TransferDone // It came, and went on.
	}
	e.since(row, "hostd.db was put back since, and the home went to the node "+next.To+" by another transfer")
	err := gone(func(from store.State) error {
		return e.is(t, over, func(over store.Transfer) error { return e.Rows.Succeed(over, next, from, store.Moving) })
	})
	if err != nil {
		return err
	}
	if over.State == store.TransferAbandoned {
		if err := e.says(ctx, over, abandon, said{}); err != nil {
			e.Log.Warn("the other node is told later that a home does not come", "transfer", over.ID, "why", err)
		}
	}
	e.goes(next)
	return nil
}

// newID is an id that no other transfer has.
func newID() string {
	var random [16]byte
	_, _ = rand.Read(random[:]) // It never fails.
	return hex.EncodeToString(random[:])
}

// sent is what this node sent as it handed the home over to the node that is has, after that
// opening, and the transfer it was by, or nil where that is not there: by its own signature,
// whichever transfer it began since the backup.
func (e *Transfers) sent(ctx context.Context, row store.Transfer, is restored.Is) (string, *said, error) {
	there, err := e.box.List(ctx)
	if err != nil {
		return "", nil, err
	}
	for about, kinds := range there {
		if !slices.Contains(kinds, bundle) {
			continue
		}
		body := new(said)
		to, err := e.box.Said(ctx, about, bundle, body)
		if err != nil {
			return "", nil, err
		}
		if to == is.Node && body.Home == row.Home && body.Generation == is.Opening {
			return about, body, nil
		}
	}
	return "", nil, nil
}

// lost is of a transfer to the node to that this node began, by its own word, and has no row of:
// hostd.db was put back since, from before it. The home is what it is by now all the same. One
// that is this node's stays, and the other node is told so. Else there is a row of it again,
// and the home opens for nobody before that is settled.
func (e *Transfers) lost(about, to string, asked *said) error {
	row := store.Transfer{ID: about, Home: asked.Home, Host: asked.Host, From: e.self, To: to, State: store.TransferDraining, Without: true, Started: time.Now().UnixMilli(), Restored: store.Before}
	is, err := e.whose(e.ctx, row)
	if err != nil {
		return err
	}
	here, err := e.here(row.Home)
	if err != nil {
		return err
	}
	e.Log.Warn("a home was to go to another node, by a transfer of which hostd.db has nothing since it was put back", "transfer", row.ID, "home", row.Home, "to", to)
	if is.What == restored.Ours && here != store.Moving {
		stays := func(ctx context.Context) error { return e.Group.Back(ctx, row.Home, "") }
		if here == "" {
			err = stays(e.ctx)
		} else {
			err = e.Homes.Rests(e.ctx, row.Home, stays)
		}
		if err != nil {
			return err
		}
		e.since(row, "hostd.db was put back since it began, and the home is this node's by its claim")
		if err := e.ended(row); err != nil {
			return err
		}
		return e.says(e.ctx, row, abandon, said{})
	}
	resumes := func(from store.State) error { return e.Rows.Resume(row, from, store.Moving) }
	if here == "" {
		err = resumes("")
	} else {
		err = e.Homes.Gone(e.ctx, row.Home, resumes)
	}
	if errors.Is(err, store.ErrTransferring) {
		return nil // Another of the home is settled first.
	}
	if err != nil {
		return err
	}
	e.goes(row)
	return nil
}

// Abandons is Abandon on a node where no transfer goes on, since hostd.db was put back and
// homes are held yet: one whose files are lost can be declared no more, and is not removed
// while it is on its way. A home that stays is held as before. One that was handed over since
// is held no more, and that is replica.ErrHanded still.
func Abandons(ctx context.Context, config Config, id string) (is string, err error) {
	e := still(config)
	defer e.end()
	e.rests = true
	rows, err := e.Rows.Transfers()
	if err != nil {
		return "", err
	}
	i := slices.IndexFunc(rows, func(row store.Transfer) bool { return row.ID == id })
	if i < 0 || rows[i].State.Finished() || !e.own(rows[i]) {
		return "", e.over(id)
	}
	e.under[id] = &under{Transfer: rows[i], at: make(chan struct{}, 1), stirred: make(chan struct{}, 1)}
	if is, err = e.Abandon(ctx, id); errors.Is(err, replica.ErrHanded) {
		err = fmt.Errorf("%w. No restore waits for it any more", err)
	}
	return is, err
}
