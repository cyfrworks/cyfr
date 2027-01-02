// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica

import "time"

// SilentFor is how long the very same version of a home's claim has to have stood
// before a node takes the home in its place that another has by it: the node that has the
// home open stops 15 seconds after it last wrote its claim (`stops_ms` of
// contracts/vectors/replica_wire.json), and what is more is for how unlike two nodes count
// the time. It is counted by the one that takes it alone, by a clock that nobody sets, and
// never by what the other one says.
const SilentFor = 15*time.Second + unlike

// unlike is how far two nodes may be apart in how they count that time.
const unlike = 5 * time.Second

// Watch is since when a home's claim is of the version that it is of. It is of
// this process alone: one that starts has seen nothing stand yet. A version is
// never there twice, so one that is there at two looks was there between them.
type Watch struct {
	version string
	since   time.Time
	// until is when the last look began that found it there still.
	until time.Time
}

// Sees has the version be there, by a look that began and was answered then. It
// was there from no later than the answer on, and for no less than until the next
// look began: whatever a look took is not counted.
func (w *Watch) Sees(version string, began, answered time.Time) {
	if version == "" {
		*w = Watch{} // There is none, and that does not stand.
		return
	}
	if version != w.version {
		*w = Watch{version: version, since: answered}
	}
	w.until = began
}

// Stood is how long that version has been there for sure.
func (w *Watch) Stood() time.Duration { return max(0, w.until.Sub(w.since)) }

// Version is the one that was there at the last look, or empty.
func (w *Watch) Version() string { return w.version }
