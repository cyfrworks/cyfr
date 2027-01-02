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
	here, err := e.here(row.Home)
	if err != nil {
		return is, err
	} else if here != "" {
		if kept, err = e.Witness.Kept(row.Home); err != nil {
			return is, err
		}
	}
	was, other := restored.Had, row.To
	if row.To == e.self {
		was, other = restored.Came, row.From
		if claim != nil && claim.Owner != e.self && here != "" && here != store.Moving {
			// It came by that transfer, and was open here. It has gone since, and is asked for as any that
			// was here: that it may be offered to this node again is by another transfer.
			was = restored.Had
		}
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
	if back, none, err := e.cameBack(ctx, row); err != nil {
		return "", err
	} else if back {
		// It was being taken away as the backup was made, and has come back since. Nobody takes it
		// away by the word from before, and it opens by a restore, as any home that was put back.
		return e.owns(ctx, t, next, "hostd.db was put back to when what was here of the home was being taken away", none)
	}
	switch is.What {
	case restored.Ours:
		// What this node wrote to hand the home over may be on its way still.
		if err := e.back(ctx, row, ""); err != nil {
			return "", err
		}
		e.since(row, "hostd.db was put back since, and the home is this node's by its claim")
		return e.ends(ctx, t, next, here, homes.Closed)
	case restored.Theirs:
		// Nothing is signed for it: that is done. It opens here no more from this moment on, and
		// what is here stays until the node that its claim names has said that it has the home
		// (lets). What this node sent stays as well: that one may go on by it.
		next.From, next.To, next.State, next.Predecessor, next.Claimed, next.KID = e.self, is.Owner, store.TransferClaimed, is.Opening, 0, ""
		if err := e.becomes(ctx, t, row, next, is, here); err != nil {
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
		if err := e.becomes(ctx, t, row, next, is, here); err != nil {
			return "", err
		}
		return "", replica.ErrHanded
	case restored.Coming:
		if is.Standby != "" && here == store.Moving && !word {
			// It would open by itself. It has been open here since the backup, and another node
			// stands by for it by now.
			return "", fmt.Errorf("hostd.db was put back, and %s. The node %s stands by for the home by now, and may alone have what its teller kept last: `cyfr-hostd standby takeover %s`, typed there, has it open there. If that is refused there, or that machine is gone for good: `cyfr-hostd transfer abandon %s` ends the transfer, and says what becomes of the home here", is.Why, is.Standby, row.Home, row.ID)
		}
		return e.comes(ctx, t, row, is, here, word)
	case restored.Elsewhere:
		if row.To != e.self {
			if here == "" {
				return Nowhere, e.gives(ctx, t, "nothing of the home is here, and it is another node's by its claim", false)
			}
			if e.rests {
				break // Nobody is heard yet.
			}
			// Nothing of the home is given away, or deleted, by the claim alone. The node that it
			// names is asked whether it has the home, as in the other case.
			next.From, next.To, next.State, next.Claimed, next.KID = e.self, is.Node, store.TransferClaimed, 0, ""
			if err := e.becomes(ctx, t, row, next, is, here); err != nil {
				return "", err
			}
			return "", replica.ErrHanded
		}
		if here != "" && here != store.Moving {
			// It came, and has been open here: it is another's by something else, and is asked for
			// as any that is here and has nothing under way (misses).
			next.State = store.TransferDone
			return NotOurs, e.is(t, next, e.Rows.MoveTransfer)
		}
		if word {
			return NotHere, e.stops(ctx, t, next, false, "its operator has it not come")
		}
		// What was made here for the home may open it, and is taken away only once the node that
		// has it by its claim says that it does.
		if is.Node == "" || is.Node == e.self {
			return "", fmt.Errorf("hostd.db was put back, and %s: `cyfr-hostd transfer abandon %s` takes away what was made here for the home", is.Why, row.ID)
		}
		had, err := e.had(ctx, row)
		if err != nil {
			return "", err
		}
		says, why, err := e.wonders(ctx, t, is.Node, had.Opening)
		if err != nil {
			return "", err
		}
		if says != has {
			more := "it is asked whether it has the home"
			if says == hasNot {
				more = "it says that it does not have the home: " + why
			}
			e.waits(t, "hostd.db was put back, and %s: %s. `cyfr-hostd transfer abandon %s` has the home not come here", is.Why, more, row.ID)
			return "", nil
		}
		return NotHere, e.stops(ctx, t, next, false, "hostd.db of the node that it was to come to was put back, and another has the home")
	}
	if !word {
		return "", fmt.Errorf("hostd.db was put back, and whose the home is by now is not to be told: %s. It opens here for nobody before `cyfr-hostd transfer abandon %s`, which has it be this node's if the claim names this one, and ends the transfer in any case", is.Why, row.ID)
	}
	e.since(row, "by its operator's word, since hostd.db was put back: "+is.Why)
	as := homes.Closed
	if err := e.back(ctx, row, ""); errors.Is(err, replica.ErrElsewhere) {
		as = homes.Barred
	} else if err != nil {
		return "", err
	}
	return e.ends(ctx, t, next, here, as)
}

// cameBack is whether the home was being taken away here, is this node's by its claim all the same, and
// what opens it is here. none is why no teller serves by that, where its import was cut off, or nil.
func (e *Transfers) cameBack(ctx context.Context, row store.Transfer) (back bool, none, err error) {
	if left, err := e.isLeft(row.Home); err != nil || !left {
		return false, nil, err
	}
	claim, _, err := e.Group.Claim(ctx, row.Home)
	if err != nil || claim == nil || claim.Retired || claim.Owner != e.self || claim.OfferedTo != "" {
		return false, nil, err
	}
	none = e.Homes.Keys(ctx, row.Home)
	switch {
	case none == nil, errors.As(none, new(*homes.CutOff)):
		return true, none, nil
	case errors.Is(none, homes.ErrKeyless):
		return false, nil, nil
	}
	return false, nil, none
}

// owns has the home of a transfer from before hostd.db was put back be this node's, and barred, and the
// transfer be over. none is as owned has it. It is what the operator is told of the home.
func (e *Transfers) owns(ctx context.Context, t *under, next store.Transfer, why string, none error) (told string, err error) {
	next.State, told = store.TransferDone, owned(none)
	e.since(next, why+". The home "+told)
	return told, e.barred(ctx, t, next)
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
	moving := here == store.Moving
	if sent != nil && row.KID == "" && moving {
		// The backup may be from right before the key was written down that the teller had made. It says
		// the same one again.
		if key, err := e.Homes.Prepare(ctx, row.Home, row.ID, nil); err == nil {
			row.KID = key.KID
		}
	}
	opens := sent != nil && row.KID != "" && sent.KID == row.KID
	if mine && !has && !opens && moving {
		// What came may be here whole, or once its import is over that was cut off, without a word of that.
		err := e.Homes.Keys(ctx, row.Home)
		if err != nil && !errors.Is(err, homes.ErrKeyless) && !word {
			return "", fmt.Errorf("hostd.db was put back, and %s. Whether what is here opens the home is not known, and is asked again: %w", is.Why, err)
		}
		if has = err == nil; !has && sent == nil {
			had, err := e.had(ctx, row)
			if err != nil {
				return "", err
			}
			if !had.Unsent {
				return "", fmt.Errorf("hostd.db was put back, and %s. What was sent of it is there still, and may be the last that opens it, by the key that is here. The node %s, which sent it, is not heard here: `cyfr-hostd node trust` has it be heard, and the home goes on by itself then", is.Why, row.From)
			}
		}
	}
	next := row
	next.Restored = store.Known
	switch {
	case word && !mine:
		// The node that sent it has it back.
		return NotHere, e.stops(ctx, t, next, true, "its operator has it not come")
	case !word && (has || opens):
		// The next step finds what is left to do, by the claim.
		if has && row.State == store.TransferPreparing {
			// The home was never open here by then: what is known of it is what it had come with.
			kept, err := e.Witness.Kept(row.Home)
			if err != nil {
				return "", err
			}
			next.Predecessor = kept.Generation
		}
		if has {
			next.State = store.TransferHandedOff
		}
		return "", e.is(t, next, e.Rows.MoveTransfer)
	case mine && !has && sent != nil:
		// The other node may have all that opens it still, and is to know that the home is not open
		// here: its operator has it open there again.
		why := "hostd.db of that node was put back to before it had the home, and "
		if opens {
			why += "its operator has it not come"
		} else {
			why += "nothing there opens it"
		}
		e.since(row, why)
		if err := errors.Join(e.says(ctx, t, refused, e.no(row.ID)), e.lacks(ctx, row.Home, row.From)); err != nil {
			return "", err
		}
		if opens {
			// What was sent and the key to it are the last that is known to open the home, and neither is of
			// any use without the other: so they are taken in, whoever has the home then.
			if err := e.takesKeys(ctx, row, sent); err != nil {
				return "", err
			}
		} else if err := e.withdraws(ctx, t, next, nil); !errors.As(err, new(*homes.Unanswered)) {
			return NotHere, err
		}
		return e.owns(ctx, t, next, "hostd.db was put back since", e.Homes.Keys(ctx, row.Home))
	case mine:
		// It has been open here since the backup.
		if !moving {
			next.State = store.TransferDone
			e.since(row, "hostd.db was put back since, and the home is this node's by its claim")
			return Stays, e.is(t, next, e.Rows.MoveTransfer)
		}
		none := e.Homes.Keys(ctx, row.Home)
		if errors.Is(none, homes.ErrKeyless) {
			// Its teller had what is not here any more, or not whole. The node that had it may have been put
			// back too, and have what opens it by that.
			if err := e.lacks(ctx, row.Home, row.From); err != nil {
				return "", err
			}
		}
		return e.owns(ctx, t, next, "hostd.db was put back since", none)
	}
	return "", fmt.Errorf("hostd.db was put back, and %s: what is here does not open it, since the key to what the node %s sent was made after the backup, or that node is not heard here. `cyfr-hostd node trust` has it be heard, and `cyfr-hostd transfer abandon %s` gives the home back to it", is.Why, row.From, row.ID)
}

// barred has a home that was to come here be this node's, and barred, and the transfer be as next.
func (e *Transfers) barred(ctx context.Context, t *under, next store.Transfer) error {
	return e.Homes.Reclaim(ctx, next.Home, homes.Barred, func(from, to store.State) error {
		return e.is(t, next, func(next store.Transfer) error { return e.Rows.Shift(next, from, to) })
	})
}

// misses looks, since hostd.db was put back, for each home that is on the one of two nodes and
// that the other one has by its claim. Of one that is here the other is asked whether it has it.
// Of one that is this node's, and of which there is nothing here, whoever had it before is told
// so: that may have been put back too, or have been taken the home over from.
//
// Each is by itself: one whose claim does not read, or that is settled yet by what was under way
// with it, is looked at again, and holds up no other.
func (e *Transfers) misses() error {
	if is, err := e.Rows.Misses(); err != nil || !is {
		return err
	}
	rows, err := e.Rows.Homes()
	if err != nil {
		return err
	}
	moves, err := e.Rows.Transfers()
	if err != nil {
		return err
	}
	again := slices.ContainsFunc(moves, func(row store.Transfer) bool { return row.Restored == store.Before && !row.State.Finished() })
	var failed error
	here := map[string]bool{}
	for _, row := range rows {
		here[row.ID] = true
		if row.State != store.Barred || !row.Replicated || e.looked[row.ID] {
			continue
		}
		if _, err := e.asksOf(row); err != nil {
			failed = errors.Join(failed, fmt.Errorf("%s: %w", row.ID, err))
			continue
		}
		e.looked[row.ID] = true
	}
	if !e.paged {
		paged, err := e.Group.Paged(e.ctx)
		if err != nil {
			return errors.Join(failed, err)
		}
		all := true
		for _, home := range paged {
			if here[home] || e.looked[home] || !homes.IsID(home) {
				continue
			}
			if err := e.isLacked(home); err != nil {
				all, failed = false, errors.Join(failed, fmt.Errorf("%s: %w", home, err))
				continue
			}
			e.looked[home] = true
		}
		e.paged = all
	}
	if failed != nil || again {
		return failed
	}
	return e.Rows.Missed()
}

// isLacked is of a home of which there is nothing here: whoever had it is told so if it is this
// node's by its claim.
func (e *Transfers) isLacked(home string) error {
	claim, _, err := e.Group.Claim(e.ctx, home)
	if err != nil {
		return err
	}
	if claim == nil || claim.Retired || claim.Owner != e.self || claim.OfferedTo != "" {
		return nil
	}
	e.Log.Warn("a home is this node's by its claim, and nothing of it is here since hostd.db was put back", "home", home)
	return e.lacks(e.ctx, home)
}

// lacks tells each node that had the home that nothing which opens it is here, though it is this
// node's by its claim: those that its page names, and from where that one is known here.
func (e *Transfers) lacks(ctx context.Context, home string, from ...string) error {
	had, err := e.Book.Had(ctx, home)
	if err != nil {
		return err
	}
	had = append(had, from...)
	slices.Sort(had)
	for _, node := range slices.Compact(had) {
		if err := e.box.Say(ctx, node, newID(), missing, said{Home: home}); err != nil {
			return err
		}
	}
	return nil
}

// isMissed is of a home that another node has by its claim, and says that it has nothing of. If
// something of it is here there is a transfer of it from then on, by which that node is asked.
func (e *Transfers) isMissed(id string) error {
	from, is, err := e.reads(e.ctx, id, missing)
	if err != nil || is == nil {
		return err
	}
	rows, err := e.Rows.Homes()
	if err != nil {
		return err
	}
	i := slices.IndexFunc(rows, func(row store.Home) bool { return row.ID == is.Home && row.State != store.Removed })
	claim, _, err := e.Group.Claim(e.ctx, is.Home)
	if err != nil {
		return err
	}
	if i >= 0 && claim != nil && !claim.Retired && claim.Owner == from {
		if asked, err := e.asksOf(rows[i]); err != nil || !asked {
			return err // What is under way with the home is settled first.
		}
	}
	return e.box.Delete(e.ctx, id, missing) // Nobody else looks for it.
}

// asksOf has there be a transfer of a home that is here, to the node that has it by its claim, if
// nothing else is under way with it. That one is asked by it whether it has the home (lets).
func (e *Transfers) asksOf(home store.Home) (asked bool, err error) {
	if home.State != store.Barred && home.State != store.Closed {
		return false, nil // It is on its way already, or stood by for.
	}
	claim, _, err := e.Group.Claim(e.ctx, home.ID)
	if err != nil {
		return false, err
	}
	if claim == nil || claim.Retired || claim.Owner == e.self && claim.OfferedTo == "" {
		return false, nil
	}
	to, state := claim.Owner, store.TransferClaimed
	if to == e.self {
		// The one that it is offered to took it from this node, and may be gone before it opened.
		to, state = claim.OfferedTo, store.TransferHandedOff
	}
	signed, err := e.Book.Signed(e.ctx, home.ID)
	if err != nil {
		return false, err
	}
	// One that was never open here, and that this node only stood by for, that node need not have
	// opened since what is known of it here.
	known := home.Generation
	if home.Activation == "" {
		known--
	}
	row := store.Transfer{ID: newID(), Home: home.ID, Host: home.Host, From: e.self, To: to, State: state, Predecessor: max(known, signed.Opening, 0), Without: true, Started: time.Now().UnixMilli(), Restored: store.Known}
	err = e.Homes.Gone(e.ctx, home.ID, func(from store.State) error { return e.Rows.Resume(row, from, store.Moving) })
	if errors.Is(err, store.ErrTransferring) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	e.Log.Warn("a home that is here is another node's by its claim, and that one is asked whether it has it", "transfer", row.ID, "home", row.Home, "node", row.To)
	e.goes(row)
	return true, nil
}

// confirms answers the node that asks whether this one has a home that is this one's by its
// claim: it has if the home has been open here, by that opening or a later one, and what opens it
// is here still. One that is on its way here, or that this node stands by for, may be yet, and is
// not answered before that. Of one that is another's by now it says nothing. Of one that it offers to
// the node that asks it says whether it could have it back, if that is what is asked. What it answered
// before is not what counts, but what is so now.
func (e *Transfers) confirms(id, from string, asked *said, there []string) error {
	row := store.Transfer{ID: id, Home: asked.Home, Host: asked.Host, From: from, To: e.self}
	rows, err := e.Rows.Homes()
	if err != nil {
		return err
	}
	claim, _, err := e.Group.Claim(e.ctx, row.Home)
	if err != nil {
		return err
	}
	yes, why := int64(0), "nothing of the home is there"
	if claim != nil && claim.Owner == e.self && claim.OfferedTo == from && asked.KID == "" {
		why = "the home is offered to the node that asks, and opens for nobody else"
	} else if i := slices.IndexFunc(rows, func(home store.Home) bool { return home.ID == row.Home }); i >= 0 {
		home := rows[i]
		switch {
		case home.Activation != "" && home.Generation >= asked.Generation:
			if slices.Contains(there, routed) && !slices.Contains(there, refused) {
				return nil
			}
			err := e.Homes.Keys(e.ctx, home.ID)
			if errors.Is(err, homes.ErrAwake) {
				return nil // It is asked again.
			}
			if err != nil && !errors.Is(err, homes.ErrKeyless) {
				return fmt.Errorf("whether what is here opens the home %s is not known, and another node asks: %w", home.ID, err)
			}
			if yes = home.Generation; err != nil {
				yes, why = 0, "nothing that opens the home is there"
				if errors.As(err, new(*homes.CutOff)) {
					why = "what may open the home is there, and no teller serves by it: its import was cut off"
				}
			}
		case home.State == store.Moving || home.State == store.Standby:
			return nil
		case home.Activation != "":
			why = fmt.Sprintf("what is there of the home is of opening %d", home.Generation)
		default:
			why = "nothing that opens the home is there"
		}
	} else {
		if claim == nil || claim.Retired {
			// It came here, and its operator had it removed since.
			moves, err := e.Rows.Transfers()
			if err != nil {
				return err
			}
			for _, one := range moves {
				if one.Home == row.Home && one.To == e.self && one.Claimed >= asked.Generation {
					yes = one.Claimed
				}
			}
			// Or it was this one's, for which another stood by, and its operator had it removed.
			stands, err := e.Rows.Standbys()
			if err != nil {
				return err
			}
			for _, one := range stands {
				if one.Home == row.Home && one.Primary == e.self {
					yes = max(yes, asked.Generation)
				}
			}
		} else if claim.Owner != e.self {
			return nil
		}
	}
	if yes > 0 {
		if slices.Contains(there, refused) {
			return e.box.Delete(e.ctx, row.ID, refused)
		}
		if slices.Contains(there, routed) {
			return nil
		}
		return e.answers(row, routed, said{Generation: yes}, "", confirm)
	}
	if slices.Contains(there, refused) {
		return nil
	}
	e.since(row, why)
	return e.answers(row, refused, e.no(row.ID), "", confirm)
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

// isLeft is whether the home was being taken away here, and something of it is here still.
func (e *Transfers) isLeft(home string) (bool, error) {
	rows, err := e.Rows.Homes()
	return slices.ContainsFunc(rows, func(row store.Home) bool { return row.ID == home && row.State == store.Removed }), err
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
		return owned(e.Homes.Keys(ctx, row.Home)), nil
	}
	was := row
	row.State = store.TransferAbandoned
	if err := e.is(t, row, e.Rows.MoveTransfer); err != nil {
		return "", err
	}
	if err := e.says(ctx, t, abandon, e.has(ctx, was)); err != nil {
		e.Log.Warn("the other node is told later that a home does not come", "transfer", row.ID, "why", err)
	}
	if as == homes.Barred {
		return NotOurs, nil
	}
	return Stays, nil
}

// becomes has next be in the place of a row that says what was so before, of a home that was
// handed over, whatever that is here. By another id it is another transfer, and the one of the row
// is over: its other node is told so, unless the home came by it, or went to that one by what this
// node signed.
func (e *Transfers) becomes(ctx context.Context, t *under, row, next store.Transfer, is restored.Is, here store.State) error {
	e.Log.Warn("a home was another node's before hostd.db was put back", "transfer", row.ID, "home", row.Home, "to", next.To, "state", row.State)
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
	if row.To == e.self || row.To == is.Node && is.What == restored.Theirs {
		over.State = store.TransferDone // It came, and went on, or it went.
	}
	e.since(row, "hostd.db was put back since, and the home went to the node "+next.To+" by another transfer")
	err := gone(func(from store.State) error {
		return e.is(t, over, func(over store.Transfer) error { return e.Rows.Succeed(over, next, from, store.Moving) })
	})
	if err != nil {
		return err
	}
	if over.State == store.TransferAbandoned {
		if err := e.says(ctx, t, abandon, e.has(ctx, over)); err != nil {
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
	rows, err := e.Rows.Transfers()
	if err != nil || slices.ContainsFunc(rows, func(one store.Transfer) bool { return one.Home == asked.Home && !one.State.Finished() }) {
		return err // Another of the home is settled first.
	}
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
		stays := func(ctx context.Context) error { return e.back(ctx, row, "") }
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
		return e.answers(row, abandon, e.has(e.ctx, row), abandon, prepare)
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
// is held no more, and that is replica.ErrHanded still. No other node is heard then, so what is asked
// for with Unmeant is so each time without meant.
func Abandons(ctx context.Context, config Config, id string, meant bool) (is string, err error) {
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
	if is, err = e.Abandon(ctx, id, meant); errors.Is(err, replica.ErrHanded) {
		err = fmt.Errorf("%w. No restore waits for it any more", err)
	}
	return is, err
}
