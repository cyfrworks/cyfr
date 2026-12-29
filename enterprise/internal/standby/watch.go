// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import "time"

// SilentFor is how long the very same version of a home's claim has to have stood
// before another node takes the home over: the node that has the home stops 15
// seconds after it last wrote its claim (architecture/modules/arca.md §4.10), and
// what is more is for how unlike two nodes count the time. It is counted by this
// node alone, by a clock that nobody sets, and never by what the other one says.
const SilentFor = 15*time.Second + 5*time.Second

// watch is since when a home's claim is of the version that it is of. It is of
// this process alone: one that starts has seen nothing stand yet. A version is
// never there twice, so one that is there at two looks was there between them.
type watch struct {
	version string
	since   time.Time
	// until is when the last look began that found it there still.
	until time.Time
}

// sees has the version be there, by a look that began and was answered then. It
// was there from no later than the answer on, and for no less than until the next
// look began: whatever a look took is not counted.
func (w *watch) sees(version string, began, answered time.Time) {
	if version == "" {
		*w = watch{} // There is none, and that does not stand.
		return
	}
	if version != w.version {
		*w = watch{version: version, since: answered}
	}
	w.until = began
}

// stood is how long that version has been there for sure.
func (w *watch) stood() time.Duration { return max(0, w.until.Sub(w.since)) }
