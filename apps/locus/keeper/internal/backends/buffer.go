// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"slices"
	"sync"

	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// buffers is what every session's process has written and the service has
// not yet answered, and the stderr each keeps, of every home: one lock over all
// of it and the role's one count of unread output (Prima's text, "The buffer").
// Past its bound what is dropped is of the home whose sessions hold most
// together, among equals the one whose write passed it, so that no home's
// writing drops a line of one that holds less. Within that home the session
// holding most, among equals the one whose write passed the bound, drops its
// oldest lines or chunks, then the stderr it keeps whole (locusbackends.Over,
// Buffer.DropTo). One lock makes that choice exact: no session's holding moves
// while it is made.
//
// It takes no other lock and does no I/O: the table may read it under its
// own lock, never the other way round.
type buffers struct {
	mu         sync.Mutex
	bound      uint64
	total      uint64
	outs       map[*output]uint64 // each session's holding as last charged
	maskStderr func(lb.StderrSnapshot, []string) string
}

// output is one session's output as the role holds it. The session's event
// goroutine alone uses its framer or masker. The buffers lock guards the
// published buffer, the process's end, and the channel readers wait on,
// closed and replaced at each change.
type output struct {
	home    string // whose session's it is
	id      string
	secrets []string
	buf     *lb.Buffer
	lines   *lb.Lines
	masker  terminalMasker

	// refusedHosts are the hosts its process asked for by name and did not
	// reach, as the keeper said them.
	refusedHosts []protocol.RefusedHost

	ended    bool
	exitCode *int
	endedBy  string
	wake     chan struct{}
	gone     bool // forgotten: never charged to the count again
}

// terminalMasker is the stream of masked bytes for one terminal.
type terminalMasker interface {
	Chunk([]byte) []byte
	End() []byte
}

func newBuffers(bound uint64) *buffers {
	return &buffers{bound: bound, outs: map[*output]uint64{}, maskStderr: lb.StderrSnapshot.Tail}
}

// open is the output of a session of home's, masking with its owner's secrets,
// entered in the count holding nothing.
func (b *buffers) open(home, id string, terminal bool, secrets []string) *output {
	o := &output{home: home, id: id, secrets: secrets, buf: lb.NewBuffer(terminal), wake: make(chan struct{})}
	if terminal {
		o.masker = lb.NewMasker(secrets)
	} else {
		o.lines = lb.NewLines(secrets)
	}
	b.mu.Lock()
	b.outs[o] = 0
	b.mu.Unlock()
	return o
}

// keepStderr lets go of all o buffered for its readers, who are gone, and keeps
// its stderr, counted.
func (b *buffers) keepStderr(o *output) {
	b.mu.Lock()
	defer b.mu.Unlock()
	o.buf.KeepStderr()
	b.chargeLocked(o)
}

// forget takes a forgotten session's output out of the count for good: a
// read or a write that still holds it charges nothing.
func (b *buffers) forget(o *output) {
	b.mu.Lock()
	b.total -= b.outs[o]
	delete(b.outs, o)
	o.gone = true
	b.mu.Unlock()
}

// stdout buffers what the process wrote to its stdout, framed and masked,
// and answers whether a line past its bound must kill it.
func (b *buffers) stdout(o *output, data []byte) (killed bool) {
	var lines []string
	if o.lines != nil {
		lines, killed = o.lines.Write(data)
	} else {
		data = o.masker.Chunk(data)
	}

	b.mu.Lock()
	defer b.mu.Unlock()
	if o.lines != nil {
		for _, line := range lines {
			o.buf.Append([]byte(line))
		}
	} else {
		o.buf.Append(data)
	}
	b.changedLocked(o)
	return killed
}

// stderr keeps what the process wrote to its stderr.
func (b *buffers) stderr(o *output, data []byte) {
	b.mu.Lock()
	defer b.mu.Unlock()
	o.buf.Stderr(data)
	b.changedLocked(o)
}

// stdinTimeout records the input fault readers hear after the process ends.
func (b *buffers) stdinTimeout(o *output) {
	b.mu.Lock()
	o.endedBy = lb.EndStdinTimeout
	b.mu.Unlock()
}

// refused is a host the process asked for by name and did not reach. One that
// spells a value it was shown is not kept.
func (b *buffers) refused(o *output, host protocol.RefusedHost) {
	if lb.Spells(host.Host, o.secrets) {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(o.refusedHosts) < lb.MaxRefusedHosts {
		o.refusedHosts = append(o.refusedHosts, host)
	}
}

// end is the process's end: what the framer or masker still holds is
// buffered, and every later answer says it ended, with its exit code and
// what ended it for memory where its own end was known (byService false).
// It answers whether the last line was past its bound.
func (b *buffers) end(o *output, exit protocol.Exited, byService bool) (killed bool) {
	var last []byte
	if o.lines != nil {
		var line string
		var ok bool
		if line, ok, killed = o.lines.Flush(); ok {
			last = []byte(line)
		}
	} else {
		last = o.masker.End()
	}

	b.mu.Lock()
	defer b.mu.Unlock()
	if o.ended {
		return false
	}
	if last != nil {
		o.buf.Append(last)
	}
	o.ended = true
	if !byService {
		o.endedBy = ""
		if exit.Code != nil {
			code := *exit.Code
			o.exitCode = &code
		}
		if exit.Memory != nil {
			o.endedBy = *exit.Memory
		}
	}
	b.changedLocked(o)
	return killed
}

// stop is the end of a session whose process never ran, or whose end the
// keeper will not tell: its readers are answered that it ended.
func (b *buffers) stop(o *output) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if !o.ended {
		o.ended = true
		b.changedLocked(o)
	}
}

// changedLocked charges o's holding anew, drops past the bound, and wakes
// o's readers.
func (b *buffers) changedLocked(o *output) {
	b.chargeLocked(o)
	for b.total > b.bound {
		home, others := b.holdsMostLocked(o.home)
		var holdings []lb.Holding
		byID := map[string]*output{}
		for out, held := range b.outs {
			if out.home == home {
				holdings = append(holdings, lb.Holding{Holder: out.id, Bytes: held})
				byID[out.id] = out
			}
		}
		// What is left of the bound for that home beside what the others hold,
		// who are within it: the write that passed it is of a home that holds as
		// much as it passed it by.
		holder, to, ok := lb.Over(holdings, b.bound-min(b.bound, others), o.id)
		if !ok {
			break
		}
		h := byID[holder]
		before := b.outs[h]
		h.buf.DropTo(to)
		b.chargeLocked(h)
		if b.outs[h] == before {
			break // it holds nothing more it may drop
		}
		if h != o {
			h.wakeLocked()
		}
	}
	o.wakeLocked()
}

// holdsMostLocked is the home whose sessions hold most together, writes, whose
// write it was, among equals, and what every other home's hold.
func (b *buffers) holdsMostLocked(writes string) (home string, others uint64) {
	held := map[string]uint64{}
	for out, bytes := range b.outs {
		held[out.home] += bytes
	}
	home = writes
	for its, bytes := range held {
		if bytes > held[home] {
			home = its
		}
	}
	return home, b.total - held[home]
}

func (b *buffers) chargeLocked(o *output) {
	if o.gone {
		return
	}
	held := o.buf.Held()
	b.total = b.total - b.outs[o] + held
	b.outs[o] = held
}

func (o *output) wakeLocked() {
	close(o.wake)
	o.wake = make(chan struct{})
}

// reading is what a recv or an output answers at one instant: some of the
// entries, their cost to the answer, how many before them were dropped, the
// hosts its process was refused so far, and the session's end. The end is told with the last entry and not before, since a
// reader that is told of it reads no more: a session that ended with entries its
// reader has not been given runs on, as its reader sees it.
type reading struct {
	entries  []lb.Entry
	cost     uint64
	dropped  uint64
	refused  []protocol.RefusedHost
	running  bool
	exitCode *int
	endedBy  string
	// stderr is what the process wrote of its errors, once running is false,
	// and stderrBytes how much that was.
	stderr      lb.StderrSnapshot
	stderrBytes uint64
}

// over has r say how o's process ended, whose lock is its caller's.
func (r *reading) over(o *output) {
	r.exitCode, r.endedBy = o.exitCode, o.endedBy
	r.stderr, r.stderrBytes = o.buf.StderrSnapshot(), o.buf.StderrBytes()
}

// read answers, of o's entries past after, those an answer of bound bytes
// takes, once there is one past after or the process ended (ready); else
// what it answers now and the channel a change of o closes.
func (b *buffers) read(o *output, after, bound uint64) (r reading, ready bool, wake <-chan struct{}) {
	b.mu.Lock()
	defer b.mu.Unlock()
	ready = o.buf.Past(after) || o.ended
	if r.entries, r.cost, r.dropped = o.buf.Take(after, bound); len(r.entries) > 0 {
		after = r.entries[len(r.entries)-1].Seq
	}
	r.refused = slices.Clone(o.refusedHosts)
	if r.running = !o.ended || o.buf.Past(after); !r.running {
		r.over(o)
	}
	b.chargeLocked(o)
	return r, ready, o.wake
}

// stands is what o answers a reader past after that there is no room to give an
// entry to.
func (b *buffers) stands(o *output, after uint64) (r reading) {
	b.mu.Lock()
	defer b.mu.Unlock()
	_, _, r.dropped = o.buf.Take(after, 0)
	r.refused = slices.Clone(o.refusedHosts)
	if r.running = !o.ended || o.buf.Past(after); !r.running {
		r.over(o)
	}
	b.chargeLocked(o)
	return r
}

// state is whether o's process ended and what ended it for memory.
func (b *buffers) state(o *output) (ended bool, endedBy string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return o.ended, o.endedBy
}

// stderrSnapshot takes a scratch program's stderr for a status, or just the
// byte count for a kept program.
func (b *buffers) stderrSnapshot(o *output, kept bool) (lb.StderrSnapshot, uint64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if kept {
		return lb.StderrSnapshot{}, o.buf.StderrBytes()
	}
	return o.buf.StderrSnapshot(), 0
}
