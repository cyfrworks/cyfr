// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"slices"
	"strings"
	"testing"
	"time"
)

// A home has a quarter of the places, and is refused at once past that. Where none are
// left, the longest there of the home that has most gives way to one that has less, and
// nobody does to one that has as much as any.
func TestPlacesAreForEveryHome(t *testing.T) {
	p := newPlaces(16)
	var gave []string
	take := func(home, name string) bool { return p.take(home, 1, func() { gave = append(gave, name) }) != nil }
	for _, home := range []string{"a", "b", "c", "d"} {
		for _, n := range []string{"1", "2", "3", "4"} {
			if !take(home, home+n) {
				t.Fatalf("%s has no place", home+n)
			}
		}
		if take(home, home+"5") {
			t.Fatalf("%s has more than a quarter", home)
		}
	}
	if len(gave) != 0 {
		t.Fatalf("%v gave way with nobody else there", gave)
	}
	for _, n := range []string{"1", "2", "3"} {
		if !take("e", "e"+n) {
			t.Fatalf("a fifth home has no place %s", n)
		}
	}
	if slices.Sort(gave); !slices.Equal(gave, []string{"a1", "b1", "c1"}) && len(gave) != 3 || slices.ContainsFunc(gave, func(n string) bool { return !strings.HasSuffix(n, "1") }) {
		t.Fatalf("%v gave way", gave)
	}
	// They have three or four each: the even part is three, and one that has four gives one.
	if !take("e", "e4") || len(gave) != 4 {
		t.Fatalf("a home's fourth place: %v gave way", gave)
	}
	if take("e", "e5") || p.all() != 16 {
		t.Fatalf("%d places are taken of 16", p.all())
	}
}

// What stands still in the room gives way to what its own home asks, or, where the room is
// full, to anybody's where its home has more than an even part: one that has a little of
// it loses nothing to one that asks for much.
func TestAHomeThatHasLittleLosesNothingToOneThatAsksForMuch(t *testing.T) {
	a := newAsks()
	a.still = 100 * time.Millisecond
	ended := make(chan string, 8)
	has := func(home string, bytes int64) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if _, ok := a.take(ctx, home, bytes, func(r *request) { ended <- home; r.gone() }); !ok {
			t.Fatalf("%s has no room", home)
		}
	}
	has("little", 10_000)
	time.Sleep(20 * time.Millisecond) // sleep-ok: it stands still for longer than the others
	for _, home := range []string{"one", "two", "three"} {
		has(home, a.share)
	}
	has("asks", a.share)
	if gave := <-ended; gave == "little" || len(ended) != 0 {
		t.Fatalf("%s gave way, and %d more", gave, len(ended))
	}
}
