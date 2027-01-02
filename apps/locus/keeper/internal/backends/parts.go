// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"errors"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// Each home that is served here has a part of the service of its own (part),
// made by the first header of its that verified: its table and its nonces. A
// part goes by the keeper's word of what its home is known by (word), asks
// after the home again for as long as it holds, and ends with it: every owner
// is retired, every session released with no grace (one that is ending already
// keeps what is left of its own), whoever waits answered, and
// nothing is taken for the home until a header of its verifies under what the
// keeper says anew. A home known by the same key again finds its part as it
// was, its control mark, its nonces and its lifetimes; one known by another key
// begins anew, once nothing of what was before is left.

// letGoAfter is how long a part whose home is not known here is kept: a header
// is taken from lb.WindowMs before its ts to as long after it, so none that was
// taken once verifies again past that.
const letGoAfter = 2 * lb.WindowMs * time.Millisecond

// part is what one home has of the service, for as long as its key is the same.
type part struct {
	home string
	// mark is what the home's key is known again by, which signs nothing: the
	// key itself is let go of with the keeper's word.
	mark   macenvelope.Key
	t      *table
	nonces *nonces
	// release is for the log to be told once that the home is of another.
	release sync.Once
}

func markOf(key macenvelope.Key) macenvelope.Key { return macenvelope.Derive(key, lb.Label+"/part") }

// word is the keeper's word that a home is known here: the home's keys, and a
// context that is over once the word is. It never changes: a home that is known
// again is known by another.
type word struct {
	keys lb.Keys
	ctx  context.Context
	end  context.CancelCauseFunc
}

// unknownHome is why a word is over, by the code a message is refused with
// then.
type unknownHome string

const (
	// notKnown is a home without a file here, or known by another key.
	notKnown unknownHome = "unauthorized"
	// notSaid is one nobody could say of for too long.
	notSaid unknownHome = "unavailable"
)

func (u unknownHome) Error() string { return "backends: the home is not known here: " + string(u) }

// newWord is the keeper's word that a home is known by key, on ctx, the role's.
func newWord(ctx context.Context, key macenvelope.Key) *word {
	w := &word{keys: lb.NewKeys(key)}
	w.ctx, w.end = context.WithCancelCause(ctx)
	return w
}

// noWord is what a table goes by before any: a word that is over.
func noWord(ctx context.Context) *word {
	w := newWord(ctx, macenvelope.Key{})
	w.end(notKnown)
	return w
}

// refusal is what a message on w is refused with, "" while w holds. One that is
// over with the role is refused as one nobody can say of.
func (w *word) refusal() string {
	if w.ctx.Err() == nil {
		return ""
	}
	u := notSaid
	_ = errors.As(context.Cause(w.ctx), &u)
	return string(u)
}

// ————— the door —————

// door is where the requests come in that say they are of one home: its part,
// nil for none, and the turn of whoever asks the keeper after the home, one at a
// time, so that what it says is met in the order it was asked. It is there for
// as long as it has a part or is asked at.
type door struct {
	turn   chan struct{}
	part   *part // under the service's lock, as asking
	asking int
}

// partOf is home's part, nil for none.
func (s *Service) partOf(home string) *part {
	s.mu.Lock()
	defer s.mu.Unlock()
	if d := s.doors[home]; d != nil {
		return d.part
	}
	return nil
}

// comesTo is home's door with the turn there the caller's until it leaves, or
// nil where ctx was over first.
func (s *Service) comesTo(ctx context.Context, home string) (d *door, leaves func()) {
	s.mu.Lock()
	if d = s.doors[home]; d == nil {
		d = &door{turn: make(chan struct{}, 1)}
		s.doors[home] = d
	}
	d.asking++
	s.mu.Unlock()
	goes := func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if d.asking--; d.asking == 0 && d.part == nil {
			delete(s.doors, home)
		}
	}
	select {
	case d.turn <- struct{}{}:
		return d, func() { <-d.turn; goes() }
	case <-ctx.Done():
		goes()
		return nil, nil
	}
}

// visit is one request of a home's, let in by its header: the home's part, the
// word its header verified under, and its own context, over once its caller left
// or that word is. done is its end.
type visit struct {
	*part
	word *word
	ctx  context.Context
	done func()
}

// enters lets a request in that says it is of home, where verifies says its
// header does under the home's keys: those its part has, or else those the
// keeper says the home has now (asks); or it is the code the request is refused
// with, before its body is read.
func (s *Service) enters(ctx context.Context, home string, verifies func(lb.Keys) bool) (*visit, string) {
	p := s.partOf(home)
	var w *word
	if p != nil {
		w = p.t.goesBy()
	}
	if w == nil || w.refusal() != "" || !verifies(w.keys) {
		var code string
		if p, w, code = s.asks(ctx, home, verifies); code != "" {
			return nil, code
		}
	}
	own, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(w.ctx, cancel)
	return &visit{part: p, word: w, ctx: own, done: func() { stop(); cancel() }}, ""
}

// asks is the part, and its word, of a request whose header the part of its
// home, if it has one, does not verify: the keeper is asked once what the home
// is known by now. A home it does not know is refused unauthorized, and one it
// cannot say of unavailable, as is one still waiting lb.CloseWaitMs after it
// came for its turn, the keeper's answer, or the end of what the home had under
// another key.
func (s *Service) asks(ctx context.Context, home string, verifies func(lb.Keys) bool) (*part, *word, string) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	bound := s.o.Clock.AfterFunc(ms(lb.CloseWaitMs), cancel)
	defer bound.Stop()
	d, leaves := s.comesTo(ctx, home)
	if d == nil {
		return nil, nil, "unavailable"
	}
	defer leaves()
	for {
		p := s.partOf(home)
		if p != nil {
			// Whoever had the turn before it may have been told of the key.
			if w := p.t.goesBy(); w.refusal() == "" && verifies(w.keys) {
				return p, w, ""
			}
		}
		known, err := s.hears(ctx, home)
		switch {
		case errors.Is(err, homekeys.ErrUnknown):
			return nil, nil, string(notKnown)
		case err != nil:
			return nil, nil, "unavailable"
		case !verifies(lb.NewKeys(known.Key)):
			return nil, nil, "unauthorized"
		}
		if p == nil || !p.mark.Equal(markOf(known.Key)) {
			if p != nil && !p.t.emptied(ctx) {
				return nil, nil, "unavailable"
			}
			p = s.begins(d, home, known.Key)
		}
		if w := p.t.knows(known); w != nil {
			return p, w, ""
		}
		// The home was not known, or its part let go of, since the keeper was
		// asked: that word is void, and it is asked again.
	}
}

// hears is what the keeper says home is known by now, to which its part is held
// at once: where that is nothing or another key, the part ends. The turn at the
// home's door is its caller's.
func (s *Service) hears(ctx context.Context, home string) (homekeys.Known, error) {
	known, err := s.o.Keys.Of(ctx, home)
	p := s.partOf(home)
	switch {
	case p == nil:
	case errors.Is(err, homekeys.ErrUnknown):
		p.t.ends(p.t.goesBy(), homekeys.WhyUnknown(err))
	case err == nil && !p.mark.Equal(markOf(known.Key)):
		p.t.ends(p.t.goesBy(), homekeys.Another)
	}
	return known, err
}

// poolKey is home's pool key here, as the keeper knows the home now.
func (s *Service) poolKey(ctx context.Context, home string) (macenvelope.Key, error) {
	d, leaves := s.comesTo(ctx, home)
	if d == nil {
		return macenvelope.Key{}, ctx.Err()
	}
	defer leaves()
	known, err := s.hears(ctx, home)
	return lb.NewKeys(known.Key).PoolKey(), err
}

// begins is a part of home's own for key, at its door d in the place of the one
// it had.
func (s *Service) begins(d *door, home string, key macenvelope.Key) *part {
	p := &part{home: home, mark: markOf(key), nonces: newNonces()}
	p.t = newTable(s.ctx, s.o, home, s.bufs)
	s.mu.Lock()
	d.part = p
	s.mu.Unlock()
	s.sweepsLater(p)
	s.o.Log.Info("%s is served here", home)
	return p
}

func (s *Service) sweepsLater(p *part) {
	s.o.Clock.AfterFunc(sweepEvery, func() { go s.sweeps(p) })
}

// sweeps is one sweep of p's table and, where p is still its home's part, the
// next one set. A part that is done with, its home not known here for longer
// than letGoAfter and nothing of it left, is let go of instead.
func (s *Service) sweeps(p *part) {
	p.t.sweep()
	s.mu.Lock()
	defer s.mu.Unlock()
	d := s.doors[p.home]
	switch {
	case s.ctx.Err() != nil || d == nil || d.part != p:
		return
	case !p.t.letGo():
		s.sweepsLater(p)
		return
	}
	if d.part = nil; d.asking == 0 {
		delete(s.doors, p.home)
	}
}

// ————— the table's word —————

// goesBy is the word the table goes by, one that is over while its home is not
// known here.
func (t *table) goesBy() *word {
	defer fatal("table.goesBy")
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.word
}

// knows has the table go by known, by which its home is known here: the word it
// does then, the one it goes by already where that still holds. It is nil where
// the home was not known here since the keeper was asked for known, or the table
// was let go of.
func (t *table) knows(known homekeys.Known) *word {
	defer fatal("table.knows")
	t.mu.Lock()
	defer t.mu.Unlock()
	switch {
	case t.word.refusal() == "":
		return t.word
	case t.done || known.Said < t.unknownAt:
		return nil
	}
	w := newWord(t.ctx, known.Key)
	t.word = w
	go func() {
		if why := t.homeKeys.Until(w.ctx, t.homeID, known); why != "" {
			t.ends(w, why)
		}
	}()
	return w
}

// ends is the end of w, for why, where the table still goes by it: its home is
// known here no more. Every owner is retired and every session ends with no
// grace (endGraceLocked of one that is ending already); whoever waits is answered (visit), and
// every message is refused until the home is known again. The keys, the owners
// and their secrets go; what is left of a session goes at its release. What the
// table knew of the kept homes is forgotten with them: the keeper is asked again.
func (t *table) ends(w *word, why string) {
	defer fatal("table.ends")
	var fx later
	t.mu.Lock()
	if t.word == w && w.refusal() == "" {
		code := notKnown
		if why == homekeys.Unsaid {
			code = notSaid
		}
		w.end(code)
		t.word = &word{ctx: w.ctx}
		t.unknownAt, t.unknownSince = t.homeKeys.Clock(), t.clock.Now()
		owners, sessions := len(t.owners), len(t.live)
		for _, own := range t.owners {
			t.retireLocked(own, 0, &fx)
		}
		for s := range t.live {
			t.endGraceLocked(s, &fx)
		}
		t.homes = map[string]*home{}
		fx.add(func() {
			t.log.Warn("%s is served here no more, and its %d owners and %d sessions end: %s", t.homeID, owners, sessions, why)
		})
	}
	t.mu.Unlock()
	fx.run()
}

// endGraceLocked leaves a session that is ending no grace where its release was
// not sent yet, as while its process is made. Once it was, the process has what is
// left of the grace it named, lb.StopGraceMs at most: a spawn is released once
// (keeperclient.Spawn.Release).
func (t *table) endGraceLocked(s *session, fx *later) {
	if s.grace == 0 || s.stage >= stageEnded {
		return
	}
	s.grace = 0
	if sp := s.spawn; sp != nil {
		t.releaseLater(sp, 0, fx)
	}
}

// emptied waits, within ctx, until nothing is left of any session of a table
// whose home is not known here, which admits none.
func (t *table) emptied(ctx context.Context) bool {
	defer fatal("table.emptied")
	var left []<-chan struct{}
	t.mu.Lock()
	for s := range t.live {
		left = append(left, s.released)
	}
	t.mu.Unlock()
	return allClosed(ctx, left) == nil
}

// letGo is whether the table is done with, and nothing is ever let in to it
// again: its home was not known here for longer than letGoAfter, and it holds no
// session.
func (t *table) letGo() bool {
	defer fatal("table.letGo")
	t.mu.Lock()
	defer t.mu.Unlock()
	t.done = t.word.refusal() != "" && len(t.live) == 0 && t.clock.Now().Sub(t.unknownSince) > letGoAfter
	return t.done
}

// allClosed waits until each of chans is closed, or answers ctx's error.
func allClosed(ctx context.Context, chans []<-chan struct{}) error {
	for _, ch := range chans {
		select {
		case <-ch:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}
