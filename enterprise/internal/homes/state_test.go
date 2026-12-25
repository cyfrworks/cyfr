// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"errors"
	"maps"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

var states = []store.State{store.Closed, store.Waking, store.Open, store.Draining, store.Barred, store.Moving, store.Removed}
var events = []Event{Asked, Answered, Dismissed, Ended, RestoreBegun, RestoreDeclared, HandedOver, Arrived, Reclaimed, Deleted}

// Every state with every event: what is not here moves nothing.
func TestAHomeMovesAsItsTableHasIt(t *testing.T) {
	type move struct {
		from  store.State
		event Event
	}
	want := map[move]store.State{
		{store.Closed, Asked}:           store.Waking,
		{store.Closed, RestoreBegun}:    store.Barred,
		{store.Closed, HandedOver}:      store.Moving,
		{store.Closed, Deleted}:         store.Removed,
		{store.Waking, Answered}:        store.Open,
		{store.Waking, Ended}:           store.Closed,
		{store.Open, Dismissed}:         store.Draining,
		{store.Open, Ended}:             store.Closed,
		{store.Draining, Ended}:         store.Closed,
		{store.Barred, RestoreDeclared}: store.Closed,
		{store.Moving, Arrived}:         store.Removed,
		{store.Moving, Reclaimed}:       store.Closed,
	}
	for _, from := range states {
		for _, event := range events {
			to, moved := Next(from, event)
			if want, moves := want[move{from, event}]; moved != moves || to != want {
				t.Errorf("%s, %s: %q, %v", from, event, to, moved)
			}
		}
	}
	if len(moves) != len(states) {
		t.Errorf("the table has %v", slices.Sorted(maps.Keys(moves)))
	}
}

func TestARestartClosesWhatWasRunningAndNothingElse(t *testing.T) {
	want := map[store.State]store.State{
		store.Closed: store.Closed, store.Waking: store.Closed, store.Open: store.Closed, store.Draining: store.Closed,
		store.Barred: store.Barred, store.Moving: store.Moving, store.Removed: store.Removed,
	}
	for _, state := range states {
		if got := Restarted(state); got != want[state] {
			t.Errorf("%s: %s", state, got)
		}
	}
}

func TestTheBackOffDoublesUpToAMinute(t *testing.T) {
	for i, seconds := range []int{1, 2, 4, 8, 16, 32, 60, 60} {
		if got := backOff(i + 1); got != time.Duration(seconds)*time.Second {
			t.Errorf("after %d faults: %s", i+1, got)
		}
	}
	if got := backOff(1 << 30); got != time.Minute {
		t.Errorf("after very many: %s", got)
	}
}

func TestAHomesNameIsAHostname(t *testing.T) {
	long := strings.Repeat("a", 63)
	for name, is := range map[string]bool{
		"home": true, "home-01.example": true, "1.2": true, long + ".example": true,
		strings.Repeat(long+".", 3) + strings.Repeat("a", 61): true,
		strings.Repeat(long+".", 3) + strings.Repeat("a", 62): false,
		"": false, "Home.example": false, "home.example:443": false, "home.example.": false, ".example": false,
		"-home.example": false, "home-.example": false, "ho_me.example": false, "*.example": false, "[::1]": false,
		"home example": false, long + "a.example": false, "höme.example": false, "home.example\n": false,
	} {
		if isName(name) != is {
			t.Errorf("%q: %v", name, !is)
		}
	}
}

func TestAnIDIsAHomes(t *testing.T) {
	drawn := map[string]bool{}
	for range 100 {
		id := newID()
		if len(id) != 16 || strings.Trim(id, "abcdefghijklmnopqrstuvwxyz234567") != "" || drawn[id] {
			t.Errorf("%q", id)
		}
		drawn[id] = true
	}
}

func TestEveryHomeIsGivenTwoUsersThatNothingElseHas(t *testing.T) {
	users := Users{First: 20000, Last: 20009}
	unknown := func(int) bool { return false }
	given := map[int]bool{}
	for want := 20000; want < 20010; want += 2 {
		cyfrd, teller, err := users.next(given, unknown)
		// The same as long as nothing changed.
		again, _, _ := users.next(given, unknown)
		if err != nil || cyfrd != want || teller != want+1 || again != cyfrd {
			t.Errorf("%d and %d, %v, and then %d", cyfrd, teller, err, again)
		}
		given[cyfrd], given[teller] = true, true
	}
	if cyfrd, _, err := users.next(given, unknown); !errors.Is(err, errNoUsers) {
		t.Errorf("one more was given %d, %v", cyfrd, err)
	}
	// What a home that is gone had is there again.
	delete(given, 20004)
	if _, _, err := users.next(given, unknown); err == nil {
		t.Error("one of two was enough")
	}
	delete(given, 20005)
	if cyfrd, _, err := users.next(given, unknown); err != nil || cyfrd != 20004 {
		t.Errorf("%d, %v", cyfrd, err)
	}
	// One of either's is the machine's: neither is given.
	for _, taken := range []int{20000, 20001} {
		cyfrd, _, err := users.next(nil, func(id int) bool { return id == taken })
		if err != nil || cyfrd != 20002 {
			t.Errorf("with %d taken: %d, %v", taken, cyfrd, err)
		}
	}
	// The last number is given only with the one before it.
	if _, _, err := (Users{First: 20000, Last: 20000}).next(nil, unknown); err == nil {
		t.Error("one number was enough")
	}
}

func TestTheMachinesOwnUsersAreKnown(t *testing.T) {
	if !Known(0) {
		t.Error("root is not known")
	}
	if Known(59_998) {
		t.Skip("this machine has a user 59998")
	}
}
