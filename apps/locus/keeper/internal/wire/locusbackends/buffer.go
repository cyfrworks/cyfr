// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"io"
	"unicode/utf8"
)

// lineOverhead is a line's or a chunk's share of an answer beside its text
// or bytes: its sequence number and the members around them.
const lineOverhead = 32

// ValidText is b made text: each maximal subpart of it that is no UTF-8
// replaced with one U+FFFD, Unicode's practice and Elixir's
// String.replace_invalid/1 (a lead byte and the continuation bytes that
// may follow it are one subpart; any other byte is one of its own).
func ValidText(b []byte) string {
	if utf8.Valid(b) {
		return string(b)
	}
	out := make([]byte, 0, len(b)+8)
	for i := 0; i < len(b); {
		c := b[i]
		if c < 0x80 {
			out = append(out, c)
			i++
			continue
		}
		n, lo, hi := sequence(c)
		k := 1
		for k < n && i+k < len(b) {
			next := b[i+k]
			if k == 1 && (next < lo || next > hi) || k > 1 && (next < 0x80 || next > 0xBF) {
				break
			}
			k++
		}
		if n > 0 && k == n {
			out = append(out, b[i:i+n]...)
		} else {
			out = append(out, "�"...)
		}
		i += k
	}
	return string(out)
}

// sequence is a lead byte's sequence length and the range its second byte
// takes; 0 for a byte that leads none.
func sequence(c byte) (n int, lo, hi byte) {
	switch {
	case c >= 0xC2 && c <= 0xDF:
		return 2, 0x80, 0xBF
	case c == 0xE0:
		return 3, 0xA0, 0xBF
	case c >= 0xE1 && c <= 0xEC, c == 0xEE, c == 0xEF:
		return 3, 0x80, 0xBF
	case c == 0xED:
		return 3, 0x80, 0x9F
	case c == 0xF0:
		return 4, 0x90, 0xBF
	case c >= 0xF1 && c <= 0xF3:
		return 4, 0x80, 0xBF
	case c == 0xF4:
		return 4, 0x80, 0x8F
	}
	return 0, 0, 0
}

// Lines frames a run session's stdout into its lines: split on "\n", each
// line's trailing "\r"s dropped, made text (ValidText) and masked (Mask),
// so what is buffered is what is answered. A line is bounded twice by
// MaxLineBytes, as written (its "\r"s counted, its newline come or not)
// and as answered: past either it kills the process, and the lines before
// it stand, so the buffer holds no line an answer could not carry.
type Lines struct {
	values  []string
	partial []byte
	killed  bool
}

// NewLines is a framer masking with the owner's secrets.
func NewLines(secrets []string) *Lines { return &Lines{values: Masked(secrets)} }

func (Lines) String() string             { return "Lines(..)" }
func (Lines) GoString() string           { return "Lines(..)" }
func (Lines) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, "Lines(..)") }

// Write is the lines data completes, in order, and whether a line past its
// bound kills the process; after a kill it frames nothing more.
func (l *Lines) Write(data []byte) (lines []string, killed bool) {
	if l.killed {
		return nil, true
	}
	for {
		i := bytes.IndexByte(data, '\n')
		if i < 0 {
			break
		}
		if len(l.partial)+i > MaxLineBytes {
			l.killed = true
			return lines, true
		}
		raw := append(l.partial, data[:i]...)
		l.partial = nil
		line, ok := l.line(raw)
		if !ok {
			l.killed = true
			return lines, true
		}
		lines = append(lines, line)
		data = data[i+1:]
	}
	if len(l.partial)+len(data) > MaxLineBytes {
		l.killed = true
		return lines, true
	}
	l.partial = append(l.partial, data...)
	return lines, false
}

// Flush is the part with no newline left once the process is gone, as a
// line of its own if there is one, and whether that line is past its
// bound as answered, which kills as a line does.
func (l *Lines) Flush() (line string, ok, killed bool) {
	if l.killed || len(l.partial) == 0 {
		return "", false, l.killed
	}
	raw := l.partial
	l.partial = nil
	if line, ok = l.line(raw); !ok {
		l.killed = true
		return "", false, true
	}
	return line, true, false
}

// line is raw as answered, and whether that is within MaxLineBytes.
func (l *Lines) line(raw []byte) (string, bool) {
	text := Mask(ValidText(bytes.TrimRight(raw, "\r")), l.values)
	return text, len(text) <= MaxLineBytes
}

// Entry is a line of a run session, or a chunk of a terminal's bytes, as
// the buffer holds it and an answer carries it.
type Entry struct {
	Seq  uint64
	Data []byte
	cost uint64
}

// Buffer is one session's buffer of numbered lines or chunks and the
// stderr it keeps (Prima's text, "The buffer"): each entry charged its
// bytes and LineChargeBytes, at most MaxBufferBytes and MaxBufferLines of
// them, the oldest dropped and counted past either; an `after` lets go of
// every entry at or below it, and the same `after` answers the same
// entries again.
type Buffer struct {
	terminal    bool
	entries     []Entry
	bytes       uint64
	nextSeq     uint64
	dropped     uint64
	stderr      []byte
	stderrBytes uint64
}

func (Buffer) String() string             { return "Buffer(..)" }
func (Buffer) GoString() string           { return "Buffer(..)" }
func (Buffer) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, "Buffer(..)") }

// NewBuffer is an empty buffer of a run session, or of a terminal's.
func NewBuffer(terminal bool) *Buffer { return &Buffer{terminal: terminal, nextSeq: 1} }

// Append buffers one line, or a terminal's bytes in chunks of at most
// MaxChunkBytes, each numbered next, dropping the oldest past the bounds.
func (b *Buffer) Append(data []byte) {
	if !b.terminal {
		b.push(data)
		return
	}
	for len(data) > MaxChunkBytes {
		b.push(data[:MaxChunkBytes])
		data = data[MaxChunkBytes:]
	}
	if len(data) > 0 {
		b.push(data)
	}
}

func (b *Buffer) push(data []byte) {
	e := Entry{Seq: b.nextSeq, Data: append([]byte(nil), data...), cost: b.costOf(data)}
	b.nextSeq++
	b.entries = append(b.entries, e)
	b.bytes += charge(data)
	for b.bytes > MaxBufferBytes || len(b.entries) > MaxBufferLines {
		b.dropOldest()
	}
}

func charge(data []byte) uint64 { return uint64(len(data)) + LineChargeBytes }

func (b *Buffer) dropOldest() {
	b.letGo()
	b.dropped++
}

// letGo lets go of the oldest entry, and of the list itself with the last: what
// the list still held of either would be held uncharged.
func (b *Buffer) letGo() {
	b.bytes -= charge(b.entries[0].Data)
	b.entries[0] = Entry{}
	if b.entries = b.entries[1:]; len(b.entries) == 0 {
		b.entries = nil
	}
}

// costOf is what an entry costs an answer: a line its text as JSON writes
// it, quotes included, a chunk its bytes in base64, and lineOverhead.
func (b *Buffer) costOf(data []byte) uint64 {
	if b.terminal {
		return uint64(base64.StdEncoding.EncodedLen(len(data))) + lineOverhead
	}
	n := uint64(2)
	for _, c := range data {
		switch {
		case c == '"' || c == '\\' || c == '\b' || c == '\t' || c == '\n' || c == '\f' || c == '\r':
			n += 2
		case c < 0x20:
			n += 6
		default:
			n++
		}
	}
	return n + lineOverhead
}

// Take lets go of every entry at or below after, then answers, of those
// past it, the first whatever it costs, so a reader always goes on, and
// each next one whose cost fits bound with those before it; their whole
// cost, which the answer asks the answering count for; and how many
// between after and the first past it were dropped. Asked again with the
// same after, it answers the same entries.
func (b *Buffer) Take(after, bound uint64) (taken []Entry, cost, dropped uint64) {
	for len(b.entries) > 0 && b.entries[0].Seq <= after {
		b.letGo()
	}
	first := b.nextSeq
	if len(b.entries) > 0 {
		first = b.entries[0].Seq
	}
	if first > after+1 {
		dropped = first - after - 1
	}
	for _, e := range b.entries {
		if len(taken) > 0 && cost+e.cost > bound {
			break
		}
		cost += e.cost
		taken = append(taken, e)
	}
	return taken, cost, dropped
}

// Past is whether an entry past after is buffered.
func (b *Buffer) Past(after uint64) bool {
	return len(b.entries) > 0 && b.entries[len(b.entries)-1].Seq > after
}

// Count, FirstSeq and Dropped are how many entries the buffer holds, the
// first's number (the next's when it holds none) and how many it dropped.
func (b *Buffer) Count() int { return len(b.entries) }
func (b *Buffer) FirstSeq() uint64 {
	if len(b.entries) == 0 {
		return b.nextSeq
	}
	return b.entries[0].Seq
}
func (b *Buffer) Dropped() uint64 { return b.dropped }

// Held is what the buffer holds of the role's unread count: its entries'
// charges and the stderr it keeps.
func (b *Buffer) Held() uint64 { return b.bytes + uint64(len(b.stderr)) }

// KeepStderr lets go of every entry, none of which is read any more, and keeps
// the stderr, which a status still shows.
func (b *Buffer) KeepStderr() { b.entries, b.bytes = nil, 0 }

// DropTo drops the oldest entries, counted as the bounds count them, until
// the buffer holds at most bytes, and with none left drops the stderr kept
// whole: cut to its end, it could begin within a credential, which only
// masking the whole of it hides.
func (b *Buffer) DropTo(bytes uint64) {
	for b.Held() > bytes && len(b.entries) > 0 {
		b.dropOldest()
	}
	if b.Held() > bytes {
		b.stderr = nil
	}
}

// Stderr keeps the last StderrTailBytes and StderrTailSlackBytes more of
// the process's stderr, and counts every byte.
func (b *Buffer) Stderr(data []byte) {
	b.stderrBytes += uint64(len(data))
	b.stderr = last(append(b.stderr, data...), StderrTailBytes+StderrTailSlackBytes)
}

// StderrBytes is how many bytes of stderr the process wrote, kept or not:
// a status's stderr_bytes.
func (b *Buffer) StderrBytes() uint64 { return b.stderrBytes }

// StderrKept is how many bytes of stderr the buffer keeps, at most
// StderrTailBytes and StderrTailSlackBytes together.
func (b *Buffer) StderrKept() uint64 { return uint64(len(b.stderr)) }

// StderrSnapshot is the stderr a scratch program can report at one instant.
type StderrSnapshot struct {
	kept    []byte
	written uint64
}

func (StderrSnapshot) String() string             { return "StderrSnapshot(..)" }
func (StderrSnapshot) GoString() string           { return "StderrSnapshot(..)" }
func (StderrSnapshot) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, "StderrSnapshot(..)") }

// StderrSnapshot takes a view that can be masked after releasing the buffer
// lock. Stderr only appends beyond these bytes and copies the next tail.
func (b *Buffer) StderrSnapshot() StderrSnapshot {
	return StderrSnapshot{kept: b.stderr, written: b.stderrBytes}
}

// Tail masks the kept bytes whole and holds back an unfinished value at
// the right edge. If stderr began before the kept bytes, it also discards
// the first leftOut bytes of the masked text. The rest is cut to its last
// StderrTailBytes and made text.
func (s StderrSnapshot) Tail(secrets []string) string {
	values := Masked(secrets)
	end := len(s.kept) - unfinishedSuffix(s.kept, values)
	masked := maskBefore(string(s.kept), values, end)
	if s.written > uint64(len(s.kept)) {
		masked = masked[min(len(masked), leftOut(values)):]
	}
	return ValidText(last([]byte(masked), StderrTailBytes))
}

// End is the last StderrEndBytes of the tail, which the answer that says how
// its process ended carries.
func (s StderrSnapshot) End(secrets []string) string {
	tail := s.Tail(secrets)
	if past := len(tail) - StderrEndBytes; past > 0 {
		tail = tail[past:]
		for !utf8.RuneStart(tail[0]) {
			tail = tail[1:]
		}
	}
	return tail
}

// leftOut is how much of a cut stream's masked front a tail leaves out:
// the larger of StderrTailSlackBytes and the longest masked value's length
// times len(maskMarker) over minMaskedBytes, rounded up. A credential begun
// before the kept bytes leaves at most its length less a byte, and masking
// a value inside that part (at least minMaskedBytes, replaced by the
// marker) grows it by at most that factor; an environment value may be
// longer than the slack (the keeper takes one of up to
// protocol.MaxValueBytes).
func leftOut(values []string) int {
	n := StderrTailSlackBytes
	for _, v := range values {
		n = max(n, (len(v)*len(maskMarker)+minMaskedBytes-1)/minMaskedBytes)
	}
	return n
}

// last is the last keep bytes of data, copied to their own size.
func last(data []byte, keep int) []byte {
	if len(data) <= keep {
		return append([]byte(nil), data...)
	}
	return append([]byte(nil), data[len(data)-keep:]...)
}

// Holding is one session's holding of the role's unread count.
type Holding struct {
	Holder string
	Bytes  uint64
}

// Over is which holder drops and to what past the unread bound: the one
// holding most, among equals the one whose hold passed the bound
// (passedBy), to its holding less the excess, at least 0; ok is false
// within the bound.
func Over(holdings []Holding, bound uint64, passedBy string) (holder string, to uint64, ok bool) {
	var total uint64
	most := -1
	for i, h := range holdings {
		total += h.Bytes
		if most < 0 || h.Bytes > holdings[most].Bytes || h.Bytes == holdings[most].Bytes && h.Holder == passedBy {
			most = i
		}
	}
	if total <= bound || most < 0 {
		return "", 0, false
	}
	excess := total - bound
	h := holdings[most]
	if h.Bytes > excess {
		to = h.Bytes - excess
	}
	return h.Holder, to, true
}
