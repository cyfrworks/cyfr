// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"errors"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What is done with a home that another node stands by for, on the node that has
// it and on the one that stands by. In what order, and what each node hears of the
// other, is internal/standby's.

// ErrAsleep is of a home that is to be open and is not, and ErrAwake of one that is
// to be closed and is not, or that somebody does something with.
var (
	ErrAsleep = errors.New("the home is not open")
	ErrAwake  = errors.New("the home is not at rest")
)

// Appoints has the home be told from its next opening on that the node stands by
// for it, or that none does where that is empty. The home is closed for that, and
// written has its claim say so while nobody opens it.
func (n *Node) Appoints(ctx context.Context, id, node string, written func(context.Context) error) error {
	return n.held(ctx, id, []store.State{store.Closed, store.Barred}, func(ctx context.Context, home *Home) error {
		home.mu.Lock()
		home.standby = node
		home.mu.Unlock()
		return written(ctx)
	})
}

// Stirs is closed once the home is in another state, or somebody did something
// with it.
func (n *Node) Stirs(id string) (<-chan struct{}, error) {
	home, err := n.home(id)
	if err != nil {
		return nil, err
	}
	home.mu.Lock()
	defer home.mu.Unlock()
	return home.stirs, nil
}

// Follow has heard be told what the teller of a home keeps that is open, and again
// each time that is another, until that teller ends. It is ErrAsleep for one that
// is not open.
func (n *Node) Follow(ctx context.Context, id string, heard func(store.Custody)) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	if home.listed().State != store.Open {
		return ErrAsleep
	}
	ctx, done, err := n.works(ctx)
	if err != nil {
		return err
	}
	defer done()
	return n.Machine.Follow(ctx, home.row, heard)
}

// Custody is what the teller of a home keeps that is closed. It is ErrAwake for
// one that is not: what is said of that may be another thing by then.
func (n *Node) Custody(ctx context.Context, id string) (is store.Custody, err error) {
	err = n.asks(ctx, id, func(ctx context.Context, home *Home, open bool) error {
		if open {
			return ErrAwake
		}
		is, err = n.opens(ctx, home.row)
		return err
	})
	return is, err
}

// Keys fails unless the teller of the home has here what opens it. It is ErrAwake for one that is
// neither open nor asleep now, and no home is closed for it, also one that somebody opens at this moment.
func (n *Node) Keys(ctx context.Context, id string) error {
	_, err := n.keeps(ctx, id)
	return err
}

// keeps is Keys, and what that is.
func (n *Node) keeps(ctx context.Context, id string) (is store.Custody, err error) {
	has := func(ctx context.Context, home *Home) (err error) {
		is, err = n.opens(ctx, home.told())
		return err
	}
	home, err := n.home(id)
	if err != nil {
		return is, err
	}
	home.mu.Lock()
	state, declared := home.state, home.declared
	home.mu.Unlock()
	if state == store.Moving || state == store.Barred || state == store.Removed || state == store.Closed && declared {
		err = home.atRest(ctx, []store.State{state}, func(ctx context.Context) error { return has(ctx, home) })
		return is, err
	}
	err = n.asks(ctx, id, func(ctx context.Context, home *Home, _ bool) error { return has(ctx, home) })
	return is, err
}

// Seal is what the teller of a home keeps, open or closed, sealed to the key of the
// node that stands by.
func (n *Node) Seal(ctx context.Context, id, standby string, to Recipient) (sealed Sealed, err error) {
	err = n.asks(ctx, id, func(ctx context.Context, home *Home, _ bool) error {
		sealed, err = n.Machine.Export(ctx, home.row, standby, to)
		return err
	})
	return sealed, err
}

// asks asks the home's teller something, one at a time: beside the home where that
// is open, and where it is closed while nobody opens it. The home is left as it is,
// and is not waited for: it is ErrAwake in any other state, and while a restore of it
// is under way or has yet to be run, whose files are not of one moment.
func (n *Node) asks(ctx context.Context, id string, does func(ctx context.Context, home *Home, open bool) error) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	ctx, done, err := n.works(ctx)
	if err != nil {
		return err
	}
	defer done()
	select {
	case home.asking <- struct{}{}:
		defer func() { <-home.asking }()
	case <-ctx.Done():
		return context.Cause(ctx)
	}
	home.mu.Lock()
	open := home.state == store.Open
	if !open {
		if home.state != store.Closed || home.declared || home.life != nil || home.aside != nil {
			home.mu.Unlock()
			return ErrAwake
		}
		home.apart()
		defer func() {
			home.mu.Lock()
			defer home.mu.Unlock()
			home.frees()
		}()
	}
	home.mu.Unlock()
	return does(ctx, home, open)
}

// onStandby does something with a home that this node stands by for, and that
// nobody else has meanwhile. It is ErrAwake while the home is being taken over, which
// is not ended for it: only what does that begins it.
func (n *Node) onStandby(ctx context.Context, id string, do func(context.Context, *Home) error) error {
	if n.Opening(id) {
		return ErrAwake
	}
	return n.held(ctx, id, []store.State{store.Standby}, do)
}

// Await is the key that what the teller of a home keeps that this node stands by
// for is to come sealed to. first is before there is anything here of the home, which
// had is of: what an earlier try has made is taken away then, which nobody counts on, and all
// of it is made. anew is as Machine has it.
func (n *Node) Await(ctx context.Context, id, standby string, first *Had, anew bool) (to Recipient, err error) {
	err = n.onStandby(ctx, id, func(ctx context.Context, home *Home) error {
		if first != nil {
			if err := n.mayGo(ctx, home, *first); err != nil {
				return err
			}
			if err := n.Machine.Unmake(ctx, home.here(), false); err != nil {
				return err
			}
			if err := n.Machine.Make(ctx, home.row); err != nil {
				return err
			}
		}
		to, err = n.Machine.Awaits(ctx, home.row, standby, anew)
		return err
	})
	return to, err
}

// Receive has the teller of a home that this node stands by for have what is in the
// bundle, which is what is says.
func (n *Node) Receive(ctx context.Context, id, standby string, bundle []byte, is store.Custody) error {
	return n.onStandby(ctx, id, func(ctx context.Context, home *Home) error {
		return n.Machine.Receives(ctx, home.row, standby, bundle, is)
	})
}

// Holds is what the teller here has of a home that this node stands by for.
func (n *Node) Holds(ctx context.Context, id string) (is store.Custody, err error) {
	err = n.onStandby(ctx, id, func(ctx context.Context, home *Home) error {
		is, err = n.opens(ctx, home.row)
		return err
	})
	return is, err
}

// Opening is whether a home that this node stands by for is being opened, by what
// was begun of taking it over.
func (n *Node) Opening(id string) bool {
	home, err := n.home(id)
	if err != nil {
		return false
	}
	home.mu.Lock()
	defer home.mu.Unlock()
	return home.state == store.Standby && home.life != nil
}

// As is the state that the home is in here, or none where there is no such home. One that this
// node stands by for is removed from before the first of it is taken away.
func (n *Node) As(id string) store.State {
	home, err := n.home(id)
	if err != nil {
		return ""
	}
	return home.listed().State
}

// Claim opens a home that this node stands by for, in the place of that version
// of its claim and of no other, and answers once it is open: it is this node's by
// that. Where it does not open it is on standby as it was, unless its claim names
// this node by then. version is empty for one whose claim does.
func (n *Node) Claim(ctx context.Context, id, version string) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	if version != "" {
		// How it ended the last time was of another version.
		home.mu.Lock()
		home.notBefore = time.Time{}
		home.mu.Unlock()
	}
	return n.arrive(ctx, id, store.Standby, version)
}

// Settle takes away what is left of standing by for a home that is this node's now.
func (n *Node) Settle(id string) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	return n.Machine.Settles(home.row)
}
