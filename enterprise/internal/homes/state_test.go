// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"encoding/json"
	"errors"
	"maps"
	"math"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

var states = []store.State{store.Closed, store.Waking, store.Open, store.Draining, store.Barred, store.Moving, store.Standby, store.Removed}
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
		{store.Barred, HandedOver}:      store.Moving,
		{store.Barred, Deleted}:         store.Removed,
		{store.Moving, Answered}:        store.Open,
		{store.Moving, Ended}:           store.Moving,
		{store.Moving, Arrived}:         store.Removed,
		{store.Moving, Reclaimed}:       store.Closed,
		{store.Moving, RestoreBegun}:    store.Barred,
		{store.Moving, RestoreDeclared}: store.Moving,
		{store.Standby, Answered}:       store.Open,
		{store.Standby, Ended}:          store.Standby,
		{store.Standby, Arrived}:        store.Removed,
		{store.Standby, RestoreBegun}:   store.Barred,
		{store.Removed, Deleted}:        store.Removed,
		{store.Removed, RestoreBegun}:   store.Barred,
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
		store.Barred: store.Barred, store.Moving: store.Moving, store.Standby: store.Standby, store.Removed: store.Removed,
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
		if IsName(name) != is {
			t.Errorf("%q: %v", name, !is)
		}
	}
}

// A new home's name is one that others reach the machine by, and what is
// refused is told the rule it breaks.
func TestANewHomesNameIsOneOthersReachItBy(t *testing.T) {
	for _, name := range []string{"home.example", "a.b", "home-01.sub.example", "1.example", "localhost.example", "xn--hme-sna.example"} {
		if err := NewName(name); err != nil {
			t.Errorf("%q: %v", name, err)
		}
	}
	for name, rule := range map[string]string{
		"": "not empty", "Home.example": "lower case", "home.example:443": "letters, digits and hyphens", "home.example.": "letters, digits and hyphens",
		"127.0.0.1": "no IP address", "10.1": "no IP address", "home.1": "no IP address", "0x7f.1": "no IP address", "home.0x1f": "no IP address", "1": "no IP address",
		"localhost": "neither localhost nor under it", "home.localhost": "neither localhost nor under it", "a.b.localhost": "neither localhost nor under it",
		"home": "has a dot in it", "cyfr": "has a dot in it", "[::1]": "letters, digits and hyphens", "::1": "letters, digits and hyphens",
	} {
		if err := NewName(name); err == nil || !strings.Contains(err.Error(), rule) {
			t.Errorf("%q: %v, and not that a home's name is %s", name, err, rule)
		}
	}
	for text, is := range map[string]bool{"abcdefghijklmnop": true, "qrstuvwxyz234567": true, "abcdefghijklmno": false, "abcdefghijklmnopq": false, "abcdefghijklmno1": false, "Abcdefghijklmnop": false, "home.example": false, "": false} {
		if IsID(text) != is {
			t.Errorf("%q: %v", text, !is)
		}
	}
}

// The account directory's address is one a home reads, and nothing in it is
// a secret: it names no user, and has no query and no fragment.
func TestTheAccountDirectorysAddressIsOneAHomeReads(t *testing.T) {
	for _, address := range []string{
		"https://cyfr.run", "http://localhost:4000", "http://127.0.0.1:8080", "https://a-b.example:444", "http://alice.example:443",
		"https://cyfr.run/a/b%2Fc", "https://cyfr.run/accounts",
	} {
		if !IsDirectory(address) {
			t.Errorf("%s is none", address)
		}
	}
	for _, address := range []string{
		"", "cyfr.run", "https://", "ftp://cyfr.run", "HTTPS://cyfr.run", "https://CYFR.run", "https://cyfr.run/", "https://cyfr.run/a/", "https://cyfr.run//a",
		"https://cyfr.run:443", "http://cyfr.run:80", "https://cyfr.run:0443", "https://cyfr.run:65536", "https://cyfr.run:", "https://-a.example", "https://a..example",
		"https://me@cyfr.run", "https://me:secret@cyfr.run", "https://cyfr.run?key=secret", "https://cyfr.run/a?key=secret", "https://cyfr.run/a#secret", "https://cyfr.run#secret",
		"https://[::1]", "https://cyfr.run/a b", "https://cyfr.run/%zz", " https://cyfr.run", "https://cyfr.run\n", "https://cyfr.run/" + strings.Repeat("a", 2048),
	} {
		if IsDirectory(address) {
			t.Errorf("%q is one", address)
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
	users := Users{First: 50000, Last: 50009}
	unknown := func(int) bool { return false }
	given := map[int]bool{}
	for want := 50000; want < 50010; want += 2 {
		cyfrd, teller, err := users.next(0, given, unknown)
		// The same as long as nothing changed.
		again, _, _ := users.next(0, given, unknown)
		if err != nil || cyfrd != want || teller != want+1 || again != cyfrd {
			t.Errorf("%d and %d, %v, and then %d", cyfrd, teller, err, again)
		}
		given[cyfrd], given[teller] = true, true
	}
	if cyfrd, _, err := users.next(0, given, unknown); !errors.Is(err, errNoUsers) {
		t.Errorf("one more was given %d, %v", cyfrd, err)
	}
	// What a home that is gone had is there again.
	delete(given, 50004)
	if _, _, err := users.next(0, given, unknown); err == nil {
		t.Error("one of two was enough")
	}
	delete(given, 50005)
	if cyfrd, _, err := users.next(0, given, unknown); err != nil || cyfrd != 50004 {
		t.Errorf("%d, %v", cyfrd, err)
	}
	// One of either's is the machine's: neither is given.
	for _, taken := range []int{50000, 50001} {
		cyfrd, _, err := users.next(0, nil, func(id int) bool { return id == taken })
		if err != nil || cyfrd != 50002 {
			t.Errorf("with %d taken: %d, %v", taken, cyfrd, err)
		}
	}
	// Those that come after the last are given first, whatever is free before
	// them, and after all of them the first again.
	given = map[int]bool{50004: true, 50005: true}
	for _, one := range [][2]int{{0, 50000}, {50000, 50002}, {50002, 50006}, {50006, 50008}, {50008, 50000}, {49000, 50000}, {60000, 50000}} {
		if cyfrd, teller, err := users.next(one[0], given, unknown); err != nil || cyfrd != one[1] || teller != one[1]+1 {
			t.Errorf("after %d: %d and %d, %v", one[0], cyfrd, teller, err)
		}
	}
	// The last number is given only with the one before it.
	if _, _, err := (Users{First: 50000, Last: 50000}).next(0, nil, unknown); err == nil {
		t.Error("one number was enough")
	}
}

// A number that does not fit is cut off to another by whoever hands it to the
// kernel: 1<<32 to root.
func TestAHomesUsersAreNumbersThatAreUsers(t *testing.T) {
	known := func(int) bool { return false }
	for _, users := range []Users{
		{0, 0}, {0, 59_999}, {999, 59_999}, {-1, 59_999}, {50_000, 50_000}, {50_001, 50_000}, {50_000, -1},
		{50_000, 1 << 32}, {50_000, math.MaxUint32}, {50_000, math.MaxUint32 - 1},
		{4_294_967_296, 4_294_967_299}, {4_294_987_296, 4_295_027_295}, {math.MinInt, math.MaxInt},
		// A Locus's, or some of them.
		{40_001, 49_999}, {30_101, 30_102}, {49_999, 59_999}, {1_000, 10_001}, {1_000, 59_999},
	} {
		if err := users.Check(); err == nil {
			t.Errorf("%+v may be given", users)
		}
		if cyfrd, teller, err := users.next(0, nil, known); err == nil {
			t.Errorf("%+v: %d and %d were given", users, cyfrd, teller)
		}
	}
	for _, users := range []Users{{1_000, 1_001}, {1_000, 10_000}, {50_000, 59_999}, {math.MaxUint32 - 3, math.MaxUint32 - 2}} {
		cyfrd, teller, err := users.next(0, nil, known)
		if err != nil || cyfrd != users.First || teller != users.Last && users.Last-users.First == 1 {
			t.Errorf("%+v: %d and %d, %v", users, cyfrd, teller, err)
		}
	}
	// Nobody's are passed over, and what is beside one with it.
	for _, first := range []int{65_533, 65_534, 65_535} {
		cyfrd, teller, err := Users{first, 65_540}.next(0, nil, known)
		if err != nil || cyfrd < 65_536 || teller != cyfrd+1 {
			t.Errorf("from %d: %d and %d, %v", first, cyfrd, teller, err)
		}
	}
	// A node of such numbers is none, and has made nothing by then.
	did := new(deeds)
	_, err := New(t.Context(), Config{Users: Users{4_294_967_296, 4_294_987_296}, Rows: &rows{deeds: did}, Machine: &machine{deeds: did}, MostOpen: 1})
	if err == nil || len(did.take()) != 0 {
		t.Errorf("a node was made: %v", err)
	}
}

// What a home and its teller hold to by themselves, the node counts on.
func TestTheBoundsOfAHomeAreItsOwn(t *testing.T) {
	of := func(vector, section, name string) int64 {
		text, err := os.ReadFile("../../../contracts/vectors/" + vector)
		if err != nil {
			t.Fatal(err)
		}
		var whole map[string]json.RawMessage
		var bounds map[string]int64
		if err := errors.Join(json.Unmarshal(text, &whole), json.Unmarshal(whole[section], &bounds)); err != nil {
			t.Fatal(err)
		}
		return bounds[name]
	}
	if is := of("replica_wire.json", "bounds", "lease_ms"); is != leaseFor.Milliseconds() {
		t.Errorf("a home's lease stands for %d ms, and %s here", is, leaseFor)
	}
	if is := of("teller_transfer.json", "limits", "bundle_bytes"); is != mostBundle {
		t.Errorf("a teller's bundle spans %d bytes at the most, and %d here", is, mostBundle)
	}
}

// Whatever a Locus runs is a user of this machine's too, by the same number.
func TestNoHomesUserIsOneThatALocusGives(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/locus_roles.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors struct{ Roles []map[string]any }
	if err := json.Unmarshal(text, &vectors); err != nil || len(vectors.Roles) != 3 {
		t.Fatalf("%d roles, %v", len(vectors.Roles), err)
	}
	seen := 0
	for _, role := range vectors.Roles {
		for _, name := range []string{"uid", "first_uid", "last_uid", "kept_first_uid", "kept_last_uid", "kept_gid"} {
			id, is := role[name].(float64)
			if !is {
				continue
			}
			seen++
			if err := (Users{First: int(id), Last: int(id) + 1}).Check(); err == nil {
				t.Errorf("the %v's %s, %d, may be a home's", role["name"], name, int(id))
			}
		}
	}
	if seen != 12 {
		t.Errorf("%d numbers are a Locus's", seen)
	}
	if err := DefaultUsers.Check(); err != nil {
		t.Error(err)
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
