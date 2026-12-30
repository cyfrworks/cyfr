// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"io"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// quiet is a home that asks and sends nothing of what it asks.
type quiet struct {
	t      *testing.T
	host   *runtimetest.Host
	says   func(locusstream.Frame)
	ledger *locusstream.Ledger

	mu sync.Mutex
	// answers are the statuses its questions were answered with, by their exchanges.
	answers map[uint32]uint16
	over    bool
}

func (r *serviceRig) quietHome() *quiet {
	r.t.Helper()
	host := runtimetest.Start(r.t)
	host.Known(r.folder)
	conn := r.strangerTo()
	if _, err := stream.Greet(conn, host.Key(testService).Worker(), host.Home, host.Of()); err != nil {
		r.t.Fatal(err)
	}
	q := &quiet{t: r.t, host: host, ledger: locusstream.NewLedger(locusstream.Home), answers: map[uint32]uint16{}}
	writes := make(chan locusstream.Frame, 1024)
	ctx, cancel := context.WithCancel(context.Background())
	r.t.Cleanup(cancel)
	q.says = func(f locusstream.Frame) { writes <- f }
	go func() {
		for {
			select {
			case f := <-writes:
				if b, err := f.Write(); err == nil {
					_, _ = conn.Write(b)
				}
			case <-ctx.Done():
				return
			}
		}
	}()
	go func() {
		for {
			f, err := stream.ReadFrame(conn)
			q.mu.Lock()
			if q.over = err != nil; !q.over && f.Says != nil && f.Says.Answer != nil {
				q.answers[f.Exchange] = f.Says.Answer.Status
			}
			q.mu.Unlock()
			if err != nil {
				return
			}
			if f.Says != nil && f.Says.Ping {
				q.says(locusstream.Frame{Says: &locusstream.Control{Ping: true}})
			}
		}
	}()
	return q
}

// asks opens a question of n bytes, and sends data of it.
func (q *quiet) asks(op string, n int, data []byte) uint32 {
	q.t.Helper()
	number, _ := q.ledger.Next()
	open := locusstream.Frame{Exchange: number, Says: &locusstream.Control{Open: &locusstream.Open{Op: op, Bytes: uint64(n)}}}
	if err := q.ledger.Sends(open); err != nil {
		q.t.Fatal(err)
	}
	q.says(open)
	if len(data) > 0 {
		q.says(locusstream.Frame{Exchange: number, Data: data})
	}
	return number
}

// refused is how many of its questions were answered 503.
func (q *quiet) refused() (n int) {
	q.mu.Lock()
	defer q.mu.Unlock()
	for _, status := range q.answers {
		if status == 503 {
			n++
		}
	}
	return n
}

// answered is the status question number is answered with.
func (q *quiet) answered(number uint32, within time.Duration) uint16 {
	q.t.Helper()
	for late := time.Now().Add(within); time.Now().Before(late); time.Sleep(5 * time.Millisecond) { // sleep-ok: polled
		q.mu.Lock()
		status, over := q.answers[number], q.over
		q.mu.Unlock()
		switch {
		case status != 0:
			return status
		case over:
			q.t.Fatal("the service hung up")
		}
	}
	q.t.Fatalf("question %d was not answered within %v", number, within)
	return 0
}

func body(t *testing.T, callback string, args map[string]any) []byte {
	t.Helper()
	b, err := wirejson.Write(workerwire.RequestBody(callback, args))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// noRoomAnswer is what a start is told that never began for want of a place, as the vector
// has it that a home reads.
func noRoomAnswer(t *testing.T) string {
	t.Helper()
	var v struct {
		Requests []struct {
			Callback string `json:"callback"`
			Refusals []struct {
				Answer string `json:"answer"`
			} `json:"refusals"`
		} `json:"requests"`
	}
	vector(t, "worker_api.json", &v)
	for _, request := range v.Requests {
		for _, refusal := range request.Refusals {
			if request.Callback == "start" && strings.Contains(refusal.Answer, `"reason":"`+noRoom.Reason+`"`) {
				return refusal.Answer
			}
		}
	}
	t.Fatal("the vector has no such refusal")
	return ""
}

// A start that finds no place is told that nothing of it ran, and any other question no more
// than that it is not answered now.
func TestAStartWithNoPlaceIsToldThatItNeverBegan(t *testing.T) {
	r := startService(t)
	shared := r.svc.shared
	var held []*place
	for {
		it := shared.waits.take(r.host.Home, waitHolds, func() {})
		if it == nil {
			break
		}
		held = append(held, it)
	}
	room, ok := shared.asks.take(t.Context(), r.host.Home, shared.asks.share, nil)
	if !ok {
		t.Fatal("no room")
	}
	if status, answer := r.start(r.attempt(reagent(t, "echo.wasm"))); status != 503 || answer != noRoomAnswer(t) {
		t.Fatalf("a start with no place was answered %d %s", status, answer)
	}
	if status, answer := r.call("status", map[string]any{}); status != 503 || answer != `{"v":5,"error":"unavailable"}` {
		t.Fatalf("a status with no place was answered %d %s", status, answer)
	}
	room.gone()
	for _, it := range held {
		it.gone()
	}
	r.started(r.attempt(reagent(t, "echo.wasm")))
}

// A start whose time is over before it has room is told that none came, and one that has
// room and does not come whole is told that; the operator reads the same of each.
func TestAStartWhoseTimeIsOverIsToldWhatItLacked(t *testing.T) {
	r := startService(t, func(o *ServiceOptions) {
		pool := o.pool
		o.pool = func(po *PoolOptions) { pool(po); po.Shared.within = 300 * time.Millisecond }
	})
	shared := r.svc.shared
	room, ok := shared.asks.take(t.Context(), r.host.Home, shared.asks.share, nil)
	if !ok {
		t.Fatal("no room")
	}
	told := strings.Replace(noRoomAnswer(t), noRoom.Message, noneCame.Message, 1)
	if status, answer := r.start(r.attempt(reagent(t, "echo.wasm"))); status != 503 || answer != told {
		t.Fatalf("a start that found no room in time was answered %d %s", status, answer)
	}
	room.gone()
	q := r.quietHome()
	if status := q.answered(q.asks("start", 1_000, []byte("{")), standsStill); status != 503 {
		t.Fatalf("a start that did not come whole was answered %d", status)
	}
	for _, why := range []string{noneCame.Message, neverCame.Message} {
		if n := r.log.count("start refused: no_room (" + why + ")"); n != 1 {
			t.Errorf("%q is in the log %d times", why, n)
		}
	}
}

// A home whose questions never come has its places and its share of the room, and no more:
// one more is refused at once. Its own kill and another home's longest start are answered
// meanwhile, and what stood still is told that it was not taken.
func TestAHomeWhoseQuestionsNeverComeKeepsNobodyWaiting(t *testing.T) {
	r := startService(t)
	other := r.joins(runtimetest.Start(t))
	q := r.quietHome()
	shared := r.svc.shared
	const many, long = 400, 200_000
	first := q.asks("start", long, nil)
	r.waitUntil("the first start's room", func() bool { return shared.asks.count.Held() > 0 })
	for range many - 1 {
		q.asks("start", long, nil)
	}
	// Whichever come first have what there is, and every other is refused.
	have := int(shared.asks.share/shared.asks.questionHolds(long)) + int(shared.waits.share/waitHolds)
	r.waitUntil("all but those that have a place refused", func() bool { return q.refused() >= many-have })
	q.killed(standsStill / 2)
	longest := map[string]any{"assignment": strings.Repeat("a", 1_000_000), "input": "{}", "sealed_keys": "k"}
	began := time.Now()
	if status, answer := other.ask("start", longest); status != 200 || answer != malformedAnswer || time.Since(began) > standsStill/2 {
		t.Fatalf("another home's start was answered %d %s after %v", status, answer, time.Since(began))
	}
	r.waitUntil("the other home's room given back", func() bool { return shared.asks.count.Held() <= shared.asks.share })
	for what, has := range map[string][2]int64{
		"the room": {shared.asks.count.Held(), shared.asks.share}, "the starts": {shared.starts.all(), shared.starts.share},
		"what waits": {shared.waits.all(), shared.waits.share},
	} {
		if has[0] > has[1] {
			t.Errorf("of %s one home has %d, and its share is %d", what, has[0], has[1])
		}
	}
	if status := q.answered(first, 7*standsStill); status != 503 {
		t.Fatalf("a start that never came was answered %d", status)
	}
}

// killed has the home ask for a kill, which is to be answered in time.
func (q *quiet) killed(within time.Duration) {
	q.t.Helper()
	kill := body(q.t, "kill", map[string]any{"execution_id": q.host.ID("exec_nobody_holds")})
	if status := q.answered(q.asks("kill", len(kill), kill), within); status != 200 {
		q.t.Fatalf("a kill was answered %d", status)
	}
}

// Four homes whose starts wait for a runner while the keeper has no room for one, as many
// and as long as they may, leave a fifth
// its own: it has a place at once, of the home that has most, whose start is told so; and
// the runs of all of them go on as if none waited. Nor do kills wait, while every place for
// reading is taken and the home has all else open that it may.
func TestFourHomesWhoseStartsWaitBlockNoFifth(t *testing.T) {
	gate := make(chan struct{})
	defer close(gate)
	r := startService(t, func(o *ServiceOptions) {
		k := o.Keeper.(*poolKeeper)
		k.uids, k.refuseSpawn = 40, &spawnRefusal{code: "memory_unavailable"}
	})
	shared := r.svc.shared
	if status, answer := r.start(r.attempt(reagent(t, "echo.wasm"))); status != 503 {
		t.Fatalf("a start that the keeper has no room for was answered %d %s", status, answer)
	}
	r.keeper.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: "memory_unavailable", gate: gate} })
	input := []byte(`{"function":"compute","args":{"input":"` + strings.Repeat("a", 500_000) + `"}}`)
	starts := func(g *guest) chan [2]string {
		a := g.host.Attempt(runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: reagent(t, "echo.wasm"), Input: input})
		args := map[string]any{"assignment": a.Assignment.Token, "input": string(input), "sealed_keys": runtimetest.SealedKeys(t, g.key, a)}
		question, answered := body(t, "start", args), make(chan [2]string, 1)
		go func() {
			// It is lost with the test, where it still waits then.
			if reply, err := g.stream.Ask(context.Background(), "start", "", question); err == nil {
				said, _ := io.ReadAll(reply.Body)
				answered <- [2]string{itoa(reply.Status), string(said)}
			}
		}()
		return answered
	}
	told := strings.Replace(noRoomAnswer(t), noRoom.Message, gaveWay.Message, 1)
	var all []chan [2]string
	var homes []*guest
	for range 4 {
		g := r.joins(runtimetest.Start(t))
		homes = append(homes, g)
		for range 2 {
			all = append(all, starts(g))
		}
	}
	r.waitUntil("their places", func() bool {
		return shared.starts.all() > 8*500_000 && shared.asks.count.Held() == 0
	})
	fifth := r.joins(runtimetest.Start(t))
	began := time.Now()
	own := starts(fifth)
	gave := 0
	for gave == 0 {
		for _, answered := range all {
			select {
			case said := <-answered:
				if said != [2]string{"503", told} {
					t.Fatalf("a start that waits was answered %v", said)
				}
				gave++
			default:
			}
		}
		if time.Since(began) > standsStill/2 {
			t.Fatal("none of theirs gave way")
		}
		time.Sleep(time.Millisecond) // sleep-ok: polled
	}
	select {
	case said := <-own:
		t.Fatalf("the fifth home's start was answered %v", said)
	case <-time.After(100 * time.Millisecond): // sleep-ok: it waits for its runner, as they did
	}
	if gave != 1 {
		t.Errorf("%d starts gave way to one", gave)
	}
	// What is on its way has all of its room.
	room, ok := shared.asks.take(t.Context(), homes[0].host.Home, shared.asks.share, nil)
	if !ok {
		t.Fatal("a home's runs have no room beside its starts")
	}
	room.gone()
	// A kill is answered with every place for reading taken, and all else open.
	q := r.quietHome()
	for range readsAtOnce {
		shared.reads <- struct{}{}
	}
	for range locusstream.MaxExchanges - 1 {
		q.asks("status", 2048, nil)
	}
	q.killed(standsStill / 2)
	for range readsAtOnce {
		<-shared.reads
	}
}

// A start that was given a runner, and waits for the keeper to place that, has nothing of
// the room its home's runs ask with, nor a place among those that wait for one; an input
// that is all small values is taken.
func TestAStartThatHasARunnerHoldsNothingOfItsRuns(t *testing.T) {
	r := startService(t)
	input := `{"function":"compute","args":{"input":"a"},"list":[` + strings.Repeat("0,", 300_000) + `0]}`
	second := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) { o.Input = []byte(input) })
	answered, place := r.waitingForRoom(second)
	shared := r.svc.shared
	r.waitUntil("nothing held", func() bool { return shared.asks.count.Held() == 0 && shared.starts.all() == 0 })
	r.keeper.answerPlace(place, nil)
	if a := <-answered; a != [2]string{"200", okAnswer} {
		t.Fatalf("the start was answered %v", a)
	}
	r.waitUntil("the work written, and its room given back", func() bool {
		return len(r.given(second)) == 1 && shared.asks.count.Held() == 0 && shared.starts.all() == 0
	})
}

// A question that is none, or has more values than any, is refused, and nothing of it is
// kept.
func TestARefusedQuestionKeepsNothing(t *testing.T) {
	r := startService(t)
	for what, q := range map[string]string{
		"a list":    "[" + strings.Repeat("0,", 1<<18) + "0]",
		"its args":  `{"v":5,"op":"start","args":{"a":0` + strings.Repeat(`,"a":0`, 1<<16) + `}}`,
		"an object": `{"v":5,"op":"start","args":{"assignment":[` + strings.Repeat("{},", 1<<18) + `{}],"input":"{}","sealed_keys":"k"}}`,
	} {
		if _, answer := askOver(t, r.stream, "start", []byte(q)); answer != malformedAnswer {
			t.Errorf("%s of many values was answered %s", what, answer)
		}
	}
	long := strings.Repeat("a", 10_000)
	for what, q := range map[string]string{
		"another version": `{"v":4,"op":"start","args":{"assignment":"` + long + `"}}`,
		"another op":      `{"v":5,"op":"kill","args":{"execution_id":"` + long + `"}}`,
		"no assignment":   `{"v":5,"op":"start","args":{"input":"` + long + `"}}`,
		"no token":        `{"v":5,"op":"start","args":{"assignment":"` + long + `","input":"{}","sealed_keys":"k"}}`,
	} {
		if _, answer := askOver(t, r.stream, "start", []byte(q)); answer == okAnswer {
			t.Errorf("%s was answered ok", what)
		}
	}
	stream := r.stream
	if reply, err := stream.Ask(t.Context(), "kill", "a header", body(t, "kill", map[string]any{"execution_id": r.host.ID("exec_x")})); err != nil || reply.Status != 400 {
		t.Errorf("a home's question with a header was answered %v, %v", reply, err)
	}
	r.waitUntil("their room given back", func() bool {
		shared := r.svc.shared
		return shared.asks.count.Held() == 0 && shared.starts.all() == 0 && shared.waits.all() == 0 && shared.kills.all() == 0
	})
}
