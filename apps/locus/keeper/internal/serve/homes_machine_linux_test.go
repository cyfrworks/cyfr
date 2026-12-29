// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// homedSleepKeeper is a sleepKeeper whose one home has its file in a folder:
// the person's VMs of its programs role are of no home that is named.
func homedSleepKeeper(t *testing.T) (*sleepKeeper, locushomes.Folder) {
	t.Helper()
	k := newSleepKeeper(t, encrypted)
	folder := locushomes.Folder(t.TempDir())
	if err := os.Mkdir(filepath.Join(string(folder), "homes"), 0o700); err != nil {
		t.Fatal(err)
	}
	id, err := folder.Identity()
	if err != nil {
		t.Fatal(err)
	}
	knows(t, folder, aHome, "a")
	k.s.mu.Lock()
	k.s.cfg.Locus, k.s.locus, k.s.roles = folder, id, []*role{k.c.role}
	k.c.role.client = k.c
	k.s.mu.Unlock()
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
	vmEventually(t, "the VM's release", func() bool { return k.machineOfAthanor("ath_a") == nil })
	if files := k.onVolume(t); len(files) != 0 {
		t.Errorf("the volume holds %q", files)
	}
	if _, resumable := k.record(t, "ath_a"); resumable {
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
	k.s.bootVM = func(b vmBoot) (guestVM, error) {
		close(starts)
		<-held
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
			k.waits(t, "ath_a")
			k.sleeps(t, "ath_a")
			k.s.endUnknown()
			if !k.asleep("ath_a") {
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
			k.waits(t, "ath_a")
			if asleep {
				k.sleeps(t, "ath_a")
			}
			knows(t, folder, aHome, "b")
			last := k.machineOfAthanor("ath_a")
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-new", Kind: "program", Athanor: "ath_a", Subject: "mcp_n"})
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
			if len(vms) != 2 || vms[1].boot.Resume != "" || k.machineOfAthanor("ath_a") == last {
				t.Fatalf("%d VMMs were started, and the session's is the last one's", len(vms))
			}
			k.s.endUnknown()
			if m := k.machineOfAthanor("ath_a"); m == nil || k.ending(m) {
				t.Error("the VM of the secret that is known ends")
			}
		})
	}
}

// A place made under the last secret in which nothing was started holds up no VM
// of the next: there is none of its own to wait for.
func TestAPlaceNothingWasStartedInHoldsUpNoVMOfTheNextSecret(t *testing.T) {
	k, folder := homedSleepKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.formatted(t, "ath_a", 'a')
	k.place(t, "p-held", "ath_a")
	last := k.machineOfAthanor("ath_a")
	knows(t, folder, aHome, "b")
	began := time.Now()
	k.session(t, "1", "ath_a", "vlt_a1", nil)
	if k.machineOfAthanor("ath_a") == last || time.Since(began) > 5*time.Second {
		t.Errorf("it started after %s", time.Since(began))
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDrop, Place: "p-held"})
	select {
	case <-last.done:
	default:
		t.Error("the VM that never booted is not let go")
	}
	k.s.endUnknown()
	if m := k.machineOfAthanor("ath_a"); m == nil || k.ending(m) {
		t.Error("the VM of the secret that is known ends")
	}
}

// A VM on its way to sleep as its home is known no more is gone at once, though
// its VMM is not done with writing it.
func TestAVMThatIsSavedEndsWithItsHomesSecret(t *testing.T) {
	for how, change := range unknowns {
		t.Run(how, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			f, _ := k.waits(t, "ath_a")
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
			_, conn := k.waits(t, "ath_a")
			k.sleeps(t, "ath_a")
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
			f, _ := k.waits(t, "ath_a")
			k.place(t, "p-held", "ath_a")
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
	k.disk(t, "ath_a", "vlt_ath_a1")
	k.formatted(t, "ath_a", 'a')
	k.place(t, "p-1", "ath_a")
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
	if m := k.homeOp(t, protocol.TypeHomeReset, "r", "ath_a", "vlt_ath_a1"); m["code"] != protocol.CodeUnknownHome {
		t.Errorf("the reset answered %v", m)
	}
	if n := len(k.guest.booted()); n != 1 {
		t.Errorf("%d VMMs were started", n)
	}
}
