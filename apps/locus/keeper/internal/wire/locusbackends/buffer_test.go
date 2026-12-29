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
	if b.KeepStderr(); b.entries != nil || b.Held() != 3 || b.StderrTail(nil) != "why" {
		t.Errorf("a buffer that keeps its stderr alone holds %d bytes and tells %q", b.Held(), b.StderrTail(nil))
	}
	runtime.KeepAlive(b)
}
