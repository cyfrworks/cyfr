// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"errors"
	"net"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// mine and theirs are the people of two homes, who have the same id there.
const (
	mine   = aHome + "/ath_a"
	theirs = otherHome + "/ath_a"
)

// homedSleepKeeper is a sleepKeeper that runs for the home of mine, which has its
// file in the folder it answers.
func homedSleepKeeper(t *testing.T) (*sleepKeeper, locushomes.Folder) {
	t.Helper()
	k := newSleepKeeper(t, encrypted)
	folder := runsForHomes(t, k.s, k.c.role)
	knows(t, folder, aHome, "a")
	return k, folder
}

// unknowns are the ways the secret a VM was made under is known no more.
var unknowns = map[string]func(t *testing.T, folder locushomes.Folder){
	"taken away": func(t *testing.T, folder locushomes.Folder) {
		t.Helper()
		if err := os.Remove(homeFile(folder, aHome)); err != nil {
			t.Fatal(err)
		}
	},
	"another secret": func(t *testing.T, folder locushomes.Folder) {
		t.Helper()
		knows(t, folder, aHome, "b")
	},
}

// forgotten waits until nothing of the person's VM is left: none of theirs
// stands, no VMM but the first count was started, and neither the volume nor the
// disk's record has a checkpoint to resume.
func (k *sleepKeeper) forgotten(t *testing.T, count int) {
	t.Helper()
	vmEventually(t, "the VM's release", func() bool { return k.machineOfAthanor(mine) == nil })
	if files := k.onVolume(t); len(files) != 0 {
		t.Errorf("the volume holds %q", files)
	}
	if _, resumable := k.record(t, mine); resumable {
		t.Error("its disk's record says that its checkpoint may be resumed")
	}
	if n := len(k.guest.booted()); n != count {
		t.Errorf("%d VMMs were started, want %d", n, count)
	}
}

// boots holds the next VMM that is started until it is let go on, and answers
// what waits for that and lets it.
func (k *sleepKeeper) boots(t *testing.T) (booted func() (goOn func())) {
	t.Helper()
	boot, starts, held := k.s.bootVM, make(chan struct{}), make(chan struct{})
	var next sync.Once
	k.s.bootVM = func(b vmBoot) (guestVM, error) {
		next.Do(func() {
			close(starts)
			<-held
		})
		return boot(b)
	}
	return func() func() {
		t.Helper()
		select {
		case <-starts:
		case <-time.After(20 * time.Second):
			t.Fatal("no VMM was started")
		}
		return func() { close(held) }
	}
}

// A VM asleep ends with the secret of the home it was made under, and nothing
// resumes it.
func TestAVMAsleepEndsWithItsHomesSecret(t *testing.T) {
	for how, change := range unknowns {
		t.Run(how, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			k.waits(t, mine)
			k.sleeps(t, mine)
			k.s.endUnknown()
			if !k.asleep(mine) {
				t.Fatal("it sleeps no more though its home is known")
			}
			change(t, folder)
			k.s.endUnknown()
			k.expect(t, "exited")
			k.expect(t, "released")
			k.forgotten(t, 1)
		})
	}
}

// Under another secret of its home a person's next session has a VM of its own:
// it neither wakes nor joins the one made under the last.
func TestASessionUnderAnotherSecretJoinsNoVMOfTheLast(t *testing.T) {
	for _, asleep := range []bool{true, false} {
		t.Run(map[bool]string{true: "asleep", false: "running"}[asleep], func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			k.waits(t, mine)
			if asleep {
				k.sleeps(t, mine)
			}
			knows(t, folder, aHome, "b")
			last := k.machineOfAthanor(mine)
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-new", Kind: "program", Athanor: mine, Subject: "mcp_n"})
			vmEventually(t, "the last VM's release", func() bool {
				select {
				case <-last.done:
					return true
				default:
					return false
				}
			})
			for {
				if m := k.next(t); m["type"] == "placed" && m["id"] == "p-new" {
					break
				}
			}
			k.s.handleSpawn(k.c, k.spawnReq("new", "p-new", "vlt_ath_a1", nil))
			k.expect(t, "spawned")
			vms := k.guest.booted()
			if len(vms) != 2 || vms[1].boot.Resume != "" || k.machineOfAthanor(mine) == last {
				t.Fatalf("%d VMMs were started, and the session's is the last one's", len(vms))
			}
			k.s.endUnknown()
			if m := k.machineOfAthanor(mine); m == nil || k.ending(m) {
				t.Error("the VM of the secret that is known ends")
			}
		})
	}
}

// A place made under the last secret in which nothing was started holds up no VM
// of the next: there is none of its own to wait for.
func TestAPlaceNothingWasStartedInHoldsUpNoVMOfTheNextSecret(t *testing.T) {
	k, folder := homedSleepKeeper(t)
	k.disk(t, mine, "vlt_a1")
	k.formatted(t, mine, 'a')
	k.place(t, "p-held", mine)
	last := k.machineOfAthanor(mine)
	knows(t, folder, aHome, "b")
	began := time.Now()
	k.session(t, "1", mine, "vlt_a1", nil)
	if k.machineOfAthanor(mine) == last || time.Since(began) > 5*time.Second {
		t.Errorf("it started after %s", time.Since(began))
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDrop, Place: "p-held"})
	select {
	case <-last.done:
	default:
		t.Error("the VM that never booted is not let go")
	}
	k.s.endUnknown()
	if m := k.machineOfAthanor(mine); m == nil || k.ending(m) {
		t.Error("the VM of the secret that is known ends")
	}
}

// A VM on its way to sleep as its home is known no more is gone at once, though
// its VMM is not done with writing it.
func TestAVMThatIsSavedEndsWithItsHomesSecret(t *testing.T) {
	for how, change := range unknowns {
		t.Run(how, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			f, _ := k.waits(t, mine)
			writes, killed := make(chan struct{}), make(chan bool, 1)
			f.set(func(f *fakeVM) {
				f.on = func(what string) error {
					if what == "snapshot" {
						close(writes)
						select {
						case <-f.done:
							killed <- true
						case <-time.After(5 * time.Second):
							killed <- false
						}
					}
					return nil
				}
			})
			moveClock(t, admission.SleepAfter)
			k.s.admitTick()
			<-writes
			change(t, folder)
			k.s.endUnknown()
			if !<-killed {
				t.Error("its VMM writes on")
			}
			k.forgotten(t, 1)
			if steps := f.steps(); slices.Contains(steps, "go") || strings.Contains(k.log.String(), "a person's VM sleeps") {
				t.Errorf("it went on, or slept: %q", steps)
			}
		})
	}
}

// A VM that wakes as its home is known no more ends before any program of it
// goes on.
func TestAVMThatWakesEndsWithItsHomesSecret(t *testing.T) {
	for how, change := range unknowns {
		t.Run(how, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			_, conn := k.waits(t, mine)
			k.sleeps(t, mine)
			booted := k.boots(t)
			if _, err := conn.Write([]byte("work\n")); err != nil {
				t.Fatal(err)
			}
			goOn := booted()
			change(t, folder)
			k.s.endUnknown()
			goOn()
			k.forgotten(t, 2)
			if steps := k.guest.booted()[1].steps(); slices.Contains(steps, "go") {
				t.Errorf("it went on: %q", steps)
			}
		})
	}
}

// A VM that runs as its home is known no more has its sessions released, with no
// grace, and is then asked to end, so that its person's disk is whole: neither a
// place that is still held in it nor a role that reads nothing keeps it.
func TestAVMThatRunsEndsInOrderWithItsHomesSecret(t *testing.T) {
	for how, change := range unknowns {
		t.Run(how, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			f, _ := k.waits(t, mine)
			k.place(t, "p-held", mine)
			var graces []any
			k.guest.mu.Lock()
			k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
				if req["type"] == protocol.TypeRelease {
					graces = append(graces, req["grace_ms"])
				}
				return nil, false
			}
			k.guest.mu.Unlock()
			asked := make(chan bool, 1)
			f.set(func(f *fakeVM) {
				f.onEnd = func() { asked <- slices.Contains(k.guest.requests(), protocol.TypeRelease) }
			})
			change(t, folder)
			k.s.endUnknown()
			select {
			case released := <-asked:
				if !released {
					t.Error("it was asked to end with its session in it")
				}
			case <-time.After(2 * time.Second):
				t.Fatal("it was not asked to end")
			}
			k.forgotten(t, 1)
			if how := f.HowEnded(); how != vm.EndAcknowledged {
				t.Errorf("it ended %s", how)
			}
			if len(graces) != 1 || graces[0] != float64(0) {
				t.Errorf("its guest was asked to release with a grace of %v", graces)
			}
		})
	}
}

// A VM that boots as its home is known no more runs nothing, and a folder's
// operation of a home that is not known has none.
func TestNoVMIsMadeForAHomeThatIsKnownNoMore(t *testing.T) {
	k, folder := homedSleepKeeper(t)
	k.disk(t, mine, "vlt_ath_a1")
	k.formatted(t, mine, 'a')
	k.place(t, "p-1", mine)
	booted := k.boots(t)
	go k.s.handleSpawn(k.c, k.spawnReq("1", "p-1", "vlt_ath_a1", nil))
	goOn := booted()
	knows(t, folder, aHome, "b")
	k.s.endUnknown()
	goOn()
	if m := k.expect(t, "error"); m["id"] != "1" || m["code"] != protocol.CodeUnavailable {
		t.Errorf("the start answered %v", m)
	}
	k.forgotten(t, 1)
	if err := os.Remove(homeFile(folder, aHome)); err != nil {
		t.Fatal(err)
	}
	if m := k.homeOp(t, protocol.TypeHomeRetire, "r", mine, "vlt_ath_a1"); m["code"] != protocol.CodeUnknownHome {
		t.Errorf("the retirement answered %v", m)
	}
	if n := len(k.guest.booted()); n != 1 {
		t.Errorf("%d VMMs were started", n)
	}
}

// A place made before its home became unknown is good for nothing from that
// moment on, whenever the homes are looked at next: no spawn is made in it, and
// no VM boots or goes on for one.
func TestAPlaceIsGoodForAsLongAsItsHomeIsKnown(t *testing.T) {
	for _, vm := range []string{"unbooted", "running"} {
		for how, change := range unknowns {
			t.Run(vm+", "+how, func(t *testing.T) {
				k, folder := homedSleepKeeper(t)
				vms := 0
				if vm == "unbooted" {
					k.disk(t, mine, "vlt_ath_a1")
					k.formatted(t, mine, 'a')
				} else {
					vms = 1
					k.waits(t, mine)
				}
				k.place(t, "p-new", mine)
				change(t, folder)
				k.s.handleSpawn(k.c, k.spawnReq("new", "p-new", "vlt_ath_a1", nil))
				if m := k.errorOf(t, "new"); m["code"] != protocol.CodeUnknownHome {
					t.Errorf("the spawn answered %v", m)
				}
				if vms > 0 {
					k.forgotten(t, vms)
				} else if n := len(k.guest.booted()); n != 0 {
					t.Errorf("%d VMMs were started", n)
				}
			})
		}
	}
}

// slept is mine's VM with a session in it, asleep where that is asked, and the
// session's streams.
func (k *sleepKeeper) slept(t *testing.T, asleep bool) net.Conn {
	t.Helper()
	_, conn := k.waits(t, mine)
	if asleep {
		k.sleeps(t, mine)
	}
	return conn
}

// errorOf is the keeper's refusal of the request id, whatever it says before.
func (k *vmKeeper) errorOf(t *testing.T, id string) map[string]any {
	t.Helper()
	for range 32 {
		if m := k.next(t); m["type"] == "error" && m["id"] == id {
			return m
		}
	}
	t.Fatalf("%s is not refused", id)
	return nil
}

// Work that comes to a VM asleep whose home is known no more wakes nothing,
// whenever the homes are looked at next.
func TestWorkWakesNoVMOfAHomeThatIsKnownNoMore(t *testing.T) {
	for how, change := range unknowns {
		t.Run(how, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			conn := k.slept(t, true)
			change(t, folder)
			if _, err := conn.Write([]byte("work\n")); err != nil {
				t.Fatal(err)
			}
			k.forgotten(t, 1)
		})
	}
}

// onStep has do run once as a VM's waking passes step.
func (k *sleepKeeper) onStep(step string, do func()) (done <-chan struct{}) {
	ran, once := make(chan struct{}), sync.Once{}
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	k.s.onStep = func(at string) {
		if at == step {
			once.Do(func() { do(); close(ran) })
		}
	}
	return ran
}

// A VM whose end begins once it was let have what it takes to wake, and before
// it does, is its end's from there: however far that is, no VMM is started of
// what it has on the volume.
func TestAVMWhoseEndBeganAsItWokeIsNotResumed(t *testing.T) {
	k, folder := homedSleepKeeper(t)
	f, conn := k.waits(t, mine)
	k.sleeps(t, mine)
	last := k.machineOfAthanor(mine)
	ran := k.onStep("wakes", func() {
		knows(t, folder, aHome, "b")
		// Its end asks its last VMM what that left, and stands there.
		f.mu.Lock()
		k.s.endUnknown()
		<-last.gone
	})
	if _, err := conn.Write([]byte("work\n")); err != nil {
		t.Fatal(err)
	}
	<-ran
	vmEventually(t, "what the waking came to", func() bool {
		return strings.Contains(k.log.String(), "its checkpoint is not resumed") || len(k.guest.booted()) > 1
	})
	f.mu.Unlock()
	k.forgotten(t, 1)
}

// Nothing of a VM goes on once its end has begun, however late its VMM is
// killed: neither its processors, nor the programs its guest holds.
func TestNothingOfAVMGoesOnOnceItsEndBegan(t *testing.T) {
	for _, at := range []string{"woken", "rest tell"} {
		t.Run(at, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			conn := k.slept(t, true)
			killed := make(chan struct{})
			ends := func() {
				knows(t, folder, aHome, "b")
				k.s.endUnknown()
				// Its kill comes long after.
				time.AfterFunc(300*time.Millisecond, func() { close(killed) })
			}
			boot, never := k.s.bootVM, "go"
			if at != "woken" {
				never = "rest go again"
			}
			k.s.bootVM = func(b vmBoot) (guestVM, error) {
				g, err := boot(b)
				if f, is := g.(*fakeVM); is {
					var once sync.Once
					f.set(func(f *fakeVM) {
						f.killGate = killed
						f.on = func(what string) error {
							if what == at {
								once.Do(ends)
							}
							return nil
						}
					})
				}
				return g, err
			}
			k.onStep(at, ends)
			if _, err := conn.Write([]byte("work\n")); err != nil {
				t.Fatal(err)
			}
			k.forgotten(t, 2)
			if steps := k.guest.booted()[1].steps(); slices.Contains(steps, never) {
				t.Errorf("it went on: %q", steps)
			}
		})
	}
}

// agree waits until the guest and the keeper carried the same of each stream: the
// stand-in counts what it wrote after the keeper may have read it.
func (k *sleepKeeper) agree(t *testing.T, f *fakeVM) {
	t.Helper()
	m := k.machineOfAthanor(mine)
	vmEventually(t, "the streams' two sides", func() bool {
		r := &rester{}
		k.s.mu.Lock()
		r.streams = map[string]*vm.Conn{"": m.link.ctl.Conn()}
		for _, sp := range m.sessions {
			r.streams[sp.token] = sp.stream
		}
		k.s.mu.Unlock()
		var guest []vm.Stream
		f.mu.Lock()
		for token, c := range f.streams {
			guest = append(guest, vm.Stream{Token: token, In: c.in.Load(), Out: c.out.Load()})
		}
		f.mu.Unlock()
		return r.agrees(guest) == nil
	})
}

// A VM whose home becomes unknown as it goes to sleep does not go on where its
// sleep is called off, however far that had come and however late its VMM is
// killed: neither its processors, nor the programs its guest holds. One whose
// disk was synced beneath them is killed, and one whose sleep is called off
// before that ends in order.
func TestAVMThatGoesToSleepDoesNotGoOnOnceItsHomeIsUnknown(t *testing.T) {
	for _, c := range []struct {
		name, at string
		// unsynced is what its guest refuses with there, and underWay says that a
		// byte of it is still on its way to the keeper: its disk is not synced then.
		unsynced error
		underWay bool
	}{
		{name: "rest hold", at: "rest hold"},
		{name: "rest hold with a byte under way", at: "rest hold", underWay: true},
		{name: "rest streams", at: "rest streams", unsynced: errors.New("they do not agree")},
		{name: "rest stand", at: "rest stand"},
		{name: "snapshot", at: "snapshot"},
	} {
		for how, change := range unknowns {
			t.Run(c.name+", "+how, func(t *testing.T) {
				k, folder := homedSleepKeeper(t)
				f, _ := k.waits(t, mine)
				synced := c.unsynced == nil && !c.underWay
				var once sync.Once
				f.set(func(f *fakeVM) {
					f.killGate = make(chan struct{})
					if synced {
						// Its kill waits for no end that it was asked for.
						f.onEnd = func() { <-f.done }
					}
					f.on = func(what string) error {
						if what == c.at {
							once.Do(func() {
								k.agree(t, f)
								if c.underWay {
									f.mu.Lock()
									f.streams[""].out.Add(1)
									f.mu.Unlock()
								}
								change(t, folder)
								k.s.endUnknown()
								time.AfterFunc(300*time.Millisecond, func() { close(f.killGate) })
							})
							return c.unsynced
						}
						return nil
					}
				})
				moveClock(t, admission.SleepAfter)
				k.s.admitTick()
				k.forgotten(t, 1)
				for _, step := range f.steps() {
					if step == "go" || strings.HasPrefix(step, "rest go") {
						t.Errorf("it went on: %q", f.steps())
						break
					}
				}
				if stood := slices.Contains(f.steps(), "rest stand"); stood != synced {
					t.Errorf("its disk was synced: %t, by %q", stood, f.steps())
				}
				if how := f.HowEnded(); (how == vm.EndAcknowledged) == synced {
					t.Errorf("it ended %s", how)
				}
				if strings.Contains(k.log.String(), "a person's VM sleeps") {
					t.Error("it slept")
				}
			})
		}
	}
}

// A guest that says of no session that it is released, and does not end as it is
// asked to, is killed: nothing of it is left within 5 seconds of its home's
// credential, the time until the next look at that among them.
func TestAGuestThatStallsEndsInTime(t *testing.T) {
	if within := homesEvery + unknownEndWait; within > 4500*time.Millisecond {
		t.Errorf("a guest may take until %s", within)
	}
	k, folder := homedSleepKeeper(t)
	f, _ := k.waits(t, mine)
	f.set(func(f *fakeVM) { f.silent = true })
	k.guest.mu.Lock()
	k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) { return nil, req["type"] == protocol.TypeRelease }
	k.guest.mu.Unlock()
	knows(t, folder, aHome, "b")
	began := time.Now()
	k.s.endUnknown()
	select {
	case <-f.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("its VMM still runs")
	}
	if took := time.Since(began); took > unknownEndWait+500*time.Millisecond {
		t.Errorf("it was killed after %s", took)
	}
	k.forgotten(t, 1)
}

// A start that is under way as its home becomes unknown is refused once it is
// done, and released once: its place is its own until then.
func TestAStartUnderWayAsItsHomeBecomesUnknownIsRefusedOnce(t *testing.T) {
	for how, change := range unknowns {
		t.Run(how, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			k.disk(t, mine, "vlt_ath_a1")
			k.formatted(t, mine, 'a')
			k.place(t, "p-1", mine)
			// The VM's own end is held, so that nothing but its place refuses it.
			held, once := make(chan struct{}), sync.Once{}
			k.guest.mu.Lock()
			k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
				if req["type"] == protocol.TypePlace {
					once.Do(func() {
						f.set(func(f *fakeVM) { f.onEnd = func() { <-held } })
						change(t, folder)
						k.s.endUnknown()
						for range 20 {
							time.Sleep(10 * time.Millisecond) // sleep-ok: nothing tells that its place is not freed
							k.s.mu.Lock()
							freed := k.c.places["p-1"] == nil
							k.s.mu.Unlock()
							if freed {
								t.Error("its place was freed under it")
								break
							}
						}
					})
				}
				return nil, false
			}
			k.guest.mu.Unlock()
			k.s.handleSpawn(k.c, k.spawnReq("1", "p-1", "vlt_ath_a1", nil))
			refused := k.errorOf(t, "1")
			if refused["code"] != protocol.CodeUnknownHome || refused["spawn_id"] == nil {
				t.Errorf("the start answered %v", refused)
			}
			if m := k.next(t); m["type"] != "released" || m["spawn_id"] != refused["spawn_id"] {
				t.Errorf("after its refusal the keeper said %v", m)
			}
			k.s.mu.Lock()
			if len(k.s.spawns) != 0 || len(k.c.places) != 0 {
				t.Errorf("%d spawns and %d places are left", len(k.s.spawns), len(k.c.places))
			}
			k.s.mu.Unlock()
			close(held)
			k.forgotten(t, 1)
		})
	}
}

// A start in a VM whose end has begun is refused as it is held, though its place
// is good: whatever ended the VM, its home is known still.
func TestAStartInAVMThatEndsIsRefused(t *testing.T) {
	k, _ := homedSleepKeeper(t)
	k.waits(t, mine)
	k.place(t, "p-1", mine)
	m := k.machineOfAthanor(mine)
	if got, _ := k.s.claimPlace(k.c, &protocol.Request{Place: "p-1"}); got != claimed {
		t.Fatal("its place is not claimed")
	}
	sp := &spawn{id: "spawn-1", client: k.c, machine: m}
	k.s.madeIn("p-1", sp)
	k.s.mu.Lock()
	k.s.endUnknownMachine(m)
	k.s.mu.Unlock()
	if code := k.s.hold(sp); code != protocol.CodeUnavailable {
		t.Errorf("it is held, or refused %q", code)
	}
}

// The measure of a folder boots, wakes and asks no VM of a home that is known no
// more.
func TestNoFolderIsMeasuredInAVMOfAHomeThatIsKnownNoMore(t *testing.T) {
	for _, vm := range []string{"unbooted", "running", "asleep"} {
		for how, change := range unknowns {
			t.Run(vm+", "+how, func(t *testing.T) {
				k, folder := homedSleepKeeper(t)
				vms := 0
				if vm == "unbooted" {
					k.disk(t, mine, "vlt_ath_a1")
					k.formatted(t, mine, 'a')
					k.place(t, "p-1", mine)
				} else {
					vms = 1
					k.slept(t, vm == "asleep")
				}
				change(t, folder)
				want := protocol.CodeUnavailable
				if how == "taken away" {
					want = protocol.CodeUnknownHome
				}
				k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMeasure, ID: "m", Home: "vlt_ath_a1", Athanor: mine})
				if m := k.errorOf(t, "m"); m["code"] != want {
					t.Errorf("the measure answered %v", m)
				}
				if vms > 0 {
					k.forgotten(t, vms)
				} else if n := len(k.guest.booted()); n != 0 {
					t.Errorf("%d VMMs were started", n)
				}
			})
		}
	}
}
