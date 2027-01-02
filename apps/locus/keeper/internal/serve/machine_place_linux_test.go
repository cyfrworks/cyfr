// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// A person's VM and the places that name it: a VM no place names is never
// booted, and one whose places went while it booted and failed leaves
// nothing behind, no charge and no VM in no map.

// @Fable3's (4742 fail 4): a measure boots the person's VM for a place of
// theirs, the place is dropped as it boots, and the boot fails.
func TestAPlaceDroppedWhileAMeasureBootsLeavesNothingWhenTheBootFails(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.place(t, "p-s1", "ath_a")
	entered, gate := make(chan struct{}), make(chan struct{})
	k.s.bootVM = func(b vmBoot) (guestVM, error) {
		close(entered)
		<-gate
		return nil, errors.New("the VMM's space did not start")
	}
	go k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMeasure, ID: "m1", Home: "vlt_a1", Athanor: "ath_a"})
	select {
	case <-entered:
	case <-time.After(20 * time.Second):
		t.Fatal("the measure never booted")
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDrop, Place: "p-s1"})
	close(gate)
	if m := k.next(t); m["type"] != "error" {
		t.Fatalf("the measure answered %v", m)
	}
	k.s.mu.Lock()
	used := k.s.ledger.Report("backends", 0, nil, now()).Used
	m := k.s.vms["ath_a"]
	k.s.mu.Unlock()
	if used != 0 || m != nil {
		t.Fatalf("with no place and no VM, the pool holds %d MiB for the person's VM, kept %t", used>>20, m != nil)
	}
}

// @Fable3's (4742 fail 4): a measure found the person's VM held by a place,
// and the place's drop came before its boot.
func TestAMeasureBootsNoVMItsPlacesDropLetGo(t *testing.T) {
	idleFor(t, 0)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.place(t, "p-s1", "ath_a")
	k.s.mu.Lock()
	m := k.s.vms["ath_a"]
	held := m != nil && !m.ending && (m.vm != nil || m.entry.Admitted())
	k.s.mu.Unlock()
	if !held {
		t.Fatal("the test's premise: a placed session holds the person's VM's room")
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDrop, Place: "p-s1"})
	code := k.s.bootMachine(m, keptAt{athanor: "ath_a", uid: os.Getuid(), image: true}, k.c.role, "a session")
	k.s.endIdleMachines()
	k.s.mu.Lock()
	used := k.s.ledger.Report("backends", 0, nil, now()).Used
	known := k.s.vms["ath_a"] != nil
	k.s.mu.Unlock()
	if booted := k.guest.booted(); len(booted) != 0 || code != protocol.CodeUnavailable || known || used != 0 {
		t.Fatalf("a VM whose place was dropped: boot answered %q, %d VMs booted, the keeper knows one %t, the pool holds %d bytes", code, len(booted), known, used)
	}
}

// scratchReq is a spawn of no kept home in place.
func (k *vmKeeper) scratchReq(id, place string) *protocol.Request {
	r := k.spawnReq(id, place, "", nil)
	r.HomeMode, r.Home = "", ""
	return r
}

// A program with no kept folder runs in its person's VM like any other
// session (ruling 1 of 4748). A person whose programs are all scratch has
// no disk: their first session makes its record and its image, as a home's
// first make does, with no home; the VM boots with it, and the guest is
// sent a scratch spawn, with no home made, which its keeper runs in its own
// pool on its own tmpfs.
func TestAScratchSessionRunsInItsPersonsVMOnADiskMadeForIt(t *testing.T) {
	if _, err := os.Stat(home.Mke2fs); err != nil {
		t.Skipf("this host has no %s for the person's image: %v", home.Mke2fs, err)
	}
	// The keeper's own processes hold this test's one kept uid.
	saved := keptTaken
	t.Cleanup(func() { keptTaken = saved })
	keptTaken = func(*home.Kept) (map[int]bool, error) { return map[int]bool{}, nil }
	k := newVMKeeper(t)
	k.place(t, "p-s1", "ath_a")
	k.s.handleSpawn(k.c, k.scratchReq("s1", "p-s1"))
	if m := k.next(t); m["type"] != "spawned" {
		t.Fatalf("the scratch session answered %v", m)
	}
	k.s.mu.Lock()
	d := k.s.disks["ath_a"]
	k.s.mu.Unlock()
	if d == nil || d.Form != home.FormImage || len(d.Homes) != 0 || d.UID != os.Getuid() {
		t.Fatalf("the person's disk is %+v: want an image of their uid holding no home", d)
	}
	if _, err := os.Stat(recordAt(k.kept, "ath_a")); err != nil {
		t.Fatalf("the person's disk's record: %v", err)
	}
	if err := home.CheckImage(k.kept.ImagePath("ath_a"), d.UID); err != nil {
		t.Fatalf("the person's image: %v", err)
	}
	booted := k.guest.booted()
	if len(booted) != 1 || booted[0].boot.Disk != k.kept.ImagePath("ath_a") || booted[0].boot.UID != d.UID {
		t.Fatalf("the scratch session's VM: %d booted, %+v", len(booted), booted)
	}
	if got := k.guest.requests(); slices.Contains(got, protocol.TypeHomeMake) {
		t.Fatalf("a scratch session had a home made in its guest: %v", got)
	}
	k.guest.mu.Lock()
	var spawn map[string]any
	for _, r := range k.guest.seen {
		if r["type"] == protocol.TypeSpawn {
			spawn = r
		}
	}
	k.guest.mu.Unlock()
	if spawn == nil || spawn["home_mode"] != nil || spawn["home"] != nil || spawn["pool"] != "backends" {
		t.Fatalf("the guest was sent %v, want a scratch spawn in its pool", spawn)
	}
}

// A scratch session of a person whose kept session runs joins their VM:
// no second VM, both sessions in the one.
func TestAScratchSessionsPlaceNeedsNoSecondVM(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	k.place(t, "p-s2", "ath_a")
	k.s.handleSpawn(k.c, k.scratchReq("s2", "p-s2"))
	if m := k.next(t); m["type"] != "spawned" {
		t.Fatalf("the scratch session answered %v", m)
	}
	m := k.machineOfAthanor("ath_a")
	if n := len(k.guest.booted()); n != 1 || sessionsOf(k, m) != 2 {
		t.Fatalf("a scratch session beside a kept one: %d VMs, %d sessions in the person's", n, sessionsOf(k, m))
	}
	k.s.mu.Lock()
	used := k.s.ledger.Report("backends", 0, nil, now()).Used
	k.s.mu.Unlock()
	if want := admission.Allowance(admission.Session)*2 + admission.MachineBytes; used != want {
		t.Fatalf("the pool holds %d with the two starts under way in one VM, want %d: the VM's own once", used, want)
	}
}

// A scratch program's place is a start in its person's VM, so it needs the
// VM's own room beside its allowance where the VM is not yet admitted; the
// reviewer's test (4742 fail 1), inverted by ruling 1's shape (a): a pool
// smaller than both holds no start that boots a VM.
func TestAPlaceOfAScratchSessionNeedsItsVMsRoom(t *testing.T) {
	k := newVMKeeper(t)
	k.s.ledger = admission.New(admission.Allowance(admission.Session)+admission.MachineBytes-1, false)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p1", Kind: "program", Athanor: "ath_a", Subject: "mcp_scratch"})
	m := k.next(t)
	held, _ := m["held"].(map[string]any)
	if m["type"] != "error" || m["code"] != protocol.CodeNoMemory || held == nil ||
		uint64(held["need"].(float64)) != admission.Allowance(admission.Session)+admission.MachineBytes {
		t.Fatalf("a scratch program's place in a pool too small for its VM answered %v", m)
	}
}

// A disk that has never held a kept home goes with its VM (ruled #5908):
// a scratch-only person's first session makes it, marked so, and at its
// VM's release its image, record and uid are retired; their next first
// session makes it again.
func TestAScratchOnlyPersonsDiskGoesWithItsVM(t *testing.T) {
	if _, err := os.Stat(home.Mke2fs); err != nil {
		t.Skipf("this host has no %s for the person's image: %v", home.Mke2fs, err)
	}
	anyUID(t)
	k := newVMKeeper(t)
	k.place(t, "p-s1", "ath_a")
	k.s.handleSpawn(k.c, k.scratchReq("s1", "p-s1"))
	if m := k.next(t); m["type"] != "spawned" {
		t.Fatalf("the scratch session answered %v", m)
	}
	if d := diskOf(k, "ath_a"); d == nil || !d.Unkept {
		t.Fatalf("a scratch-only person's disk is %+v, want one marked as never kept", d)
	}
	k.guest.booted()[0].Kill()
	k.expect(t, "released")
	vmEventually(t, "the never-kept disk's retirement", func() bool { return diskOf(k, "ath_a") == nil })
	for _, p := range []string{k.kept.ImagePath("ath_a"), recordAt(k.kept, "ath_a")} {
		if _, err := os.Stat(p); !os.IsNotExist(err) {
			t.Fatalf("%s is still there after the never-kept disk's retirement: %v", p, err)
		}
	}
	k.place(t, "p-s2", "ath_a")
	k.s.handleSpawn(k.c, k.scratchReq("s2", "p-s2"))
	if m := k.next(t); m["type"] != "spawned" {
		t.Fatalf("the person's next first session answered %v", m)
	}
	if d := diskOf(k, "ath_a"); d == nil || !d.Unkept {
		t.Fatalf("the person's next disk is %+v", d)
	}
}

// A disk that has held a kept home is never retired by the keeper alone:
// the mark goes with the first home made on it, and its VM's release
// leaves it, its record and its image.
func TestADiskThatHeldAKeptHomeIsKeptAtItsVMsRelease(t *testing.T) {
	if _, err := os.Stat(home.Mke2fs); err != nil {
		t.Skipf("this host has no %s for the person's image: %v", home.Mke2fs, err)
	}
	anyUID(t)
	k := newVMKeeper(t)
	k.place(t, "p-s1", "ath_a")
	k.s.handleSpawn(k.c, k.scratchReq("s1", "p-s1"))
	if m := k.next(t); m["type"] != "spawned" {
		t.Fatalf("the scratch session answered %v", m)
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: "m1", Home: "vlt_a1", Athanor: "ath_a"})
	k.expect(t, "home_made")
	if d := diskOf(k, "ath_a"); d == nil || d.Unkept {
		t.Fatalf("a disk a kept home was made on is %+v, want it kept", d)
	}
	m := k.machineOfAthanor("ath_a")
	k.guest.booted()[0].Kill()
	k.expect(t, "released")
	vmEventually(t, "the VM's release", func() bool { return released(m) })
	k.s.settleDisk("ath_a")
	if d := diskOf(k, "ath_a"); d == nil {
		t.Fatal("a disk that held a kept home was retired at its VM's release")
	}
	if _, err := os.Stat(k.kept.ImagePath("ath_a")); err != nil {
		t.Fatalf("its image: %v", err)
	}
}

// A never-kept disk is not retired while a VM of its person is placed, so
// a retirement never takes the disk of a first spawn under way; once no
// place names one, it goes.
func TestANeverKeptDiskStaysWhileItsPersonsVMIsPlaced(t *testing.T) {
	k := newVMKeeper(t)
	unkeptDisk(t, k, "ath_a")
	k.place(t, "p-s1", "ath_a")
	k.s.settleDisk("ath_a")
	if diskOf(k, "ath_a") == nil {
		t.Fatal("a never-kept disk was retired while a place of its person names their VM")
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDrop, Place: "p-s1"})
	vmEventually(t, "the never-kept disk's retirement once no place names its VM", func() bool { return diskOf(k, "ath_a") == nil })
}

// A retirement that fails leaves the disk whole, for its next session to
// use, and is asked again at its VM's next release. Its image's removal
// fails here as a folder with something in it does.
func TestAFailedRetirementIsAskedAgainAndBlocksNoOne(t *testing.T) {
	k := newVMKeeper(t)
	unkeptDisk(t, k, "ath_a")
	image := k.kept.ImagePath("ath_a")
	if err := os.Remove(image); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(image, "held"), 0o700); err != nil {
		t.Fatal(err)
	}
	k.s.settleDisk("ath_a")
	if diskOf(k, "ath_a") == nil {
		t.Fatal("a retirement that failed took the disk's record")
	}
	if err := os.RemoveAll(image); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(image, nil, home.ImageMode); err != nil {
		t.Fatal(err)
	}
	k.place(t, "p-s1", "ath_a")
	k.s.handleSpawn(k.c, k.scratchReq("s1", "p-s1"))
	if m := k.next(t); m["type"] != "spawned" {
		t.Fatalf("a session on a disk whose retirement failed answered %v", m)
	}
	k.guest.booted()[0].Kill()
	k.expect(t, "released")
	vmEventually(t, "the retirement at the VM's next release", func() bool { return diskOf(k, "ath_a") == nil })
}

// diskOf is the keeper's index of athanor's disk.
func diskOf(k *vmKeeper, athanor string) *home.Disk {
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	return k.s.disks[athanor]
}

// unkeptDisk records athanor's disk as a never-kept image, its file made.
func unkeptDisk(t *testing.T, k *vmKeeper, athanor string) {
	t.Helper()
	if err := k.s.putDisk(home.Disk{Athanor: athanor, Form: home.FormImage, UID: os.Getuid(), Homes: []string{}, Unkept: true}); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(k.kept.ImagePath(athanor), nil, home.ImageMode); err != nil {
		t.Fatal(err)
	}
}

// anyUID lets this test's one kept uid be drawn though the keeper's own
// processes hold it.
func anyUID(t *testing.T) {
	saved := keptTaken
	t.Cleanup(func() { keptTaken = saved })
	keptTaken = func(*home.Kept) (map[int]bool, error) { return map[int]bool{}, nil }
}

// A start in a person's VM on a machine with room to spare: one that fits
// is spawned, and one the VM has no room for, its guest's keeper refusing
// its place for room, is refused for room once made with what holds the
// VM (the guest's held, the person's own work there), not unavailable.
// Only such a held passes: a guest's word of anyone else's work, of
// nothing of the person's or holdings of theirs that hold nothing, of a
// need nothing stopped makes room for, or a
// refusal of another cause or at another step, is its unavailability, so
// no guest reads as the pool's refusal nor makes one of another cause
// read as this one.
func TestAStartItsVMHasNoRoomForIsRefusedForRoomWithWhatHoldsTheVM(t *testing.T) {
	gib := uint64(1) << 30
	theirs := []protocol.Holding{{Kind: protocol.KindProgram, Subject: "mcp_p-s1", Bytes: 5 * gib}, {Kind: protocol.KindTerminal, Subject: "mcp_t1", Bytes: 2 * gib}}
	full := protocol.Held{Need: 384 << 20, Free: 128 << 20, Mine: theirs}
	refusePlace := func(h protocol.Held) func(map[string]any) []any {
		return func(req map[string]any) []any {
			if req["type"] != protocol.TypePlace {
				return nil
			}
			return []any{protocol.NewNoMemory(req["id"].(string), h)}
		}
	}
	for _, c := range []struct {
		name   string
		answer func(req map[string]any) []any
		code   string
	}{
		{"the VM's own work fills it", refusePlace(full), protocol.CodeNoMemory},
		{"a guest that names others' work", refusePlace(protocol.Held{Need: full.Need, Free: full.Free, Mine: theirs, Others: gib}), protocol.CodeUnavailable},
		{"a guest that names nothing of the person's", refusePlace(protocol.Held{Need: full.Need, Free: gib}), protocol.CodeUnavailable},
		{"a guest that names the person's holdings holding nothing", refusePlace(protocol.Held{Mine: []protocol.Holding{{Kind: protocol.KindProgram, Subject: "mcp_p-s1"}}}), protocol.CodeUnavailable},
		{"a guest whose need nothing stopped makes room for", refusePlace(protocol.Held{Need: 8 * gib, Free: full.Free, Mine: theirs}), protocol.CodeUnavailable},
		{"a guest refusing its place for another cause", func(req map[string]any) []any {
			if req["type"] != protocol.TypePlace {
				return nil
			}
			return []any{protocol.NewError(req["id"].(string), "", protocol.CodeUnavailable)}
		}, protocol.CodeUnavailable},
		{"a guest refusing its home for room", func(req map[string]any) []any {
			if req["type"] != protocol.TypeHomeMake {
				return nil
			}
			return []any{protocol.NewNoMemory(req["id"].(string), full)}
		}, protocol.CodeUnavailable},
	} {
		t.Run(c.name, func(t *testing.T) {
			k := newVMKeeper(t)
			k.disk(t, "ath_a", "vlt_a1")
			k.session(t, "s1", "ath_a", "vlt_a1", nil)
			k.guest.mu.Lock()
			k.guest.answer = func(_ *fakeVM, req map[string]any) ([]any, bool) {
				out := c.answer(req)
				return out, out != nil
			}
			k.guest.mu.Unlock()
			k.place(t, "p-s2", "ath_a")
			k.s.handleSpawn(k.c, k.spawnReq("s2", "p-s2", "vlt_a1", nil))
			m := k.next(t)
			if m["type"] != "error" || m["id"] != "s2" || m["code"] != c.code || m["spawn_id"] == nil {
				t.Fatalf("the start answered %v, want %s once made", m, c.code)
			}
			if c.code != protocol.CodeNoMemory {
				if m["held"] != nil {
					t.Fatalf("a refusal of another cause carried %v", m["held"])
				}
				return
			}
			got, _ := json.Marshal(m["held"])
			want, _ := json.Marshal(full.Wire())
			if string(got) != string(want) {
				t.Fatalf("the refusal for room held %s, want the guest's %s", got, want)
			}
		})
	}
}

// A VM is told of the operator's private hosts as its kernel's command line names
// them, and of as many as that takes where there are more, each whole.
func TestAVMIsToldOfAsManyPrivateHostsAsItsCommandLineTakes(t *testing.T) {
	log := &lockedLog{}
	s := &server{log: logx.NewWriter(log, "cyfr-locus", false)}
	if got := s.privateHosts([]string{"192.168.1.20", "10.9.0.0/16"}); got != "192.168.1.20,10.9.0.0/16" || s.privateHosts(nil) != "" {
		t.Fatalf("two private hosts are told as %q, none as %q", got, s.privateHosts(nil))
	}
	hosts := make([]string, 200)
	for i := range hosts {
		hosts[i] = fmt.Sprintf("192.168.%d.%d", i, 200-i)
	}
	told := strings.Split(s.privateHosts(hosts), ",")
	if len(told) < 60 || !slices.Equal(told, hosts[:len(told)]) || len(strings.Join(hosts[:len(told)+1], ",")) <= vm.MaxPrivateBytes {
		t.Fatalf("of 200 private hosts %d are told: %v", len(told), told)
	}
	if said := log.lines(fmt.Sprintf("is told of the first %d", len(told))); len(said) != 1 {
		t.Fatalf("the log says %q", log.lines("private hosts"))
	}
}
