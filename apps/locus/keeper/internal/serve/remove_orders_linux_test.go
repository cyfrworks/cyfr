// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/packview"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// A write that put a marked record in place and then failed leaves the
// keeper knowing the mark, read back: the person's packs are closed with
// it, and a hold of them is refused unavailable.
func TestAMarkAFailedWriteLeftInPlaceClosesThePacks(t *testing.T) {
	// The record is read back as the keeper's, uid 0's.
	if os.Getuid() != 0 {
		t.Skip("a disk's record is read back as uid 0's")
	}
	me := os.Getuid()
	kept := &home.Kept{Root: t.TempDir(), First: me, Last: me}
	if err := os.Mkdir(filepath.Join(kept.Root, home.DisksDir), 0o700); err != nil {
		t.Fatal(err)
	}
	s, c, replies := channelServer(t, kept)
	store := packview.New(filepath.Join(kept.Root, packview.DirName))
	s.packs = store
	t.Cleanup(func() { _ = os.Chmod(filepath.Join(kept.Root, packview.DirName), 0o700); chmodTree(kept.Root) })
	handle := func(req *protocol.Request) map[string]any {
		t.Helper()
		s.handle(c, req)
		line, _, err := replies.Next()
		if err != nil {
			t.Fatal(err)
		}
		var m map[string]any
		_ = json.Unmarshal(line, &m)
		return m
	}
	hold := func(athanor, lifetime, digest string) map[string]any {
		return handle(packsLine(t, map[string]any{"type": protocol.TypePacksHold, "id": "h-" + lifetime, "athanor": athanor, "lifetime": lifetime, "digest": digest}))
	}
	part := func(athanor, lifetime, digest string, seq int, last bool, data []byte) map[string]any {
		return handle(packsLine(t, map[string]any{
			"type": protocol.TypePacksPut, "id": "p-" + lifetime, "athanor": athanor, "lifetime": lifetime, "digest": digest,
			"seq": seq, "last": last, "data": base64.StdEncoding.EncodeToString(data),
		}))
	}
	stream := packStream(t, map[string]string{"p/a": "a"})
	const other = "ath_other"
	for _, a := range []string{testAthanor, other} {
		if got := putAll(t, handle, a, "lt_1", setDigest(a), stream); got[len(got)-1]["state"] != protocol.PacksHeld {
			t.Fatalf("%s's put answered %v", a, got)
		}
	}
	under := packStream(t, map[string]string{"p/b": strings.Repeat("b", 4096)})
	if r := part(testAthanor, "lt_2", setDigest("under way"), 0, false, under[:512]); r["state"] != protocol.PacksTaken {
		t.Fatalf("the put under way's first part: %v", r)
	}
	s.writeDisk = func(d home.Disk) error {
		if err := kept.WriteDisk(d); err != nil {
			t.Fatal(err)
		}
		return os.ErrPermission
	}
	answer := handle(packsLine(t, map[string]any{"type": protocol.TypeDiskRemove, "id": "d", "athanor": testAthanor}))
	record, err := kept.ReadDisk(testAthanor)
	if err != nil || !record.Removing || answer["code"] != protocol.CodeInternal {
		t.Fatalf("expected marked record and internal, got %v %v %v", record, err, answer)
	}
	if after := hold(testAthanor, "lt_check", setDigest(testAthanor)); after["code"] != protocol.CodeUnavailable {
		t.Errorf("published mark, removal returned %v, packs hold returned %v", answer, after)
	}
}

// A part of a put registered before the person's packs were closed is
// refused unavailable, its final part among them, and takes nothing; a put
// begun after the record is gone is taken.
func TestAPutsLaterPartAfterThePacksCloseIsRefused(t *testing.T) {
	me := os.Getuid()
	kept := &home.Kept{Root: t.TempDir(), First: me, Last: me}
	if err := os.Mkdir(filepath.Join(kept.Root, home.DisksDir), 0o700); err != nil {
		t.Fatal(err)
	}
	s, c, replies := channelServer(t, kept)
	store := packview.New(filepath.Join(kept.Root, packview.DirName))
	s.packs = store
	t.Cleanup(func() { _ = os.Chmod(filepath.Join(kept.Root, packview.DirName), 0o700); chmodTree(kept.Root) })
	handle := func(req *protocol.Request) map[string]any {
		t.Helper()
		s.handle(c, req)
		line, _, err := replies.Next()
		if err != nil {
			t.Fatal(err)
		}
		var m map[string]any
		_ = json.Unmarshal(line, &m)
		return m
	}
	hold := func(athanor, lifetime, digest string) map[string]any {
		return handle(packsLine(t, map[string]any{"type": protocol.TypePacksHold, "id": "h-" + lifetime, "athanor": athanor, "lifetime": lifetime, "digest": digest}))
	}
	part := func(athanor, lifetime, digest string, seq int, last bool, data []byte) map[string]any {
		return handle(packsLine(t, map[string]any{
			"type": protocol.TypePacksPut, "id": "p-" + lifetime, "athanor": athanor, "lifetime": lifetime, "digest": digest,
			"seq": seq, "last": last, "data": base64.StdEncoding.EncodeToString(data),
		}))
	}
	stream := packStream(t, map[string]string{"p/a": "a"})
	const other = "ath_other"
	for _, a := range []string{testAthanor, other} {
		if got := putAll(t, handle, a, "lt_1", setDigest(a), stream); got[len(got)-1]["state"] != protocol.PacksHeld {
			t.Fatalf("%s's put answered %v", a, got)
		}
	}
	under := packStream(t, map[string]string{"p/b": strings.Repeat("b", 4096)})
	if r := part(testAthanor, "lt_2", setDigest("under way"), 0, false, under[:512]); r["state"] != protocol.PacksTaken {
		t.Fatalf("the put under way's first part: %v", r)
	}
	var final map[string]any
	s.removalStep = func(step string) {
		if step == "ended" {
			final = part(testAthanor, "lt_2", setDigest("under way"), 1, true, under[512:])
		}
	}
	answer := handle(packsLine(t, map[string]any{"type": protocol.TypeDiskRemove, "id": "d", "athanor": testAthanor}))
	fresh := putAll(t, handle, testAthanor, "lt_next", setDigest("new"), stream)
	t.Logf("remove=%v, fresh upload=%v", answer, fresh[len(fresh)-1])
	if after := hold(testAthanor, "lt_check", setDigest("new")); after["state"] != protocol.PacksHeld {
		t.Fatalf("fresh upload not held: %v", after)
	}
	if final["code"] != protocol.CodeUnavailable {
		t.Errorf("a final part received after closure answered %v", final)
	}
}

// A place of the person's admitted and never claimed, dropped while a
// start of theirs is in flight, lowers no count: only a claim raised it.
// The removal still waits for the start, which is refused, never spawned.
func TestADroppedPlaceLeavesAStartInFlightCounted(t *testing.T) {
	if _, err := os.Stat(home.Mke2fs); err != nil {
		t.Skipf("this host has no %s for a person's image: %v", home.Mke2fs, err)
	}
	saved := keptTaken
	t.Cleanup(func() { keptTaken = saved })
	keptTaken = func(*home.Kept) (map[int]bool, error) { return map[int]bool{}, nil }
	k := newVMKeeper(t)
	k.disk(t, "ath_a")
	resolving, resolve := make(chan struct{}), make(chan struct{})
	released := false
	release := func() {
		if !released {
			released = true
			close(resolve)
		}
	}
	t.Cleanup(release)
	before := lookupHost
	t.Cleanup(func() { lookupHost = before })
	lookupHost = func(context.Context, string) ([]netip.Addr, error) {
		close(resolving)
		<-resolve
		return []netip.Addr{netip.MustParseAddr("203.0.113.7")}, nil
	}
	k.s.removalStep = func(step string) {
		if step == "standing" {
			release()
		}
	}
	k.place(t, "p-s1", "ath_a")
	k.place(t, "p-s2", "ath_a")
	req := k.scratchReq("s1", "p-s1")
	req.Hosts = []string{"api.example.com"}
	go k.s.handleSpawn(k.c, req)
	<-resolving
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDrop, Place: "p-s2"})
	answer, lines := k.removal(t, "d1", "ath_a")
	release()
	var started map[string]any
	for _, m := range lines {
		if m["id"] == "s1" {
			started = m
		}
	}
	if started == nil {
		started = k.next(t)
	}
	if started["type"] == protocol.TypeSpawned {
		t.Fatalf("after the removal answered %v, the start in flight was spawned: %v", answer["state"], started)
	}
}
