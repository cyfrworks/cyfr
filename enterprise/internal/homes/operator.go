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
func (h *Home) put(ctx context.Context, from []store.State, do func() error) error {
	h.mu.Lock()
	for h.aside != nil {
		aside := h.aside
		h.mu.Unlock()
		select {
		case <-aside:
		case <-ctx.Done():
			return ctx.Err()
		}
		h.mu.Lock()
	}
	state := h.state
	if h.life != nil {
		state = store.Closed
	}
	if !slices.Contains(from, state) {
		defer h.mu.Unlock()
		return fmt.Errorf("the home is %s", h.state)
	}
	h.aside = make(chan struct{})
	h.arrange()
	h.mu.Unlock()
	defer func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		close(h.aside)
		h.aside = nil
		h.arrange()
	}()
	// How it ended is no matter here, but that it did, and is written down.
	if err := h.close(ctx, false); err != nil {
		h.mu.Lock()
		closed := h.life == nil
		h.mu.Unlock()
		if !closed {
			return err
		}
	}
	return do()
}

// move moves the home, which an operator has, for the event.
func (h *Home) move(event Event) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.to(event, h.written)
}

// SetupLink is a new link that sets the home up, and with it the one before
// is none any more. It is a credential: whoever has it is given it once, and
// nothing here keeps it or writes it down. The home is closed for that, and
// opens again as it is asked for.
func (n *Node) SetupLink(ctx context.Context, id string) (link string, err error) {
	home, err := n.home(id)
	if err != nil {
		return "", err
	}
	err = home.put(ctx, []store.State{store.Closed}, func() error {
		link, err = n.Machine.SetupLink(ctx, home.row)
		return err
	})
	return link, err
}

// Remove takes a home away with all there is of it. That it is removed is
// written down first, and its row goes last: one that was not taken away
// whole is removed by asking again.
func (n *Node) Remove(ctx context.Context, id string) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	home.mu.Lock()
	awake := home.life != nil
	home.mu.Unlock()
	if awake {
		return errors.New("the home is not closed")
	}
	err = home.put(ctx, []store.State{store.Closed, store.Removed}, func() error {
		home.mu.Lock()
		removed := home.state == store.Removed
		home.mu.Unlock()
		if !removed {
			if err := home.move(Deleted); err != nil {
				return err
			}
		}
		n.mu.Lock()
		if n.byHost[home.row.Host] == home {
			delete(n.byHost, home.row.Host)
		}
		n.mu.Unlock()
		if err := n.Machine.Unmake(ctx, home.row); err != nil {
			return fmt.Errorf("the home is removed, and not all of it is gone yet: %w", err)
		}
		return n.Rows.Remove(id)
	})
	if err != nil {
		return err
	}
	// What it had may be another's from now on.
	n.mu.Lock()
	defer n.mu.Unlock()
	delete(n.all, id)
	delete(n.given, home.row.UIDCyfrd)
	delete(n.given, home.row.UIDTeller)
	return nil
}

// Bar has the homes be closed and nobody open them before a restore of each
// is declared, and answers once they are. Without an id it is every home but
// those that are moving or removed. One that is barred is as it was.
func (n *Node) Bar(ctx context.Context, ids ...string) error {
	all, err := n.chosen(ids, store.Moving, store.Removed)
	if err != nil {
		return err
	}
	return each(all, func(home *Home) error {
		return home.put(ctx, []store.State{store.Closed, store.Barred}, func() error {
			home.mu.Lock()
			barred := home.state == store.Barred
			home.mu.Unlock()
			if barred {
				return nil
			}
			return home.move(RestoreBegun)
		})
	})
}

// Declared is a home whose restore was declared, and the restore's id.
type Declared struct{ Home, Restore string }

// Unbar declares the restore of each home that is barred, by its own word,
// and has it be opened again. Without an id it is every one there is. Those
// that were declared before one failed are answered too.
func (n *Node) Unbar(ctx context.Context, ids ...string) ([]Declared, error) {
	all, err := n.chosen(ids, store.Closed, store.Waking, store.Open, store.Draining, store.Moving, store.Removed)
	if err != nil {
		return nil, err
	}
	var declared []Declared
	for _, home := range all {
		err := home.put(ctx, []store.State{store.Barred}, func() error {
			restore, err := n.Machine.Declare(ctx, home.row)
			if err != nil {
				return err
			}
			if err := home.move(RestoreDeclared); err != nil {
				return err
			}
			declared = append(declared, Declared{home.row.ID, restore})
			return nil
		})
		if err != nil {
			return declared, fmt.Errorf("%s: %w", home.row.ID, err)
		}
	}
	return declared, nil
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
	// programs keep, or empty where it has no Locus.
	Home, Teller, Kept string
}

// Parts is what a snapshot of the node is made of. There is an answer only
// while nothing of it can change: once every home is barred, or for a node
// that serves nobody, once it has stopped.
func (n *Node) Parts(ctx context.Context) ([]Part, error) {
	all, err := n.chosen(nil, store.Removed)
	if err != nil {
		return nil, err
	}
	var parts []Part
	for _, home := range all {
		state := home.listed().State
		if state != store.Barred && state != store.Moving && !(n.Alone && state == store.Closed) {
			return nil, fmt.Errorf("the home %s is %s, and may change while it is copied", home.row.ID, state)
		}
		part, err := n.Machine.Part(ctx, home.row)
		if err != nil {
			return nil, err
		}
		parts = append(parts, part)
	}
	return parts, nil
}

// now is when a node began that found a home running, as a row has it.
func now() int64 { return time.Now().UnixMilli() }
