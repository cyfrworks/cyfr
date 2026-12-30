// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"bytes"
	"runtime"
	"testing"
	"weak"
)

// What a buffer lets go of, dropped or read, is held by nothing of it, though
// entries that came with it stay: held on, it would be held uncharged.
func TestWhatABufferLetsGoOfIsHeldNoMore(t *testing.T) {
	line := func() []byte { return bytes.Repeat([]byte("x"), MaxLineBytes) }
	b := NewBuffer(false)
	var held []weak.Pointer[byte]
	for range MaxBufferBytes/MaxLineBytes + 1 { // two past the bound, each charged with its framing
		b.Append(line())
		held = append(held, weak.Make(&b.entries[len(b.entries)-1].Data[0]))
	}
	b.Take(uint64(len(held))-1, 0)
	runtime.GC()
	for i, p := range held {
		if last := i == len(held)-1; (p.Value() != nil) != last {
			t.Errorf("entry %d of %d is held: %v, with %d dropped and all but the last read", i+1, len(held), p.Value() != nil, b.Dropped())
		}
	}
	if b.Take(uint64(len(held)), 0); b.entries != nil || b.Held() != 0 {
		t.Errorf("a buffer read to its end holds a list of %d and %d bytes", cap(b.entries), b.Held())
	}
	b.Append(line())
	b.Stderr([]byte("why"))
	if b.KeepStderr(); b.entries != nil || b.Held() != 3 || b.StderrSnapshot().Tail(nil) != "why" {
		t.Errorf("a buffer that keeps its stderr alone holds %d bytes and tells %q", b.Held(), b.StderrSnapshot().Tail(nil))
	}
	runtime.KeepAlive(b)
}

func TestStderrSnapshotReportsTheTailItTook(t *testing.T) {
	b := NewBuffer(false)
	b.Stderr([]byte("before sample-value"))
	snapshot := b.StderrSnapshot()
	b.Stderr([]byte(" after"))
	b.DropTo(0)
	if got := snapshot.Tail([]string{"sample-value"}); got != "before "+maskMarker {
		t.Fatalf("snapshot reported %q", got)
	}
	if got := b.StderrSnapshot().Tail(nil); got != "" {
		t.Fatalf("after the drop stderr reported %q", got)
	}
}

func TestScratchStderrKeepsWholeMatchOrderAndHoldsBackTheRightEdge(t *testing.T) {
	b := NewBuffer(false)
	b.Stderr([]byte("abcdefgh1234 before sample-val"))
	secrets := []string{"cdefgh1234", "abcdefgh12", "sample-value"}
	if got := b.StderrSnapshot().Tail(secrets); got != "ab"+maskMarker+" before " {
		t.Fatalf("scratch stderr reported %q", got)
	}
}

func TestScratchStderrHoldsBackEverySplitOfALongerValue(t *testing.T) {
	const shorter, longer = "abcdefgh", "abcdefghijk"
	values := []string{shorter, longer}
	for cut := 0; cut < len(longer); cut++ {
		b := NewBuffer(false)
		b.Stderr([]byte("before " + longer[:cut]))
		if got := b.StderrSnapshot().Tail(values); got != "before " {
			t.Errorf("cut %d: scratch stderr reported %q", cut, got)
		}
		b.Stderr([]byte(longer[cut:] + " after"))
		if got := b.StderrSnapshot().Tail(values); got != "before "+maskMarker+" after" {
			t.Errorf("after cut %d: scratch stderr reported %q", cut, got)
		}
	}
}
