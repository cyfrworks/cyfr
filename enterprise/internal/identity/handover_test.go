// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package identity

import (
	"crypto/ed25519"
	"errors"
	"strings"
	"testing"
)

func TestAHandoverIsOfTheNodeThatSignedItAndOfNothingElse(t *testing.T) {
	a, err := Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	b, err := Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	known := func(from string) (ed25519.PublicKey, bool) { return a.Public(), from == a.ID() }
	const home = "abcdefghijklmnop"
	text, err := a.HandsOver(home, b.ID(), 7)
	if err != nil {
		t.Fatal(err)
	}
	want := Handover{From: a.ID(), To: b.ID(), Home: home, Opening: 7}
	if is, err := ReadHandover(text, known); err != nil || is != want {
		t.Errorf("it is %+v, %v", is, err)
	}
	if is, err := Says(text); err != nil || is != want {
		t.Errorf("it says %+v, %v", is, err)
	}
	signs := func(by *Key, m Message) []byte {
		text, err := by.Sign(m)
		if err != nil {
			t.Fatal(err)
		}
		return text
	}
	whole := Message{From: a.ID(), To: b.ID(), Of: handoverOf, Kind: handoverKind, About: home, Body: []byte(`{"opening":7}`)}
	other := func(change func(*Message)) Message { m := whole; change(&m); return m }
	forged, err := b.HandsOver(home, a.ID(), 7)
	if err != nil {
		t.Fatal(err)
	}
	for what, text := range map[string][]byte{
		"nothing":              nil,
		"another home's":       []byte(strings.Replace(string(text), home, "ponmlkjihgfedcba", 1)),
		"of one not known":     forged,
		"by another's key":     signs(b, whole),
		"of another sort":      signs(a, other(func(m *Message) { m.Of = "place" })),
		"of another kind":      signs(a, other(func(m *Message) { m.Kind = "places" })),
		"to itself":            signs(a, other(func(m *Message) { m.To = a.ID() })),
		"to no node":           signs(a, other(func(m *Message) { m.To = "nobody" })),
		"after no opening":     signs(a, other(func(m *Message) { m.Body = []byte(`{"opening":0}`) })),
		"with something more":  signs(a, other(func(m *Message) { m.Body = []byte(`{"opening":7,"node":"x"}`) })),
		"with more after that": signs(a, other(func(m *Message) { m.Body = []byte(`{"opening":7}{}`) })),
	} {
		if is, err := ReadHandover(text, known); !errors.Is(err, ErrUnsigned) {
			t.Errorf("%s: it is taken for %+v, %v", what, is, err)
		}
	}
}
