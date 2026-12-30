// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica

import (
	"testing"
	"time"
)

// How long a claim has stood is counted by what was seen of it alone, and from no earlier than it
// was there for sure.
func TestHowLongAClaimHasStood(t *testing.T) {
	began := time.Now()
	at := func(s int) time.Time { return began.Add(time.Duration(s) * time.Second) }
	var w Watch
	for i, one := range []struct {
		version         string
		began, answered int
		stood           int
	}{
		// What a look took is not counted, whichever look it is.
		// Nor does what is not there stand, from the first look on.
		{"", 0, 1, 0}, {"", 40, 41, 0},
		{"one", 50, 53, 0}, {"one", 75, 76, 22}, {"", 77, 78, 0},
		{"one", 0, 3, 0}, {"one", 5, 9, 2}, {"one", 23, 30, 20},
		// Another version begins anew, and so does one that was there before.
		{"two", 31, 32, 0}, {"two", 52, 53, 20}, {"one", 54, 55, 0}, {"", 80, 81, 0},
	} {
		w.Sees(one.version, at(one.began), at(one.answered))
		if stood := w.Stood(); stood != time.Duration(one.stood)*time.Second {
			t.Errorf("after look %d it has stood for %s", i, stood)
		}
	}
}
