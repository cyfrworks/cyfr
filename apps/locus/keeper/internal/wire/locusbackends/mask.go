// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"sort"
	"strings"
	"unicode/utf8"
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

// minEncodedChars is how long a value is that is looked for encoded too
// (Prima's MIN_ENCODED_CHARS).
const minEncodedChars = 4

// Spells is whether name, a hostname, holds any of secrets, each value or its
// last word after a space, whatever case either is in: as it is or, where it has
// minEncodedChars characters or more, in base64 of either alphabet with its
// padding or without, or in hexadecimal (Prima's Forms::is_in_name; what a
// hostname cannot spell, a value's JSON and percent encodings, is not looked
// for). A name cannot be masked: one that holds a value is told nobody.
func Spells(name string, secrets []string) bool {
	name = strings.ToLower(name)
	for _, secret := range secrets {
		words := strings.Split(secret, " ")
		for _, value := range []string{secret, words[len(words)-1]} {
			if value == "" {
				continue
			}
			forms := []string{value}
			if utf8.RuneCountInString(value) >= minEncodedChars {
				b := []byte(value)
				forms = append(forms, base64.RawStdEncoding.EncodeToString(b), base64.RawURLEncoding.EncodeToString(b), hex.EncodeToString(b))
			}
			for _, form := range forms {
				if strings.Contains(name, strings.ToLower(form)) {
					return true
				}
			}
		}
	}
	return false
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
