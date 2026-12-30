// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"encoding/json"
	"fmt"
	"reflect"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"
	"weak"

	"github.com/cyfr/locus/keeper/internal/backends/backendstest"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// The table's own rules where a step of the vector cannot reach: a keeper
// that holds a drop, a release, a homes list or a packs ask, and what the
// table keeps once an owner is gone. Each runs a role of its own over real
// connections, as the sequences do.

// ownerRig is a role and a client of it, with owners synced as tests need.
type ownerRig struct {
	*rig
	c  *backendstest.Client
	wg sync.WaitGroup // requests sent apart, each answered before the role ends
}

func newOwnerRig(t *testing.T, g given) *ownerRig {
	t.Helper()
	v := loadVectors(t)
	r := newRig(t, v, g)
	root, _ := macenvelope.DecodeRoot(v.KeyHex)
	o := &ownerRig{rig: r, c: &backendstest.Client{Home: vectorHome, Root: root, Base: "http://" + r.addr, G: 3, CyfrBoot: "boot_k2", Boot: r.boot, Reads: v.reads(t).word(),
		Now: func() int64 { return r.clock.Now().UnixMilli() }}}
	t.Cleanup(o.wg.Wait) // before the role's own cleanup, which ends its server
	return o
}

// async sends a request apart, its answer on the channel; the test's held
// keeper is let go (deferred) before its cleanup waits for the answer.
func (r *ownerRig) async(send func() backendstest.Answer) <-chan backendstest.Answer {
	done := make(chan backendstest.Answer, 1)
	r.wg.Add(1)
	go func() {
		defer r.wg.Done()
		done <- send()
	}()
	return done
}

// program is a program of one name, its home and the members extra adds.
func program(home string, extra map[string]any) []map[string]any {
	p := map[string]any{"name": "fetch", "command": "true", "env_names": []string{"API_TOKEN"}, "home": home}
	for k, v := range extra {
		p[k] = v
	}
	return []map[string]any{p}
}

const canary = "sk-canary-0123456789"

func (r *ownerRig) sync(t *testing.T, o lb.Owner, idleMs uint64, programs []map[string]any) {
	t.Helper()
	if a := r.c.Sync(t, o, 60_000, idleMs, programs, map[string]map[string]string{"fetch": {"API_TOKEN": canary}}); a.Status != 200 {
		t.Fatalf("sync: %s", a.Raw)
	}
}

func (r *ownerRig) openOf(t *testing.T, o lb.Owner, n int, extra map[string]any) backendstest.Answer {
	t.Helper()
	m := map[string]any{"program": "fetch", "key": "k", "mode": "run", "lifetime": r.c.Lifetime(n), "argv": []string{}}
	for k, v := range extra {
		m[k] = v
	}
	return r.c.Session(t, o, "open", m)
}

func (r *ownerRig) open(t *testing.T, o lb.Owner, n int, extra map[string]any) string {
	t.Helper()
	a := r.openOf(t, o, n, extra)
	if a.Status != 200 {
		t.Fatalf("open: %s", a.Raw)
	}
	return a.Body["session"].(string)
}

// waitParks waits, within a bound, until n requests have begun to wait.
func (r *rig) waitParks(t *testing.T, n int64) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); r.parks.Load() < n; {
		if time.Now().After(deadline) {
			t.Fatalf("%d requests waited, not %d", r.parks.Load(), n)
		}
		time.Sleep(time.Millisecond) // sleep-ok: polls for a request's wait, bounded
	}
}

// noAnswer fails if done answers within the time an answer the role owes
// no step would take to come.
func noAnswer(t *testing.T, done <-chan backendstest.Answer, what string) {
	t.Helper()
	select {
	case a := <-done:
		t.Fatalf("%s answered %s", what, a.Raw)
	case <-time.After(200 * time.Millisecond): // sleep-ok: every bound runs on the scripted clock, so an answer due to no step comes at once
	}
}

func answerWithin(t *testing.T, done <-chan backendstest.Answer, what string) backendstest.Answer {
	t.Helper()
	select {
	case a := <-done:
		return a
	case <-time.After(5 * time.Second):
		t.Fatalf("%s was not answered", what)
	}
	return backendstest.Answer{}
}

// ————— a keeper that holds what a test says —————

type holdingKeeper struct {
	Keeper
	kind             string // the ask held: drop, release, home_list, packs_hold or attest
	entered, proceed chan struct{}
}

func holding(r *rig, kind string) *holdingKeeper {
	k := &holdingKeeper{Keeper: r.keeper, kind: kind, entered: make(chan struct{}), proceed: make(chan struct{})}
	r.asked.Keeper = k
	return k
}

func (k *holdingKeeper) hold() { close(k.entered); <-k.proceed }

func (k *holdingKeeper) Drop(id string) {
	if k.kind == "drop" {
		k.hold()
	}
	k.Keeper.Drop(id)
}

func (k *holdingKeeper) Spawn(req protocol.Request) (Spawn, error) {
	sp, err := k.Keeper.Spawn(req)
	if err != nil || k.kind != "release" {
		return sp, err
	}
	return &holdingSpawn{Spawn: sp, k: k}, nil
}

func (k *holdingKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	if k.kind == "packs_hold" && req.Type == protocol.TypePacksHold {
		close(k.entered)
		select {
		case <-k.proceed:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	if k.kind == "attest" && req.Type == protocol.TypeAttest {
		k.hold()
	}
	reply, err := k.Keeper.Ask(ctx, req)
	if k.kind == "home_list" && req.Type == protocol.TypeHomeList {
		k.hold() // answered, the answer held on its way back
	}
	return reply, err
}

type holdingSpawn struct {
	Spawn
	k *holdingKeeper
}

func (s *holdingSpawn) Release(graceMs int64) { s.k.hold(); s.Spawn.Release(graceMs) }

// waitHeld waits, within a bound, until an ask of kind is held.
func (k *scriptKeeper) waitHeld(t *testing.T, kind string) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; {
		k.mu.Lock()
		n := len(k.held[kind])
		k.mu.Unlock()
		if n > 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("no %s ask was held", kind)
		}
		time.Sleep(time.Millisecond) // sleep-ok: polls for the role's held ask, bounded
	}
}

// ————— the tests —————

// A session ended once its place is made, before its spawn, holds its
// place until the keeper's drop of it is done: a close of its lifetime
// answers closed only then.
func TestASessionEndedBeforeItsSpawnHoldsItsPlaceUntilItsDropIsDone(t *testing.T) {
	r := newOwnerRig(t, given{Keeper: keeperGiven{"home_measure": json.RawMessage(`["held"]`)}})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("kept", map[string]any{"home_max_bytes": 1 << 20}))
	k := holding(r.rig, "drop")
	defer close(k.proceed)
	life := map[string]any{"program": "fetch", "home_id": "vlt_one", "key": "k", "mode": "run", "lifetime": r.c.Lifetime(1)}
	r.async(func() backendstest.Answer { return r.openOf(t, o, 1, map[string]any{"home_id": "vlt_one"}) })
	r.keeper.waitHeld(t, "home_measure")
	r.waitParks(t, 1)
	closed := r.async(func() backendstest.Answer { return r.c.Close(t, o, life) })
	r.waitParks(t, 2)
	r.keeper.answerHeld("home_measure", "unavailable")
	<-k.entered
	noAnswer(t, closed, "the close, while the place's drop was not done,")
	k.proceed <- struct{}{}
	if a := answerWithin(t, closed, "the close"); a.Status != 200 || r.keeper.saw()["places"] != 0 {
		t.Fatalf("the close answered %s with %v places held", a.Raw, r.keeper.saw()["places"])
	}
}

// A close of a lifetime whose place is still asked for withdraws the ask:
// it answers closed with no place of it held, the keeper's answer to the
// ask reaching no one.
func TestACloseWhileItsPlaceIsAskedWithdrawsTheAsk(t *testing.T) {
	r := newOwnerRig(t, given{Keeper: keeperGiven{"places": json.RawMessage(`["held"]`)}})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	r.async(func() backendstest.Answer { return r.openOf(t, o, 1, nil) })
	r.keeper.waitHeld(t, "places")
	r.waitParks(t, 1)
	closed := r.async(func() backendstest.Answer {
		return r.c.Close(t, o, map[string]any{"program": "fetch", "key": "k", "mode": "run", "lifetime": r.c.Lifetime(1)})
	})
	select {
	case a := <-closed:
		if a.Status != 200 || r.keeper.saw()["places"] != 0 {
			t.Fatalf("the close answered %s with %v places held", a.Raw, r.keeper.saw()["places"])
		}
	case <-time.After(5 * time.Second):
		r.keeper.answerHeld("places", "placed")
		t.Fatalf("the close waited for the place's ask: %s", (<-closed).Raw)
	}
}

// Sessions opened and released, version after version, leave behind only
// each lifetime's id, that it is over: no session, output or retired owner,
// and a retried open of a retired version is refused at the listener,
// starting nothing.
func TestOnlyALifetimesIDIsKeptOfSessionsOpenedAndReleased(t *testing.T) {
	r := newOwnerRig(t, given{})
	const versions = 2000
	for e := uint64(1); e <= versions; e++ {
		o := r.c.Owner("ath_a", "mcp_a", e)
		r.sync(t, o, 600_000, program("scratch", nil))
		id := r.open(t, o, int(e), nil)
		r.process(t, "write", process{Session: id, Stderr: json.RawMessage(`"` + strings.Repeat("e", 4096) + `"`)})
		r.process(t, "end", process{Session: id, Released: true})
	}
	r.c.Sync(t, r.c.Owner("ath_a", "mcp_a", versions+1), 60_000, 600_000, program("scratch", nil),
		map[string]map[string]string{"fetch": {"API_TOKEN": canary}})
	tab := r.table(t)
	tab.mu.Lock()
	lifetimes, spent, owners, live := len(tab.lifetimes), len(tab.spent.of), len(tab.owners), len(tab.live)
	var weight int64
	for _, own := range tab.owners {
		weight += own.weigh()
	}
	if tab.kept != weight {
		t.Errorf("the definitions of %d owners are held as %d bytes, not %d", owners, tab.kept, weight)
	}
	tab.mu.Unlock()
	b := r.svc.bufs
	b.mu.Lock()
	outs, total := len(b.outs), b.total
	b.mu.Unlock()
	if lifetimes != 0 || spent != versions || owners != 1 || live != 0 || outs != 0 || total != 0 {
		t.Fatalf("after %d versions each of one session: %d lifetimes, %d spent, %d owners, %d live, %d outputs holding %d bytes",
			versions, lifetimes, spent, owners, live, outs, total)
	}
	spawns := r.keeper.saw()["spawns"]
	if a := r.openOf(t, r.c.Owner("ath_a", "mcp_a", 1), 1, nil); a.Code() != "stale_epoch" || r.keeper.saw()["spawns"] != spawns {
		t.Fatalf("a retried open of a retired version answered %s", a.Raw)
	}
}

// A sync at the version an owner has says the same of each program: one that
// says anything else of it is refused, whatever it is.
func TestASyncAtTheSameVersionChangesNoProgram(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	sync := func(extra map[string]any) int {
		programs, env := program("kept", extra), map[string]string{}
		for _, name := range programs[0]["env_names"].([]string) {
			env[name] = canary
		}
		return r.c.Sync(t, o, 60_000, 600_000, programs, map[string]map[string]string{programs[0]["name"].(string): env}).Status
	}
	if got := sync(nil); got != 200 {
		t.Fatalf("the first sync answered %d", got)
	}
	for name, value := range map[string]any{
		"name": "other", "command": "false", "env_names": []string{}, "home": "scratch", "home_max_bytes": 1 << 20,
		"hosts": []string{"api.example.com"}, "packs": true, "shared": true,
	} {
		if got := sync(map[string]any{name: value}); got != 409 {
			t.Errorf("a sync at the same version with another %s answered %d, want 409", name, got)
		}
	}
	if got := sync(nil); got != 200 {
		t.Errorf("the same sync again answered %d", got)
	}
}

// A lifetime that ran stays over for the boot: its version retired, by a
// release or a disk's removal, and synced again at the same version, its
// open again is lifetime_over and starts nothing.
func TestALifetimeThatRanStaysOverWhenItsVersionReturns(t *testing.T) {
	for _, retire := range []string{"release", "remove_disk"} {
		t.Run(retire, func(t *testing.T) {
			r := newOwnerRig(t, given{})
			o := r.c.Owner("ath_a", "mcp_a", 1)
			r.sync(t, o, 600_000, program("scratch", nil))
			id := r.open(t, o, 1, nil)
			r.process(t, "end", process{Session: id, Released: true})
			m := map[string]any{"owners": []map[string]any{{"athanor": o.Athanor, "server": o.Server, "e": 1}}}
			if retire == "remove_disk" {
				m = map[string]any{"athanor": o.Athanor}
			}
			if a := r.c.Control(t, retire, m); a.Status != 200 {
				t.Fatalf("%s: %s", retire, a.Raw)
			}
			r.sync(t, o, 600_000, program("scratch", nil))
			if a := r.openOf(t, o, 1, nil); a.Code() != "lifetime_over" || r.keeper.saw()["spawns"] != 1 {
				t.Fatalf("the lifetime opened again answered %s, %v spawns", a.Raw, r.keeper.saw()["spawns"])
			}
		})
	}
}

// A close that arrives while a refused open's place is being dropped waits
// for the drop: the lifetime stays with its session until then.
func TestACloseArrivingDuringARefusedOpensDropWaitsForIt(t *testing.T) {
	r := newOwnerRig(t, given{Keeper: keeperGiven{"home_measure": json.RawMessage(`[{"bytes":1000}]`)}})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("kept", map[string]any{"home_max_bytes": 1000}))
	k := holding(r.rig, "drop")
	defer close(k.proceed)
	r.async(func() backendstest.Answer { return r.openOf(t, o, 1, map[string]any{"home_id": "vlt_one"}) })
	<-k.entered
	closed := r.async(func() backendstest.Answer {
		return r.c.Close(t, o, map[string]any{"program": "fetch", "home_id": "vlt_one", "key": "k", "mode": "run", "lifetime": r.c.Lifetime(1)})
	})
	noAnswer(t, closed, "the close, while the refused open's drop was not done,")
}

// A home that is full stays so for a program that gives it no more room, and is
// measured anew for one that does.
func TestAFullHomeIsOpenedAgainOnceItHasMoreRoom(t *testing.T) {
	r := newOwnerRig(t, given{Keeper: keeperGiven{"home_measure": json.RawMessage(`[{"bytes":1000},{"bytes":1000}]`)}})
	at := func(version uint64, most int) lb.Owner {
		o := r.c.Owner("ath_a", "mcp_a", version)
		r.sync(t, o, 600_000, program("kept", map[string]any{"home_max_bytes": most}))
		return o
	}
	opens := func(o lb.Owner, n int) string {
		return r.openOf(t, o, n, map[string]any{"home_id": "vlt_one", "key": fmt.Sprint("k", n)}).Code()
	}
	o := at(1, 1000)
	for n := 1; n <= 2; n++ {
		if code := opens(o, n); code != "home_over_cap" {
			t.Fatalf("a full home was opened: %q", code)
		}
	}
	if code := opens(at(2, 1000), 3); code != "home_over_cap" {
		t.Fatalf("as full as before it was opened: %q", code)
	}
	if code := opens(at(3, 2000), 4); code != "" {
		t.Fatalf("with more room it answered %q", code)
	}
}

// The sweep asks no measure of a home retired since it listed it: before
// each it checks the home is still its athanor's at the era it listed.
func TestTheSweepMeasuresNoHomeRetiredSinceItListedIt(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("kept", map[string]any{"home_max_bytes": 10_000}))
	r.open(t, o, 1, map[string]any{"home_id": "home_one"})
	id := r.open(t, o, 2, map[string]any{"home_id": "home_two", "key": "k2"})
	k := &measuring{Keeper: r.keeper, held: "home_one", entered: make(chan struct{}), proceed: make(chan struct{})}
	r.asked.Keeper = k
	swept := make(chan struct{})
	go func() { defer close(swept); r.table(t).sweep() }()
	<-k.entered
	r.process(t, "end", process{Session: id, Released: true})
	if a := r.c.Control(t, "home", map[string]any{"op": "retire", "athanor": o.Athanor, "home_id": "home_two"}); a.Body["state"] != "absent" {
		t.Fatal(a.Raw)
	}
	close(k.proceed)
	<-swept
	k.mu.Lock()
	defer k.mu.Unlock()
	for _, h := range k.measured {
		if h == "home_two" {
			t.Fatal("the sweep asked a measure of a home retired since it listed it")
		}
	}
}

// measuring is a keeper that records each home measured and holds the
// measure of one home until proceed.
type measuring struct {
	Keeper
	held             string
	entered, proceed chan struct{}
	mu               sync.Mutex
	measured         []string
}

func (k *measuring) Ask(ctx context.Context, req protocol.Request) (any, error) {
	if req.Type == protocol.TypeHomeMeasure {
		k.mu.Lock()
		k.measured = append(k.measured, req.Home)
		k.mu.Unlock()
		if req.Home == k.held {
			close(k.entered)
			<-k.proceed
		}
	}
	return k.Keeper.Ask(ctx, req)
}

// A removal answers at its bound while a release it asked is still being
// written to the keeper.
func TestARemovalAnswersAtItsBoundWhileItsReleasesAreWritten(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	k := holding(r.rig, "release")
	defer close(k.proceed)
	r.open(t, o, 1, nil)
	done := r.async(func() backendstest.Answer { return r.c.Control(t, "remove_disk", map[string]any{"athanor": o.Athanor}) })
	<-k.entered
	r.clock.Advance(ms(lb.RemoveDiskWaitMs))
	if a := answerWithin(t, done, "the removal"); a.Code() != "unavailable" {
		t.Fatalf("the removal at its bound answered %s", a.Raw)
	}
}

// A close answers at its bound from its arrival while the release it asked
// is still being written to the keeper.
func TestACloseAnswersAtItsBoundWhileItsReleaseIsWritten(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	k := holding(r.rig, "release")
	defer close(k.proceed)
	r.open(t, o, 1, nil)
	done := r.async(func() backendstest.Answer {
		return r.c.Close(t, o, map[string]any{"program": "fetch", "key": "k", "mode": "run", "lifetime": r.c.Lifetime(1)})
	})
	<-k.entered
	r.clock.Advance(ms(lb.CloseWaitMs))
	if a := answerWithin(t, done, "the close"); a.Code() != "unavailable" {
		t.Fatalf("the close at its bound answered %s", a.Raw)
	}
}

// The sweep ends only sessions that ran when it asked for the keeper's
// list: a home made after the list was taken keeps its session.
func TestTheSweepEndsOnlySessionsThatRanWhenItAskedForTheList(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("kept", nil))
	r.open(t, o, 1, map[string]any{"home_id": "vlt_one"})
	k := holding(r.rig, "home_list")
	swept := make(chan struct{})
	go func() { r.table(t).sweep(); close(swept) }()
	<-k.entered
	second := r.open(t, o, 2, map[string]any{"home_id": "vlt_two", "key": "k2"})
	close(k.proceed)
	<-swept
	tab := r.table(t)
	tab.mu.Lock()
	defer tab.mu.Unlock()
	for _, s := range tab.owners[route{o.Athanor, o.Server}].sessions {
		if s.id == second && s.cause != causeNone {
			t.Fatalf("the session of a home made after the list was asked was ended (cause %d)", s.cause)
		}
	}
}

// A session's place is asked for under the athanor's ceiling as the table
// held it: a sync at the same version, applied while the place is asked,
// is no race. The test learns that the place is asked by time alone, since
// learning it through a lock would order the two for the race detector.
func TestAPlaceIsAskedUnderTheCeilingTheTableHeld(t *testing.T) {
	r := newOwnerRig(t, given{Keeper: keeperGiven{"places": json.RawMessage(`["held"]`)}})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	opened := r.async(func() backendstest.Answer { return r.openOf(t, o, 1, nil) })
	time.Sleep(100 * time.Millisecond) // sleep-ok: the place is asked by then; a lock here would hide the race this test is for
	r.sync(t, o, 600_000, program("scratch", nil))
	r.keeper.answerHeld("places", "placed")
	if a := answerWithin(t, opened, "the open"); a.Status != 200 {
		t.Fatalf("open: %s", a.Raw)
	}
}

// A retired owner leaves nothing behind once its sessions are released:
// its sessions' output leaves the unread count, its lifetimes keep only
// that they are over, and nothing the role holds keeps the owner, its
// environment or its secrets.
func TestARetiredOwnerLeavesNothingOnceItsSessionsAreReleased(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	id := r.open(t, o, 1, nil)
	running := r.open(t, o, 2, map[string]any{"key": "k2"})
	r.process(t, "write", process{Session: id, Stdout: json.RawMessage(`"one line ` + canary + `\n"`)})
	r.process(t, "end", process{Session: id, Exited: &struct {
		Code   *int    `json:"code"`
		Signal *string `json:"signal"`
		Memory *string `json:"memory"`
	}{Code: ptr(0)}, Released: true})
	tab := r.table(t)
	tab.mu.Lock()
	own := tab.owners[route{o.Athanor, o.Server}]
	gone, out := weak.Make(own), weak.Make(own.sessions[0].out)
	own = nil
	tab.mu.Unlock()
	if a := r.c.Control(t, "release", map[string]any{"owners": []map[string]any{{"athanor": o.Athanor, "server": o.Server, "e": 1}}}); a.Status != 200 {
		t.Fatal(a.Raw)
	}
	r.process(t, "end", process{Session: running, Released: true})
	r.clock.Advance(0) // lets go of the stopped timers the scripted clock still lists
	b := r.svc.bufs
	b.mu.Lock()
	outs, total := len(b.outs), b.total
	b.mu.Unlock()
	if outs != 0 || total != 0 {
		t.Errorf("the unread count still holds %d outputs, %d bytes", outs, total)
	}
	tab.mu.Lock()
	if len(tab.lifetimes) != 0 || len(tab.spent.of) != 2 || tab.kept != 0 {
		t.Errorf("of a retired owner of two lifetimes %d are held with their sessions, %d as spent, and %d bytes of its definition",
			len(tab.lifetimes), len(tab.spent.of), tab.kept)
	}
	tab.mu.Unlock()
	for i := 0; i < 10 && (gone.Value() != nil || out.Value() != nil); i++ {
		runtime.GC()
	}
	if gone.Value() != nil || out.Value() != nil {
		t.Errorf("the role still holds the retired owner (%v) or its session's output and secrets (%v)", gone.Value() != nil, out.Value() != nil)
	}
}

// A session's id is minted with the table's lock let go.
func TestASessionsIDIsMintedOutsideTheTablesLock(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	tab := r.table(t)
	mint := tab.mintID
	locked := make(chan bool, 1)
	tab.mintID = func() string {
		if tab.mu.TryLock() {
			tab.mu.Unlock()
			locked <- false
		} else {
			locked <- true
		}
		return mint()
	}
	r.open(t, o, 1, nil)
	if <-locked {
		t.Error("a session's id was minted under the table's lock")
	}
}

// A packs request whose caller has left stops waiting for the keeper.
func TestAPacksRequestWhoseCallerLeftStopsWaiting(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", map[string]any{"packs": true}))
	k := holding(r.rig, "packs_hold")
	defer close(k.proceed)
	tab := r.table(t)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		tab.packs(ctx, tab.goesBy(), lb.Invoke{Owner: o}, &lb.PacksHold{Program: "fetch", Mode: "run", Key: "k",
			Lifetime: r.c.Lifetime(1), Digest: "sha256:" + strings.Repeat("a", 64)}, nil)
	}()
	<-k.entered
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("the packs request waited on for the keeper after its caller left")
	}
}

// A home's change asks the keeper the change alone, for its athanor and
// under the ceiling its message names, and makes nothing first: a reset the keeper answers home_retired, of a home
// no disk holds, is empty with nothing made; a change the keeper refuses
// as another athanor's is conflict, its entry forgotten, so the athanor
// whose disk holds the home may name it next.
func TestAHomeChangeAsksTheKeeperForItsAthanorAndMakesNothingFirst(t *testing.T) {
	r := newOwnerRig(t, given{Keeper: keeperGiven{"home_reset": json.RawMessage(`["retired", "bad_request", "made"]`)}})
	for _, m := range []struct {
		athanor, state, code string
		ceiling              uint64
	}{{"ath_a", "empty", "", 0}, {"ath_a", "", "conflict", 0}, {"ath_b", "empty", "", 1 << 30}} {
		message := map[string]any{"op": "reset", "athanor": m.athanor, "home_id": "vlt_one"}
		if m.ceiling > 0 {
			message["athanor_memory_bytes"] = m.ceiling
		}
		a := r.c.Control(t, "home", message)
		if m.code != "" && a.Code() != m.code || m.code == "" && (a.Status != 200 || a.Body["state"] != m.state) {
			t.Fatalf("a reset of %s answered %s", m.athanor, a.Raw)
		}
	}
	r.keeper.mu.Lock()
	asks := strings.Join(r.keeper.homeAsks, ", ")
	r.keeper.mu.Unlock()
	if want := strings.ReplaceAll("home_reset vlt_one @/ath_a, home_reset vlt_one @/ath_a, home_reset vlt_one @/ath_b 1073741824", "@", vectorHome); asks != want {
		t.Fatalf("the keeper was asked %q, not %q", asks, want)
	}
}

// An open naming a kept home another athanor holds this boot is refused,
// asking the keeper nothing and touching nothing of the other athanor's.
func TestAnOpenOfAHomeAnotherAthanorHoldsTouchesNothingOfIt(t *testing.T) {
	r := newOwnerRig(t, given{})
	a, b := r.c.Owner("ath_a", "mcp_a", 1), r.c.Owner("ath_b", "mcp_b", 1)
	capped := program("kept", map[string]any{"home_max_bytes": 1 << 20})
	r.sync(t, a, 600_000, capped)
	r.sync(t, b, 600_000, capped)
	held := r.open(t, a, 1, map[string]any{"home_id": "vlt_one"})
	r.keeper.mu.Lock()
	asked := len(r.keeper.homeAsks)
	r.keeper.mu.Unlock()
	if got := r.openOf(t, b, 2, map[string]any{"home_id": "vlt_one"}); got.Status == 200 {
		t.Fatalf("an open of another athanor's home answered %s", got.Raw)
	}
	r.keeper.mu.Lock()
	after := append([]string{}, r.keeper.homeAsks[asked:]...)
	r.keeper.mu.Unlock()
	saw := r.keeper.saw()
	if len(after) != 0 || saw["places"] != 1 || saw["releases"] != 0 {
		t.Fatalf("the keeper was asked %+v, holds %v places, and was asked %v releases", after, saw["places"], saw["releases"])
	}
	if got := r.c.Session(t, a, "send", map[string]any{"session": held, "lines": []string{"x"}}); got.Body["status"] != "running" {
		t.Fatalf("the home's own session answered %s", got.Raw)
	}
}

// A start in its person's VM the VM had no room for: the keeper refuses
// its spawn no_memory once made, with what holds the VM, the person's own
// work there, and the open answers capacity with that held, as a place
// refused for room does, not unavailable.
func TestASpawnRefusedForRoomInItsVMIsCapacityWithItsHeld(t *testing.T) {
	held := `{"need":402653184,"free":134217728,"mine":[{"kind":"program","subject":"mcp_a","bytes":4831838208}],"others_bytes":0}`
	r := newOwnerRig(t, given{Keeper: keeperGiven{"spawns": json.RawMessage(`[{"no_memory":` + held + `}]`)}})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	a := r.openOf(t, o, 1, nil)
	var want map[string]any
	_ = json.Unmarshal([]byte(held), &want)
	if a.Code() != "capacity" || !reflect.DeepEqual(a.Body["held"], want) {
		t.Fatalf("an open whose spawn its VM had no room for answered %s", a.Raw)
	}
}
