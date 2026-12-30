// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const (
	// terminalBound is how long a build's terminal line may take to write
	// past its deadline, and a line handed once the deadline has passed
	// from its write.
	terminalBound = 5 * time.Second
	// cancelLog is how long a build whose client left may go unreleased
	// before that is logged, once.
	cancelLog = 15 * time.Second
)

// Nonces are the nonces the listener has seen of each home within its header
// window (role.Nonces).
type Nonces interface {
	Fresh(home, nonce string, now int64) bool
}

// ServiceOptions are what the builds service is made with.
type ServiceOptions struct {
	// Keys are what the homes are known by here: of each, the key its build
	// requests are verified with (builderprotocol).
	Keys *homekeys.Keys
	// TimeoutMs is a build's ceiling (LOCUS_BUILDS_TIMEOUT_MS), and Cap
	// how many builds run at once (LOCUS_BUILDS_MAX_CONCURRENT).
	TimeoutMs uint64
	Cap       int
	// CargoSeed is the Cargo home a Rust build starts from, "" for none.
	CargoSeed string
	// Keeper runs the builds, Count is the role's answering count, Bodies its
	// count of what the homes' requests say, each home within its share, nil for
	// the role's own (locusroles.Builds), and Nonces the listener's table.
	Keeper Keeper
	Count  *count.Count
	Bodies *count.Count
	Nonces Nonces
	Log    Logger
	// Now is the listener's clock, which a header's window and a build's
	// budget are read against: time.Now, or a test's.
	Now func() time.Time
}

// Service is the builds service: its listener (Handler) and the owners of
// its builds, one a build, each started by the handler that read its
// request and holding the build's place, slot, grant, spawn and every line
// it makes. Its handlers hold nothing.
//
// It builds for every home that is known here, each request under the key the
// keeper has of its home as it comes, and a build lasts no longer than its home
// is known by that key (whileKnown).
type Service struct {
	o          ServiceOptions
	slots      slots
	toolchains map[string]builderprotocol.Toolchain
}

// NewService initializes the builds service and probes the image's toolchains for
// its health replies.
func NewService(ctx context.Context, o ServiceOptions) (*Service, error) {
	toolchains, err := probeToolchains(ctx)
	if err != nil {
		return nil, err
	}
	if o.Now == nil {
		o.Now = time.Now
	}
	if o.Bodies == nil {
		o.Bodies = count.Shared(int64(*locusroles.Builds.Memory.Bodies), int64(*locusroles.Builds.Memory.BodiesShare))
	}
	return &Service{o: o, slots: slots{cap: o.Cap}, toolchains: toolchains}, nil
}

// poolKey is the pool key of home here, as the keeper knows it now.
func (s *Service) poolKey(ctx context.Context, home string) (macenvelope.Key, error) {
	known, err := s.o.Keys.Of(ctx, home)
	return locuspool.HeldPoolKey(builderprotocol.Service, known.Key), err
}

// unknownHome is why a build ends whose home is known here no more by the key
// its request verified under.
type unknownHome struct{ why string }

func (u *unknownHome) Error() string {
	return "builds: the build's home is known here no more: " + u.why
}

// isUnknownHome is whether ctx, one of whileKnown's, is over for that.
func isUnknownHome(ctx context.Context) bool {
	var u *unknownHome
	return errors.As(context.Cause(ctx), &u)
}

// whileKnown is ctx, a request's, for as long as its home is known here by the
// key the request verified under, as known says it was then: it ends for an
// *unknownHome once the home's file is gone or says another, or nobody could say
// for too long (homekeys.Keys.Until), and what the request runs with it. stop is
// its end too, and the watch's.
func (s *Service) whileKnown(ctx context.Context, home string, known homekeys.Known) (_ context.Context, stop func()) {
	ctx, end := context.WithCancelCause(ctx)
	go func() {
		if why := s.o.Keys.Until(ctx, home, known); why != "" {
			end(&unknownHome{why})
		}
	}()
	return ctx, func() { end(nil) }
}

// build is a read build request of home's, its budget fixed and its deadline
// the instant that budget ends, on this machine's monotonic clock.
type build struct {
	home     string
	req      builderprotocol.Request
	budgetMs uint64
	deadline time.Time
}

// budgetOf is a build's budget as its request arrives at now (Unix ms): the
// time to its deadline, a whole number of any size, or ceiling, whichever
// is less; 0 for a deadline already passed.
func budgetOf(deadline string, now int64, ceiling uint64) uint64 {
	d, err := strconv.ParseInt(deadline, 10, 64)
	switch {
	case err != nil:
		// Past 64 bits: the wire's deadline is digits alone.
		return ceiling
	case d <= now:
		return 0
	}
	return min(uint64(d-now), ceiling)
}

// line is one thing a build's owner hands its handler, answered on taken
// once the socket took it or could not.
type line struct {
	// status is the answer's, for its first line: a refusal's, the one
	// line of the answer; 200 for the stream's opening, which carries
	// none. Every later line is the stream's, at 0.
	status int
	// class is a refusal's, which the handler logs.
	class string
	bytes []byte
	// terminal is the build's last line, written within terminalBound
	// past the deadline.
	terminal bool
	taken    chan error
}

// errClientGone is a line not taken: its client is gone.
var errClientGone = errors.New("builds: the build's client is gone")

// hander hands a build's lines to its handler: each once the last was
// taken, and none once ctx, the build's, has ended.
type hander struct {
	ctx context.Context
	out chan<- line
}

// hand sends l and waits for its answer: nil once the socket took it,
// the write's error, or errClientGone once ctx ended first.
func (h hander) hand(l line) error {
	l.taken = make(chan error, 1)
	select {
	case h.out <- l:
	case <-h.ctx.Done():
		return errClientGone
	}
	select {
	case err := <-l.taken:
		return err
	case <-h.ctx.Done():
		return errClientGone
	}
}

// own is a build's owner, in order: the place, made for the request's athanor
// of its home; prepare; the slot, taken or refused at once; the stream's
// opening; room in the count; the run; the terminal line. Its context is the
// request's while its home is known (whileKnown), which its client's leaving
// and its handler's return, for any reason, end; the deadline is b's own instant,
// never folded into it, so a client gone and a spent budget never read
// alike. It gives back what it holds on every path, in this order: the
// place no spawn named dropped (Run drops its own), the grant returned
// once the terminal line was taken or could not be, and the slot last,
// once Run has returned, which is at the keeper's released, or once the
// place was dropped. It recovers its own panic: outside Run it holds no
// spawn, so what it holds goes back and the stream ends with no terminal
// line, one line logged of the panic's type; Run recovers its own.
func (s *Service) own(ctx context.Context, b build, out chan<- line) {
	h := hander{ctx: ctx, out: out}
	var (
		place string
		ran   bool // Run was called: the place is Run's
		grant *count.Grant
		slot  bool
	)
	defer func() {
		if p := recover(); p != nil {
			s.o.Log.Error("a build's owner failed: %T", p)
		}
		if place != "" && !ran {
			s.o.Keeper.Drop(place)
		}
		grant.Return()
		if slot {
			s.slots.give()
		}
		close(out)
	}()
	id, placed, err := Place(ctx, s.o.Keeper, locushomes.In(b.home, b.req.AthanorID), s.o.Log)
	if err != nil {
		s.refuse(h, err)
		return
	}
	place = id
	prepare, cancel := context.WithDeadline(ctx, b.deadline)
	plan, err := Prepare(prepare, b.req, Options{CargoSeed: s.o.CargoSeed})
	cancel()
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) && ctx.Err() == nil {
			err = &Refused{builderprotocol.Timeout(b.budgetMs)}
		}
		s.refuse(h, err)
		return
	}
	if !s.slots.take() {
		s.refuse(h, &Refused{builderprotocol.Capacity(uint64(s.o.Cap))})
		return
	}
	slot = true
	if h.hand(line{status: http.StatusOK}) != nil {
		return
	}
	var built Built
	grant, err = s.room(ctx, b)
	if err == nil {
		ran = true
		built, err = s.run(ctx, h, plan, id, placed, b)
	}
	s.terminal(h, built, err)
}

// refuse hands err, a refusal made before the stream opened, as the one
// line of the answer at its class's status; a client gone, or a build
// ended unanswered, is handed nothing.
func (s *Service) refuse(h hander, err error) {
	var refused *Refused
	if !errors.As(err, &refused) {
		return
	}
	if l, ok := s.encodeRefusal(refused.Refusal); ok {
		_ = h.hand(line{status: refused.Refusal.Status(), class: refused.Refusal.Class(), bytes: l})
	}
}

// room is the build's one grant of HeldBytes from the count, asked in
// arrival order until its deadline: a deadline past, already or before
// room came, is its timeout, and ctx's end answers nothing.
func (s *Service) room(ctx context.Context, b build) (*count.Grant, error) {
	if !time.Now().Before(b.deadline) {
		return nil, &Refused{builderprotocol.Timeout(b.budgetMs)}
	}
	wait, cancel := context.WithDeadline(ctx, b.deadline)
	defer cancel()
	g, ok := s.o.Count.Ask(wait, HeldBytes)
	switch {
	case ok:
		return g, nil
	case ctx.Err() != nil:
		return nil, &Unanswered{}
	}
	return nil, &Refused{builderprotocol.Timeout(b.budgetMs)}
}

// run runs the build (Run), each of its lines handed through h. A client
// that leaves meanwhile, or a home that is known here no more, is logged, and
// its build, which Run releases with no grace, logged once more if it has not
// ended within cancelLog, from a timer that cannot fire once Run has returned.
func (s *Service) run(ctx context.Context, h hander, plan *Plan, place string, placed Placed, b build) (Built, error) {
	var (
		mu       sync.Mutex
		returned bool
		timer    *time.Timer
	)
	stop := context.AfterFunc(ctx, func() {
		mu.Lock()
		defer mu.Unlock()
		if returned {
			return
		}
		if isUnknownHome(ctx) {
			s.o.Log.Warn("%v; the build is released with no grace", context.Cause(ctx))
		} else {
			s.o.Log.Warn("a build's client left; the build is released with no grace")
		}
		timer = time.AfterFunc(cancelLog, func() {
			mu.Lock()
			defer mu.Unlock()
			if !returned {
				s.o.Log.Error("a cancelled build has not ended within %d ms; its slot is held until cyfr-locus releases it",
					cancelLog.Milliseconds())
			}
		})
	})
	defer func() {
		stop()
		mu.Lock()
		returned = true
		if timer != nil {
			timer.Stop()
		}
		mu.Unlock()
	}()
	return Run(ctx, s.o.Keeper, plan, RunOptions{
		Place: place, MemoryBytes: placed.MemoryBytes, Deadline: b.deadline, BudgetMs: b.budgetMs,
		Cap: uint64(s.o.Cap), Log: s.o.Log,
		Hand: func(l []byte) error { return h.hand(line{bytes: l}) },
	})
}

// terminal hands the build's terminal line: its result, or the refusal it
// ended with, logged by its class; a build ended unanswered has none.
func (s *Service) terminal(h hander, built Built, err error) {
	var refused *Refused
	switch {
	case err == nil:
		l, rerr := builderprotocol.EncodeResult(built.Language, built.TargetType, built.Outputs)
		if rerr != nil {
			s.o.Log.Error("a build's result is not one the wire carries: %s", rerr.Kind)
			return
		}
		_ = h.hand(line{bytes: l, terminal: true})
	case errors.As(err, &refused):
		s.o.Log.Warn("a build ended refused: %s", refused.Refusal.Class())
		if l, ok := s.encodeRefusal(refused.Refusal); ok {
			_ = h.hand(line{bytes: l, terminal: true})
		}
	}
}

// encodeRefusal is r's line, its sentence cut to the wire's bound.
func (s *Service) encodeRefusal(r builderprotocol.Refusal) ([]byte, bool) {
	l, err := builderprotocol.EncodeRefusal(builderprotocol.Bounded(r))
	if err != nil {
		s.o.Log.Error("a %s refusal is not one the wire carries: %s", r.Class(), err.Kind)
		return nil, false
	}
	return l, true
}
