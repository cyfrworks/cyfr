// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"cmp"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"slices"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/places"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What other nodes ask of this one, and what its operator does.

// listens looks for homes that this node is to stand by for, now and then.
func (e *Standbys) listens() {
	last := ""
	for {
		why := ""
		if err := e.looks(); err != nil && e.ctx.Err() == nil {
			why = letters.Printed(err.Error())
		}
		if why != "" && why != last {
			e.Log.Warn("other nodes are not heard of", "why", why)
		}
		last = why
		select {
		case <-time.After(e.Looks):
		case <-e.ctx.Done():
			return
		}
	}
}

// looks looks at all that the nodes of the group say. What is of a standby that is
// under way here is for whoever is at that.
func (e *Standbys) looks() error {
	there, err := e.box.List(e.ctx)
	if err != nil {
		return err
	}
	rows, err := e.Rows.Standbys()
	if err != nil {
		return err
	}
	known := map[string]store.Stand{}
	for _, row := range rows {
		known[row.ID] = row
	}
	var failed error
	for id, said := range there {
		row, is := known[id]
		switch {
		case !is:
			err = e.begins(id, said)
		case row.State.Finished() && (row.Primary == e.self || row.Node == e.self):
			err = e.clears(row, said)
		default:
			err = nil
		}
		failed = errors.Join(failed, err)
	}
	return failed
}

// clears is of a standby that is over here, and of which something is there still:
// this node ended before it was taken away, or the other one has yet to hear of it,
// or somebody has put it there again. No standby begins by it.
func (e *Standbys) clears(row store.Stand, there []string) error {
	has := func(kind string) bool { return slices.Contains(there, kind) }
	if row.State == store.StandbyCleared {
		if row.Primary == e.self && !has(refused) {
			if has(dismiss) {
				return nil // The other node takes it away once it has heard.
			}
			return e.says(e.ctx, row, dismiss, said{})
		}
		if row.Node == e.self && !has(dismiss) {
			if has(refused) {
				return nil // That node does once it has heard why.
			}
			if has(appoint) {
				return e.refuses(row)
			}
		}
	}
	return e.box.Delete(e.ctx, row.ID, kinds...)
}

// begins is of a standby that this node knows nothing of: it is to stand by for a
// home, or another node of the group is.
func (e *Standbys) begins(id string, there []string) error {
	if e.box.Elsewhere(id) {
		return nil
	}
	if slices.Contains(there, dismiss) {
		// Nothing was made here by it, and nothing will be: that it is over is written
		// down before it is taken away, since what asks for it may come later.
		body := new(said)
		from, err := e.box.Hear(e.ctx, id, dismiss, body)
		if err != nil || from == "" {
			return err
		}
		row := store.Stand{ID: id, Home: body.Home, Host: body.Host, Primary: from, Node: e.self, State: store.StandbyCleared, Started: time.Now().UnixMilli()}
		if err := e.Rows.AddStand(row); err != nil {
			return err
		}
		return e.box.Delete(e.ctx, id, kinds...)
	}
	if !slices.Contains(there, appoint) || slices.Contains(there, refused) {
		return nil
	}
	asked := new(said)
	from, err := e.box.Hear(e.ctx, id, appoint, asked)
	if err != nil || from == "" {
		return err
	}
	key, err := e.Rows.Trusted(from)
	if errors.Is(err, store.ErrUntrusted) {
		return nil // Not any more, since it was read: it is heard no more either.
	}
	if err != nil {
		return err
	}
	row := store.Stand{ID: id, Home: asked.Home, Host: asked.Host, Primary: from, Node: e.self, State: store.StandbyStanding, Started: time.Now().UnixMilli()}
	// The home's claim says so first, by the node that has the home. What asks for
	// it and is not of that is old, or not true.
	claim, _, err := e.Group.Claim(e.ctx, row.Home)
	if err != nil {
		return err
	}
	if e.named(row, claim) != nil {
		e.box.Doubt(id, appoint)
		return nil
	}
	// Another one may be over where the home is, and not here yet. It is asked again.
	if err := e.Rows.Alone(row.Home); err != nil {
		return err
	}
	// What is kept here of the home may be by the word of one that had it before.
	shown, err := e.Book.Handovers(e.ctx, row.Home)
	if err != nil && !errors.Is(err, places.ErrNoPage) {
		return err
	}
	err = e.Homes.Expect(e.ctx, homes.Leaving{ID: row.Home, Host: row.Host, Bytes: asked.Bytes}, store.Standby, func(home store.Home, kept bool) error {
		return e.Rows.StandBy(home, kept, shown, row, key)
	})
	if no := new(homes.Declined); errors.As(err, &no) {
		return e.declines(row, no)
	}
	if errors.Is(err, store.ErrUntrusted) {
		return nil
	}
	if err != nil {
		return err
	}
	e.Log.Info("this node stands by for a home of another", "standby", id, "home", row.Home, "primary", from)
	e.goes(row)
	return nil
}

func (e *Standbys) declines(row store.Stand, why error) error {
	e.Log.Warn("this node does not stand by for a home of another", "standby", row.ID, "home", row.Home, "primary", row.Primary, "why", why)
	// It is written down first, and by that for good: the other node may hear of it
	// whenever. What it is told is told again (clears) until it has heard.
	row.State = store.StandbyCleared
	e.mu.Lock()
	e.lately[row.ID] = letters.Printed(why.Error())
	e.mu.Unlock()
	if err := e.Rows.AddStand(row); err != nil {
		e.mu.Lock()
		delete(e.lately, row.ID)
		e.mu.Unlock()
		return err
	}
	return e.refuses(row)
}

// before is why a node does not stand by where that is not known any more.
const before = "it was so before that node was started last: why is in its log"

// refuses tells the other node that this one does not stand by, and why.
func (e *Standbys) refuses(row store.Stand) error {
	e.mu.Lock()
	why := e.lately[row.ID]
	e.mu.Unlock()
	if why == "" {
		why = before
	}
	return e.says(e.ctx, row, refused, said{Why: why})
}

// ErrNone is of a home that no node stands by for, as far as this one knows.
var ErrNone = errors.New("no node stands by for the home, and this one does not: `cyfr-hostd standby list` says which do")

// of is the standby of the home that is under way.
func (e *Standbys) of(home string) (*under, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, t := range e.under {
		if t.Home == home {
			return t, nil
		}
	}
	return nil, ErrNone
}

// settlesWithin is how long an operator waits for the home's claim to say what they
// asked for, which goes on by itself after.
const settlesWithin = 30 * time.Second

// waits answers once the standby is as it is to be, or with why it is not yet.
func (e *Standbys) waits(ctx context.Context, t *under, is func(store.Stand) bool) error {
	ctx, done := context.WithTimeout(ctx, settlesWithin)
	defer done()
	for {
		e.mu.Lock()
		row, why := t.Stand, t.why
		e.mu.Unlock()
		if is(row) {
			return nil
		}
		if why != "" {
			return fmt.Errorf("it is written down, and goes on by itself: `cyfr-hostd standby list` says how far it is. For now it waits: %s", why)
		}
		select {
		case <-time.After(min(e.Looks, 20*time.Millisecond)):
		case <-ctx.Done():
			return errors.New("it is written down, and goes on by itself: `cyfr-hostd standby list` says how far it is")
		}
	}
}

// Appoint has another node stand by for a home of this one's from now on, and
// answers once the home's claim says so. The home is closed for that.
func (e *Standbys) Appoint(ctx context.Context, home, node string) error {
	if node == e.self {
		return errors.New("that is this node itself, which has the home")
	}
	key, err := e.Rows.Trusted(node)
	if err != nil {
		return fmt.Errorf("the node %s: %w", node, err)
	}
	if err := e.Group.Ready(ctx); err != nil {
		return err
	}
	is, err := e.Homes.Shares(home)
	if err != nil {
		return err
	}
	claim, _, err := e.Group.Claim(ctx, home)
	if err != nil {
		return err
	}
	if claim == nil || claim.Owner != e.self || claim.Retired || claim.OfferedTo != "" {
		return replica.ErrElsewhere
	}
	if e.ctx.Err() != nil {
		return errors.New("the node is stopping")
	}
	var random [16]byte
	_, _ = rand.Read(random[:]) // It never fails.
	row := store.Stand{ID: hex.EncodeToString(random[:]), Home: is.ID, Host: is.Host, Primary: e.self, Node: node, State: store.StandbyNaming, Started: time.Now().UnixMilli()}
	if err := e.Rows.Appoint(row, key); err != nil {
		return err
	}
	e.goes(row)
	t, err := e.of(home)
	if err != nil {
		return err
	}
	return e.waits(ctx, t, func(row store.Stand) bool { return row.State != store.StandbyNaming })
}

// Clear has no node stand by for a home of this one's any more, and answers once the
// home's claim says so. On the node that stands by it has that not be so any more: what
// was made there of the home is deleted, and the other node is told. What the home's
// programs keep there stays.
func (e *Standbys) Clear(ctx context.Context, home string) error {
	t, err := e.of(home)
	if err != nil {
		return err
	}
	done, err := e.takes(ctx, t)
	if err != nil {
		return err
	}
	row := e.row(t)
	if row.State.Finished() {
		done()
		return ErrNone
	}
	if row.Primary == e.self {
		row.State = store.StandbyClearing
		err := e.is(t, row)
		done()
		if err != nil {
			return err
		}
		e.stir(t)
		return e.waits(ctx, t, func(row store.Stand) bool { return row.State.Finished() })
	}
	defer done()
	if err := e.leavable(ctx, row); err != nil {
		return err
	}
	if err := e.leaves(ctx, t, row, "that node's operator has it stand by no more"); err != nil {
		if e.row(t).State == store.StandbyLeaving {
			err = fmt.Errorf("it is written down. What is left goes by itself, or as this is typed again while a restore is under way: %w", err)
		}
		return err
	}
	if err := e.refuses(e.row(t)); err != nil {
		e.Log.Warn("the other node is told later that this one does not stand by", "standby", row.ID, "why", err)
	}
	return nil
}

// leavable fails where the home may be this node's, which stands by for it.
func (e *Standbys) leavable(ctx context.Context, row store.Stand) error {
	claim, version, err := e.Group.Claim(ctx, row.Home)
	if err != nil {
		return fmt.Errorf("whose the home is by now is not known: %w", err)
	}
	switch {
	case claim != nil && claim.Owner == e.self && row.State == store.StandbyTaking:
		return errors.New("the home is this node's by its claim, which took it over, and opens here")
	case claim != nil && claim.Owner == e.self:
		return errForged
	case claim != nil && claim.OfferedTo == e.self:
		return errors.New("the home is handed to this node by its claim, and what is here of it is not taken away")
	case row.State == store.StandbyTaking && version == row.Pinned:
		return errors.New("this node began to take the home over, and may have it at any time while the home's claim stands as it did then: `cyfr-hostd standby takeover` goes on with that")
	}
	return nil
}

// Clears is Clear on a node where no standby goes on, since hostd.db was put back and homes are
// held yet: one whose files are lost can be declared no more, and is not removed while a node
// stands by for it. Whose the home is by now is the claim's to say, as ever: where the other
// node took it over since the backup it is signed over to that one, and the standby is over by
// that.
func Clears(ctx context.Context, config Config, home string) error {
	e := still(config)
	defer e.end()
	rows, err := e.Rows.Standbys()
	if err != nil {
		return err
	}
	i := slices.IndexFunc(rows, func(row store.Stand) bool { return row.Home == home && !row.State.Finished() && e.own(row) })
	if i < 0 {
		return ErrNone
	}
	t := of(rows[i])
	e.under[t.ID] = t
	if t.Primary != e.self {
		return e.Clear(ctx, home)
	}
	stop := context.AfterFunc(ctx, e.end)
	defer stop()
	next := rows[i]
	next.State = store.StandbyClearing
	if err := e.is(t, next); err != nil {
		return err
	}
	if err := e.once(t); err != nil {
		return fmt.Errorf("it is written down, and done once this is typed again: %w", err)
	}
	return nil
}

// TakeOver has the home be this node's, which stands by for it, and answers once it
// is open here. Where not all that has to be so for it is, nothing is done.
func (e *Standbys) TakeOver(ctx context.Context, home string) error {
	t, err := e.of(home)
	if err != nil {
		return err
	}
	if row := e.row(t); row.Primary == e.self {
		return fmt.Errorf("the home is this node's: the node %s stands by for it, and it is taken over there", row.Node)
	}
	done, err := e.takes(ctx, t)
	if err != nil {
		return err
	}
	defer done()
	row := e.row(t)
	switch row.State {
	case store.StandbyTaken, store.StandbyCleared:
		return ErrNone
	case store.StandbyLeaving:
		return errors.New("this node stands by for the home no more, and takes away what it made for it: `cyfr-hostd standby list` says how far it is")
	case store.StandbyTaking:
		// It was begun before. Where the home is this node's by that, or opens still,
		// that goes on. Else it is as if it had not been, but for what it wrote.
		claim, _, err := e.Group.Claim(ctx, home)
		if err != nil {
			return fmt.Errorf("the home is not taken over: whose it is by now is not known: %w", err)
		}
		if own, err := went(claim, e.self, row.Covers); err != nil {
			return err
		} else if own || e.Homes.Opening(home) {
			return e.opens(ctx, t, row, "")
		}
	}
	row, version, err := e.needs(ctx, t, row)
	if err != nil {
		return fmt.Errorf("the home is not taken over: %w", err)
	}
	// It is on the disk that this node may have the home from here on, before anything
	// is written that has it be so: by nothing else is the home opened here.
	row.State, row.Pinned = store.StandbyTaking, version
	if err := e.is(t, row); err != nil {
		return err
	}
	e.Log.Warn("a home is taken over from the node that has it", "standby", row.ID, "home", row.Home, "primary", row.Primary)
	e.shuts(t, "")
	if err := e.opens(ctx, t, row, version); err != nil {
		if e.ctx.Err() == nil {
			e.shuts(t, letters.Printed(err.Error()))
		}
		return err
	}
	return nil
}

// Listed is a standby as its operator is told of it.
type Listed struct {
	store.Stand
	// Stood is how long the home's claim has stood unchanged, on the node that stands
	// by, or 0 where it is not known.
	Stood time.Duration
	// Why is what it waits for, or why it is over, if that is known.
	Why string
}

// List is every standby there is and was, the oldest first.
func (e *Standbys) List() ([]Listed, error) {
	all, err := List(e.Rows)
	if err != nil {
		return nil, err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	for i, one := range all {
		// By the state that was read, which may be another by now.
		if t := e.under[one.ID]; t != nil {
			all[i].Stood, all[i].Why = t.watch.stood(), cmp.Or(t.why, t.shut)
		} else if one.State.Finished() {
			all[i].Why = e.lately[one.ID]
		}
	}
	return all, nil
}

// List is the same where no cyfr-hostd serves, and nobody knows why.
func List(rows interface {
	Standbys() ([]store.Stand, error)
}) ([]Listed, error) {
	all, err := rows.Standbys()
	listed := make([]Listed, len(all))
	for i, row := range all {
		listed[i].Stand = row
	}
	return listed, err
}
