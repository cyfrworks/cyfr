// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net"
	"net/netip"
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
	// mostVisits is how many connections one life of a home is given at once.
	// The home closes any past those one peer may have, and one that was
	// closed here is the home's until it has seen that: so a few are left for
	// those.
	mostVisits = control.MaxPeerConnections - 16
	// mostSockets is how many of those may be WebSockets, which stay for as
	// long as somebody has the home before them, and mostRequestsOfAClient how
	// many may be what one client asks and is not answered yet. Whoever has all
	// of both leaves the last eighth to what others ask.
	mostSockets           = mostVisits * 5 / 8
	mostRequestsOfAClient = mostVisits / 4
	// silentFor is how long a home that says nothing any more has to be gone
	// as well. Its pipe ends a moment before it does.
	silentFor = time.Second
	// tellerStopsWithin is how long a teller has to end once its home has,
	// and tellerAgainAfter how long after one that did not end for being idle
	// the next is started.
	tellerStopsWithin = 10 * time.Second
	tellerAgainAfter  = time.Second
	// leaseFor is how long a home's lease stands that nobody gave back or
	// renews any more, as crates/arca has it.
	leaseFor = 15 * time.Second
	// savesAhead is how often at once a home that says anew when it is due has
	// that written down as it says so, and saveEach how often it has once it did
	// so many times: every home's row is in one file, which none is to keep
	// busy.
	savesAhead = 10
	saveEach   = time.Second
	// fetchWithin is the extra time a replicated home has to fetch its file
	// or finish a copy before serving.
	fetchWithin = 30 * time.Minute
	// lookAtClock is the longest a home that is due waits without a look at
	// the clock, and placeAgain how long after there was no place for it.
	lookAtClock = time.Hour
	placeAgain  = 5 * time.Second
)

// Home is one home of the node. What changes of it is its mu's, and changes
// in one step with its row: a state is on the disk before the home is in it,
// and before anything is done that comes of it.
type Home struct {
	node *Node
	// row is the home as it was read or made.
	row store.Home

	mu    sync.Mutex
	state store.State
	// life is the home's from its waking until it is closed again, and nil
	// while it is not awake.
	life *life

	// failures are the openings in a row that ended with a fault, or came to
	// nothing. No request opens the home before notBefore, or while it is
	// reported, which only an operator ends.
	failures  int
	notBefore time.Time
	reported  bool
	// declared is a home whose restore is declared, and that has not opened
	// since: what is made in it before that, the restore takes away.
	declared bool
	// held is a home whose files were put back, and whose restore is not declared.
	held bool
	// replicated is a home that is kept in object storage as well.
	replicated bool
	// why is how it ended last, where that was not well, and leased how long
	// its lease may stand that it did not give back then.
	why    error
	leased lease

	// again opens the home by itself: where it retries, at notBefore, and
	// where something of its own is due, then. due is that as it is written
	// down, open or closed, and last when it was closed.
	again   *time.Timer
	retries bool
	due     sql.Null[int64]
	last    time.Time

	// standby is the node that the home is told stands by for it, or empty.
	standby string

	// stirs is closed as the home comes to another state, or was somebody's who had
	// it aside, and is another then.
	stirs chan struct{}

	// asking has room for one at a time: whoever asks the home's teller what it
	// keeps, while that may serve.
	asking chan struct{}

	// aside is closed once an operator is done with the home, and nil while
	// none has it. Nobody opens it meanwhile.
	aside chan struct{}
}

// life is one opening of a home. One goroutine (live) takes it all the way,
// and whoever is connected to the home is connected to this and to no other.
type life struct {
	// Closed when the home is open, when it is told to end, and when nothing
	// of it is left.
	opened, dismissed, over chan struct{}
	// stirred has the goroutine look at whether the home is quiet.
	stirred chan struct{}
	// deadline is when the home is to be open by, which its goroutine alone
	// reads: its start is of that time too.
	deadline time.Time
	// A replicated home may need to fetch its file or make a copy before it serves.
	// waited is how long whoever asks for it is kept waiting.
	replicated, fetches bool
	waited              time.Time
	// takeover is the version of the home's claim that this life takes the home over
	// by, from the node that has it, or empty.
	takeover string

	// These are the home's mu's. process is there once the home is open.
	process Process
	// told is whether dismissed is closed, late whether the home is not to
	// open any more, whatever it says, and gone whether over is closed and
	// its end is not written down yet.
	told, late, gone bool
	// visits are the connections it has through this node, sockets those of them
	// that are WebSockets, and clients whose the others are. rests is whether the
	// last it said is that it is idle, and since when it may have been quiet.
	visits, sockets int
	clients         *Clients
	rests           bool
	since           time.Time
	// teller is how a teller of it ended last that failed, or nil.
	teller error

	// These are set before over is closed: how it ended, and what to say to
	// whom it did not open for.
	end     ending
	refused *Refused
}

// Visit is one connection to an open home. The home is not drained for being
// quiet until Leave, which closes it too.
type Visit struct {
	// Home is the home's id.
	Home string
	Conn net.Conn
	// Over is closed once nothing is left of the home as it was when this
	// began. What is connected still is connected to nobody.
	Over <-chan struct{}
	// Upgrade is asked once the home has answered that the connection is a
	// WebSocket from here on, before anybody is told. It is no request of the
	// client's then, and the home has counted by itself whoever it does not know.
	// It is a *Refused where the home has as many as it takes.
	Upgrade func() error
	Leave   func()
}

func (h *Home) enter(ctx context.Context, client netip.Addr) (Visit, error) {
	for wakes := 0; ; {
		h.mu.Lock()
		state, now := h.state, h.life
		var refused *Refused
		switch {
		case state == store.Removed:
			h.mu.Unlock()
			return Visit{}, ErrUnknown
		case state == store.Moving:
			refused = &Refused{errMoving.Error(), later}
		case h.aside != nil && state != store.Open:
			aside := h.aside
			h.mu.Unlock()
			select {
			case <-aside:
				continue
			case <-ctx.Done():
				return Visit{}, ctx.Err()
			}
		case state == store.Barred:
			refused = &Refused{errBarred.Error(), later}
		case state == store.Standby:
			refused = &Refused{errStandby.Error(), later}
		case now != nil && now.gone:
			refused = errUnwritten
		case state == store.Open:
			refused = now.visit(client)
		case state == store.Closed:
			if refused = h.shut(); refused == nil && wakes == 2 {
				// It opens, and is gone before anybody is in.
				refused = &Refused{"the home does not stay open", soon}
			}
			if refused == nil {
				refused = h.wake()
			}
			state, now, wakes = h.state, h.life, wakes+1
		}
		h.mu.Unlock()
		if refused != nil {
			return Visit{}, refused
		}
		if state != store.Open {
			if err := now.wait(ctx, state); err != nil {
				return Visit{}, err
			}
			continue
		}
		// Whoever is at the socket by now may be the home as it opens next,
		// which is nobody's to speak to before it is open.
		conn, err := now.process.Dial(ctx)
		if err == nil && h.isOpen(now) {
			socket := false
			return Visit{Home: h.row.ID, Conn: conn, Over: now.over, Upgrade: func() error {
				if socket = h.upgrade(now, client); !socket {
					return &Refused{"the home has as many WebSockets as it takes", soon}
				}
				return nil
			}, Leave: sync.OnceFunc(func() {
				_ = conn.Close()
				h.leave(now, client, socket)
			})}, nil
		}
		if err == nil {
			_ = conn.Close()
		}
		h.leave(now, client, false)
		// Nothing was asked of it yet, so it may be asked anew.
		if err := now.ends(ctx); err != nil {
			return Visit{}, err
		}
	}
}

// isOpen is whether the home is open still, and has been since now began.
func (h *Home) isOpen(now *life) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.life == now && h.state == store.Open
}

// wait answers once a home that was in state is open, or closed again. It is
// refused where it did not open, or where object storage needs more time.
func (l *life) wait(ctx context.Context, state store.State) error {
	opened := l.opened
	if state == store.Draining {
		opened = nil // Which it was before.
	}
	var waited <-chan time.Time
	if l.replicated && opened != nil {
		timer := time.NewTimer(time.Until(l.waited))
		defer timer.Stop()
		waited = timer.C
	}
	select {
	case <-opened:
		return nil
	case <-l.over:
	case <-waited:
		if l.fetches {
			return &Refused{"the home is on its way from object storage, and opens once all of it is here", placeAgain}
		}
		return &Refused{"the replicated home is still opening", placeAgain}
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

// visit has a place for one more connection of the client's to the home, which
// is open. It is called with mu.
func (l *life) visit(client netip.Addr) *Refused {
	if l.visits == mostVisits {
		return &Refused{"the home has as many connections as it takes", soon}
	}
	if !l.clients.Takes(client) {
		return &Refused{"the client asks the home for as much at once as one may", soon}
	}
	l.visits++
	return nil
}

// upgrade has a visit of the client's be a WebSocket, if there is a place for
// one more.
func (h *Home) upgrade(now *life, client netip.Addr) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if now.sockets == mostSockets {
		return false
	}
	now.sockets++
	now.clients.Leaves(client)
	return true
}

func (h *Home) leave(now *life, client netip.Addr, socket bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if socket {
		now.sockets--
	} else {
		now.clients.Leaves(client)
	}
	now.visits--
	if now.visits == 0 {
		now.since = time.Now()
		select {
		case now.stirred <- struct{}{}:
		default: // It is to look already.
		}
	}
}

// errUnwritten is of a home that has ended where hostd.db still has it as it
// was. It is not opened before the two are one again.
var errUnwritten = &Refused{"the end of the home is yet to be written down", soon}

// errBarred is of a home that is held for a restore, whatever is asked of it
// that a home which is closed would do.
var errBarred = errors.New("the home is barred: `cyfr-hostd node unbar` ends that")

// errMoving is of a home that is on its way from this node to another, or to
// this one from another, whatever is asked of it meanwhile.
var errMoving = errors.New("the home is moving from one node to another, and is not opened here: `cyfr-hostd transfer list` says how far it is")

// errStandby is of a home that this node stands by for.
var errStandby = errors.New("the home is another node's, which this one stands by for, and is not opened here: `cyfr-hostd standby list` says how that is")

// shut is why no request opens the home, which is closed. It is called with
// mu.
func (h *Home) shut() *Refused {
	if h.reported {
		return &Refused{"the home cannot open until its operator has seen to it", later}
	}
	if wait := time.Until(h.notBefore); wait > 0 {
		return &Refused{"the home ended without opening or with a fault, and is started again later", wait}
	}
	return nil
}

// wake begins a life of the home, which is closed. It is called with mu.
func (h *Home) wake() *Refused {
	if refused := h.node.place(); refused != nil {
		return refused
	}
	if err := h.to(Asked, h.written); err != nil {
		<-h.node.places
		h.node.Log.Error("a home was not opened", "home", h.row.ID, "why", err)
		h.notBefore = time.Now().Add(soon)
		return &Refused{"the home cannot be written down as awake", soon}
	}
	h.begin("")
	return nil
}

// begin begins a life of the home, which has a place for that. takeover is the
// life's. It is called with mu.
func (h *Home) begin(takeover string) {
	h.quieten()
	h.life = &life{
		opened: make(chan struct{}), dismissed: make(chan struct{}), over: make(chan struct{}),
		stirred: make(chan struct{}, 1), waited: time.Now().Add(h.node.WakeWithin),
		replicated: h.replicated, fetches: h.replicated && h.node.Machine.Lacks(h.row), takeover: takeover,
		clients: NewClients(mostRequestsOfAClient),
	}
	go h.live(h.life)
}

// quieten has the home not open by itself. It is called with mu.
func (h *Home) quieten() {
	if h.again != nil {
		h.again.Stop()
		h.again = nil
	}
	h.retries = false
}

// arrange has the home, where it is closed, open by itself when it is next
// to: as it is tried again, or as something of its own is due. What that is
// nobody here knows. It is called with mu.
func (h *Home) arrange() {
	if h.again != nil {
		h.again.Stop()
		h.again = nil
	}
	if h.state != store.Closed || h.reported || h.aside != nil || h.node.shut() != nil {
		return
	}
	var at time.Time
	if h.due.Valid {
		at = time.UnixMilli(h.due.V)
		// It has been opened for that, and has not said that it is done: once
		// more, and not at once.
		if !h.last.IsZero() && !at.After(h.last) {
			at = h.last.Add(longestBackOff)
		}
		if at.Before(h.notBefore) {
			at = h.notBefore
		}
	}
	if h.retries && (!h.due.Valid || h.notBefore.Before(at)) {
		at = h.notBefore
	} else if !h.due.Valid {
		return
	}
	h.openAt(at)
}

// openAt opens the home at that time by the clock. It is called with mu.
func (h *Home) openAt(at time.Time) {
	var timer *time.Timer
	// The clock may be set meanwhile, or the machine sleep: it is looked at
	// now and then.
	timer = time.AfterFunc(min(time.Until(at), lookAtClock), func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		switch {
		case h.again != timer: // Somebody has it stay, or was before this.
		case time.Now().Before(at):
			h.openAt(at)
		case h.wake() != nil:
			h.openAt(time.Now().Add(placeAgain))
		}
	})
	h.again = timer
}

// to moves the home, for an event that moves a home in its state, once write
// has the state it comes to on the disk. Where that fails nothing has moved.
// It is called with mu.
func (h *Home) to(event Event, write func(store.State) error) error {
	next, moves := Next(h.state, event)
	if !moves {
		panic(fmt.Sprintf("a home that is %s was %s", h.state, event))
	}
	if err := write(next); err != nil {
		return fmt.Errorf("that the home is %s was not written: %w", next, err)
	}
	h.state = next
	h.stir()
	return nil
}

// stir tells whoever waits for that that the home is not as it was. It is called
// with mu.
func (h *Home) stir() {
	close(h.stirs)
	h.stirs = make(chan struct{})
}

// told is the home as whoever starts something of it is to have it.
func (h *Home) told() store.Home {
	h.mu.Lock()
	defer h.mu.Unlock()
	row := h.row
	row.Replicated, row.Standby = h.replicated, h.standby
	return row
}

// written writes nothing down of the home but its state.
func (h *Home) written(state store.State) error { return h.node.Rows.Move(h.row.ID, state) }

func (h *Home) open(ctx context.Context) error {
	visit, err := h.reopen(ctx)
	if err == nil {
		visit.Leave()
	}
	return err
}

// reopen opens the home for its operator, whatever it ended with, who is in it
// then.
func (h *Home) reopen(ctx context.Context) (Visit, error) {
	if err := h.release(); err != nil {
		return Visit{}, err
	}
	visit, err := h.enter(ctx, itself)
	if err == nil {
		return visit, nil
	}
	// Its operator is told more than whoever asks it for something.
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.why != nil && errors.As(err, new(*Refused)) {
		err = fmt.Errorf("%w: %w", err, h.why)
	}
	return Visit{}, err
}

// release has an operator's word that the home may be opened, whatever it
// ended with.
func (h *Home) release() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.state != store.Closed {
		return nil
	}
	if h.reported {
		if err := h.node.Rows.Release(h.row.ID); err != nil {
			return fmt.Errorf("that the home may be opened was not written: %w", err)
		}
	}
	h.reported, h.notBefore, h.why = false, time.Time{}, nil
	h.arrange()
	return nil
}

// close drains the home, and answers once nothing of it is left and that is
// written down. One that cannot be written down as draining goes on as it
// was, unless it must end.
func (h *Home) close(ctx context.Context, must bool) error {
	h.mu.Lock()
	// Nobody asks for it to be tried again. What is due is due all the same.
	h.retries = false
	h.arrange()
	now := h.life
	if now == nil {
		h.mu.Unlock()
		return nil
	}
	if now.gone {
		// How it ended is said by now, and nobody asks for it any more.
		now.told = true
		h.mu.Unlock()
		return h.settle(now)
	}
	err := h.dismiss(now, must)
	h.mu.Unlock()
	if err != nil {
		return err
	}
	select {
	case <-now.over:
		return errors.Join(now.end.why, h.settle(now))
	case <-ctx.Done():
		return ctx.Err()
	}
}

// settle writes down the end of a life that is over, where that failed
// before and nobody has since. Whether its operator has to see to the home is
// in it too: a node that stops has this one more try, and the next node would
// open a home that is written down as awake.
func (h *Home) settle(now *life) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !now.gone {
		return nil
	}
	if err := h.ended(now); err != nil {
		return errors.Join(errUnwritten, err)
	}
	now.gone = false
	return nil
}

// dismiss has the life end, which lets nobody in from here on. An open home
// that cannot be written down as draining goes on, unless it must end: one
// that nobody hears, or whose node stops. It is called with mu.
func (h *Home) dismiss(now *life, must bool) error {
	if now.told {
		return nil
	}
	if h.state == store.Open {
		if err := h.to(Dismissed, h.written); err != nil {
			if !must {
				return err
			}
			h.node.Log.Error("a home is ended all the same", "home", h.row.ID, "why", err)
			_ = h.to(Dismissed, func(store.State) error { return nil })
		}
	}
	now.told, now.late = true, true
	close(now.dismissed)
	return nil
}

// live takes the home through one life: from its waking until nothing of it
// is left and it is written down as closed.
func (h *Home) live(now *life) {
	end := h.run(now)
	<-h.node.places
	log := h.node.Log.With("home", h.row.ID)
	switch {
	case end.why == nil:
		log.Info("closed")
	case end.then == control.Report:
		log.Error("closed, until an operator opens it", "why", end.why)
	default:
		log.Warn("closed", "why", end.why, "then", end.then)
	}
	h.mu.Lock()
	now.end = end
	err := h.ended(now)
	if now.gone, now.refused = err != nil, h.shut(); err != nil {
		now.refused = errUnwritten
		log.Error("a home stays shut until its end is written down", "why", err)
	} else if now.refused == nil {
		now.refused = &Refused{"the home did not open", soon}
	}
	close(now.over)
	h.mu.Unlock()
	for err != nil {
		select {
		case <-time.After(soon):
			err = h.settle(now)
		case <-h.node.ending.Done():
			return // Whoever stops the node settles it.
		}
	}
}

// ended has the home closed, and is what is done with it then. It is called
// with mu, so that whoever closes the home or stops the node does so before
// it, and is heeded here, or after it, and undoes what is done here.
func (h *Home) ended(now *life) error {
	end := now.end
	if (h.state == store.Moving || h.state == store.Standby) && end.then == control.Report {
		// It has nowhere else to go, and whoever has it come tries it again. One that
		// this node did not get is another's as it was.
		end.then, end.said.Reported = control.BackOff, false
	}
	// One that had its lease and gave it back has none, and one that did not
	// come so far says nothing of whose there was before it.
	leased := h.leased
	switch {
	case end.leased:
		leased = leased.longer(time.Now())
	case end.returned:
		leased = lease{}
	}
	end.said.Leased = leased.until
	err := h.to(Ended, func(state store.State) error { return h.node.Rows.Closed(h.row.ID, state, end.said) })
	if err != nil {
		return err
	}
	h.life, h.last, h.why, h.leased = nil, time.Now(), end.why, leased
	if end.said.NextWake != nil {
		h.due = *end.said.NextWake
	}
	defer h.arrange()
	switch end.then {
	case control.Wait:
		h.failures = 0
	case control.BackOff:
		if end.stood >= longestBackOff {
			h.failures = 0 // It was well in between.
		}
		h.later()
	case control.Retry:
		h.later()
		h.retries = !now.told
	case control.Report:
		h.reported = true
	}
	return nil
}

// later has no request open the home for a while, which is longer each time.
// It is called with mu.
func (h *Home) later() {
	h.failures++
	h.notBefore = time.Now().Add(backOff(h.failures))
}

// keep keeps a teller beside the home until stop is closed, and answers once
// it is gone. One that ends for being idle is started again cold, with no key
// in its memory. lost has room for one that is not to be had any more, which
// one may be as it is stopped, too.
func (h *Home) keep(now *life, teller Program, stop <-chan struct{}, lost chan<- loss) {
	log := h.node.Log.With("home", h.row.ID)
	for {
		began, stopped := time.Now(), false
		select {
		case <-teller.Ended():
		case <-stop:
			stopped = true
			endTeller(teller)
		}
		exit := teller.Exit()
		if exit.Then() == control.Report {
			lost <- loss{endedAs(teller), control.Report}
			return
		}
		if left := teller.Left(); left != nil {
			lost <- loss{fmt.Errorf("its teller: %w", left), control.BackOff}
			return
		}
		if stopped {
			return
		}
		if exit != (control.Exit{}) {
			h.mu.Lock()
			now.teller = endedAs(teller)
			h.mu.Unlock()
		}
		if exit != (control.Exit{}) || time.Since(began) < tellerAgainAfter {
			log.Warn("a teller is started again", "ended", exit.String())
			select {
			case <-time.After(tellerAgainAfter):
			case <-stop:
				return
			}
		}
		var err error
		if teller, err = h.node.Machine.Teller(h.row); err != nil {
			lost <- loss{fmt.Errorf("its teller did not start: %w", err), control.BackOff}
			return
		}
	}
}

// endTeller has the teller end, and answers once it has.
func endTeller(teller Program) {
	teller.Terminate()
	select {
	case <-teller.Ended():
	case <-time.After(tellerStopsWithin):
		teller.Kill()
		<-teller.Ended()
	}
}

// loss is why a home has no teller any more, and what becomes of the home,
// of which no opening does without one.
type loss struct {
	why  error
	then control.Then
}

// endedAs is how a teller has ended, by its own words.
func endedAs(teller Program) error {
	return fmt.Errorf("its teller ended %s%s", teller.Exit(), quoted(teller.Said()))
}

// quoted is what a program said last, after what is said of it.
func quoted(said string) string {
	if said == "" {
		return ""
	}
	return fmt.Sprintf(", and said %q", said)
}

// lease is how long a lease of a home's may stand that nobody gave back.
type lease struct {
	// until is that in Unix milliseconds, as the home's row has it, or 0. What
	// is written down again is this number and no other: worked out anew each
	// time it would be a little less each time.
	until int64
	// over is when that is by this process's own count of time, which nobody
	// sets.
	over time.Time
}

// leaseOf is the lease that a row has. None stands for longer from now on than
// any does, whatever the clock was then.
func leaseOf(until int64, now time.Time) lease {
	if until == 0 {
		return lease{}
	}
	return lease{until, now.Add(min(time.UnixMilli(until).Sub(now), leaseFor))}
}

// longer is the lease where another may have begun now, which is over no
// sooner than this one.
func (l lease) longer(now time.Time) lease {
	over := now.Add(leaseFor)
	// No part of a millisecond is taken off it.
	until := over.Add(time.Millisecond - 1).UnixMilli()
	if l.over.After(over) {
		over = l.over
	}
	return lease{max(l.until, until), over}
}

// ending is how one life of a home ended.
type ending struct {
	then control.Then
	// why is nil when the home was told to end and did so cleanly.
	why  error
	said store.Said
	// stood is how long it was open.
	stood time.Duration
	// behind is whether it refused its own file, since object storage was told of more than that has.
	behind bool
	// leased is whether it may have left its lease, or found another's, and
	// returned whether it had one and gave it back.
	leased, returned bool
}

// loses has the end be that of a home that lost its teller. What its teller
// refused is its operator's to see to, however the home has ended.
func (e *ending) loses(teller loss) {
	if e.then == control.Wait || teller.then == control.Report {
		e.then = teller.then
	}
	if e.why == nil {
		e.why = teller.why
	} else {
		e.why = fmt.Errorf("%w; the home: %w", teller.why, e.why)
	}
}

// run is one life of the home beside its teller, and answers once nothing of
// either is left. The home asks its teller first, and waits for it by itself.
func (h *Home) run(now *life) ending {
	began := time.Now()
	now.deadline = began.Add(h.node.WakeWithin)
	if now.replicated {
		now.deadline = now.deadline.Add(fetchWithin)
	}
	teller, err := h.node.Machine.Teller(h.row)
	if err != nil {
		return ending{then: control.BackOff, why: fmt.Errorf("its teller did not start: %w", err)}
	}
	var beside sync.WaitGroup
	stop, lost := make(chan struct{}), make(chan loss, 1)
	beside.Go(func() { h.keep(now, teller, stop, lost) })
	end := h.serves(now, began, lost)
	close(stop)
	beside.Wait()
	select {
	case teller := <-lost:
		end.loses(teller) // As the home ended, or before it could.
	default:
	}
	end.said.Reported = end.then == control.Report
	return end
}

// serves starts the home's process and answers once it is gone.
func (h *Home) serves(now *life, began time.Time, lost <-chan loss) (end ending) {
	node, id := h.node, h.row.ID
	process, err := node.Machine.Start(h.told(), now.takeover)
	if err != nil {
		return ending{then: control.BackOff, why: fmt.Errorf("it did not start: %w", err)}
	}
	ctx, done := context.WithCancel(context.Background())
	defer done()

	var (
		// broken is why it is ended that did not end by itself, or not well,
		// and unkept why it has no teller any more.
		broken     error
		unkept     *loss
		activation string
		opened     time.Time
		answered   = make(chan error, 1)
		lines      = process.Lines()
		dismissed  = now.dismissed
		awake      = time.NewTimer(time.Until(now.deadline))
		quiet      = time.NewTimer(node.Quiet)
		silent     <-chan time.Time
		drained    <-chan time.Time
		// due is when the home said last that it is due, which is written down at
		// once or as saves says, and nobody is told before it is. saved is when
		// the home has had as many written down as a second each would be.
		due   = h.dueAt()
		saves <-chan time.Time
		saved time.Time
	)
	save := func() {
		if saves = nil; !h.saves(due) {
			saves = time.After(longestBackOff)
		}
	}
	defer awake.Stop()
	defer quiet.Stop()
	breaks := func(why error) {
		if broken == nil {
			broken = why
		}
		h.mu.Lock()
		_ = h.dismiss(now, true)
		h.mu.Unlock()
	}
	for running := true; running; {
		if wait, rests := h.quietFor(now); rests {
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
				h.hears(now, line, &end.said)
				if end.said.NextWake == nil || *end.said.NextWake == due {
					break
				}
				due = *end.said.NextWake
				if now := time.Now(); saved.Before(now) {
					saved = now
				}
				if saved = saved.Add(saveEach); time.Until(saved) <= savesAhead*saveEach {
					save()
				} else if saved = saved.Add(-saveEach); saves == nil {
					saves = time.After(saveEach)
				}
			}
		case <-saves:
			save()
		case err := <-answered:
			var opens bool
			if err == nil {
				opens, err = h.opens(now, process, activation)
			}
			if err != nil {
				breaks(err)
			} else if opens {
				opened = time.Now()
				awake.Stop()
				node.Log.Info("opened", "home", id, "after_ms", opened.Sub(began).Milliseconds())
				// It has all that it is to have by now.
				if err := node.Machine.Drops(h.told()); err != nil {
					node.Log.Warn("a file of a home's that was set aside is there still, and goes as the home opens next", "home", id, "why", err)
				}
			}
		case <-awake.C:
			broken = errors.Join(broken, fmt.Errorf("it was not open within %s", now.deadline.Sub(began)))
			h.expires(now)
			process.Kill()
		case <-quiet.C:
			h.rested(now)
		case <-now.stirred:
		case <-silent:
			breaks(errors.New("it closed its status pipe, and went on"))
		case teller := <-lost:
			unkept = &teller
			h.mu.Lock()
			_ = h.dismiss(now, true)
			h.mu.Unlock()
		case <-dismissed:
			dismissed = nil
			awake.Stop()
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
			h.hears(now, line, &end.said)
		}
		if broken == nil {
			broken = process.Unheard()
		}
	}
	if !opened.IsZero() {
		end.stood = time.Since(opened)
	}
	h.mu.Lock()
	told, failed := now.told, now.teller
	h.mu.Unlock()
	exit := process.Exit()
	if left := process.Left(); left != nil {
		broken = errors.Join(broken, left)
	}
	if told && opened.IsZero() && exit.Signal == syscall.SIGTERM {
		exit = control.Exit{} // It was told before it could listen, and did end.
	}
	end.then = exit.Then()
	end.leased = end.then == control.BackOff || end.then == control.Retry
	end.returned = end.then == control.Wait && !opened.IsZero()
	switch {
	case broken != nil:
		end.why = fmt.Errorf("%w, and ended %s", broken, exit)
		if end.then == control.Wait {
			end.then = control.BackOff
		}
	case !told && opened.IsZero() && end.then == control.Wait:
		// Whoever waited for it asks again, and would have it started each
		// time: with 0 or not, it does not open.
		end.then, end.why = control.BackOff, fmt.Errorf("it ended %s before it was open, and nobody told it to", exit)
	case !told || end.then != control.Wait:
		end.why = fmt.Errorf("it ended %s", exit)
	}
	if end.why != nil && opened.IsZero() {
		// One that was open may say something of who was in it.
		said := process.Said()
		end.why, end.behind = fmt.Errorf("%w%s", end.why, quoted(said)), exit.Behind(said)
		if failed != nil {
			end.why = fmt.Errorf("%w; %w", end.why, failed)
		}
	}
	if unkept != nil {
		end.loses(*unkept)
	}
	return end
}

// opens lets people in, unless it is too late for that: a home that was told
// to end, or had its time, is not even written down as open. Its time is up
// by the clock, whether or not anybody has come to say so yet.
func (h *Home) opens(now *life, process Process, activation string) (bool, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if now.late || !time.Now().Before(now.deadline) {
		return false, nil
	}
	err := h.to(Answered, func(store.State) error { return h.node.Rows.Opened(h.row.ID, activation) })
	if err != nil {
		return false, err
	}
	now.process, now.since, h.declared = process, time.Now(), false
	close(now.opened)
	return true, nil
}

// expires has a home that is not open in time never open.
func (h *Home) expires(now *life) {
	h.mu.Lock()
	defer h.mu.Unlock()
	now.late = true
}

// hears takes what the home says of its work, and has in said what is to be
// written down of that as it closes.
func (h *Home) hears(now *life, line control.Line, said *store.Said) {
	h.mu.Lock()
	defer h.mu.Unlock()
	now.rests, now.since = line.Kind == control.Idle, time.Now()
	// No other line says when it is due, or that it is not.
	if line.Kind != control.Idle && line.Kind != control.Exited {
		return
	}
	said.Generation, said.NextWake = line.Generation, new(sql.Null[int64])
	if line.NextWake != nil {
		*said.NextWake = sql.Null[int64]{V: *line.NextWake, Valid: true}
	}
}

// dueAt is when the home is due, as it is written down.
func (h *Home) dueAt() sql.Null[int64] {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.due
}

// saves writes down when the home is due, which it is by the next node if
// this one ends before it closes, and has everybody know. Where that fails it
// is due as it was.
func (h *Home) saves(due sql.Null[int64]) bool {
	if err := h.node.Rows.Due(h.row.ID, due); err != nil {
		h.node.Log.Error("when a home is due is not written down", "home", h.row.ID, "why", err)
		return false
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	h.due = due
	return true
}

// quiet is whether the home is quiet, and how long it has to be yet before
// it is drained. It is called with mu.
func (h *Home) quiet(now *life) (time.Duration, bool) {
	return time.Until(now.since.Add(h.node.Quiet)), h.state == store.Open && now.rests && now.visits == 0
}

func (h *Home) quietFor(now *life) (time.Duration, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.quiet(now)
}

// rested dismisses the home if it was quiet for long enough. Whoever comes
// at the same moment is in before that, or waits for it to be over.
func (h *Home) rested(now *life) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if wait, rests := h.quiet(now); !rests || wait > 0 {
		return
	}
	if err := h.dismiss(now, false); err != nil {
		h.node.Log.Error("a home that is quiet goes on", "home", h.row.ID, "why", err)
		now.since = time.Now() // It is tried again after as long.
	}
}
