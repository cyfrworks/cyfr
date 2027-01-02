// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/backends/backendstest"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// Two homes on one service, which name everything alike: the same athanor, the
// same row, the same program, session key, kept home and nonces, at the same
// generation and epoch. Whatever becomes of one is nothing to the other.

const (
	homeA = "aaaaaaaaaaaaaaaa"
	homeB = "bbbbbbbbbbbbbbbb"
	keyA  = "a1"
	keyB  = "b2"
	keyC  = "c3" // another, which a home may have next
)

func hexKey(of string) string { return strings.Repeat(of, 32) }

// twoHomes is a service of two homes, each asked after again every few
// milliseconds for as long as it has anything here, and a client of each.
func twoHomes(t *testing.T) (a, b *ownerRig) {
	t.Helper()
	r := newRig(t, loadVectors(t), given{})
	r.svc.o.Keys.Every, r.svc.o.Keys.Again = 2*time.Millisecond, 2*time.Millisecond
	r.homes.knows(homeA, hexKey(keyA))
	r.homes.knows(homeB, hexKey(keyB))
	return r.clientOf(t, homeA, keyA), r.clientOf(t, homeB, keyB)
}

// A home of another release is refused what it says, and the log names it once: it
// asks again and again. Another beside it is served.
func TestTheLogNamesAHomeOfAnotherReleaseOnce(t *testing.T) {
	a, b := twoHomes(t)
	log := &warnings{testLog: testLog{t}}
	a.svc.o.Log = log
	a.c.Speaks = lb.Version - 1
	for range 3 {
		if said := a.c.Hello(t); said.Status != 409 || said.Body["error"] != "version" {
			t.Fatalf("a home of another release is answered %d %s", said.Status, said.Raw)
		}
	}
	if said := b.c.Hello(t); said.Status != 200 {
		t.Fatalf("the home beside it is answered %d %s", said.Status, said.Raw)
	}
	log.mu.Lock()
	defer log.mu.Unlock()
	if len(log.said) != 1 || !strings.HasPrefix(log.said[0], homeA+" is of another release") {
		t.Fatalf("the log was told %q", log.said)
	}
}

// warnings keeps what the log is warned of.
type warnings struct {
	testLog
	mu   sync.Mutex
	said []string
}

func (l *warnings) Warn(format string, args ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.said = append(l.said, fmt.Sprintf(format, args...))
}

// clientOf is home's client of the rig, which signs under key.
func (r *rig) clientOf(t *testing.T, home, key string) *ownerRig {
	t.Helper()
	root, _ := macenvelope.DecodeRoot(hexKey(key))
	o := &ownerRig{rig: r, c: &backendstest.Client{Home: home, Root: root, Base: "http://" + r.addr, G: 3, CyfrBoot: "boot_k2",
		Now: func() int64 { return r.clock.Now().UnixMilli() }}}
	t.Cleanup(o.wg.Wait)
	return o
}

// theOwner is the owner each home has, by the same names.
func (r *ownerRig) theOwner() lb.Owner { return r.c.Owner("ath_a", "mcp_a", 1) }

// runs says hello, syncs the home's owner and opens its session in its kept
// home, whose id it answers.
func (r *ownerRig) runs(t *testing.T) string {
	t.Helper()
	if a := r.c.Hello(t); a.Status != 200 {
		t.Fatalf("%s's hello: %s", r.c.Home, a.Raw)
	}
	r.sync(t, r.theOwner(), 600_000, program("kept", nil))
	return r.open(t, r.theOwner(), 1, map[string]any{"home_id": "vlt_one"})
}

// spawnOf is the spawn of a session.
func (r *rig) spawnOf(t *testing.T, id string) *scriptSpawn {
	t.Helper()
	r.keeper.mu.Lock()
	defer r.keeper.mu.Unlock()
	sp := r.keeper.spawns[id]
	if sp == nil {
		t.Fatalf("the keeper made no spawn for %s", id)
	}
	return sp
}

// releasedWith is the grace of each release of the session that was asked for.
func (r *rig) releasedWith(t *testing.T, id string) []int64 {
	sp := r.spawnOf(t, id)
	r.keeper.mu.Lock()
	defer r.keeper.mu.Unlock()
	return slices.Clone(sp.graces)
}

// stillRuns fails unless the home's session goes on: it takes a line, its owner
// is renewed and runs, and nobody asked for its release.
func (r *ownerRig) stillRuns(t *testing.T, id, after string) {
	t.Helper()
	if a := r.c.Session(t, r.theOwner(), "send", map[string]any{"session": id, "lines": []string{"x"}}); a.Body["status"] != "running" {
		t.Fatalf("after %s, %s's session answered %s", after, r.c.Home, a.Raw)
	}
	renew := r.c.Control(t, "renew", map[string]any{"lease_ms": 60_000, "owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a", "e": 1}}})
	if renewed, _ := renew.Body["renewed"].([]any); len(renewed) != 1 {
		t.Fatalf("after %s, %s's owner was renewed as %s", after, r.c.Home, renew.Raw)
	}
	if got := r.releasedWith(t, id); len(got) != 0 {
		t.Fatalf("after %s, %s's session was released with %v", after, r.c.Home, got)
	}
}

// eventually waits, within a bound, for cond.
func eventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); !cond(); {
		if time.Now().After(deadline) {
			t.Fatalf("%s did not come", what)
		}
		time.Sleep(time.Millisecond) // sleep-ok: a bounded poll of what another goroutine does
	}
}

// gone has the keeper report the session's process gone.
func (r *rig) gone(t *testing.T, id string) {
	t.Helper()
	r.process(t, "gone", process{Session: id, Released: true})
}

func TestTwoHomesThatNameEverythingAlikeAreNothingToEachOther(t *testing.T) {
	a, b := twoHomes(t)
	idA, idB := a.runs(t), b.runs(t)
	asked := map[string]bool{}
	a.keeper.mu.Lock()
	for _, place := range a.keeper.placed {
		asked[place.Athanor] = true
	}
	a.keeper.mu.Unlock()
	if want := map[string]bool{homeA + "/ath_a": true, homeB + "/ath_a": true}; !reflect.DeepEqual(asked, want) {
		t.Fatalf("places were asked for of %v, not %v", asked, want)
	}

	// Each home's list has its own kept home alone, by its own athanor's name.
	for _, h := range []*ownerRig{a, b} {
		if got := h.c.Control(t, "disks", map[string]any{}); !strings.Contains(got.Raw, `"disks":[{"athanor":"ath_a","home_ids":["vlt_one"]}]`) {
			t.Fatalf("%s's kept homes are %s", h.c.Home, got.Raw)
		}
	}

	// A's key verifies nothing that is said as B's, whichever message.
	forged := a.clientOf(t, homeB, keyA)
	forged.c.Boot = b.c.Boot
	for what, got := range map[string]backendstest.Answer{
		"hello":  forged.c.Hello(t),
		"status": forged.c.Control(t, "status", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}}}),
		"send":   forged.c.Session(t, b.theOwner(), "send", map[string]any{"session": idB, "lines": []string{"x"}}),
		"close": forged.c.Close(t, b.theOwner(), map[string]any{"program": "fetch", "home_id": "vlt_one", "key": "k", "mode": "run",
			"lifetime": b.c.Lifetime(1)}),
	} {
		if got.Code() != "unauthorized" {
			t.Fatalf("a %s of B's under A's key answered %s", what, got.Raw)
		}
	}
	b.stillRuns(t, idB, "what A's key signed as B's")
	// Nor does either reach the other's session by its id.
	if got := a.c.Session(t, a.theOwner(), "send", map[string]any{"session": idB, "lines": []string{"x"}}); got.Code() != "unknown_session" {
		t.Fatalf("A's message to B's session answered %s", got.Raw)
	}

	// What A ends is its own: by a reconcile, by a release,
	// by its disk's removal, and by a later generation of it.
	ends := func(what string, end func() backendstest.Answer) {
		t.Helper()
		done := a.async(end)
		eventually(t, "the end of A's session by "+what, func() bool { return len(a.releasedWith(t, idA)) > 0 })
		if got := a.releasedWith(t, idA); !reflect.DeepEqual(got, []int64{lb.StopGraceMs}) {
			t.Fatalf("by %s A's session was released with %v", what, got)
		}
		a.gone(t, idA)
		if got := answerWithin(t, done, what); got.Status != 200 {
			t.Fatalf("%s: %s", what, got.Raw)
		}
		b.stillRuns(t, idB, "A's "+what)
	}
	again := func(n int) {
		t.Helper()
		a.sync(t, a.theOwner(), 600_000, program("kept", nil))
		idA = a.open(t, a.theOwner(), n, map[string]any{"home_id": "vlt_one"})
	}
	owners := []map[string]any{{"athanor": "ath_a", "server": "mcp_a", "e": 1}}
	ends("reconcile", func() backendstest.Answer { return a.c.Control(t, "reconcile", map[string]any{}) })
	again(2)
	ends("release", func() backendstest.Answer { return a.c.Control(t, "release", map[string]any{"owners": owners}) })
	again(3)
	ends("disk's removal", func() backendstest.Answer { return a.c.Control(t, "remove_disk", map[string]any{"athanor": "ath_a"}) })
	again(4)
	a.c.G = 4
	ends("later generation", func() backendstest.Answer {
		a.c.Hello(t)
		return a.c.Sync(t, a.theOwner(), 60_000, 600_000, program("kept", nil), map[string]map[string]string{"fetch": {"API_TOKEN": canary}})
	})
	// B's generation is below A's, and its sequence far below.
	if got := b.c.Hello(t); got.Status != 200 {
		t.Fatalf("B's hello after A's later generation: %s", got.Raw)
	}
}

// A home whose file goes has every session of its ended with no grace, which is
// asked of one that is ending already too, whoever waits of it answered, and nothing taken for it;
// the other goes on, and is renewed.
func TestAHomeThatIsKnownNoMoreEndsAlone(t *testing.T) {
	a, b := twoHomes(t)
	idA, idB := a.runs(t), b.runs(t)
	second := a.open(t, a.theOwner(), 2, map[string]any{"home_id": "vlt_one", "key": "k2"})
	waiting := a.parks.Load()
	reads := a.async(func() backendstest.Answer {
		return a.c.Session(t, a.theOwner(), "recv", map[string]any{"session": idA, "after": 0, "max_wait_ms": 30_000})
	})
	a.waitParks(t, waiting+1)
	closes := a.async(func() backendstest.Answer {
		return a.c.Close(t, a.theOwner(), map[string]any{"program": "fetch", "home_id": "vlt_one", "key": "k2", "mode": "run", "lifetime": a.c.Lifetime(2)})
	})
	a.waitParks(t, waiting+2)
	eventually(t, "the close's release", func() bool { return len(a.releasedWith(t, second)) == 1 })

	a.homes.forgets(homeA)
	for what, done := range map[string]<-chan backendstest.Answer{"the read": reads, "the close": closes} {
		if got := answerWithin(t, done, what); got.Code() != "unauthorized" {
			t.Fatalf("%s of a home known no more answered %s", what, got.Raw)
		}
	}
	eventually(t, "the releases with no grace", func() bool {
		return reflect.DeepEqual(a.releasedWith(t, idA), []int64{0}) && reflect.DeepEqual(a.releasedWith(t, second), []int64{lb.StopGraceMs, 0})
	})
	tab := a.svc.partOf(homeA).t
	tab.mu.Lock()
	owners, keyless := len(tab.owners), tab.word.keys.Zero()
	tab.mu.Unlock()
	if owners != 0 || !keyless {
		t.Fatalf("%d owners are left of a home known no more, its keys let go of: %v", owners, keyless)
	}
	spawns := a.keeper.saw()["spawns"]
	for what, got := range map[string]backendstest.Answer{
		"hello": a.c.Hello(t),
		"sync":  a.c.Sync(t, a.theOwner(), 60_000, 600_000, program("kept", nil), map[string]map[string]string{"fetch": {"API_TOKEN": canary}}),
		"open":  a.openOf(t, a.theOwner(), 3, map[string]any{"home_id": "vlt_one"}),
	} {
		if got.Code() != "unauthorized" {
			t.Fatalf("a %s of a home known no more answered %s", what, got.Raw)
		}
	}
	if now := a.keeper.saw()["spawns"]; now != spawns {
		t.Fatalf("%v spawns were made for a home known no more", now)
	}
	b.stillRuns(t, idB, "A's end")
}

// A home that is known again by the same key finds what it had: its last
// control message stays the last, a nonce is taken once and a lifetime starts
// once. One known by another key begins anew, once nothing of what was before is
// left, and what the key before signed is taken no more.
func TestAHomeKnownAgainGoesOnAndOneByAnotherKeyBeginsAnew(t *testing.T) {
	a, b := twoHomes(t)
	idA, idB := a.runs(t), b.runs(t)
	header, body := a.c.Signed(t, a.theOwner(), map[string]any{"program": "fetch", "key": "other", "mode": "run", "lifetime": a.c.Lifetime(9)})
	if got := a.c.Post(t, lb.CloseRoute, header, body); got.Status != 200 {
		t.Fatalf("a close: %s", got.Raw)
	}
	said := a.c.Control(t, "disks", map[string]any{})
	if said.Status != 200 {
		t.Fatal(said.Raw)
	}
	taken := a.svc.partOf(homeA)
	mark := *taken.t.mark

	a.homes.forgets(homeA)
	eventually(t, "A's end", func() bool { return len(a.releasedWith(t, idA)) == 1 })
	a.homes.knows(homeA, hexKey(keyA))
	a.gone(t, idA)
	if got := a.c.Post(t, lb.CloseRoute, header, body); got.Code() != "replay" {
		t.Fatalf("a close said before A's end, said again after it, answered %s", got.Raw)
	}
	if p := a.svc.partOf(homeA); p != taken || *p.t.mark != mark {
		t.Fatalf("A's part is another, or its last control message is %+v, not %+v", *p.t.mark, mark)
	}
	replayed := a.clientOf(t, homeA, keyA) // its sequence begins again at 1
	if got := replayed.c.Hello(t); got.Code() != "stale_control" {
		t.Fatalf("a control message below A's last answered %s", got.Raw)
	}
	a.sync(t, a.theOwner(), 600_000, program("kept", nil))
	if got := a.openOf(t, a.theOwner(), 1, map[string]any{"home_id": "vlt_one"}); got.Code() != "lifetime_over" {
		t.Fatalf("a lifetime that ran before A's end, opened again, answered %s", got.Raw)
	}
	idA = a.open(t, a.theOwner(), 2, map[string]any{"home_id": "vlt_one"})

	// Its file says another key: the first message under it ends what A had, and
	// is answered once that is gone.
	a.homes.knows(homeA, hexKey(keyC))
	renewed := a.clientOf(t, homeA, keyC)
	hello := renewed.async(func() backendstest.Answer { return renewed.c.Hello(t) })
	eventually(t, "the end of what A had under its key before", func() bool { return reflect.DeepEqual(a.releasedWith(t, idA), []int64{0}) })
	noAnswer(t, hello, "A's hello under its other key, a session of the one before not gone,")
	a.gone(t, idA)
	if got := answerWithin(t, hello, "A's hello under its other key"); got.Status != 200 {
		t.Fatalf("A's hello under its other key: %s", got.Raw)
	}
	if got := a.c.Hello(t); got.Code() != "unauthorized" {
		t.Fatalf("A's hello under the key it had before answered %s", got.Raw)
	}
	if p := a.svc.partOf(homeA); p == taken || p.nonces.size() != 0 {
		t.Fatal("A's part under its other key is not one of its own")
	}
	renewed.sync(t, renewed.theOwner(), 600_000, program("kept", nil))
	idA = renewed.open(t, renewed.theOwner(), 1, map[string]any{"home_id": "vlt_one"}) // begins anew: the lifetime that ran before does again
	renewed.stillRuns(t, idA, "its beginning")
	b.stillRuns(t, idB, "A's other key")
}

// The keeper that can say nothing of a home for as long as its word is good for
// ends that home's part alone, whose messages are then refused unavailable, not
// as another's; and they are taken again once it says so.
func TestAHomeNobodyCanSayOfForTooLongEndsAlone(t *testing.T) {
	a, b := twoHomes(t)
	idA, idB := a.runs(t), b.runs(t)
	a.homes.set(func() { a.homes.mute[homeA] = true; a.homes.now += homekeys.GoodFor - time.Second })
	mark := a.homes.times(homeA)
	eventually(t, "the keeper asked again after A", func() bool { return a.homes.times(homeA) > mark+2 })
	a.stillRuns(t, idA, "a while of nobody saying of A")
	mark = a.homes.times(homeB)
	eventually(t, "the keeper's word of B said again", func() bool { return a.homes.times(homeB) > mark+2 })
	waiting := a.parks.Load()
	reads := a.async(func() backendstest.Answer {
		return a.c.Session(t, a.theOwner(), "recv", map[string]any{"session": idA, "after": 0, "max_wait_ms": 30_000})
	})
	a.waitParks(t, waiting+1)
	a.homes.set(func() { a.homes.now += time.Second })
	if got := answerWithin(t, reads, "A's read"); got.Code() != "unavailable" {
		t.Fatalf("A's read, once nobody could say of A, answered %s", got.Raw)
	}
	eventually(t, "A's end", func() bool { return reflect.DeepEqual(a.releasedWith(t, idA), []int64{0}) })
	if got := a.c.Hello(t); got.Code() != "unavailable" {
		t.Fatalf("A's hello while nobody can say of it answered %s", got.Raw)
	}
	b.stillRuns(t, idB, "nobody could say of A")
	a.gone(t, idA)
	a.homes.set(func() { delete(a.homes.mute, homeA) })
	if got := a.c.Hello(t); got.Status != 200 {
		t.Fatalf("A's hello once the keeper says of it again: %s", got.Raw)
	}
}

// No message of a key is taken once the keeper has said that the home has
// another, or none: a word asked for before that one is void, and a message that
// was let in on the word that is over is refused where it would be applied.
func TestNoMessageIsTakenOnAWordThatIsOver(t *testing.T) {
	a, _ := twoHomes(t)
	a.svc.o.Keys.Every = time.Hour // the test ends the word itself
	idA := a.runs(t)
	p := a.svc.partOf(homeA)
	w := p.t.goesBy()
	a.homes.set(func() { a.homes.now = time.Second })
	p.t.ends(w, homekeys.Gone)
	if w.refusal() != "unauthorized" {
		t.Fatalf("the word is over as %q", w.refusal())
	}
	eventually(t, "the release", func() bool { return reflect.DeepEqual(a.releasedWith(t, idA), []int64{0}) })
	root, _ := macenvelope.DecodeRoot(hexKey(keyA))
	if p.t.knows(homekeys.Known{Key: root, Said: time.Second - 1}) != nil {
		t.Fatal("a word asked for before the keeper said the home is not known has it known again")
	}
	above := lb.Control{Generation: 3, Seq: 1 << 30, Boot: a.boot}
	if got, wait := p.t.control(w, above, &lb.Reconcile{}, nil); got.code != "unauthorized" || wait != nil {
		t.Fatalf("a control message on a word that is over was answered %+v", got)
	}
	if got := p.t.close(context.Background(), w, lb.Invoke{Owner: a.theOwner()}, lb.Close{Program: "fetch", Key: "k", Mode: "run",
		Lifetime: a.c.Lifetime(7)}); got.code != "unauthorized" {
		t.Fatalf("a close on a word that is over was answered %+v", got)
	}
	if code := p.t.ownerCode(w, a.theOwner()); code != "unauthorized" {
		t.Fatalf("an owner on a word that is over is %q", code)
	}
	next := p.t.knows(homekeys.Known{Key: root, Said: time.Second})
	if next == nil || next.refusal() != "" {
		t.Fatal("the home is not known again by a word asked for since")
	}
	p.t.ends(w, homekeys.Another)
	if next.refusal() != "" {
		t.Fatal("the end of the word before ended the one the table goes by")
	}
	if got, _ := p.t.control(w, above, &lb.Reconcile{}, nil); got.code != "unauthorized" {
		t.Fatalf("a control message on the word before was answered %+v", got)
	}
}

// Whoever asks the keeper after a home while it says that there is none any
// more, or one of another key, has the home's part end at once: the pool route
// does, and a header the part's key does not verify, whether or not another
// does.
func TestWhatTheKeeperSaysToAnyRequestIsMetAtOnce(t *testing.T) {
	gone := func(a *ownerRig) { a.homes.forgets(homeA) }
	another := func(a *ownerRig) { a.homes.knows(homeA, hexKey(keyC)) }
	pool := func(want error) func(t *testing.T, a *ownerRig) {
		return func(t *testing.T, a *ownerRig) {
			if _, err := a.svc.poolKey(context.Background(), homeA); !errors.Is(err, want) {
				t.Fatalf("the pool key of the home: %v", err)
			}
		}
	}
	forged := func(t *testing.T, a *ownerRig) {
		if got := a.clientOf(t, homeA, "d4").c.Hello(t); got.Code() != "unauthorized" {
			t.Fatalf("answered %s", got.Raw)
		}
	}
	for what, c := range map[string]struct {
		changes func(a *ownerRig)
		says    func(t *testing.T, a *ownerRig)
	}{
		"gone, by the pool route": {gone, pool(homekeys.ErrUnknown)}, "gone, by a header": {gone, forged},
		"another, by the pool route": {another, pool(nil)}, "another, by a header": {another, forged},
	} {
		t.Run(what, func(t *testing.T) {
			a, b := twoHomes(t)
			a.svc.o.Keys.Every = time.Hour // only what is asked for a request says so
			idA, idB := a.runs(t), b.runs(t)
			asked := a.homes.times(homeA)
			c.changes(a)
			c.says(t, a)
			if a.svc.partOf(homeA).t.goesBy().refusal() != "unauthorized" || a.homes.times(homeA) != asked+1 {
				t.Fatalf("A's part goes on, the keeper asked %d times", a.homes.times(homeA)-asked)
			}
			eventually(t, "A's end", func() bool { return reflect.DeepEqual(a.releasedWith(t, idA), []int64{0}) })
			if got := a.c.Hello(t); got.Code() != "unauthorized" {
				t.Fatalf("A's hello under its key of before answered %s", got.Raw)
			}
			b.stillRuns(t, idB, "A's end")
		})
	}
}

// A part is there for a home some header of which verified, and for no other:
// one that nobody proves to be of leaves nothing, whether or not it is known. A
// part whose home is known no more is kept while it holds a session, and for as
// long as a header taken before could verify, and then let go of.
func TestAPartIsKeptForAsLongAsItMatters(t *testing.T) {
	a, b := twoHomes(t)
	doors := func() []string {
		a.svc.mu.Lock()
		defer a.svc.mu.Unlock()
		var homes []string
		for home := range a.svc.doors {
			homes = append(homes, home)
		}
		slices.Sort(homes)
		return homes
	}
	if got := a.clientOf(t, homeA, keyC).c.Hello(t); got.Code() != "unauthorized" {
		t.Fatal(got.Raw)
	}
	if got := a.clientOf(t, "cccccccccccccccc", keyC).c.Hello(t); got.Code() != "unauthorized" {
		t.Fatal(got.Raw)
	}
	if got := doors(); len(got) != 0 {
		t.Fatalf("%v have a part, and nobody proved to be of them", got)
	}
	idA, idB := a.runs(t), b.runs(t)
	a.homes.forgets(homeA)
	eventually(t, "A's end", func() bool { return len(a.releasedWith(t, idA)) == 1 })
	pass := func(d time.Duration) { // the role's time, a sweep's at once, B renewed in it
		t.Helper()
		for ; d > 0; d -= sweepEvery {
			a.clock.Advance(sweepEvery)
			b.stillRuns(t, idB, "A's end")
		}
	}
	pass(letGoAfter + 2*sweepEvery)
	if got := doors(); !slices.Contains(got, homeA) {
		t.Fatal("A's part was let go of with a session of its left")
	}
	a.gone(t, idA)
	pass(sweepEvery)
	eventually(t, "A's part let go of", func() bool { return slices.Equal(doors(), []string{homeB}) })

	// Within that time the part is still there, its session gone or not.
	a.homes.knows(homeA, hexKey(keyA))
	a.c.Boot = ""
	idA = a.runs(t)
	a.homes.forgets(homeA)
	eventually(t, "A's end", func() bool { return len(a.releasedWith(t, idA)) == 1 })
	a.gone(t, idA)
	kept := a.svc.partOf(homeA)
	pass(letGoAfter - sweepEvery)
	if a.svc.partOf(homeA) != kept {
		t.Fatal("A's part was let go of while a header taken before could verify")
	}
	pass(3 * sweepEvery)
	eventually(t, "A's part let go of", func() bool { return a.svc.partOf(homeA) == nil })
	if w := kept.t.knows(homekeys.Known{Said: time.Hour}); w != nil {
		t.Fatal("a part let go of is gone by again")
	}
}

// Many requests that come at once for a home that has no part yet are each let
// in, by one part, the keeper asked for the first alone.
func TestRequestsThatComeAtOnceMakeOnePart(t *testing.T) {
	a, _ := twoHomes(t)
	a.svc.o.Keys.Every = time.Hour
	entered, proceed := make(chan struct{}, 16), make(chan struct{})
	a.homes.set(func() { a.homes.before = func(string) { entered <- struct{}{}; <-proceed } })
	a.c.Boot = a.boot
	var answers []<-chan backendstest.Answer
	for n := 0; n < 8; n++ {
		answers = append(answers, a.async(func() backendstest.Answer {
			return a.c.Close(t, a.theOwner(), map[string]any{"program": "fetch", "key": "k", "mode": "run", "lifetime": a.c.Lifetime(n)})
		}))
	}
	<-entered
	eventually(t, "every request at A's door", func() bool {
		a.svc.mu.Lock()
		defer a.svc.mu.Unlock()
		d := a.svc.doors[homeA]
		return d != nil && d.asking == 8
	})
	close(proceed)
	for _, done := range answers {
		if got := answerWithin(t, done, "a close"); got.Status != 200 {
			t.Fatalf("a close: %s", got.Raw)
		}
	}
	if got := a.homes.times(homeA); got != 1 {
		t.Fatalf("the keeper was asked %d times", got)
	}
}

// A keeper that does not answer holds a request no longer than the role's own
// bound, and no request of a home that has its part.
func TestAKeeperThatHoldsItsAskerHoldsNoOtherHome(t *testing.T) {
	a, b := twoHomes(t)
	idB := b.runs(t)
	entered, proceed := make(chan struct{}), make(chan struct{})
	a.homes.set(func() {
		a.homes.before = func(home string) {
			if home == homeA {
				entered <- struct{}{}
				<-proceed
			}
		}
	})
	defer close(proceed)
	hello := a.async(func() backendstest.Answer { return a.c.Hello(t) })
	<-entered
	second := a.async(func() backendstest.Answer { return a.c.Hello(t) }) // waits its turn
	eventually(t, "both at A's door", func() bool {
		a.svc.mu.Lock()
		defer a.svc.mu.Unlock()
		return a.svc.doors[homeA].asking == 2
	})
	b.stillRuns(t, idB, "a question after A the keeper holds")
	a.clock.Advance(ms(lb.CloseWaitMs))
	if got := answerWithin(t, second, "A's second hello"); got.Code() != "unavailable" {
		t.Fatalf("A's second hello answered %s", got.Raw)
	}
	noAnswer(t, hello, "A's first hello, which the keeper holds,")
}

// While a scratch status masks one home's stderr, a sweep of that home
// can finish and another home's session can still be read.
func TestAStatusMasksAfterGivingUpItsHomeTable(t *testing.T) {
	a, b := twoHomes(t)
	if got := a.c.Hello(t); got.Status != 200 {
		t.Fatal(got.Raw)
	}
	a.sync(t, a.theOwner(), 600_000, program("scratch", nil))
	idA := a.open(t, a.theOwner(), 1, nil)
	idB := b.runs(t)
	a.spawnOf(t, idA).push(t, keeperclient.Event{
		Kind: keeperclient.EventData, Stream: frame.StreamStderr, Data: []byte("before " + canary),
	})
	b.writes(t, idB, []byte("ready\n"))

	started, resume := make(chan struct{}), make(chan struct{})
	unpause := sync.OnceFunc(func() { close(resume) })
	defer unpause()
	a.svc.bufs.maskStderr = func(s lb.StderrSnapshot, secrets []string) string {
		close(started)
		<-resume
		return s.Tail(secrets)
	}
	status := a.async(func() backendstest.Answer {
		return a.c.Control(t, "status", map[string]any{
			"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}},
		})
	})
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("the first home's status did not reach masking")
	}

	part := a.svc.partOf(homeA)
	swept := make(chan struct{})
	go func() {
		a.svc.sweeps(part)
		close(swept)
	}()
	other := b.async(func() backendstest.Answer {
		return b.c.Session(t, b.theOwner(), "recv", map[string]any{
			"session": idB, "after": 0, "max_wait_ms": 0,
		})
	})
	if got := answerWithin(t, other, "the other home's output"); got.Status != 200 || !strings.Contains(got.Raw, `"text":"ready"`) {
		t.Fatalf("the other home's receive answered %s", got.Raw)
	}
	select {
	case <-swept:
	case <-time.After(2 * time.Second):
		t.Fatal("the sweep waited for the first home's status to finish masking")
	}
	if a.svc.partOf(homeA) != part {
		t.Fatal("the sweep retired an active part")
	}
	unpause()
	if got := answerWithin(t, status, "the first home's status"); got.Status != 200 || !strings.Contains(got.Raw, `"stderr_tail":"before [REDACTED]"`) {
		t.Fatalf("the first home's status answered %s", got.Raw)
	}
}

// A home's client of the keeper puts the home before every athanor it names,
// names the home whose disks it lists, and takes nobody else's for its own.
func TestAHomesKeeperIsAskedOfThatHomeAlone(t *testing.T) {
	k := newScriptKeeper(t, nil, nil, nil, 0)
	of := ofHome{k, homeA}
	ctx := context.Background()
	if err := of.Place(ctx, protocol.Request{ID: "ss_1", Kind: protocol.KindProgram, Athanor: "ath_a", Subject: "mcp_a"}); err != nil {
		t.Fatal(err)
	}
	packs := &protocol.SpawnPacks{Athanor: "ath_a", Digest: "sha256:x"}
	if _, err := of.Spawn(protocol.Request{Place: "ss_1", Packs: packs}); err != nil {
		t.Fatal(err)
	}
	if got := k.placed[0].Athanor; got != homeA+"/ath_a" {
		t.Errorf("a place was asked for of %q", got)
	}
	if got := k.spawns["ss_1"].req.Packs; got.Athanor != homeA+"/ath_a" || got.Digest != packs.Digest || packs.Athanor != "ath_a" {
		t.Errorf("a spawn's packs were asked for as %+v, the caller's then %+v", got, packs)
	}
	for _, home := range []string{"vlt_one", "vlt_two"} {
		if _, err := of.Ask(ctx, protocol.Request{Type: protocol.TypeHomeMake, Home: home, Athanor: "ath_a"}); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := (ofHome{k, homeB}).Ask(ctx, protocol.Request{Type: protocol.TypeHomeMake, Home: "vlt_one", Athanor: "ath_a"}); err != nil {
		t.Fatal(err)
	}
	reply, err := of.Ask(ctx, protocol.Request{Type: protocol.TypeDiskList})
	want := []protocol.Disk{{Athanor: "ath_a", Homes: []string{"vlt_one", "vlt_two"}}}
	if page, ok := reply.(protocol.Disks); err != nil || !ok || !reflect.DeepEqual(page.Disks, want) {
		t.Errorf("the list is %+v, %v", reply, err)
	}
	after := protocol.AfterDisk(protocol.DiskEntry{Athanor: "ath_a", Home: "vlt_two"})
	if _, err := of.Ask(ctx, protocol.Request{Type: protocol.TypeDiskList, After: after}); err != nil {
		t.Fatal(err)
	}
	if got, _ := k.listedAfter.Disk(); got != (protocol.DiskEntry{Athanor: homeA + "/ath_a", Home: "vlt_two"}) {
		t.Errorf("the next page was asked for after %+v", got)
	}
	for why, athanor := range map[string]string{"another home's": locushomes.In(homeB, "ath_a"), "no home's": "ath_a"} {
		says := saying{Keeper: k, reply: protocol.NewDisks("", []protocol.DiskEntry{{Athanor: locushomes.In(homeA, "ath_a"), Home: "vlt_one"}, {Athanor: athanor}}, false)}
		if reply, err := (ofHome{says, homeA}).Ask(ctx, protocol.Request{Type: protocol.TypeDiskList}); err == nil {
			t.Errorf("a list with %s disk reads as %+v", why, reply)
		}
	}
	refused := &keeperclient.Refusal{Code: protocol.CodeUnknownHome}
	if _, err := (ofHome{saying{Keeper: k, err: refused}, homeA}).Ask(ctx, protocol.Request{Type: protocol.TypeDiskList}); !errors.Is(err, refused) {
		t.Errorf("a refusal is answered as %v", err)
	}
}

// saying is a keeper that answers every ask alike.
type saying struct {
	Keeper
	reply any
	err   error
}

func (s saying) Ask(context.Context, protocol.Request) (any, error) { return s.reply, s.err }

// A list that has another home's disk is an answer that does not read: the disks
// message is refused, and the sweep, which judges by it, ends nothing.
func TestAListWithAnotherHomesDiskIsNotGoneBy(t *testing.T) {
	a, _ := twoHomes(t)
	idA := a.runs(t)
	a.asked.Keeper = listing{a.keeper}
	if got := a.c.Control(t, "disks", map[string]any{}); got.Code() != "unavailable" {
		t.Fatalf("the disks message answered %s", got.Raw)
	}
	a.svc.partOf(homeA).t.sweep()
	a.stillRuns(t, idA, "a list with another's disk")
}

// listing is the keeper, whose list has B's disk alone, whosever it is.
type listing struct{ Keeper }

func (l listing) Ask(ctx context.Context, req protocol.Request) (any, error) {
	if req.Type == protocol.TypeDiskList {
		return protocol.NewDisks(req.ID, []protocol.DiskEntry{{Athanor: homeB + "/ath_a", Home: "vlt_one"}}, false), nil
	}
	return l.Keeper.Ask(ctx, req)
}

// Past the unread bound what is dropped is of the home whose sessions hold most
// together, however little each does: a home that floods from many sessions
// drops its own lines, and another keeps every one of its, though the one session
// it has holds more than any of the flood's. Within the home the session holding
// most drops.
func TestAHomesFloodDropsNoOtherHomesUnreadLines(t *testing.T) {
	b := newBuffers(20_000)
	line := []byte(strings.Repeat("x", 968) + "\n") // 1,000 as charged
	quiet := b.open(homeB, "ss_quiet", false, nil)
	for range 6 {
		b.stdout(quiet, line)
	}
	flood := make([]*output, 8)
	for i := range flood {
		flood[i] = b.open(homeA, "ss_flood_"+string(rune('a'+i)), false, nil)
	}
	for range 20 {
		for _, o := range flood {
			b.stdout(o, line)
		}
	}
	b.mu.Lock()
	if b.total > b.bound || quiet.buf.Dropped() != 0 || quiet.buf.Count() != 6 {
		t.Errorf("the count holds %d of %d; the quiet home's session dropped %d and holds %d lines", b.total, b.bound, quiet.buf.Dropped(), quiet.buf.Count())
	}
	b.mu.Unlock()
	// The quiet home's own write, past the bound, drops of the flood too.
	for range 3 {
		b.stdout(quiet, line)
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.total > b.bound || quiet.buf.Dropped() != 0 || quiet.buf.Count() != 9 {
		t.Errorf("past its own writes the quiet home's session dropped %d and holds %d lines, the count %d", quiet.buf.Dropped(), quiet.buf.Count(), b.total)
	}
	var held uint64
	for _, o := range flood {
		held += o.buf.Held()
	}
	if held == 0 || held+quiet.buf.Held() != b.total {
		t.Errorf("the flood holds %d of %d", held, b.total)
	}
}

// A session's stdout is what a home may flood with: a vectors' process writes.
func TestAFloodingSessionLeavesAnotherHomesOutputToRead(t *testing.T) {
	a, b := twoHomes(t)
	a.svc.bufs.bound = 200_000
	idA, idB := a.runs(t), b.runs(t)
	write := func(id string, bytes int) {
		t.Helper()
		out, _ := json.Marshal(strings.Repeat("y", bytes-1) + "\n")
		a.process(t, "write", process{Session: id, Stdout: out})
	}
	write(idB, 50_000)
	for range 20 {
		write(idA, 60_000)
	}
	read := func(h *ownerRig, id string) (lines int, dropped any) {
		t.Helper()
		got := h.c.Session(t, h.theOwner(), "recv", map[string]any{"session": id, "after": 0, "max_wait_ms": 0})
		all, _ := got.Body["lines"].([]any)
		return len(all), got.Body["dropped"]
	}
	if lines, dropped := read(b, idB); lines != 1 || dropped != 0.0 {
		t.Fatalf("B reads %d lines, %v dropped", lines, dropped)
	}
	if lines, dropped := read(a, idA); lines == 0 || dropped == 0.0 {
		t.Fatalf("A, which flooded, reads %d lines, %v dropped", lines, dropped)
	}
}
