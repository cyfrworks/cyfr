// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"bytes"
	"fmt"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
)

// eventsRig is a handle whose runner the test plays: a runner that reads
// nothing of its channel, beside which the test hands the handle the
// runner's control lines through the scripted keeper, and the clock its
// events' budget counts on, which only the test moves.
type eventsRig struct {
	*rig
	h     *Handle
	spawn *scriptedSpawn
	now   atomic.Int64 // the clock's nanoseconds past its start
}

func newEventsRig(t *testing.T, options ...func(*HandleOptions)) *eventsRig {
	t.Helper()
	e := &eventsRig{rig: newRig(t)}
	start := time.Now()
	clock := func(o *HandleOptions) {
		o.Clock = func() time.Time { return start.Add(time.Duration(e.now.Load())) }
	}
	e.h = e.start(append([]func(*HandleOptions){fakeRunner("exec sleep 60"), clock}, options...)...)
	e.until(e.h, RunnerReady)
	e.spawn = e.keeper.last()
	return e
}

func (e *eventsRig) move(d time.Duration) { e.now.Add(int64(d)) }

// write hands the handle the runner's lines of messages, then the keeper's
// give_way, which changes nothing of the handle's, and waits for its word
// of the give_way: so everything of the lines was handled first.
func (e *eventsRig) write(messages ...runnerwire.Message) {
	e.t.Helper()
	var lines []byte
	for _, m := range messages {
		line, err := runnerwire.Encode(m)
		if err != nil {
			e.t.Fatalf("%T: %v", m, err)
		}
		lines = append(lines, line...)
	}
	e.writeRaw(lines)
}

func (e *eventsRig) writeRaw(data []byte) {
	e.t.Helper()
	e.spawn.inject(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl, Data: data})
	e.spawn.inject(keeperclient.Event{Kind: keeperclient.EventGiveWay})
	e.until(e.h, RunnerGiveWay)
}

// assign assigns the runner a subtree, and answers its root.
func (e *eventsRig) assign() string {
	e.t.Helper()
	a := e.attempt(reagent(e.t, "echo.wasm"))
	if err := e.h.Assign(e.work(a)); err != nil {
		e.t.Fatal(err)
	}
	return a.Assignment.ExecutionID
}

// forwarded is every event the handle forwarded since it was last asked.
func (e *eventsRig) forwarded() []runnerwire.Event { return e.rig.forwarded.Take() }

// ended releases the runner and answers what the log said of its drops
// once the handle had ended.
func (e *eventsRig) ended() []string {
	e.t.Helper()
	e.h.Release(0)
	e.until(e.h, RunnerReleased)
	<-e.h.Done()
	return e.dropLines()
}

// dropLines are the lines the log has said of this runner's drops.
func (e *eventsRig) dropLines() []string {
	var out []string
	for _, line := range e.log.all() {
		if strings.Contains(line, "runner "+e.h.ID()+": ") && strings.Contains(line, "dropped") {
			out = append(out, line)
		}
	}
	return out
}

// counted is how many of lines count drops, and first is how many say a
// first drop.
func counted(lines []string) (counts, firsts int) {
	for _, line := range lines {
		switch {
		case strings.Contains(line, "of its events were dropped"):
			counts++
		case strings.Contains(line, "an event was dropped"):
			firsts++
		}
	}
	return counts, firsts
}

func said(lines []string, part string) bool {
	for _, line := range lines {
		if strings.Contains(line, part) {
			return true
		}
	}
	return false
}

// The events the tests write.

// invokeEvent is an invoke.run under parent, told apart by its duration n.
func invokeEvent(parent string, n uint64) runnerwire.Event {
	return runnerwire.Event{Name: "invoke.run", Measurements: map[string]uint64{"duration_ms": n},
		Metadata: map[string]any{"parent_execution_id": parent}}
}

// enteredEvent is an engine.authority_entered of execution: the roster's
// one event that names its execution_id.
func enteredEvent(execution string) runnerwire.Event {
	return runnerwire.Event{Name: "engine.authority_entered", Measurements: map[string]uint64{},
		Metadata: map[string]any{"execution_id": execution, "reference": "r:local.x:0.1.0"}}
}

func requestEvent(ref string) runnerwire.Event {
	return runnerwire.Event{Name: "http.request", Measurements: map[string]uint64{"duration_ms": 1, "system_time": 1},
		Metadata: map[string]any{"entry_ref": ref, "method": "GET", "hostname": "a.test", "status": uint64(200)}}
}

// readEvent is a storage read, which names no execution, told apart by its
// duration n.
func readEvent(n uint64) runnerwire.Event {
	return runnerwire.Event{Name: "storage.call", Measurements: map[string]uint64{"duration_ms": n},
		Metadata: map[string]any{"entry_ref": "r:local.x:0.1.0", "action": "read", "status": "ok"}}
}

func storageEvent() runnerwire.Event {
	return runnerwire.Event{Name: "storage.call", Measurements: map[string]uint64{"duration_ms": 3},
		Metadata: map[string]any{"entry_ref": "r:local.x:0.1.0", "action": "write", "status": "ok"}}
}

// eventNames are the events' names, each with the executions it names and
// its duration, which tells apart two of one name.
func eventNames(events []runnerwire.Event) []string {
	out := make([]string, 0, len(events))
	for _, e := range events {
		out = append(out, e.Name+fmt.Sprint(e.Executions())+"/"+fmt.Sprint(e.Measurements["duration_ms"]))
	}
	return out
}

func sameNames(t *testing.T, got, want []runnerwire.Event) {
	t.Helper()
	if g, w := eventNames(got), eventNames(want); fmt.Sprint(g) != fmt.Sprint(w) {
		t.Fatalf("forwarded %v; want %v", g, w)
	}
}

// A runner that has held nothing has every event dropped, and its count is
// said once, as its handle ends.
func TestARunnerThatHeldNothingHasEveryEventDropped(t *testing.T) {
	e := newEventsRig(t)
	e.write(invokeEvent("exec_somebody", 1), requestEvent("r:local.x:0.1.0"), enteredEvent("exec_somebody"))
	if got := e.forwarded(); len(got) != 0 {
		t.Fatalf("forwarded %v", eventNames(got))
	}
	lines := e.ended()
	if counts, _ := counted(lines); counts != 1 || !said(lines, "3 of its events were dropped, 3 not of a subtree it held") {
		t.Fatalf("the log said %q", lines)
	}
}

// An event of the subtree held is forwarded: its root's, a child's it
// named, and one naming none; one naming another execution is dropped.
func TestAnEventOfTheSubtreeHeldIsForwardedItsChildrenAmongIt(t *testing.T) {
	e := newEventsRig(t)
	root, child := e.assign(), e.host.ID("exec_child")
	e.write(runnerwire.Child{ExecutionID: child, Attempt: e.host.ID("att_child")})
	e.write(invokeEvent(root, 1), enteredEvent(child), requestEvent("r:local.x:0.1.0"),
		invokeEvent("exec_somebody", 2), enteredEvent("exec_somebody_else"))
	sameNames(t, e.forwarded(), []runnerwire.Event{invokeEvent(root, 1), enteredEvent(child), requestEvent("r:local.x:0.1.0")})
	if lines := e.ended(); !said(lines, "2 of its events were dropped, 2 not of a subtree it held and 0 past") {
		t.Fatalf("the log said %q", lines)
	}
}

// A run's events before its complete and its final ones after it are
// forwarded, as long as it is the run held last; a run before that is no
// longer the runner's to speak for.
func TestARunsFinalEventsAreForwardedWhileItIsTheRunHeldLast(t *testing.T) {
	e := newEventsRig(t)
	first := e.assign()
	e.write(invokeEvent(first, 1), runnerwire.Complete{ExecutionID: first, Clean: true}, invokeEvent(first, 2))
	sameNames(t, e.forwarded(), []runnerwire.Event{invokeEvent(first, 1), invokeEvent(first, 2)})

	second := e.assign()
	e.write(invokeEvent(first, 3), invokeEvent(second, 4), runnerwire.Complete{ExecutionID: second, Clean: true})
	sameNames(t, e.forwarded(), []runnerwire.Event{invokeEvent(first, 3), invokeEvent(second, 4)})

	third := e.assign()
	e.write(invokeEvent(first, 5), invokeEvent(second, 6), invokeEvent(third, 7))
	sameNames(t, e.forwarded(), []runnerwire.Event{invokeEvent(second, 6), invokeEvent(third, 7)})
	if lines := e.ended(); !said(lines, "1 of its events were dropped, 1 not of a subtree it held") {
		t.Fatalf("the log said %q", lines)
	}
}

// An event naming no execution is forwarded only while the runner holds a
// subtree: once its subtree ended, an idle runner's are dropped, and one
// naming the run held last is not; held again, the next subtree's are its
// own, and what it dropped idle is counted as that subtree begins.
func TestAnEventNamingNoExecutionIsForwardedOnlyWhileASubtreeIsHeld(t *testing.T) {
	e := newEventsRig(t)
	root := e.assign()
	e.write(requestEvent("r:local.x:0.1.0"), readEvent(11), storageEvent())
	sameNames(t, e.forwarded(), []runnerwire.Event{requestEvent("r:local.x:0.1.0"), readEvent(11), storageEvent()})

	e.write(runnerwire.Complete{ExecutionID: root, Clean: true})
	e.write(requestEvent("r:someone-else.thing:9.9.9"), readEvent(12), storageEvent(), invokeEvent(root, 1))
	sameNames(t, e.forwarded(), []runnerwire.Event{invokeEvent(root, 1)})

	e.assign()
	if lines := e.dropLines(); !said(lines, "3 of its events were dropped, 3 not of a subtree it held and 0 past") {
		t.Fatalf("the log said %q as the next subtree began", lines)
	}
	e.write(requestEvent("r:local.x:0.1.0"), readEvent(13))
	sameNames(t, e.forwarded(), []runnerwire.Event{requestEvent("r:local.x:0.1.0"), readEvent(13)})
	if counts, _ := counted(e.ended()); counts != 1 {
		t.Fatalf("the drops were counted %d times; once, as the next subtree began", counts)
	}
}

// A subtree's first dropped event is said as it is dropped, once, and how
// many it dropped as the subtree ends; the next subtree's apart.
func TestASubtreesFirstDropIsSaidOnceAndItsCountAsItEnds(t *testing.T) {
	e := newEventsRig(t)
	root := e.assign()
	e.write(enteredEvent("exec_somebody"), enteredEvent("exec_somebody_else"), invokeEvent(root, 1))
	if got := e.forwarded(); len(got) != 1 {
		t.Fatalf("forwarded %v", eventNames(got))
	}
	lines := e.dropLines()
	if counts, firsts := counted(lines); counts != 0 || firsts != 1 ||
		!said(lines, "an event was dropped, not of a subtree it holds; how many follows as its subtree begins or ends, or its handle does") {
		t.Fatalf("the log said %q", lines)
	}
	e.write(enteredEvent("exec_somebody"), runnerwire.Complete{ExecutionID: root, Clean: true})
	lines = e.dropLines()
	if counts, firsts := counted(lines); counts != 1 || firsts != 1 ||
		!said(lines, "3 of its events were dropped, 3 not of a subtree it held and 0 past") {
		t.Fatalf("the log said %q", lines)
	}
	second := e.assign()
	e.write(enteredEvent("exec_somebody"), invokeEvent(second, 2))
	if got := e.forwarded(); len(got) != 1 {
		t.Fatalf("forwarded %v", eventNames(got))
	}
	lines = e.ended()
	if counts, firsts := counted(lines); counts != 2 || firsts != 2 ||
		!said(lines, "1 of its events were dropped, 1 not of a subtree it held") {
		t.Fatalf("the log said %q", lines)
	}
}

// Past its budget a runner's events are dropped and counted, and the
// budget regains its rate a second on its clock, up to the burst.
func TestPastItsBudgetARunnersEventsAreDroppedAndItsBudgetRegainsItsRate(t *testing.T) {
	e := newEventsRig(t)
	root := e.assign()
	sent := runnerwire.EventBurst + 144
	batch := func() []uint64 {
		events := make([]runnerwire.Message, sent)
		for i := range events {
			events[i] = invokeEvent(root, uint64(i+1))
		}
		e.write(events...)
		var times []uint64
		for _, ev := range e.forwarded() {
			times = append(times, ev.Measurements["duration_ms"])
		}
		return times
	}
	upTo := func(n int) string {
		out := make([]uint64, n)
		for i := range out {
			out[i] = uint64(i + 1)
		}
		return fmt.Sprint(out)
	}
	if got := batch(); fmt.Sprint(got) != upTo(runnerwire.EventBurst) {
		t.Fatalf("the clock still, %d forwarded; the burst is %d", len(got), runnerwire.EventBurst)
	}
	e.move(time.Second)
	if got := batch(); fmt.Sprint(got) != upTo(runnerwire.EventsPerSecond) {
		t.Fatalf("a second on, %d forwarded; a second's rate is %d", len(got), runnerwire.EventsPerSecond)
	}
	e.move(500 * time.Millisecond)
	if got := batch(); len(got) != runnerwire.EventsPerSecond/2 {
		t.Fatalf("half a second on, %d forwarded", len(got))
	}
	e.move(time.Minute)
	if got := batch(); len(got) != runnerwire.EventBurst {
		t.Fatalf("a minute on, %d forwarded; the burst is %d", len(got), runnerwire.EventBurst)
	}
	over := 4*sent - 2*runnerwire.EventBurst - runnerwire.EventsPerSecond - runnerwire.EventsPerSecond/2
	if lines := e.ended(); !said(lines, fmt.Sprintf("%d of its events were dropped, 0 not of a subtree it held and %d past its budget of %d at once and %d a second",
		over, over, runnerwire.EventBurst, runnerwire.EventsPerSecond)) {
		t.Fatalf("the log said %q", lines)
	}
}

// A partial line is held to the bound: one of exactly the bound waits for
// its newline, and one byte more is no frame.
func TestAPartialLineIsHeldToTheBound(t *testing.T) {
	e := newEventsRig(t)
	e.writeRaw(bytes.Repeat([]byte("a"), runnerwire.MaxLineBytes))
	if n := e.told(e.h, RunnerFailed); n != 0 {
		t.Fatalf("a partial line of exactly the bound failed the runner")
	}
	e.writeRaw([]byte("a"))
	if failed := e.until(e.h, RunnerFailed); !strings.Contains(failed.Err.Error(), "oversize_line") {
		t.Fatalf("failed for %v", failed.Err)
	}
}

// A handle that fails says how many of its runner's events it dropped.
func TestAHandleThatFailsSaysHowManyEventsItDropped(t *testing.T) {
	var panicked atomic.Bool
	e := newEventsRig(t, func(o *HandleOptions) {
		heard := o.Owner
		o.Owner = func(ev HandleEvent) {
			if ev.Kind == RunnerGiveWay && !panicked.Swap(true) {
				panic("the owner")
			}
			heard(ev)
		}
	})
	e.spawn.inject(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl,
		Data: []byte(eventLine(t, enteredEvent("exec_somebody")))})
	e.spawn.inject(keeperclient.Event{Kind: keeperclient.EventGiveWay})
	e.until(e.h, RunnerFailed)
	e.until(e.h, RunnerReleased)
	if lines := e.dropLines(); !said(lines, "1 of its events were dropped, 1 not of a subtree it held") {
		t.Fatalf("the log said %q", lines)
	}
}
