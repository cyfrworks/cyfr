// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"strconv"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
)

// The forwarder's own figures, which no wire carries; each is
// Locus.Runtime.Events' until the swap removes it.
const (
	// maxHeldEvents is the most events the forwarder holds while CYFR
	// cannot be reached, the oldest dropped first.
	maxHeldEvents = 1024
	// flushWait is how long the first event of a batch waits for the rest,
	// and a batch kept waits after its answer before it goes again.
	flushWait = time.Second
)

// Forwarder is the forwarder of every runner's operator events
// (Locus.Runtime.Events): each handle hands it each event its runner sent
// (Forward, which never waits), and it posts them to CYFR in batches of at
// most hostapi.MaxReportEvents, signed with the service's dispatch key
// (report_events), where the control plane emits them.
//
// One queue holds every runner's events in the order they arrived, on the
// forwarder's own goroutine. A batch goes once that many are queued, or
// flushWait after the first of them arrived, so one event from a runner
// that then idles reaches CYFR within flushWait and its call; one batch is
// in flight at a time, posted from a goroutine of its own, so the
// forwarder never waits on CYFR. A batch whose answer was lost is never
// sent again: it may have arrived, and an event counted twice misleads
// more than one missed; nor is one CYFR refused, and either is logged once.
// A batch known not to have been emitted, one that reached no connection or
// one the member that answered refused unavailable, since it does not hold
// the control plane, goes back to the head of the queue and is sent again
// flushWait after its answer. The queue holds at most maxHeldEvents while
// CYFR cannot be reached, the oldest dropped first: a member that never
// takes a batch is said once as the first batch is kept and once as the
// queue first drops for room, never a batch, and the batch sent at last
// says how many were dropped. Nothing an event carries is logged. The
// forwarder ends with its context, and its batch in flight with it.
type Forwarder struct {
	box *mailbox[forwardMsg]
}

type forwardMsg struct {
	event *runnerwire.Event
	flush int // the flush timer's seq
	sent  *batchSent
}

type batchSent struct {
	outcome reported
	why     string
}

// batchPost sends one batch and answers what it came to.
type batchPost func(ctx context.Context, events []runnerwire.Event) (reported, string)

type forwarderState struct {
	f    *Forwarder
	ctx  context.Context
	post batchPost
	wait time.Duration
	log  Logger

	queue   []runnerwire.Event
	sending []runnerwire.Event // the batch in flight, out of the queue until its answer
	timer   *time.Timer
	seq     int  // the armed timer's seq, 0 for none
	dropped int  // events dropped since a batch last reached CYFR
	kept    bool // the batch at the head is kept, CYFR having taken none since
	full    bool // the queue dropped for room since it was first kept
}

// startForwarder starts the forwarder, which posts each batch with p and
// waits wait for a batch's first event's rest and before it sends a kept
// one again; it ends with ctx.
func startForwarder(ctx context.Context, p batchPost, wait time.Duration, log Logger) *Forwarder {
	f := &Forwarder{box: newMailbox[forwardMsg]()}
	s := &forwarderState{f: f, ctx: ctx, post: p, wait: wait, log: log}
	go s.run()
	return f
}

// Forward queues one event a runner sent, without waiting.
func (f *Forwarder) Forward(e runnerwire.Event) { f.box.Put(forwardMsg{event: &e}) }

func (s *forwarderState) run() {
	for {
		select {
		case <-s.f.box.C():
			for _, m := range s.f.box.Take() {
				s.handle(m)
			}
		case <-s.ctx.Done():
			if s.timer != nil {
				s.timer.Stop()
			}
			return
		}
	}
}

func (s *forwarderState) handle(m forwardMsg) {
	switch {
	case m.event != nil:
		s.queue = append(s.queue, *m.event)
		s.withinBound()
		s.due()
	case m.flush != 0:
		if m.flush == s.seq {
			s.seq = 0
			s.flush()
		}
	case m.sent != nil:
		s.sent(*m.sent)
	}
}

// withinBound drops the oldest events past maxHeldEvents; while a batch is
// kept, the first drop is logged.
func (s *forwarderState) withinBound() {
	if len(s.queue) <= maxHeldEvents {
		return
	}
	if s.kept && !s.full {
		s.log.Warn("the runner events kept for CYFR fill the queue's %d: the oldest are dropped for room, and how many is said once a batch is sent", maxHeldEvents)
		s.full = true
	}
	over := len(s.queue) - maxHeldEvents
	s.dropped += over
	s.queue = append(s.queue[:0:0], s.queue[over:]...)
}

// due sends a full batch now, and arms the wait for the first event of
// one.
func (s *forwarderState) due() {
	switch {
	case len(s.queue) >= hostapi.MaxReportEvents:
		s.flush()
	case s.seq == 0:
		s.arm()
	}
}

func (s *forwarderState) arm() {
	s.disarm()
	s.seq++
	seq := s.seq
	s.timer = time.AfterFunc(s.wait, func() { s.f.box.Put(forwardMsg{flush: seq}) })
}

func (s *forwarderState) disarm() {
	if s.timer != nil {
		s.timer.Stop()
		s.timer = nil
	}
	s.seq = 0
}

// flush sends the batch at the head of the queue, one in flight at a
// time.
func (s *forwarderState) flush() {
	if s.sending != nil || len(s.queue) == 0 {
		return
	}
	s.disarm()
	n := min(len(s.queue), hostapi.MaxReportEvents)
	s.sending = append([]runnerwire.Event(nil), s.queue[:n]...)
	s.queue = append(s.queue[:0:0], s.queue[n:]...)
	batch := s.sending
	go func() {
		outcome, why := s.post(s.ctx, batch)
		s.f.box.Put(forwardMsg{sent: &batchSent{outcome: outcome, why: why}})
	}()
}

// sent is the answer of the batch in flight. One known not to have been
// emitted goes back to the head of the queue, within the bound, and goes
// again a wait after its answer, on the one timer; the first so kept is
// logged, and no other until one is sent. Any other is done: never sent
// again, logged here once if CYFR did not take it; the events dropped
// while CYFR could not be reached are said once, as a batch reaches it
// again, with the end of the keeping.
func (s *forwarderState) sent(b batchSent) {
	batch := s.sending
	s.sending = nil
	if b.outcome == reportedKept {
		s.disarm()
		if !s.kept {
			s.log.Warn("a batch of %d runner events was not emitted (%s); it is kept and sent again until CYFR takes one, and no other kept batch is logged", len(batch), b.why)
		}
		s.queue = append(batch, s.queue...)
		s.kept = true
		s.withinBound()
		s.arm()
		return
	}
	if b.outcome != reportedOK {
		s.log.Warn("a batch of %d runner events was not reported (%s); it is not sent again", len(batch), b.why)
	}
	dropped := ""
	if s.dropped > 0 {
		dropped = strconv.Itoa(s.dropped) + " runner events were dropped while CYFR could not be reached"
	}
	switch {
	case s.kept && dropped == "":
		s.log.Warn("a kept batch of runner events was sent at last")
	case s.kept:
		s.log.Warn("a kept batch of runner events was sent at last; %s", dropped)
	case dropped != "":
		s.log.Warn("%s", dropped)
	}
	s.dropped, s.kept, s.full = 0, false, false
	if len(s.queue) >= hostapi.MaxReportEvents {
		s.flush()
	} else if len(s.queue) > 0 {
		s.due()
	}
}
