// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"bytes"
	"fmt"
	"io"
	"sort"
	"strings"
)

// Masked are the values masking replaces, of an owner's credential values
// (Prima's masked_values): each value and its last word after a space, so
// a value given with its scheme ("Bearer <token>") is masked bare too, of
// at least eight bytes, each once, the longest first by bytes and those of
// equal length in the order given, so a value that holds another is masked
// whole.
func Masked(secrets []string) []string {
	var values []string
	seen := map[string]bool{}
	for _, secret := range secrets {
		words := strings.Split(secret, " ")
		for _, v := range []string{secret, words[len(words)-1]} {
			if len(v) >= minMaskedBytes && !seen[v] {
				seen[v] = true
				values = append(values, v)
			}
		}
	}
	sort.SliceStable(values, func(i, j int) bool { return len(values[i]) > len(values[j]) })
	return values
}

// Mask is text with every masked value replaced with [REDACTED], value by
// value in Masked's order (Prima's mask/2 of a string). A run's lines and a
// status's stderr tail pass through it.
func Mask(text string, values []string) string {
	for _, v := range values {
		text = strings.ReplaceAll(text, v, maskMarker)
	}
	return text
}

// Masker masks a terminal's output as a stream (Prima's masker/1): a value
// split across two writes is masked as one, the end of a write that
// begins a value held until the bytes after it settle whether the value
// follows. One masker serves one session for its life. It holds the
// owner's credentials: nothing prints it.
type Masker struct {
	values []string
	held   []byte
}

// NewMasker is a masker of the secrets' masked values, holding nothing.
func NewMasker(secrets []string) *Masker {
	return &Masker{values: Masked(secrets)}
}

func (Masker) String() string             { return "Masker(..)" }
func (Masker) GoString() string           { return "Masker(..)" }
func (Masker) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, "Masker(..)") }

// Chunk is the next bytes of the output masked: every value they complete
// replaced with [REDACTED], and the end of them that begins one held back.
// What it answers may be empty.
func (m *Masker) Chunk(b []byte) []byte {
	if len(m.values) == 0 {
		return b
	}
	if len(b) == 0 {
		return nil
	}
	buf := append(m.held, b...)
	// At each start record the longest complete match, or -1 if the
	// suffix here could still complete a longer match in the next write.
	matches := make([]int, len(buf))
	prefix := make([]int, min(len(buf), len(m.values[0])))
	for _, value := range m.values {
		if at := bytes.IndexByte(buf, value[0]); at >= 0 {
			recordMatches(value, buf[at:], prefix, matches[at:])
		}
	}

	var out []byte
	start := 0
	for at := 0; at < len(buf); {
		n := matches[at]
		if n < 0 {
			m.held = append([]byte(nil), buf[at:]...)
			return append(out, buf[start:at]...)
		}
		if n == 0 {
			at++
			continue
		}
		out = append(append(out, buf[start:at]...), maskMarker...)
		at += n
		start = at
	}
	m.held = nil
	return append(out, buf[start:]...)
}

// End is what the masker holds when the output ends: nothing, or
// [REDACTED] in place of a value's beginning, which is never released.
func (m *Masker) End() []byte {
	if len(m.held) == 0 {
		return nil
	}
	return []byte(maskMarker)
}

// recordMatches scans buf once for value using Knuth–Morris–Pratt. Its
// prefix table gives the next longest prefix after a mismatch or a complete
// match, so overlaps are recorded too. At the end that same table gives
// every proper prefix that is a suffix of buf.
func recordMatches(value string, buf []byte, prefix, matches []int) {
	limit := min(len(value), len(buf))
	for i, n := 1, 0; i < limit; i++ {
		for n > 0 && value[i] != value[n] {
			n = prefix[n-1]
		}
		if value[i] == value[n] {
			n++
		}
		prefix[i] = n
	}

	n := 0
	for i, c := range buf {
		for n > 0 && c != value[n] {
			n = prefix[n-1]
		}
		if c == value[n] {
			n++
		}
		if n == len(value) {
			start := i + 1 - n
			if matches[start] >= 0 {
				matches[start] = max(matches[start], n)
			}
			n = prefix[n-1]
		}
	}
	for ; n > 0; n = prefix[n-1] {
		matches[len(buf)-n] = -1
	}
}
