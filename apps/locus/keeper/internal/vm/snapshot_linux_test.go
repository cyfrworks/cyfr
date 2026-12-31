// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package vm

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"net/netip"
)

func TestSnapshotMemoryIncludesWholePartiallyPluggedSlots(t *testing.T) {
	const ceiling = 8192
	boot := BootMiB(ceiling)
	for _, tc := range []struct{ plugged, want int }{
		{0, boot},
		{plugBlockMiB, boot + PlugMiB + 256},
		{128, boot + 128 + 256},
		{1024, boot + 1024 + 256},
		{2048, boot + 2048 + 256},
		{ceiling - boot, ceiling},
	} {
		if got := SnapshotMemoryMiB(boot, ceiling, tc.plugged); got != tc.want {
			t.Errorf("with %d MiB plugged, snapshot memory is %d MiB, want %d MiB", tc.plugged, got, tc.want)
		}
	}
}

// A machine is paused, written whole into its own folder and let go on, by the
// VMM's own API; one with no folder is never written.
func TestAMachineIsPausedAndWrittenIntoItsFolder(t *testing.T) {
	f := &fakeVMM{answer: says(http.StatusNoContent, "")}
	m := vmm(t, f)
	if err := m.Snapshot(t.Context()); err == nil || len(f.asked) != 0 {
		t.Fatalf("with nowhere to write it: %v, and the VMM was asked %q", err, f.asked)
	}
	m.save = "/ck/machines/40001-a"
	for _, step := range []func() error{
		func() error { return m.Pause(t.Context()) },
		func() error { return m.Snapshot(t.Context()) },
		func() error { return m.Go(t.Context()) },
	} {
		if err := step(); err != nil {
			t.Fatal(err)
		}
	}
	want := []string{
		`PATCH /vm {"state":"Paused"}`,
		`PUT /snapshot/create {"mem_file_path":"/ck/machines/40001-a/memory","snapshot_path":"/ck/machines/40001-a/vmstate","snapshot_type":"Full"}`,
		`PATCH /vm {"state":"Resumed"}`,
	}
	if !slices.Equal(f.asked, want) {
		t.Fatalf("the VMM was asked %q", f.asked)
	}
}

// A machine resumed is given its checkpoint and nothing else: no boot, no
// device, its memory mapped from its file, its vsock at its own folder's socket,
// and it stands still.
func TestAMachineResumedIsLoadedAndStandsStill(t *testing.T) {
	f := &fakeVMM{answer: says(http.StatusNoContent, "")}
	m := vmm(t, f)
	if err := m.configure(t.Context(), Config{Resume: "/ck/machines/40001-a", Disk: "/kept/x.img", VCPUs: 2, MemoryMiB: 1024, BootMiB: 512}); err != nil {
		t.Fatal(err)
	}
	want := `PUT /snapshot/load {"mem_backend":{"backend_path":"/ck/machines/40001-a/memory","backend_type":"File"},"resume_vm":false,` +
		`"snapshot_path":"/ck/machines/40001-a/vmstate","vsock_override":{"uds_path":"` + filepath.Join(m.dir, "vsock.sock") + `"}}`
	if !slices.Equal(f.asked, []string{want}) {
		t.Fatalf("the VMM was asked %q, want %s", f.asked, want)
	}
	refuses := vmm(t, &fakeVMM{answer: says(http.StatusBadRequest, `{"fault_message":"the state does not fit"}`)})
	if err := refuses.configure(t.Context(), Config{Resume: "/x"}); err == nil || !strings.Contains(err.Error(), "does not fit") {
		t.Fatalf("a refused load: %v", err)
	}
}

// answered is a rest whose guest answers each ask by how, which returns nothing
// for none.
func answered(t *testing.T, how func(q RestAsk) any) *Rest {
	t.Helper()
	host, guest := pipe(t)
	go func() {
		lines := NewRestReader(guest)
		for {
			q, err := ReadRestAsk(lines)
			if err != nil {
				return
			}
			line, _ := json.Marshal(how(q))
			if _, err := guest.Write(append(line, '\n')); err != nil {
				return
			}
		}
	}()
	return NewRest(host)
}

// A guest is taken to be seeded only by its proof: what it drew after, under the
// very entropy it was given in this rest. Every other answer is a failure.
func TestAGuestIsSeededByItsProofAlone(t *testing.T) {
	n := Network{Inner: netip.MustParseAddr("10.213.0.6"), Gateway: netip.MustParseAddr("10.213.0.5")}
	drawn := bytes.Repeat([]byte{7}, SeedBytes)
	at := time.Unix(1790000000, 5)
	var last RestAsk
	good := func(q RestAsk) RestAnswer {
		last = q
		return RestAnswer{Ask: q.Ask, ID: q.ID, Drawn: drawn, Proof: SeedProof(q.Entropy, q.ID, drawn)}
	}
	seed := func(how func(q RestAsk) any) error {
		return answered(t, how).Seed("r1", n, at, time.Now().Add(5*time.Second))
	}
	if err := seed(func(q RestAsk) any { return good(q) }); err != nil {
		t.Fatal(err)
	}
	if last.Ask != AskSeed || last.ID != "r1" || last.Now != at.UnixNano() || last.Inner != "10.213.0.6" || last.Gateway != "10.213.0.5" ||
		len(last.Entropy) != SeedBytes || bytes.Equal(last.Entropy, make([]byte, SeedBytes)) {
		t.Fatalf("the guest was asked %+v", last)
	}
	first := last.Entropy
	if err := seed(func(q RestAsk) any { return good(q) }); err != nil || bytes.Equal(first, last.Entropy) {
		t.Fatalf("two seeds are one: %v", err)
	}
	for name, how := range map[string]func(q RestAsk) any{
		"no proof":            func(q RestAsk) any { a := good(q); a.Proof = nil; return a },
		"of other entropy":    func(q RestAsk) any { a := good(q); a.Proof = SeedProof(first, q.ID, drawn); return a },
		"of another rest":     func(q RestAsk) any { a := good(q); a.Proof = SeedProof(q.Entropy, "r0", drawn); return a },
		"over other bytes":    func(q RestAsk) any { a := good(q); a.Drawn = bytes.Repeat([]byte{8}, SeedBytes); return a },
		"over nothing drawn":  func(q RestAsk) any { a := good(q); a.Drawn, a.Proof = nil, SeedProof(q.Entropy, q.ID, nil); return a },
		"another ask's":       func(q RestAsk) any { a := good(q); a.Ask = AskGo; return a },
		"another rest's word": func(q RestAsk) any { a := good(q); a.ID = "r0"; return a },
		"no answer":           func(RestAsk) any { return "x" },
	} {
		if err := seed(how); err == nil {
			t.Errorf("%s: taken as seeded", name)
		}
	}
	err := seed(func(q RestAsk) any { return RestAnswer{Ask: q.Ask, ID: q.ID, Refused: "no\nsuch thing"} })
	if !errors.Is(err, ErrRefused) || errors.Is(err, ErrNoRest) || strings.Contains(err.Error(), "\n") {
		t.Fatalf("a refusal: %v", err)
	}
	err = seed(func(q RestAsk) any { return RestAnswer{Ask: q.Ask, ID: q.ID, Refused: "no", None: true} })
	if !errors.Is(err, ErrRefused) || !errors.Is(err, ErrNoRest) {
		t.Fatalf("a refusal of a guest at no such rest: %v", err)
	}
}
