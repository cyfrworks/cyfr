// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"errors"
	"net/http"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/listener"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// Service is the backends role's service: its handler answers the four
// routes and the pool's.
type Service struct {
	o     Options
	ctx   context.Context
	bufs  *buffers
	count *count.Count
	most  uint64 // the most a read's entries cost: what a home's share allows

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
	if o.Bodies == nil {
		o.Bodies = count.Shared(int64(*locusroles.Backends.Memory.Bodies), int64(*locusroles.Backends.Memory.BodiesShare))
	}
	return &Service{o: o, ctx: ctx, bufs: newBuffers(o.Unread), count: o.Count, most: min(lb.MaxSessionBytes, uint64(o.Count.Share())),
		doors: map[string]*door{}}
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
	s.refuse(w, code)
	listener.CloseAfter(w)
}

// refuse answers a refusal, which holds nothing and is no home's to end: a home
// that is known here no more is told so.
func (s *Service) refuse(w http.ResponseWriter, code string) {
	s.write(context.Background(), w, refuse(code))
}

// write answers a: its body at 200, or its refusal at the code's status. An
// answer its client does not take ends in its own time, or with ctx.
func (s *Service) write(ctx context.Context, w http.ResponseWriter, a answer) {
	status, body := http.StatusOK, a.body
	if a.code != "" {
		status, _ = lb.Status(a.code)
		body = lb.WriteRefusal(a.code)
		if a.held != nil {
			if held, err := lb.WriteCapacity(*a.held); err == nil {
				body = held
			}
		}
	}
	_ = listener.Answer(ctx, w, status, "application/json", body)
}

// none is a, of a wait that ended with its request's context.
func (a answer) none() bool { return a.code == "" && a.body == nil }

// finish answers v with a, or with nothing where a is none, since its caller
// left, and gives back what the request has, held and the room of a, grant, once
// a was taken or could not be: at the latest when v's home is known here no more,
// where an answer under way ends. A request whose home is known here no more by
// the word it was let in on has nothing from then on, and is answered that alone,
// whatever came of it.
func (s *Service) finish(w http.ResponseWriter, v *visit, a answer, grant *count.Grant, held *listener.Held) {
	defer func() { grant.Return(); held.Return() }()
	if code := v.word.refusal(); code != "" {
		grant.Return()
		held.Return()
		s.refuse(w, code)
	} else if !a.none() {
		s.write(v.word.ctx, w, a)
	}
}

// body reads the body of v's request, nil for one of no home's, within max, and
// the room it has, its caller's to give back: false where it was refused, as
// unavailable for one there is no room for, too_large for one declared or run
// past max or that holds more than a home may, and bad_request for one that
// cannot be read. A read that ends with v's home is refused as the home is. One of
// no home's, a health request, says no more than its connection's own buffers
// hold: no room is asked for it.
func (s *Service) body(w http.ResponseWriter, r *http.Request, v *visit, max int) ([]byte, *listener.Held, bool) {
	var body []byte
	var held *listener.Held
	var err error
	gone := ""
	if v == nil {
		body, err = listener.ReadBody(r.Context(), w, r, max)
	} else if body, held, err = listener.TakeBody(v.word.ctx, w, r, s.o.Bodies, v.home, max); err != nil {
		gone = v.word.refusal()
	}
	switch {
	case err == nil:
		return body, held, true
	case gone != "":
		s.before(w, gone)
	case errors.Is(err, listener.ErrDeclared):
		s.before(w, "too_large")
	case errors.Is(err, listener.ErrNoRoom):
		s.before(w, "unavailable")
	case errors.Is(err, listener.ErrOver):
		w.Header().Set("Connection", "close")
		s.refuse(w, "too_large")
		listener.Drain(w, r, max)
	case errors.Is(err, listener.ErrHeavy):
		s.refuse(w, "too_large")
	default:
		s.before(w, "bad_request")
	}
	return nil, nil, false
}

// ————— health —————

func (s *Service) health(w http.ResponseWriter, r *http.Request) {
	body, _, ok := s.body(w, r, nil, lb.MaxHealthBytes)
	if !ok {
		return
	}
	if err := lb.ReadHealth(body); err != nil {
		s.refuse(w, err.Refusal())
		return
	}
	s.write(r.Context(), w, answer{body: lb.WriteHealth()})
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
	body, held, ok := s.body(w, r, v, lb.MaxControlBytes)
	if !ok {
		return
	}
	defer held.Return()
	if !lb.VerifyBody(hash, body) {
		s.refuse(w, "unauthorized")
		return
	}
	m, rerr := lb.ReadControl(body)
	if rerr != nil {
		if rerr.Refusal() == "version" {
			v.release.Do(func() {
				s.o.Log.Warn("%s is of another release, and its programs are not run: bring it and this Locus to the same one", v.home)
			})
		}
		s.refuse(w, rerr.Refusal())
		return
	}
	if (m.Type() == "hello") != (h.Boot == "-") {
		s.refuse(w, "stale_boot")
		return
	}
	a, wait := v.t.control(v.word, h, m, held)
	var grant *count.Grant
	if a.code == "" && toldLater(m) {
		grant, ok = s.room(v, lb.MaxControlBytes, ms(lb.CloseWaitMs))
		switch {
		case ok:
			a, wait = v.t.tell(v.word, m, held)
		case v.ctx.Err() == nil:
			a = refuse("unavailable")
		}
	}
	if wait != nil {
		s.o.parked(v.ctx)
		select {
		case a = <-wait:
		case <-v.ctx.Done():
		}
	}
	s.finish(w, v, a, grant, held)
}

// room is the answering count's grant of cost for an answer of v's, within its
// home's share and wait on the role's clock, or false where none came by its end
// or the request's.
func (s *Service) room(v *visit, cost int64, wait time.Duration) (*count.Grant, bool) {
	ctx, cancel := context.WithCancel(v.ctx)
	defer cancel()
	stop := s.o.Clock.AfterFunc(wait, cancel)
	defer stop.Stop()
	s.o.parked(v.ctx)
	return s.count.AskOf(ctx, v.home, cost)
}

// ————— sessions and closes —————

// invoke lets a session message or a close in and reads it: its visit, its
// header, its body and the room it has, which is its caller's to give back.
// Before the body, at one instant (nonces.admit): the
// header under its owner version's key and within its window, the service's boot,
// the owner's standing (for a session message), and its nonce, claimed. Then
// the body, its hash and the owner's standing again; a refusal there
// withdraws the claim, so the nonce is recorded once the body proves the
// one hashed. The visit is nil where it was refused.
func (s *Service) invoke(w http.ResponseWriter, r *http.Request, max int, standing bool) (*visit, lb.Invoke, []byte, *listener.Held) {
	header, ok := listener.AuthHeader(r)
	if !ok {
		s.before(w, "unauthorized")
		return nil, lb.Invoke{}, nil, nil
	}
	now := s.now()
	home, reason := lb.HomeOfInvoke(header, now)
	if reason != "" {
		s.before(w, "unauthorized")
		return nil, lb.Invoke{}, nil, nil
	}
	v, code := s.enters(r.Context(), home, func(keys lb.Keys) bool {
		_, _, reason := keys.VerifyInvoke(header, now)
		return reason == ""
	})
	if code != "" {
		s.before(w, code)
		return nil, lb.Invoke{}, nil, nil
	}
	inv, body, held, ok := s.admitted(w, r, v, header, now, max, standing)
	if !ok {
		v.done()
		return nil, lb.Invoke{}, nil, nil
	}
	return v, inv, body, held
}

func (s *Service) admitted(w http.ResponseWriter, r *http.Request, v *visit, header string, now int64, max int, standing bool) (lb.Invoke, []byte, *listener.Held, bool) {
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
		return lb.Invoke{}, nil, nil, false
	}
	body, held, ok := s.body(w, r, v, max)
	if !ok {
		v.nonces.withdraw(claim)
		return lb.Invoke{}, nil, nil, false
	}
	code = ""
	if !lb.VerifyBody(hash, body) {
		code = "unauthorized"
	} else if standing {
		code = v.t.ownerCode(v.word, inv.Owner)
	}
	if code != "" {
		v.nonces.withdraw(claim)
		held.Return()
		s.refuse(w, code)
		return lb.Invoke{}, nil, nil, false
	}
	return inv, body, held, true
}

// names is whether a body's owner and epoch are its header's.
func names(inv lb.Invoke, owner lb.OwnerRef, e uint64) bool {
	return owner.Athanor == inv.Athanor && owner.Server == inv.Server && e == inv.Epoch
}

func (s *Service) session(w http.ResponseWriter, r *http.Request) {
	v, inv, body, held := s.invoke(w, r, lb.MaxSessionBytes, true)
	if v == nil {
		return
	}
	defer v.done()
	defer held.Return()
	m, rerr := lb.ReadSession(body)
	if rerr != nil {
		s.refuse(w, rerr.Refusal())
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
		a = v.t.open(ctx, v.word, inv, m, held)
	case *lb.Send:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "run", func(ss *session) answer { return v.t.send(ctx, ss, sendLines(m.Lines), m.Rests, held) })
	case *lb.Input:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "terminal", func(ss *session) answer { return v.t.write(ctx, ss, m.Bytes, held) })
	case *lb.Resize:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "terminal", func(ss *session) answer { return v.t.resize(ss, m.Rows, m.Cols) })
	case *lb.Recv:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "run", func(ss *session) answer {
			var r answer
			r, grant = s.read(v, ss, m.After, m.MaxWaitMs, false)
			return r
		})
	case *lb.Output:
		a = s.reached(v, inv, m.Owner, m.E, m.Session, "terminal", func(ss *session) answer {
			var r answer
			r, grant = s.read(v, ss, m.After, m.MaxWaitMs, true)
			return r
		})
	case *lb.PacksHold:
		if !names(inv, m.Owner, m.E) {
			a = refuse("bad_request")
			break
		}
		a = v.t.packs(ctx, v.word, inv, m, held)
	case *lb.PacksPut:
		if !names(inv, m.Owner, m.E) {
			a = refuse("bad_request")
			break
		}
		a = v.t.packs(ctx, v.word, inv, m, held)
	}
	s.finish(w, v, a, grant, held)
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

// read answers a recv or an output of v's: the entries past past once there is
// one or the process ended, waiting up to maxWait, as many as a home's share of
// the answering count allows, once the count has room for their cost within the
// same wait; with none by its end, no entries and the session as it stands then
// (dropped, and its end once nothing is left to give). The entries are taken once
// there is room for them, so a reader that waits holds none that the buffer has
// let go of. The grant is held until the answer is written.
func (s *Service) read(v *visit, ss *session, past, maxWait uint64, terminal bool) (answer, *count.Grant) {
	clock := s.o.Clock
	end := clock.Now().Add(wireMs(maxWait))
	bound, stopBound := after(clock, wireMs(maxWait))
	defer stopBound()
	for {
		rd, ready, wake := s.bufs.read(ss.out, past, s.most)
		if !ready {
			s.o.parked(v.ctx)
			select {
			case <-wake:
				continue
			case <-bound:
			case <-v.ctx.Done():
				return answer{}, nil
			}
			rd, _, _ = s.bufs.read(ss.out, past, s.most)
		}
		cost := rd.cost
		if cost == 0 {
			return s.readAnswer(ss, rd, terminal), nil
		}
		rd = reading{}
		grant, granted := s.room(v, int64(cost), end.Sub(clock.Now()))
		switch {
		case granted:
			if rd, _, _ = s.bufs.read(ss.out, past, cost); rd.cost <= cost {
				return s.readAnswer(ss, rd, terminal), grant
			}
			grant.Return() // the first is another, which costs more
		case v.ctx.Err() != nil:
			return answer{}, nil
		default:
			return s.readAnswer(ss, s.bufs.stands(ss.out, past), terminal), nil
		}
	}
}

// readAnswer is what a reader of ss is told of rd: a line reader also what the
// process wrote of its errors once it is over, and of a kept program no word of
// them, which may be the person's own.
func (s *Service) readAnswer(ss *session, rd reading, terminal bool) answer {
	if terminal {
		a := lb.OutputAnswer{Chunks: []lb.Chunk{}, Dropped: rd.dropped, RefusedHosts: rd.refused, Running: rd.running, ExitCode: rd.exitCode, EndedBy: rd.endedBy}
		for _, e := range rd.entries {
			a.Chunks = append(a.Chunks, lb.Chunk{Seq: e.Seq, Bytes: e.Data})
		}
		return written(lb.WriteOutput(a))
	}
	a := lb.RecvAnswer{Lines: []lb.Line{}, Dropped: rd.dropped, RefusedHosts: rd.refused, Running: rd.running, ExitCode: rd.exitCode, EndedBy: rd.endedBy}
	for _, e := range rd.entries {
		a.Lines = append(a.Lines, lb.Line{Seq: e.Seq, Text: string(e.Data)})
	}
	switch {
	case rd.running:
	case ss.program.Home == "kept":
		a.StderrBytes = rd.stderrBytes
	default:
		a.StderrTail = rd.stderr.End(ss.out.secrets)
	}
	return written(lb.WriteRecv(a))
}

func (s *Service) close(w http.ResponseWriter, r *http.Request) {
	v, inv, body, held := s.invoke(w, r, lb.MaxControlBytes, false)
	if v == nil {
		return
	}
	defer v.done()
	defer held.Return()
	m, rerr := lb.ReadClose(body)
	if rerr != nil {
		s.refuse(w, rerr.Refusal())
		return
	}
	if !names(inv, m.Owner, m.E) {
		s.refuse(w, "bad_request")
		return
	}
	s.finish(w, v, v.t.close(v.ctx, v.word, inv, m), nil, held)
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
	s.refuse(w, code)
	p.After(w, r)
}
