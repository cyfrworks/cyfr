// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"net/http"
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
	o       Options
	t       *table
	bufs    *buffers
	nonces  *nonces
	count   *count.Count
	poolKey macenvelope.Key
}

// New is the service on o, its jobs and sessions running on ctx, which
// lasts as long as the role.
func New(ctx context.Context, o Options) *Service {
	if o.Clock == nil {
		o.Clock = SystemClock{}
	}
	if o.SessionID == nil {
		o.SessionID = randomSessionID
	}
	bufs := newBuffers(o.Unread)
	s := &Service{o: o, bufs: bufs, t: newTable(ctx, o, bufs), nonces: newNonces(), count: o.Count}
	if !o.Keys.Zero() {
		s.poolKey = o.Keys.PoolKey()
	}
	o.Clock.AfterFunc(sweepEvery, func() { go s.t.sweep() })
	return s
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
	if !ok || s.o.Keys.Zero() {
		s.before(w, "unauthorized")
		return
	}
	h, hash, reason := s.o.Keys.VerifyControl(header, s.now())
	switch {
	case reason != "":
		s.before(w, "unauthorized")
		return
	case h.Boot != s.o.Boot && h.Boot != "-":
		s.before(w, "stale_boot")
		return
	case s.t.passed(h.Generation, h.Seq):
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
	a, wait := s.t.control(h, m)
	if wait != nil {
		s.t.park(r.Context())
		select {
		case a = <-wait:
		case <-r.Context().Done():
			return
		}
	}
	if a.code == "" && m.Type() == "status" {
		grant, ok := s.room(r.Context(), int64(len(a.body)), ms(lb.CloseWaitMs))
		switch {
		case ok:
			defer grant.Return()
		case r.Context().Err() != nil:
			return
		default:
			a = refuse("unavailable")
		}
	}
	s.write(w, a)
}

// room is the answering count's grant of cost within wait on the role's
// clock, or false where none came by its end or the request's.
func (s *Service) room(ctx context.Context, cost int64, wait time.Duration) (*count.Grant, bool) {
	askCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := s.o.Clock.AfterFunc(wait, cancel)
	defer stop.Stop()
	s.t.park(ctx)
	return s.count.Ask(askCtx, cost)
}

// ————— sessions and closes —————

// invoke verifies a session message's or a close's header and its body.
// Before the body, at one instant (nonces.admit): the header under its
// owner version's key and within its window, the service's boot, the
// owner's standing (for a session message), and its nonce, claimed. Then
// the body, its hash and the owner's standing again; a refusal there
// withdraws the claim, so the nonce is recorded once the body proves the
// one hashed. false where it was refused.
func (s *Service) invoke(w http.ResponseWriter, r *http.Request, max int, standing bool) (lb.Invoke, []byte, bool) {
	header, ok := listener.AuthHeader(r)
	if !ok || s.o.Keys.Zero() {
		s.before(w, "unauthorized")
		return lb.Invoke{}, nil, false
	}
	var hash string
	inv, claim, code := s.nonces.admit(s.now, func(now int64) (lb.Invoke, string) {
		inv, h, reason := s.o.Keys.VerifyInvoke(header, now)
		switch {
		case reason != "":
			return inv, "unauthorized"
		case inv.Boot != s.o.Boot:
			return inv, "stale_boot"
		}
		hash = h
		if standing {
			return inv, s.t.ownerCode(inv.Owner)
		}
		return inv, ""
	})
	if code != "" {
		s.before(w, code)
		return lb.Invoke{}, nil, false
	}
	body, ok := s.body(w, r, max)
	if !ok {
		s.nonces.withdraw(claim)
		return lb.Invoke{}, nil, false
	}
	if !lb.VerifyBody(hash, body) {
		s.nonces.withdraw(claim)
		s.write(w, refuse("unauthorized"))
		return lb.Invoke{}, nil, false
	}
	if standing {
		if code := s.t.ownerCode(inv.Owner); code != "" {
			s.nonces.withdraw(claim)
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
	inv, body, ok := s.invoke(w, r, lb.MaxSessionBytes, true)
	if !ok {
		return
	}
	m, rerr := lb.ReadSession(body)
	if rerr != nil {
		s.write(w, refuse(rerr.Refusal()))
		return
	}
	ctx := r.Context()
	var a answer
	var grant *count.Grant
	switch m := m.(type) {
	case *lb.Open:
		if !names(inv, m.Owner, m.E) {
			a = refuse("bad_request")
			break
		}
		a = s.t.open(ctx, inv, m)
	case *lb.Send:
		a = s.reached(inv, m.Owner, m.E, m.Session, "run", func(ss *session) answer { return s.t.send(ctx, ss, sendLines(m.Lines), m.Rests) })
	case *lb.Input:
		a = s.reached(inv, m.Owner, m.E, m.Session, "terminal", func(ss *session) answer { return s.t.write(ctx, ss, m.Bytes) })
	case *lb.Resize:
		a = s.reached(inv, m.Owner, m.E, m.Session, "terminal", func(ss *session) answer { return s.t.resize(ss, m.Rows, m.Cols) })
	case *lb.Recv:
		a = s.reached(inv, m.Owner, m.E, m.Session, "run", func(ss *session) answer {
			var r answer
			r, grant = s.read(ctx, ss, m.After, m.MaxWaitMs, false)
			return r
		})
	case *lb.Output:
		a = s.reached(inv, m.Owner, m.E, m.Session, "terminal", func(ss *session) answer {
			var r answer
			r, grant = s.read(ctx, ss, m.After, m.MaxWaitMs, true)
			return r
		})
	case *lb.PacksHold:
		if !names(inv, m.Owner, m.E) {
			a = refuse("bad_request")
			break
		}
		a = s.t.packs(ctx, inv, m)
	case *lb.PacksPut:
		if !names(inv, m.Owner, m.E) {
			a = refuse("bad_request")
			break
		}
		a = s.t.packs(ctx, inv, m)
	}
	if ctx.Err() != nil && a.code == "" && a.body == nil {
		grant.Return()
		return
	}
	s.write(w, a)
	grant.Return()
}

// reached answers a message to one session: refused where its owner or
// epoch is not its header's, or its session is not one of its owner's of
// mode, else as do answers it.
func (s *Service) reached(inv lb.Invoke, owner lb.OwnerRef, e uint64, id, mode string, do func(*session) answer) answer {
	if !names(inv, owner, e) {
		return refuse("bad_request")
	}
	ss, code := s.t.reach(inv, id, mode)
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
		s.t.park(ctx)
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
	inv, body, ok := s.invoke(w, r, lb.MaxControlBytes, false)
	if !ok {
		return
	}
	m, rerr := lb.ReadClose(body)
	if rerr != nil {
		s.write(w, refuse(rerr.Refusal()))
		return
	}
	if !names(inv, m.Owner, m.E) {
		s.write(w, refuse("bad_request"))
		return
	}
	a := s.t.close(r.Context(), inv, m)
	if r.Context().Err() != nil && a.code == "" && a.body == nil {
		return
	}
	s.write(w, a)
}

// ————— the pool route —————

// pool serves the role's report on the pool wire, a refusal answered in
// this wire's codes.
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
