// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"bytes"
	"sort"
	"strings"
	"unicode/utf8"
)

// Masked are the values masking replaces, of an owner's credential values
// (Prima's masked_values): each value and its last word after a space, so
// a value given with its scheme ("Bearer <token>") is masked bare too, of
// at least eight bytes, each once, the longest first. Prima orders them by
// String.length/1, which counts graphemes; here a character is a rune,
// which a credential's characters are.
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
	sort.SliceStable(values, func(i, j int) bool {
		return utf8.RuneCountInString(values[i]) > utf8.RuneCountInString(values[j])
	})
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

// MaskValue is a JSON value as wirejson reads one with every string in it
// masked, an object's member names among them; of two names masked alike
// the later in byte order is kept, as Prima's map is built.
func MaskValue(v any, values []string) any {
	switch t := v.(type) {
	case string:
		return Mask(t, values)
	case []any:
		out := make([]any, len(t))
		for i, e := range t {
			out[i] = MaskValue(e, values)
		}
		return out
	case map[string]any:
		names := make([]string, 0, len(t))
		for name := range t {
			names = append(names, name)
		}
		sort.Strings(names)
		out := make(map[string]any, len(t))
		for _, name := range names {
			out[Mask(name, values)] = MaskValue(t[name], values)
		}
		return out
	}
	return v
}

// Masker masks a terminal's output as a stream (Prima's masker/1): a value
// split across two writes is masked as one, the end of a write that
// begins a value held until the bytes after it settle whether the value
// follows. One masker serves one session for its life. It holds the
// owner's credentials: nothing prints it.
type Masker struct {
	values  [][]byte
	longest int
	firsts  [256]bool
	held    []byte
}

// NewMasker is a masker of the secrets' masked values, holding nothing.
func NewMasker(secrets []string) *Masker {
	m := &Masker{}
	for _, v := range Masked(secrets) {
		m.values = append(m.values, []byte(v))
		m.longest = max(m.longest, len(v))
		m.firsts[v[0]] = true
	}
	return m
}

func (*Masker) String() string { return "Masker(..)" }

// Chunk is the next bytes of the output masked: every value they complete
// replaced with [REDACTED], and the end of them that begins one held back.
// What it answers may be empty.
func (m *Masker) Chunk(b []byte) []byte {
	if len(m.values) == 0 {
		return b
	}
	buf := append(m.held, b...)
	var out []byte
	for {
		hold := m.holdFrom(buf)
		at, n := m.match(buf)
		if at >= 0 && at < hold {
			out = append(append(out, buf[:at]...), maskMarker...)
			buf = buf[at+n:]
			continue
		}
		out = append(out, buf[:hold]...)
		m.held = append([]byte(nil), buf[hold:]...)
		return out
	}
}

// End is what the masker holds when the output ends: nothing, or
// [REDACTED] in place of a value's beginning, which is never released.
func (m *Masker) End() []byte {
	if len(m.held) == 0 {
		return nil
	}
	return []byte(maskMarker)
}

// match is the leftmost occurrence of a value in buf, the longest of those
// there (Erlang's binary:match/2), or -1.
func (m *Masker) match(buf []byte) (at, n int) {
	at = -1
	for _, v := range m.values {
		i := bytes.Index(buf, v)
		if i >= 0 && (at < 0 || i < at || (i == at && len(v) > n)) {
			at, n = i, len(v)
		}
	}
	return at, n
}

// holdFrom is where buf's end begins a value it does not complete: the
// first such place within the longest value's reach of the end, else
// len(buf).
func (m *Masker) holdFrom(buf []byte) int {
	for at := max(len(buf)-m.longest+1, 0); at < len(buf); at++ {
		if !m.firsts[buf[at]] {
			continue
		}
		tail := buf[at:]
		for _, v := range m.values {
			if len(v) > len(tail) && bytes.Equal(v[:len(tail)], tail) {
				return at
			}
		}
	}
	return len(buf)
}
