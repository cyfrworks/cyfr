// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"net"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/backends/backendstest"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// What one home may take of what all share, and hold of its own: a home that
// takes and never gives back, over real sockets, costs the other nothing, and
// each bound of a home's is that home's alone.

// soon is far within every time of the listener's own, on a loaded host.
const soon = 8 * time.Second

func eventuallyWithin(t *testing.T, within time.Duration, what string, cond func() bool) {
	t.Helper()
	for deadline := time.Now().Add(within); !cond(); {
		if time.Now().After(deadline) {
			t.Fatalf("%s did not come within %v", what, within)
		}
		time.Sleep(time.Millisecond) // sleep-ok: a bounded poll of what another goroutine does
	}
}

// writes has the session's process write data, taken before this answers.
func (r *rig) writes(t *testing.T, id string, data []byte) {
	t.Helper()
	r.spawnOf(t, id).push(t, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStdout, Data: data})
}

// exits has the session's process end with code 0, nothing of it left.
func (r *rig) exits(t *testing.T, id string) {
	t.Helper()
	sp := r.spawnOf(t, id)
	sp.released()
	sp.push(t, keeperclient.Event{Kind: keeperclient.EventExited, SpawnID: sp.spawnID, Exit: protocol.Exited{Code: ptr(0)}},
		keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: sp.spawnID})
}

// lines are n lines of size bytes each.
func lines(n, size int) []byte {
	return bytes.Repeat(append(bytes.Repeat([]byte("x"), size-1), '\n'), n)
}

// said is a request of the home's, signed as its client signs: a session message
// of members on a connection of its own, of which only the first sent bytes of the
// body are sent and nothing is read.
func (r *ownerRig) said(t *testing.T, typ string, members map[string]any, sent int) net.Conn {
	t.Helper()
	members["type"] = typ
	header, body := r.c.Signed(t, r.theOwner(), members)
	conn, err := net.Dial("tcp4", r.addr)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	_ = conn.(*net.TCPConn).SetReadBuffer(4096)
	fmt.Fprintf(conn, "POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s", lb.SessionRoute, macenvelope.AuthHeader, header,
		len(body), body[:min(sent, len(body))])
	return conn
}

// goesOn fails unless the home's recv and status are answered at once, its line
// among them.
func (r *ownerRig) goesOn(t *testing.T, id, while string) {
	t.Helper()
	began := time.Now()
	recv := r.c.Session(t, r.theOwner(), "recv", map[string]any{"session": id, "after": 0, "max_wait_ms": 0})
	if got, _ := recv.Body["lines"].([]any); len(got) == 0 {
		t.Fatalf("while %s, another home's recv answered %.200s", while, recv.Raw)
	}
	status := r.c.Control(t, "status", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}}})
	if got, _ := status.Body["owners"].([]any); len(got) != 1 {
		t.Fatalf("while %s, another home's status answered %.200s", while, status.Raw)
	}
	if took := time.Since(began); took > soon {
		t.Fatalf("while %s, another home's recv and status took %v", while, took)
	}
}

// A home that asks for large answers and reads none of them holds its share of
// what the role answers with and no more, however many it asks for: another
// home's recv and status are answered meanwhile. What it holds is given back once
// an answer's time has passed, and at once when the home is known no more.
func TestAHomeThatReadsNoneOfItsAnswersCostsNoOtherHomeAny(t *testing.T) {
	t.Parallel()
	share := int64(*locusroles.Backends.Memory.AnsweringShare)
	for what, ends := range map[string]struct {
		how    func(a *ownerRig)
		within time.Duration
	}{
		"in their own time":   {func(a *ownerRig) { a.clock.Advance(ms(lb.MaxRecvWaitMs)) }, listener.AnswerTimeout + soon},
		"with its credential": {func(a *ownerRig) { a.homes.forgets(homeA) }, soon},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			a, b := twoHomes(t)
			idA, idB := a.runs(t), b.runs(t)
			a.writes(t, idA, lines(7, lb.MaxLineBytes))
			b.writes(t, idB, []byte("hello\n"))
			for range 8 {
				a.said(t, "recv", map[string]any{"session": idA, "after": 0, "max_wait_ms": lb.MaxRecvWaitMs}, 1<<20)
			}
			eventually(t, "an answer nobody reads", func() bool { return a.count.Held() > share/2 })
			time.Sleep(100 * time.Millisecond) // sleep-ok: time for the others to take what they could
			if held := a.count.Held(); held > share {
				t.Fatalf("a home's answers hold %d, past its share of %d", held, share)
			}
			for range 3 {
				b.goesOn(t, idB, "another home reads none of its answers")
			}
			ends.how(a)
			eventuallyWithin(t, ends.within, "the end of what nobody read", func() bool { return a.count.Held() == 0 })
			eventuallyWithin(t, soon, "the room of the requests", func() bool { return a.svc.o.Bodies.Held() == 0 })
			b.goesOn(t, idB, "a home's unread answers have ended")
		})
	}
}

// The same of what a home says and never finishes saying: its requests hold its
// share of the room for them, and another home's are taken meanwhile.
func TestAHomeWhoseBodiesNeverComeCostsNoOtherHomeAny(t *testing.T) {
	t.Parallel()
	share := int64(*locusroles.Backends.Memory.BodiesShare)
	line := strings.Repeat("x", lb.MaxLineBytes)
	for what, ends := range map[string]struct {
		how    func(a *ownerRig)
		within time.Duration
	}{
		"in their own time":   {func(*ownerRig) {}, listener.BodyTimeout + soon},
		"with its credential": {func(a *ownerRig) { a.homes.forgets(homeA) }, soon},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			a, b := twoHomes(t)
			idA, idB := a.runs(t), b.runs(t)
			b.writes(t, idB, []byte("hello\n"))
			for range 4 {
				a.said(t, "send", map[string]any{"session": idA, "lines": slices.Repeat([]string{line}, 14)}, 1000)
			}
			eventually(t, "a body that does not come", func() bool { return a.svc.o.Bodies.Held() > share/2 })
			time.Sleep(100 * time.Millisecond) // sleep-ok: time for the others to take what they could
			if held := a.svc.o.Bodies.Held(); held > share {
				t.Fatalf("what a home says holds %d, past its share of %d", held, share)
			}
			for range 3 {
				b.goesOn(t, idB, "another home's bodies do not come")
				b.stillRuns(t, idB, "another home's bodies not coming")
			}
			ends.how(a)
			eventuallyWithin(t, ends.within, "the end of what never came", func() bool { return a.svc.o.Bodies.Held() == 0 })
			b.goesOn(t, idB, "a home's unsaid bodies have ended")
			if what == "in their own time" { // none of the nonces was spent, and nothing was written
				if got := a.c.Session(t, a.theOwner(), "send", map[string]any{"session": idA, "lines": []string{"x"}}); got.Status != 200 {
					t.Fatalf("a send after them answered %s", got.Raw)
				}
			}
		})
	}
}

// The role's figures let every message the wire allows in, and give every line
// and status it allows an answer: one home's share is room for the largest of
// each. A line costs an answer six bytes for each of its own at most.
func TestAHomesShareIsRoomForTheLargestOfEach(t *testing.T) {
	r := newOwnerRig(t, given{})
	if share := *locusroles.Backends.Memory.BodiesShare; share < lb.MaxSessionBytes+listener.RequestBytes {
		t.Errorf("a home's share of the room for bodies is %d, and a session message may be %d", share, lb.MaxSessionBytes)
	}
	if share := *locusroles.Backends.Memory.AnsweringShare; share < lb.MaxStatusAnswerBytes || r.svc.most != share {
		t.Errorf("a home's share of the answers is %d, a read's %d, and a status may be %d", share, r.svc.most, lb.MaxStatusAnswerBytes)
	}
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	id := r.open(t, o, 1, nil)
	r.writes(t, id, append(bytes.Repeat([]byte{1}, lb.MaxLineBytes), '\n'))
	got := r.c.Session(t, o, "recv", map[string]any{"session": id, "after": 0, "max_wait_ms": 0})
	if read, _ := got.Body["lines"].([]any); len(read) != 1 || len(read[0].(map[string]any)["text"].(string)) != lb.MaxLineBytes {
		t.Fatalf("the longest line there is answered %.200s", got.Raw)
	}
}

// What a process wrote before it ended is read to its last line, in as many
// answers as a home's share makes of it: each but the last says that it runs, and
// the last how it ended.
func TestTheEndOfASessionIsToldWithTheLastItWrote(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	id := r.open(t, o, 1, nil)
	const n = 7
	r.writes(t, id, bytes.Repeat(append(bytes.Repeat([]byte(`"`), 1<<20), '\n'), n)) // each costs twice its length
	r.exits(t, id)
	after, answers := 0, 0
	for {
		got := r.c.Session(t, o, "recv", map[string]any{"session": id, "after": after, "max_wait_ms": 0})
		read, _ := got.Body["lines"].([]any)
		after += len(read)
		answers++
		if running := got.Body["running"]; running != (after < n) || len(read) == 0 || (got.Body["exit_code"] == nil) != (after < n) {
			t.Fatalf("answer %d, of %d lines up to %d of %d, says it runs %v and ended %v", answers, len(read), after, n, running, got.Body["exit_code"])
		}
		if after == n {
			break
		}
	}
	if answers < 2 {
		t.Fatalf("%d lines came in one answer", n)
	}
}

// A reader that waits for room holds none of what it will read: what the buffer
// lets go of meanwhile, as another reader names what it has, is gone, not held
// beside it.
func TestAReaderThatWaitsForRoomHoldsNothing(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	id := r.open(t, o, 1, nil)
	r.writes(t, id, []byte("one\ntwo\nthree\n"))
	r.setRoom(0)
	waiting := r.parks.Load()
	read := r.async(func() backendstest.Answer {
		return r.c.Session(t, o, "recv", map[string]any{"session": id, "after": 0, "max_wait_ms": 30_000})
	})
	r.waitParks(t, waiting+1)
	if got := r.c.Session(t, o, "recv", map[string]any{"session": id, "after": 2, "max_wait_ms": 0}); got.Body["dropped"] != 0.0 {
		t.Fatalf("a reader past the second line answered %s", got.Raw)
	}
	r.setRoom(int64(*locusroles.Backends.Memory.Answering))
	if got := answerWithin(t, read, "the reader that waited"); !strings.Contains(got.Raw, `"dropped":2,"lines":[{"seq":3,"text":"three"}]`) {
		t.Fatalf("the reader that waited answered %s", got.Raw)
	}
}

// A status that waits for room is made once it has it: it tells of what there is
// then, and holds nothing before.
func TestAStatusIsMadeOnceThereIsRoomForIt(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	r.setRoom(lb.MaxStatusAnswerBytes - 1)
	waiting := r.parks.Load()
	status := r.async(func() backendstest.Answer {
		return r.c.Control(t, "status", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}}})
	})
	r.waitParks(t, waiting+1)
	if got := r.c.Control(t, "release", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a", "e": 1}}}); got.Status != 200 {
		t.Fatal(got.Raw)
	}
	r.setRoom(lb.MaxStatusAnswerBytes)
	if got := answerWithin(t, status, "the status"); got.Raw != `{"owners":[],"version":15}` {
		t.Fatalf("a status given room once its owner was released answered %s", got.Raw)
	}
}

// What a request leaves running has its room until that is over, when its caller
// left long before: an open that waits for its place, the keeper's answer to a
// packs message, and lines a program does not read.
func TestWhatARequestLeavesRunningHasItsRoom(t *testing.T) {
	r := newOwnerRig(t, given{Keeper: keeperGiven{"places": json.RawMessage(`["placed","held"]`)}})
	k := holding(r.rig, "packs_hold")
	slow := &slowKeeper{Keeper: k.Keeper, begun: make(chan []byte, 8), took: make(chan struct{})}
	k.Keeper = slow
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", map[string]any{"packs": true}))
	id := r.open(t, o, 1, nil)
	bodies := r.svc.o.Bodies
	leaves := func(what, typ string, members map[string]any, runs func() bool) {
		t.Helper()
		// An answer is taken before the handler that wrote it gives its room back.
		eventually(t, "the room of what came before "+what, func() bool { return bodies.Held() == 0 })
		members["type"] = typ
		header, body := r.c.Signed(t, o, members)
		conn, err := net.Dial("tcp4", r.addr)
		if err != nil {
			t.Fatal(err)
		}
		fmt.Fprintf(conn, "POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s", lb.SessionRoute, macenvelope.AuthHeader, header, len(body), body)
		eventually(t, what, runs)
		_ = conn.Close()
		time.Sleep(50 * time.Millisecond) // sleep-ok: time for the request to end, whose caller has left
		if held := bodies.Held(); held != listener.RequestBytes+int64(len(body)) {
			t.Fatalf("%s holds %d once its caller left, not its body's %d", what, held, listener.RequestBytes+len(body))
		}
	}

	leaves("an open that waits for its place", "open", map[string]any{"program": "fetch", "key": "k2", "mode": "run",
		"lifetime": r.c.Lifetime(2), "argv": []string{strings.Repeat("a", 4000)}}, func() bool {
		r.keeper.mu.Lock()
		defer r.keeper.mu.Unlock()
		return len(r.keeper.held["places"]) > 0
	})
	r.keeper.answerHeld("places", "placed")
	eventually(t, "the room of an open whose process was asked for", func() bool { return bodies.Held() == 0 })
	tab := r.table(t)
	tab.mu.Lock()
	for s := range tab.live {
		if s.open.Argv != nil {
			t.Error("a session whose process was asked for holds what it was asked with")
		}
	}
	tab.mu.Unlock()

	leaves("the keeper's answer to a packs message", "packs_hold", map[string]any{"program": "fetch", "key": "k3", "mode": "run",
		"lifetime": r.c.Lifetime(3), "digest": "sha256:" + strings.Repeat("a", 64)}, func() bool {
		select {
		case <-k.entered:
			return true
		default:
			return false
		}
	})
	close(k.proceed)
	eventually(t, "the room of a packs message that was answered", func() bool { return bodies.Held() == 0 })

	line := strings.Repeat("l", 3*frame.MaxPayload/2)
	var first []byte
	leaves("a send whose program does not read", "send", map[string]any{"session": id, "lines": []string{line}}, func() bool {
		select {
		case first = <-slow.begun:
			return true
		default:
			return false
		}
	})
	second := r.async(func() backendstest.Answer {
		return r.c.Session(t, o, "send", map[string]any{"session": id, "lines": []string{"next"}})
	})
	noAnswer(t, second, "a send behind one that is being written")
	written := first
	for range 2 {
		slow.took <- struct{}{}
		written = append(written, <-slow.begun...)
	}
	slow.took <- struct{}{}
	if string(written) != line+"\nnext\n" {
		t.Fatalf("a send whose caller left was written with the next as %d bytes, not whole", len(written))
	}
	if got := answerWithin(t, second, "the send behind"); got.Status != 200 {
		t.Fatal(got.Raw)
	}
	eventually(t, "the room of the sends once they were read", func() bool { return bodies.Held() == 0 })
}

// slowKeeper is a keeper whose programs take a write only when the test says.
type slowKeeper struct {
	Keeper
	begun chan []byte
	took  chan struct{}
}

func (k *slowKeeper) Spawn(req protocol.Request) (Spawn, error) {
	sp, err := k.Keeper.Spawn(req)
	return &slowReader{sp, k}, err
}

type slowReader struct {
	Spawn
	k *slowKeeper
}

func (s *slowReader) Write(_ context.Context, _ byte, data []byte) error {
	s.k.begun <- bytes.Clone(data)
	<-s.k.took
	return nil
}

// A home's definitions are held up to its own bound: a sync past it is refused
// unavailable with what its owner had left running, until the home lets go of
// another; and another home syncs as before.
func TestTheDefinitionsOfAHomeAreBoundedForThatHomeAlone(t *testing.T) {
	a, b := twoHomes(t)
	idA := a.runs(t)
	b.runs(t)
	big := map[string]map[string]string{"fetch": {"API_TOKEN": strings.Repeat("s", 600_000)}}
	syncs := func(r *ownerRig, athanor string, e uint64, env map[string]map[string]string) backendstest.Answer {
		return r.c.Sync(t, r.c.Owner(athanor, "mcp_a", e), 60_000, 600_000, program("scratch", nil), env)
	}
	taken := 0
	for ; ; taken++ {
		got := syncs(a, fmt.Sprint("ath_", taken), 1, big)
		if got.Code() == "unavailable" {
			break
		}
		if got.Status != 200 || taken > maxKept/600_000 {
			t.Fatalf("sync %d of 600 KB answered %s", taken, got.Raw)
		}
	}
	tab := a.svc.partOf(homeA).t
	held := func() (kept, weighed int64) {
		tab.mu.Lock()
		defer tab.mu.Unlock()
		for _, own := range tab.owners {
			weighed += own.weigh()
		}
		return tab.kept, weighed
	}
	if kept, weighed := held(); taken < maxKept/600_000-2 || kept > maxKept || kept != weighed {
		t.Fatalf("%d definitions of 600 KB are held as %d bytes, which weigh %d", taken, kept, weighed)
	}
	// The one that runs, at a later version of it, would be replaced by more than there is room for.
	if got := syncs(a, "ath_a", 2, big); got.Code() != "unavailable" {
		t.Fatalf("a later version past the bound answered %s", got.Raw)
	}
	a.stillRuns(t, idA, "a sync that was refused for its size")
	if got := syncs(b, "ath_b", 1, big); got.Status != 200 {
		t.Fatalf("another home's sync answered %s", got.Raw)
	}
	// One as large takes the place of one that is let go of, or that it replaces.
	if got := syncs(a, "ath_1", 2, big); got.Status != 200 {
		t.Fatalf("a later version of an owner of its size answered %s", got.Raw)
	}
	if got := a.c.Control(t, "release", map[string]any{"owners": []map[string]any{{"athanor": "ath_0", "server": "mcp_a", "e": 1}}}); got.Status != 200 {
		t.Fatal(got.Raw)
	}
	if got := syncs(a, "ath_new", 1, big); got.Status != 200 {
		t.Fatalf("a sync in the place of one let go of answered %s", got.Raw)
	}
	// What is retired is held for as long as a session of it is.
	before, _ := held()
	if got := a.c.Control(t, "release", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a", "e": 1}}}); got.Status != 200 {
		t.Fatal(got.Raw)
	}
	if kept, weighed := held(); kept != before || weighed == before {
		t.Fatalf("an owner retired with its session ending is held as %d of %d", kept, before)
	}
	a.gone(t, idA)
	eventually(t, "the end of what the retired owner held", func() bool { kept, weighed := held(); return kept == weighed })
}

// A home is held to the last maxSpent of its lifetimes that are over, and forgets
// the oldest: an open of one of those starts its program again. No new session
// is refused for them, and another home is held to all of its own.
func TestAHomeForgetsTheOldestOfItsOwnLifetimesAlone(t *testing.T) {
	a, b := twoHomes(t)
	for _, r := range []*ownerRig{a, b} {
		r.gone(t, r.runs(t)) // lifetime 1 ran
		if got := r.c.Close(t, r.theOwner(), map[string]any{"program": "fetch", "home_id": "vlt_one", "key": "k", "mode": "run", "lifetime": r.c.Lifetime(2)}); got.Status != 200 {
			t.Fatal(got.Raw)
		}
		eventually(t, "both lifetimes over", func() bool {
			tab := r.svc.partOf(r.c.Home).t
			tab.mu.Lock()
			defer tab.mu.Unlock()
			return len(tab.spent.of) == 2 && len(tab.lifetimes) == 0
		})
	}
	of := func(r *ownerRig, n int) string {
		got := r.openOf(t, r.theOwner(), n, map[string]any{"home_id": "vlt_one"})
		if got.Status == 200 {
			r.gone(t, got.Body["session"].(string))
			return "started"
		}
		return got.Code()
	}
	tab := a.svc.partOf(homeA).t
	tab.mu.Lock()
	for i := range maxSpent - 2 {
		tab.spent.add(lifeKey{lifetime: fmt.Sprint(i)})
	}
	tab.mu.Unlock()
	if first, second := of(a, 1), of(a, 2); first != "lifetime_over" || second != "lifetime_over" {
		t.Fatalf("at the bound the home's lifetimes that are over opened again answer %s and %s", first, second)
	}
	if got := of(a, 3); got != "started" { // which is over in its turn, and has the first forgotten
		t.Fatalf("a new lifetime of a home at the bound answered %s", got)
	}
	eventually(t, "the oldest forgotten", func() bool {
		tab.mu.Lock()
		defer tab.mu.Unlock()
		return !tab.spent.has(lifeKey{gateKey{"ath_a", "mcp_a", "fetch", "vlt_one", "k", "run"}, version{3, 1}, a.c.Lifetime(1)})
	})
	if second, third := of(a, 2), of(a, 3); second != "lifetime_over" || third != "lifetime_over" {
		t.Fatalf("past the bound the second and the last answer %s and %s", second, third)
	}
	if first := of(a, 1); first != "started" {
		t.Fatalf("the oldest, forgotten, answers %s", first)
	}
	tab.mu.Lock()
	of1, order := len(tab.spent.of), len(tab.spent.order)
	tab.mu.Unlock()
	if of1 > maxSpent || order > maxSpent {
		t.Fatalf("%d lifetimes are held in %d", of1, order)
	}
	if first, second := of(b, 1), of(b, 2); first != "lifetime_over" || second != "lifetime_over" {
		t.Fatalf("the other home's answer %s and %s", first, second)
	}
}

// A home has at most maxHomeNonces live, over however many versions it names:
// another is nonce_cache_full, at a version that has none, while the other home's
// messages are taken; and once its oldest are past their time its own are again.
func TestTheNoncesOfAHomeAreBoundedOverItsVersions(t *testing.T) {
	a, b := twoHomes(t)
	idA, idB := a.runs(t), b.runs(t)
	p := a.svc.partOf(homeA)
	now := a.clock.Now().UnixMilli()
	for i := range maxHomeNonces - p.nonces.size() {
		of := a.c.Owner("ath_a", "mcp_a", uint64(2+i/lb.MaxNonces))
		if code := claim(p.nonces, lb.Invoke{Owner: of, Nonce: fmt.Sprint("n", i), Ts: uint64(now)}, now); code != "" {
			t.Fatalf("nonce %d: %s", i, code)
		}
	}
	send := map[string]any{"session": idA, "lines": []string{"x"}}
	if got := a.c.Session(t, a.theOwner(), "send", maps.Clone(send)); got.Code() != "nonce_cache_full" {
		t.Fatalf("a home at its bound answered %s", got.Raw)
	}
	b.stillRuns(t, idB, "another home at its bound of nonces")
	if n := p.nonces.size(); n != maxHomeNonces {
		t.Fatalf("the home has %d nonces", n)
	}
	a.clock.Advance(ms(lb.NonceWindowMs + 1))
	if got := a.c.Session(t, a.theOwner(), "send", maps.Clone(send)); got.Body["status"] != "running" {
		t.Fatalf("once its nonces were past their time the home's send answered %s", got.Raw)
	}
}

// The table knows of maxHomes kept homes at once. Past them it forgets those
// nobody is in, and asks the keeper again of one that is named again; one a
// session is in, or that is being changed, stays.
func TestTheKeptHomesATableKnowsOfAreBounded(t *testing.T) {
	a, b := twoHomes(t)
	idA, idB := a.runs(t), b.runs(t)
	tab := a.svc.partOf(homeA).t
	tab.mu.Lock()
	in, most := tab.homes["vlt_one"], 0
	leaves := tab.homeOfLocked("leaves", "ath_a")
	leaves.retiring = true
	for i := range 3 * maxHomes {
		tab.homeOfLocked(fmt.Sprint("home_", i), "ath_a")
		most = max(most, len(tab.homes))
	}
	stay, sessions := tab.homes["vlt_one"] == in && tab.homes["leaves"] == leaves, in.sessions
	leaves.retiring = false
	tab.mu.Unlock()
	if most != maxHomes || !stay || sessions != 1 {
		t.Fatalf("the table knew of %d kept homes; those in use stayed: %v, one with %d sessions", most, stay, sessions)
	}
	a.stillRuns(t, idA, "more kept homes than are known of at once")
	b.stillRuns(t, idB, "another home's kept homes")
	a.gone(t, idA)
	eventually(t, "nobody in the kept home", func() bool { tab.mu.Lock(); defer tab.mu.Unlock(); return in.idle() })
}

// What an owner records of its programs is bounded by what a status tells: the
// kept homes a program ran in, those its sessions are in among them, and the
// session keys that crashes are counted against. Past those the one whose last
// crash is the longest ago is forgotten, and every other waits on as it did.
func TestWhatAnOwnerRecordsIsBounded(t *testing.T) {
	ps := &programState{homes: map[string]bool{}}
	in := &session{open: lb.Open{HomeID: "in"}}
	own := &owner{sessions: []*session{in}, progs: map[string]*programState{"p": ps}, crashes: map[gateKey][]time.Time{}}
	own.ranIn(ps, "in")
	for i := range 10 * maxProgramHomes {
		own.ranIn(ps, fmt.Sprint("home_", i))
		if len(ps.homes) > maxProgramHomes || !ps.homes["in"] || !ps.homes[fmt.Sprint("home_", i)] {
			t.Fatalf("after %d kept homes a program has %d, the one its session is in %v", i+1, len(ps.homes), ps.homes["in"])
		}
	}

	clock := newTestClock(0)
	tab := &table{clock: clock}
	crash := func(key string) {
		tab.crashLocked(&session{owner: own, program: lb.Program{Name: "p"}, gate: gateKey{key: key}}, "x")
	}
	waits := func(key string) time.Duration { return tab.backoffLocked(own, gateKey{key: key}) }
	crash("first")
	for i := range maxCrashKeys - 2 {
		clock.Advance(time.Millisecond)
		crash(fmt.Sprint("key_", i))
	}
	for range lb.RestartBackoffMs {
		clock.Advance(time.Millisecond)
		crash("often")
	}
	longest := ms(lb.RestartBackoffMs[len(lb.RestartBackoffMs)-1])
	for i, oldest := range []string{"first", "key_0", "key_1"} {
		if waits(oldest) <= 0 {
			t.Fatalf("%s waits for nothing before there are more than %d keys", oldest, maxCrashKeys)
		}
		clock.Advance(time.Millisecond)
		crash(fmt.Sprint("another_", i))
		if len(own.crashes) != maxCrashKeys || waits(oldest) != 0 || waits("key_2") <= 0 || waits("often") != longest-ms(i+1) {
			t.Fatalf("with one key more %d have crashes: %s waits %v, key_2 %v and the one that crashed often %v",
				len(own.crashes), oldest, waits(oldest), waits("key_2"), waits("often"))
		}
	}
}

// What a process wrote of its errors is told with how it ended, whatever of its
// program began since, and of a kept program only how much it was.
func TestAnEndSaysWhatItsOwnProcessWroteOfItsErrors(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	two := append(program("scratch", nil), map[string]any{"name": "keeps", "command": "true", "env_names": []string{}, "home": "kept"})
	if got := r.c.Sync(t, o, 60_000, 600_000, two, map[string]map[string]string{"fetch": {"API_TOKEN": canary}, "keeps": {}}); got.Status != 200 {
		t.Fatal(got.Raw)
	}
	long := strings.Repeat("é", lb.StderrEndBytes)
	for i, c := range []struct{ named, wrote, want string }{
		{"fetch", "no " + canary, `"stderr_tail":"no [REDACTED]"`},
		{"fetch", long, `"stderr_tail":"` + long[lb.StderrEndBytes:] + `"`},
		{"keeps", "mine", `"stderr_bytes":4`},
		{"fetch", "", `"running":false`},
	} {
		more := map[string]any{"program": c.named, "key": fmt.Sprint("k", i)}
		if c.named == "keeps" {
			more["home_id"] = "one"
		}
		id := r.open(t, o, 2*i+1, more)
		if c.wrote != "" {
			r.spawnOf(t, id).push(t, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStderr, Data: []byte(c.wrote)})
		}
		r.exits(t, id)
		next := r.open(t, o, 2*i+2, more)
		r.spawnOf(t, next).push(t, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStderr, Data: []byte("another")})
		got := r.c.Session(t, o, "recv", map[string]any{"session": id, "after": 0, "max_wait_ms": 0})
		if got.Status != 200 || !strings.Contains(got.Raw, c.want) || strings.Contains(got.Raw, "another") || c.wrote == "" && strings.Contains(got.Raw, "stderr") {
			t.Errorf("%s that wrote %.20q ended as %.300s", c.named, c.wrote, got.Raw)
		}
	}
}

// A session that is forgotten leaves nothing it buffered: the stderr of its
// program's latest stays, counted, for the program's status, until another
// session of the program is, or its owner is retired.
func TestAForgottenSessionLeavesItsStderrAlone(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	two := append(program("scratch", nil), map[string]any{"name": "other", "command": "true", "env_names": []string{}, "home": "scratch"})
	if got := r.c.Sync(t, o, 60_000, 600_000, two, map[string]map[string]string{"fetch": {"API_TOKEN": canary}, "other": {}}); got.Status != 200 {
		t.Fatal(got.Raw)
	}
	id := r.open(t, o, 1, nil)
	r.spawnOf(t, id).push(t, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStderr, Data: []byte("why it ended")})
	r.writes(t, id, lines(2, lb.MaxLineBytes))
	r.exits(t, id)
	held := func() (outs int, total uint64) {
		r.svc.bufs.mu.Lock()
		defer r.svc.bufs.mu.Unlock()
		return len(r.svc.bufs.outs), r.svc.bufs.total
	}
	if _, total := held(); total < 2<<20 {
		t.Fatalf("a session that ended unread holds %d", total)
	}
	for i := range lb.MaxSessions {
		r.open(t, o, 2+i, map[string]any{"program": "other", "key": fmt.Sprint("k", i)})
	}
	if outs, total := held(); outs != lb.MaxSessions+1 || total != uint64(len("why it ended")) {
		t.Fatalf("%d outputs hold %d once the session was forgotten", outs, total)
	}
	status := r.c.Control(t, "status", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}}})
	if !strings.Contains(status.Raw, `"stderr_tail":"why it ended"`) {
		t.Fatalf("a program whose latest session was forgotten is told of as %s", status.Raw)
	}
	if got := r.c.Session(t, o, "recv", map[string]any{"session": id, "after": 0, "max_wait_ms": 0}); got.Code() != "unknown_session" {
		t.Fatalf("a forgotten session's recv answered %.200s", got.Raw)
	}
	if got := r.c.Control(t, "release", map[string]any{"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a", "e": 1}}}); got.Status != 200 {
		t.Fatal(got.Raw)
	}
	if outs, total := held(); outs != lb.MaxSessions || total != 0 {
		t.Fatalf("%d outputs hold %d once the owner was retired", outs, total)
	}
}

func TestScratchStatusHoldsBackAnUnfinishedCredential(t *testing.T) {
	r := newOwnerRig(t, given{})
	owner := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, owner, 600_000, program("scratch", nil))

	check := func(t *testing.T, want string) {
		t.Helper()
		got := r.c.Control(t, "status", map[string]any{
			"owners": []map[string]any{{"athanor": "ath_a", "server": "mcp_a"}},
		})
		field := `"stderr_tail":` + strconv.Quote(want)
		if got.Status != 200 || !strings.Contains(got.Raw, field) {
			t.Fatalf("status stderr wanted %s, received %s", field, got.Raw)
		}
	}
	write := func(t *testing.T, id, data string) {
		t.Helper()
		r.spawnOf(t, id).push(t, keeperclient.Event{
			Kind: keeperclient.EventData, Stream: frame.StreamStderr, Data: []byte(data),
		})
	}

	for cut := 0; cut <= len(canary); cut++ {
		t.Run(strconv.Itoa(cut), func(t *testing.T) {
			id := r.open(t, owner, cut+1, nil)
			defer r.exits(t, id)
			write(t, id, "before "+canary[:cut])
			if cut < len(canary) {
				check(t, "before ")
			} else {
				check(t, "before [REDACTED]")
			}
			write(t, id, canary[cut:]+" after")
			check(t, "before [REDACTED] after")
		})
	}
	id := r.open(t, owner, len(canary)+2, nil)
	write(t, id, "before "+canary[:len(canary)-1])
	r.gone(t, id)
	check(t, "before ")
}
