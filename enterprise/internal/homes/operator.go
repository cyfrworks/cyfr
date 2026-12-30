// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"slices"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What an operator does with a home that nobody may be in meanwhile.

// Listed is what an operator is told of a home, and all there is to tell.
type Listed struct {
	ID, Host string
	State    store.State
	// Reported is a home that stays shut until its operator opens it.
	Reported bool
	// NextWake is when it is due next, in Unix milliseconds, if it is.
	NextWake *int64
	// Bytes are what its folders have on the disk.
	Bytes int64
}

// List is every home there is, by its name.
func (n *Node) List() ([]Listed, error) {
	n.mu.RLock()
	all := make([]*Home, 0, len(n.all))
	for _, home := range n.all {
		all = append(all, home)
	}
	n.mu.RUnlock()
	listed := make([]Listed, len(all))
	for i, home := range all {
		bytes, err := n.Machine.Usage(home.row)
		if err != nil {
			return nil, err
		}
		listed[i] = home.listed()
		listed[i].Bytes = bytes
	}
	slices.SortFunc(listed, func(a, b Listed) int { return cmp.Compare(a.Host, b.Host) })
	return listed, nil
}

func (h *Home) listed() Listed {
	h.mu.Lock()
	defer h.mu.Unlock()
	one := Listed{ID: h.row.ID, Host: h.row.Host, State: h.state, Reported: h.reported}
	if h.due.Valid {
		due := h.due.V
		one.NextWake = &due
	}
	return one
}

// put has nobody open the home, and does something with it then. from are
// the states it may be in, and in another it is left as it is. Where that may
// be closed, one that is awake is drained for it, as close does.
func (h *Home) put(ctx context.Context, from []store.State, do func(context.Context) error) error {
	ctx, done, err := h.node.works(ctx)
	if err != nil {
		return err
	}
	defer done()
	h.mu.Lock()
	for h.aside != nil {
		aside := h.aside
		h.mu.Unlock()
		select {
		case <-aside:
		case <-ctx.Done():
			return context.Cause(ctx)
		}
		h.mu.Lock()
	}
	state := h.state
	if h.life != nil && state != store.Moving && state != store.Standby {
		state = store.Closed
	}
	if !slices.Contains(from, state) {
		defer h.mu.Unlock()
		switch h.state {
		case store.Barred:
			return errBarred
		case store.Moving:
			return errMoving
		case store.Standby:
			return errStandby
		}
		return fmt.Errorf("the home is %s", h.state)
	}
	h.aside = make(chan struct{})
	h.mu.Unlock()
	defer h.back()
	// How it ended is no matter here, but that it did, and is written down.
	if err := h.close(ctx, false); err != nil {
		h.mu.Lock()
		closed := h.life == nil
		h.mu.Unlock()
		if !closed {
			return err
		}
	}
	return do(ctx)
}

// back has the home be anybody's again that somebody had aside, and may have
// changed.
func (h *Home) back() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.frees()
	h.stir()
}

// frees is back of a home that is as it was. It is called with mu.
func (h *Home) frees() {
	close(h.aside)
	h.aside = nil
	h.arrange()
}

// move moves the home, which somebody has aside, for the event, once written
// has that on the disk.
func (h *Home) move(event Event, written func(store.State) error) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.to(event, written)
}

// declare has the home be closed again, whose restore is declared, and known
// as one that is to open once before anything is made in it.
func (h *Home) declare() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := h.to(RestoreDeclared, func(store.State) error { return h.node.Rows.Declared(h.row.ID) }); err != nil {
		return err
	}
	h.declared = true
	return nil
}

// errDeclared is of a home that is to open once before a link is made for it,
// where no node serves it that could open it.
var errDeclared = errors.New("a restore of the home is declared, and takes away what is made before the home has opened once: start cyfr-hostd first, and ask again")

// SetupLink is a new link that sets the home up, and with it the one before
// is none any more. It is a credential: whoever has it is given it once, and
// nothing here keeps it or writes it down. The home is closed for that, and
// opens again as it is asked for. One whose restore is declared is opened
// first, which runs the restore: a link made before that it would take away.
func (n *Node) SetupLink(ctx context.Context, id string) (link string, err error) {
	home, err := n.home(id)
	if err != nil {
		return "", err
	}
	for range 2 {
		var declared bool
		err = home.put(ctx, []store.State{store.Closed}, func(ctx context.Context) error {
			home.mu.Lock()
			declared = home.declared
			home.mu.Unlock()
			if declared {
				return nil
			}
			link, err = n.Machine.SetupLink(ctx, home.told())
			return err
		})
		if err != nil || !declared {
			return link, err
		}
		if n.Alone {
			return "", errDeclared
		}
		if err := home.open(ctx); err != nil {
			return "", fmt.Errorf("a restore of the home is declared, and the home did not open to run it: %w", err)
		}
	}
	return "", errors.New("a restore of the home is declared again, and no link is made before it has opened once more")
}

// errNotCopied is of a home that is opened by nobody here, and is not kept in
// object storage before it is.
var errNotCopied = errors.New("no cyfr-hostd serves the homes, and a home is copied while it is open: start cyfr-hostd first, and ask again")

// Replicate has the home be kept in the group's object storage as well, and
// answers once a whole copy of it is there: from then on another node could
// have it. It is closed for that, claimed there as it opens, and is copied while
// it is at work, however long that takes.
//
// Where it does not open and was not claimed either, it is as it was. Asked
// again it waits for the copy.
func (n *Node) Replicate(ctx context.Context, id string) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	if n.Alone {
		return errNotCopied
	}
	// It is asked first whether any home can be kept there, while nothing of
	// this one is changed.
	stored, err := n.Machine.Stored(ctx, home.row)
	if err != nil {
		return err
	}
	is := home.told().Replicated
	if !is {
		if stored.Claimed {
			return errors.New("the object storage has a claim of this home, and this node's home is not kept there: it is of another history")
		}
		if err := home.replicate(ctx, true); err != nil {
			return err
		}
	}
	// It is not closed for being quiet while it is waited for.
	visit, err := home.reopen(ctx)
	if err != nil {
		// One that was kept there before is, whatever became of its claim. And
		// whoever asked may be gone, which leaves this to be seen to all the same.
		if !is {
			undoing, done := context.WithTimeout(context.WithoutCancel(ctx), undoneWithin)
			defer done()
			err = errors.Join(err, home.replicate(undoing, false))
		}
		return fmt.Errorf("the home did not open: %w", err)
	}
	defer visit.Leave()
	return home.copied(ctx, visit)
}

// copied answers once a whole copy of the home is in object storage, which it
// makes while visit has it be open.
func (h *Home) copied(ctx context.Context, visit Visit) error {
	for {
		// What fails once may not the next time.
		if stored, err := h.node.Machine.Stored(ctx, h.row); err == nil && stored.Copied {
			return nil
		}
		select {
		case <-time.After(copiedAgain):
		case <-visit.Over:
			return errors.New("the home is kept in object storage from now on, and closed before all of it was there: it goes on as it opens next")
		case <-ctx.Done():
			return fmt.Errorf("the home is kept in object storage from now on, and not all of it is there yet: %w", context.Cause(ctx))
		}
	}
}

// copiedAgain is how long after the home's copy was not there it is asked for
// again.
const copiedAgain = 200 * time.Millisecond

// undoneWithin is how long a home that is not to be kept there after all has to
// be as it was: it may have to end first, which it began to open for.
const undoneWithin = time.Minute

// replicate has the home be kept in object storage as well from its next
// opening on, or not be, unless it is claimed there by now. That is asked while
// nobody can claim it.
func (h *Home) replicate(ctx context.Context, is bool) error {
	return h.put(ctx, []store.State{store.Closed}, func(ctx context.Context) error {
		if !is {
			if stored, err := h.node.Machine.Stored(ctx, h.row); err != nil || stored.Claimed {
				return err
			}
		}
		if err := h.node.Rows.Replicate(h.row.ID, is); err != nil {
			return err
		}
		h.mu.Lock()
		defer h.mu.Unlock()
		h.replicated = is
		return nil
	})
}

// Remove takes a home away with all there is of it, and closes one that is
// awake for that. That it is removed is written down first, and its row goes
// last: one that was not taken away whole is removed by asking again. One that is
// in a transfer is not removed: what there is of it is on its way.
func (n *Node) Remove(ctx context.Context, id string) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	return home.put(ctx, []store.State{store.Closed, store.Removed}, func(ctx context.Context) error {
		home.mu.Lock()
		removed, leased := home.state == store.Removed, time.Until(home.leased.over)
		home.mu.Unlock()
		if leased > 0 {
			return fmt.Errorf("the home did not end well, and its lease may stand for another %s", leased.Round(time.Second)+time.Second)
		}
		if !removed {
			if err := home.move(Deleted, func(store.State) error { return n.Rows.Delete(id) }); err != nil {
				return err
			}
		}
		n.unnames(home)
		// While all of the home is here still: what another node keeps of it is found by
		// that, and whoever has it be removed is told which does not let go of it.
		if err := n.Machine.Recall(ctx, home.told()); err != nil {
			return partly(err)
		}
		return n.takesAway(ctx, home, home.told())
	})
}

// unnames has the name of the home lead nowhere.
func (n *Node) unnames(home *Home) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.byHost[home.row.Host] == home {
		delete(n.byHost, home.row.Host)
	}
}

// partly is of a home that is removed, and of which something is left.
func partly(why error) error {
	return fmt.Errorf("the home is removed, and not all of it is gone yet: %w", why)
}

// takesAway has the name of a home that is removed lead nowhere, and takes away
// all there is of the home as row has it.
func (n *Node) takesAway(ctx context.Context, home *Home, row store.Home) error {
	n.unnames(home)
	if err := n.discard(ctx, home, row); err != nil {
		return partly(err)
	}
	return nil
}

// Bar has the homes be closed and nobody open them before a restore of each
// is declared, and answers once they are. Without an id it is every home but
// those that are moving, on standby or removed, and a restore of them all is under way
// from then on: whichever rows are put back, each home of theirs is held too. One that
// is barred is as it was. held are those of them that are barred then, by their ids:
// each is by itself, so some may be where another failed.
func (n *Node) Bar(ctx context.Context, ids ...string) (held []string, err error) {
	if len(ids) == 0 {
		// Nobody makes a home, and none ends the restore, before all are held.
		done, err := n.makes(ctx)
		if err != nil {
			return nil, err
		}
		defer done()
		if err := n.Rows.BeginRestore(); err != nil {
			return nil, err
		}
	}
	all, err := n.chosen(ids, store.Moving, store.Standby, store.Removed)
	if err != nil {
		return nil, err
	}
	err = each(all, func(home *Home) error {
		return home.put(ctx, []store.State{store.Closed, store.Barred}, func(context.Context) error {
			home.mu.Lock()
			barred := home.state == store.Barred
			home.mu.Unlock()
			if barred {
				return nil
			}
			return home.move(RestoreBegun, home.written)
		})
	})
	for _, home := range all {
		if home.listed().State == store.Barred {
			held = append(held, home.row.ID)
		}
	}
	return held, err
}

// Declared is a home whose restore was declared, and the restore's id.
type Declared struct{ Home, Restore string }

// Unbar declares the restore of each home that is barred, by its own word,
// and has it be opened again. Without an id it is every one there is, and
// where there are homes and none is barred that is an error: whoever restored
// them would take it that all is declared. Those that were declared before one
// failed are answered too, and with every one there is also skipped: the ids of
// the homes that were not barred. A restore of them all is over once none is barred.
func (n *Node) Unbar(ctx context.Context, ids ...string) (declared []Declared, skipped []string, err error) {
	all, err := n.chosen(ids, store.Removed)
	if err != nil {
		return nil, nil, err
	}
	if len(ids) == 0 {
		there := len(all)
		all = slices.DeleteFunc(all, func(home *Home) bool {
			held := home.listed().State == store.Barred
			if !held {
				skipped = append(skipped, home.row.ID)
			}
			return !held
		})
		if there > 0 && len(all) == 0 && !n.Rows.Restoring() {
			return nil, skipped, errors.New("no home is held for a restore, and none was declared: `cyfr-hostd node bar` holds them")
		}
	}
	for _, home := range all {
		err := home.put(ctx, []store.State{store.Barred}, func(ctx context.Context) error {
			restore, err := n.Machine.Declare(ctx, home.told())
			if err != nil {
				return err
			}
			if err := home.declare(); err != nil {
				return err
			}
			declared = append(declared, Declared{home.row.ID, restore})
			return nil
		})
		if err != nil {
			return declared, skipped, fmt.Errorf("%s: %w", home.row.ID, err)
		}
	}
	if err := n.restored(ctx); err != nil {
		return declared, skipped, fmt.Errorf("the restore of this machine is not over yet: %w", err)
	}
	return declared, skipped, nil
}

// restored has a restore of all homes be over, if one is under way and holds none.
func (n *Node) restored(ctx context.Context) error {
	done, err := n.makes(ctx)
	if err != nil {
		return err
	}
	defer done()
	if in, _ := n.States(); !n.Rows.Restoring() || in[store.Barred] > 0 {
		return nil
	}
	return n.Rows.EndRestore()
}

// chosen are the homes of these ids, or without any all but those in one of
// the states, by their id.
func (n *Node) chosen(ids []string, but ...store.State) (all []*Home, err error) {
	for _, id := range ids {
		home, err := n.home(id)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", id, err)
		}
		all = append(all, home)
	}
	if len(ids) == 0 {
		n.mu.RLock()
		for _, home := range n.all {
			if !slices.Contains(but, home.listed().State) {
				all = append(all, home)
			}
		}
		n.mu.RUnlock()
	}
	slices.SortFunc(all, func(a, b *Home) int { return cmp.Compare(a.row.ID, b.row.ID) })
	return slices.Compact(all), nil
}

// Part is where on the machine there is something of a home's that a
// snapshot has to have whole.
type Part struct {
	ID, Host string
	// Home and Teller are its folders. Kept is the folder of what its
	// programs keep, or empty where they keep nothing.
	Home, Teller, Kept string
}

// Parts is what a snapshot of the node is made of. There is an answer only
// while nothing of it can change, the rows among it: of a node that serves
// nobody.
func (n *Node) Parts(ctx context.Context) ([]Part, error) {
	if !n.Alone {
		return nil, errors.New("a cyfr-hostd serves the homes, and what a snapshot is made of may change: `cyfr-hostd node stop` ends it")
	}
	ctx, done, err := n.works(ctx)
	if err != nil {
		return nil, err
	}
	defer done()
	all, err := n.chosen(nil, store.Removed)
	if err != nil {
		return nil, err
	}
	var parts []Part
	for _, home := range all {
		part, err := n.Machine.Part(ctx, home.row)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", home.row.ID, err)
		}
		parts = append(parts, part)
	}
	return parts, nil
}
