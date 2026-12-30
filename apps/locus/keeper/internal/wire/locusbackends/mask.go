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
	return maskBefore(text, values, len(text))
}

// maskBefore carries the end of the bytes that may be shown through whole
// replacements. A replacement across the end is left out whole.
func maskBefore(text string, values []string, end int) string {
	for _, value := range values {
		whole := end == len(text)
		if !whole {
			visible := end
			for from := 0; from < end; {
				at := strings.Index(text[from:], value)
				if at < 0 || from+at >= end {
					break
				}
				start := from + at
				from = start + len(value)
				if from > end {
					visible -= end - start
					break
				}
				visible = visible - len(value) + len(maskMarker)
			}
			end = visible
		}
		text = strings.ReplaceAll(text, value, maskMarker)
		if whole {
			end = len(text)
		}
	}
	return text[:end]
}

// Masker masks a terminal's output as a stream (Prima's masker/1): a value
// split across two writes is masked as one, the end of a write that
// begins a value held until the bytes after it settle whether the value
// follows. Each value keeps its match state across writes. One masker serves
// one session for its life and holds the
// owner's credentials: nothing prints it.
type Masker struct {
	matches []prefixMatch
	firsts  [256]bool
	held    string // the prefix that spells the unsettled bytes
	came    uint64
	settled uint64
	whole   map[uint64]int // longest complete match at each unsettled start
}

// NewMasker is a masker of the secrets' masked values, holding nothing.
func NewMasker(secrets []string) *Masker {
	values := Masked(secrets)
	m := &Masker{matches: make([]prefixMatch, len(values))}
	for i, value := range values {
		m.matches[i].value = value
		m.firsts[value[0]] = true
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
	if len(m.matches) == 0 {
		return b
	}
	var out []byte
	for i := 0; i < len(b); {
		if m.held == "" && !m.firsts[b[i]] {
			end := i + 1
			for end < len(b) && !m.firsts[b[end]] {
				end++
			}
			m.came += uint64(end - i)
			m.settled = m.came
			if i == 0 && end == len(b) {
				return b
			}
			out = append(out, b[i:end]...)
			i = end
			continue
		}
		out = m.take(out, b[i])
		i++
	}
	return out
}

// take advances each match by one new byte and releases the settled bytes.
// The previous prefix and the new byte spell everything that may be released.
func (m *Masker) take(out []byte, next byte) []byte {
	previous, from := m.held, m.settled
	m.came++
	m.held = ""
	for i := range m.matches {
		match := &m.matches[i]
		if match.take(next) {
			if m.whole == nil {
				m.whole = make(map[uint64]int)
			}
			n := len(match.value)
			at := m.came - uint64(n)
			m.whole[at] = max(m.whole[at], n)
		}
		if match.seen > len(m.held) {
			m.held = match.value[:match.seen]
		}
	}

	open := m.came - uint64(len(m.held))
	plain := from
	for at := from; at < open && len(m.whole) > 0; {
		n := m.whole[at]
		if n == 0 {
			at++
			continue
		}
		out = appendSeen(out, previous, next, plain-from, at-from)
		out = append(out, maskMarker...)
		delete(m.whole, at)
		end := at + uint64(n)
		for i := at + 1; i < end && len(m.whole) > 0; i++ {
			delete(m.whole, i)
		}
		if end > open {
			// A prefix begun inside this match is no longer visible.
			m.keep(int(m.came - end))
			open = m.came - uint64(len(m.held))
		}
		at, plain = end, end
	}
	m.settled = open
	return appendSeen(out, previous, next, plain-from, open-from)
}

func appendSeen(out []byte, previous string, next byte, start, end uint64) []byte {
	if start == end {
		return out
	}
	stop := min(end, uint64(len(previous)))
	out = append(out, previous[start:stop]...)
	if end > stop {
		out = append(out, next)
	}
	return out
}

func (m *Masker) keep(left int) {
	m.held = ""
	for i := range m.matches {
		match := &m.matches[i]
		if left == 0 {
			match.seen = 0
		} else {
			for match.seen > left {
				match.seen = match.shorter[match.seen-1]
			}
		}
		if match.seen > len(m.held) {
			m.held = match.value[:match.seen]
		}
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

// unfinishedSuffix is the most bytes at the end of buf that could still
// grow into a value. Only bytes within a value's reach of the end can start it.
func unfinishedSuffix(buf []byte, values []string) int {
	longest := 0
	var match prefixMatch
	for _, value := range values {
		tail := buf[max(0, len(buf)-len(value)+1):]
		if at := bytes.IndexByte(tail, value[0]); at >= 0 {
			match = prefixMatch{value: value, shorter: match.shorter[:0]}
			for _, c := range tail[at:] {
				match.take(c)
			}
			longest = max(longest, match.seen)
		}
	}
	return longest
}

// prefixMatch carries one value's Knuth–Morris–Pratt state across writes.
// shorter is learned as far as needed: for each prefix it holds the length
// of the longest shorter prefix it ends with.
type prefixMatch struct {
	value       string
	seen        int
	shorter     []int
	comparisons *int // counts byte comparisons when a test asks for them
}

// take accepts one byte and reports a complete match, keeping its longest
// proper prefix that could be the beginning of a later match.
func (m *prefixMatch) take(c byte) bool {
	for !m.equal(m.value[m.seen], c) {
		if m.seen == 0 {
			return false
		}
		m.seen = m.shorter[m.seen-1]
	}
	if m.seen == len(m.shorter) {
		m.learn()
	}
	m.seen++
	if m.seen != len(m.value) {
		return false
	}
	m.seen = m.shorter[m.seen-1]
	return true
}

func (m *prefixMatch) learn() {
	at := len(m.shorter)
	if at == 0 {
		m.shorter = append(m.shorter, 0)
		return
	}
	n := m.shorter[at-1]
	for !m.equal(m.value[at], m.value[n]) {
		if n == 0 {
			m.shorter = append(m.shorter, 0)
			return
		}
		n = m.shorter[n-1]
	}
	m.shorter = append(m.shorter, n+1)
}

func (m *prefixMatch) equal(a, b byte) bool {
	if m.comparisons != nil {
		*m.comparisons += 1
	}
	return a == b
}
