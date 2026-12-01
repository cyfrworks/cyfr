// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"sync"
	"time"
)

// Clock is the role's time: the instant a header's window, a lease, an idle
// period and every wait is measured from, and the timers that end them.
// The role runs on the machine's clock (SystemClock); its tests on one they
// move, so every bound of the role passes when a test says and no sooner.
type Clock interface {
	Now() time.Time
	// AfterFunc runs f on a goroutine of its own once d has passed, unless
	// the timer is stopped first.
	AfterFunc(d time.Duration, f func()) Timer
}

// Timer is a timer AfterFunc set: Stop is whether it stopped it before it
// ran.
type Timer interface{ Stop() bool }

// SystemClock is the machine's clock.
type SystemClock struct{}

// Now is the machine's instant, its monotonic reading kept.
func (SystemClock) Now() time.Time { return time.Now() }

// AfterFunc is time.AfterFunc.
func (SystemClock) AfterFunc(d time.Duration, f func()) Timer { return time.AfterFunc(d, f) }

// after is a channel closed once d has passed on c, and the stop of its
// timer, which a wait that ended otherwise calls.
func after(c Clock, d time.Duration) (<-chan struct{}, func()) {
	ch := make(chan struct{})
	var once sync.Once
	t := c.AfterFunc(d, func() { once.Do(func() { close(ch) }) })
	return ch, func() { t.Stop() }
}

// ms is n milliseconds.
func ms[N int64 | uint64 | int](n N) time.Duration { return time.Duration(n) * time.Millisecond }

// unixMs is t in Unix milliseconds, the instant a header's ts is read
// against.
func unixMs(t time.Time) int64 { return t.UnixMilli() }
