// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"net/http"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/listener"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// Service is the backends role's service: its handler answers the four
// routes and the pool's in the order Prima's text gives ("The listener").
type Service struct {
	o     Options
	ctx   context.Context
	bufs  *buffers
	count *count.Count

	mu    sync.Mutex
	doors map[string]*door // by the home's id
}

// New is the service on o, its homes' parts, their jobs and their sessions
// running on ctx, which lasts as long as the role.
func New(ctx context.Context, o Options) *Service {
	if o.Clock == nil {
		o.Clock = SystemClock{}
	}
	if o.SessionID == nil {
		o.SessionID = randomSessionID
	}
	if o.parked == nil {
		o.parked = func(context.Context) {}
	}
	return &Service{o: o, ctx: ctx, bufs: newBuffers(o.Unread), count: o.Count, doors: map[string]*door{}}
}

// Handler is the service's handler.
func (s *Service) Handler() http.Handler { return s }

// The routes the service answers, by path.
var routes = map[string]string{
	lb.HealthRoute: "health", lb.ControlRoute: "control", lb.SessionRoute: "session", lb.CloseRoute: "close",
	locuspool.Route: "pool",
}

// ServeHTTP answers one request. A panic in it ends the role (the
// package's comment says why).
func (s *Service) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	defer fatal("the service's handler")
	if listener.Preface(w, r) {
		return
	}
	w.Header().Set(lb.BootHeader, s.o.Boot)
	route, known := routes[listener.Route(r)]
	switch {
	case !known || r.Method != http.MethodPost:
		s.before(w, "bad_request")
		return
	case route == "pool":
		s.pool(w, r)
		return
	case len(r.Header.Values(macenvelope.AuthHeader)) > 1:
		s.before(w, "unauthorized")
		return
	}
	switch route {
	case "health":
		s.health(w, r)
	case "control":
		s.control(w, r)
	case "session":
		s.session(w, r)
	case "close":
		s.close(w, r)
	}
}

// now is the role's instant in Unix milliseconds.
func (s *Service) now() int64 { return unixMs(s.o.Clock.Now()) }

// ————— answering —————

// before refuses a request before its body is read: the connection closes,
// its body unread.
func (s *Service) before(w http.ResponseWriter, code string) {
	w.Header().Set("Connection", "close")
	s.write(w, refuse(code))
	listener.CloseAfter(w)
}

// write answers a: its body at 200, or its refusal at the code's status.
func (s *Service) write(w http.ResponseWriter, a answer) {
	w.Header().Set("Content-Type", "application/json")
	if a.code == "" {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(a.body)
		return
	}
	body := lb.WriteRefusal(a.code)
	if a.held != nil {
		if held, err := lb.WriteCapacity(*a.held); err == nil {
			body = held
		}
	}
	status, _ := lb.Status(a.code)
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

// none is a, of a wait that ended with its request's context.
func (a answer) none() bool { return a.code == "" && a.body == nil }

// finish answers v with a, or with nothing where a is none, since its caller
// left. A request whose home is known here no more by the word it was let in on
// is answered that alone, whatever came of it.
func (s *Service) finish(w http.ResponseWriter, v *visit, a answer) {
	if code := v.word.refusal(); code != "" {
		a = refuse(code)
	}
	if !a.none() {
		s.write(w, a)
	}
}

// body reads a request's body within max, refusing one declared or run
// past it too_large and one that cannot be read bad_request: false where
// it was refused.
func (s *Service) body(w http.ResponseWriter, r *http.Request, max int) ([]byte, bool) {
	if listener.DeclaredPast(r, max) {
		s.before(w, "too_large")
		return nil, false
	}
	body, over, err := listener.ReadBody(w, r, max)
	switch {
	case over:
		w.Header().Set("Connection", "close")
		s.write(w, refuse("too_large"))
		listener.Drain(w, r, max)
		return nil, false
	case err != nil:
		s.before(w, "bad_request")
		return nil, false
	}
	return body, true
}

// ————— health —————

func (s *Service) health(w http.ResponseWriter, r *http.Request) {
	body, ok := s.body(w, r, lb.MaxHealthBytes)
	if !ok {
		return
	}
	if err := lb.ReadHealth(body); err != nil {
		s.write(w, refuse(err.Refusal()))
		return
	}
	s.write(w, answer{body: lb.WriteHealth()})
}

// ————— control —————

func (s *Service) control(w http.ResponseWriter, r *http.Request) {
	header, ok := listener.AuthHeader(r)
	if !ok {
		s.before(w, "unauthorized")
		return
	}
	now := s.now()
	home, reason := lb.HomeOfControl(header, now)
	if reason != "" {
		s.before(w, "unauthorized")
		return
	}
	var h lb.Control
	var hash string
	v, code := s.enters(r.Context(), home, func(keys lb.Keys) bool {
		var reason string
		h, hash, reason = keys.VerifyControl(header, now)
		return reason == ""
	})
	if code != "" {
		s.before(w, code)
		return
	}
	defer v.done()
	switch {
	case h.Boot != s.o.Boot && h.Boot != "-":
		s.before(w, "stale_boot")
		return
	case v.t.passed(h.Generation, h.Seq):
		s.before(w, "stale_control")
		return
	}
	body, ok := s.body(w, r, lb.MaxControlBytes)
	if !ok {
		return
	}
	if !lb.VerifyBody(hash, body) {
		s.write(w, refuse("unauthorized"))
		return
	}
	m, rerr := lb.ReadControl(body)
	if rerr != nil {
		s.write(w, refuse(rerr.Refusal()))
		return
	}
	if (m.Type() == "hello") != (h.Boot == "-") {
		s.write(w, refuse("stale_boot"))
		return
	}
	a, wait := v.t.control(v.word, h, m)
	if wait != nil {
		s.o.parked(v.ctx)
		select {
		case a = <-wait:
		case <-v.ctx.Done():
		}
	}
	if a.code == "" && m.Type() == "status" {
		grant, ok := s.room(v.ctx, int64(len(a.body)), ms(lb.CloseWaitMs))
		switch {
		case ok:
			defer grant.Return()
		case v.ctx.Err() != nil:
			a = answer{}
		default:
			a = refuse("unavailable")
		}
	}
	s.finish(w, v, a)
}

// room is the answering count's grant of cost within wait on the role's
// clock, or false where none came by its end or the request's.
func (s *Service) room(ctx context.Context, cost int64, wait time.Duration) (*count.Grant, bool) {
	askCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := s.o.Clock.AfterFunc(wait, cancel)
	defer stop.Stop()
	s.o.parked(ctx)
	return s.count.Ask(askCtx, cost)
}

// ————— sessions and closes —————

// invoke lets a session message or a close in and reads it: its visit, its
// header and its body. Before the body, at one instant (nonces.admit): the
// header under its owner version's key and within its window, the service's boot,
// the owner's standing (for a session message), and its nonce, claimed. Then
// the body, its hash and the owner's standing again; a refusal there
// withdraws the claim, so the nonce is recorded once the body proves the
// one hashed. The visit is nil where it was refused.
func (s *Service) invoke(w http.ResponseWriter, r *http.Request, max int, standing bool) (*visit, lb.Invoke, []byte) {
	header, ok := listener.AuthHeader(r)
	if !ok {
		s.before(w, "unauthorized")
		return nil, lb.Invoke{}, nil
	}
	now := s.now()
	home, reason := lb.HomeOfInvoke(header, now)
	if reason != "" {
		s.before(w, "unauthorized")
		return nil, lb.Invoke{}, nil
	}
	v, code := s.enters(r.Context(), home, func(keys lb.Keys) bool {
		_, _, reason := keys.VerifyInvoke(header, now)
		return reason == ""
	})
	if code != "" {
		s.before(w, code)
		return nil, lb.Invoke{}, nil
	}
	inv, body, ok := s.admitted(w, r, v, header, now, max, standing)
	if !ok {
		v.done()
		return nil, lb.Invoke{}, nil
	}
	return v, inv, body
}

func (s *Service) admitted(w http.ResponseWriter, r *http.Request, v *visit, header string, now int64, max int, standing bool) (lb.Invoke, []byte, bool) {
	var hash string
	inv, claim, code := v.nonces.admit(now, func(now int64) (lb.Invoke, string) {
		inv, h, reason := v.word.keys.VerifyInvoke(header, now)
		switch {
		case reason != "":
			return inv, "unauthorized"
		case inv.Boot != s.o.Boot:
			return inv, "stale_boot"
		}
		hash = h
		if standing {
			return inv, v.t.ownerCode(v.word, inv.Owner)
		}
		return inv, ""
	})
	if code != "" {
		s.before(w, code)
		return lb.Invoke{}, nil, false
	}
	body, ok := s.body(w, r, max)
	if !ok {
		v.nonces.withdraw(claim)
		return lb.Invoke{}, nil, false
	}
	if !lb.VerifyBody(hash, body) {
		v.nonces.withdraw(claim)
		s.write(w, refuse("unauthorized"))
		return lb.Invoke{}, nil, false
	}
	if standing {
		if code := v.t.ownerCode(v.word, inv.Owner); code != "" {
			v.nonces.withdraw(claim)
			s.write(w, refuse(code))
			return lb.Invoke{}, nil, false
		}
	}
	return inv, body, true
}

// names is whether a body's owner and epoch are its header's.
func names(inv lb.Invoke, owner lb.OwnerRef, e uint64) bool {
	return owner.Athanor == inv.Athanor && owner.Server == inv.Server && e == inv.Epoch
}

func (s *Service) session(w http.ResponseWriter, r *http.Request) {
	v, inv, body := s.invoke(w, r, lb.MaxSessionBytes, true)
	if v == nil {
		return
	}
	defer v.done()
	m, rerr := lb.ReadSession(body)
	if rerr != nil {
		s.write(w, refuse(rerr.Refusal()))
		return
	}
	ctx := v.ctx
	var a answer
	var grant *count.Grant
	switch m := m.(type) {
	case *lb.Open:
		if !names(inv, m.Owner, m.E) {
			a = refuse("bad_request")
			break
		}
		a = v.t.open(ctx, v.word, inv, m)
	case *lb.Send:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "run", func(ss *session) answer { return v.t.send(ctx, ss, sendLines(m.Lines), m.Rests) })
	case *lb.Input:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "terminal", func(ss *session) answer { return v.t.write(ctx, ss, m.Bytes) })
	case *lb.Resize:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "terminal", func(ss *session) answer { return v.t.resize(ss, m.Rows, m.Cols) })
	case *lb.Recv:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "run", func(ss *session) answer {
			var r answer
			r, grant = s.read(ctx, ss, m.After, m.MaxWaitMs, false)
			return r
		})
	case *lb.Output:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "terminal", func(ss *session) answer {
			var r answer
			r, grant = s.read(ctx, ss, m.After, m.MaxWaitMs, true)
			return r
		})
	case *lb.PacksHold:
		if !names(inv, m.Owner, m.E) {
			a = refuse("bad_request")
			break
		}
		a = v.t.packs(ctx, v.word, inv, m)
	case *lb.PacksPut:
		if !names(inv, m.Owner, m.E) {
			a = refuse("bad_request")
			break
		}
		a = v.t.packs(ctx, v.word, inv, m)
	}
	s.finish(w, v, a)
	grant.Return()
}

// reached answers a message to one session: refused where its owner or
// epoch is not its header's, or its session is not one of its owner's of
// mode, else as do answers it.
func (s *Service) reached(v *visit, inv lb.Invoke, owner lb.OwnerRef, e uint64, id, mode string, do func(*session) answer) answer {
	if !names(inv, owner, e) {
		return refuse("bad_request")
	}
	ss, code := v.t.reach(v.word, inv, id, mode)
	if code != "" {
		return refuse(code)
	}
	return do(ss)
}

// read answers a recv or an output: the entries past past once there is
// one or the process ended, waiting up to maxWait, then the answering
// count's grant for their cost within the same wait; with no grant by its
// end, no entries and the session as it stands then (dropped, running and
// its end read again). The grant is held until the answer is written.
func (s *Service) read(ctx context.Context, ss *session, past, maxWait uint64, terminal bool) (answer, *count.Grant) {
	clock := s.o.Clock
	end := clock.Now().Add(wireMs(maxWait))
	bound, stopBound := after(clock, wireMs(maxWait))
	defer stopBound()
	var rd reading
	for {
		var ready bool
		var wake <-chan struct{}
		rd, ready, wake = s.bufs.read(ss.out, past, lb.MaxSessionBytes)
		if ready {
			break
		}
		s.o.parked(ctx)
		select {
		case <-wake:
			continue
		case <-bound:
		case <-ctx.Done():
			return answer{}, nil
		}
		break
	}
	var grant *count.Grant
	if rd.cost > 0 {
		var granted bool
		grant, granted = s.room(ctx, int64(rd.cost), end.Sub(clock.Now()))
		if !granted {
			if ctx.Err() != nil {
				return answer{}, nil
			}
			rd, _, _ = s.bufs.read(ss.out, past, lb.MaxSessionBytes)
			rd.entries = nil
		}
	}
	return readAnswer(rd, terminal), grant
}

func readAnswer(rd reading, terminal bool) answer {
	if terminal {
		a := lb.OutputAnswer{Chunks: []lb.Chunk{}, Dropped: rd.dropped, Running: rd.running, ExitCode: rd.exitCode, EndedBy: rd.endedBy}
		for _, e := range rd.entries {
			a.Chunks = append(a.Chunks, lb.Chunk{Seq: e.Seq, Bytes: e.Data})
		}
		return written(lb.WriteOutput(a))
	}
	a := lb.RecvAnswer{Lines: []lb.Line{}, Dropped: rd.dropped, Running: rd.running, ExitCode: rd.exitCode, EndedBy: rd.endedBy}
	for _, e := range rd.entries {
		a.Lines = append(a.Lines, lb.Line{Seq: e.Seq, Text: string(e.Data)})
	}
	return written(lb.WriteRecv(a))
}

func (s *Service) close(w http.ResponseWriter, r *http.Request) {
	v, inv, body := s.invoke(w, r, lb.MaxControlBytes, false)
	if v == nil {
		return
	}
	defer v.done()
	m, rerr := lb.ReadClose(body)
	if rerr != nil {
		s.write(w, refuse(rerr.Refusal()))
		return
	}
	if !names(inv, m.Owner, m.E) {
		s.write(w, refuse("bad_request"))
		return
	}
	s.finish(w, v, v.t.close(v.ctx, v.word, inv, m))
}

// ————— the pool route —————

// pool serves the role's report of a home on the pool wire, a refusal answered
// in this wire's codes.
func (s *Service) pool(w http.ResponseWriter, r *http.Request) {
	p := listener.ServePool(w, r, s.o.Clock.Now(), listener.PoolOptions{Service: lb.Service, Key: s.poolKey, Ask: s.o.Keeper.Ask})
	if p == nil {
		return
	}
	if p.Unencodable != nil {
		s.o.Log.Error("the keeper's report is not one the pool wire carries: %v", p.Unencodable)
	}
	code := "unavailable"
	switch p.Stage {
	case locuspool.Unauthorized:
		code = "unauthorized"
	case locuspool.TooLarge:
		code = "too_large"
	case locuspool.BadBody:
		code = "bad_request"
	}
	s.write(w, refuse(code))
	p.After(w, r)
}
