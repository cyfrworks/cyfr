// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net"
	"sync"
	"syscall"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// soon is when it is worth asking again for what is over in a moment, and
	// later for what somebody has to see to.
	soon  = time.Second
	later = time.Minute
	// mostVisits is how many connections one home is given at once. It
	// closes any past those one peer may have, and one that was closed here
	// is the home's until it has seen that: so a few are left for those.
	mostVisits = control.MaxPeerConnections - 16
	// silentFor is how long a home that says nothing any more has to be gone
	// as well. Its pipe ends a moment before it does.
	silentFor = time.Second
)

// Home is one home of the node.
type Home struct {
	node *Node
	// row is the home as it was read or made. What changes of it is below.
	row store.Home

	mu    sync.Mutex
	state store.State
	// life is the home's from its waking until it is closed again, and nil
	// while it is not awake.
	life *life
	// visits are the connections it has through this node.
	visits int
	// rests is whether the last it said is that it is idle, and since when it
	// may have been quiet.
	rests bool
	since time.Time

	// failures are the openings in a row that ended with a fault, or came to
	// nothing. No request opens the home before notBefore, or while it is
	// reported, which only an operator ends. again opens it by itself.
	failures  int
	notBefore time.Time
	reported  bool
	again     *time.Timer
}

// life is one opening of a home. One goroutine (live) takes it all the way.
type life struct {
	// Closed when the home is open, when it is told to end, and when nothing
	// of it is left.
	opened, dismissed, over chan struct{}
	// stirred has the goroutine look at whether the home is quiet.
	stirred chan struct{}

	// These two are the home's mu's: whether dismissed is closed, and the
	// process, which is there once the home is open.
	told    bool
	process Process

	// These are set before over is closed: why it did not end as it was told
	// to, if it did not, and what to say to whom it did not open for.
	why     error
	refused *Refused
}

// Visit is one connection to an open home. The home is not drained for being
// quiet until Leave, which closes it too.
type Visit struct {
	// Home is the home's id.
	Home  string
	Conn  net.Conn
	Leave func()
}

func (h *Home) enter(ctx context.Context) (Visit, error) {
	for wakes := 0; ; {
		h.mu.Lock()
		switch h.state {
		case store.Open:
			now, refused := h.life, h.visit()
			h.mu.Unlock()
			if refused != nil {
				return Visit{}, refused
			}
			conn, err := now.process.Dial(ctx)
			if err == nil {
				return Visit{Home: h.row.ID, Conn: conn, Leave: sync.OnceFunc(func() {
					_ = conn.Close()
					h.leave()
				})}, nil
			}
			h.leave()
			// Nothing was asked of it yet, so it may be asked anew.
			if err := now.ends(ctx); err != nil {
				return Visit{}, err
			}
			continue
		case store.Closed:
			refused := h.shut()
			if refused == nil && wakes == 2 {
				// It opens, and is gone before anybody is in.
				refused = &Refused{"the home does not stay open", soon}
			}
			if refused == nil {
				refused = h.wake()
			}
			if refused != nil {
				h.mu.Unlock()
				return Visit{}, refused
			}
			wakes++
		case store.Waking, store.Draining:
		case store.Removed:
			h.mu.Unlock()
			return Visit{}, ErrUnknown
		default:
			h.mu.Unlock()
			return Visit{}, &Refused{"the home is not to be opened now", later}
		}
		state, now := h.state, h.life
		h.mu.Unlock()
		if err := now.wait(ctx, state); err != nil {
			return Visit{}, err
		}
	}
}

// wait answers once a home that was in state is open, or closed again. It is
// refused where it did not open.
func (l *life) wait(ctx context.Context, state store.State) error {
	opened := l.opened
	if state == store.Draining {
		opened = nil // Which it was before.
	}
	select {
	case <-opened:
		return nil
	case <-l.over:
	case <-ctx.Done():
		return ctx.Err()
	}
	select {
	case <-l.opened:
		return nil // And has ended since.
	default:
		return l.refused
	}
}

// ends waits for the end of a home that was open and takes no connection. It
// is told to end meanwhile, or it did by itself a moment ago and that is yet
// to be seen. One that is neither is refused.
func (l *life) ends(ctx context.Context) error {
	given, dismissed := time.After(soon), l.dismissed
	for {
		select {
		case <-l.over:
			return nil
		case <-dismissed:
			given, dismissed = nil, nil // It has as long as any home that drains.
		case <-given:
			return &Refused{"the home takes no connection", soon}
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

// visit has a place for one more connection to the home, which is open. It
// is called with mu.
func (h *Home) visit() *Refused {
	if h.visits == mostVisits {
		return &Refused{"the home has as many connections as it takes", soon}
	}
	h.visits++
	return nil
}

func (h *Home) leave() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.visits--
	if h.visits == 0 && h.life != nil {
		h.since = time.Now()
		select {
		case h.life.stirred <- struct{}{}:
		default: // It is to look already.
		}
	}
}

// shut is why no request opens the home, which is closed. It is called with
// mu.
func (h *Home) shut() *Refused {
	if h.reported {
		return &Refused{"the home cannot open until its operator has seen to it", later}
	}
	if wait := time.Until(h.notBefore); wait > 0 {
		return &Refused{"the home ended with a fault, and is started again later", wait}
	}
	return nil
}

// wake begins a life of the home, which is closed. It is called with mu.
func (h *Home) wake() *Refused {
	if refused := h.node.place(); refused != nil {
		return refused
	}
	h.stay()
	h.life = &life{
		opened: make(chan struct{}), dismissed: make(chan struct{}), over: make(chan struct{}),
		stirred: make(chan struct{}, 1),
	}
	h.to(Asked)
	go h.live(h.life)
	return nil
}

// stay has the home not open by itself. It is called with mu.
func (h *Home) stay() {
	if h.again != nil {
		h.again.Stop()
		h.again = nil
	}
}

// to moves the home. It is called with mu, for an event that moves a home in
// its state.
func (h *Home) to(event Event) {
	next, moves := Next(h.state, event)
	if !moves {
		panic(fmt.Sprintf("a home that is %s was %s", h.state, event))
	}
	h.state = next
}

func (h *Home) open(ctx context.Context) error {
	h.mu.Lock()
	h.reported, h.notBefore = false, time.Time{}
	h.mu.Unlock()
	visit, err := h.enter(ctx)
	if err == nil {
		visit.Leave()
	}
	return err
}

func (h *Home) close(ctx context.Context) error {
	h.mu.Lock()
	h.stay()
	now := h.life
	if now != nil {
		h.dismiss(now)
	}
	h.mu.Unlock()
	if now == nil {
		return nil
	}
	select {
	case <-now.over:
		return now.why
	case <-ctx.Done():
		return ctx.Err()
	}
}

// dismiss has the life end, which lets nobody in from here on. It is called
// with mu.
func (h *Home) dismiss(now *life) {
	if now.told {
		return
	}
	now.told = true
	if h.state == store.Open {
		h.to(Dismissed)
	}
	close(now.dismissed)
}

// live takes the home through one life: from its waking until nothing of it
// is left and it is closed.
func (h *Home) live(now *life) {
	end := h.run(now)
	log := h.node.Log.With("home", h.row.ID)
	if err := h.node.Rows.Closed(h.row.ID, end.said); err != nil {
		// It is closed whatever the row says, which is read as closed.
		log.Error("a home's end was not written", "why", err)
	}
	switch {
	case end.why == nil:
		log.Info("closed")
	case end.then == control.Report:
		log.Error("closed, until an operator opens it", "why", end.why)
	default:
		log.Warn("closed", "why", end.why, "then", end.then)
	}

	h.mu.Lock()
	h.to(Ended)
	h.life, h.rests = nil, false
	switch end.then {
	case control.Wait:
		h.failures = 0
	case control.BackOff:
		if end.stood >= longestBackOff {
			h.failures = 0 // It was well in between.
		}
		h.failures++
		h.notBefore = time.Now().Add(backOff(h.failures))
	case control.Retry:
		h.failures++
		h.openAgain(backOff(h.failures))
	case control.Report:
		h.reported = true
	}
	now.why, now.refused = end.why, h.shut()
	if now.refused == nil {
		now.refused = &Refused{"the home did not open", soon}
	}
	<-h.node.places
	h.mu.Unlock()
	close(now.over)
}

// openAgain has the home open by itself after a while, if nothing has opened
// it or closed it by then. It is called with mu.
func (h *Home) openAgain(after time.Duration) {
	var timer *time.Timer
	timer = time.AfterFunc(after, func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		if h.again != timer {
			return
		}
		if h.wake() != nil {
			h.openAgain(after)
		}
	})
	h.again = timer
}

// ending is how one life of a home ended.
type ending struct {
	then control.Then
	// why is nil when the home was told to end and did so cleanly.
	why  error
	said store.Said
	// stood is how long it was open.
	stood time.Duration
}

// run starts the home's process and answers once it is gone.
func (h *Home) run(now *life) (end ending) {
	node, id, began := h.node, h.row.ID, time.Now()
	if err := node.Rows.Move(id, store.Waking); err != nil {
		return ending{then: control.BackOff, why: fmt.Errorf("its waking was not written: %w", err)}
	}
	process, err := node.Machine.Start(h.row)
	if err != nil {
		return ending{then: control.BackOff, why: fmt.Errorf("it did not start: %w", err)}
	}
	ctx, done := context.WithCancel(context.Background())
	defer done()

	var (
		// broken is why it is ended that did not end by itself, or not well.
		broken     error
		activation string
		opened     time.Time
		answered   = make(chan error, 1)
		lines      = process.Lines()
		dismissed  = now.dismissed
		awake      = time.NewTimer(node.WakeWithin)
		quiet      = time.NewTimer(node.Quiet)
		silent     <-chan time.Time
		drained    <-chan time.Time
	)
	defer awake.Stop()
	defer quiet.Stop()
	breaks := func(why error) {
		if broken == nil {
			broken = why
		}
		h.mu.Lock()
		h.dismiss(now)
		h.mu.Unlock()
	}
	for running := true; running; {
		if wait, rests := h.quietFor(); rests {
			quiet.Reset(wait)
		} else {
			quiet.Stop()
		}
		select {
		case line, more := <-lines:
			switch {
			case !more && process.Unheard() != nil:
				lines = nil
				breaks(process.Unheard())
			case !more:
				lines, silent = nil, time.After(silentFor)
			case line.Kind == control.Ready:
				activation = line.Activation
				go func() { answered <- process.Answers(ctx) }()
			default:
				h.hears(line, &end.said)
			}
		case err := <-answered:
			if err == nil {
				err = node.Rows.Opened(id, activation)
			}
			if err != nil {
				breaks(fmt.Errorf("it was not opened: %w", err))
			} else if h.opens(now, process) {
				opened = time.Now()
				awake.Stop()
				node.Log.Info("opened", "home", id, "after_ms", opened.Sub(began).Milliseconds())
			}
		case <-awake.C:
			broken = errors.Join(broken, fmt.Errorf("it was not open within %s", node.WakeWithin))
			process.Kill()
		case <-quiet.C:
			h.rested(now)
		case <-now.stirred:
		case <-silent:
			breaks(errors.New("it closed its status pipe, and went on"))
		case <-dismissed:
			dismissed = nil
			awake.Stop()
			if !opened.IsZero() {
				if err := node.Rows.Move(id, store.Draining); err != nil {
					// It ends all the same: a node that stops leaves none behind.
					node.Log.Error("a home's draining was not written", "home", id, "why", err)
				}
			}
			process.Terminate()
			drained = time.After(node.DrainWithin)
		case <-drained:
			broken = errors.Join(broken, fmt.Errorf("it did not drain within %s", node.DrainWithin))
			process.Kill()
		case <-process.Ended():
			running = false
		}
	}
	// What it said last is in the pipe still.
	if lines != nil {
		for line := range lines {
			h.hears(line, &end.said)
		}
		if broken == nil {
			broken = process.Unheard()
		}
	}
	if !opened.IsZero() {
		end.stood = time.Since(opened)
	}
	h.mu.Lock()
	told := now.told
	h.mu.Unlock()
	exit := process.Exit()
	if told && opened.IsZero() && exit.Signal == syscall.SIGTERM {
		exit = control.Exit{} // It was told before it could listen, and did end.
	}
	end.then = exit.Then()
	switch {
	case broken != nil:
		end.why = fmt.Errorf("%w, and ended %s", broken, exit)
		if end.then == control.Wait {
			end.then = control.BackOff
		}
	case !told || end.then != control.Wait:
		end.why = fmt.Errorf("it ended %s", exit)
	}
	if told && end.then == control.Retry {
		end.then = control.Wait // Nobody asks for it any more.
	}
	return end
}

// opens lets people in, unless the home was told to end meanwhile.
func (h *Home) opens(now *life, process Process) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if now.told {
		return false
	}
	now.process, h.since = process, time.Now()
	h.to(Answered)
	close(now.opened)
	return true
}

// hears takes what the home says of its work, and keeps what it said last of
// when it is due. That is written down once the home is closed: every home's
// row is in one file, which none is to keep busy.
func (h *Home) hears(line control.Line, said *store.Said) {
	h.mu.Lock()
	h.rests, h.since = line.Kind == control.Idle, time.Now()
	h.mu.Unlock()
	if line.Kind == control.Busy {
		return
	}
	said.Generation = line.Generation
	said.NextWake = new(sql.Null[int64])
	if line.NextWake != nil {
		*said.NextWake = sql.Null[int64]{V: *line.NextWake, Valid: true}
	}
}

// quiet is whether the home is quiet, and how long it has to be yet before
// it is drained. It is called with mu.
func (h *Home) quiet() (time.Duration, bool) {
	return time.Until(h.since.Add(h.node.Quiet)), h.state == store.Open && h.rests && h.visits == 0
}

func (h *Home) quietFor() (time.Duration, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.quiet()
}

// rested dismisses the home if it was quiet for long enough. Whoever comes
// at the same moment is in before that, or waits for it to be over.
func (h *Home) rested(now *life) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if wait, rests := h.quiet(); rests && wait <= 0 {
		h.dismiss(now)
	}
}
