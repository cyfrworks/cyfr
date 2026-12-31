// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Event is what may move a home from one state to another.
type Event string

const (
	// Asked is a request for the home, a wake that is due, or an operator who
	// opens it.
	Asked Event = "asked"
	// Answered is a home that said it is ready, and answers.
	Answered Event = "answered"
	// Dismissed is a home that was quiet for long enough, that an operator
	// closes or that the node closes as it stops.
	Dismissed Event = "dismissed"
	// Ended is a home whose process is gone, however it ended.
	Ended Event = "ended"
	// RestoreBegun and RestoreDeclared are the two ends of a restore. A home that is on its
	// way to another node is on it still by the second, and opens here by it if it stays.
	RestoreBegun    Event = "restore begun"
	RestoreDeclared Event = "restore declared"
	// HandedOver, Arrived and Reclaimed are of a home that moves to another
	// node: it leaves this one, there is no more of it here, or it is this one's
	// again, but for one that is held, which is barred. One that is barred is handed over where
	// hostd.db was put back since. Arrived is also of one that was to come here and does not, or
	// that this node is not to stand by for any more.
	HandedOver Event = "handed over"
	Arrived    Event = "arrived"
	Reclaimed  Event = "reclaimed"
	// Deleted is a home an operator removes, as often as it is asked for.
	Deleted Event = "deleted"
)

// moves are every transition there is. Barred, moving and standby are held:
// nothing but the event that ends it moves a home out of one. A home that comes to
// this node is moving until it answers here for the first time, however often it is
// started before, and one that this node takes over is on standby until then.
var moves = map[store.State]map[Event]store.State{
	store.Closed:   {Asked: store.Waking, RestoreBegun: store.Barred, HandedOver: store.Moving, Deleted: store.Removed},
	store.Waking:   {Answered: store.Open, Ended: store.Closed},
	store.Open:     {Dismissed: store.Draining, Ended: store.Closed},
	store.Draining: {Ended: store.Closed},
	store.Barred:   {RestoreDeclared: store.Closed, HandedOver: store.Moving, Deleted: store.Removed},
	store.Moving:   {Answered: store.Open, Ended: store.Moving, Arrived: store.Removed, Reclaimed: store.Closed, RestoreBegun: store.Barred, RestoreDeclared: store.Moving},
	store.Standby:  {Answered: store.Open, Ended: store.Standby, Arrived: store.Removed, RestoreBegun: store.Barred},
	store.Removed:  {Deleted: store.Removed, RestoreBegun: store.Barred},
}

// Next is the state a home in from is in after the event, and whether the
// event is one that moves it.
func Next(from store.State, event Event) (store.State, bool) {
	to, moved := moves[from][event]
	return to, moved
}

// Restarted is the state a home that was written down in from is in when
// cyfr-hostd starts. No process outlives the one that started it, so a home
// that was running is closed, and every other is as it was.
func Restarted(from store.State) store.State {
	switch from {
	case store.Waking, store.Open, store.Draining:
		return store.Closed
	default:
		return from
	}
}

const (
	shortestBackOff = time.Second
	longestBackOff  = time.Minute
)

// backOff is how long a home stays closed that has faulted that many times
// in a row: a second after the first, twice that after each other, and a
// minute at the most.
func backOff(faults int) time.Duration {
	wait := shortestBackOff
	for range faults - 1 {
		wait *= 2
		if wait >= longestBackOff {
			return longestBackOff
		}
	}
	return wait
}
