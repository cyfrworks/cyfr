// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package wiretest

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"strconv"
	"strings"
	"testing"
)

// pattern is a template and its fills: each @@ of the template, in
// order, is its fill's item written times times, joined by joiner, with
// {n} in the item its count from 1. An item is text or a pattern. It is
// the vector files' synthesize grammar, which Prima.Test.Synthesize reads
// on the Elixir side: one reader on each side.
type pattern struct {
	Template string `json:"template"`
	Fills    []struct {
		Item   json.RawMessage `json:"item"`
		Times  int             `json:"times"`
		Joiner string          `json:"joiner"`
	} `json:"fills"`
}

// Synthesis is a pattern and the SHA-256 of the text it makes.
type Synthesis struct {
	pattern
	SHA256 string `json:"sha256"`
}

func (p pattern) make(t testing.TB) string {
	t.Helper()
	var b strings.Builder
	rest := p.Template
	for i, f := range p.Fills {
		before, after, found := strings.Cut(rest, "@@")
		if !found {
			t.Fatalf("fill %d of %q has no @@ left", i, p.Template)
		}
		b.WriteString(before)
		var item string
		if raw := bytes.TrimSpace(f.Item); len(raw) > 0 && raw[0] == '"' {
			Value(t, raw, &item)
		} else {
			var inner pattern
			Value(t, raw, &inner)
			item = inner.make(t)
		}
		for n := 1; n <= f.Times; n++ {
			if n > 1 {
				b.WriteString(f.Joiner)
			}
			b.WriteString(strings.ReplaceAll(item, "{n}", strconv.Itoa(n)))
		}
		rest = after
	}
	if strings.Contains(rest, "@@") {
		t.Fatalf("%q has an @@ no fill fills", p.Template)
	}
	b.WriteString(rest)
	return b.String()
}

// Text is the text s makes, held to its digest before it is used.
func (s Synthesis) Text(t testing.TB) string {
	t.Helper()
	text := s.make(t)
	if got := SHA256(text); got != s.SHA256 {
		t.Fatalf("a synthesis makes %d bytes of sha256 %s; the vector says %s", len(text), got, s.SHA256)
	}
	return text
}

// SHA256 is the lowercase hexadecimal SHA-256 of s.
func SHA256(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

// Text is an input's text: JSON text, {"base64": b} for bytes that are no
// UTF-8, or {"synthesize": s}.
func Text(t testing.TB, raw json.RawMessage) string {
	t.Helper()
	if trimmed := bytes.TrimSpace(raw); len(trimmed) > 0 && trimmed[0] == '"' {
		var s string
		Value(t, trimmed, &s)
		return s
	}
	var o struct {
		Base64     *string    `json:"base64"`
		Synthesize *Synthesis `json:"synthesize"`
	}
	Value(t, raw, &o)
	switch {
	case o.Base64 != nil && o.Synthesize == nil:
		b, err := base64.StdEncoding.Strict().DecodeString(*o.Base64)
		if err != nil {
			t.Fatalf("%s: %v", raw, err)
		}
		return string(b)
	case o.Synthesize != nil && o.Base64 == nil:
		return o.Synthesize.Text(t)
	}
	t.Fatalf("a text of neither or both forms: %s", raw)
	return ""
}
