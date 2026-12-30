// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"encoding/base64"
	"errors"
	"maps"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// ————— opening a session (Prima's text, "Opening a session") —————

// openStep is what one pass of an open's checks found.
type openStep struct {
	answer answer
	runs   *session        // the session that runs already, which the open is of
	join   *session        // a session whose start the open waits for
	admit  bool            // join is the session this open admitted
	hold   <-chan struct{} // the key's change, or the session's end, the open waits for
	mint   bool            // the open would admit a session, and has no id for it yet
}

// homeElsewhere is what an open is answered that names a kept home another
// athanor holds this boot, or whose make the keeper refused because
// another athanor's disk holds it: a home_id its program may not use.
const homeElsewhere = "bad_request"

// heldOpen is an open held behind its key, in the key's queue: the opens
// held behind one key take it in the order they arrived.
type heldOpen struct{ _ byte } // not of size zero: each is its own

// open answers an open: resumed, started, or refused. A held open waits,
// holding nothing, for its key's last process to be gone, then is opened
// again from the start; its whole wait is lb.CloseWaitMs from its arrival.
// A caller that leaves withdraws a held open, and leaves a start it waits
// for to go on, which has held, the request's room, until its process is asked
// for. The id of a session it admits is minted with the lock let go, and the
// checks are made again with it.
func (t *table) open(ctx context.Context, w *word, inv lb.Invoke, m *lb.Open, held *listener.Held) answer {
	defer fatal("table.open")
	heldUntil := t.clock.Now().Add(ms(lb.CloseWaitMs))
	var queued *heldOpen
	defer func() {
		if queued != nil {
			t.unqueue(queued)
		}
	}()
	id := ""
	for {
		var fx later
		t.mu.Lock()
		step := t.openLocked(w, inv, m, held, &queued, &id, &fx)
		t.mu.Unlock()
		fx.run()
		switch {
		case step.mint:
			id = t.mintID()
		case step.join != nil:
			t.park(ctx)
			select {
			case <-step.join.started:
			case <-ctx.Done():
				return answer{}
			}
			return t.openOutcome(ctx, step.join, inv.Generation, m.Nonce, !step.admit)
		case step.runs != nil:
			t.park(ctx)
			return t.opened(ctx, step.runs, inv.Generation, m.Nonce, true)
		case step.hold != nil:
			left := heldUntil.Sub(t.clock.Now())
			if left <= 0 {
				return refuse("unavailable")
			}
			bound, stop := after(t.clock, left)
			t.park(ctx)
			select {
			case <-step.hold:
				stop()
			case <-bound:
				return refuse("unavailable")
			case <-ctx.Done():
				stop()
				return answer{}
			}
		default:
			return step.answer
		}
	}
}

func (t *table) openLocked(w *word, inv lb.Invoke, m *lb.Open, held *listener.Held, queued **heldOpen, id *string, fx *later) openStep {
	own, code := t.ownerLocked(w, inv.Owner, fx)
	if code != "" {
		return openStep{answer: refuse(code)}
	}
	p, ok := own.program(m.Program)
	if !ok {
		return openStep{answer: refuse("unknown_program")}
	}
	if (p.Home == "kept") != (m.HomeID != "") || m.Packs != "" && !p.Packs {
		return openStep{answer: refuse("bad_request")}
	}
	if t.removals[own.athanor] != nil {
		return openStep{answer: refuse("unavailable")}
	}
	gk := gateKey{own.athanor, own.server, m.Program, m.HomeID, m.Key, m.Mode}
	if c := own.crashes[gk]; c != nil && c.failed {
		return openStep{answer: refuse("program_failed")}
	}
	if !lb.LifetimeOf(m.Lifetime, t.boot) {
		return openStep{answer: refuse("lifetime_over")}
	}
	lk := lifeKey{gk, own.v, m.Lifetime}
	if t.spent.has(lk) {
		return openStep{answer: refuse("lifetime_over")}
	}
	if lt := t.lifetimes[lk]; lt != nil {
		switch {
		case lt.over:
			return openStep{answer: refuse("lifetime_over")}
		case lt.s.stage == stageRunning:
			t.usedLocked(lt.s)
			return openStep{runs: lt.s}
		default:
			return openStep{join: lt.s}
		}
	}
	if q := t.held[gk]; t.gate[gk] != nil || len(q) > 0 && q[0] != *queued {
		t.queueLocked(gk, queued)
		return openStep{hold: t.gateChangeLocked(gk)}
	}
	if h := t.homes[m.HomeID]; m.HomeID != "" && h != nil {
		if h.athanor != own.athanor {
			return openStep{answer: refuse(homeElsewhere)}
		}
		if h.isFull(p) {
			return openStep{answer: refuse("home_over_cap")}
		}
		if h.change {
			return openStep{answer: refuse("unavailable")}
		}
	}
	if len(own.sessions) >= lb.MaxSessions && !t.canForgetLocked(own) {
		s := longestWaiting(own)
		if s == nil {
			return openStep{answer: refuse("capacity")}
		}
		t.endLocked(s, causeRoom, lb.StopGraceMs, fx)
		t.queueLocked(gk, queued)
		return openStep{hold: s.released}
	}
	if *id == "" {
		// Minted with the lock let go, the open holding the key's queue's
		// head meanwhile, so no open that came after it takes the key first.
		t.queueLocked(gk, queued)
		return openStep{mint: true}
	}
	if *queued != nil {
		t.unqueueLocked(*queued)
		*queued = nil
	}
	if len(own.sessions) >= lb.MaxSessions {
		t.forgetOldestLocked(own)
	}
	s := t.admitLocked(own, p, gk, lk, m, *id, held)
	*id = ""
	fx.add(func() {
		t.running.Add(1)
		go func() {
			defer t.running.Done()
			s.run()
		}()
	})
	return openStep{join: s, admit: true}
}

// queueLocked puts an open at the end of its key's queue, once.
func (t *table) queueLocked(gk gateKey, queued **heldOpen) {
	if *queued == nil {
		*queued = &heldOpen{}
		t.held[gk] = append(t.held[gk], *queued)
		t.heldKey[*queued] = gk
	}
}

// longestWaiting is own's session whose program has waited longest, nil for
// none.
func longestWaiting(own *owner) *session {
	var longest *session
	for _, s := range own.sessions {
		if !s.waits.IsZero() && s.stage == stageRunning && s.cause == causeNone && (longest == nil || s.waits.Before(longest.waits)) {
			longest = s
		}
	}
	return longest
}

func (own *owner) program(name string) (lb.Program, bool) {
	for _, p := range own.programs {
		if p.Name == name {
			return p, true
		}
	}
	return lb.Program{}, false
}

// canForgetLocked is whether own holds an ended session whose process is
// gone, which a new one may take the place of.
func (t *table) canForgetLocked(own *owner) bool {
	return slices.ContainsFunc(own.sessions, func(s *session) bool { return !s.holds() })
}

// forgetOldestLocked forgets own's oldest ended session whose process is
// gone, whose later messages are unknown_session.
func (t *table) forgetOldestLocked(own *owner) {
	for _, s := range own.sessions {
		if !s.holds() {
			t.forgetLocked(s)
			return
		}
	}
}

func (t *table) admitLocked(own *owner, p lb.Program, gk gateKey, lk lifeKey, m *lb.Open, id string, held *listener.Held) *session {
	s := &session{t: t, id: id, owner: own, program: p, gate: gk, life: lk, open: *m, asked: held.Keep(),
		turn: make(chan struct{}, 1), stopped: make(chan struct{}), started: make(chan struct{}), released: make(chan struct{})}
	s.ctx, s.cancel = context.WithCancel(t.ctx)
	s.out = t.bufs.open(t.homeID, s.id, m.Mode == "terminal", own.secrets)
	if wait := t.backoffLocked(own, gk); wait > 0 {
		s.backoff, _ = after(t.clock, wait) // armed with its admission, before its open waits
	} else {
		s.stage = stagePreparing // being prepared from its admission: no backoff holds it
	}
	own.sessions = append(own.sessions, s)
	ps := own.progs[p.Name]
	t.showsLocked(own, ps, s)
	if m.HomeID != "" {
		own.ranIn(ps, m.HomeID)
		s.home = t.homeOfLocked(m.HomeID, own.athanor) // the home is its athanor's from its first naming
		s.home.sessions++
	}
	t.live[s] = struct{}{}
	t.gate[gk] = s
	t.lifetimes[lk] = &lifetime{s: s}
	return s
}

// ranIn has a session of the program ps of own's be in the kept home id.
func (own *owner) ranIn(ps *programState, id string) {
	if len(ps.homes) >= maxProgramHomes && !ps.homes[id] {
		in := map[string]bool{}
		for _, s := range own.sessions {
			if ps.homes[s.open.HomeID] {
				in[s.open.HomeID] = true
			}
		}
		ps.homes = in
	}
	ps.homes[id] = true
}

// openOutcome is the answer of an open that waited for s's start, for the home's
// opening g and its nonce.
func (t *table) openOutcome(ctx context.Context, s *session, g uint64, nonce string, resumed bool) answer {
	defer fatal("table.openOutcome")
	t.mu.Lock()
	if s.refusal != "" {
		defer t.mu.Unlock()
		return answer{code: s.refusal, held: s.held}
	}
	if resumed {
		t.usedLocked(s)
	}
	t.mu.Unlock()
	return t.opened(ctx, s, g, nonce, resumed)
}

// unqueue takes a held open that ends out of its key's queue, the next
// one told.
func (t *table) unqueue(h *heldOpen) {
	defer fatal("table.unqueue")
	t.mu.Lock()
	defer t.mu.Unlock()
	t.unqueueLocked(h)
}

func (t *table) unqueueLocked(h *heldOpen) {
	gk, ok := t.heldKey[h]
	if !ok {
		return
	}
	delete(t.heldKey, h)
	q := t.held[gk]
	if i := slices.Index(q, h); i >= 0 {
		q = slices.Delete(q, i, i+1)
	}
	if len(q) == 0 {
		delete(t.held, gk)
	} else {
		t.held[gk] = q
	}
	t.gateChangedLocked(gk)
}

// gateChangeLocked is the channel closed at the next change of gk: its
// session released, or a lifetime of it closed.
func (t *table) gateChangeLocked(gk gateKey) <-chan struct{} {
	ch := t.gateWake[gk]
	if ch == nil {
		ch = make(chan struct{})
		t.gateWake[gk] = ch
	}
	return ch
}

func (t *table) gateChangedLocked(gk gateKey) {
	if ch := t.gateWake[gk]; ch != nil {
		close(ch)
		delete(t.gateWake, gk)
	}
}

// ————— a session's steps, told by its goroutine —————

// backoffLocked is how long a key's next spawn waits, from its last crash,
// by the crashes it has within the window.
func (t *table) backoffLocked(own *owner, gk gateKey) time.Duration {
	c := own.crashes[gk]
	if c == nil || len(c.at) == 0 {
		return 0
	}
	steps := lb.RestartBackoffMs
	n := min(len(c.at), len(steps))
	return c.at[len(c.at)-1].Add(ms(steps[n-1])).Sub(t.clock.Now())
}

// preparing marks s's preparation begun and answers its place's request,
// made as the table holds the owner then; false where the service ended
// it first.
func (t *table) preparing(s *session) (protocol.Request, bool) {
	defer fatal("table.preparing")
	var fx later
	t.mu.Lock()
	ok := t.goOnLocked(s, &fx)
	var req protocol.Request
	if ok {
		s.stage = stagePreparing
		req = s.placeRequestLocked()
	}
	t.mu.Unlock()
	fx.run()
	return req, ok
}

// goOnLocked is whether s's preparation goes on: once the service ended
// it, its open is refused (lifetime_over for a lifetime closed, else
// unavailable), its place dropped, and nothing of it held.
func (t *table) goOnLocked(s *session, fx *later) bool {
	if s.cause == causeNone {
		return true
	}
	code := "unavailable"
	if s.cause == causeClose {
		code = "lifetime_over"
	}
	t.refuseLocked(s, code, nil, fx)
	return false
}

// refuseLocked refuses s's open with code: its lifetime let go, unless a
// close made it over, and nothing held. A place made that no spawn took is
// dropped first: until the keeper's drop is done the session holds it,
// its key and its lifetime, and every waiter (a close, even one that comes
// meanwhile, a held open, a removal, a home's change) waits.
func (t *table) refuseLocked(s *session, code string, held *protocol.Held, fx *later) {
	s.refusal, s.held = code, held
	close(s.started)
	t.bufs.stop(s.out)
	if s.placed && s.spawn == nil {
		s.placed = false
		fx.add(func() {
			t.keeper.Drop(s.id)
			t.dropped(s)
		})
		return
	}
	t.refusedLocked(s)
}

// dropped is the keeper's drop of s's place done: s holds nothing more.
func (t *table) dropped(s *session) {
	defer fatal("table.dropped")
	t.mu.Lock()
	defer t.mu.Unlock()
	t.refusedLocked(s)
}

// refusedLocked settles a refused s: its lifetime, which ran nothing, let
// go where no close made it over.
func (t *table) refusedLocked(s *session) {
	if lt := t.lifetimes[s.life]; lt != nil && lt.s == s && !lt.over {
		delete(t.lifetimes, s.life)
	}
	t.settledLocked(s, stageRefused)
}

// settledLocked is s holding nothing more: its key free for the next
// lifetime, its closes, removal and home changes told, its lifetime spent,
// and a retired owner's session forgotten.
func (t *table) settledLocked(s *session, st stage) {
	if !s.holds() {
		return
	}
	s.stage = st
	s.askedLocked()
	if s.home != nil {
		s.home.sessions--
	}
	if t.gate[s.gate] == s {
		delete(t.gate, s.gate)
	}
	t.gateChangedLocked(s.gate)
	close(s.released)
	s.cancel()
	if s.idle != nil {
		s.idle.Stop()
	}
	delete(t.live, s)
	if lt := t.lifetimes[s.life]; lt != nil && lt.s == s {
		delete(t.lifetimes, s.life)
		t.spent.add(s.life)
	}
	if s.owner.retired {
		t.forgetLocked(s)
	}
}

// askedLocked is the end of s's need of what its open said: the arguments of its
// process, and the room its request had for them.
func (s *session) askedLocked() {
	s.open.Argv = nil
	s.asked()
}

// placed is the keeper's answer to s's place: a session the service
// ended meanwhile (its ask withdrawn, or a place granted then) is refused
// as its ending says, a place granted dropped.
func (t *table) placed(s *session, err error) bool {
	defer fatal("table.placed")
	var fx later
	t.mu.Lock()
	defer func() { t.mu.Unlock(); fx.run() }()
	if err == nil {
		s.placed = true
	}
	if s.cause != causeNone {
		return t.goOnLocked(s, &fx)
	}
	if err != nil {
		var r *keeperclient.Refusal
		if errors.As(err, &r) {
			code := lb.PlaceRefusal(r.Code)
			var held *protocol.Held
			if code == "capacity" {
				held = r.Held
			}
			t.refuseLocked(s, code, held, &fx)
		} else {
			t.refuseLocked(s, "unavailable", nil, &fx)
		}
		return false
	}
	return true
}

// spawning is s's spawn request, once nothing ended it.
func (t *table) spawning(s *session) (protocol.Request, bool) {
	defer fatal("table.spawning")
	var fx later
	t.mu.Lock()
	defer func() { t.mu.Unlock(); fx.run() }()
	if !t.goOnLocked(s, &fx) {
		return protocol.Request{}, false
	}
	s.stage = stageSpawning
	env := s.owner.env[s.program.Name]
	req := lb.Spawn(s.program, &s.open, env, s.id, s.owner.athanor)
	s.askedLocked()
	return req, true
}

// spawnAsked is the spawn the client asked for: an ending that came while
// it was asked releases it at once.
func (t *table) spawnAsked(s *session, sp Spawn, err error) bool {
	defer fatal("table.spawnAsked")
	var fx later
	t.mu.Lock()
	defer func() { t.mu.Unlock(); fx.run() }()
	if err != nil {
		t.refuseLocked(s, "unavailable", nil, &fx)
		return false
	}
	s.spawn = sp
	if s.cause != causeNone {
		t.releaseLater(sp, s.grace, &fx)
	}
	return true
}

// spawned is the keeper's spawned: the open is answered, its lifetime
// runs, and its idle period begins.
func (t *table) spawned(s *session) {
	defer fatal("table.spawned")
	var fx later
	t.mu.Lock()
	defer func() { t.mu.Unlock(); fx.run() }()
	if s.stage != stageSpawning {
		return
	}
	if s.cause != causeNone {
		code := "unavailable"
		if s.cause == causeClose {
			code = "lifetime_over"
		}
		s.refusal = code
		close(s.started)
		s.stage = stageRunning
		return
	}
	s.stage = stageRunning
	close(s.started)
	t.usedLocked(s)
}

// refused is the keeper's refusal of s's spawn: answered as its code,
// never a crash. One refused before the keeper made anything of it holds
// nothing; one refused once made is released by the keeper.
func (t *table) refused(s *session, e keeperclient.Event) {
	defer fatal("table.refused")
	var fx later
	t.mu.Lock()
	defer func() { t.mu.Unlock(); fx.run() }()
	code := lb.SpawnRefusal(e.Code)
	var held *protocol.Held
	if e.Code == protocol.CodeNoMemory {
		held = e.Held
	}
	if s.cause == causeClose {
		code, held = "lifetime_over", nil
	}
	if e.SpawnID == "" {
		s.placed = false // the keeper freed it before it refused
		t.refuseLocked(s, code, held, &fx)
		return
	}
	if s.stage == stageSpawning {
		s.refusal, s.held = code, held
		close(s.started)
		s.stage = stageEnded
		if lt := t.lifetimes[s.life]; lt != nil && lt.s == s {
			lt.over = true
		}
		t.bufs.stop(s.out)
	}
}

// lineTooLong is a line past its bound: the process is killed, and its
// end is a crash.
func (t *table) lineTooLong(s *session) {
	defer fatal("table.lineTooLong")
	t.mu.Lock()
	sp := s.spawn
	if s.crash == "" && (s.cause == causeNone || s.cause == causeStdinTimeout) {
		s.crash = lineTooLongError
	}
	t.mu.Unlock()
	if sp != nil {
		_ = sp.Signal("SIGKILL")
	}
}

// exited ends the lifetime and counts independent failures of a program
// that did not wait. A line already found too long remains a failure when
// retirement follows an input timeout.
func (t *table) exited(s *session, event keeperclient.Event) {
	defer fatal("table.exited")
	exit := event.Exit
	t.mu.Lock()
	byService := releasedExit(s.cause, event)
	t.mu.Unlock()
	lastTooLong := t.bufs.end(s.out, exit, byService)
	var fx later
	t.mu.Lock()
	defer func() { t.mu.Unlock(); fx.run() }()
	if s.stage < stageEnded {
		s.stage = stageEnded
	}
	if lt := t.lifetimes[s.life]; lt != nil && lt.s == s {
		lt.over = true
	}
	if s.idle != nil {
		s.idle.Stop()
	}
	if !s.waits.IsZero() || s.cause != causeStdinTimeout && s.cause != causeNone {
		return
	}
	crash := s.crash
	if crash == "" && lastTooLong {
		crash = lineTooLongError
	}
	if crash == "" && !releasedExit(s.cause, event) && (exit.Code != nil && *exit.Code != 0 || exit.Signal != nil) {
		crash = crashError(exit)
	}
	if crash != "" {
		t.crashLocked(s, crash)
	}
}

// releasedExit attributes SIGKILL after a zero-grace release to that
// release unless there is evidence of an earlier exit or a memory kill.
// The relay stays open during the release, so its pipes cannot cause an
// earlier exit by closing.
func releasedExit(why cause, event keeperclient.Event) bool {
	if why == causeStdinTimeout {
		exit := event.Exit
		return !event.ExitBeforeRelease && exit.Memory == nil && exit.Signal != nil && *exit.Signal == "SIGKILL"
	}
	return why != causeNone
}

// crashLocked counts a crash against s's key within the window: the
// MaxCrashes-th fails it until a sync at a new version.
func (t *table) crashLocked(s *session, why string) {
	own := s.owner
	ps := own.progs[s.program.Name]
	ps.restarts++
	ps.lastError = why
	now := t.clock.Now()
	window := now.Add(-ms(lb.CrashWindowMs))
	c := own.crashes[s.gate]
	if c == nil {
		if len(own.crashes) >= maxCrashKeys {
			maps.DeleteFunc(own.crashes, func(_ gateKey, c *crashRecord) bool { return !c.failed && !c.at[len(c.at)-1].After(window) })
		}
		if len(own.crashes) >= maxCrashKeys {
			clear(own.crashes)
		}
		c = &crashRecord{}
		own.crashes[s.gate] = c
	}
	c.at = slices.DeleteFunc(c.at, func(at time.Time) bool { return !at.After(window) })
	c.at = append(c.at, now)
	if len(c.at) >= lb.MaxCrashes {
		c.failed = true
	}
}

// released is the keeper's released: nothing of s is held.
func (t *table) released(s *session) {
	defer fatal("table.released")
	t.mu.Lock()
	defer t.mu.Unlock()
	if s.stage < stageEnded {
		if lt := t.lifetimes[s.life]; lt != nil && lt.s == s {
			lt.over = true
		}
	}
	t.bufs.stop(s.out)
	t.settledLocked(s, stageReleased)
}

// spawnDone is the end of s's events: nothing more is told of it.
func (t *table) spawnDone(s *session) {
	defer fatal("table.spawnDone")
	t.mu.Lock()
	defer t.mu.Unlock()
	t.bufs.stop(s.out)
	t.settledLocked(s, stageReleased)
}

// fault is s's own recovered panic: the service ends it with no grace,
// as its own ending and no crash; a session not yet spawned is refused.
func (t *table) fault(s *session) {
	defer fatal("table.fault")
	var fx later
	t.mu.Lock()
	t.endLocked(s, causeFault, 0, &fx)
	if s.spawn == nil && s.stage < stageEnded {
		t.refuseLocked(s, "unavailable", nil, &fx)
	}
	t.mu.Unlock()
	fx.run()
}

// ————— idle —————

// usedLocked is a message reaching s: its idle period runs from now.
func (t *table) usedLocked(s *session) {
	s.lastUse = t.clock.Now()
	if s.idle == nil && s.stage == stageRunning {
		t.armIdleLocked(s, s.owner.idle)
	}
}

func (t *table) armIdleLocked(s *session, d time.Duration) {
	s.idle = t.clock.AfterFunc(d, func() { t.idleCheck(s) })
}

// idleCheck ends s once no message reached it within its owner's idle
// period, else waits out the rest.
func (t *table) idleCheck(s *session) {
	defer fatal("table.idleCheck")
	var fx later
	t.mu.Lock()
	if s.stage == stageRunning && s.cause == causeNone {
		if left := s.lastUse.Add(s.owner.idle).Sub(t.clock.Now()); left > 0 {
			t.armIdleLocked(s, left)
		} else {
			t.endLocked(s, causeIdle, lb.StopGraceMs, &fx)
		}
	}
	t.mu.Unlock()
	fx.run()
}

// ————— session messages —————

// sessionOf is the session id names among own's, and the code refusing a
// message to it.
func (t *table) sessionOfLocked(own *owner, id, mode string) (*session, string) {
	for _, s := range own.sessions {
		if s.id == id && s.stage >= stageRunning && s.refusal == "" {
			if s.open.Mode != mode {
				return nil, "bad_request"
			}
			return s, ""
		}
	}
	return nil, "unknown_session"
}

// reach is the session a send, recv, input, output or resize names, its
// use counted, or the code refusing the message.
func (t *table) reach(w *word, inv lb.Invoke, id, mode string) (*session, string) {
	defer fatal("table.reach")
	var fx later
	t.mu.Lock()
	defer func() { t.mu.Unlock(); fx.run() }()
	own, code := t.ownerLocked(w, inv.Owner, &fx)
	if code != "" {
		return nil, code
	}
	s, code := t.sessionOfLocked(own, id, mode)
	if s != nil {
		t.usedLocked(s)
	}
	return s, code
}

// send writes lines to s's stdin, after which its program waits for its next
// work where rests says so, else is at work. A session ended for room has
// taken nothing and takes no more (Prima's text,
// "A program that waits").
func (t *table) send(ctx context.Context, s *session, lines []byte, rests bool, held *listener.Held) answer {
	if !t.sending(s, rests) {
		return refuse("unknown_session")
	}
	return t.write(ctx, s, lines, held)
}

// sending is whether s takes lines, after which its program waits or works,
// as rests says: decided before they are written, under the lock an ask to
// give way is met under, so a program is never ended for room with work sent
// to it. The keeper is told of a change.
func (t *table) sending(s *session, rests bool) bool {
	defer fatal("table.sending")
	t.mu.Lock()
	if s.cause == causeRoom {
		t.mu.Unlock()
		return false
	}
	changed := s.waits.IsZero() == rests
	switch {
	case !rests:
		s.waits = time.Time{}
	case changed:
		s.waits = t.clock.Now()
	}
	t.mu.Unlock()
	if changed {
		t.keeper.Rest(s.id, rests)
	}
	return true
}

// giveWay is the keeper's ask that s's program give its place to other work:
// one that still waits is ended, and one given work since is not.
func (t *table) giveWay(s *session) {
	defer fatal("table.giveWay")
	var fx later
	t.mu.Lock()
	if !s.waits.IsZero() {
		t.endLocked(s, causeRoom, lb.StopGraceMs, &fx)
	}
	t.mu.Unlock()
	fx.run()
}

// write writes data to s's stdin within ctx. A timeout can refuse only a
// request of which no complete frame could have reached the program.
func (t *table) write(ctx context.Context, s *session, data []byte, held *listener.Held) answer {
	if ended, _ := t.bufs.state(s.out); !ended {
		delivered, err := s.write(ctx, data, held)
		if errors.Is(err, keeperclient.ErrStdinClosed) && errors.Is(err, os.ErrDeadlineExceeded) {
			if delivered {
				return refuse("uncertain")
			}
			return refuse("unavailable")
		}
	}
	return t.sessionStatus(s)
}

func (t *table) sessionStatus(s *session) answer {
	ended, endedBy := t.bufs.state(s.out)
	a := lb.SessionStatus{Status: "running"}
	if ended {
		a = lb.SessionStatus{Status: "ended", EndedBy: endedBy}
	}
	return written(lb.WriteSessionStatus(a))
}

// sendLines is a send's lines as written to stdin, each with its newline.
func sendLines(lines []string) []byte {
	var b strings.Builder
	for _, l := range lines {
		b.WriteString(l)
		b.WriteByte('\n')
	}
	return []byte(b.String())
}

// resize sets s's terminal to rows and cols.
func (t *table) resize(s *session, rows, cols uint64) answer {
	if ended, _ := t.bufs.state(s.out); !ended && s.spawn != nil {
		_ = s.spawn.Resize(rows, cols)
	}
	return t.sessionStatus(s)
}

// ————— a close (Prima's text, "A close") —————

// close ends the lifetime m names, whether its open has come or not and
// whatever its version's standing, and answers closed once nothing of it
// is held, or unavailable at lb.CloseWaitMs from its arrival with its
// place still held. It is over from then on, or spent (lifetime).
func (t *table) close(ctx context.Context, w *word, inv lb.Invoke, m lb.Close) answer {
	defer fatal("table.close")
	if !lb.LifetimeOf(m.Lifetime, t.boot) {
		return answer{body: lb.WriteClosed()}
	}
	bound, stop := after(t.clock, ms(lb.CloseWaitMs))
	defer stop()
	gk := gateKey{inv.Athanor, inv.Server, m.Program, m.HomeID, m.Key, m.Mode}
	v := version{inv.Generation, inv.Epoch}
	lk := lifeKey{gk, v, m.Lifetime}
	var fx later
	t.mu.Lock()
	if code := w.refusal(); code != "" {
		t.mu.Unlock()
		return refuse(code)
	}
	var gone <-chan struct{}
	if lt := t.lifetimes[lk]; lt != nil {
		lt.over = true
		t.endLocked(lt.s, causeClose, lb.StopGraceMs, &fx)
		gone = lt.s.released
	} else {
		t.spent.add(lk)
	}
	t.gateChangedLocked(gk)
	t.mu.Unlock()
	fx.run()
	if gone == nil {
		return answer{body: lb.WriteClosed()}
	}
	t.park(ctx)
	select {
	case <-gone:
		return answer{body: lb.WriteClosed()}
	case <-bound:
		return refuse("unavailable")
	case <-ctx.Done():
		return answer{}
	}
}

// ————— packs (Prima's text, "Opening a session") —————

// keeperReply is a keeper's answer to an ask a job made.
type keeperReply struct {
	reply any
	err   error
}

// packs answers a packs_hold or a packs_put. The keeper's answer to it is waited
// for when its caller has left, and held, its request's room, is held as long.
func (t *table) packs(ctx context.Context, w *word, inv lb.Invoke, m lb.SessionMessage, held *listener.Held) answer {
	defer fatal("table.packs")
	var program, homeID, key, mode, life, digest string
	put := false
	switch m := m.(type) {
	case *lb.PacksHold:
		program, homeID, key, mode, life, digest = m.Program, m.HomeID, m.Key, m.Mode, m.Lifetime, m.Digest
	case *lb.PacksPut:
		program, homeID, key, mode, life, digest = m.Program, m.HomeID, m.Key, m.Mode, m.Lifetime, m.Digest
		put = true
	}
	var fx later
	t.mu.Lock()
	own, code := t.ownerLocked(w, inv.Owner, &fx)
	var lt *lifetime
	if code == "" {
		if p, ok := own.program(program); !ok {
			code = "unknown_program"
		} else if !p.Packs {
			code = "bad_request"
		} else if !lb.LifetimeOf(life, t.boot) {
			code = "lifetime_over"
		} else {
			lk := lifeKey{gateKey{own.athanor, own.server, program, homeID, key, mode}, own.v, life}
			if lt = t.lifetimes[lk]; t.spent.has(lk) {
				code = "lifetime_over"
			}
		}
	}
	var athanor, liveDigest string
	if code == "" {
		athanor = own.athanor
		switch {
		case lt != nil && lt.over:
			code = "lifetime_over"
		case lt != nil && put:
			code = "lifetime_over" // its process started
		case lt != nil:
			liveDigest = lt.s.open.Packs
		}
	}
	t.mu.Unlock()
	fx.run()
	if code != "" {
		return refuse(code)
	}
	if !put && lt != nil {
		return written(lb.WritePacksHold(lb.PacksAnswer{State: "held", Digest: liveDigest}))
	}
	req := protocol.Request{Type: protocol.TypePacksHold, Athanor: athanor, Lifetime: life, Digest: digest}
	if put {
		pm := m.(*lb.PacksPut)
		seq, last, data := pm.Seq, pm.Last, base64.StdEncoding.EncodeToString(pm.Part)
		req.Type, req.Seq, req.Last, req.Data = protocol.TypePacksPut, &seq, &last, &data
	}
	done, over := make(chan keeperReply, 1), held.Keep()
	t.running.Add(1)
	go func() { // a job on the word's context; its waiter ends with its request
		defer t.running.Done()
		defer over()
		reply, err := t.keeper.Ask(w.ctx, req)
		done <- keeperReply{reply, err}
	}()
	t.park(ctx)
	var reply any
	var err error
	select {
	case r := <-done:
		reply, err = r.reply, r.err
	case <-ctx.Done():
		return answer{}
	}
	if err != nil {
		var r *keeperclient.Refusal
		if errors.As(err, &r) && (r.Code == protocol.CodePacksBusy || r.Code == protocol.CodePacksRefused) {
			return refuse(r.Code)
		}
		return refuse("unavailable")
	}
	pr, ok := reply.(protocol.PacksReply)
	if !ok {
		return refuse("unavailable")
	}
	a := lb.PacksAnswer{State: pr.State}
	if pr.State == "held" {
		a.Digest = digest
	}
	if put {
		return written(lb.WritePacksPut(a))
	}
	return written(lb.WritePacksHold(a))
}
