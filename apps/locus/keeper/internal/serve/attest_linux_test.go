// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"testing"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/attested"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const attestBoot = "bb_4f3c2a1e9d8b7c6a5f4e3d2c1b0a9f8e"

// attests asks what is said of the VM of the session of place, and answers it,
// held to its signature, or the code it was refused with.
func (k *vmKeeper) attests(t *testing.T, place string, wakes bool) (is attested.VM, said bool, code string) {
	t.Helper()
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeAttest, ID: "at", Place: place, Boot: attestBoot, Generation: 7, Wakes: &wakes})
	m := k.next(t)
	if m["id"] != "at" {
		t.Fatalf("the attest is answered %v", m)
	}
	if m["type"] == "error" {
		return is, false, m["code"].(string)
	}
	if m["vm"] == nil {
		return is, false, ""
	}
	raw, _ := json.Marshal(m["vm"])
	var vm protocol.AttestedVM
	if err := json.Unmarshal(raw, &vm); err != nil {
		t.Fatal(err)
	}
	is = attested.VM{Incarnation: vm.Incarnation, Checkpoint: vm.Checkpoint, Resumed: vm.Resumed}
	statement, err := attested.Statement(is, attested.Of{Athanor: mine, Service: k.s.locus.Name, Boot: attestBoot, Generation: 7})
	signature, _ := macenvelope.DecodeURL(vm.Signature)
	if err != nil || !ed25519.Verify(k.s.locus.Key().Public().(ed25519.PublicKey), []byte(statement), signature) {
		t.Fatalf("%q is not signed by this Locus's key, %v", statement, err)
	}
	return is, true, ""
}

// What is said of a person's VM is which disk it has, that disk's last checkpoint,
// and whether that is of the very VM that runs: so one that slept and went on is
// told from one that booted since, on the same disk.
func TestAVMIsAttestedAsTheOneThatWentOnOrAnother(t *testing.T) {
	k, _ := homedSleepKeeper(t)
	place := "p-s-" + nameOf(mine)
	is := func(place string, wakes bool, checkpoint uint64, resumed bool) {
		t.Helper()
		want := attested.VM{Incarnation: k.written(t, mine).Incarnation, Checkpoint: checkpoint, Resumed: resumed}
		if got, said, code := k.attests(t, place, wakes); !said || got != want || !attested.Incarnation(got.Incarnation) {
			t.Fatalf("it is said to be %+v, %t %q, and is %+v", got, said, code, want)
		}
	}
	_, conn := k.waits(t, mine)
	is(place, false, 0, false)
	k.sleeps(t, mine)

	// Of one that sleeps nothing is said, and asking wakes nothing.
	if _, said, code := k.attests(t, place, false); said || code != protocol.CodeUnavailable || !k.asleep(mine) {
		t.Fatalf("asleep it is said to be something, %t %q", said, code)
	}
	is(place, true, 1, true)
	if n := len(k.guest.booted()); n != 2 || k.asleep(mine) {
		t.Fatalf("%d VMMs were started for a program that is gone on with", n)
	}
	k.reaches(t, conn, "work")

	// Whatever had it not sleep after all, it is the VM of that checkpoint still.
	k.rests(place, true)
	f := k.guest.booted()[1]
	f.set(func(f *fakeVM) {
		f.says = quietSays
		f.on = func(what string) error {
			if what == "snapshot" {
				f.set(func(f *fakeVM) { f.on = nil })
				return errors.New("no")
			}
			return nil
		}
	})
	moveClock(t, admission.SleepAfter)
	k.s.admitTick()
	k.said(t, "is not put to sleep, and runs on")
	checkpoint, _ := k.record(t, mine)
	is(place, true, checkpoint, checkpoint > 0)

	// The next VM of the disk is another.
	f.Kill()
	k.expect(t, "exited")
	k.expect(t, "released")
	k.session(t, "next", mine, folderOf(mine), nil)
	is("p-next", true, checkpoint, false)
}

// Nothing is said for a place that is no session's of the role that asks, or by a
// keeper that no home knows, and that a session is in no VM is said so.
func TestNothingIsAttestedOfWhatIsNoPersonsVM(t *testing.T) {
	k, _ := homedSleepKeeper(t)
	k.waits(t, mine)
	place := "p-s-" + nameOf(mine)
	refused := func(why, place string) {
		t.Helper()
		if _, said, code := k.attests(t, place, true); said || code != protocol.CodeUnavailable {
			t.Errorf("%s: it is said to be something, %t %q", why, said, code)
		}
	}
	refused("no such place", "p-none")
	k.place(t, "p-placed", mine)
	refused("a place with no session", "p-placed")
	k.c.role.spec.Kept = false
	refused("a role that runs no programs", place)
	k.c.role.spec.Kept = true

	k.s.mu.Lock()
	m := k.c.places[place].machine
	k.c.places[place].machine = nil
	k.s.mu.Unlock()
	if _, said, code := k.attests(t, place, true); said || code != "" {
		t.Errorf("of a session in no VM something is said, %t %q", said, code)
	}
	k.s.mu.Lock()
	k.c.places[place].machine = m
	k.s.mu.Unlock()
	// One whose disk has no identity on record is told from no other.
	k.s.mu.Lock()
	d := *k.s.disks[mine]
	d.Incarnation = ""
	k.s.disks[mine] = &d
	k.s.mu.Unlock()
	if _, said, code := k.attests(t, place, true); said || code != "" {
		t.Errorf("of a disk of no identity something is said, %t %q", said, code)
	}
}
