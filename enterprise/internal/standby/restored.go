// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"context"
	"database/sql"
	"errors"
	"fmt"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// A standby that hostd.db has from before it was put back (store.Stand.Restored) is not gone on
// with before it is known what the home is by now: by its claim and by what this node signed
// itself (internal/restored). enterprise.md §4.7 has a line for each case.

// whose is what the home of a standby is by now, and its claim.
func (e *Standbys) whose(ctx context.Context, t *under, row store.Stand) (is restored.Is, claim *replica.Claim, err error) {
	if claim, _, err = e.looksAt(ctx, t, row.Home); err != nil {
		return is, nil, fmt.Errorf("whose the home is by now is not known: %w", err)
	}
	signed, err := e.Book.Signed(ctx, row.Home)
	if err != nil {
		return is, nil, fmt.Errorf("whom this node signed the home over to is not known: %w", err)
	}
	kept, err := e.Witness.Kept(row.Home)
	if err != nil && !errors.Is(err, sql.ErrNoRows) { // Of one that is not here nothing else is known.
		return is, nil, err
	}
	was, other := restored.Had, row.Node
	if row.Node == e.self {
		was, other = restored.Stood, row.Primary
	}
	return restored.Of(e.self, was, other, max(kept.Generation, row.Covers), claim, signed), claim, nil
}

const putBack = "hostd.db was put back since, and "

// settles has the standby be what the home is by now, and be over where that is no home that one
// of the two stands by for. Where it is not to be told it fails, with what the claim says and
// what ends it. That is `standby clear`: with word it is that.
func (e *Standbys) settles(ctx context.Context, t *under, row store.Stand, word bool) error {
	is, claim, err := e.whose(ctx, t, row)
	if err != nil {
		return err
	}
	next := row
	if row.Node == e.self {
		// What the home's own node said before, that this one is dismissed, may be from before what is
		// here (leaves), also where that node is not heard yet. What it says from now on is not.
		said, err := e.box.Kept.Read(ctx, row.ID, dismiss)
		if err != nil {
			return err
		}
		if next.Restored = 0; said != nil {
			next.Restored = store.Known
		}
		return e.stood(ctx, t, next, is, word)
	}
	next.Restored = 0
	// over has it be over, and the other node be told so, which may have yet to hear of it.
	over := func(state store.StandbyState, why string) error {
		next.State = state
		if err := e.ends(t, next, why); err != nil {
			return err
		}
		opening, err := e.keyed(ctx, row)
		if err == nil {
			err = e.says(ctx, next, dismiss, said{Generation: opening})
		}
		if err != nil {
			e.Log.Warn("the other node is told later that it does not stand by any more", "standby", row.ID, "why", err)
		}
		return nil
	}
	switch is.What {
	case restored.Ours:
		if claim.Standby == row.Node {
			// It stands by, by the claim: what each of the two has of it is counted on.
			if next.State == store.StandbyNaming {
				next.State = store.StandbyNamed
			}
			if word {
				next.State = store.StandbyClearing
			}
			return e.is(t, next)
		}
		if err := e.Homes.Appoints(ctx, row.Home, "", func(context.Context) error { return nil }); err != nil {
			return err
		}
		return over(store.StandbyCleared, putBack+"the home's claim does not name the node any more: `cyfr-hostd standby set` does")
	case restored.Theirs:
		// It is to be had here, if something of it is, by the word of the one it was signed to.
		if err := e.Rows.Follows(row.Home, e.self, is.Node, is.Opening, true); err != nil {
			return err
		}
		return over(store.StandbyTaken, putBack+"this node handed the home over to the node "+is.Node+". "+restored.Removes)
	case restored.Elsewhere:
		// The claim alone says so. Nothing opens here by that, and nothing is signed by it.
		return over(store.StandbyTaken, putBack+is.Why+". "+restored.Removes)
	case restored.Offered:
		return over(store.StandbyCleared, putBack+"the home is on its way to the node "+is.Node+": `cyfr-hostd transfer list` says how far it is")
	}
	if !word {
		return fmt.Errorf("hostd.db was put back, and whose the home is by now is not to be told: %s. `cyfr-hostd standby clear %s` has no node stand by for it", is.Why, row.Home)
	}
	return over(store.StandbyCleared, "by its operator's word, since hostd.db was put back: "+is.Why)
}

// stood is settles on the node that stands by, of the row as it is once that is done.
//
// One that the node was leaving is as any other where the home is here still: nothing of it had
// gone by then. Where it is not, as the rest of it was yet to go, the home can neither be had here
// nor be stood by for, and its operator has the rest go. One that was open here by then is this
// node's to look after as any that was, and there is nothing to stand by for.
func (e *Standbys) stood(ctx context.Context, t *under, row store.Stand, is restored.Is, word bool) error {
	here := e.Homes.As(row.Home)
	gone := here == "" || here == store.Removed
	if !gone && row.State == store.StandbyLeaving {
		row.State = store.StandbyStanding
	}
	if gone && !word {
		return fmt.Errorf("hostd.db was put back, and by then this node had begun to take away what it had of the home, which it does not open any more: %s. `cyfr-hostd standby clear %s` takes away the rest, or has the home be barred here where what opens it is here still", is.Why, row.Home)
	}
	mine := is.What == restored.Unclear && is.Node == e.self
	keyless := false
	if mine {
		var err error
		if keyless, err = e.keyless(ctx, row.Home, here); err != nil && !word && is.Standby == "" {
			return fmt.Errorf("hostd.db was put back, and %w: %s. `cyfr-hostd standby clear %s` has the home be this node's, and barred, and takes nothing of it away", err, is.Why, row.Home)
		}
		// By its operator's word it is barred all the same, and nothing of it goes.
	}
	if keyless && !word && is.Standby == "" {
		return fmt.Errorf("hostd.db was put back, to before this node had what opens the home: %s. The node %s had the home before, and may have that still: `cyfr-hostd standby clear %s` here, and `cyfr-hostd node unbar %s` there, have it be had back there", is.Why, row.Primary, row.Home, row.Home)
	}
	// ours has the home be this node's, and be barred: what is here of it is from before.
	ours := func(why string) error {
		if gone || keyless {
			// The rest goes first, unless what opens the home is here still. A home of which something
			// is left is this node's own once the standby is over, and to remove it would be to delete
			// what object storage has of it. Nor is it to open by keys that a teller makes where it
			// finds none.
			had, err := e.had(ctx, row)
			if err != nil {
				return err
			}
			err = e.Homes.Withdraw(ctx, row.Home, had)
			if err == nil {
				row.State, row.Pinned = store.StandbyCleared, ""
				return e.ends(t, row, why+". Nothing was here that opens the home, and what there was of it is gone")
			}
			if !errors.As(err, new(*homes.Unanswered)) {
				return fmt.Errorf("not all that this node made for the home is gone: %w", err)
			}
		}
		row.State, row.Pinned = store.StandbyTaken, ""
		if !gone && here != store.Standby {
			return e.ends(t, row, why)
		}
		return e.Homes.Reclaim(ctx, row.Home, homes.Barred, func(from, to store.State) error {
			return e.moves(t, row, why, func(next store.Stand) error { return e.Rows.ShiftStand(next, from, to) })
		})
	}
	switch is.What {
	case restored.Stands:
		if !word || row.State == store.StandbyTaking {
			return e.is(t, row) // What it wrote to take the home over may be done yet.
		}
	case restored.Offered:
		return ours(putBack + "this node took the home over, and handed it on to the node " + is.Node)
	case restored.Theirs, restored.Elsewhere:
		// What is here may be the last that opens the home: neither the claim nor what this node
		// signed says that anybody else has it. So it is its operator's to take away.
		if !word {
			return fmt.Errorf("hostd.db was put back, and this node stands by for the home no more: %s. What it has of it stays until `cyfr-hostd standby clear %s` takes it away", is.Why, row.Home)
		}
		if is.What == restored.Theirs {
			if err := e.Rows.Follows(row.Home, e.self, is.Node, is.Opening, true); err != nil {
				return err
			}
		}
	case restored.Unclear:
		if !word {
			more := ""
			switch {
			case is.Standby != "":
				more = fmt.Sprintf("The node %s stands by for it by now, and may alone have what its teller kept last: `cyfr-hostd standby takeover %s`, typed there, has it open there. If that is refused there, or that machine is gone for good: ", is.Standby, row.Home)
			case mine:
				more = fmt.Sprintf("`cyfr-hostd standby takeover %s` has it open here, if this node took it over. Else ", row.Home)
			}
			return fmt.Errorf("hostd.db was put back, and whose the home is by now is not to be told: %s. %s`cyfr-hostd standby clear %s` has this node stand by for it no more", is.Why, more, row.Home)
		}
		if mine {
			return ours("by its operator's word, since hostd.db was put back: " + is.Why)
		}
	}
	if !gone && here != store.Standby {
		row.State, row.Pinned = store.StandbyTaken, ""
		return e.ends(t, row, putBack+is.Why)
	}
	// It is not this node's to take over, by its claim, or by its operator's word.
	row.State, row.Pinned = store.StandbyStanding, ""
	return e.leaves(ctx, t, row, putBack+is.Why)
}

// keyless is whether a home that is here as one that this node stands by for has nothing here that
// opens it: what its teller keeps had not come.
func (e *Standbys) keyless(ctx context.Context, home string, here store.State) (bool, error) {
	if here != store.Standby {
		return false, nil
	}
	_, err := e.Homes.Holds(ctx, home)
	if errors.Is(err, homes.ErrKeyless) {
		return true, nil
	}
	if err != nil {
		return false, fmt.Errorf("whether what is here opens the home is not known: %w", err)
	}
	return false, nil
}

// again has a home be open here that this node took over before hostd.db was put back, by its
// operator's word that it did: its claim names this node, and nothing else says so.
func (e *Standbys) again(ctx context.Context, t *under, row store.Stand) error {
	is, claim, err := e.whose(ctx, t, row)
	if err != nil {
		return err
	}
	here := e.Homes.As(row.Home)
	keyless, unread := e.keyless(ctx, row.Home, here)
	// As with every takeover: what opens the home is here, and no other node has a later one.
	lacks := keyless || unread != nil || here == "" || here == store.Removed || is.Standby != ""
	if is.What != restored.Unclear || is.Node != e.self || claim.Retired || claim.OfferedTo != "" || lacks {
		if err := e.settles(ctx, t, row, false); err != nil {
			return err
		}
		return errors.New("hostd.db was put back, and what the home is by now was not known here until now: `cyfr-hostd standby list` says it, and whether this node stands by for the home still")
	}
	// It is on the disk that this node has the home before it opens, as of any that is taken over. It is
	// known by that from then on that this node's operator said so, and it is gone on with as any other
	// takeover is: also after a restart, and until the home is open.
	_, version, err := e.looksAt(ctx, t, row.Home)
	if err != nil {
		return err
	}
	row.State, row.Pinned, row.Restored = store.StandbyTaking, version, store.Known
	if err := e.is(t, row); err != nil {
		return err
	}
	e.mu.Lock()
	t.why = "" // What was not to be told is.
	e.mu.Unlock()
	return e.tries(ctx, t, row, "")
}
