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

const (
	attestBoot  = "bb_4f3c2a1e9d8b7c6a5f4e3d2c1b0a9f8e"
	attestNonce = "5e4d3c2b1a09f8e7d6c5b4a392817060"
)

// attests asks what is said of the VM of the session of place, and answers it,
// held to its signature, or the code it was refused with.
func (k *vmKeeper) attests(t *testing.T, place string, wakes bool) (is attested.VM, said bool, code string) {
	t.Helper()
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeAttest, ID: "at", Place: place, Boot: attestBoot, Generation: 7, Nonce: attestNonce, Wakes: &wakes})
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
	is = attested.VM{Incarnation: vm.Incarnation, Checkpoint: vm.Checkpoint, ID: vm.ID}
	statement, err := attested.Statement(is, attested.Of{Athanor: mine, Service: k.s.locus.Name, Boot: attestBoot, Generation: 7, Nonce: attestNonce})
	signature, _ := macenvelope.DecodeURL(vm.Signature)
	if err != nil || !ed25519.Verify(k.s.locus.Key().Public().(ed25519.PublicKey), []byte(statement), signature) {
		t.Fatalf("%q is not signed by this Locus's key, %v", statement, err)
	}
	return is, true, ""
}

// What is said of a person's VM is which disk it has, that disk's last checkpoint,
// and which VM it is. The one that slept is the same however often it did, and one
// that boots on its disk after it is another: with no checkpoint between them, and
// once it slept too.
func TestAVMIsAttestedAsTheOneThatWentOnOrAnother(t *testing.T) {
	k, _ := homedSleepKeeper(t)
	place := "p-s-" + nameOf(mine)
	is := func(wakes bool, checkpoint uint64) string {
		t.Helper()
		got, said, code := k.attests(t, place, wakes)
		want := attested.VM{Incarnation: k.written(t, mine).Incarnation, Checkpoint: checkpoint, ID: got.ID}
		if !said || got != want || !attested.Drawn(got.Incarnation) || !attested.Drawn(got.ID) {
			t.Fatalf("it is said to be %+v, %t %q, and is %+v", got, said, code, want)
		}
		return got.ID
	}
	_, conn := k.waits(t, mine)
	first := is(false, 0)
	k.sleeps(t, mine)

	// Of one that sleeps nothing is said, and asking wakes nothing.
	if _, said, code := k.attests(t, place, false); said || code != protocol.CodeUnavailable || !k.asleep(mine) {
		t.Fatalf("asleep it is said to be something, %t %q", said, code)
	}
	if again := is(true, 1); again != first {
		t.Fatalf("it went on as %s, and slept as %s", again, first)
	}
	if n := len(k.guest.booted()); n != 2 || k.asleep(mine) {
		t.Fatalf("%d VMMs were started for a program that is gone on with", n)
	}
	k.reaches(t, conn, "work")

	// Whatever had it not sleep after all, it is that VM still.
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
	if again := is(true, checkpoint); again != first {
		t.Fatalf("it runs on as %s, and was %s", again, first)
	}

	// The next VM of the disk is another, though no checkpoint was made between them.
	f.Kill()
	k.expect(t, "exited")
	k.expect(t, "released")
	_, conn = k.session(t, "s-"+nameOf(mine), mine, folderOf(mine), nil)
	t.Cleanup(func() { _ = conn.Close() })
	k.guest.booted()[2].set(func(f *fakeVM) { f.says = quietSays })
	k.settled(t, 900*mib)
	k.rests(place, true)
	second := is(false, checkpoint)
	if second == first {
		t.Fatalf("another VM of the disk is said to be %s too", first)
	}
	// And it is once it slept, of a later checkpoint.
	k.sleeps(t, mine)
	if again := is(true, checkpoint+1); again != second {
		t.Fatalf("it went on as %s, and slept as %s", again, second)
	}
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
