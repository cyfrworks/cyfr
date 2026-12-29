// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package admission

import (
	"cmp"
	"math/bits"
	"slices"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// The counters' numbers, each Prima.LocusPool's (its counters), which
// contracts/vectors/locus_pool.json carries to this package's test.
const (
	// MaxCounters is the most counters the keeper holds at once, of every home
	// together. At the most a new one takes the place of one of the home that has
	// the most of them (counters.room), so no home's are many enough to keep
	// another's from being counted.
	MaxCounters = 16384
	// ReportCounters is the most counters one report carries.
	ReportCounters = 256
	// CounterKeep is how long a counter is kept after its last change.
	CounterKeep = 48 * time.Hour
	// ReadingGap is the longest time between two readings of a place that
	// is counted as measured: a longer one is not counted at all.
	ReadingGap = 2 * time.Second
)

// Counter is what the keeper counted of one role's places of one kind,
// athanor and subject on one UTC day, as of its last change, Rev: the
// bytes its places' latest readings hold, the MiB-milliseconds and the
// milliseconds its readings measured, the milliseconds of processor time
// its places used, the most bytes it held at once, and the kills for
// memory at its places' releases.
type Counter struct {
	Rev                    uint64
	Day                    string
	Athanor, Kind, Subject string
	Bytes                  uint64
	MiBMs                  uint64
	MeasuredMs             uint64
	CPUMs                  uint64
	PeakBytes              uint64
	Cap, Machine, Either   uint64
}

// The memory kills a place's release may count, an `exited`'s `memory`.
const (
	KillCap     = "cap"
	KillMachine = "machine"
	KillEither  = "either"
)

// Report is a page of one role's counters past a rev, beside the machine's
// numbers: W, F where kept, else 0, and every charge outside the floor.
// Next is the page's last rev when more follow, else 0: every rev is at
// least 1.
type Report struct {
	Work, Floor, Used uint64
	Counters          []Counter
	Next              uint64
}

// counterKey is whose a counter counts: the role's name, the UTC day and
// whose its places were.
type counterKey struct {
	role, day, athanor, kind, subject string
}

type counter struct {
	Counter
	role    string
	changed time.Time
	// byteMs is what its readings measured below one MiB-millisecond, kept
	// so that no reading's share is lost to rounding.
	byteMs uint64
	// cpuUs is its processor time below one millisecond, kept so.
	cpuUs uint64
	// measured is what its places' latest readings measure, which
	// PeakBytes follows; Bytes beside it is what they hold now, which for a
	// computer may hold a start's room as well (Entry.countedMeasured).
	measured uint64
}

// counters is what the ledger counts of who used what, by role, for
// CounterKeep: every role's counters and each role's last rev, which a
// role's restart keeps, since both are by its name.
type counters struct {
	// max is the most counters held, MaxCounters but in a test.
	max  int
	held map[counterKey]*counter
	// homes is how many of them are each home's, by its id, "" for nobody's and
	// for those of a keeper that runs for no home.
	homes map[string]int
	revs  map[string]uint64
	// uncounted is how many uses went uncounted since the boot, with every
	// counter held and none of them free to go.
	uncounted uint64
}

func newCounters() counters {
	return counters{max: MaxCounters, held: map[counterKey]*counter{}, homes: map[string]int{}, revs: map[string]uint64{}}
}

func dayOf(now time.Time) string { return now.UTC().Format(time.DateOnly) }

func (e *Entry) keyAt(now time.Time) counterKey {
	return counterKey{role: e.Role, day: dayOf(now), athanor: e.Athanor, kind: e.Kind, subject: e.Subject}
}

// at is the counter of key, made if it is not held; nil when it cannot be
// made, every counter held and none to go for it (room).
func (cs *counters) at(key counterKey, now time.Time) *counter {
	if c := cs.held[key]; c != nil {
		return c
	}
	if len(cs.held) >= cs.max && !cs.room(key) {
		cs.uncounted++
		return nil
	}
	c := &counter{Counter: Counter{Day: key.day, Athanor: key.athanor, Kind: key.kind, Subject: key.subject}, role: key.role}
	cs.held[key] = c
	cs.homes[key.home()]++
	return c
}

// room lets one counter go for one of key, and answers whether one could. One that
// holds bytes never goes. Of the others one of key's own home may, where it is of a
// past day, and any of a home that has more counters than that one. The first to go
// is one of the home that has the most (leaves.before). So what a home's many
// athanors were counted for is lost to that home alone, of its own it loses nothing
// of today, and a home whose counters all hold bytes keeps nobody from the room
// that another can make.
func (cs *counters) room(key counterKey) bool {
	own := key.home()
	var first leaves
	for k, c := range cs.held {
		it := leaves{key: k, counter: c, home: k.home(), past: c.Day < key.day}
		it.has = cs.homes[it.home]
		if c.Bytes > 0 || it.home == own && !it.past || it.home != own && it.has <= cs.homes[own] {
			continue
		}
		if first.counter == nil || it.before(first) {
			first = it
		}
	}
	if first.counter == nil {
		return false
	}
	cs.drop(first.key)
	return true
}

// leaves is a counter that may go: its key, its home, how many that home has, and
// whether it is of a past day.
type leaves struct {
	key counterKey
	*counter
	home string
	has  int
	past bool
}

// before is whether l goes before o: the home's that has more, by its id among
// equals; of one home's the one of a past day; and of those the oldest by its last
// change, then by its role and rev, each unique.
func (l leaves) before(o leaves) bool {
	if n := cmp.Or(cmp.Compare(o.has, l.has), cmp.Compare(l.home, o.home)); n != 0 {
		return n < 0
	}
	if l.past != o.past {
		return l.past
	}
	return older(l.counter, o.counter)
}

// drop lets the counter of key go.
func (cs *counters) drop(key counterKey) {
	delete(cs.held, key)
	home := key.home()
	if cs.homes[home]--; cs.homes[home] == 0 {
		delete(cs.homes, home)
	}
}

// home is the home that what the key counts is of (locushomes.Of).
func (k counterKey) home() string {
	home, _ := locushomes.Of(k.athanor)
	return home
}

func older(a, b *counter) bool {
	if n := a.changed.Compare(b.changed); n != 0 {
		return n < 0
	}
	if n := cmp.Compare(a.role, b.role); n != 0 {
		return n < 0
	}
	return a.Rev < b.Rev
}

// change gives c its role's next rev at now if it changed since before, in
// any field, or was made since: a counter made has no rev yet.
func (cs *counters) change(c *counter, before Counter, now time.Time) {
	if before.Rev != 0 && c.Counter == before {
		return
	}
	cs.revs[c.role]++
	c.Rev, c.changed = cs.revs[c.role], now
}

// withdraw takes e's bytes out of the counter they are in.
func (cs *counters) withdraw(e *Entry, now time.Time) {
	if c := e.counted; c != nil {
		before := c.Counter
		c.Bytes -= e.countedBytes
		c.measured -= e.countedMeasured
		cs.change(c, before, now)
	}
	e.counted, e.countedBytes, e.countedMeasured = nil, 0, 0
}

// deposit puts bytes of e's, and the measured part of them, in the
// counter of its key at now, made if it is not held, or counts them as
// uncounted.
func (cs *counters) deposit(e *Entry, bytes, measured uint64, now time.Time) {
	c := cs.at(e.keyAt(now), now)
	if c == nil {
		return
	}
	before := c.Counter
	c.Bytes += bytes
	c.measured += measured
	c.PeakBytes = max(c.PeakBytes, c.measured)
	e.counted, e.countedBytes, e.countedMeasured = c, bytes, measured
	cs.change(c, before, now)
}

// move moves e's bytes to the counter of its key at now, where they are not
// already.
func (cs *counters) move(e *Entry, now time.Time) {
	if e.counted == nil || e.counted == cs.held[e.keyAt(now)] {
		return
	}
	bytes, measured := e.countedBytes, e.countedMeasured
	cs.withdraw(e, now)
	cs.deposit(e, bytes, measured, now)
}

// read counts a reading of e: bytes it holds now, measured of them its
// readings' use, gap after its last reading within ReadingGap (0 for none),
// and ran microseconds of processor time. The counter of its key at now
// holds both in place of e's last, gains gap as measured, gap times
// measured as MiB-milliseconds and ran as processor time, and its peak
// follows what is measured: a place's bytes and measured are its reading,
// and a computer's bytes may hold a start's room beside its use.
func (cs *counters) read(e *Entry, bytes, measured uint64, gap time.Duration, ran uint64, now time.Time) {
	key := e.keyAt(now)
	if e.counted != nil && e.counted != cs.held[key] {
		cs.withdraw(e, now)
	}
	c := cs.at(key, now)
	if c == nil {
		return
	}
	before := c.Counter
	if e.counted == c {
		c.Bytes -= e.countedBytes
		c.measured -= e.countedMeasured
	}
	c.Bytes += bytes
	c.measured += measured
	c.PeakBytes = max(c.PeakBytes, c.measured)
	e.counted, e.countedBytes, e.countedMeasured = c, bytes, measured
	ms := uint64(gap.Milliseconds())
	c.MeasuredMs += ms
	// gap * measured in whole MiB-milliseconds, its remainder kept: ms is
	// at most ReadingGap's 2,000, so the product's high word is under 2^11
	// and the sum with a remainder under 2^20 shifts into 64 bits exactly.
	hi, lo := bits.Mul64(ms, measured)
	lo, carry := bits.Add64(lo, c.byteMs, 0)
	hi += carry
	c.MiBMs += hi<<44 | lo>>20
	c.byteMs = lo & (1<<20 - 1)
	c.addCPU(ran)
	cs.change(c, before, now)
}

// addCPU adds us microseconds of processor time to c, in whole
// milliseconds, its remainder kept.
func (c *counter) addCPU(us uint64) {
	us += c.cpuUs
	c.CPUMs += us / 1000
	c.cpuUs = us % 1000
}

// ran counts us microseconds of processor time of e's, with no reading, in
// the counter of its key at now, made if it is not held.
func (cs *counters) ran(e *Entry, us uint64, now time.Time) {
	if us == 0 {
		return
	}
	c := cs.at(e.keyAt(now), now)
	if c == nil {
		return
	}
	before := c.Counter
	c.addCPU(us)
	cs.change(c, before, now)
}

// killed counts a kill for memory, cause, at e's release at now.
func (cs *counters) killed(e *Entry, cause string, now time.Time) {
	c := cs.at(e.keyAt(now), now)
	if c == nil {
		return
	}
	before := c.Counter
	switch cause {
	case KillCap:
		c.Cap++
	case KillMachine:
		c.Machine++
	case KillEither:
		c.Either++
	}
	cs.change(c, before, now)
}

// sweep lets every counter go CounterKeep after its last change, unless it
// holds bytes.
func (cs *counters) sweep(now time.Time) {
	for k, c := range cs.held {
		if c.Bytes == 0 && now.Sub(c.changed) >= CounterKeep {
			cs.drop(k)
		}
	}
}

// report is the role's counters past after of the athanors that of says are
// asked about, all of them for nil, by rev, at most ReportCounters, and the last
// one's rev when more follow. Any other's are in no page of it, so that a page
// is empty only where nothing follows.
func (cs *counters) report(role string, after uint64, of func(athanor string) bool) ([]Counter, uint64) {
	var page []Counter
	for _, c := range cs.held {
		if c.role == role && c.Rev > after && (of == nil || of(c.Athanor)) {
			page = append(page, c.Counter)
		}
	}
	slices.SortFunc(page, func(a, b Counter) int { return cmp.Compare(a.Rev, b.Rev) })
	if len(page) <= ReportCounters {
		return page, 0
	}
	page = page[:ReportCounters]
	return page, page[len(page)-1].Rev
}
