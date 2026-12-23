// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/packview"
	"github.com/cyfr/locus/keeper/internal/procfs"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// testGeneration is a pack generation's folder name, the hex of a set
// digest.
var testGeneration = strings.Repeat("ab", 32)

// removal asks k's keeper to remove athanor's disk and reads its lines until
// the answer to id: the answer, and every line before it.
func (k *vmKeeper) removal(t *testing.T, id, athanor string) (map[string]any, []map[string]any) {
	t.Helper()
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDiskRemove, ID: id, Athanor: athanor})
	var before []map[string]any
	for {
		m := k.next(t)
		if m["id"] == id {
			return m, before
		}
		before = append(before, m)
	}
}

// packsOf is where the keeper keeps athanor's packs; givePacks makes one
// generation of them there, as a put leaves it.
func packsOf(kept *home.Kept, athanor string) string {
	return filepath.Join(kept.Root, packview.DirName, home.Person(athanor))
}

func givePacks(t *testing.T, kept *home.Kept, athanor string) {
	t.Helper()
	generation := filepath.Join(packsOf(kept, athanor), testGeneration)
	if err := os.MkdirAll(generation, 0o711); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(generation, "SKILL.md"), []byte("a scroll\n"), 0o444); err != nil {
		t.Fatal(err)
	}
}

// gone says path is not there.
func gone(path string) bool {
	_, err := os.Lstat(path)
	return errors.Is(err, fs.ErrNotExist)
}

// recordOf is the bytes of athanor's disk's record, nil for none.
func recordOf(kept *home.Kept, athanor string) []byte {
	data, err := os.ReadFile(filepath.Join(kept.Root, home.DisksDir, home.Person(athanor)+".json"))
	if err != nil {
		return nil
	}
	return data
}

// leftOf says what of athanor's disk is still there, as the keeper's index
// and its kept root show it, "" once it is gone whole: no record, no image
// or folder, no packs, no home indexed.
func (k *vmKeeper) leftOf(athanor string, homes ...string) string {
	k.s.mu.Lock()
	indexed := k.s.disks[athanor] != nil
	var stillHomes []string
	for _, h := range homes {
		if k.s.homeDisk[h] != "" {
			stillHomes = append(stillHomes, h)
		}
	}
	k.s.mu.Unlock()
	if indexed || stillHomes != nil {
		return fmt.Sprintf("the keeper's index still holds the removed disk %t, its homes %v", indexed, stillHomes)
	}
	for what, path := range map[string]string{"record": filepath.Join(k.kept.Root, home.DisksDir, home.Person(athanor)+".json"),
		"image": k.kept.ImagePath(athanor), "folder": k.kept.DiskPath(athanor), "packs": packsOf(k.kept, athanor)} {
		if !gone(path) {
			return fmt.Sprintf("the removed disk's %s is still there: %s", what, path)
		}
	}
	return ""
}

// removedWhole fails t unless athanor's disk is gone whole (leftOf).
func (k *vmKeeper) removedWhole(t *testing.T, athanor string, homes ...string) {
	t.Helper()
	if left := k.leftOf(athanor, homes...); left != "" {
		t.Fatal(left)
	}
}

// The heart of a removal on a keeper that gives the wall: a person's
// session ends first and is said released before the answer; their VM, which
// stood, is killed and released; then their image, their packs and their
// record go. Another person's disk, record,
// packs, VM, session and charge are as they were. Asked again, and for a
// person who never had a disk, it answers removed and changes nothing.
func TestARemovalEndsThePersonsWorkFirstAndLeavesAnotherPersonAlone(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_b", "vlt_b1")
	givePacks(t, k.kept, "ath_b")
	b1, _ := k.session(t, "sb", "ath_b", "vlt_b1", nil)
	onlyB := k.usedNow()
	recordB := recordOf(k.kept, "ath_b")
	k.disk(t, "ath_a", "vlt_a1")
	givePacks(t, k.kept, "ath_a")
	a1, _ := k.session(t, "sa", "ath_a", "vlt_a1", nil)
	booted := k.guest.booted()
	if len(booted) != 2 {
		t.Fatalf("%d VMs booted, want one each", len(booted))
	}
	vmB, vmA := booted[0], booted[1]
	mA, mB := k.machineOfAthanor("ath_a"), k.machineOfAthanor("ath_b")
	k.s.mu.Lock()
	routeA, routeB := mA.routeID, mB.routeID
	k.s.mu.Unlock()
	cleared := len(k.guard.taken())

	answer, before := k.removal(t, "d1", "ath_a")
	if answer["type"] != protocol.TypeDisk || answer["state"] != protocol.DiskRemoved {
		t.Fatalf("the removal answered %v", answer)
	}
	var said []string
	for _, m := range before {
		if m["spawn_id"] != a1 {
			t.Fatalf("before its answer the removal said %v, of no session of the person's", m)
		}
		said = append(said, m["type"].(string))
	}
	// A session ended with its VM before its guest said its exit has
	// none to say: its release is what the removal waits for.
	if !slices.Contains(said, protocol.TypeReleased) {
		t.Fatalf("before its answer the removal said %v of the person's session, want its release", said)
	}
	if !vmA.ended() || vmA.HowEnded() != vm.EndKilled || k.machineOfAthanor("ath_a") != nil {
		t.Fatalf("the person's VM: ended %t (%s), still held %v", vmA.ended(), vmA.HowEnded(), k.machineOfAthanor("ath_a"))
	}
	k.removedWhole(t, "ath_a", "vlt_a1")

	k.s.mu.Lock()
	_, bRuns := mB.sessions[b1]
	k.s.mu.Unlock()
	if vmB.ended() || !bRuns || k.machineOfAthanor("ath_b") != mB {
		t.Fatalf("another person's VM ended %t, their session runs %t", vmB.ended(), bRuns)
	}
	if got := recordOf(k.kept, "ath_b"); !bytes.Equal(got, recordB) || gone(k.kept.ImagePath("ath_b")) || gone(filepath.Join(packsOf(k.kept, "ath_b"), testGeneration)) {
		t.Fatalf("another person's disk after the removal: record %s, image gone %t, packs gone %t", got,
			gone(k.kept.ImagePath("ath_b")), gone(packsOf(k.kept, "ath_b")))
	}
	var clears []string
	for _, c := range k.guard.taken()[cleared:] {
		if c.op == guard.TypeClear {
			clears = append(clears, c.spawnID)
		}
	}
	if !slices.Contains(clears, routeA) || slices.Contains(clears, routeB) {
		t.Fatalf("the removal withdrew the routes %v: want the person's VM's %s, never another person's %s", clears, routeA, routeB)
	}
	if used := k.usedNow(); used != onlyB {
		t.Fatalf("the pool holds %d bytes after the removal, want another person's VM's %d alone", used, onlyB)
	}

	for _, a := range []string{"ath_a", "ath_never"} {
		again, said := k.removal(t, "d-"+a, a)
		if again["type"] != protocol.TypeDisk || again["state"] != protocol.DiskRemoved || len(said) != 0 {
			t.Fatalf("a removal of %s's disk, which is not there: %v, after %v", a, again, said)
		}
	}
	if len(k.guest.booted()) != 2 || vmB.ended() {
		t.Fatal("a removal of a disk not there booted or ended a VM")
	}
}

// A person's VM that is not released within the bound leaves the removal
// marked and answered removing: from then on nothing of the person starts
// (a spawn in a place admitted before, a place, a folder's operation, a
// folder's making, a packs request), while another person's
// session starts and their VM boots; once that VM is released the keeper
// finishes the removal by itself.
func TestARemovalWhoseVMOutlivesItsBoundIsFinishedAtItsRelease(t *testing.T) {
	closeWithin(t, 300*time.Millisecond)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.disk(t, "ath_b", "vlt_b1")
	k.session(t, "sa", "ath_a", "vlt_a1", nil)
	vmA := k.guest.booted()[0]
	// A place of the person's admitted before the removal, its spawn not
	// yet asked.
	k.place(t, "p-early", "ath_a")
	gate := make(chan struct{})
	vmA.mu.Lock()
	vmA.killGate = gate
	vmA.mu.Unlock()
	t.Cleanup(func() {
		select {
		case <-gate:
		default:
			close(gate)
		}
	})

	answer, _ := k.removal(t, "d1", "ath_a")
	if answer["type"] != protocol.TypeDisk || answer["state"] != protocol.DiskRemoving {
		t.Fatalf("a removal whose VM outlives its bound answered %v", answer)
	}
	k.s.mu.Lock()
	marked := k.s.removing("ath_a")
	k.s.mu.Unlock()
	if record := recordOf(k.kept, "ath_a"); !marked || !bytes.Contains(record, []byte(`"removing":true`)) || gone(k.kept.ImagePath("ath_a")) {
		t.Fatalf("a removal answered removing leaves the index marked %t, the record %s, the image gone %t; want it marked and the image standing",
			marked, record, gone(k.kept.ImagePath("ath_a")))
	}

	k.s.handleSpawn(k.c, k.spawnReq("early", "p-early", "vlt_a1", nil))
	if m := k.next(t); m["type"] != "error" || m["id"] != "early" || m["code"] != protocol.CodeUnavailable {
		t.Fatalf("a spawn claiming a place admitted before the removal answered %v", m)
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p2", Kind: "program", Athanor: "ath_a", Subject: "mcp_p2"})
	if m := k.next(t); m["type"] != "error" || m["id"] != "p2" || m["code"] != protocol.CodeUnavailable {
		t.Fatalf("a place of a person whose disk is being removed answered %v", m)
	}
	if m := k.homeOp(t, protocol.TypeHomeReset, "r1", "ath_a", "vlt_a1"); m["code"] != protocol.CodeUnavailable {
		t.Fatalf("a folder's reset on a disk being removed answered %v", m)
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: "m1", Home: "vlt_a9", Athanor: "ath_a"})
	if m := k.next(t); m["type"] != "error" || m["code"] != protocol.CodeUnavailable || k.recorded("ath_a", "vlt_a9") {
		t.Fatalf("a folder's making on a disk being removed answered %v, recorded %t", m, k.recorded("ath_a", "vlt_a9"))
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePacksHold, ID: "h1", Athanor: "ath_a", Lifetime: "lt_1", Digest: "sha256:" + testGeneration})
	if m := k.next(t); m["code"] != protocol.CodeUnavailable {
		t.Fatalf("a packs request of a person whose disk is being removed answered %v", m)
	}
	if again, _ := k.removal(t, "d2", "ath_a"); again["state"] != protocol.DiskRemoving {
		t.Fatalf("asked again while the VM stands, the removal answered %v", again)
	}
	k.session(t, "sb", "ath_b", "vlt_b1", nil)
	if n := len(k.guest.booted()); n != 2 {
		t.Fatalf("another person's session booted %d VMs in all, want their own beside the first", n)
	}

	close(gate)
	// The record goes before the index lets the disk go: the wait is for
	// all of it.
	vmEventually(t, "the removal's end at its VM's release", func() bool { return k.leftOf("ath_a", "vlt_a1") == "" })
	if k.guest.booted()[1].ended() {
		t.Fatal("another person's VM ended with the removal")
	}
}

// A removal killed at any point between its mark and its record's removal
// is finished at the keeper's next start, to the same end on either form of
// disk and for a person with none: the disk, its packs and its record gone
// and its uid drawable, another person's disk as it was.
func TestARemovalKilledPartWayIsFinishedAtTheNextStart(t *testing.T) {
	type point struct {
		name  string
		form  string
		disk  bool
		packs bool
	}
	points := []point{
		{name: "an image, at its mark", form: home.FormImage, disk: true, packs: true},
		{name: "an image, past its image's removal", form: home.FormImage, packs: true},
		{name: "an image, past its packs' removal", form: home.FormImage},
		{name: "a folder, at its mark", form: home.FormDirectory, disk: true, packs: true},
		{name: "a folder, past its folder's removal", form: home.FormDirectory, packs: true},
		{name: "a folder, past its packs' removal", form: home.FormDirectory},
		{name: "no disk, at its mark", form: home.FormNone, packs: true},
		{name: "no disk, past its packs' removal", form: home.FormNone},
	}
	// A start reads the records as the keeper, root, wrote them.
	if os.Getuid() != 0 {
		t.Skip("a disk's record is uid 0's, which a start reads as its own")
	}
	for _, p := range points {
		t.Run(p.name, func(t *testing.T) {
			k := newVMKeeper(t)
			k.s.wall, k.s.imageDisks = p.form != home.FormDirectory, p.form != home.FormDirectory
			me := os.Getuid()
			form := p.form
			if form == home.FormNone {
				form = home.FormImage
			}
			// Two people's records name two uids: the range is widened by one
			// for the other person's, whose disk is a record and packs alone,
			// no image or folder made for it.
			k.kept.Last = me + 1
			theirs := home.Disk{Athanor: "ath_b", Form: form, UID: me + 1, Homes: []string{"vlt_b1"}}
			if err := k.kept.WriteDisk(theirs); err != nil {
				t.Fatal(err)
			}
			givePacks(t, k.kept, "ath_b")
			removed := home.Disk{Athanor: "ath_a", Form: p.form, UID: me, Homes: []string{"vlt_a1"}, Removing: true}
			if p.form == home.FormNone {
				removed = home.NoDisk("ath_a")
			}
			if err := k.kept.WriteDisk(removed); err != nil {
				t.Fatal(err)
			}
			path := k.kept.DiskPath("ath_a")
			if p.form == home.FormImage {
				path = k.kept.ImagePath("ath_a")
			}
			if p.disk {
				if p.form == home.FormImage {
					if err := os.WriteFile(path, []byte("an ext4 image"), home.ImageMode); err != nil {
						t.Fatal(err)
					}
				} else if err := os.MkdirAll(filepath.Join(path, home.ProgramsDir, "vlt_a1"), 0o700); err != nil {
					t.Fatal(err)
				}
			}
			if p.packs {
				givePacks(t, k.kept, "ath_a")
			}
			recordB := recordOf(k.kept, "ath_b")

			// The keeper's next start: its index read again, its packs' store
			// anew, and every marked disk finished, which it does not wait for.
			log := &lockedLog{}
			k.s.log = logx.NewWriter(log, "cyfr-locus", false)
			k.s.disks, k.s.homeDisk = nil, nil
			k.s.packs = packview.New(filepath.Join(k.kept.Root, packview.DirName))
			if err := k.s.loadDisks(); err != nil {
				t.Fatal(err)
			}
			goOn := make(chan struct{})
			k.s.removalStep = func(step string) {
				if step != "marked" {
					return
				}
				select {
				case <-goOn:
				case <-time.After(10 * time.Second):
					t.Error("the keeper's start waits for a disk's removal")
				}
			}
			k.s.giveWall()
			close(goOn)

			vmEventually(t, "the removal's end", func() bool { return len(log.lines("the keeper's start: ")) > 0 })
			k.removedWhole(t, "ath_a", "vlt_a1")
			if got := log.lines("the keeper's start: "); len(got) != 1 || !strings.Contains(got[0], "is removed") {
				t.Fatalf("the start's log of the removal: %q", log.lines("disk"))
			}
			if uid, ok, err := k.s.drawKept(func() (map[int]bool, error) { return map[int]bool{}, nil }); err != nil || !ok || uid != me {
				t.Fatalf("the removed disk's uid is not drawn again: %d %t %v", uid, ok, err)
			}
			if !bytes.Equal(recordOf(k.kept, "ath_b"), recordB) || gone(filepath.Join(packsOf(k.kept, "ath_b"), testGeneration)) {
				t.Fatal("another person's disk changed at the start")
			}
		})
	}
}

// At every step of a removal, one of them inside its wait for the person's
// VM's release, another person's session starts, their VM booting for it,
// and the one who started at the step before has their session ended and
// their folder reset: the steps hold no lock of theirs, and every other
// person is as they were from their start on: their VM and its route,
// their charge in bytes, their record's bytes and their image. The
// person's record stands through every step: it goes last.
func TestEveryStepOfARemovalLeavesAnotherPersonStartingAndRunning(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	givePacks(t, k.kept, "ath_a")
	if m := k.homeOp(t, protocol.TypeHomeReset, "r1", "ath_a", "vlt_a1"); m["type"] != protocol.TypeHomeMade {
		t.Fatalf("the folder's reset that boots the person's VM answered %v", m)
	}
	vmA := k.guest.booted()[0]
	mA := k.machineOfAthanor("ath_a")
	// The pool's charges are read at one instant, so that no allowance's
	// time runs out between two readings: only what the keeper does moves
	// them. The ledger reads out no one place's charge: the other people's
	// is the pool's less the person's VM's, which it holds until its
	// release (frozen at its end, within its allowance's time, as it was).
	chargedAt := now()
	k.s.mu.Lock()
	chargeA := k.s.ledger.Report("backends", 0, chargedAt).Used
	k.s.mu.Unlock()
	othersCharged := func() uint64 {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		used := k.s.ledger.Report("backends", 0, chargedAt).Used
		select {
		case <-mA.done:
		default:
			used -= chargeA
		}
		return used
	}
	type other struct {
		athanor, folder, id, route string
		m                          *machine
		// charge is their share of the pool's charges, what their start
		// added to the other people's and what the test's own end of their
		// session and reset of their folder left of it; record is their
		// record's bytes and image their image (imageOf), as their start
		// left them.
		charge uint64
		record []byte
		image  string
	}
	var others []*other
	charges := func() (uint64, []string) {
		var sum uint64
		var each []string
		for _, o := range others {
			sum += o.charge
			each = append(each, fmt.Sprintf("%s %d", o.athanor, o.charge))
		}
		return sum, each
	}
	// imageOf is athanor's image as a write or a swap of it shows: its
	// file, its mode, its time of change and its bytes.
	imageOf := func(athanor string) string {
		fi, err := os.Lstat(k.kept.ImagePath(athanor))
		if err != nil {
			return "gone"
		}
		body, _ := os.ReadFile(k.kept.ImagePath(athanor))
		st := fi.Sys().(*syscall.Stat_t)
		return fmt.Sprintf("file %d:%d, mode %v, changed %s, bytes %q", st.Dev, st.Ino, fi.Mode(), fi.ModTime().Format(time.RFC3339Nano), body)
	}
	cleared := func(route string) bool {
		for _, c := range k.guard.taken() {
			if c.op == guard.TypeClear && c.spawnID == route {
				return true
			}
		}
		return false
	}
	// Every other person's VM is theirs, standing, charged and routed as
	// when it booted; their charges, records and images are as they were.
	same := func(at string) {
		for _, o := range others {
			k.s.mu.Lock()
			held := k.s.vms[o.athanor] == o.m && o.m.vm != nil && !o.m.ending && o.m.entry.Admitted() && o.m.routeID == o.route && o.m.route != nil
			k.s.mu.Unlock()
			if !held || cleared(o.route) {
				t.Errorf("at %s, %s's VM is not as it was: held %t, its route cleared %t", at, o.athanor, held, cleared(o.route))
			}
			if record, image := recordOf(k.kept, o.athanor), imageOf(o.athanor); !bytes.Equal(record, o.record) || image != o.image {
				t.Errorf("at %s, %s's disk is not as it was: record %s, want %s; image %s, want %s", at, o.athanor, record, o.record, image, o.image)
			}
		}
		want, each := charges()
		if got := othersCharged(); got != want {
			t.Errorf("at %s, the pool charges the other people %d bytes, want their charges %v: %d", at, got, each, want)
		}
	}
	var steps []string
	var atLast uint64
	ms := int64(0)
	k.s.removalStep = func(step string) {
		steps = append(steps, step)
		if recordOf(k.kept, "ath_a") == nil {
			t.Errorf("at the step %s the person's record is gone: it goes last", step)
		}
		same("the step " + step)
		if n := len(others); n > 0 {
			last := others[n-1]
			before := othersCharged()
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: last.id, GraceMs: &ms})
			if m := k.expect(t, protocol.TypeReleased); m["spawn_id"] != last.id {
				t.Errorf("at the step %s, %s's session's end answered %v", step, last.athanor, m)
			}
			if m := k.homeOp(t, protocol.TypeHomeReset, "r-"+step, last.athanor, last.folder); m["type"] != protocol.TypeHomeMade {
				t.Errorf("at the step %s, %s's folder's reset answered %v", step, last.athanor, m)
			}
			last.charge = last.charge + othersCharged() - before
		}
		o := &other{athanor: "ath_at_" + step, folder: "vlt_at_" + step}
		before := othersCharged()
		k.disk(t, o.athanor, o.folder)
		o.id, _ = k.session(t, "s-"+step, o.athanor, o.folder, nil)
		o.m = k.machineOfAthanor(o.athanor)
		k.s.mu.Lock()
		o.route = o.m.routeID
		k.s.mu.Unlock()
		if o.charge = othersCharged() - before; o.charge == 0 {
			t.Errorf("at the step %s, %s's start added nothing to the pool's charges", step, o.athanor)
		}
		o.record = recordOf(k.kept, o.athanor)
		o.image = imageOf(o.athanor)
		others = append(others, o)
		atLast = k.usedNow()
	}
	answer, before := k.removal(t, "d1", "ath_a")
	if answer["state"] != protocol.DiskRemoved || len(before) != 0 {
		t.Fatalf("the removal answered %v after %v", answer, before)
	}
	if want := []string{"marked", "standing", "ended", "retired", "packs"}; !slices.Equal(steps, want) {
		t.Fatalf("the removal passed %v, want %v", steps, want)
	}
	k.removedWhole(t, "ath_a", "vlt_a1")
	if !vmA.ended() {
		t.Fatal("the person's VM outlived the removal")
	}
	same("the answer")
	last := others[len(others)-1]
	k.s.mu.Lock()
	runs := last.m.sessions[last.id] != nil
	k.s.mu.Unlock()
	if !runs {
		t.Fatalf("%s's session, started at the last step, runs %t", last.athanor, runs)
	}
	for _, o := range others {
		if recordOf(k.kept, o.athanor) == nil || gone(k.kept.ImagePath(o.athanor)) {
			t.Fatalf("%s's disk changed with the removal", o.athanor)
		}
	}
	if n := len(k.guest.booted()); n != 1+len(steps) {
		t.Fatalf("%d VMs booted, want the person's and one at each step", n)
	}
	// The last step comes after the person's VM's release: from it to the
	// answer the pool holds the other people's charges alone, unchanged.
	if used := k.usedNow(); used != atLast || k.machineOfAthanor("ath_a") != nil {
		t.Fatalf("the pool holds %d bytes after the removal, %d at its last step; the person's VM still held %v", used, atLast, k.machineOfAthanor("ath_a"))
	}
}

// On a keeper that gives spaces, a person's disk of the directory form is
// removed as its uid: their live session is ended first and said exited
// and released before the answer,
// then the folder, every process of the uid and the record go, and the uid
// is the next disk's. Another person's session, folder, record and uid are
// as they were. A keeper that keeps no homes refuses it unavailable.
func TestARemovalOfAFolderDiskEndsItsSessionsAndFreesItsUID(t *testing.T) {
	k := keptKeeper(t)
	one, two := k.keptPath("vlt_one"), k.keptPath("vlt_two")
	if r := k.homeRequest(t, protocol.TypeHomeMake, "m1", one, testKeptFirst); r["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", r)
	}
	if r := k.homeRequest(t, protocol.TypeHomeMake, "m2", two, testKeptFirst+1); r["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", r)
	}
	a, rcA := k.spawnKept(t, "a", `echo kept > "$HOME/signin"; echo ready; sleep 600`, one, testKeptFirst)
	rcA.readUntil(t, func() bool { return strings.Contains(string(rcA.got[frame.StreamStdout]), "ready\n") })
	go func() { _, _ = io.Copy(io.Discard, rcA.conn) }()
	b, rcB := k.spawnKept(t, "b", `echo ready; sleep 600`, two, testKeptFirst+1)
	rcB.readUntil(t, func() bool { return strings.Contains(string(rcB.got[frame.StreamStdout]), "ready\n") })
	athanor := k.athanorOf("vlt_one")
	recordTwo := recordOf(k.s.cfg.Kept, k.athanorOf("vlt_two"))

	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDiskRemove, ID: "d1", Athanor: athanor})
	var said []string
	for {
		m := k.reply(t)
		if m["id"] == "d1" {
			if m["type"] != protocol.TypeDisk || m["state"] != protocol.DiskRemoved {
				t.Fatalf("the removal answered %v", m)
			}
			break
		}
		if m["spawn_id"] != a {
			t.Fatalf("waiting for the removal's answer: %v", m)
		}
		said = append(said, m["type"].(string))
	}
	if !slices.Equal(said, []string{protocol.TypeExited, protocol.TypeReleased}) {
		t.Fatalf("before its answer the removal said %v of the person's session, want its exit and its release", said)
	}
	for what, path := range map[string]string{"folder": k.s.cfg.Kept.DiskPath(athanor), "record": filepath.Join(k.s.cfg.Kept.Root, home.DisksDir, home.Person(athanor)+".json")} {
		if !gone(path) {
			t.Fatalf("the removed disk's %s is still there", what)
		}
	}
	if c, err := procfs.ScanUID("/proc", testKeptFirst, 0); err != nil || c.Live != 0 {
		t.Fatalf("a process of the removed disk's uid outlived the removal: %+v %v", c, err)
	}
	k.s.mu.Lock()
	_, bLive := k.s.spawns[b]
	k.s.mu.Unlock()
	if c, err := procfs.ScanUID("/proc", testKeptFirst+1, 0); !bLive || err != nil || c.Live == 0 {
		t.Fatalf("another person's session after the removal: held %t, %+v %v", bLive, c, err)
	}
	if !bytes.Equal(recordOf(k.s.cfg.Kept, k.athanorOf("vlt_two")), recordTwo) || gone(two) {
		t.Fatal("another person's disk changed with the removal")
	}
	if again := k.homeAnswerOf(t, "d2", athanor); again["state"] != protocol.DiskRemoved {
		t.Fatalf("asked again, the removal answered %v", again)
	}
	if r := k.homeRequest(t, protocol.TypeHomeMake, "m3", k.keptPath("vlt_three"), testKeptFirst); r["type"] != protocol.TypeHomeMade {
		t.Fatalf("the next person's disk is not given the removed disk's uid: %v", r)
	}
}

// A spawn in a place of the person's admitted before the removal's mark is
// refused once it is marked, before anything of it is made, its place
// freed: no start of a person whose disk is being removed is made, whatever
// it runs in.
func TestASpawnInAPlaceAdmittedBeforeTheMarkIsRefused(t *testing.T) {
	k := newVMKeeper(t)
	k.s.wall, k.s.imageDisks = false, false
	k.disk(t, "ath_a", "vlt_a1")
	k.place(t, "p-early", "ath_a")
	if _, code := k.s.markRemoving("a test's mark", "ath_a"); code != "" {
		t.Fatalf("the mark: %s", code)
	}
	k.s.handleSpawn(k.c, k.scratchReq("early", "p-early"))
	if m := k.next(t); m["type"] != "error" || m["id"] != "early" || m["code"] != protocol.CodeUnavailable {
		t.Fatalf("a spawn claiming a place admitted before the mark answered %v", m)
	}
	k.s.mu.Lock()
	_, held := k.c.places["p-early"]
	k.s.mu.Unlock()
	if held {
		t.Fatal("the refused spawn's place is still held")
	}
}

// homeAnswerOf sends a disk_remove of athanor and answers its reply.
func (k *keeper) homeAnswerOf(t *testing.T, id, athanor string) map[string]any {
	t.Helper()
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDiskRemove, ID: id, Athanor: athanor})
	return k.homeAnswer(t, id)
}

// A kept spawn whose start found its disk just before the removal's mark
// reads it again where it would be held and is refused, so none of its
// processes, nor any other of the disk's uid, outlives the answer removed.
func TestAStartThatFoundTheDiskBeforeItsMarkLeavesNoProcessOfItsUID(t *testing.T) {
	k := keptKeeper(t)
	path := k.keptPath("vlt_one")
	if r := k.homeRequest(t, protocol.TypeHomeMake, "m1", path, testKeptFirst); r["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", r)
	}
	athanor := k.athanorOf("vlt_one")
	held, release := make(chan struct{}), make(chan struct{})
	var once sync.Once
	k.s.measuring = func(string) { once.Do(func() { close(held); <-release }) }
	marked := make(chan struct{})
	k.s.removalStep = func(step string) {
		if step == "marked" {
			close(marked)
		}
	}
	maxBytes := uint64(1 << 30)
	req := keptRequest(t, k.attach, "a", `echo ready; sleep 600`, path, &maxBytes)
	if placed := k.placeOf(t, req.Place, k.kind(), athanor); placed["type"] != protocol.TypePlaced {
		t.Fatalf("the place answered %v", placed)
	}
	go k.s.handleSpawn(k.c, req)
	<-held
	go k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDiskRemove, ID: "d1", Athanor: athanor})
	<-marked
	close(release)

	refused := k.reply(t)
	made, _ := refused["spawn_id"].(string)
	if refused["type"] != protocol.TypeError || refused["id"] != "a" || refused["code"] != protocol.CodeUnavailable || made == "" {
		t.Fatalf("the start that found the disk before the mark answered %v, want refused once made", refused)
	}
	rc := k.accept(t)
	go func() { _, _ = io.Copy(io.Discard, rc.conn) }()
	if answer := k.homeAnswer(t, "d1", made); answer["state"] != protocol.DiskRemoved {
		t.Fatalf("the removal answered %v", answer)
	}
	if c, err := procfs.ScanUID("/proc", testKeptFirst, 0); err != nil || c.Live != 0 {
		t.Fatalf("a process of the removed disk's uid outlived the answer removed: %+v %v", c, err)
	}
	if !gone(k.s.cfg.Kept.DiskPath(athanor)) {
		t.Fatal("the removed disk's folder is still there")
	}
}

// On a keeper that gives spaces, a scratch session of the person claimed
// its place before the mark and is still resolving its hosts: the removal
// waits for its named place, past its bound answers removing, and the
// start, reading the mark where it would be held, is refused; its place's
// freeing finishes the removal.
func TestAPooledStartClaimedBeforeTheMarkIsRefusedAndFinishesTheRemoval(t *testing.T) {
	closeWithin(t, 300*time.Millisecond)
	k := keptKeeper(t)
	one := k.keptPath("vlt_one")
	if r := k.homeRequest(t, protocol.TypeHomeMake, "m1", one, testKeptFirst); r["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", r)
	}
	athanor := k.athanorOf("vlt_one")
	resolving, resolve := make(chan struct{}), make(chan struct{})
	var once sync.Once
	release := func() { once.Do(func() { close(resolve) }) }
	t.Cleanup(release)
	saved := lookupHost
	t.Cleanup(func() { lookupHost = saved })
	lookupHost = func(context.Context, string) ([]netip.Addr, error) {
		close(resolving)
		<-resolve
		return []netip.Addr{netip.MustParseAddr("203.0.113.7")}, nil
	}
	req := spawnRequest(t, k.attach, "s1", "true", map[string]string{}, false, 64<<20)
	req.Hosts = []string{"api.example.com"}
	if placed := k.placeOf(t, req.Place, k.kind(), athanor); placed["type"] != protocol.TypePlaced {
		t.Fatalf("the place answered %v", placed)
	}
	go k.s.handleSpawn(k.c, req)
	<-resolving
	if answer := k.homeAnswerOf(t, "d1", athanor); answer["state"] != protocol.DiskRemoving {
		t.Fatalf("a removal whose person's start is in flight past its bound answered %v", answer)
	}
	if gone(k.s.cfg.Kept.DiskPath(athanor)) {
		t.Fatal("the disk was retired while a start of its person's was in flight")
	}
	release()
	refused := k.reply(t)
	if refused["type"] != protocol.TypeError || refused["id"] != "s1" || refused["code"] != protocol.CodeUnavailable {
		t.Fatalf("the start claimed before the mark answered %v", refused)
	}
	if made, _ := refused["spawn_id"].(string); made != "" {
		rc := k.accept(t)
		go func() { _, _ = io.Copy(io.Discard, rc.conn) }()
	}
	eventually(t, "the removal's finish at the start's end", func() bool {
		return gone(k.s.cfg.Kept.DiskPath(athanor)) && recordOf(k.s.cfg.Kept, athanor) == nil
	})
	if c, err := procfs.ScanUID("/proc", testKeptFirst, 0); err != nil || c.Live != 0 {
		t.Fatalf("a process of the removed disk's uid outlived the removal: %+v %v", c, err)
	}
}

// A home's making that found the person's disk before the removal's mark,
// recorded on it and waiting for the uid's lock, is waited for under its
// home's lock before anything of the person is touched, so it never makes
// a folder on a disk already removed: it is answered first, and its home
// goes with the disk.
func TestAHomeMakeThatFoundTheDiskBeforeItsMarkIsWaitedFor(t *testing.T) {
	k := keptKeeper(t)
	k.share("ath_one", "vlt_one", "vlt_two")
	if r := k.homeRequest(t, protocol.TypeHomeMake, "m1", k.keptPath("vlt_one"), testKeptFirst); r["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", r)
	}
	lock := k.s.keptLock(testKeptFirst)
	lock.Lock()
	var once sync.Once
	unlock := func() { once.Do(lock.Unlock) }
	t.Cleanup(unlock)
	go k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: "m2", Home: "vlt_two", Athanor: "ath_one"})
	recorded := func(home string) bool {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		return k.s.homeDisk[home] != ""
	}
	eventually(t, "the second home's making waiting for its uid's lock", func() bool { return recorded("vlt_two") })
	var ended sync.Once
	endedAt := make(chan struct{})
	k.s.removalStep = func(step string) {
		if step == "ended" {
			ended.Do(func() { close(endedAt) })
		}
	}
	go k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDiskRemove, ID: "d1", Athanor: "ath_one"})
	// The removal waits at the making's home's lock, beside the making
	// itself, or it has passed it and ended the person's work.
	waiting := func() bool {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		l := k.s.homeOps["vlt_two"]
		return l != nil && l.refs == 2
	}
	eventually(t, "the removal at the making's home or past it", func() bool {
		select {
		case <-endedAt:
			return true
		default:
		}
		return waiting()
	})
	select {
	case <-endedAt:
		t.Fatal("the removal ended the person's work while a making of theirs that found the disk before the mark was under way")
	default:
	}
	unlock()
	if made := k.reply(t); made["id"] != "m2" || made["type"] != protocol.TypeHomeMade {
		t.Fatalf("the making that found the disk before the mark answered %v, want it first", made)
	}
	if answer := k.homeAnswer(t, "d1"); answer["state"] != protocol.DiskRemoved {
		t.Fatalf("the removal answered %v", answer)
	}
	if !gone(k.s.cfg.Kept.DiskPath("ath_one")) || recordOf(k.s.cfg.Kept, "ath_one") != nil || recorded("vlt_two") {
		t.Fatal("the removed disk, its record or the made home stayed")
	}
}
