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
//
// The rows are read first: what is there of one that was over by then is what there is to
// clear. Of one that ends in between, what was there before is no word of that, and would have
// the other node be told again once all of it is taken away.
func (e *Standbys) looks() error {
	rows, err := e.Rows.Standbys()
	if err != nil {
		return err
	}
	there, err := e.box.List(e.ctx)
	if err != nil {
		return err
	}
	known := map[string]store.Stand{}
	for _, row := range rows {
		known[row.ID] = row
	}
	e.mu.Lock()
	for id := range e.yet {
		if there[id] == nil {
			delete(e.yet, id) // It is all gone at the other node.
		}
	}
	e.mu.Unlock()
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
		if row.Primary == e.self && has(dismiss) {
			// The other node takes it away once nothing is left there that it is of.
			return e.reads(row, there)
		}
		if row.Primary == e.self && !has(refused) {
			if asks, err := e.unended(row, there); err != nil || !asks {
				return err
			}
			// Of a home that is this node's no more there is nothing to say but that.
			opening, err := e.keyed(e.ctx, row)
			if err != nil {
				return errors.Join(err, e.reads(row, there))
			}
			return e.says(e.ctx, row, dismiss, said{Generation: opening})
		}
		if as := e.Homes.As(row.Home); row.Node == e.self && has(dismiss) && (as == store.Barred || as == store.Moving) {
			return e.retains(e.ctx, row) // Also while the home's own node is asked for it.
		}
		if row.Node == e.self && !has(dismiss) {
			if has(refused) {
				return nil // That node does once it has heard why.
			}
			if has(appoint) {
				// This node may have taken it all away since, as it heard that it is over.
				if asks, err := e.unended(row, there); err != nil || !asks {
					return err
				}
				return e.refuses(e.ctx, row)
			}
		}
	}
	return e.box.Delete(e.ctx, row.ID, kinds...)
}

// unended is whether something of what was listed asks still, and nobody has said that it is over. A
// list is of no one moment, and may have some of what is taken away meanwhile. But that it is over is
// taken away last (kinds): where it is not there, and another is that is looked at after, it was not said.
func (e *Standbys) unended(row store.Stand, there []string) (bool, error) {
	if over, err := e.box.Kept.Read(e.ctx, row.ID, dismiss); err != nil || over != nil {
		return false, err
	}
	for _, kind := range there {
		if text, err := e.box.Kept.Read(e.ctx, row.ID, kind); err != nil || text != nil {
			return err == nil, err
		}
	}
	return false, nil
}

// reads has it be known what the other node has yet of a home that it stands by for no more, by what
// is there of the standby. One that is trusted here no more is no node of this one's: it is said of that
// as the standby is cleared, and not for ever, as of a machine that is gone for good.
func (e *Standbys) reads(row store.Stand, there []string) error {
	yet := ""
	_, err := e.Rows.Trusted(row.Node)
	if err == nil {
		yet, err = e.left(e.ctx, row, there)
	}
	if err != nil && !errors.Is(err, store.ErrUntrusted) {
		return err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	e.yet[row.ID] = yet
	return nil
}

// left is what the operator of the home's own node is told of what the other node has yet of the home,
// which stands by for it no more, and what is to be typed there. As long as anything is there of the
// standby that node has not done with it: it takes that away last.
func (e *Standbys) left(ctx context.Context, row store.Stand, there []string) (string, error) {
	if !slices.Contains(there, dismiss) {
		return fmt.Sprintf("the node %s is not told yet that it stands by no more, and has its copy still, what opens the home too: whether that is here is not known, since the home's teller could not be asked. It is asked again, and that node told, by itself", row.Node), nil
	}
	yet := fmt.Sprintf("the node %s has not deleted its copy yet, which may have what opens the home. It does so by itself once it hears of this, if it can. ", row.Node)
	if _, err := e.Rows.Trusted(row.Node); errors.Is(err, store.ErrUntrusted) {
		return fmt.Sprintf("the node %s is not trusted here, and nothing more is heard here of its copy, which may have what opens the home. It goes by itself once that machine is back, and has heard that this node has the home. Where it does not, `cyfr-hostd standby list`, typed there, says why, and what ends that", row.Node), nil
	} else if err != nil {
		return "", err
	}
	no, err := e.hears(ctx, row, refused)
	if err != nil {
		return "", err
	}
	if no == nil {
		return yet + "Where it is there and this stays so, `cyfr-hostd standby list`, typed there, says what it waits for", nil
	}
	return fmt.Sprintf("the node %s has not deleted its copy. That node says: %s", row.Node, letters.Printed(no.Why)), nil
}

// gone waits until the other node has nothing more of a home that it stands by for no more, and is
// what it has yet where that takes longer than its operator waits. One that is not trusted here is not
// waited for: it is not heard, and is no node of this one's any more.
func (e *Standbys) gone(ctx context.Context, row store.Stand) string {
	until, ends := time.Now().Add(e.Answers), ". `cyfr-hostd standby list` says so here until it has, or until `cyfr-hostd node untrust` of that machine, as where it is gone for good"
	if _, err := e.Rows.Trusted(row.Node); errors.Is(err, store.ErrUntrusted) {
		until, ends = time.Now(), "" // Nor does the list say anything of it (reads).
	}
	for {
		there, err := e.box.List(ctx)
		yet := ""
		if err == nil {
			if there[row.ID] == nil {
				return ""
			}
			yet, err = e.left(ctx, row, there[row.ID])
		}
		if err != nil {
			yet = fmt.Sprintf("whether the node %s has deleted its copy is not known: %s", row.Node, letters.Printed(err.Error()))
		}
		wait := time.After(min(e.Looks, time.Second))
		if !time.Now().Before(until) {
			return yet + ends
		}
		select {
		case <-wait:
		case <-ctx.Done():
			return yet
		case <-e.ctx.Done():
			return yet
		}
	}
}

// retains has the home's own node be told that what opens the home stays here, which its operator has
// be barred. That is so until they have it removed: then nothing is left here (clears).
func (e *Standbys) retains(ctx context.Context, row store.Stand) error {
	e.mu.Lock()
	told := e.kept[row.ID]
	e.mu.Unlock()
	if told {
		return nil
	}
	if err := e.says(ctx, row, refused, said{Why: fmt.Sprintf("the home is barred there, and nothing of it is deleted. `cyfr-hostd home remove %s`, typed there, takes it away", row.Home)}); err != nil {
		return err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	e.kept[row.ID] = true
	return nil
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
	// Another one may be over where the home is, and not here yet, and so may a transfer of
	// the home to this node. It is asked again.
	if err := errors.Join(e.Rows.Alone(row.Home), e.Rows.Stays(row.Home)); err != nil {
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
	return e.refuses(e.ctx, row)
}

// before is why a node does not stand by where that is not known any more.
const before = "it was so before that node was started last: why is in its log"

// refuses tells the other node that this one does not stand by, and why.
func (e *Standbys) refuses(ctx context.Context, row store.Stand) error {
	e.mu.Lock()
	why := e.lately[row.ID]
	e.mu.Unlock()
	if why == "" {
		why = before
	}
	return e.says(ctx, row, refused, said{Why: why})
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

// answersWithin is how long the home's own node has to say that it has the home: three times as long
// as a node takes to look.
const answersWithin = 15 * time.Second

// Clear has no node stand by for a home of this one's any more, and answers once the
// home's claim says so. On the node that stands by it has that not be so any more: what
// was made there of the home is deleted once the home's own node says that it has the home, and that
// one is told. What the home's programs keep there stays. Where it does not say so all of it stays,
// and the home is barred. told is what stays, on whichever of the two, and what ends that.
func (e *Standbys) Clear(ctx context.Context, home string) (told string, err error) {
	t, err := e.of(home)
	if err != nil {
		return "", err
	}
	done, err := e.takes(ctx, t)
	if err != nil {
		return "", err
	}
	row := e.row(t)
	if row.State.Finished() {
		done()
		return "", ErrNone
	}
	if row.Restored != 0 {
		told, err := e.answered(ctx, t, e.settles(ctx, t, row, true))
		if now := e.row(t); err != nil || now.State.Finished() {
			done()
			if err == nil && now.Primary == e.self && now.State == store.StandbyCleared {
				told = e.gone(ctx, now)
			}
			return told, err
		}
		row = e.row(t)
	}
	if row.Primary == e.self {
		row.State = store.StandbyClearing
		err := e.is(t, row)
		done()
		if err != nil {
			return "", err
		}
		e.stir(t)
		if err := e.waits(ctx, t, func(row store.Stand) bool { return row.State.Finished() }); err != nil {
			return "", err
		}
		if row = e.row(t); row.State != store.StandbyCleared {
			return "", nil
		}
		return e.gone(ctx, row), nil
	}
	defer done()
	return e.answered(ctx, t, e.leaves(ctx, t, row, byOperator))
}

const byOperator = "that node's operator has it stand by no more"

// answered waits for what err has a standby that is left wait for: the word of the home's own node
// that it has the home. Without it all that is here stays.
func (e *Standbys) answered(ctx context.Context, t *under, err error) (told string, _ error) {
	for until := time.Now().Add(e.Answers); ; {
		why := new(homes.Unanswered)
		if !errors.As(err, &why) {
			return "", err
		}
		if why.Final || time.Now().After(until) {
			return e.stays(ctx, t, e.row(t), why)
		}
		select {
		case <-time.After(min(e.Looks, time.Second)):
		case <-ctx.Done():
			return "", err
		case <-e.ctx.Done():
			return "", err
		}
		err = e.leaves(ctx, t, e.row(t), byOperator)
	}
}

// leavable fails where the home may be this node's, which stands by for it.
func (e *Standbys) leavable(ctx context.Context, row store.Stand) error {
	claim, version, err := e.Group.Claim(ctx, row.Home)
	if err != nil {
		return fmt.Errorf("whose the home is by now is not known: %w", err)
	}
	switch {
	case claim != nil && claim.Retired:
		// The home is removed, whoever had it, and nobody opens it any more.
	case claim != nil && claim.Owner == e.self && row.State == store.StandbyTaking:
		return errors.New("the home is this node's by its claim, which took it over, and opens here")
	case claim != nil && claim.Owner == e.self:
		return errForged
	case row.State == store.StandbyTaking && version == row.Pinned:
		return errors.New("this node began to take the home over, and may have it at any time while the home's claim stands as it did then: `cyfr-hostd standby takeover` goes on with that")
	}
	return nil
}

// Clears is Clear on a node where no standby goes on, since hostd.db was put back and homes are
// held yet: one whose files are lost can be declared no more, and is not removed while a node
// stands by for it. What the home is by now ends the standby (settles).
func Clears(ctx context.Context, config Config, home string) (told string, err error) {
	e := still(config)
	defer e.end()
	rows, err := e.Rows.Standbys()
	if err != nil {
		return "", err
	}
	i := slices.IndexFunc(rows, func(row store.Stand) bool { return row.Home == home && !row.State.Finished() && e.own(row) })
	if i < 0 {
		return "", ErrNone
	}
	t := of(rows[i])
	e.under[t.ID] = t
	if t.Primary != e.self {
		return e.Clear(ctx, home)
	}
	stop := context.AfterFunc(ctx, e.end)
	defer stop()
	if err := e.settles(ctx, t, rows[i], true); err != nil {
		return "", err
	}
	if !e.row(t).State.Finished() {
		if err := e.once(t); err != nil {
			return "", fmt.Errorf("it is written down, and done once this is typed again: %w", err)
		}
	}
	if row := e.row(t); row.State == store.StandbyCleared {
		return e.gone(ctx, row), nil
	}
	return "", nil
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
	if row.State.Finished() {
		return ErrNone
	}
	if row.Restored == store.Before {
		return e.again(ctx, t, row)
	}
	if row.State == store.StandbyLeaving {
		return errors.New("this node stands by for the home no more, and takes away what it made for it: `cyfr-hostd standby list` says how far it is")
	}
	if row.State == store.StandbyTaking {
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
	return e.tries(ctx, t, row, version)
}

// tries has a home open here that is taken over, and has it be known why where it does not.
func (e *Standbys) tries(ctx context.Context, t *under, row store.Stand, version string) error {
	e.shuts(t, "")
	err := e.opens(ctx, t, row, version)
	if err != nil && e.ctx.Err() == nil {
		e.shuts(t, letters.Printed(err.Error()))
	}
	return err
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
		// By the state that was read, which may be another by now: one that is over on the disk may be
		// under way here for a moment still.
		if one.State.Finished() {
			all[i].Why = e.lately[one.ID]
			if yet := e.yet[one.ID]; yet != "" && all[i].Why != "" {
				all[i].Why += ". And " + yet
			} else if yet != "" {
				all[i].Why = yet
			}
		} else if t := e.under[one.ID]; t != nil {
			all[i].Stood, all[i].Why = t.watch.Stood(), cmp.Or(t.why, t.shut)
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
