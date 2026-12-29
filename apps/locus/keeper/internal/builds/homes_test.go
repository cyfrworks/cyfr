// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// One builds service of many homes: each request is of the home its header
// names, under that home's key alone, and a build lasts no longer than its home
// is known by it.

const otherHome = "bbbbbbbbbbbbbbbb"

func keyOf(b byte) macenvelope.Key {
	key, _ := macenvelope.KeyFromBytes(bytes.Repeat([]byte{b}, 32))
	return key
}

// twoHomes is a service that knows two homes, each asked after every few
// milliseconds while a build of its runs, and what its keys' clock is ahead of
// the machine's.
func twoHomes(t *testing.T) (a, b *serviceRig, ahead *atomic.Int64) {
	t.Helper()
	ahead = &atomic.Int64{}
	a = startService(t, func(o *ServiceOptions) {
		o.Keys.Every, o.Keys.Again = 5*time.Millisecond, 5*time.Millisecond
		o.Keys.Clock = func() time.Duration { return homekeys.SinceStart() + time.Duration(ahead.Load()) }
	}, nil)
	its := *a
	b = &its
	b.home, b.key = otherHome, keyOf(2)
	a.k.set(func() { a.k.homes[b.home] = b.key })
	return a, b, ahead
}

// brokenOff reads what is left of an answer to where it breaks off, and answers
// its lines: one that ends as an answer does fails.
func (c *client) brokenOff() []string {
	c.t.Helper()
	_ = c.c.SetReadDeadline(time.Now().Add(bounded))
	text, err := io.ReadAll(c.lines)
	if err == nil {
		c.t.Fatalf("the answer ended whole: %q", text)
	}
	if strings.Contains(err.Error(), "timeout") {
		c.t.Fatalf("the connection was kept: %v", err)
	}
	return strings.Split(strings.TrimSuffix(string(text), "\n"), "\n")
}

// finishes has the build of sp write its output and exit, and fails unless its
// client reads its result.
func (r *serviceRig) finishes(c *client, sp keptSpawn) {
	r.t.Helper()
	fed := feedOutput(sp, outputOf(r.t, 10), exitedWith(0), released())
	lines := c.rest()
	<-fed
	if len(lines) == 0 || typeOf(r.t, lines[len(lines)-1]) != "result" {
		r.t.Fatalf("%s's build answered %q", r.home, lines)
	}
}

// A request that says it is of a home is held to that home's key, whatever key
// it is signed with: one under another home's is refused bad_mac, one of a home
// that is not known here unknown_home, and one the keeper cannot say of
// unavailable, each before any of its body came, with nothing asked of the
// keeper for it.
func TestARequestIsHeldToTheKeyOfTheHomeItNames(t *testing.T) {
	a, b, _ := twoHomes(t)
	const unknown, unsaid = "cccccccccccccccc", "dddddddddddddddd"
	a.k.set(func() { a.k.mute[unsaid] = true })
	body := rustBody("ath_a", time.Minute)
	now := time.Now().UnixMilli()
	for what, c := range map[string]struct {
		header string
		want   builderprotocol.Refusal
	}{
		"B's under A's key":                {signed(t, b.home, a.key, now, "n_1", body), builderprotocol.Unauthorized("bad_mac")},
		"A's under B's key":                {signed(t, a.home, b.key, now, "n_2", body), builderprotocol.Unauthorized("bad_mac")},
		"a home's that is not known here":  {signed(t, unknown, a.key, now, "n_3", body), builderprotocol.Unauthorized("unknown_home")},
		"a home's the keeper cannot judge": {signed(t, unsaid, a.key, now, "n_4", body), builderprotocol.Unavailable("the keeper did not answer")},
	} {
		cn := dial(t, a.addr)
		cn.send([]byte(fmt.Sprintf("POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n",
			builderprotocol.BuildRoute, macenvelope.AuthHeader, c.header, len(body))))
		if status, answer, _ := cn.answer(); status != c.want.Status() || answer != refusalBytes(t, c.want)+"\n" {
			t.Errorf("%s: answered %d %s", what, status, answer)
		}
	}
	if places, _ := a.k.asked(); len(places) != 0 {
		t.Errorf("placed %+v", places)
	}
}

// Two homes that call an athanor alike build beside each other, each build's
// place asked for of its own home's athanor; and the nonce one sent is no replay
// of the other's.
func TestTwoHomesBuildAsTheirOwnAthanors(t *testing.T) {
	a, b, _ := twoHomes(t)
	builds := map[string]*client{}
	for _, r := range []*serviceRig{a, b} {
		body := rustBody("ath_a", time.Minute)
		header := r.header(body, "n_same")
		builds[r.home] = r.post(body, header)
		sp := r.k.spawned(t)
		sp.events <- attached()
		if status, answer := post(t, r.addr, builderprotocol.BuildRoute, body, header); status != 401 ||
			answer != refusalBytes(t, builderprotocol.Unauthorized("replayed"))+"\n" {
			t.Fatalf("%s's request again was answered %d %s", r.home, status, answer)
		}
		r.finishes(builds[r.home], sp)
	}
	places, _ := a.k.asked()
	if len(places) != 2 || places[0].Athanor != a.home+"/ath_a" || places[1].Athanor != b.home+"/ath_a" {
		t.Fatalf("placed %+v", places)
	}
	// Nobody asks after a home that has no build here.
	eventuallyQuiet(t, a.k, a.home, b.home)
}

// eventuallyQuiet waits until the homes are asked after no more.
func eventuallyQuiet(t *testing.T, k *buildKeeper, homes ...string) {
	t.Helper()
	for _, home := range homes {
		waitFor(t, "an end of the questions after "+home, func() bool {
			before := k.timesKeyed(home)
			time.Sleep(50 * time.Millisecond) // sleep-ok: ten times what lies between two questions, polled within a bound
			return k.timesKeyed(home) == before
		})
	}
}

// A build whose home's file goes, or says another key, is released with no grace
// and has nothing more written to its client, whose answer breaks off; its slot
// goes back at its release. Another home's build runs on to its result.
func TestABuildEndsWithItsHomeAloneAndAnothersRunsOn(t *testing.T) {
	for what, change := range map[string]func(r *serviceRig){
		"its file gone":    func(r *serviceRig) { delete(r.k.homes, r.home) },
		"by another key":   func(r *serviceRig) { r.k.homes[r.home] = keyOf(3) },
		"by the other key": func(r *serviceRig) { r.k.homes[r.home] = keyOf(2) }, // B's own
	} {
		t.Run(what, func(t *testing.T) {
			a, b, _ := twoHomes(t)
			ca, spA := a.running("ath_a", time.Minute)
			cb, spB := b.running("ath_a", time.Minute)
			spA.events <- attached()
			spB.events <- attached()
			spA.events <- stderr("before\n")
			if got := ca.line(); got != progressText(t, "output", "before") {
				t.Fatalf("A's build answered %s", got)
			}
			a.k.set(func() { change(a) })
			waitFor(t, "the release", func() bool { return len(spA.releasedWith()) > 0 })
			spA.events <- stderr("after\n")
			if lines := ca.brokenOff(); len(lines) != 1 || lines[0] != "" {
				t.Fatalf("after its home was known no more A's build answered %q", lines)
			}
			if got := spA.releasedWith(); len(got) != 1 || got[0] != 0 {
				t.Fatalf("A's build was released with %v", got)
			}
			if a.s.slots.taken() != 2 {
				t.Fatalf("%d slots held before the keeper said A's build was released", a.s.slots.taken())
			}
			spA.events <- released()
			a.slotsHeld(1)
			if got := spB.releasedWith(); len(got) != 0 {
				t.Fatalf("B's build was released with %v", got)
			}
			b.finishes(cb, spB)
			if log := strings.Join(a.log.all(), "\n"); !strings.Contains(log, "the build's home is known here no more") || strings.Contains(log, "client left") {
				t.Errorf("logged %q", log)
			}
		})
	}
}

// A build whose home was known as its request came and not a moment later ends
// too: here its file goes while its place is made.
func TestABuildWhoseHomeGoesAsItBeginsEnds(t *testing.T) {
	a, _, _ := twoHomes(t)
	begun := make(chan struct{})
	a.k.set(func() {
		a.k.place = func(_ context.Context, _ protocol.Request) (Placed, error) {
			a.k.set(func() { delete(a.k.homes, a.home) })
			close(begun)
			return Placed{MemoryBytes: 1 << 30}, nil
		}
	})
	body := rustBody("ath_a", time.Minute)
	done := make(chan error, 1)
	header := a.header(body, "n_begins")
	go func() {
		resp, err := a.attempt(body, header)
		if err == nil {
			_, err = io.ReadAll(resp.Body)
		}
		done <- err
	}()
	// It may have come as far as its spawn, whose answer breaks off all the same:
	// before the spawn is made or after, since nobody waits for the one with the
	// other. The build is over once it holds its sources no more.
	select {
	case <-begun:
	case <-time.After(bounded):
		t.Fatal("no place was made")
	}
	waitFor(t, "the end of the build", func() bool {
		select {
		case sp := <-a.k.spawns:
			waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
			sp.events <- released()
		default:
		}
		return a.s.o.Bodies.Held() == 0
	})
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("its answer ended whole")
		}
	case <-time.After(bounded):
		t.Fatal("its answer did not end")
	}
	if taken, held := a.s.slots.taken(), a.s.o.Count.Held(); taken != 0 || held != 0 {
		t.Fatalf("%d slots are taken and the count holds %d once it is over", taken, held)
	}
}

// Nobody being able to say of a home for as long as the keeper's word is good
// for ends that home's build alone, and not a moment before.
func TestABuildOfAHomeNobodyCanSayOfForTooLongEndsAlone(t *testing.T) {
	a, b, ahead := twoHomes(t)
	ca, spA := a.running("ath_a", time.Minute)
	cb, spB := b.running("ath_a", time.Minute)
	spA.events <- attached()
	spB.events <- attached()
	a.k.set(func() { a.k.mute[a.home] = true })
	asked := a.k.timesKeyed(a.home)
	waitFor(t, "the keeper asked again after A", func() bool { return a.k.timesKeyed(a.home) > asked+2 })
	spA.events <- stderr("still\n")
	if got := ca.line(); got != progressText(t, "output", "still") || len(spA.releasedWith()) != 0 {
		t.Fatalf("while nobody said of its home for a moment A's build answered %s, released with %v", got, spA.releasedWith())
	}
	// B is asked after again at once, so that time that passes for A is none of
	// B's: its last word is always of now.
	asked = a.k.timesKeyed(b.home)
	ahead.Add(int64(homekeys.GoodFor / 2))
	waitFor(t, "the keeper's word of B", func() bool { return a.k.timesKeyed(b.home) > asked+2 })
	ahead.Add(int64(homekeys.GoodFor/2 + time.Second))
	waitFor(t, "the release", func() bool { return len(spA.releasedWith()) > 0 })
	ca.brokenOff()
	spA.events <- released()
	b.finishes(cb, spB)
	a.slotsHeld(0)
}

// A line under way to a client that does not read ends with the build's home,
// its connection closed, though the build's deadline is far and nothing of it is
// read meanwhile.
func TestAWriteUnderWayEndsWithTheBuildsHome(t *testing.T) {
	over := make(chan struct{})
	a := startService(t, func(o *ServiceOptions) { o.Keys.Every = 5 * time.Millisecond }, func(h http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { defer close(over); h.ServeHTTP(w, r) })
	})
	c, sp := a.running("ath_a", 10*time.Minute)
	sp.events <- attached()
	data, full := outputOf(t, 512*frame.MaxPayload), false // more than the sockets hold
	for !full {
		select {
		case sp.events <- stdout(data[:frame.MaxPayload]):
			data = data[frame.MaxPayload:]
		case <-time.After(300 * time.Millisecond): // sleep-ok: the run takes no more once its client's sockets are full
			full = true
		}
	}
	a.k.set(func() { delete(a.k.homes, a.home) })
	waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
	select {
	case <-over:
	case <-time.After(bounded):
		t.Fatal("the write under way went on")
	}
	c.brokenOff()
	sp.events <- released()
	a.slotsHeld(0)
}

// poolHeader is the header of home's request to the pool route, under the pool
// key made of the key it is known by.
func poolHeader(t *testing.T, home string, key macenvelope.Key, body []byte) string {
	t.Helper()
	e := macenvelope.Envelope{Prefix: builderprotocol.Label + "/pool", Kind: "pool",
		Fields: []macenvelope.Field{{Name: "home", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}}}
	h, err := e.Header(locuspool.HeldPoolKey(builderprotocol.Service, key), macenvelope.Message{"home": home, "ts": uint64(time.Now().UnixMilli())}, body)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

// The pool route is of the home its header names, under that home's pool key.
func TestTheReportIsOfTheHomeThatAsks(t *testing.T) {
	a, b, _ := twoHomes(t)
	asked := make(chan protocol.Request, 2)
	a.k.set(func() {
		a.k.ask = func(req protocol.Request) (any, error) {
			asked <- req
			return protocol.NewReported(req.ID, protocol.Report{Boot: strings.Repeat("a", 32), Wall: "given"}), nil
		}
	})
	body := []byte(`{"v":2,"after":7}`)
	for _, r := range []*serviceRig{a, b} {
		if status, answer := post(t, r.addr, locuspool.Route, body, poolHeader(t, r.home, r.key, body)); status != http.StatusOK {
			t.Fatalf("%s's report was answered %d %s", r.home, status, answer)
		}
		if req := <-asked; req.HomeID != r.home || req.Type != protocol.TypeReport {
			t.Errorf("for %s the keeper was asked %+v", r.home, req)
		}
	}
	if status, answer := post(t, a.addr, locuspool.Route, body, poolHeader(t, b.home, a.key, body)); status != 401 {
		t.Errorf("B's report under A's key was answered %d %s", status, answer)
	}
}
