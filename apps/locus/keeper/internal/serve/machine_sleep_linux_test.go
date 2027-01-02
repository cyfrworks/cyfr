// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/checkpoint"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// sleepKeeper is a VM keeper with a checkpoint volume, a folder of the test's
// whose machine says that it is mounted from a device of uuid, and what the
// keeper logs.
type sleepKeeper struct {
	*vmKeeper
	volume string
	log    *syncBuffer
	// opens, where set, is asked before a folder of the volume is opened, an
	// error being the volume's.
	opens atomic.Pointer[func(path string) error]
}

const encrypted = "CRYPT-LUKS2-0a1b2c3d-checkpoints"

func newSleepKeeper(t *testing.T, uuid string) *sleepKeeper {
	t.Helper()
	idleFor(t, time.Hour)
	k := &sleepKeeper{vmKeeper: newVMKeeper(t), volume: t.TempDir(), log: &syncBuffer{}}
	t.Cleanup(func() {
		if t.Failed() {
			t.Logf("the keeper said:\n%s", k.log)
		}
	})
	k.s.log = logx.NewWriter(k.log, "cyfr-locus", false)
	k.s.boot = "b007"
	k.guest.input = make(chan []byte, 64)
	sys := t.TempDir()
	if err := os.MkdirAll(filepath.Join(sys, "252:3", "dm"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(sys, "252:3", "dm", "uuid"), []byte(uuid+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	saved, known := checkpoint.System, identities
	identities = func() (string, string, error) { return "an image", "a host", nil }
	checkpoint.System = checkpoint.Host{Blocks: sys, Device: func(f *os.File) (uint64, error) {
		if opens := k.opens.Load(); opens != nil {
			if err := (*opens)(f.Name()); err != nil {
				return 0, err
			}
		}
		return unix.Mkdev(252, 3), nil
	}}
	t.Cleanup(func() { checkpoint.System, identities = saved, known })
	k.s.cfg.Checkpoints = k.volume
	k.s.openCheckpoints()
	return k
}

// formatted gives athanor's image a filesystem's superblock of uuid's, as its
// making does.
func (k *vmKeeper) formatted(t *testing.T, athanor string, uuid byte) {
	t.Helper()
	block := make([]byte, 4096)
	block[1024+0x38], block[1024+0x39] = 0x53, 0xef
	for i := range 16 {
		block[1024+0x68+i] = uuid
	}
	if err := os.WriteFile(k.kept.ImagePath(athanor), block, 0o600); err != nil {
		t.Fatal(err)
	}
}

// waits is athanor's VM on a formatted disk with one session, whose program
// waits, and the role's end of its streams.
func (k *sleepKeeper) waits(t *testing.T, athanor string) (*fakeVM, net.Conn) {
	t.Helper()
	k.disk(t, athanor, folderOf(athanor))
	k.formatted(t, athanor, athanor[len(athanor)-1])
	return k.resting(t, athanor)
}

// sleeps has athanor's VM left alone until it sleeps.
func (k *sleepKeeper) sleeps(t *testing.T, athanor string) {
	t.Helper()
	moveClock(t, admission.SleepAfter)
	k.s.admitTick()
	k.untilAsleep(t, athanor)
}

func (k *sleepKeeper) untilAsleep(t *testing.T, athanor string) {
	t.Helper()
	vmEventually(t, "the VM's sleep", func() bool { k.s.admitTick(); return k.asleep(athanor) })
}

func (k *sleepKeeper) asleep(athanor string) bool {
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	m := k.s.vms[athanor]
	if m == nil {
		return false
	}
	_, is := m.vm.(*sleeper)
	return is && m.handing == nil
}

// onVolume is every file on the volume, by its path there.
func (k *sleepKeeper) onVolume(t *testing.T) (files []string) {
	t.Helper()
	err := filepath.WalkDir(k.volume, func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			rel, _ := filepath.Rel(k.volume, p)
			files = append(files, rel)
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return files
}

// reaches has the role say line, and waits until a guest reads it.
func (k *sleepKeeper) reaches(t *testing.T, conn net.Conn, line string) {
	t.Helper()
	go func() { _, _ = conn.Write([]byte(line)) }()
	select {
	case got := <-k.guest.input:
		if string(got) != line {
			t.Fatalf("the guest read %q, want %q", got, line)
		}
	case <-time.After(20 * time.Second):
		t.Fatalf("%q never reached the guest; the keeper said:\n%s", line, k.log)
	}
}

func (k *sleepKeeper) said(t *testing.T, what string) {
	t.Helper()
	vmEventually(t, fmt.Sprintf("the keeper's word %q", what), func() bool { return strings.Contains(k.log.String(), what) })
}

func (k *sleepKeeper) record(t *testing.T, athanor string) (sequence uint64, resumable bool) {
	t.Helper()
	d := k.written(t, athanor)
	return d.Checkpoint, d.Resumable
}

// written is athanor's disk's record as it stands on the host's disk.
func (k *sleepKeeper) written(t *testing.T, athanor string) (d home.Disk) {
	t.Helper()
	raw, err := os.ReadFile(recordAt(k.kept, athanor))
	if err == nil {
		err = json.Unmarshal(raw, &d)
	}
	if err != nil {
		t.Fatal(err)
	}
	return d
}

// steps is what f was asked but for its balloon and its memory, since from.
func (f *fakeVM) steps() []string {
	return slices.DeleteFunc(f.asks(0), func(s string) bool {
		return strings.HasPrefix(s, "balloon") || strings.HasPrefix(s, "plug") || s == "rest streams"
	})
}

var (
	savedSteps  = []string{"rest", "rest hold", "rest stand", "pause", "snapshot"}
	rejoinSteps = []string{"go", "rest", "rest seed", "rest tell", "rest go again"}
)

// A VM whose programs wait and to which nothing came for 180 s is saved and its
// VMM ended: nothing of it runs or is charged, and its sessions stay. The first
// line to one of them has another VMM resume it, once what it takes to run is
// reserved and its checkpoint is said to be spent, its generator seeded before a
// program goes on, its route as its sessions need it; and the line arrives.
func TestAVMLeftAloneSleepsAndItsNextWorkWakesIt(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	f, conn := k.waits(t, "ath_a")
	k.reaches(t, conn, "before")
	moveClock(t, admission.SleepAfter-time.Second)
	k.s.admitTick()
	k.idle(t, f)
	if k.asleep("ath_a") || len(f.steps()) != 0 {
		t.Fatalf("a second before its time the VM was asked %q", f.steps())
	}
	for range 3 {
		moveClock(t, time.Second)
		k.s.admitTick()
	}
	k.untilAsleep(t, "ath_a")
	if got := f.steps(); !slices.Equal(got, savedSteps) {
		t.Fatalf("to sleep the VM was asked %q, want %q", got, savedSteps)
	}
	if !f.ended() || !f.reaped || f.HowEnded() != vm.EndSaved {
		t.Fatal("its VMM was not ended as a saved one")
	}
	if got := k.usedNow(); got != 0 {
		t.Fatalf("asleep it is charged %d MiB", got/mib)
	}
	if ops := k.routeOps(); !slices.Equal(ops, []string{"admit none", "change island", "change none", "clear"}) {
		t.Fatalf("its route was asked %q", ops)
	}
	folder := filepath.Base(f.boot.Save)
	sequence, resumable := k.record(t, "ath_a")
	if sequence != 1 || !resumable {
		t.Fatalf("its disk's record says checkpoint %d, resumable %t", sequence, resumable)
	}
	if files := k.onVolume(t); len(files) != 4 || !slices.Contains(files, "machines/"+folder+"/memory") {
		t.Fatalf("the volume holds %q", files)
	}
	k.s.read()()
	k.s.admitTick()
	if len(k.guest.booted()) != 1 || k.usedNow() != 0 {
		t.Fatal("a reading, or the keeper's second, woke it")
	}

	used, spentAt := make(chan uint64, 1), make(chan bool, 1)
	boot := k.guest.boot
	k.s.bootVM = func(b vmBoot) (guestVM, error) {
		_, resumable := k.record(t, "ath_a")
		used <- k.usedNow()
		spentAt <- !resumable
		if b.Resume != f.boot.Save || b.Save == "" || b.Save == b.Resume {
			t.Errorf("its VMM is started with %q to resume and %q to write", b.Resume, b.Save)
		}
		return boot(b)
	}
	k.reaches(t, conn, "work")
	if got, want := <-used, k.machineOfAthanor("ath_a").entry.Room(); got != want {
		t.Fatalf("its VMM starts with %d MiB reserved, want the %d it may hold", got/mib, want/mib)
	}
	if !<-spentAt {
		t.Fatal("its VMM starts while its disk's record says the checkpoint may be resumed")
	}
	k.s.bootVM = boot
	g := k.guest.booted()[1]
	if got := g.steps(); !slices.Equal(got, rejoinSteps) {
		t.Fatalf("awake the VM was asked %q, want %q", got, rejoinSteps)
	}
	if ops := k.routeOps(); !slices.Equal(ops[4:], []string{"admit none", "change island"}) {
		t.Fatalf("its route was asked %q as it woke", ops[4:])
	}
	if files := k.onVolume(t); len(files) != 0 {
		t.Fatalf("awake, the volume still holds %q", files)
	}
	if seeds := g.rests.seeds; len(seeds) != 1 || len(seeds[0].Entropy) != vm.SeedBytes || seeds[0].Inner != "10.213.0.2" {
		t.Fatalf("it was seeded %+v", seeds)
	}
	k.reaches(t, conn, "more")
	// Left alone again, it sleeps again, on a checkpoint of its own.
	k.rests("p-s-ath_a", true)
	k.sleeps(t, "ath_a")
	if sequence, resumable := k.record(t, "ath_a"); sequence != 2 || !resumable {
		t.Fatalf("its second checkpoint is %d, resumable %t", sequence, resumable)
	}
	k.reaches(t, conn, "again")
}

// routeOps is what the guard was asked of machines' routes, in order.
func (k *vmKeeper) routeOps() (ops []string) {
	for _, c := range k.guard.taken() {
		switch c.op {
		case guard.TypeClear:
			ops = append(ops, "clear")
		default:
			ops = append(ops, c.op+" "+c.reach)
		}
	}
	return ops
}

// Work that comes while the VM is being saved finds it where it was: it goes on
// as it was, the same VMM and guest, and the work reaches it; nothing is left of
// the checkpoint, and none may be resumed.
func TestWorkThatComesWhileAVMIsSavedFindsItRunning(t *testing.T) {
	for _, at := range []string{"rest hold", "rest stand", "pause", "snapshot"} {
		t.Run(at, func(t *testing.T) {
			k := newSleepKeeper(t, encrypted)
			f, conn := k.waits(t, "ath_a")
			came := make(chan struct{})
			f.set(func(f *fakeVM) {
				f.on = func(what string) error {
					if what == at {
						f.set(func(f *fakeVM) { f.on = nil })
						go func() { _, _ = conn.Write([]byte("work")) }()
						vmEventually(t, "the work to be the VM's", func() bool {
							k.s.mu.Lock()
							defer k.s.mu.Unlock()
							return k.s.ledger.Called(k.s.vms["ath_a"].entry)
						})
						close(came)
					}
					return nil
				}
			})
			moveClock(t, admission.SleepAfter)
			k.s.admitTick()
			<-came
			select {
			case got := <-k.guest.input:
				if string(got) != "work" {
					t.Fatalf("the guest read %q", got)
				}
			case <-time.After(20 * time.Second):
				t.Fatalf("the work never came; the VM was asked %q and the keeper said:\n%s", f.steps(), k.log)
			}
			if len(k.guest.booted()) != 1 || f.ended() || k.asleep("ath_a") {
				t.Fatal("the VM did not go on as it was")
			}
			written := slices.Contains(f.steps(), "snapshot")
			if again := slices.Contains(f.steps(), "rest seed") && slices.Contains(f.steps(), "rest go again"); again != written {
				t.Fatalf("written %t, it was asked %q", written, f.steps())
			}
			if files := k.onVolume(t); len(files) != 0 {
				t.Fatalf("the volume holds %q", files)
			}
			if _, resumable := k.record(t, "ath_a"); resumable {
				t.Fatal("its disk's record says a checkpoint may be resumed")
			}
			ops := k.routeOps()
			if last := ops[len(ops)-1]; last != "change island" {
				t.Fatalf("its route was asked %q", ops)
			}
			k.reaches(t, conn, "more")
		})
	}
}

// A VM that cannot be saved, at whichever step, runs on as it was and is not
// tried again until work has come to it: its program ends for another's room as
// one of a VM that never sleeps does.
func TestAVMThatIsNotSavedRunsOn(t *testing.T) {
	for _, at := range []string{"rest", "rest hold", "rest streams", "rest stand", "pause", "snapshot", "the manifest", "the route"} {
		t.Run(at, func(t *testing.T) {
			k := newSleepKeeper(t, encrypted)
			f, conn := k.waits(t, "ath_a")
			switch at {
			case "the manifest":
				// Something stands where it is to be, which root meets too.
				if err := os.Mkdir(filepath.Join(k.volume, "manifests", home.Person("ath_a")+"-1"), 0o700); err != nil {
					t.Fatal(err)
				}
			case "the route":
				k.guard.mu.Lock()
				k.guard.changes = []error{errors.New("refused")}
				k.guard.mu.Unlock()
			}
			f.set(func(f *fakeVM) {
				f.on = func(what string) error {
					if what == at {
						f.set(func(f *fakeVM) { f.on = nil })
						return errors.New("no")
					}
					return nil
				}
			})
			moveClock(t, admission.SleepAfter)
			k.s.admitTick()
			k.said(t, "is not put to sleep, and runs on")
			vmEventually(t, "its streams to go on", func() bool {
				k.s.mu.Lock()
				defer k.s.mu.Unlock()
				return !k.s.vms["ath_a"].shut
			})
			if f.ended() || len(k.guest.booted()) != 1 {
				t.Fatalf("it does not run on; the keeper said:\n%s", k.log)
			}
			k.s.admitTick()
			k.idle(t, f)
			if n := strings.Count(k.log.String(), "not put to sleep"); n != 1 {
				t.Fatalf("it was tried %d times", n)
			}
			k.reaches(t, conn, "work")
			if files := k.onVolume(t); len(files) != 0 {
				t.Fatalf("the volume holds %q", files)
			}
			k.rests("p-s-ath_a", true)
			k.sleeps(t, "ath_a")
			k.reaches(t, conn, "again")
		})
	}
}

// A checkpoint that is not what was saved, or that is spent, is never given to a
// VMM: the VM ends, and every session in it with an exit and a release, why
// being said; and the person's next session boots their disk.
func TestASpoiledCheckpointEndsTheVM(t *testing.T) {
	flip := func(path string) func(*testing.T, *sleepKeeper, *fakeVM) {
		return func(t *testing.T, k *sleepKeeper, f *fakeVM) {
			at := path
			if !strings.HasPrefix(path, "manifests") {
				at = filepath.Join("machines", filepath.Base(f.boot.Save), path)
			}
			all, _ := filepath.Glob(filepath.Join(k.volume, at))
			if len(all) != 1 {
				t.Fatalf("%s is %q", at, all)
			}
			b, err := os.ReadFile(all[0])
			if err != nil {
				t.Fatal(err)
			}
			b[len(b)/2] ^= 1
			if err := os.WriteFile(all[0], b, 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	for name, spoil := range map[string]struct {
		how  func(*testing.T, *sleepKeeper, *fakeVM)
		says string
	}{
		"its memory":          {flip("memory"), "its memory differs"},
		"its state":           {flip("vmstate"), "its vmstate differs"},
		"its manifest":        {flip("manifests/*/manifest.json"), "not a manifest this keeper wrote"},
		"its manifest's code": {flip("manifests/*/manifest.mac"), "not a manifest this keeper wrote"},
		"its files gone": {func(t *testing.T, k *sleepKeeper, f *fakeVM) {
			if err := os.Remove(checkpoint.Memory(f.boot.Save)); err != nil {
				t.Fatal(err)
			}
		}, "no such file"},
		"its disk written to": {func(t *testing.T, k *sleepKeeper, _ *fakeVM) {
			b, _ := os.ReadFile(k.kept.ImagePath("ath_a"))
			b[3000] = 1
			if err := os.WriteFile(k.kept.ImagePath("ath_a"), b, 0o600); err != nil {
				t.Fatal(err)
			}
		}, "its disk differs"},
		"another incarnation of its disk": {func(t *testing.T, k *sleepKeeper, _ *fakeVM) {
			k.s.mu.Lock()
			d := *k.s.disks["ath_a"]
			k.s.mu.Unlock()
			d.Incarnation = strings.Repeat("9", 32)
			if err := k.s.putDisk(d); err != nil {
				t.Fatal(err)
			}
		}, "disk_incarnation"},
		"it is spent": {func(t *testing.T, k *sleepKeeper, _ *fakeVM) {
			k.s.mu.Lock()
			d := *k.s.disks["ath_a"]
			k.s.mu.Unlock()
			d.Resumable = false
			if err := k.s.putDisk(d); err != nil {
				t.Fatal(err)
			}
		}, "is spent"},
		"a session of it is another's": {func(t *testing.T, k *sleepKeeper, _ *fakeVM) {
			k.s.mu.Lock()
			defer k.s.mu.Unlock()
			for _, sp := range k.s.vms["ath_a"].sessions {
				p := sp.client.places[sp.place]
				p.whose.Subject = "mcp_other"
			}
		}, "[sessions]"},
		"its volume is not encrypted any more": {func(*testing.T, *sleepKeeper, *fakeVM) {
			_ = os.WriteFile(filepath.Join(checkpoint.System.Blocks, "252:3", "dm", "uuid"), []byte("LVM-x\n"), 0o644)
		}, "not on a volume the kernel encrypts"},
	} {
		t.Run(name, func(t *testing.T) {
			k := newSleepKeeper(t, encrypted)
			f, conn := k.waits(t, "ath_a")
			k.sleeps(t, "ath_a")
			spoil.how(t, k, f)
			go func() { _, _ = conn.Write([]byte("work")) }()
			if m := k.expect(t, "exited"); m["signal"] != "SIGKILL" || m["memory"] != nil {
				t.Fatalf("its session exited %v", m)
			}
			k.expect(t, "released")
			k.said(t, "its checkpoint is not resumed, and its sessions end: ")
			if !strings.Contains(k.log.String(), spoil.says) {
				t.Fatalf("the keeper does not say %q:\n%s", spoil.says, k.log)
			}
			if n := len(k.guest.booted()); n != 1 {
				t.Fatalf("%d VMMs were started", n)
			}
			vmEventually(t, "its release", func() bool { return k.machineOfAthanor("ath_a") == nil })
			if len(k.guest.input) > 0 {
				t.Fatal("the work reached a guest")
			}
			if _, resumable := k.record(t, "ath_a"); resumable {
				t.Fatal("its disk's record says the checkpoint may be resumed")
			}
			if strings.HasPrefix(name, "its volume") {
				return
			}
			if files := k.onVolume(t); len(files) != 0 {
				t.Fatalf("the volume holds %q", files)
			}
			if name == "another incarnation of its disk" {
				return
			}
			k.session(t, "next", "ath_a", "vlt_ath_a1", nil)
			if g := k.guest.booted()[1]; g.boot.Resume != "" {
				t.Fatal("the next session's VM was resumed")
			}
		})
	}
}

// A checkpoint is given to one VMM, whatever becomes of that: one that does not
// load, does not go on, does not take its seed or its connections, or ends as it
// wakes, is not tried again, and its disk's record says it is spent.
func TestACheckpointIsResumedOnceWhateverBecomesOfIt(t *testing.T) {
	for _, at := range []string{"the load", "go", "rest", "rest seed", "rest tell", "rest go again", "its end", "another boot"} {
		t.Run(at, func(t *testing.T) {
			k := newSleepKeeper(t, encrypted)
			f, conn := k.waits(t, "ath_a")
			k.sleeps(t, "ath_a")
			boot := k.guest.boot
			k.s.bootVM = func(b vmBoot) (guestVM, error) {
				if at == "the load" {
					_, _ = b.Route(b.UID, nil, nil, nil, nil)
					return nil, errors.New("the state does not load")
				}
				g, err := boot(b)
				if err == nil {
					g := g.(*fakeVM)
					g.on = func(what string) error {
						switch {
						case what == at:
							return errors.New("no")
						case at == "its end" && what == "rest seed":
							g.Kill()
						}
						return nil
					}
					if at == "another boot" {
						g.bootID = fakeBoot
					}
				}
				return g, err
			}
			go func() { _, _ = conn.Write([]byte("work")) }()
			if m := k.expect(t, "exited"); m["signal"] != "SIGKILL" {
				t.Fatalf("its session exited %v", m)
			}
			k.expect(t, "released")
			vmEventually(t, "its release", func() bool { return k.machineOfAthanor("ath_a") == nil })
			if sequence, resumable := k.record(t, "ath_a"); sequence != 1 || resumable {
				t.Fatalf("its disk's record says checkpoint %d, resumable %t", sequence, resumable)
			}
			if files := k.onVolume(t); len(files) != 0 {
				t.Fatalf("the volume holds %q", files)
			}
			if len(k.guest.input) > 0 || k.usedNow() != 0 {
				t.Fatalf("the work reached a guest, or the pool holds %d", k.usedNow())
			}
			if ops := k.routeOps(); ops[len(ops)-1] != "clear" {
				t.Fatalf("its route was asked %q", ops)
			}
			if tried := len(k.guest.booted()); tried > 2 || at == "the load" && tried != 1 {
				t.Fatalf("%d VMMs were started", tried)
			}
			_ = f
		})
	}
}

// Where the kernel does not encrypt the volume, or there is none, nothing is
// ever written: a VM left alone runs on, and its program is asked to end where
// its room is needed.
func TestWithoutAnEncryptedVolumeNothingIsWritten(t *testing.T) {
	for name, uuid := range map[string]string{"a logical volume": "LVM-0a1b", "dm-verity": "CRYPT-VERITY-0a1b", "none": ""} {
		t.Run(name, func(t *testing.T) {
			k := newSleepKeeper(t, uuid)
			if name == "none" {
				k.s.checkpoints, k.s.cfg.Checkpoints = nil, ""
				k.s.openCheckpoints()
			} else {
				k.said(t, "not on a volume the kernel encrypts")
			}
			f, conn := k.waits(t, "ath_a")
			moveClock(t, 2*admission.SleepAfter)
			for range 3 {
				k.second(t, f)
			}
			if f.ended() || k.asleep("ath_a") || len(f.steps()) != 0 || f.boot.Save != "" {
				t.Fatalf("the VM was asked %q, its folder %q", f.steps(), f.boot.Save)
			}
			if left, _ := os.ReadDir(k.volume); len(left) != 0 {
				t.Fatalf("the volume holds %v", left)
			}
			k.reaches(t, conn, "work")
		})
	}
}

// A volume that is not encrypted any more as the VM would be saved is written
// nothing.
func TestAVolumeIsProvedAgainBeforeAnythingIsWritten(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	f, conn := k.waits(t, "ath_a")
	if err := os.WriteFile(filepath.Join(checkpoint.System.Blocks, "252:3", "dm", "uuid"), []byte("LVM-x\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	moveClock(t, admission.SleepAfter)
	k.s.admitTick()
	k.said(t, "is not put to sleep, and runs on")
	if got := f.steps(); len(got) != 0 {
		t.Fatalf("the VM was asked %q", got)
	}
	k.reaches(t, conn, "work")
}

func TestOverlappingVMSavesReserveTheirBootAndPluggedMemory(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	var st unix.Statfs_t
	if err := unix.Statfs(k.volume, &st); err != nil {
		t.Fatal(err)
	}
	free, keep := st.Bavail*uint64(st.Bsize), st.Blocks*uint64(st.Bsize)/8
	if free < keep+(8<<30) {
		t.Skip("the test volume needs space above its reserve for a VM")
	}
	// Either VM fits. Together their boot and plugged memory would use more
	// than all the room above the reserve, even before the state files.
	size := int((free-keep)>>20) / 3 * 2
	started := make(chan string, 2)
	finish := make(chan struct{})
	var once sync.Once
	letFinish := func() { once.Do(func() { close(finish) }) }
	t.Cleanup(letFinish)
	conns := map[string]net.Conn{}
	for _, athanor := range []string{"ath_a", "ath_b"} {
		f, conn := k.waits(t, athanor)
		conns[athanor] = conn
		k.s.mu.Lock()
		m := k.s.vms[athanor]
		m.booted.BootMiB, m.booted.MemoryMiB = size/2, size
		k.s.mu.Unlock()
		f.set(func(f *fakeVM) {
			f.keepsPlugged = size - size/2
			f.on = func(what string) error {
				if what == "snapshot" {
					started <- athanor
					<-finish
				}
				return nil
			}
		})
	}
	moveClock(t, admission.SleepAfter)
	k.s.admitTick()
	var saving string
	select {
	case saving = <-started:
	case <-time.After(20 * time.Second):
		t.Fatalf("neither VM began its save:\n%s", k.log)
	}
	vmEventually(t, "the other save to be refused or start", func() bool {
		return len(started) > 0 || strings.Contains(k.log.String(), "is not put to sleep, and runs on")
	})
	select {
	case other := <-started:
		t.Fatalf("%s started a save while %s still needed the room", other, saving)
	default:
	}
	letFinish()
	k.untilAsleep(t, saving)
	delete(conns, saving)
	for other, conn := range conns {
		k.reaches(t, conn, "work")
		k.rests("p-s-"+nameOf(other), true)
		k.sleeps(t, other)
	}
}

func TestAHomeEndingDuringCheckpointVerificationStartsNoVMM(t *testing.T) {
	k, folder := homedSleepKeeper(t)
	_, conn := k.waits(t, mine)
	k.sleeps(t, mine)
	m := k.machineOfAthanor(mine)
	var ended atomic.Bool
	opens := func(path string) error {
		if path == k.volume && ended.CompareAndSwap(false, true) {
			knows(t, folder, aHome, "b")
			k.s.endUnknown()
			if !until(m.done, time.Now().Add(5*time.Second)) {
				t.Error("revoking the credential did not release the VM while verification was held")
			}
		}
		return nil
	}
	k.opens.Store(&opens)
	if _, err := conn.Write([]byte("wake")); err != nil {
		t.Fatal(err)
	}
	k.forgotten(t, 1)
	if !ended.Load() {
		t.Fatal("the credential was never revoked during verification")
	}
}

// A session released while its VM sleeps ends at once and wakes nothing; its
// programs are ended in the guest before any goes on, as the VM wakes for
// another. The last to go takes the VM with it, no VMM started.
func TestASessionReleasedWhileItsVMSleepsWakesNothing(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	f, conn := k.waits(t, "ath_a")
	id2, conn2 := k.session(t, "2", "ath_a", "vlt_ath_a1", nil)
	id3, _ := k.session(t, "3", "ath_a", "vlt_ath_a1", nil)
	k.settled(t, 900*mib)
	k.rests("p-2", true)
	k.rests("p-3", true)
	k.sleeps(t, "ath_a")
	release := func(id string) {
		t.Helper()
		ms := int64(5000)
		k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
		if m := k.expect(t, "exited"); m["spawn_id"] != id || m["signal"] != "SIGKILL" || m["retired"] != true {
			t.Fatalf("released asleep, the session exited %v", m)
		}
		if m := k.expect(t, "released"); m["spawn_id"] != id {
			t.Fatalf("the keeper released %v", m)
		}
	}
	release(id3)
	if !k.asleep("ath_a") || len(k.guest.booted()) != 1 {
		t.Fatal("a release woke the VM")
	}
	var released []string
	g := make(chan []string, 1)
	k.guest.mu.Lock()
	k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] == protocol.TypeRelease {
			released = append(released, req["spawn_id"].(string))
			g <- f.steps()
		}
		return nil, false
	}
	k.guest.mu.Unlock()
	k.reaches(t, conn, "work")
	if before := <-g; slices.Contains(before, "rest go again") {
		t.Fatalf("the programs of a released session went on first: %q", before)
	}
	if len(released) != 1 {
		t.Fatalf("the guest was told to release %q", released)
	}
	_, _ = f, conn2

	k.rests("p-s-ath_a", true)
	k.sleeps(t, "ath_a")
	release(id2)
	var id1 string
	k.s.mu.Lock()
	for _, sp := range k.s.vms["ath_a"].sessions {
		id1 = sp.id
	}
	k.s.mu.Unlock()
	release(id1)
	vmEventually(t, "the VM's release", func() bool { return k.machineOfAthanor("ath_a") == nil })
	if n := len(k.guest.booted()); n != 2 {
		t.Fatalf("%d VMMs were started, want none for the last releases", n)
	}
	if files := k.onVolume(t); len(files) != 0 {
		t.Fatalf("the volume holds %q", files)
	}
	k.said(t, "every session of it was released while it slept")
}

// Where another person's start needs the room, a VM left alone sleeps for it at
// once, its program asked nothing; and one that would wake with no room for it
// sleeps on, what came to it alone refused, until there is.
func TestAVMSleepsForAnothersRoomAndWakesInItsTurn(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	k.s.ledger = admission.New(2048*mib, false)
	f, conn := k.waits(t, "ath_a")
	k.settled(t, 1800*mib)
	k.rests("p-s-ath_a", false)
	k.rests("p-s-ath_a", true) // at rest from just now
	k.disk(t, "ath_b", "vlt_b1")
	k.formatted(t, "ath_b", 'b')
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-b", Kind: "program", Athanor: "ath_b", Subject: "mcp_b"})
	if m := k.next(t); m["type"] != "placed" || m["id"] != "p-b" {
		t.Fatalf("the start answered %v, with the VM asked %q", m, f.steps())
	}
	if !k.asleep("ath_a") {
		t.Fatal("the VM does not sleep")
	}
	k.s.handleSpawn(k.c, k.spawnReq("b", "p-b", "vlt_b1", nil))
	k.expect(t, "spawned")
	b := k.guest.booted()[1]
	b.set(func(f *fakeVM) { f.says = quietSays })
	k.settled(t, 1900*mib)

	k.disk(t, "ath_a", "vlt_ath_a1", "vlt_ath_a2")
	k.s.mu.Lock()
	d := *k.s.disks["ath_a"]
	d.Incarnation, d.Checkpoint, d.Resumable = strings.Repeat("61", 16), 1, true
	k.s.mu.Unlock()
	if err := k.s.putDisk(d); err != nil {
		t.Fatal(err)
	}
	go k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeRetire, ID: "r", Home: "vlt_ath_a2", Athanor: "ath_a"})
	vmEventually(t, "the wake's wait", func() bool {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		return k.s.vms["ath_a"].waking != nil
	})
	moveClock(t, admission.RoomWait)
	k.s.read()()
	k.s.admitTick()
	if m := k.expect(t, "error"); m["id"] != "r" || m["code"] != protocol.CodeUnavailable {
		t.Fatalf("the retirement answered %v", m)
	}
	k.said(t, "sleeps on, and the work that came to it is refused")
	if !k.asleep("ath_a") || len(k.guest.booted()) != 2 {
		t.Fatal("refused its room, the VM does not sleep on")
	}
	b.set(func(f *fakeVM) { f.used = 200 * mib })
	k.s.read()()
	k.reaches(t, conn, "work")
}

// A disk's removal ends its person's VM asleep, the checkpoint gone with it; the
// guard's loss, which ends every VM routed over it, ends none asleep.
func TestARemovalEndsAVMAsleepAndTheGuardsLossDoesNot(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	_, conn := k.waits(t, "ath_a")
	k.sleeps(t, "ath_a")
	k.s.guardLost(1)
	k.guard.mu.Lock()
	k.guard.conn = 2
	k.guard.mu.Unlock()
	k.reaches(t, conn, "work")
	k.rests("p-s-ath_a", true)
	k.sleeps(t, "ath_a")
	state, code := k.s.removeDisk("a test", "ath_a")
	if state != protocol.DiskRemoved || code != "" {
		t.Fatalf("the removal answered %q %q:\n%s", state, code, k.log)
	}
	if n := len(k.guest.booted()); n != 2 {
		t.Fatalf("%d VMMs were started: a removal woke the VM", n)
	}
	if files := k.onVolume(t); len(files) != 0 {
		t.Fatalf("the volume holds %q", files)
	}
}

// The keeper's end ends a VM asleep at once, starting nothing.
func TestTheKeepersEndEndsAVMAsleep(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	k.waits(t, "ath_a")
	k.sleeps(t, "ath_a")
	began := time.Now()
	k.s.endMachines()
	vmEventually(t, "its release", func() bool { return k.machineOfAthanor("ath_a") == nil })
	if len(k.guest.booted()) != 1 || time.Since(began) > 5*time.Second || len(k.onVolume(t)) != 0 {
		t.Fatalf("it took %s, and the volume holds %q", time.Since(began), k.onVolume(t))
	}
}

// A session that starts in a VM asleep wakes it and joins it, in a home made
// since it slept too.
func TestASessionThatStartsWakesItsVM(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	_, conn := k.waits(t, "ath_a")
	k.sleeps(t, "ath_a")
	k.s.mu.Lock()
	d := k.s.disks["ath_a"].With("vlt_new")
	k.s.mu.Unlock()
	if err := k.s.putDisk(d); err != nil {
		t.Fatal(err)
	}
	k.session(t, "2", "ath_a", "vlt_new", nil)
	if vms := k.guest.booted(); len(vms) != 2 || vms[1].boot.Resume == "" {
		t.Fatalf("%d VMMs were started", len(vms))
	}
	k.reaches(t, conn, "work")
}

// An image that is not the one its person's record names boots no VM, and is
// written nothing; one recorded before images were named has its name from its
// next VM on. A checkpoint a keeper left behind is spent by the boot.
func TestAnotherDiskAtTheImagesPathBootsNoVM(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	k.disk(t, "ath_a", "vlt_a1")
	k.formatted(t, "ath_a", 7)
	id, _ := k.session(t, "1", "ath_a", "vlt_a1", nil)
	d := k.written(t, "ath_a")
	if d.Incarnation != strings.Repeat("07", 16) {
		t.Fatalf("its record names %q", d.Incarnation)
	}
	ms := int64(0)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
	k.expect(t, "released")
	k.s.endMachines()
	vmEventually(t, "its release", func() bool { return k.machineOfAthanor("ath_a") == nil })
	left := d
	left.Checkpoint, left.Resumable = 4, true
	if err := k.s.putDisk(left); err != nil {
		t.Fatal(err)
	}
	k.formatted(t, "ath_a", 8)
	k.place(t, "p-2", "ath_a")
	k.s.handleSpawn(k.c, k.spawnReq("2", "p-2", "vlt_a1", nil))
	if m := k.next(t); m["type"] != "error" || m["code"] != protocol.CodeUnavailable {
		t.Fatalf("a session on another disk answered %v", m)
	}
	k.said(t, "is not the person's")
	if len(k.guest.booted()) != 1 {
		t.Fatal("a VM booted on it")
	}
	vmEventually(t, "the refused VM's going", func() bool { return k.machineOfAthanor("ath_a") == nil })
	k.formatted(t, "ath_a", 7)
	k.session(t, "3", "ath_a", "vlt_a1", nil)
	if sequence, resumable := k.record(t, "ath_a"); sequence != 4 || resumable {
		t.Fatalf("booted, its record says checkpoint %d, resumable %t", sequence, resumable)
	}
}

// releasesAsleep has two sessions of ath_a's asleep and the second released
// meanwhile, and answers its spawn id and the first's streams.
func (k *sleepKeeper) releasesAsleep(t *testing.T) (first string, conn net.Conn) {
	t.Helper()
	_, conn = k.waits(t, "ath_a")
	id2, _ := k.session(t, "2", "ath_a", "vlt_ath_a1", nil)
	k.settled(t, 900*mib)
	k.rests("p-2", true)
	k.sleeps(t, "ath_a")
	k.release(t, id2)
	k.expect(t, "released")
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	for _, sp := range k.s.vms["ath_a"].sessions {
		first = sp.id
	}
	return first, conn
}

func (k *vmKeeper) release(t *testing.T, id string) {
	t.Helper()
	ms := int64(5000)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
}

// A VM that cannot be saved when another's start needs its room, though it was
// left alone for a moment only, is tried once: its program is asked to end, and
// the start has its place.
func TestAVMThatCannotBeSavedGivesItsRoomByItsProgram(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	k.s.ledger = admission.New(2048*mib, false)
	f, _ := k.waits(t, "ath_a")
	k.settled(t, 1800*mib)
	k.rests("p-s-ath_a", false)
	k.rests("p-s-ath_a", true)
	f.set(func(f *fakeVM) {
		f.on = func(what string) error {
			if what == "rest hold" {
				return errors.New("no")
			}
			return nil
		}
	})
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-b", Kind: "program", Athanor: "ath_b", Subject: "mcp_b"})
	k.said(t, "is not put to sleep, and runs on")
	k.s.admitTick()
	if m := k.next(t); m["type"] != "give_way" || m["place"] != "p-s-ath_a" {
		t.Fatalf("the keeper said %v", m)
	}
	for range 5 {
		k.s.admitTick()
		time.Sleep(20 * time.Millisecond) // sleep-ok: nothing tells that it is not tried again
	}
	if n := strings.Count(k.log.String(), "not put to sleep"); n != 1 {
		t.Fatalf("it was tried %d times", n)
	}
	k.s.mu.Lock()
	var id string
	for _, sp := range k.s.vms["ath_a"].sessions {
		id = sp.id
	}
	k.s.mu.Unlock()
	k.release(t, id)
	// The VM's end, which makes the room, and the session's word come in either
	// order.
	for released, placed := false, false; !released || !placed; {
		switch m := k.next(t); m["type"] {
		case "released":
			released = true
		case "placed":
			if placed = m["id"] == "p-b"; !placed {
				t.Fatalf("placed was %v", m)
			}
		case "error", "no_memory":
			t.Fatalf("the keeper refused: %v", m)
		}
	}
}

// A guest that held its programs and does not say that they go on may hold them
// for good: its VM ends, and its sessions with it. One that knows of no such rest
// holds nothing, and runs on.
func TestAVMWhoseRestIsNotKnownToBeOverEnds(t *testing.T) {
	for _, at := range []string{"rest streams", "rest stand"} {
		t.Run(at, func(t *testing.T) {
			k := newSleepKeeper(t, encrypted)
			f, _ := k.waits(t, "ath_a")
			f.set(func(f *fakeVM) {
				f.on = func(what string) error {
					if what == at || what == "rest go" {
						return errors.New("no")
					}
					return nil
				}
			})
			moveClock(t, admission.SleepAfter)
			k.s.admitTick()
			if m := k.expect(t, "exited"); m["signal"] != "SIGKILL" {
				t.Fatalf("its session exited %v", m)
			}
			k.expect(t, "released")
			k.said(t, "does not run on where it was not put to sleep")
			if !f.ended() {
				t.Fatal("its VMM runs on")
			}
		})
	}
}

// The exit of a session released while its VM slept is not its release: what it
// started may live on. No program goes on before the guest has said that the
// session is released, and a guest that never does ends with every session in it.
func TestNoProgramGoesOnBeforeAReleaseIsWhole(t *testing.T) {
	for _, whole := range []bool{true, false} {
		t.Run(fmt.Sprint(whole), func(t *testing.T) {
			saved := rejoinWait
			t.Cleanup(func() { rejoinWait = saved })
			k := newSleepKeeper(t, encrypted)
			_, conn := k.releasesAsleep(t)
			if !whole {
				rejoinWait = 2 * time.Second
			}
			exited, end := make(chan struct{}), make(chan struct{})
			k.guest.mu.Lock()
			k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
				if req["type"] != protocol.TypeRelease || req["grace_ms"] != float64(0) {
					return nil, false
				}
				id := req["spawn_id"].(string)
				if whole {
					go func() {
						<-end
						f.says1(t, protocol.NewReleased(id))
					}()
				}
				close(exited)
				code := 0
				return []any{protocol.NewExited(id, &code, nil, nil)}, true
			}
			k.guest.mu.Unlock()
			go func() { _, _ = conn.Write([]byte("work")) }()
			<-exited
			time.Sleep(100 * time.Millisecond) // sleep-ok: nothing tells that it does not go on
			g := k.guest.booted()[1]
			if slices.Contains(g.steps(), "rest go again") {
				t.Fatal("its programs go on with a session's exit alone")
			}
			close(end)
			if !whole {
				if m := k.expect(t, "exited"); m["signal"] != "SIGKILL" {
					t.Fatalf("the other session exited %v", m)
				}
				k.said(t, "did not release it in time")
				if slices.Contains(g.steps(), "rest go again") || len(k.guest.input) > 0 {
					t.Fatalf("its programs went on: %q", g.steps())
				}
				return
			}
			select {
			case <-k.guest.input:
			case <-time.After(20 * time.Second):
				t.Fatalf("the work never came:\n%s", k.log)
			}
		})
	}
}

// says1 has the guest's keeper say v on its control connection.
func (f *fakeVM) says1(t *testing.T, v any) {
	f.mu.Lock()
	c := f.streams[""]
	f.mu.Unlock()
	line, _ := json.Marshal(v)
	if _, err := c.Write(append(line, '\n')); err != nil {
		t.Errorf("the guest's word: %v", err)
	}
}

// A session released as its VM wakes, before any program goes on, is released in
// the guest before any does.
func TestASessionReleasedAsItsVMWakesIsReleasedFirst(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	f, conn := k.waits(t, "ath_a")
	id2, _ := k.session(t, "2", "ath_a", "vlt_ath_a1", nil)
	k.settled(t, 900*mib)
	k.rests("p-2", true)
	k.sleeps(t, "ath_a")
	f.set(func(f *fakeVM) {
		f.on = func(what string) error {
			if what == "rest seed" {
				k.release(t, id2)
				vmEventually(t, "the release to be owed", func() bool {
					k.s.mu.Lock()
					defer k.s.mu.Unlock()
					return len(k.s.vms["ath_a"].owed) == 1
				})
			}
			return nil
		}
	})
	before := make(chan []string, 1)
	k.guest.mu.Lock()
	k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] == protocol.TypeRelease {
			before <- f.steps()
		}
		return nil, false
	}
	k.guest.mu.Unlock()
	k.reaches(t, conn, "work")
	if steps := <-before; slices.Contains(steps, "rest go again") {
		t.Fatalf("it was released after the programs went on: %q", steps)
	}
	if m := k.expect(t, "exited"); m["spawn_id"] != id2 {
		t.Fatalf("exited was %v", m)
	}
}

// A session released while the guest is still releasing another is released before
// any program goes on too, and at once, as it runs no more.
func TestASessionReleasedAsAnotherIsIsReleasedFirst(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	_, conn := k.waits(t, "ath_a")
	id2, _ := k.session(t, "2", "ath_a", "vlt_ath_a1", nil)
	id3, _ := k.session(t, "3", "ath_a", "vlt_ath_a1", nil)
	k.settled(t, 900*mib)
	k.rests("p-2", true)
	k.rests("p-3", true)
	k.sleeps(t, "ath_a")
	k.release(t, id2)
	k.expect(t, "released")
	var releases []string
	k.guest.mu.Lock()
	k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] == protocol.TypeRelease {
			releases = append(releases, fmt.Sprintf("%v ms, going on %t", req["grace_ms"], slices.Contains(f.steps(), "rest go again")))
			if len(releases) == 1 {
				k.release(t, id3)
				vmEventually(t, "the second to be owed", func() bool {
					k.s.mu.Lock()
					defer k.s.mu.Unlock()
					return len(k.s.vms["ath_a"].owed) == 1
				})
			}
		}
		return nil, false
	}
	k.guest.mu.Unlock()
	k.reaches(t, conn, "work")
	k.guest.mu.Lock()
	defer k.guest.mu.Unlock()
	if want := []string{"0 ms, going on false", "0 ms, going on false"}; !slices.Equal(releases, want) {
		t.Fatalf("the guest released %q, want %q", releases, want)
	}
}

// A signal to one session wakes its VM though another was released meanwhile:
// the line that waits for the VM does not hold up the release that wakes it.
func TestASignalWakesAVMThatOwesARelease(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	first, conn := k.releasesAsleep(t)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeSignal, SpawnID: first, Sig: "SIGINT"})
	vmEventually(t, "the signal to reach the guest", func() bool { return slices.Contains(k.guest.requests(), protocol.TypeSignal) })
	if types := k.guest.requests(); slices.Index(types, protocol.TypeRelease) > slices.Index(types, protocol.TypeSignal) {
		t.Fatalf("the guest read %q", types)
	}
	k.reaches(t, conn, "work")
}

// A keeper that cannot tell its image or its machine binds no checkpoint to
// nothing: it saves none.
func TestAKeeperThatDoesNotKnowItsImageSavesNothing(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	known := identities
	identities = func() (string, string, error) { return "", "a host", errors.New("no digest") }
	t.Cleanup(func() { identities = known })
	k.s.checkpoints = nil
	k.s.openCheckpoints()
	if k.s.checkpoints != nil {
		t.Fatal("it saves VMs of an image it does not know")
	}
	k.said(t, "are not known: no digest")
	identities = known
	path := filepath.Join(t.TempDir(), "x")
	if err := os.WriteFile(path, []byte(" \n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if said, err := identity(path); err == nil {
		t.Fatalf("an empty one is %q", said)
	}
	if said, err := identity("/proc/version"); err != nil || said == "" {
		t.Fatalf("this machine's kernel is %q, %v", said, err)
	}
}

// The keeper's end finds a VM whose VMM has just been ended for its sleep, and
// ends it: it never sleeps, and leaves nothing.
func TestTheKeepersEndFindsAVMOnItsWayToSleep(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	f, _ := k.waits(t, "ath_a")
	ended, once := make(chan struct{}), false
	k.guard.mu.Lock()
	k.guard.beforeClear = func(string) {
		if once {
			return
		}
		once = true
		if !f.ended() {
			t.Error("its VMM still runs, so the case proves nothing")
		}
		go func() { k.s.endMachines(); close(ended) }()
		vmEventually(t, "its end to have begun", func() bool {
			k.s.mu.Lock()
			defer k.s.mu.Unlock()
			return k.s.vms["ath_a"].ending
		})
	}
	k.guard.mu.Unlock()
	moveClock(t, admission.SleepAfter)
	k.s.admitTick()
	select {
	case <-ended:
	case <-time.After(20 * time.Second):
		t.Fatalf("the keeper's end waits on:\n%s", k.log)
	}
	vmEventually(t, "its release", func() bool { return k.machineOfAthanor("ath_a") == nil })
	if strings.Contains(k.log.String(), "a person's VM sleeps") || len(k.onVolume(t)) != 0 {
		t.Fatalf("it slept, or the volume holds %q:\n%s", k.onVolume(t), k.log)
	}
}

// asItsVMMEnds has do run once athanor's VMM f was ended for its sleep and its
// route is being withdrawn, before the VM sleeps.
func (k *sleepKeeper) asItsVMMEnds(t *testing.T, f *fakeVM, do func()) {
	t.Helper()
	var once sync.Once
	k.guard.mu.Lock()
	k.guard.beforeClear = func(string) {
		once.Do(func() {
			if !f.ended() {
				t.Error("its VMM still runs, so the case proves nothing")
			}
			do()
		})
	}
	k.guard.mu.Unlock()
}

// A session released as its VM's VMM is being ended is released as one of a VM
// asleep is: it ends at once, no VMM is started for it, and it is gone from the
// guest before the next work's programs go on.
func TestASessionReleasedAsItsVMsVMMEndsWakesNothing(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	f, conn := k.waits(t, "ath_a")
	id2, _ := k.session(t, "2", "ath_a", "vlt_ath_a1", nil)
	k.settled(t, 900*mib)
	k.rests("p-2", true)
	k.asItsVMMEnds(t, f, func() {
		k.release(t, id2)
		vmEventually(t, "the release to have left the VM", func() bool {
			k.s.mu.Lock()
			defer k.s.mu.Unlock()
			return len(k.s.vms["ath_a"].sessions) == 1
		})
	})
	k.sleeps(t, "ath_a")
	if m := k.expect(t, "exited"); m["spawn_id"] != id2 || m["signal"] != "SIGKILL" {
		t.Fatalf("exited was %v", m)
	}
	k.expect(t, "released")
	for range 5 {
		k.s.admitTick()
		time.Sleep(20 * time.Millisecond) // sleep-ok: nothing tells that it does not wake
	}
	if !k.asleep("ath_a") || len(k.guest.booted()) != 1 {
		t.Fatalf("a release woke it: %d VMMs were started", len(k.guest.booted()))
	}
	before := make(chan []string, 1)
	k.guest.mu.Lock()
	k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] == protocol.TypeRelease {
			before <- f.steps()
		}
		return nil, false
	}
	k.guest.mu.Unlock()
	k.reaches(t, conn, "work")
	if steps := <-before; slices.Contains(steps, "rest go again") {
		t.Fatalf("its programs went on first: %q", steps)
	}
	if n := len(k.guest.booted()); n != 2 {
		t.Fatalf("%d VMMs were started", n)
	}
}

// Where that was its last session, the VM ends: it does not sleep with no one in
// it to come back to.
func TestTheLastSessionReleasedAsItsVMsVMMEndsEndsTheVM(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	f, _ := k.waits(t, "ath_a")
	var id string
	k.s.mu.Lock()
	for _, sp := range k.s.vms["ath_a"].sessions {
		id = sp.id
	}
	k.s.mu.Unlock()
	k.asItsVMMEnds(t, f, func() {
		k.release(t, id)
		vmEventually(t, "the release to have left the VM", func() bool {
			k.s.mu.Lock()
			defer k.s.mu.Unlock()
			return k.s.ledger.Sessions(k.s.vms["ath_a"].entry) == 0
		})
	})
	moveClock(t, admission.SleepAfter)
	k.s.admitTick()
	vmEventually(t, "the VM's release", func() bool { return k.machineOfAthanor("ath_a") == nil })
	if n := len(k.guest.booted()); n != 1 || len(k.onVolume(t)) != 0 || k.usedNow() != 0 {
		t.Fatalf("%d VMMs were started, the volume holds %q and the pool %d", n, k.onVolume(t), k.usedNow())
	}
	k.said(t, "every session of it was released while it slept")
}

// A VM whose guard was lost as its VMM ended for its sleep, and whose last
// session is released before what was saved of it is removed, is not released
// before that is: its person's next VM finds no checkpoint, and no record that
// one may be resumed, and the keeper keeps nothing of the VM after.
func TestAVMIsNotReleasedBeforeItsAbandonedCheckpointIsGone(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	f, _ := k.waits(t, "ath_a")
	m := k.machineOfAthanor("ath_a")
	k.s.mu.Lock()
	var sp *spawn
	for _, one := range m.sessions {
		sp = one
	}
	k.s.mu.Unlock()
	held := make(chan func(), 1)
	k.asItsVMMEnds(t, f, func() {
		held <- k.s.lockDisk("ath_a") // the disk's lock, which the removal waits for
		k.s.guardLost(1)
	})
	moveClock(t, admission.SleepAfter)
	k.s.admitTick()
	unlock := <-held
	k.release(t, sp.id)
	select {
	case <-sp.retired:
	case <-time.After(20 * time.Second):
		t.Fatal("the session was not released")
	}
	k.s.finishMachines()
	time.Sleep(100 * time.Millisecond) // sleep-ok: nothing tells that it is not released
	select {
	case <-m.done:
		t.Error("the VM is released while its checkpoint is there")
	default:
	}
	if _, resumable := k.record(t, "ath_a"); !resumable || len(k.onVolume(t)) != 4 {
		t.Errorf("the removal did not wait, so the case proves nothing: resumable %t, %q", resumable, k.onVolume(t))
	}
	unlock()
	select {
	case <-m.done:
	case <-time.After(20 * time.Second):
		t.Fatalf("the VM is never released:\n%s", k.log)
	}
	if _, resumable := k.record(t, "ath_a"); resumable || len(k.onVolume(t)) != 0 {
		t.Errorf("released, its record says resumable %t and the volume holds %q", resumable, k.onVolume(t))
	}
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	if len(k.s.vmsEnding) != 0 || k.s.vms["ath_a"] != nil {
		t.Errorf("the keeper still holds %d VMs that end, and the person's %v", len(k.s.vmsEnding), k.s.vms["ath_a"])
	}
}

// A VM that ends while what was written of it is signed, or while its disk's
// record says that it may be resumed, is not released before all of that is taken
// back, its last session gone meanwhile: neither its person's next VM nor anyone
// finds a checkpoint of it, and nothing of it is written once it is released. The
// signing is given up as its VMM ends, with nothing else to say so.
func TestAVMThatEndsAsItsCheckpointIsPublishedLeavesNone(t *testing.T) {
	for _, at := range []string{"signing", "recording"} {
		for _, by := range []string{"the guard's loss", "its VMM's own end", "the keeper's word"} {
			t.Run(at+", "+by, func(t *testing.T) {
				k := newSleepKeeper(t, encrypted)
				f, _ := k.waits(t, "ath_a")
				m := k.machineOfAthanor("ath_a")
				k.s.mu.Lock()
				var sp *spawn
				for _, one := range m.sessions {
					sp = one
				}
				k.s.mu.Unlock()
				var once sync.Once
				met := make(chan struct{})
				ends := func() {
					once.Do(func() {
						defer close(met)
						switch by {
						case "the guard's loss":
							k.s.guardLost(1)
						case "its VMM's own end":
							f.end(vm.EndOwnExit, cgroup.NotKilled)
						default:
							k.s.loseMachine(m, "a test")
						}
						vmEventually(t, "its VMM's end", f.ended)
						sp.unheld() // as one whose guest is lost to it
						sp.gone(nil, false)
						select {
						case <-sp.retired:
						case <-time.After(20 * time.Second):
							t.Error("the session was not released")
						}
						k.s.finishMachines()
						time.Sleep(50 * time.Millisecond) // sleep-ok: nothing tells that it is not released
						select {
						case <-m.done:
							t.Error("the VM is released while its checkpoint is written")
						default:
						}
					})
				}
				manifests := filepath.Join(k.volume, "manifests")
				if at == "signing" {
					opens := func(path string) error {
						if path == manifests && slices.Contains(f.steps(), "snapshot") {
							ends()
						}
						return nil
					}
					k.opens.Store(&opens)
					k.s.writeDisk = func(d home.Disk) error {
						if d.Resumable {
							t.Error("the signing went on to its end though the VM had ended")
						}
						return k.kept.WriteDisk(d)
					}
				} else {
					k.s.writeDisk = func(d home.Disk) error {
						if d.Resumable {
							ends()
						}
						return k.kept.WriteDisk(d)
					}
				}
				moveClock(t, admission.SleepAfter)
				k.s.admitTick()
				select {
				case <-met:
				case <-time.After(20 * time.Second):
					t.Fatalf("it was never written:\n%s", k.log)
				}
				select {
				case <-m.done:
				case <-time.After(20 * time.Second):
					t.Fatalf("the VM is never released:\n%s", k.log)
				}
				if sequence, resumable := k.record(t, "ath_a"); sequence != 1 || resumable || len(k.onVolume(t)) != 0 {
					t.Errorf("released, its record says checkpoint %d, resumable %t, and the volume holds %q", sequence, resumable, k.onVolume(t))
				}
				k.s.mu.Lock()
				held := len(k.s.vmsEnding)
				k.s.mu.Unlock()
				if held != 0 || strings.Contains(k.log.String(), "a person's VM sleeps") {
					t.Errorf("the keeper holds %d VMs that end:\n%s", held, k.log)
				}
				if m := k.expect(t, "exited"); m["signal"] != "SIGKILL" {
					t.Fatalf("its session exited %v", m)
				}
				k.expect(t, "released")
				k.guard.mu.Lock()
				k.guard.conn = 2 // the guard's next, where the last was lost
				k.guard.mu.Unlock()
				k.session(t, "next", "ath_a", "vlt_ath_a1", nil)
				if sequence, resumable := k.record(t, "ath_a"); sequence != 1 || resumable || len(k.onVolume(t)) != 0 {
					t.Errorf("their next VM's record says checkpoint %d, resumable %t, and the volume holds %q", sequence, resumable, k.onVolume(t))
				}
			})
		}
	}
}

// A VMM that ends by itself as it is to be ended for its VM's sleep is an end like
// any other: the VM does not sleep, and nothing of its checkpoint stays.
func TestAVMMThatEndsItselfAsItsVMGoesToSleepEndsTheVM(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	f, _ := k.waits(t, "ath_a")
	m := k.machineOfAthanor("ath_a")
	f.set(func(f *fakeVM) { f.onReap = func() { f.end(vm.EndOwnExit, cgroup.NotKilled) } })
	moveClock(t, admission.SleepAfter)
	k.s.admitTick()
	if e := k.expect(t, "exited"); e["signal"] != "SIGKILL" {
		t.Fatalf("its session exited %v", e)
	}
	k.expect(t, "released")
	k.gone(t, m)
	if strings.Contains(k.log.String(), "a person's VM sleeps") {
		t.Errorf("it slept:\n%s", k.log)
	}
}

// gone waits until m, ath_a's, is released, and has their next session boot their
// disk, with nothing of a checkpoint there before it nor after.
func (k *sleepKeeper) gone(t *testing.T, m *machine) {
	t.Helper()
	select {
	case <-m.done:
	case <-time.After(20 * time.Second):
		t.Fatalf("the VM is never released:\n%s", k.log)
	}
	clean := func(when string) {
		if _, resumable := k.record(t, "ath_a"); resumable || len(k.onVolume(t)) != 0 {
			t.Errorf("%s, its record says resumable %t and the volume holds %q", when, resumable, k.onVolume(t))
		}
	}
	clean("released")
	before := len(k.guest.booted())
	k.session(t, "next", "ath_a", "vlt_ath_a1", nil)
	if all := k.guest.booted(); len(all) != before+1 || all[before].boot.Resume != "" {
		t.Errorf("%d VMMs were started for the next session", len(all)-before)
	}
	clean("with their next VM")
}

// fails has what removes a checkpoint of ath_a's fail at what, times times once it
// may be resumed, and answers how often it did.
func (k *sleepKeeper) fails(t *testing.T, f *fakeVM, what string, times int64) *atomic.Int64 {
	t.Helper()
	failed, may := new(atomic.Int64), new(atomic.Bool)
	fail := func() error {
		if failed.Add(1) > times {
			failed.Add(-1)
			return nil
		}
		return errors.New("input/output error")
	}
	k.s.writeDisk = func(d home.Disk) error {
		if !d.Resumable && may.Load() && what == "its record" {
			if err := fail(); err != nil {
				return err
			}
		}
		err := k.kept.WriteDisk(d)
		if d.Resumable {
			may.Store(true)
		}
		return err
	}
	at := map[string]string{"its manifest": filepath.Join(k.volume, "manifests"), "its files": f.boot.Save}[what]
	opens := func(path string) error {
		if may.Load() && at != "" && path == at {
			return fail()
		}
		return nil
	}
	k.opens.Store(&opens)
	return failed
}

// What removes a checkpoint that is not to be resumed is tried again where it
// fails: one failure leaves nothing of it.
func TestACheckpointIsRemovedThoughItFailsOnce(t *testing.T) {
	for _, what := range []string{"its record", "its manifest", "its files"} {
		t.Run(what, func(t *testing.T) {
			k := newSleepKeeper(t, encrypted)
			f, _ := k.waits(t, "ath_a")
			m := k.machineOfAthanor("ath_a")
			failed := k.fails(t, f, what, 1)
			f.set(func(f *fakeVM) { f.onReap = func() { f.end(vm.EndOwnExit, cgroup.NotKilled) } })
			moveClock(t, admission.SleepAfter)
			k.s.admitTick()
			k.expect(t, "exited")
			k.expect(t, "released")
			k.gone(t, m)
			if failed.Load() != 1 || strings.Contains(k.log.String(), "not removed") || strings.Contains(k.log.String(), "stays until") {
				t.Errorf("it failed %d times:\n%s", failed.Load(), k.log)
			}
		})
	}
}

// Where it fails for good, the checkpoint may be resumed still, or is still
// signed: its VM is not released, and no other of its person's starts.
func TestAVMWhoseCheckpointCannotBeRemovedIsNotReleased(t *testing.T) {
	for _, what := range []string{"its record", "its manifest"} {
		for _, asleep := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, asleep %t", what, asleep), func(t *testing.T) {
				k := newSleepKeeper(t, encrypted)
				f, _ := k.waits(t, "ath_a")
				m := k.machineOfAthanor("ath_a")
				failed := k.fails(t, f, what, 1<<40)
				if asleep {
					k.sleeps(t, "ath_a")
					k.s.loseMachine(m, "a test")
				} else {
					f.set(func(f *fakeVM) { f.onReap = func() { f.end(vm.EndOwnExit, cgroup.NotKilled) } })
					moveClock(t, admission.SleepAfter)
					k.s.admitTick()
				}
				k.expect(t, "exited")
				k.expect(t, "released")
				k.said(t, "a checkpoint of it is not removed")
				vmEventually(t, "the VM's route withdrawn and its sessions gone", func() bool {
					k.s.mu.Lock()
					defer k.s.mu.Unlock()
					return m.route == nil && len(m.sessions) == 0
				})
				sweepRoutes(k.s)
				k.s.finishMachines()
				if released(m) || failed.Load() < 5 {
					t.Fatalf("it is released %t after %d failures", released(m), failed.Load())
				}
				k.place(t, "p-next", "ath_a")
				next := k.spawnReq("next", "p-next", "vlt_ath_a1", nil)
				go k.s.handleSpawn(k.c, next)
				time.Sleep(200 * time.Millisecond) // sleep-ok: nothing tells that no VM is started
				if n := len(k.guest.booted()); n != 1 {
					t.Errorf("%d VMMs were started, their next among them", n)
				}
				// It waited for that alone.
				k.s.writeDisk = nil
				k.opens.Store(nil)
				k.s.mu.Lock()
				m.left = nil
				k.s.mu.Unlock()
				k.s.finishMachines()
				k.expect(t, "spawned")
			})
		}
	}
}

// A VM that goes on with a checkpoint of it that could not be removed, one it was
// not put to sleep with or one it woke of, sleeps no more, and that is gone before
// it is released.
func TestAVMThatRunsOnWithItsCheckpointRemovesItAtItsEnd(t *testing.T) {
	for _, woken := range []bool{false, true} {
		t.Run(fmt.Sprintf("woken %t", woken), func(t *testing.T) {
			k := newSleepKeeper(t, encrypted)
			f, conn := k.waits(t, "ath_a")
			m := k.machineOfAthanor("ath_a")
			if woken {
				k.sleeps(t, "ath_a")
				k.fails(t, f, "", 0)
				// Its waking opens the manifests' folder to verify the checkpoint.
				var spent atomic.Bool
				k.s.writeDisk = func(d home.Disk) error { spent.Store(!d.Resumable); return k.kept.WriteDisk(d) }
				opens := func(path string) error {
					if spent.Load() && path == filepath.Join(k.volume, "manifests") {
						return errors.New("input/output error")
					}
					return nil
				}
				k.opens.Store(&opens)
				k.reaches(t, conn, "work")
			} else {
				// The record's last write is there, and said to have failed.
				var may atomic.Bool
				k.s.writeDisk = func(d home.Disk) error {
					if may.Load() {
						return errors.New("input/output error")
					}
					err := k.kept.WriteDisk(d)
					if d.Resumable {
						may.Store(true)
						return errors.New("input/output error")
					}
					return err
				}
				moveClock(t, admission.SleepAfter)
				k.s.admitTick()
				k.said(t, "is not put to sleep, and runs on")
				k.reaches(t, conn, "work")
			}
			k.said(t, "stays until its VM ends, which is put to sleep no more")
			k.rests("p-s-ath_a", true)
			moveClock(t, admission.SleepAfter)
			for range 5 {
				k.s.admitTick()
				time.Sleep(20 * time.Millisecond) // sleep-ok: nothing tells that it is not put to sleep
			}
			if k.asleep("ath_a") || strings.Count(k.log.String(), "not put to sleep") > 1 {
				t.Fatalf("it is put to sleep again:\n%s", k.log)
			}
			if _, resumable := k.record(t, "ath_a"); !resumable && len(k.onVolume(t)) == 0 {
				t.Fatal("nothing of the checkpoint stays, so the case proves nothing")
			}
			k.s.writeDisk = nil
			k.opens.Store(nil)
			k.s.loseMachine(m, "a test")
			k.expect(t, "exited")
			k.expect(t, "released")
			k.gone(t, m)
		})
	}
}
