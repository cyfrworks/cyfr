// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What is done with a home that goes from one node to another, on the one it
// leaves and on the one it comes to. In what order, and what each node hears of
// the other, is internal/transfer's: here each step is one that may be done
// again, and that leaves the home as it was where it fails.

// ErrPrograms is of a home whose programs keep something on this machine, which
// stays behind where the home goes.
var ErrPrograms = errors.New("the home's programs keep something on this machine, which does not go with the home and is deleted here once the home is gone: --without-programs says that it may be")

// Leaving is a home that may go to another node, and how many bytes it has.
type Leaving struct {
	ID, Host string
	Bytes    int64
}

// Leaves is whether the home may go to another node, as it is now, and fails
// where it may not. without is whether what its programs keep may be left behind.
func (n *Node) Leaves(ctx context.Context, id string, without bool) (is Leaving, err error) {
	home, err := n.home(id)
	if err != nil {
		return is, err
	}
	if n.Alone {
		return is, errors.New("no cyfr-hostd serves the homes, and a home goes to another node from one that does: start cyfr-hostd first, and ask again")
	}
	if err := home.free(); err != nil {
		return is, err
	}
	if err := home.programs(ctx, without, false); err != nil {
		return is, err
	}
	return n.sized(home)
}

// Shares is whether another node may stand by for the home, as it is now, and
// fails where none may.
func (n *Node) Shares(id string) (is Leaving, err error) {
	home, err := n.home(id)
	if err != nil {
		return is, err
	}
	if err := home.free(); err != nil {
		return is, err
	}
	return n.sized(home)
}

// sized is the home, and how many bytes it has.
func (n *Node) sized(home *Home) (Leaving, error) {
	bytes, err := n.Machine.Usage(home.row)
	return Leaving{home.row.ID, home.row.Host, bytes}, err
}

// free fails unless the home is this node's to give to another.
func (h *Home) free() error {
	switch listed := h.listed(); {
	case listed.State == store.Barred:
		return errBarred
	case listed.State == store.Moving:
		return errMoving
	case listed.State == store.Standby:
		return errStandby
	case listed.State == store.Removed:
		return fmt.Errorf("the home is %s", listed.State)
	case listed.Reported:
		return errors.New("the home ended in a way that its operator has to see to first: `cyfr-hostd home open` says why, and opens it")
	case !h.told().Replicated:
		return errors.New("the home is not kept in object storage, by which it goes to another node: `cyfr-hostd home replicate` has it be")
	}
	return nil
}

// programs fails where the home's programs keep something here that nobody said
// may be left behind. closed is a home that is, and stays so.
func (h *Home) programs(ctx context.Context, without, closed bool) error {
	if without {
		return nil
	}
	keeps, err := h.node.Machine.Programs(ctx, h.row, closed)
	if err != nil {
		return fmt.Errorf("%w; --without-programs has the home go without it, whatever it is", err)
	}
	if keeps {
		return ErrPrograms
	}
	return nil
}

// HandOver has the home be moving, once it has closed and object storage has all
// there is of it. written writes that down, and nobody opens the home here from
// then on. A home that did not close well, or of which something is not there
// yet, is opened once more and closed again: that is how it is sent.
func (n *Node) HandOver(ctx context.Context, id string, without bool, written func() error) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	ctx, done, err := n.works(ctx)
	if err != nil {
		return err
	}
	defer done()
	for opened := false; ; opened = true {
		goes := false
		err := home.put(ctx, []store.State{store.Closed}, func(ctx context.Context) error {
			home.mu.Lock()
			declared := home.declared
			home.mu.Unlock()
			stored, err := n.Machine.Stored(ctx, home.row)
			// A restore that is declared of it is run by its next opening, and what
			// is there until then is from before.
			if err != nil || declared || !stored.Settled {
				return err
			}
			// What was not there as the transfer began may be by now, and is there
			// for sure only once its Locus has ended.
			if err := home.programs(ctx, without, true); err != nil {
				return err
			}
			goes = true
			return home.move(HandedOver, func(store.State) error { return written() })
		})
		if err != nil || goes {
			return err
		}
		if opened {
			return errors.New("the home does not close with all of it in object storage")
		}
		if err := home.sends(ctx); err != nil {
			return err
		}
	}
}

// sends opens the home, as whoever asks for it does, for as long as it takes to
// have a whole copy of it be in object storage.
func (h *Home) sends(ctx context.Context) error {
	visit, err := h.enter(ctx, itself)
	if err != nil {
		h.mu.Lock()
		defer h.mu.Unlock()
		if h.why != nil {
			err = fmt.Errorf("%w: %w", err, h.why)
		}
		return fmt.Errorf("the home has yet to send something, and does not open for it: %w", err)
	}
	defer visit.Leave()
	return h.copied(ctx, visit)
}

// errSameHome is of a home that would come to this node, where it is.
var errSameHome = errors.New("the home is on this node by now, or something is left of it: `cyfr-hostd home list` shows it")

// Declined is why a home does not come to this node, which asking again will not
// change by itself.
type Declined struct{ Why error }

func (d *Declined) Error() string { return d.Why.Error() }
func (d *Declined) Unwrap() error { return d.Why }

// Expect has a home that is another node's have a place here: its name, its
// users, and room for so many bytes. It is moving until it opens here, or on
// standby where this node is to stand by for it, and there is nothing of it but
// what written writes down, which is told whether something is kept here under its id. It
// is a *Declined where this node does not take it, also where that is not the home's.
func (n *Node) Expect(ctx context.Context, is Leaving, as store.State, written func(home store.Home, kept bool) error) error {
	ctx, done, err := n.works(ctx)
	if err != nil {
		return err
	}
	defer done()
	select {
	case n.making <- struct{}{}:
	case <-ctx.Done():
		return context.Cause(ctx)
	}
	defer func() { <-n.making }()
	if !IsID(is.ID) {
		return &Declined{errors.New("it is no home's id")}
	}
	if err := NewName(is.Host); err != nil {
		return &Declined{err}
	}
	if err := n.restoring(); errors.Is(err, errRestoring) {
		return &Declined{err}
	} else if err != nil {
		return err
	}
	if _, err := n.home(is.ID); err == nil {
		return &Declined{errSameHome}
	}
	free, err := n.Machine.Free(n.Root)
	if err != nil {
		return err
	}
	if free < is.Bytes {
		return &Declined{fmt.Errorf("the home has %d MiB, and there is room for %d here", is.Bytes>>20, free>>20)}
	}
	if err := n.clears(ctx, is.Host); err != nil {
		if no := new(Unanswered); errors.As(err, &no) && no.Final || errors.Is(err, errStands) {
			return &Declined{err}
		}
		return err
	}
	// Whatever comes to be kept from here on is by a word that is written down.
	kept, err := n.Machine.Programs(ctx, store.Home{ID: is.ID}, false)
	if err != nil {
		return err
	}
	var failed error
	home, err := n.begins(is.ID, is.Host, as, func(row store.Home) error {
		failed = written(row, kept)
		return failed
	})
	switch {
	case err == nil:
	case failed != nil && !errors.Is(failed, store.ErrTaken) && !errors.As(failed, new(*store.Elses)):
		return err // Which may be written the next time.
	default:
		return &Declined{err} // The name, the users or what is kept are others'.
	}
	home.back()
	return nil
}

// moving does something with a home that is moving, and that nobody else has
// meanwhile.
func (n *Node) moving(ctx context.Context, id string, do func(context.Context, *Home) error) error {
	return n.held(ctx, id, []store.State{store.Moving}, do)
}

// held does something with a home that is in one of the states, and that nobody
// else has meanwhile.
func (n *Node) held(ctx context.Context, id string, in []store.State, do func(context.Context, *Home) error) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	return home.put(ctx, in, func(ctx context.Context) error { return do(ctx, home) })
}

// Prepare makes all there is of a home that is to come here, and is the key that
// what its teller keeps comes sealed to. anew is of one that was never told of
// before, and says who has the home: what an earlier try has made is taken away first, which
// nobody counts on. Else it is the same key as then.
func (n *Node) Prepare(ctx context.Context, id, transfer string, anew *Had) (to Recipient, err error) {
	err = n.moving(ctx, id, func(ctx context.Context, home *Home) error {
		if anew != nil {
			if err := n.mayGo(ctx, home, *anew); err != nil {
				return err
			}
			if err := n.Machine.Unmake(ctx, home.here(), false); err != nil {
				return err
			}
			if err := n.Machine.Make(ctx, home.row); err != nil {
				return err
			}
		}
		to, err = n.Machine.ImportKey(ctx, home.row, transfer)
		return err
	})
	return to, err
}

// here is the home as this machine alone has it: taken away so, it stays in the
// object storage as it is.
func (h *Home) here() store.Home {
	row := h.told()
	row.Replicated = false
	return row
}

// Export is what the teller of a home that is moving keeps, sealed to the key.
func (n *Node) Export(ctx context.Context, id, transfer string, to Recipient) (sealed Sealed, err error) {
	err = n.moving(ctx, id, func(ctx context.Context, home *Home) error {
		sealed, err = n.Machine.Export(ctx, home.told(), transfer, to)
		return err
	})
	return sealed, err
}

// Import has the teller of a home that is to come here have what is in the
// bundle, and is the last generation that it served where it was.
func (n *Node) Import(ctx context.Context, id, transfer string, bundle []byte) (generation int64, err error) {
	err = n.moving(ctx, id, func(ctx context.Context, home *Home) error {
		generation, err = n.Machine.Import(ctx, home.told(), transfer, bundle)
		return err
	})
	return generation, err
}

// Stays is how a home is here that is this node's after all.
type Stays int

const (
	// Closed is as it was: anybody may open it, unless it is held for a restore.
	Closed Stays = iota
	// PutBack is of one whose files may be from before: it is barred, unless its restore is
	// declared already.
	PutBack
	// Barred is of one that nobody opens before a restore of it is declared.
	Barred
)

// Reclaim has a home that was to go to another node, or that another had, be this node's again, also
// one that was being taken away and of which what opens it is here still,
// once written has that on the disk. Nobody opens one that is barred by it before a restore of
// it is declared.
func (n *Node) Reclaim(ctx context.Context, id string, as Stays, written func(from, to store.State) error) error {
	return n.held(ctx, id, []store.State{store.Moving, store.Standby, store.Removed}, func(_ context.Context, home *Home) error {
		// Of one that was being taken away a folder may be gone, and its name leads nowhere.
		if err := n.Machine.Mends(home.told()); err != nil {
			return err
		}
		// It is by the file that is here that it goes on, if by any.
		if err := n.Machine.Returns(home.told()); err != nil {
			return err
		}
		home.mu.Lock()
		from, event := home.state, Reclaimed
		if home.held || as == Barred || as == PutBack && !home.declared || from == store.Standby || from == store.Removed {
			event = RestoreBegun
		}
		home.mu.Unlock()
		if err := home.move(event, func(to store.State) error { return written(from, to) }); err != nil {
			return err
		}
		n.names(home)
		return nil
	})
}

// Gone has a home be on its way that was handed over, or that may have been, whatever it is
// here: nobody opens it here any more, and no restore waits for it, since nothing is to be
// declared of it. written has that on the disk first, of a home in that state until then.
func (n *Node) Gone(ctx context.Context, id string, written func(from store.State) error) error {
	return n.held(ctx, id, []store.State{store.Closed, store.Barred, store.Moving}, func(_ context.Context, home *Home) error {
		from := home.listed().State
		var err error
		if from == store.Moving {
			err = written(from)
		} else {
			err = home.move(HandedOver, func(store.State) error { return written(from) })
		}
		if err != nil {
			return err
		}
		home.mu.Lock()
		defer home.mu.Unlock()
		home.held = false
		return nil
	})
}

// Rests has do be done while a home is closed, or barred, and nobody opens it.
func (n *Node) Rests(ctx context.Context, id string, do func(context.Context) error) error {
	return n.held(ctx, id, []store.State{store.Closed, store.Barred}, func(ctx context.Context, _ *Home) error { return do(ctx) })
}

// Renews has nothing be left of the files that were put back of a home which comes to this node
// again, where a restore of them was declared: what object storage has is not put over those.
func (n *Node) Renews(ctx context.Context, id string) error {
	return n.moving(ctx, id, func(_ context.Context, home *Home) error {
		home.mu.Lock()
		declared := home.declared
		home.mu.Unlock()
		if !declared {
			return nil
		}
		return n.Machine.Empties(home.told())
	})
}

// Arrive opens a home that came to this node, for the first time here, and
// answers once it is open: only then does its name lead to it. One that was open
// here since it came is as it is.
func (n *Node) Arrive(ctx context.Context, id string) error {
	return n.arrive(ctx, id, store.Moving, "")
}

// arrive opens a home that is in the state until it is open here. takeover is as
// Machine has it.
//
// It opens with what lies here. A file of its own may be from an opening that was cut off before the
// home had answered here once, and be behind since: with one here cyfrd fetches nothing of a home that
// is this node's, and refuses one that is behind, with nothing written. That one is set aside then, and
// the home opens by what object storage has. It is deleted once the home is open.
func (n *Node) arrive(ctx context.Context, id string, in store.State, takeover string) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	ctx, done, err := n.works(ctx)
	if err != nil {
		return err
	}
	defer done()
	for aside := false; ; {
		now, wait, err := home.arrives(in, takeover)
		if err != nil || now == nil && wait == 0 {
			return err
		}
		if now == nil {
			select {
			case <-time.After(wait):
				continue
			case <-ctx.Done():
				return context.Cause(ctx)
			}
		}
		select {
		case <-now.opened:
			return nil
		case <-now.over:
			if now.end.behind && !aside {
				if aside, err = n.setsAside(ctx, id, in); err != nil {
					return fmt.Errorf("the home did not open: %w; and its file is not set aside: %w", now.end.why, err)
				}
				if aside {
					continue
				}
			}
			if now.end.why != nil {
				return fmt.Errorf("the home did not open: %w", now.end.why)
			}
			return errors.New("the home was closed before it had opened")
		case <-ctx.Done():
			return context.Cause(ctx)
		}
	}
}

// setsAside has the file be out of the way of a home that is in the state, which has not answered
// here yet, and is whether there was one.
func (n *Node) setsAside(ctx context.Context, id string, in store.State) (is bool, err error) {
	err = n.held(ctx, id, []store.State{in}, func(_ context.Context, home *Home) error {
		is, err = n.Machine.SetsAside(home.told())
		return err
	})
	if is {
		n.Log.Warn("a home's file has less than object storage was told of, and is set aside until the home is open", "home", id)
	}
	return is, err
}

// arrives is the life of a home by which it opens here, begun if there is none, or
// how long it is before one may. There is neither where the home has opened here
// before, and is in another state by that.
func (h *Home) arrives(in store.State, takeover string) (now *life, wait time.Duration, err error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	switch {
	case h.state == store.Removed:
		return nil, 0, ErrNoID
	case h.state != in:
		return nil, 0, nil
	case h.aside != nil || h.life != nil && h.life.gone:
		return nil, soon, nil
	case h.life == nil && time.Until(h.notBefore) > 0:
		return nil, time.Until(h.notBefore), nil
	case h.life == nil:
		if refused := h.node.place(); refused != nil {
			return nil, 0, refused
		}
		h.begin(takeover)
	}
	return h.life, 0, nil
}

// Had is what is known here of who has a home, of which what is here is to go.
type Had struct {
	// Node is the one that had it last, as far as this one knows: it is asked where the home's claim
	// names nobody. Opening is the least that it has to have had the home open by.
	Node    string
	Opening int64
	// Said is the opening by which that node has said already that it has the home and what opens it, as
	// it had this one be done with it, or none. It is no such word where hostd.db was put back since:
	// that may be from before what is here.
	Said int64
	// Unsent is whether it is known that nothing was sealed for the home to a key that its teller has here.
	// Without that something may have been, which nothing else opens.
	Unsent bool
}

// Unanswered is of a home of which what opens it is here, and may be the last: no other node has
// just said that it has the home. Nothing of it goes from here.
type Unanswered struct {
	// Node is the one that was asked, if any was, and Why why there is no such answer.
	Node, Why string
	// Final is where none is to come, however long it is waited for.
	Final bool
}

func (u *Unanswered) Error() string {
	return "what opens the home is here, and nothing of it is deleted: " + u.Why
}

// mayGo is the one rule for what opens a home on this node, whoever has it go and for whatever: it
// goes only where another node has just said that it has the home and what opens it, or by its
// operator's word that the home is to be removed, which Remove is. It is asked by no earlier opening than
// what is here is of. There is nothing to ask only where nothing here opens the home, by its teller's own
// word, nor anything that was sent to it: what is not known to be so may be the last.
func (n *Node) mayGo(ctx context.Context, home *Home, had Had) error {
	had.Opening = max(had.Opening, 1)
	switch is, err := n.opens(ctx, home.here()); {
	case err == nil:
		had.Opening = max(had.Opening, is.Generation)
	case errors.Is(err, errNothing), errors.Is(err, ErrKeyless) && !isCutOff(err) && had.Unsent:
		return nil
	}
	if n.Has == nil {
		return &Unanswered{Why: "no other node is heard here", Final: true}
	}
	return n.Has(ctx, home.here(), had)
}

// Spent is whether what another node sealed for the home to a key of this one, by the opening in had, is of no
// use any more: that key is not here, or the teller here has what opens the home by that opening, or a later
// one, or the other node said in its own letter that it has. It is for what was sent what mayGo is for the key:
// neither goes while it may be the last. Nobody is asked for it. It is ErrAwake as Keys is.
func (n *Node) Spent(ctx context.Context, id string, had Had) (bool, error) {
	if had.Unsent || had.Said >= max(had.Opening, 1) {
		return true, nil
	}
	keeps := n.keeps
	if n.As(id) == store.Standby {
		keeps = n.Holds
	}
	is, err := keeps(ctx, id)
	switch {
	case errors.Is(err, ErrNoID):
		// It is not known here since hostd.db was put back, or is gone.
		_, err := os.Lstat(filepath.Join(n.Root, "homes", id, "teller"))
		if errors.Is(err, fs.ErrNotExist) {
			return true, nil
		}
		return false, err
	case errors.Is(err, errNothing):
		return true, nil
	case errors.Is(err, ErrKeyless):
		return false, nil
	}
	return err == nil && is.Generation >= had.Opening, err
}

// opens is what the teller of a home has here that opens it. Every question for that is this one, so that an
// import that was cut off is over by itself wherever it can be, and is told as that where it cannot.
func (n *Node) opens(ctx context.Context, row store.Home) (store.Custody, error) {
	is, err := n.Machine.Custody(ctx, row)
	if !isCutOff(err) {
		return is, err
	}
	if is, err = n.Machine.Finishes(ctx, row); err == nil {
		n.Log.Warn("the import of what opens a home was cut off, and is over now", "home", row.ID)
	}
	return is, err
}

// Withdraw takes a home away that does not come to this node after all, or that it is
// not to stand by for any more, with all that was made of it here, if it may (mayGo). What the
// object storage has of the home stays, and so does what its programs keep on this machine:
// the home was placed here by the node that has it, and its people's disks are there for
// that one. Nothing is left to do where there is no such home any more.
func (n *Node) Withdraw(ctx context.Context, id string, had Had) error {
	return n.goes(ctx, id, false, had, store.Moving, store.Standby)
}

// Depart takes a home away that is another node's by now, with all there is of it here, if it may
// (mayGo), and with disks what its programs kept on this machine: that stays where the home may
// have been placed here since by the node that has it. What the object storage has of the home is
// that one's, and stays. It is as Withdraw where there is no such home any more.
func (n *Node) Depart(ctx context.Context, id string, disks bool, had Had) error {
	return n.goes(ctx, id, disks, had, store.Moving)
}

// goes takes away what is here of a home that is in one of the states, or that was as
// this was begun before.
func (n *Node) goes(ctx context.Context, id string, disks bool, had Had, from ...store.State) error {
	home, err := n.home(id)
	if errors.Is(err, ErrNoID) {
		return nil
	}
	if err != nil {
		return err
	}
	return home.put(ctx, append(from, store.Removed), func(ctx context.Context) error {
		if err := n.mayGo(ctx, home, had); err != nil {
			return err
		}
		if home.listed().State != store.Removed {
			if err := home.move(Arrived, home.written); err != nil {
				return err
			}
		}
		return n.takesAway(ctx, home, home.here(), disks)
	})
}
