// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bytes"
	"crypto/hmac"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/vm"
)

// hostSide is one connection of the host's to a stream: its end here, and what
// the stream is given of it, a socket as the vsock's is.
func hostSide(t *testing.T) (host *os.File, inside *vsockConn) {
	t.Helper()
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	_ = unix.SetNonblock(fds[0], true)
	host = os.NewFile(uintptr(fds[0]), "host")
	t.Cleanup(func() { _ = host.Close() })
	return host, &vsockConn{fd: fds[1]}
}

// joinedOne is a stream of token "tok" under way between the host's end and the
// spawn's, and what closes once it is over.
func joinedOne(t *testing.T) (ss *streams, host *os.File, spawn *net.UnixConn, over chan struct{}) {
	t.Helper()
	ss = &streams{}
	host, inside := hostSide(t)
	spawn, spawnInside := socketPair(t)
	over = make(chan struct{})
	go func() { ss.carry("tok", inside, spawnInside); close(over) }()
	guestEventually(t, "the stream to be joined", func() bool { n := 0; ss.each(func(*stream) { n++ }); return n == 1 })
	return ss, host, spawn, over
}

func guestEventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); !cond(); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("%s did not come within 10 s", what)
		}
	}
}

func ask(t *testing.T, ss *streams, q vm.RestAsk) vm.RestAnswer {
	t.Helper()
	a := ss.answer(q)
	if a.Refused != "" {
		t.Fatalf("%s: %s", q.Ask, a.Refused)
	}
	return a
}

func isOver(over chan struct{}, within time.Duration) bool {
	select {
	case <-over:
		return true
	case <-time.After(within):
		return false
	}
}

// Outside a rest the host's connection's end is the stream's, as ever; held
// alone it is too, since nothing says yet that it comes for a saving.
func TestAStreamEndsWithTheHostsConnectionUnlessItStands(t *testing.T) {
	for _, asks := range [][]string{nil, {vm.AskHold}, {vm.AskHold, vm.AskStand, vm.AskGo}} {
		ss, host, spawn, over := joinedOne(t)
		for _, q := range asks {
			ask(t, ss, vm.RestAsk{Ask: q})
		}
		_ = host.Close()
		if _, err := io.ReadAll(spawn); err != nil {
			t.Fatal(err)
		}
		_ = spawn.Close()
		if !isOver(over, 5*time.Second) {
			t.Fatalf("after %q the stream outlives the host's connection", asks)
		}
	}
	ss, host, spawn, over := joinedOne(t)
	ask(t, ss, vm.RestAsk{Ask: vm.AskHold})
	ask(t, ss, vm.RestAsk{Ask: vm.AskStand})
	_ = host.Close()
	if isOver(over, 100*time.Millisecond) || closed(t, spawn) {
		t.Fatal("standing, the stream ended with the host's connection")
	}
}

// Whatever a spawn and the host say to each other goes on through a saving
// byte for byte: nothing is lost, said twice or out of its order, whenever it
// comes, over as many rests as there are.
func TestAStreamGoesOnThroughASavingByteForByte(t *testing.T) {
	ss, host, spawn, _ := joinedOne(t)
	const each = 300 << 10
	said := func(seed byte) []byte {
		b := make([]byte, 4*each)
		for i := range b {
			b[i] = byte(i/251) ^ byte(i) ^ seed
		}
		return b
	}
	up, down := said(1), said(2)
	// The spawn writes all it has, as fast as it is taken, and reads all it is
	// sent.
	go func() { _, _ = spawn.Write(up) }()
	heard := make(chan []byte, 1)
	go func() {
		b := make([]byte, len(down))
		_, _ = io.ReadFull(spawn, b)
		heard <- b
	}()
	var got []byte
	read := func(n int) {
		t.Helper()
		b := make([]byte, n)
		_ = host.SetReadDeadline(time.Now().Add(10 * time.Second))
		k, err := io.ReadFull(host, b)
		if err != nil {
			t.Fatalf("after %d bytes of the spawn's: %v", len(got)+k, err)
		}
		got = append(got, b...)
	}
	sent := 0
	for rest := range 3 {
		n := each - 1000*rest
		if _, err := host.Write(down[sent : sent+n]); err != nil {
			t.Fatal(err)
		}
		sent += n
		read(100 << 10)
		// The host reads on while the stream is held: a write under way needs it.
		held := make(chan vm.RestAnswer, 1)
		go func() { held <- ss.answer(vm.RestAsk{Ask: vm.AskHold}) }()
		var here, there vm.Stream
		here.In = uint64(n) // since the connection was made
		base := len(got)
		if rest == 0 {
			base = 0
		} else {
			base = len(got) - 100<<10
		}
		done := false
		guestEventually(t, "the two sides to agree", func() bool {
			_ = host.SetReadDeadline(time.Now().Add(20 * time.Millisecond))
			b := make([]byte, 64<<10)
			k, _ := host.Read(b)
			got = append(got, b[:k]...)
			select {
			case a := <-held:
				if a.Refused != "" {
					t.Fatal(a.Refused)
				}
				done = true
			default:
			}
			if !done {
				return false
			}
			there = ask(t, ss, vm.RestAsk{Ask: vm.AskStreams}).Streams[0]
			return there.In == here.In && there.Out == uint64(len(got)-base)
		})
		ask(t, ss, vm.RestAsk{Ask: vm.AskStand})
		_ = host.Close()
		if a := ss.answer(vm.RestAsk{Ask: vm.AskStreams}); a.Streams[0].Token != "tok" {
			t.Fatalf("the stream is gone: %+v", a)
		}
		next, inside := hostSide(t)
		if ss.again("other", inside) {
			t.Fatal("a connection of another token was taken")
		}
		if !ss.again("tok", inside) {
			t.Fatal("the host's next connection was not taken")
		}
		ask(t, ss, vm.RestAsk{Ask: vm.AskGo, Again: true})
		host = next
	}
	if _, err := host.Write(down[sent:]); err != nil {
		t.Fatal(err)
	}
	read(len(up) - len(got))
	if !bytes.Equal(got, up) {
		t.Fatal("what the spawn said reached the host otherwise")
	}
	if !bytes.Equal(<-heard, down) {
		t.Fatal("what the host said reached the spawn otherwise")
	}
}

// Going on where every connection ended, a stream whose connection was not made
// again is refused, and nothing goes on; a connection comes to no stream that
// does not stand.
func TestAStreamNotMadeAgainHoldsTheRest(t *testing.T) {
	saved := againWait
	againWait = 50 * time.Millisecond
	t.Cleanup(func() { againWait = saved })
	ss, _, spawn, _ := joinedOne(t)
	_, stray := hostSide(t)
	if ss.again("tok", stray) {
		t.Fatal("a second connection was taken for a stream that does not stand")
	}
	ask(t, ss, vm.RestAsk{Ask: vm.AskHold})
	ask(t, ss, vm.RestAsk{Ask: vm.AskStand})
	if a := ss.answer(vm.RestAsk{Ask: vm.AskGo, Again: true}); !strings.Contains(a.Refused, "1 of its connections") {
		t.Fatalf("it goes on: %q", a.Refused)
	}
	next, inside := hostSide(t)
	if !ss.again("tok", inside) {
		t.Fatal("it stands no more")
	}
	if _, err := spawn.Write([]byte("x")); err != nil {
		t.Fatal(err)
	}
	_ = next.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
	if n, _ := next.Read(make([]byte, 1)); n != 0 {
		t.Fatal("what a spawn says leaves before the machine goes on")
	}
	ask(t, ss, vm.RestAsk{Ask: vm.AskGo, Again: true})
	_ = next.SetReadDeadline(time.Now().Add(5 * time.Second))
	if n, err := next.Read(make([]byte, 1)); n != 1 {
		t.Fatal(err)
	}
}

// A host that takes nothing holds the hold up no longer than its bound.
func TestAHoldOfAHostThatTakesNothingIsRefused(t *testing.T) {
	saved := holdWait
	holdWait = 100 * time.Millisecond
	t.Cleanup(func() { holdWait = saved })
	ss, host, spawn, _ := joinedOne(t)
	go func() { _, _ = spawn.Write(make([]byte, 8<<20)) }()
	guestEventually(t, "a write under way", func() bool {
		full := false
		ss.each(func(s *stream) { s.mu.Lock(); full = s.writing; s.mu.Unlock() })
		return full
	})
	time.Sleep(50 * time.Millisecond) // sleep-ok: the socket fills, so the write waits
	if a := ss.answer(vm.RestAsk{Ask: vm.AskHold}); a.Refused == "" {
		t.Fatal("held, with a write under way")
	}
	ask(t, ss, vm.RestAsk{Ask: vm.AskGo})
	_ = host.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.ReadFull(host, make([]byte, 8<<20)); err != nil {
		t.Fatalf("let go, it does not go on: %v", err)
	}
}

// guestOf is a machine's rests with every seam a record of what was done, in
// order, failing where fails names it.
func guestOf(fails map[string]error) (*rests, *[]string) {
	var did []string
	note := func(what string) error {
		did = append(did, what)
		return fails[what]
	}
	m := newMemoryHost(nil)
	r := &rests{memory: m,
		relay: func(q vm.RestAsk) (vm.RestAnswer, error) {
			return vm.RestAnswer{Streams: []vm.Stream{{Token: "t", In: 1, Out: 2}}}, note("relay " + q.Ask)
		},
		freeze: func(on bool) error { return note(fmt.Sprint("programs ", on)) },
		still:  func(on bool) error { return note(fmt.Sprint("disk ", on)) },
		seed:   func(b []byte) ([]byte, error) { return bytes.Repeat([]byte{b[0]}, vm.SeedBytes), note("seed") },
		clock:  func(at time.Time) error { return note(fmt.Sprint("clock ", at.UnixNano())) },
		card:   func(n vm.Network) error { return note("card " + n.Inner.String()) },
	}
	return r, &did
}

var seedAsk = vm.RestAsk{Ask: vm.AskSeed, ID: "r1", Entropy: bytes.Repeat([]byte{9}, vm.SeedBytes), Now: 77, Inner: "10.213.0.6", Gateway: "10.213.0.5"}

// A machine is saved with its programs frozen first and its disk after, and one
// resumed is seeded, its clock and its card set, before its connections, its
// disk and, last, its programs go on.
func TestAResumedMachineIsSeededBeforeItsProgramsGoOn(t *testing.T) {
	r, did := guestOf(nil)
	for _, ask := range []string{vm.AskHold, vm.AskStreams, vm.AskStand} {
		if a := r.answer(vm.RestAsk{Ask: ask, ID: "r1"}); a.Refused != "" || a.Ask != ask || a.ID != "r1" {
			t.Fatalf("%s: %+v", ask, a)
		}
	}
	for _, q := range []vm.RestAsk{{Ask: vm.AskTell, ID: "r1"}, {Ask: vm.AskGo, ID: "r1", Again: true}} {
		if a := r.answer(q); !strings.Contains(a.Refused, "is seeded") {
			t.Fatalf("not seeded, it goes on at %s: %+v", q.Ask, a)
		}
	}
	a := r.answer(seedAsk)
	if a.Refused != "" || !hmac.Equal(a.Proof, vm.SeedProof(seedAsk.Entropy, "r1", a.Drawn)) {
		t.Fatalf("its seed: %+v", a)
	}
	if a := r.answer(seedAsk); a.Refused == "" {
		t.Fatal("it was seeded twice of one resume")
	}
	if a := r.answer(vm.RestAsk{Ask: vm.AskGo, ID: "r1", Again: true}); a.Refused == "" {
		t.Fatal("its keeper told nothing, its programs go on")
	}
	if a := r.answer(vm.RestAsk{Ask: vm.AskTell, ID: "r1"}); a.Refused != "" {
		t.Fatal(a.Refused)
	}
	r.memory.mu.Lock()
	r.memory.fresh = true
	r.memory.mu.Unlock()
	if a := r.answer(vm.RestAsk{Ask: vm.AskGo, ID: "r1", Again: true}); a.Refused != "" {
		t.Fatal(a.Refused)
	}
	want := []string{"programs true", "relay hold", "relay streams", "disk true", "relay stand", "seed", "clock 77", "card 10.213.0.6",
		"disk false", "relay tell", "relay go", "programs false"}
	if !slices.Equal(*did, want) {
		t.Fatalf("it did %q, want %q", *did, want)
	}
	if a := r.answer(vm.RestAsk{Ask: vm.AskHold, ID: "r2"}); a.Refused != "" {
		t.Fatalf("it does not rest a second time: %s", a.Refused)
	}
	if a := r.answer(vm.RestAsk{Ask: vm.AskStand, ID: "r1"}); a.Refused == "" {
		t.Fatal("it answers for a rest that is over")
	}
}

// A rest that cannot be had is taken back whole, so the programs go on; and one
// given up before the machine was saved needs no seed and no new connection.
func TestARestThatFailsIsTakenBack(t *testing.T) {
	no := errors.New("no")
	for _, c := range []struct {
		fails string
		asks  []string
		want  []string
	}{
		{"programs true", []string{vm.AskHold}, []string{"programs true", "relay go", "programs false"}},
		{"relay hold", []string{vm.AskHold}, []string{"programs true", "relay hold", "relay go", "programs false"}},
		{"disk true", []string{vm.AskHold, vm.AskStand, vm.AskGo}, []string{"programs true", "relay hold", "disk true", "relay go", "programs false"}},
		{"relay stand", []string{vm.AskHold, vm.AskStand, vm.AskGo},
			[]string{"programs true", "relay hold", "disk true", "relay stand", "disk false", "relay go", "programs false"}},
		{"", []string{vm.AskHold, vm.AskStand, vm.AskGo},
			[]string{"programs true", "relay hold", "disk true", "relay stand", "relay go", "disk false", "programs false"}},
	} {
		r, did := guestOf(map[string]error{c.fails: no})
		var refused []string
		for _, ask := range c.asks {
			if a := r.answer(vm.RestAsk{Ask: ask, ID: "r1"}); a.Refused != "" {
				refused = append(refused, ask)
			}
		}
		if !slices.Equal(*did, c.want) || len(refused) > 1 || (c.fails == "") != (len(refused) == 0) {
			t.Errorf("%q failing: it did %q, want %q, refusing %q", c.fails, *did, c.want, refused)
		}
	}
	r, _ := guestOf(map[string]error{"seed": no})
	for _, ask := range []string{vm.AskHold, vm.AskStand} {
		r.answer(vm.RestAsk{Ask: ask, ID: "r1"})
	}
	if a := r.answer(seedAsk); a.Refused == "" || len(a.Proof) != 0 {
		t.Fatalf("a generator that was not seeded is shown as one that was: %+v", a)
	}
	if a := r.answer(vm.RestAsk{Ask: vm.AskGo, ID: "r1", Again: true}); a.Refused == "" {
		t.Fatal("not seeded, its programs go on")
	}
}

// What a rest that fails cannot take back it still holds, and says so: the next
// ask that has everything go on takes it back, and only once all of it goes on
// does the guest know of no such rest.
func TestWhatARestCannotTakeBackIsHeldUntilItIs(t *testing.T) {
	no := errors.New("no")
	hold, stand := vm.AskHold, vm.AskStand
	for name, c := range map[string]struct {
		asks []string
		// fails are what fails until the asks are answered.
		fails map[string]error
		// left is what a first go that fails too leaves to the next.
		left []string
	}{
		"its disk, as it was to stand":     {[]string{hold, stand}, map[string]error{"relay stand": no, "disk false": no}, []string{"relay go", "disk false", "programs false"}},
		"its programs, as they were held":  {[]string{hold}, map[string]error{"relay hold": no, "programs false": no}, []string{"relay go", "programs false"}},
		"its relay, as its programs froze": {[]string{hold}, map[string]error{"programs true": no, "relay go": no}, []string{"relay go", "programs false"}},
	} {
		r, did := guestOf(c.fails)
		var last vm.RestAnswer
		for _, ask := range c.asks {
			last = r.answer(vm.RestAsk{Ask: ask, ID: "r1"})
		}
		if last.Refused == "" {
			t.Fatalf("%s: it was not refused", name)
		}
		for range 2 {
			if a := r.answer(vm.RestAsk{Ask: vm.AskGo, ID: "r1"}); a.Refused == "" || a.None {
				t.Fatalf("%s: failing again, it answers %+v", name, a)
			}
		}
		clear(c.fails)
		*did = nil
		if a := r.answer(vm.RestAsk{Ask: vm.AskGo, ID: "r1"}); a.Refused != "" {
			t.Fatalf("%s: it does not go on: %s", name, a.Refused)
		}
		if !slices.Equal(*did, c.left) {
			t.Errorf("%s: it did %q, want %q", name, *did, c.left)
		}
		if a := r.answer(vm.RestAsk{Ask: vm.AskGo, ID: "r1"}); !a.None {
			t.Errorf("%s: gone on, it still knows the rest: %+v", name, a)
		}
	}
}

// A stream the host has ended holds no one up while the others are held: what it
// had for the host goes nowhere, its spawn's own end closes, however much was
// waiting, and no connection is waited for or taken for it.
func TestAStreamTheHostEndedHoldsNoOneUp(t *testing.T) {
	ss := &streams{}
	control, controlInside := hostSide(t)
	_, keeper := socketPair(t)
	go ss.carry("", controlInside, keeper)
	_, inside := hostSide(t)
	spawn, spawnInside := socketPair(t)
	over := make(chan struct{})
	go func() { ss.carry("tok", inside, spawnInside); close(over) }()
	guestEventually(t, "both streams", func() bool { n := 0; ss.each(func(*stream) { n++ }); return n == 2 })
	ask(t, ss, vm.RestAsk{Ask: vm.AskHold})
	// As the spawn's relay: it writes all it has, far past any buffer, then ends.
	wrote := make(chan struct{})
	go func() { _, _ = spawn.Write(make([]byte, 8<<20)); _ = spawn.Close(); close(wrote) }()
	ask(t, ss, vm.RestAsk{Ask: vm.AskStand})
	select {
	case <-wrote:
		t.Fatal("held, the stream took it all, so the case proves nothing")
	case <-time.After(50 * time.Millisecond): // nothing tells that it waits
	}
	_ = control.Close()
	_, again := hostSide(t)
	if !ss.again("", again) {
		t.Fatal("its control connection was not made again")
	}
	ask(t, ss, vm.RestAsk{Ask: vm.AskTell, Over: []string{"tok", "", "none"}})
	select {
	case <-wrote:
	case <-time.After(10 * time.Second):
		t.Fatal("the spawn's relay is still held up")
	}
	if !isOver(over, 10*time.Second) {
		t.Fatal("the stream goes on")
	}
	if _, late := hostSide(t); ss.again("tok", late) {
		t.Fatal("it takes another connection")
	}
	ask(t, ss, vm.RestAsk{Ask: vm.AskGo, Again: true})
}

// What is no seed, or not of this rest, seeds nothing.
func TestWhatIsNoSeedIsRefused(t *testing.T) {
	for name, spoil := range map[string]func(q *vm.RestAsk){
		"another rest's":      func(q *vm.RestAsk) { q.ID = "r0" },
		"too little entropy":  func(q *vm.RestAsk) { q.Entropy = q.Entropy[:32] },
		"no time":             func(q *vm.RestAsk) { q.Now = 0 },
		"no address":          func(q *vm.RestAsk) { q.Inner = "x" },
		"an address of IPv6":  func(q *vm.RestAsk) { q.Gateway = "::1" },
		"no name of its rest": func(q *vm.RestAsk) { q.ID = "" },
	} {
		r, did := guestOf(nil)
		r.answer(vm.RestAsk{Ask: vm.AskHold, ID: "r1"})
		r.answer(vm.RestAsk{Ask: vm.AskStand, ID: "r1"})
		q := seedAsk
		spoil(&q)
		if a := r.answer(q); a.Refused == "" || slices.Contains(*did, "seed") {
			t.Errorf("%s: %+v, and it did %q", name, a, *did)
		}
	}
}

// The memory's connection ends the machine as ever, but where the machine
// stands: then the host's next is taken, and waited for before it goes on.
func TestTheMemorysConnectionIsMadeAgainWhileTheMachineStands(t *testing.T) {
	gone := errors.New("reset")
	next := make(chan io.ReadWriteCloser, 1)
	h := newMemoryHost(func() (io.ReadWriteCloser, error) { return <-next, nil })
	if _, err := h.again(gone); !errors.Is(err, gone) {
		t.Fatalf("its end is taken for %v", err)
	}
	h.stand()
	if err := h.awaitAgain(time.Now().Add(20 * time.Millisecond)); err == nil {
		t.Fatal("a connection not made again is not missed")
	}
	_, inside := hostSide(t)
	next <- inside
	if conn, err := h.again(gone); err != nil || conn != inside {
		t.Fatalf("%v, %v", conn, err)
	}
	if err := h.awaitAgain(time.Now()); err != nil {
		t.Fatal(err)
	}
	h.goOn()
	if _, err := h.again(gone); !errors.Is(err, gone) {
		t.Fatal("once it goes on, its end is not the machine's")
	}
}

// Programs are frozen once the kernel says so, and not before.
func TestAGroupIsFrozenOnceTheKernelSaysSo(t *testing.T) {
	dir := t.TempDir()
	events := func(s string) {
		if err := os.WriteFile(filepath.Join(dir, "cgroup.events"), []byte(s), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	events("populated 1\nfrozen 0\n")
	done := make(chan error, 1)
	go func() { done <- freezeGroup(dir, true) }()
	select {
	case err := <-done:
		t.Fatalf("frozen before the kernel said so: %v", err)
	case <-time.After(50 * time.Millisecond):
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "cgroup.freeze")); string(b) != "1" {
		t.Fatalf("the kernel was told %q", b)
	}
	events("populated 1\nfrozen 1\n")
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

// The guest's keeper speaks with the host again, over the control connection made
// in the last one's place, while the spawns' streams are still held.
func TestTheKeeperSpeaksBeforeTheProgramsGoOn(t *testing.T) {
	saved := againWait
	againWait = 50 * time.Millisecond
	t.Cleanup(func() { againWait = saved })
	ss := &streams{}
	ends := map[string]*net.UnixConn{}
	for _, token := range []string{"", "tok"} {
		_, inside := hostSide(t)
		local, localInside := socketPair(t)
		ends[token] = local
		go ss.carry(token, inside, localInside)
	}
	guestEventually(t, "both streams", func() bool { n := 0; ss.each(func(*stream) { n++ }); return n == 2 })
	ask(t, ss, vm.RestAsk{Ask: vm.AskHold})
	ask(t, ss, vm.RestAsk{Ask: vm.AskStand})
	if a := ss.answer(vm.RestAsk{Ask: vm.AskTell}); a.Refused == "" {
		t.Fatal("its keeper speaks over the connection that ended")
	}
	hosts := map[string]*os.File{}
	for token := range ends {
		host, inside := hostSide(t)
		if hosts[token] = host; !ss.again(token, inside) {
			t.Fatalf("%q was not made again", token)
		}
	}
	ask(t, ss, vm.RestAsk{Ask: vm.AskTell})
	hears := func(token string) bool {
		if _, err := ends[token].Write([]byte("x")); err != nil {
			t.Fatal(err)
		}
		_ = hosts[token].SetReadDeadline(time.Now().Add(100 * time.Millisecond))
		n, _ := hosts[token].Read(make([]byte, 1))
		return n == 1
	}
	if !hears("") || hears("tok") {
		t.Fatal("the host does not hear the keeper alone")
	}
	ask(t, ss, vm.RestAsk{Ask: vm.AskGo, Again: true})
	if !hears("tok") {
		t.Fatal("the spawn's stream does not go on")
	}
}

// The first process asks the relay it last handed its listeners to, over that
// one connection, and a relay's refusal, silence or absence is an error.
func TestTheFirstProcessAsksTheRelayThatRuns(t *testing.T) {
	l := &relayLink{}
	if _, err := l.ask(vm.RestAsk{Ask: vm.AskHold, ID: "r1"}); err == nil {
		t.Fatal("no relay answered")
	}
	old, oldInside := socketPair(t)
	l.set(oldInside)
	here, there := socketPair(t)
	l.set(here)
	if !closed(t, old) {
		t.Fatal("the last relay's connection stays open")
	}
	ss := &streams{}
	var over sync.WaitGroup
	over.Add(1)
	go func() { defer over.Done(); answerFirst(there, ss) }()
	for _, ask := range []string{vm.AskHold, vm.AskStreams, vm.AskStand, vm.AskGo} {
		if _, err := l.ask(vm.RestAsk{Ask: ask, ID: "r1"}); err != nil {
			t.Fatalf("%s: %v", ask, err)
		}
	}
	if _, err := l.ask(vm.RestAsk{Ask: vm.AskSeed, ID: "r1"}); err == nil {
		t.Fatal("the relay seeds the machine")
	}
	_ = here.Close()
	over.Wait()
	if _, err := l.ask(vm.RestAsk{Ask: vm.AskHold, ID: "r1"}); err == nil {
		t.Fatal("a relay that is gone answered")
	}
}
