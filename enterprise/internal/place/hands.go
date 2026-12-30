// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"slices"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What a home's programs keep at another node goes with the home: it is deleted there
// where the home is removed, and is the next node's to place the home at where the home
// has gone to that one. Both are said by the node by whose word the home is known there,
// and by no other; or the operator of the node that keeps it says who that is.

const (
	// erasesWithin is how long the other nodes have to delete what a home keeps, and
	// erasesAgain how long after one is not done yet it is asked again.
	erasesWithin = 30 * time.Second
	erasesAgain  = 500 * time.Millisecond
	// handsAgain is how long after a node said that a home is known there by neither
	// node's word it is told again: the one before this may have yet to say so.
	handsAgain = time.Minute
)

// Forget has all that the programs of a home of this node's keep at others be deleted
// there: whoever calls it knows that the home is this node's, by its claim where it has one,
// whatever became of it before. Nobody opens the home meanwhile. It fails, and names each
// node that does not say that nothing is left: what there is of the home here stays for
// whoever asks again.
func (p *Pool) Forget(ctx context.Context, home string) error {
	all, err := p.Rows.Credentials()
	if err != nil {
		return err
	}
	var mine []seat
	for _, c := range all {
		if c.Home == home && c.By == p.self && c.Node != p.self {
			mine = append(mine, seat{c.Home, c.Node})
		}
	}
	ctx, over := context.WithTimeout(ctx, erasesWithin)
	defer over()
	failed := make([]error, len(mine))
	var waits sync.WaitGroup
	for i, of := range mine {
		waits.Go(func() {
			if err := p.erased(ctx, of); err != nil {
				failed[i] = fmt.Errorf("what its programs keep on the node %s may be there still, and `cyfr-hostd home remove` asks for it to be deleted again: %s", of.node, letters.Printed(err.Error()))
			}
		})
	}
	waits.Wait()
	return errors.Join(failed...)
}

// errEnding is of a node whose Locus has yet to end what it had of the home.
var errEnding = errors.New("its Locus is ending what it has of the home")

// erased asks the node until it says that nothing of the home is there.
func (p *Pool) erased(ctx context.Context, of seat) error {
	for heard := false; ; {
		err := p.erases(ctx, of)
		// It takes longer to delete much than a question waits.
		if heard = heard || errors.Is(err, errEnding); err == nil || !heard || !errors.Is(err, errEnding) && !errors.As(err, new(unanswered)) {
			return err
		}
		select {
		case <-time.After(erasesAgain):
		case <-ctx.Done():
			return err
		}
	}
}

// erases asks the node once. Nobody else says anything of the home to it meanwhile.
func (p *Pool) erases(ctx context.Context, of seat) error {
	one, left, err := p.enters(ctx, of)
	if err != nil {
		return err
	}
	defer left()
	p.mu.Lock()
	is := one.by != nil
	p.mu.Unlock()
	if is {
		return errors.New("the home is open")
	}
	came, _, err := p.tells(ctx, of.home, of.node, asksForget, ask{}, func(after int64) (int64, error) { return p.Rows.Withdraw(of.home, of.node, after) })
	switch {
	case err != nil:
		return err
	case came.Is == ending:
		return errEnding
	case came.Is == own:
		return errors.New("it has the home itself")
	case came.Is == others:
		return errors.New("the home is known there by another node's word: `cyfr-hostd node rebind`, typed there, says whose it is")
	case came.Is != done:
		return errors.New("it answers " + came.Is + ": " + came.Why)
	}
	return p.Rows.Forgot(of.home, of.node, p.self)
}

// handed are the homes that are another node's by now, where each may have something, and
// whose it is: by its claim now, and by nothing that once was. Of one whose claim is not
// to be read that is not known, which the error says beside those of which it is.
func (p *Pool) handed(ctx context.Context) (map[seat]string, error) {
	all, err := p.Rows.Handed(p.self)
	is, whose := map[seat]string{}, map[string]string{}
	for _, one := range all {
		owner, known := whose[one.Home]
		if !known {
			var failed error
			if owner, failed = p.Owner(ctx, one.Home); failed != nil {
				owner, err = "", failed // Whatever it says beside that.
			}
			whose[one.Home] = owner
		}
		if owner != "" && owner != p.self {
			is[seat{one.Home, one.Node}] = owner
		}
	}
	return is, err
}

// hands has the node know a home that this one had by the word of the node to, which has
// it now, and by this one's no more. The other then says what becomes of it there.
func (p *Pool) hands(ctx context.Context, of seat, to string) error {
	p.mu.Lock()
	wait := p.Now().Before(p.after[of])
	p.mu.Unlock()
	if wait {
		return nil
	}
	one, left, err := p.enters(ctx, of)
	if err != nil {
		return err
	}
	defer left()
	p.mu.Lock()
	is := one.by != nil
	p.mu.Unlock()
	if is {
		return nil
	}
	kind, q := asksHandoff, ask{To: to}
	if to == of.node {
		// It has the home itself, and knows it by its own opening.
		kind, q = asksRevoke, ask{}
	}
	came, _, err := p.tells(ctx, of.home, of.node, kind, q, func(after int64) (int64, error) { return p.Rows.Withdraw(of.home, of.node, after) })
	if err != nil {
		return err
	}
	switch came.Is {
	case done, own, unknown:
		// Where it has the home itself, or never knew it, nothing is to be handed on.
		p.mu.Lock()
		delete(p.after, of)
		p.mu.Unlock()
		return p.Rows.Forgot(of.home, of.node, p.self)
	case others:
		p.mu.Lock()
		p.after[of] = p.Now().Add(handsAgain)
		p.mu.Unlock()
		return errors.New("the home is known there by the word of neither node")
	}
	return errors.New("it answers " + came.Is + ": " + came.Why)
}

// erases has nothing be kept here any more of a home that is removed, by the word of the
// node by whose word it was known here. That it is known no more is on the disk first,
// then its Locus has the time to end what it had, and what is kept goes last. Whoever
// asks is told to ask again until then, and each of it may be done again.
//
// The row stays, as of a home that has closed: nothing that was said before is heeded
// after, and no home is ever given the id of another.
func (r *runs) erases(c store.Credential, public ed25519.PublicKey) reply {
	if c.Epoch <= 0 || c.Epoch >= homesock.Greatest {
		return reply{Is: failed, Why: "it is of an epoch that there is none of"}
	}
	wrong := func(err error) reply {
		r.Log.Error("what a home of another node keeps here is not deleted", "home", c.Home, "node", c.By, "why", err)
		return reply{Is: failed, Why: "what the home keeps there cannot be deleted"}
	}
	if is, err := r.isOwn(c.Home); err != nil {
		return wrong(err)
	} else if is {
		return reply{Is: own}
	}
	if is, err := r.isOthers(c.Home, c.By); err != nil {
		return wrong(err)
	} else if is {
		return r.isAnothers(c)
	}
	if is := r.heeds(c, public, wrong); is.Is != done {
		return is
	}
	if err := r.forgets(c.Home); err != nil {
		return wrong(err)
	}
	// Since when that is so is counted from when this process first knew it, by a clock
	// that nobody sets.
	since, is := r.ended[c.Home]
	if !is {
		since = r.Now()
		r.ended[c.Home] = since
	}
	if r.Now().Sub(since) < locusdir.GoneWithin {
		return reply{Is: ending}
	}
	if err := r.Locus.Erase(c.Home); err != nil {
		return wrong(err)
	}
	delete(r.ended, c.Home)
	r.Log.Info("what a home of another node kept here is deleted, by that node's word", "home", c.Home, "node", c.By)
	return reply{Is: done}
}

// heeds writes down what the node says of the home's credential, and is done where it may
// be done.
func (r *runs) heeds(c store.Credential, public ed25519.PublicKey, wrong func(error) reply) reply {
	var last *store.Behind
	switch err := r.Rows.Heed(c, public); {
	case errors.As(err, &last):
		return reply{Is: behind, Epoch: last.Epoch}
	case errors.Is(err, store.ErrOther):
		return r.isAnothers(c)
	case errors.Is(err, store.ErrOwn):
		return reply{Is: own}
	case err != nil:
		return wrong(err)
	}
	return reply{Is: done}
}

// binds has a home be known here by the word of the node to from now on, by that of the
// node by whose it was. What it keeps here stays.
func (r *runs) binds(c store.Credential, public ed25519.PublicKey, to string) reply {
	if !identity.IsID(to) || to == r.self || to == c.By || c.Epoch <= 0 || c.Epoch >= homesock.Greatest {
		return reply{Is: failed, Why: "it names no node that the home may go to"}
	}
	wrong := func(err error) reply {
		r.Log.Error("a home of another node is not handed on here", "home", c.Home, "node", c.By, "to", to, "why", err)
		return reply{Is: failed, Why: "it cannot be written down"}
	}
	if _, err := r.Rows.Trusted(to); errors.Is(err, store.ErrUntrusted) {
		r.once("handed to "+to, "a home of another node is not handed on here to one that this node does not trust", "home", c.Home, "node", c.By, "to", to)
		return reply{Is: failed, Why: "it does not trust the node that has the home now"}
	} else if err != nil {
		return wrong(err)
	}
	var last *store.Behind
	switch err := r.Rows.Hand(c, public, to); {
	case errors.As(err, &last):
		return reply{Is: behind, Epoch: last.Epoch}
	case errors.Is(err, store.ErrOther):
		return r.isAnothers(c)
	case errors.Is(err, store.ErrOwn):
		return reply{Is: own}
	case errors.Is(err, store.ErrUnknown):
		return reply{Is: unknown}
	case err != nil:
		return wrong(err)
	}
	// The same may be said again, and the other node have the home be known by then.
	now, _, err := r.Rows.Known(c.Home, r.self)
	if err == nil && !now.Live {
		err = r.forgets(c.Home)
	}
	if err != nil {
		return wrong(err)
	}
	r.Log.Info("a home is known here by another node's word from now on, as the one before says", "home", c.Home, "node", c.By, "to", to)
	return reply{Is: done}
}

// Binding is what a home that is known here by another node's word is written down in.
type Binding interface {
	Unbind(home, node, to string) (store.Credential, error)
	Rebind(home, node, to string) error
	Bind(home, node, to string) error
}

// Rebind has a home of another node be known at this one, self, by the word of the node to
// from now on, whoever's it was: this node's operator says so, where the one before
// cannot, or where something is kept here and nothing says whose. What it was known by goes
// first, and its Locus ends what it had of it. Asked again it goes on from where it failed.
func Rebind(ctx context.Context, rows Binding, locus *locusdir.Locus, self, home, to string) error {
	if to == self {
		return errors.New("that is this node itself, and the home is to be another's")
	}
	was, err := rows.Unbind(home, self, to)
	switch {
	case errors.Is(err, store.ErrUntrusted):
		return fmt.Errorf("the node %s: %w", to, err)
	case errors.Is(err, store.ErrOwn):
		return errors.New("the home is this node's own: `cyfr-hostd home list` shows it")
	case errors.Is(err, store.ErrUnknown):
		if kept, failed := locus.KeepsOf(home); failed == nil && kept {
			return rows.Bind(home, self, to)
		}
		return err
	case err != nil || was.By == to:
		return err
	}
	if err := locus.Ends(ctx, home); err != nil {
		return fmt.Errorf("the home is known here by the word of the node %s still, and to its Locus no more: %w", was.By, err)
	}
	return rows.Rebind(home, self, to)
}

// Rebind is the same on a node that may have homes of others be placed here meanwhile.
func (p *Pool) Rebind(ctx context.Context, home, to string) error {
	if p.runs == nil {
		return Rebind(ctx, p.Rows, p.Locus, p.self, home, to)
	}
	gives, err := p.runs.takes(ctx)
	if err != nil {
		return err
	}
	defer gives()
	if err := Rebind(ctx, p.Rows, p.Locus, p.self, home, to); err != nil {
		return err
	}
	known, _, err := p.Rows.Known(home, p.self)
	if err != nil || known.Live {
		return err
	}
	if own, err := p.runs.isOwn(home); err != nil || own {
		return err // What it is known by here is of its own opening.
	}
	return p.runs.forgets(home)
}

// opened are the openings of homes that may ask now.
func (p *Pool) opened() []*opening {
	p.mu.Lock()
	defer p.mu.Unlock()
	return slices.Clone(p.openings)
}

// ownEach is how often it is looked who the node's own Locus is: it says so as it starts,
// which it may again, by another key.
const ownEach = time.Second

// owns has each home that is open know the node's own Locus as that says it is now.
func (p *Pool) owns(ctx context.Context) {
	ticks := time.NewTicker(ownEach)
	defer ticks.Stop()
	for {
		for _, o := range p.opened() {
			p.knows(o, o.loci.Own(p.who))
		}
		select {
		case <-ctx.Done():
			return
		case <-ticks.C:
		}
	}
}

// who is who the node's own Locus is, or empty where the node has none, or it does not
// say.
func (p *Pool) who() string {
	if p.Locus.At == "" {
		return ""
	}
	who, err := p.Locus.Who()
	if err != nil {
		p.once("own Locus", "the node's own Locus does not say who it is, and no home's teller seals anything to it meanwhile", "why", err)
		return ""
	}
	p.news("own Locus")
	return who
}

// knows writes down that who the Loci of a home are is not written for its teller, who
// seals nothing to any of them then.
func (p *Pool) knows(o *opening, err error) {
	what := "Loci of " + o.home
	if err != nil {
		p.once(what, "who the Loci of a home are is not to be written, and its teller knows none until it is", "home", o.home, "why", err)
		return
	}
	p.news(what)
}
