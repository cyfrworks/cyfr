// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"context"
	"errors"
	"fmt"
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// quietSays is a guest at rest in what its VM boots with: 1,500 MiB, 1,250
// of them available, 50 of files.
var quietSays = vm.GuestMemory{Told: true, Total: 1500 * mib, Available: 1250 * mib, Free: 1200 * mib, Caches: 50 * mib}

// quietMost is the most its balloon is asked for, by balloonRoom, in steps.
const quietMost = 576

// asks is what f was asked for of its balloon and its plugged memory since
// from.
func (f *fakeVM) asks(from int) []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string{}, f.did[from:]...)
}

func (f *fakeVM) set(change func(f *fakeVM)) {
	f.mu.Lock()
	defer f.mu.Unlock()
	change(f)
}

// resting is ath_a's VM with one session whose program waits, past its start's
// time and charged what its group reads, with all it was asked so far
// forgotten, and the role's end of the session's streams.
func (k *vmKeeper) resting(t *testing.T, athanor string) (*fakeVM, net.Conn) {
	t.Helper()
	k.disk(t, athanor, folderOf(athanor))
	_, conn := k.session(t, "s-"+nameOf(athanor), athanor, folderOf(athanor), nil)
	t.Cleanup(func() { _ = conn.Close() })
	vms := k.guest.booted()
	f := vms[len(vms)-1]
	f.set(func(f *fakeVM) { f.says = quietSays })
	k.settled(t, 900*mib)
	k.rests("p-s-"+nameOf(athanor), true)
	f.set(func(f *fakeVM) { f.did = nil })
	return f, conn
}

// second is a second of the keeper's with its VMs' balloons looked at: each
// of looked, which are quiet, has been, and what came of the look before done.
func (k *vmKeeper) second(t *testing.T, looked ...*fakeVM) {
	t.Helper()
	before := make([]int, len(looked))
	for i, f := range looked {
		f.set(func(f *fakeVM) { before[i] = f.looks })
	}
	moveClock(t, time.Second)
	k.s.admitTick()
	for i, f := range looked {
		vmEventually(t, "a look at the balloon", func() bool {
			now := 0
			f.set(func(f *fakeVM) { now = f.looks })
			return now > before[i]
		})
	}
	k.idle(t, looked...)
}

// idle waits until what looks after each of vms waits for its next wake.
func (k *vmKeeper) idle(t *testing.T, vms ...*fakeVM) {
	t.Helper()
	for range vms {
		vmEventually(t, "the wakes to be taken", func() bool {
			k.s.mu.Lock()
			defer k.s.mu.Unlock()
			for _, m := range k.s.vms {
				if len(m.tend) > 0 {
					return false
				}
			}
			return true
		})
	}
}

// inflated has f's VM quiet and its balloon at the most it is asked for.
func (k *vmKeeper) inflated(t *testing.T, f *fakeVM) {
	t.Helper()
	moveClock(t, admission.QuietAfter)
	k.s.admitTick()
	for f.holds64() < quietMost {
		k.second(t, f)
	}
	k.second(t, f) // which finds it so
}

func (f *fakeVM) holds64() (mib uint64) {
	f.set(func(f *fakeVM) { mib = f.balloon.HeldBytes >> 20 })
	return mib
}

// A VM whose programs have waited for 15 s has what is plugged beyond its
// rest's taken back first, and then its balloon filled 64 MiB at a time,
// each once the last is there, to a margin its guest keeps; none of it before
// that time, and none of it said to be free before its group's reading.
func TestAQuietVMGivesMemoryBackAStepAtATimeToItsMargin(t *testing.T) {
	k := newVMKeeper(t)
	f, _ := k.resting(t, "ath_a")
	moveClock(t, admission.QuietAfter-time.Second)
	k.s.admitTick()
	k.idle(t, f)
	if did := f.asks(0); len(did) != 0 || f.shown() < shownMiB {
		t.Fatalf("a second before it is quiet the VM was asked for %q", did)
	}
	for range 3 + 2*quietMost/balloonStepMiB {
		k.second(t, f)
	}
	want := []string{"plug 0"}
	for mib := balloonStepMiB; mib <= quietMost; mib += balloonStepMiB {
		want = append(want, fmt.Sprintf("balloon %d", mib))
	}
	if did := f.asks(0); !slices.Equal(did, want) {
		t.Fatalf("the quiet VM was asked for %q, want %q", did, want)
	}
	if got := k.usedNow(); got != 900*mib {
		t.Fatalf("with %d MiB in its balloon the VM is charged %d, want its group's reading, 900", quietMost, got/mib)
	}
	f.set(func(f *fakeVM) { f.used = 400 * mib })
	k.s.read()()
	if got := k.usedNow(); got != 400*mib {
		t.Fatalf("its group read at 400 MiB, the VM is charged %d", got/mib)
	}
}

// gateVMReading lets a test hold one reading after the VM samples it.
func gateVMReading(t *testing.T, k *vmKeeper) func() func() {
	t.Helper()
	var armed atomic.Bool
	sampled, release := make(chan struct{}), make(chan struct{})
	boot := k.s.bootVM
	k.s.bootVM = func(b vmBoot) (guestVM, error) {
		v, err := boot(b)
		return slowVM{v, func() {
			if armed.CompareAndSwap(true, false) {
				close(sampled)
				<-release
			}
		}}, err
	}
	return func() func() {
		armed.Store(true)
		wait := k.s.read()
		finish := sync.OnceFunc(func() { close(release); wait() })
		t.Cleanup(finish)
		select {
		case <-sampled:
		case <-time.After(10 * time.Second):
			t.Fatal("the VM's memory was not sampled")
		}
		return finish
	}
}

func TestAVMReadingThatCrossesAWakeKeepsTheLoanCharged(t *testing.T) {
	k := newVMKeeper(t)
	k.s.ledger = admission.New(1400*mib, false)
	hold := gateVMReading(t, k)
	f, _ := k.resting(t, "ath_a")
	f.set(func(f *fakeVM) { f.used = 1000 * mib })
	k.s.read()()
	k.inflated(t, f)
	f.set(func(f *fakeVM) { f.used = 450 * mib })
	deliver := hold()
	m := k.machineOfAthanor("ath_a")
	if !k.s.awaitWhole(m, nil) {
		t.Fatal("the VM did not have its memory back")
	}
	deliver()
	k.checkRefillBlocksStart(t, m)
}

func TestAVMReadingThatCrossesInflationKeepsTheEarlierLoanCharged(t *testing.T) {
	k := newVMKeeper(t)
	k.s.ledger = admission.New(1400*mib, false)
	hold := gateVMReading(t, k)
	f, _ := k.resting(t, "ath_a")
	f.set(func(f *fakeVM) { f.used, f.lazy = 1000*mib, true })
	k.s.read()()
	moveClock(t, admission.QuietAfter)
	step := func(target int) {
		ask := fmt.Sprintf("balloon %d", target)
		for range 8 {
			if slices.Contains(f.asks(0), ask) {
				return
			}
			k.second(t, f)
		}
		if !slices.Contains(f.asks(0), ask) {
			t.Fatalf("the VM was asked for %q, want %q", f.asks(0), ask)
		}
	}
	step(64)
	f.set(func(f *fakeVM) {
		f.holdNow()
		f.used = 962 * mib
	})
	deliver := hold()
	step(128)
	f.set(func(f *fakeVM) {
		f.holdNow()
		f.lazy = false
	})
	deliver()
	m := k.machineOfAthanor("ath_a")
	if !k.s.awaitWhole(m, nil) {
		t.Fatal("the VM did not have its memory back")
	}
	k.checkRefillBlocksStart(t, m)
}

func (k *vmKeeper) checkRefillBlocksStart(t *testing.T, m *machine) {
	t.Helper()
	moveClock(t, admission.AllowanceFor+time.Second)
	used := k.usedNow()

	k.s.mu.Lock()
	// Probe admission without leaving a keeper request for teardown to service.
	start := &admission.Entry{Role: "backends", Kind: "program", Athanor: "ath_a", Subject: "mcp_2", Machine: m.entry}
	at := now()
	ev := k.s.ledger.Place(start, at)
	k.s.ledger.Drop(start, at)
	k.s.mu.Unlock()
	if used != 1026*mib || len(ev.Admitted)+len(ev.Refused) != 0 {
		t.Fatalf("after refill expiry the VM is charged %d MiB, want 1026 and the start waiting for room; got %+v", used/mib, ev)
	}
}

func TestAVMReadingThatCrossesInflationCreditsOnlyTheEarlierLoan(t *testing.T) {
	k := newVMKeeper(t)
	hold := gateVMReading(t, k)
	k.resting(t, "ath_a")
	deliver := hold()
	m := k.machineOfAthanor("ath_a")
	k.s.mu.Lock()
	k.s.ledger.Lend(m.entry, 64*mib)
	k.s.mu.Unlock()
	deliver()

	k.s.mu.Lock()
	k.s.ledger.Stir(m.entry, now())
	k.s.ledger.Restored(m.entry, now())
	k.s.mu.Unlock()
	moveClock(t, admission.AllowanceFor+time.Second)
	if got := k.usedNow(); got != 900*mib {
		t.Fatalf("after refill expiry the VM is charged %d MiB, want 900", got/mib)
	}
}

// A balloon that has not got what it was asked for is asked for no more.
func TestABalloonIsNotAskedAheadOfWhatItHolds(t *testing.T) {
	k := newVMKeeper(t)
	f, _ := k.resting(t, "ath_a")
	f.set(func(f *fakeVM) { f.lazy = true })
	moveClock(t, admission.QuietAfter)
	for range 5 {
		k.second(t, f)
	}
	if did := f.asks(0); !slices.Equal(did, []string{"plug 0", "balloon 64"}) {
		t.Fatalf("a balloon that holds nothing yet was asked for %q", did)
	}
	f.set((*fakeVM).holdNow)
	k.second(t, f)
	k.second(t, f)
	vmEventually(t, "the next step", func() bool { return slices.Contains(f.asks(0), "balloon 128") })
}

// Whatever brings work to a quiet VM waits until its balloon is empty and its
// memory plugged again, its room reserved before the first is asked for.
func TestWorkReachesAQuietVMOnceItIsWhole(t *testing.T) {
	for _, c := range []struct {
		name string
		work func(k *vmKeeper, conn net.Conn)
		// is says of a line the guest read that it is that work.
		is func(req map[string]any) bool
	}{
		{"a line to its program", func(k *vmKeeper, conn net.Conn) {
			k.rests("p-s-ath_a", false)
			_, _ = conn.Write([]byte("work"))
		}, nil},
		{"a line to a program that waits on", func(k *vmKeeper, conn net.Conn) { _, _ = conn.Write([]byte("work")) }, nil},
		{"a second session", func(k *vmKeeper, _ net.Conn) {
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-2", Kind: "program", Athanor: "ath_a", Subject: "mcp_2"})
			k.s.handleSpawn(k.c, k.spawnReq("2", "p-2", "vlt_ath_a1", nil))
		}, func(req map[string]any) bool { return req["type"] == protocol.TypePlace }},
		{"a folder's retirement", func(k *vmKeeper, _ net.Conn) {
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeRetire, ID: "r", Home: "vlt_ath_a2", Athanor: "ath_a"})
		}, func(req map[string]any) bool { return req["type"] == protocol.TypeHomeRetire }},
		{"a folder's measure", func(k *vmKeeper, _ net.Conn) {
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMeasure, ID: "h", Home: "vlt_ath_a1", Athanor: "ath_a"})
		}, func(req map[string]any) bool { return req["type"] == protocol.TypeHomeMake }},
	} {
		t.Run(c.name, func(t *testing.T) {
			idleFor(t, time.Hour)
			k := newVMKeeper(t)
			k.guest.input = make(chan []byte, 8)
			f, conn := k.resting(t, "ath_a")
			k.disk(t, "ath_a", "vlt_ath_a1", "vlt_ath_a2")
			k.inflated(t, f)
			f.set(func(f *fakeVM) { f.used = 300 * mib })
			k.s.read()()
			reached := make(chan string, 8)
			state := func() string {
				return fmt.Sprintf("%d MiB in its balloon, %d shown", f.holds64(), f.shown())
			}
			k.guest.mu.Lock()
			k.guest.answer = func(_ *fakeVM, req map[string]any) ([]any, bool) {
				if c.is != nil && c.is(req) {
					reached <- state()
				}
				return nil, false
			}
			k.guest.mu.Unlock()
			go func() {
				for range k.guest.input {
					reached <- state()
				}
			}()
			charged := make(chan uint64, 8)
			f.set(func(f *fakeVM) {
				f.lazy, f.did = true, nil
				f.onInflate = func(int) { charged <- k.usedNow() }
			})
			go c.work(k, conn)
			vmEventually(t, "its balloon asked to be empty", func() bool { return len(f.asks(0)) > 0 })
			if got := <-charged; got < (300+quietMost)*mib {
				t.Fatalf("its balloon is asked back with the VM charged %d MiB, want what it may take again reserved: %d", got/mib, 300+quietMost)
			}
			select {
			case got := <-reached:
				t.Fatalf("the work reached the VM with %s", got)
			case <-time.After(100 * time.Millisecond): // nothing tells that it does not come
			}
			if did := f.asks(0); !slices.Equal(did, []string{"balloon 0"}) {
				t.Fatalf("before its balloon was empty the VM was asked for %q", did)
			}
			f.set(func(f *fakeVM) { f.lazy = false; f.holdNow() })
			select {
			case got := <-reached:
				if want := fmt.Sprintf("0 MiB in its balloon, %d shown", f.shown()); got != want || f.shown() < shownMiB {
					t.Fatalf("the work reached the VM with %s", got)
				}
			case <-time.After(20 * time.Second):
				t.Fatal("the work never reached the VM")
			}
		})
	}
}

// A guest whose word stands still past admission.StaleAfter gives nothing
// more and has all it gave back; one whose word was never seen to change is
// never asked.
func TestAGuestWhoseWordIsStaleHasItsMemoryBack(t *testing.T) {
	k := newVMKeeper(t)
	f, _ := k.resting(t, "ath_a")
	moveClock(t, admission.QuietAfter)
	for range 6 {
		k.second(t, f)
	}
	held := f.holds64()
	if held == 0 {
		t.Fatal("the balloon was asked for nothing, so the case proves nothing")
	}
	f.set(func(f *fakeVM) { f.mute, f.did = true, nil })
	for range int(admission.StaleAfter / time.Second) {
		k.second(t, f)
	}
	vmEventually(t, "its memory back", func() bool { return f.holds64() == 0 && f.shown() >= shownMiB })
	did := f.asks(0)
	if i := slices.Index(did, "balloon 0"); i < 0 || i >= int(admission.StaleAfter/time.Second) {
		t.Fatalf("a guest whose word stands still was asked for %q", did)
	}
	f.set(func(f *fakeVM) { f.did = nil })
	moveClock(t, admission.QuietAfter)
	for range 5 {
		k.second(t, f)
	}
	if did := f.asks(0); !slices.Equal(did, []string{"plug 0"}) {
		t.Fatalf("quiet again, its word still the same, it was asked for %q", did)
	}
}

// A guest short of memory has all it gave back at once, and is left alone
// until it is quiet anew.
func TestAGuestShortOfMemoryHasItsMemoryBack(t *testing.T) {
	for _, c := range []struct {
		name  string
		short func(f *fakeVM)
	}{
		{"little is available", func(f *fakeVM) { f.says.Available = 150 * mib }},
		{"its kernel ended a process", func(f *fakeVM) { f.says.OOMKills++ }},
		{"its kernel took pages of the balloon", func(f *fakeVM) { f.balloon.HeldBytes -= mib }},
	} {
		t.Run(c.name, func(t *testing.T) {
			k := newVMKeeper(t)
			f, _ := k.resting(t, "ath_a")
			k.inflated(t, f)
			f.set(func(f *fakeVM) { f.did = nil; c.short(f) })
			k.second(t, f)
			vmEventually(t, "its memory back", func() bool { return f.holds64() == 0 && f.shown() >= shownMiB })
			f.set(func(f *fakeVM) { f.did, f.says = nil, quietSays })
			for range 5 {
				moveClock(t, time.Second)
				k.s.admitTick()
				k.idle(t, f)
			}
			if did := f.asks(0); len(did) != 0 {
				t.Fatalf("just after, it was asked for %q", did)
			}
		})
	}
}

// Where work has waited for room, the longest at rest of the quiet VMs gives
// more at once, and the next once that one has given all it may.
func TestUnderPressureTheLongestAtRestGivesMost(t *testing.T) {
	idleFor(t, time.Hour)
	k := newVMKeeper(t)
	k.s.ledger = admission.New(4096*mib, false)
	old, _ := k.resting(t, "ath_a")
	moveClock(t, 2*time.Second)
	young, _ := k.resting(t, "ath_b")
	moveClock(t, admission.QuietAfter)
	a, b := k.machineOfAthanor("ath_a"), k.machineOfAthanor("ath_b")
	steps := func() [2]int {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		return [2]int{k.s.stepsOf(a), k.s.stepsOf(b)}
	}
	if got := steps(); got != [2]int{1, 1} {
		t.Fatalf("in a pool with room the two give %v steps", got)
	}
	// Three builds, of which two have room, are asked of the ledger alone, so
	// that no VM is told to give way.
	k.s.mu.Lock()
	for i := range 3 {
		k.s.ledger.Place(&admission.Entry{Role: "builds", Kind: "build", Athanor: "ath_c", Ref: placeRef{c: k.c, id: fmt.Sprint("p-", i)}}, now())
	}
	k.s.mu.Unlock()
	moveClock(t, admission.PressedAfter)
	if got := steps(); got != [2]int{pressedSteps, 1} {
		t.Fatalf("under pressure the longest at rest and the next give %v steps", got)
	}
	for old.holds64() == 0 || young.holds64() == 0 {
		k.second(t, old, young)
	}
	first := func(f *fakeVM) string {
		did := f.asks(0)
		return did[slices.IndexFunc(did, func(ask string) bool { return strings.HasPrefix(ask, "balloon") })]
	}
	if first(old) != fmt.Sprint("balloon ", pressedSteps*balloonStepMiB) || first(young) != fmt.Sprint("balloon ", balloonStepMiB) {
		t.Fatalf("the longest at rest was first asked for %q, the next for %q", first(old), first(young))
	}
	k.s.mu.Lock()
	a.drained, b.drained = true, false
	k.s.mu.Unlock()
	if got := steps(); got[1] != pressedSteps {
		t.Fatalf("with the longest at rest drained, the next gives %d steps", got[1])
	}
}

// A guest whose balloon does not empty in time, or that does not take what is
// plugged, is in no known state: nothing is sent there, and its VM ends.
func TestAVMThatIsNotWholeInTimeEnds(t *testing.T) {
	for _, c := range []struct {
		name string
		does func(f *fakeVM)
	}{
		{"its balloon holds on", func(f *fakeVM) { f.lazy = true }},
		{"its balloon holds a page", func(f *fakeVM) { f.keeps = 4096 }},
		{"its VMM does not answer of its balloon", func(f *fakeVM) { f.apiErr = errors.New("no answer") }},
		{"its VMM does not answer of what is plugged", func(f *fakeVM) { f.plugErr = errors.New("no answer") }},
		{"its VMM repeatedly times out", func(f *fakeVM) { f.apiErr = context.DeadlineExceeded }},
		{"it plugs a part", func(f *fakeVM) { f.plugsTo = 1024 }},
	} {
		t.Run(c.name, func(t *testing.T) {
			saved := wholeWait
			wholeWait = 200 * time.Millisecond
			k := newVMKeeper(t)
			t.Cleanup(func() { wholeWait = saved })
			k.guest.input = make(chan []byte, 8)
			f, conn := k.resting(t, "ath_a")
			k.inflated(t, f)
			f.set(c.does)
			go func() { _, _ = conn.Write([]byte("work")) }()
			k.expect(t, "released")
			if !f.ended() || len(k.guest.input) != 0 {
				t.Fatalf("the VM ended: %t, and was sent %d lines", f.ended(), len(k.guest.input))
			}
		})
	}
}

func TestUnconfirmedPlugRequestsStillCountTowardSnapshotMemory(t *testing.T) {
	f := &fakeVM{g: &fakeGuest{}}
	m := tended{vm: f, plugged: 128}
	f.on = func(string) error { return context.DeadlineExceeded }
	for _, requested := range []int{512, 256} {
		if err := m.plug(t.Context(), requested); !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("plugging %d MiB: %v", requested, err)
		}
	}
	if m.plugged != 512 {
		t.Fatalf("the unconfirmed requests account for %d MiB, want 512", m.plugged)
	}
	f.on = nil
	if err := m.plug(t.Context(), 256); err != nil || m.plugged != 256 || m.plugUnconfirmed {
		t.Fatalf("confirmed request accounts for %d MiB, unconfirmed %t: %v", m.plugged, m.plugUnconfirmed, err)
	}
}

// What a balloon may still be asked for is what its guest has free beyond what
// its programs go on unslowed with and a margin, never what its files or its
// kernel's caches hold, never more than leaves a VM and a session what they are
// allowed, and read from no number past what the guest says it has.
func TestABalloonsRoom(t *testing.T) {
	g := func(total, available, free, caches uint64) vm.GuestMemory {
		return vm.GuestMemory{Told: true, Total: total * mib, Available: available * mib, Free: free * mib, Caches: caches * mib}
	}
	for _, c := range []struct {
		name            string
		g               vm.GuestMemory
		leaving, target int
		more            int
		short           bool
	}{
		{"a guest at rest", g(1500, 1250, 1200, 50), 0, 0, 576, false},
		{"part of it given", g(1500, 930, 880, 50), 0, 320, 256, false},
		{"all of it given", g(1500, 674, 624, 50), 0, 576, 0, false},
		{"memory about to be unplugged is not there", g(4000, 3750, 3700, 50), 2500, 0, 576, false},
		{"its files are its programs'", g(1500, 1250, 1250, 550), 0, 0, 64, false},
		{"its kernel's caches are not free", g(1500, 1250, 700, 50), 0, 0, 64, false},
		{"what a VM and a session are allowed", g(900, 900, 900, 0), 0, 0, 128, false},
		{"just short", g(1500, 430, 430, 0), 0, 0, 0, false},
		{"short", g(1500, 429, 429, 0), 0, 0, 0, true},
		{"short sooner, the larger it is", g(8192, 639, 639, 0), 0, 0, 0, true},
		{"numbers past its total", g(1500, 1<<40, 1<<40, 0), 0, 0, 768, false},
		{"numbers past any guest", vm.GuestMemory{Told: true, Total: 1<<64 - 1, Available: 1<<64 - 1, Free: 1<<64 - 1, Caches: 1<<64 - 1}, 0, 0, 0, true},
		{"nothing", vm.GuestMemory{Told: true}, 0, 0, 0, true},
	} {
		if more, short := balloonRoom(c.g, c.leaving, c.target); more != c.more || short != c.short {
			t.Fatalf("%s: %d MiB more, short %t; want %d, %t", c.name, more, short, c.more, c.short)
		}
	}
	if shortMiB+spareMiB+int(vm.GuestFree(724*mib)>>20) < guestStartMiB {
		t.Fatal("a full balloon leaves less than a session's start and a step of growth")
	}
}

// guestStartMiB is what a session's start is allowed and growth leaves, beside
// what a guest keeps of its own.
const guestStartMiB = 384 + 64 + 64

// A guest that grows under a full balloon has its memory back before its first
// process would slow its programs, which asks its host for nothing while they
// hold less than the VM may; and one that has just what a full balloon leaves,
// less what free memory falls by for a moment, is not short.
func TestAGuestIsShortBeforeItsProgramsAreSlowed(t *testing.T) {
	for _, total := range []int{1500, 3000, 6000, 12000} {
		at := func(balloon, free int) vm.GuestMemory {
			return vm.GuestMemory{Told: true, Total: uint64(total) * mib, Available: uint64(free) * mib, Free: uint64(free) * mib}
		}
		free, target := total-200, 0
		for {
			more, short := balloonRoom(at(target, free), 0, target)
			if short {
				t.Fatalf("a guest of %d MiB is short as its balloon fills, at %d", total, target)
			}
			if more == 0 {
				break
			}
			free, target = free-balloonStepMiB, target+balloonStepMiB
		}
		if target == 0 {
			t.Fatalf("a guest of %d MiB gives nothing, so the case proves nothing", total)
		}
		if _, short := balloonRoom(at(target, free-128), 0, target); short {
			t.Fatalf("a guest of %d MiB is short while it reports pages", total)
		}
		// What the guest's first process slows its programs by (memory.step).
		slowed := func(free int) bool {
			has := uint64(total-target) * mib
			return has-uint64(free)*mib+vm.GuestAlarmBytes > vm.GuestPlugged(has)
		}
		for ; !slowed(free); free-- {
			if _, short := balloonRoom(at(target, free), 0, target); short {
				break
			}
		}
		if slowed(free - balloonStepMiB/2) {
			t.Fatalf("a guest of %d MiB with %d in its balloon slows its programs at %d MiB free, before it is short", total, target, free)
		}
	}
}

// Such a guest has it all back, though what its programs hold is within what
// its VM may and it asks for nothing.
func TestAGuestThatGrowsUnderItsBalloonHasItsMemoryBack(t *testing.T) {
	k := newVMKeeper(t)
	f, _ := k.resting(t, "ath_a")
	k.inflated(t, f)
	for grown := 0; f.holds64() > 0; grown += 32 {
		if grown > 256 {
			t.Fatalf("grown by %d MiB it has %d in its balloon", grown, f.holds64())
		}
		f.set(func(f *fakeVM) { f.says.Available -= 32 * mib; f.says.Free -= 32 * mib })
		k.second(t, f)
		vmEventually(t, "the look to be done", func() bool { return !k.returning("ath_a") })
	}
	if did := f.asks(0); !slices.Contains(did, "balloon 0") {
		t.Fatalf("it was asked for %q", did)
	}
}

// returning says that athanor's VM is stirred and has not everything back.
func (k *vmKeeper) returning(athanor string) bool {
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	m := k.s.vms[athanor]
	return m.whole != nil && k.s.ledger.Phase(m.entry, now()) == admission.Active
}

// A guest's word of its memory is good for one step: until it says something
// since its balloon holds what it was asked, or since what was unplugged is
// gone, nothing more is asked of it, however pressed the pool.
func TestOneWordOfAGuestIsGoodForOneStep(t *testing.T) {
	k := newVMKeeper(t)
	k.s.ledger = admission.New(4096*mib, false)
	f, _ := k.resting(t, "ath_a")
	moveClock(t, admission.QuietAfter-admission.PressedAfter)
	k.s.mu.Lock()
	for i := range 5 {
		k.s.ledger.Place(&admission.Entry{Role: "builds", Kind: "build", Athanor: "ath_c", Ref: placeRef{c: k.c, id: fmt.Sprint("p-", i)}}, now())
	}
	k.s.mu.Unlock()
	moveClock(t, admission.PressedAfter)
	for f.holds64() == 0 {
		k.second(t, f)
	}
	first := f.holds64()
	if first != pressedSteps*balloonStepMiB {
		t.Fatalf("pressed, the first step is %d MiB", first)
	}
	// Its balloon is full at once, and its word the one before.
	f.set(func(f *fakeVM) { f.mute = true })
	for range int(admission.StaleAfter/time.Second) - 1 {
		k.second(t, f)
		if got := f.holds64(); got != first {
			t.Fatalf("by one word its balloon went on to %d MiB", got)
		}
	}
	f.set(func(f *fakeVM) { f.mute = false })
	k.second(t, f)
	k.second(t, f)
	vmEventually(t, "the next step, by a new word", func() bool { return f.holds64() > first })
}

// What a guest said while more was plugged is no word of what it has once
// that is gone.
func TestAWordFromBeforeAnUnplugIsNotTaken(t *testing.T) {
	k := newVMKeeper(t)
	f, _ := k.resting(t, "ath_a")
	// 2,496 MiB more, all free, and slow to go.
	f.set(func(f *fakeVM) {
		f.says.Total += 2496 * mib
		f.says.Available += 2496 * mib
		f.says.Free += 2496 * mib
		f.plugsTo = f.plugged
		f.keepsPlugged = f.plugged
	})
	// One look, whether by the wake below or by one still on its way as the
	// clock moves: another comes only with the next second.
	moveClock(t, admission.QuietAfter)
	k.s.admitTick()
	vmEventually(t, "a look at the balloon", func() bool {
		looks := 0
		f.set(func(f *fakeVM) { looks = f.looks })
		return looks > 0
	})
	k.idle(t, f)
	f.set(func(f *fakeVM) { f.says.Free -= 2000 * mib; f.says.Available -= 2000 * mib; f.keepsPlugged = 0 })
	k.second(t, f)
	f.set(func(f *fakeVM) { f.mute = true })
	k.second(t, f)
	if got := f.asks(0); !slices.Equal(got, []string{"plug 0"}) {
		t.Fatalf("by a word older than its unplugging it was asked for %q", got)
	}
}

// Work that comes to a quiet VM while a start of the same person's waits for
// room goes on once the VM is whole, the start waiting or refused since;
// whether its balloon holds anything or only less is plugged.
func TestWorkIsNotHeldUpByAStartThatWaits(t *testing.T) {
	for _, balloon := range []bool{false, true} {
		for _, refused := range []bool{false, true} {
			t.Run(fmt.Sprintf("balloon %t, refused %t", balloon, refused), func(t *testing.T) {
				idleFor(t, time.Hour)
				k := newVMKeeper(t)
				k.guest.input = make(chan []byte, 8)
				k.s.ledger = admission.New(1200*mib, false)
				f, conn := k.resting(t, "ath_a")
				if balloon {
					k.inflated(t, f)
				} else {
					f.set(func(f *fakeVM) { f.mute = true })
					moveClock(t, admission.QuietAfter)
					k.second(t, f)
				}
				if f.shown() >= shownMiB || balloon != (f.holds64() > 0) {
					t.Fatalf("the VM shows %d MiB and holds %d in its balloon", f.shown(), f.holds64())
				}
				k.s.read()()
				k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-2", Kind: "program", Athanor: "ath_a", Subject: "mcp_2"})
				k.idle(t, f)
				if f.shown() >= shownMiB {
					t.Fatal("the VM was given its memory for a start with no room")
				}
				if refused {
					// The balloon is held up past the start's wait.
					f.set(func(f *fakeVM) { f.keepsPlugged, f.plugsTo = 0, 1 })
				}
				if _, err := conn.Write([]byte("work")); err != nil {
					t.Fatal(err)
				}
				if refused {
					vmEventually(t, "the VM to be asked whole", func() bool { return k.returning("ath_a") })
					moveClock(t, admission.RoomWait)
					k.s.admitTick()
					f.set(func(f *fakeVM) { f.plugsTo = 0 })
				}
				select {
				case <-k.guest.input:
				case <-time.After(20 * time.Second):
					t.Fatal("the work never reached the VM")
				}
				if f.shown() < shownMiB || f.holds64() != 0 {
					t.Fatalf("the work reached a VM that shows %d MiB and holds %d in its balloon", f.shown(), f.holds64())
				}
			})
		}
	}
}

// While a start waits for room, the balloon of its VM is watched as before: a
// guest that is short, or whose word stands still, has its memory back, and the
// start waits on; one that is well keeps its balloon as it is.
func TestABalloonIsWatchedWhileAStartWaits(t *testing.T) {
	for _, c := range []struct {
		name string
		ails func(f *fakeVM)
		back bool
	}{
		{"a guest that is well", func(*fakeVM) {}, false},
		{"a guest short of memory", func(f *fakeVM) { f.says.Available, f.says.Free = 150*mib, 150*mib }, true},
		{"a guest whose word stands still", func(f *fakeVM) { f.mute = true }, true},
		{"a guest whose kernel ended a process", func(f *fakeVM) { f.says.OOMKills++ }, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			idleFor(t, time.Hour)
			k := newVMKeeper(t)
			k.s.ledger = admission.New(1200*mib, false)
			f, _ := k.resting(t, "ath_a")
			k.inflated(t, f)
			k.s.read()()
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-2", Kind: "program", Athanor: "ath_a", Subject: "mcp_2"})
			k.idle(t, f)
			m := k.machineOfAthanor("ath_a")
			phase := func() admission.Phase {
				k.s.mu.Lock()
				defer k.s.mu.Unlock()
				return k.s.ledger.Phase(m.entry, now())
			}
			if got := phase(); got != admission.Awaited {
				t.Fatalf("while its start waits the VM is in phase %d", got)
			}
			f.set(func(f *fakeVM) { f.did = nil; c.ails(f) })
			for range int(admission.StaleAfter/time.Second) + 1 {
				if phase() == admission.Awaited {
					k.second(t, f)
				}
			}
			if c.back {
				vmEventually(t, "its memory back", func() bool { return f.holds64() == 0 && f.shown() >= shownMiB })
			} else if did := f.asks(0); len(did) != 0 || f.holds64() != quietMost {
				t.Fatalf("a guest that is well was asked for %q", did)
			}
			k.s.mu.Lock()
			waits, admitted := k.c.places["p-2"] != nil, k.c.places["p-2"] != nil && k.c.places["p-2"].entry.Admitted()
			k.s.mu.Unlock()
			if !waits || admitted {
				t.Fatalf("the start waits %t, admitted %t", waits, admitted)
			}
		})
	}
}

// A VM found whole only once its time is over ends all the same: what waited is
// not sent there.
func TestAVMThatIsWholeTooLateEnds(t *testing.T) {
	saved := wholeWait
	wholeWait = 200 * time.Millisecond
	k := newVMKeeper(t)
	t.Cleanup(func() { wholeWait = saved })
	k.guest.input = make(chan []byte, 8)
	f, conn := k.resting(t, "ath_a")
	k.inflated(t, f)
	late := false
	f.onPlugged = func() {
		if f.holds64() == 0 {
			late = true
			time.Sleep(wholeWait + 50*time.Millisecond) // sleep-ok: an answer that comes after the bound
		}
	}
	go func() { _, _ = conn.Write([]byte("work")) }()
	k.expect(t, "released")
	if !late || !f.ended() || len(k.guest.input) != 0 {
		t.Fatalf("answered late %t, the VM ended %t, and was sent %d lines", late, f.ended(), len(k.guest.input))
	}
}

// A VM that boots with all it may have has nothing to unplug, and gives back
// by its balloon as any.
func TestASmallVMGivesBackByItsBalloon(t *testing.T) {
	k := newVMKeeper(t)
	k.s.rest = 1600 * mib
	f, _ := k.resting(t, "ath_a")
	if f.boot.BootMiB != f.boot.MemoryMiB {
		t.Fatalf("a VM of %d MiB boots with %d", f.boot.MemoryMiB, f.boot.BootMiB)
	}
	k.inflated(t, f)
	if did := f.asks(0); slices.ContainsFunc(did, func(ask string) bool { return strings.HasPrefix(ask, "plug") }) {
		t.Fatalf("with nothing to plug it was asked for %q", did)
	}
}
