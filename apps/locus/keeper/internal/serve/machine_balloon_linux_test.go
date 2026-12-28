// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"errors"
	"fmt"
	"net"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// quietSays is a guest at rest in what its VM boots with: 1,500 MiB, 1,250
// of them available, 50 of files.
var quietSays = vm.GuestMemory{Told: true, Total: 1500 * mib, Available: 1250 * mib, Free: 1200 * mib, Caches: 50 * mib}

// quietMost is the most its balloon is asked for, by balloonRoom: what is
// available less the guest's reserve, its files and growthMiB, in steps.
const quietMost = 640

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
	k.disk(t, athanor, "vlt_"+athanor+"1")
	_, conn := k.session(t, "s-"+athanor, athanor, "vlt_"+athanor+"1", nil)
	t.Cleanup(func() { _ = conn.Close() })
	vms := k.guest.booted()
	f := vms[len(vms)-1]
	f.set(func(f *fakeVM) { f.says = quietSays })
	k.settled(t, 900*mib)
	k.rests("p-s-"+athanor, true)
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
	for range 3 + quietMost/balloonStepMiB {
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
		{"a folder's reset", func(k *vmKeeper, _ net.Conn) {
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeReset, ID: "r", Home: "vlt_ath_a2", Athanor: "ath_a"})
		}, func(req map[string]any) bool { return req["type"] == protocol.TypeHomeReset }},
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
	for range 4 {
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

// A guest whose balloon does not empty in time is in no known state: nothing
// is sent there, and its VM ends.
func TestAVMWhoseBalloonDoesNotEmptyEnds(t *testing.T) {
	for _, c := range []struct {
		name string
		does func(f *fakeVM)
	}{
		{"it holds on", func(f *fakeVM) { f.lazy = true }},
		{"its VMM does not answer", func(f *fakeVM) { f.apiErr = errors.New("no answer") }},
	} {
		t.Run(c.name, func(t *testing.T) {
			saved := balloonWait
			balloonWait = 200 * time.Millisecond
			k := newVMKeeper(t)
			t.Cleanup(func() { balloonWait = saved })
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

// What a balloon may still be asked for is what its guest has available
// beyond its reserve, its files and growth, never more than leaves a VM and a
// session what they are allowed, and read from no number past what the guest
// says it has.
func TestABalloonsRoom(t *testing.T) {
	g := func(total, available, caches uint64) vm.GuestMemory {
		return vm.GuestMemory{Told: true, Total: total * mib, Available: available * mib, Caches: caches * mib}
	}
	for _, c := range []struct {
		name            string
		g               vm.GuestMemory
		leaving, target int
		more            int
		short           bool
	}{
		{"a guest at rest", g(1500, 1250, 50), 0, 0, 640, false},
		{"part of it given", g(1500, 1250-320, 50), 0, 320, 320, false},
		{"all of it given", g(1500, 1250-640, 50), 0, 640, 0, false},
		{"memory about to be unplugged is not there", g(4000, 3750, 50), 2500, 0, 640, false},
		{"its files are its programs'", g(1500, 1250, 650), 0, 0, 64, false},
		{"what a VM and a session are allowed", g(900, 900, 0), 0, 0, 128, false},
		{"near its reserve", g(1500, 64+50+63, 50), 0, 0, 0, true},
		{"at its last step of growth", g(1500, 64+50+64, 50), 0, 0, 0, false},
		{"numbers past its total", g(1500, 1<<40, 0), 0, 0, 768, false},
		{"numbers past any guest", vm.GuestMemory{Told: true, Total: 1<<64 - 1, Available: 1<<64 - 1, Caches: 1<<64 - 1}, 0, 0, 0, true},
	} {
		if more, short := balloonRoom(c.g, c.leaving, c.target); more != c.more || short != c.short {
			t.Fatalf("%s: %d MiB more, short %t; want %d, %t", c.name, more, short, c.more, c.short)
		}
	}
}
