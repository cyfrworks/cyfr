// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"bytes"
	"fmt"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// What the host takes from a guest as a number is bounded before it enters
// the ledger, a counter or a report: a session's reading by its VM's
// memory, a home's measure by its image, and an exit by what an exit can
// be. A guest that lies harms only its own person.

// @Opus2's (4521 fail 4): a guest's reading of 2^54 bytes, in a report
// that carries another person's counters too.
func TestAGuestsReadingStaysWithinTheReportsNumbers(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.disk(t, "ath_b", "vlt_b1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	k.session(t, "s2", "ath_b", "vlt_b1", nil)
	first := k.guest.booted()[0]
	k.guest.mu.Lock()
	k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
		if f != first || req["type"] != protocol.TypeMeasure {
			return nil, false
		}
		id, _ := req["id"].(string)
		return []any{protocol.NewMeasured(id, protocol.Whose{Kind: "program"}, protocol.Reading{Bytes: 1 << 54, CPUUs: 1 << 54}, 0)}, true
	}
	k.guest.mu.Unlock()
	first.mu.Lock()
	first.cpu = 3_000_000
	first.mu.Unlock()
	k.s.read()()
	k.s.read()()
	// What the place's measure answers is its reading: held too.
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeMeasure, ID: "m1", Place: "p-s1"})
	if cpu := k.expect(t, "measured")["cpu_us"].(float64); cpu > float64(protocol.MaxRev) {
		t.Errorf("person A's session measures %.0f µs of processor time, past %d", cpu, uint64(protocol.MaxRev))
	}
	req, perr := protocol.ParseRequest([]byte(`{"v":21,"type":"report","id":"r1","after":0}`))
	if perr != nil {
		t.Fatal(perr.Detail)
	}
	k.s.handle(k.c, req)
	report := k.expect(t, "reported")["report"].(map[string]any)
	athanors := map[string]bool{}
	for _, c := range report["counters"].([]any) {
		c := c.(map[string]any)
		athanors[fmt.Sprint(c["athanor"])] = true
		for _, n := range []string{"bytes", "peak_bytes", "mib_ms", "measured_ms", "cpu_ms"} {
			if v, ok := c[n].(float64); ok && v > float64(protocol.MaxRev) {
				t.Errorf("counter of %v: %s is %.0f, past %d, in a report that carries %v's counters", c["athanor"], n, v, uint64(protocol.MaxRev), athanors)
			}
		}
		if v, ok := c["peak_bytes"].(float64); ok && c["athanor"] == "ath_a" && v > float64(ceilingOf(k)) {
			t.Errorf("person A's peak is %.0f, past their VM's %d bytes", v, ceilingOf(k))
		}
	}
	if !athanors["ath_a"] || !athanors["ath_b"] {
		t.Fatalf("the report's counters are of %v, want both people's", athanors)
	}
}

// A person's VM's processor time reaches their counters through both of
// its readings: the VMM's group's, the host's own, and each session's, its
// guest's word. Three rounds of a VMM at 1, 2 and 3 s and a session at
// 0.4, 0.8 and 1.2 s: a round reads the two side by side, and each of the
// eight orders of first readings counts the session and the computer each
// at least 0.8 s and the two together 2 to 3 s.
func TestAVMsProcessorTimeReachesItsCounters(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	var guestCPU atomic.Uint64
	k.guest.mu.Lock()
	k.guest.answer = func(_ *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] != protocol.TypeMeasure {
			return nil, false
		}
		id, _ := req["id"].(string)
		return []any{protocol.NewMeasured(id, protocol.Whose{Kind: "program"}, protocol.Reading{Bytes: 1 << 20, CPUUs: guestCPU.Load()}, 0)}, true
	}
	k.guest.mu.Unlock()
	for round := uint64(1); round <= 3; round++ {
		f.mu.Lock()
		f.cpu = round * 1_000_000
		f.mu.Unlock()
		guestCPU.Store(round * 400_000)
		k.s.read()()
	}
	req, perr := protocol.ParseRequest([]byte(`{"v":21,"type":"report","id":"r1","after":0}`))
	if perr != nil {
		t.Fatal(perr.Detail)
	}
	k.s.handle(k.c, req)
	cpu := map[string]float64{}
	for _, c := range k.expect(t, "reported")["report"].(map[string]any)["counters"].([]any) {
		c := c.(map[string]any)
		if c["athanor"] == "ath_a" {
			cpu[c["kind"].(string)] += c["cpu_ms"].(float64)
		}
	}
	program, computer := cpu[protocol.KindProgram], cpu[protocol.KindComputer]
	if program < 800 || computer < 800 || program+computer < 2000 || program+computer > 3000 {
		t.Fatalf("the session was counted %.0f ms and the computer %.0f ms of a VMM's 3,000 ms and a session's 1,200 ms", program, computer)
	}
}

// A guest's measure of a home of 2^54 bytes is answered as no more than
// its image holds.
func TestAGuestsHomeMeasureIsHeldToItsImage(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	k.guest.mu.Lock()
	k.guest.answer = func(_ *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] != protocol.TypeHomeMeasure {
			return nil, false
		}
		id, _ := req["id"].(string)
		return []any{protocol.NewHomeMeasured(id, 1<<54)}, true
	}
	k.guest.mu.Unlock()
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMeasure, ID: "m1", Home: "vlt_a1", Athanor: "ath_a"})
	m := k.expect(t, "home_measured")
	if got := m["bytes"].(float64); got > float64(home.ImageBytes) {
		t.Fatalf("a home was measured at %.0f bytes, past its image's %d", got, uint64(home.ImageBytes))
	}
}

// A guest's exit whose code no exit has (2^54) and whose memory word is
// none of an exited's is said as SIGKILL with no memory word, and counts no
// kill; an exit a guest's keeper could send is passed as it is.
func TestAGuestsExitIsReadAsAnExitCanBe(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1", "vlt_a2")
	ends := map[string]map[string]any{
		"s1": {"code": 1 << 54, "signal": nil, "memory": "everything"},
		"s2": {"code": nil, "signal": "SIGTERM", "memory": protocol.MemoryCap},
	}
	n := 0
	k.guest.mu.Lock()
	k.guest.answer = func(_ *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] != protocol.TypeSpawn {
			return nil, false
		}
		n++
		id, _ := req["id"].(string)
		spawnID := fmt.Sprintf("%032x", 100+n)
		end := ends[fmt.Sprintf("s%d", n)]
		k.guest.mu.Lock()
		k.guest.spawns[spawnID] = true
		k.guest.mu.Unlock()
		exited := map[string]any{"v": protocol.Version, "type": "exited", "spawn_id": spawnID, "code": end["code"], "signal": end["signal"], "memory": end["memory"]}
		return []any{protocol.NewSpawned(id, spawnID, 40001, 77), exited}, true
	}
	k.guest.mu.Unlock()
	for _, c := range []struct {
		id, home       string
		code           any
		signal, memory any
	}{
		{"s1", "vlt_a1", nil, "SIGKILL", nil},
		{"s2", "vlt_a2", nil, "SIGTERM", protocol.MemoryCap},
	} {
		k.place(t, "p-"+c.id, "ath_a")
		k.s.handleSpawn(k.c, k.spawnReq(c.id, "p-"+c.id, c.home, nil))
		spawnID := k.expect(t, "spawned")["spawn_id"].(string)
		m := k.expect(t, "exited")
		if m["code"] != c.code || m["signal"] != c.signal || m["memory"] != c.memory {
			t.Errorf("%s: exited with code %v, signal %v, memory %v; want %v, %v, %v", c.id, m["code"], m["signal"], m["memory"], c.code, c.signal, c.memory)
		}
		ms := int64(0)
		k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: spawnID, GraceMs: &ms})
		k.expect(t, "released")
	}
}

// What a guest says was refused to a session comes to its role before the exit of
// one that has ended by the time its spawn is answered.
func TestAQuickSessionsRefusalsComeBeforeItsExit(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	code := 6
	k.guest.mu.Lock()
	k.guest.answer = func(_ *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] != protocol.TypeSpawn {
			return nil, false
		}
		id, _ := req["id"].(string)
		spawnID := fmt.Sprintf("%032x", 100)
		k.guest.mu.Lock()
		k.guest.spawns[spawnID] = true
		k.guest.mu.Unlock()
		return []any{protocol.NewSpawned(id, spawnID, 40001, 77), protocol.NewHostRefused(spawnID, notNamed("a.example.com")),
			protocol.NewHostRefused(spawnID, protocol.RefusedHost{Host: "six.example.com", Reason: protocol.ReasonNoIPv4}),
			protocol.NewExited(spawnID, &code, nil, nil)}, true
	}
	k.guest.mu.Unlock()
	k.place(t, "p-1", "ath_a")
	k.s.handleSpawn(k.c, k.spawnReq("s1", "p-1", "vlt_a1", nil))
	id := k.expect(t, "spawned")["spawn_id"].(string)
	for _, want := range []string{"host_refused a.example.com not_named", "host_refused six.example.com no_ipv4", "exited <nil> <nil>"} {
		m := k.next(t)
		if got := fmt.Sprint(m["type"], " ", m["host"], " ", m["reason"]); got != want || m["spawn_id"] != id {
			t.Errorf("its role hears %q, want %q", got, want)
		}
	}
	ms := int64(0)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
	k.expect(t, "released")
}

// A guest's words reach the keeper's log quoted and bounded, never raw
// (5444's note): a refusal whose code holds a newline and a forged line
// leaves one line of the keeper's, its code quoted in it.
func TestAGuestsWordsReachTheLogQuoted(t *testing.T) {
	k := newVMKeeper(t)
	var log bytes.Buffer
	k.s.log = logx.NewWriter(&log, "cyfr-locus", false)
	k.disk(t, "ath_a", "vlt_a1")
	forged := "capacity\n[cyfr-locus] error: the VM of another person ended"
	k.guest.mu.Lock()
	k.guest.answer = func(_ *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] != protocol.TypePlace {
			return nil, false
		}
		id, _ := req["id"].(string)
		return []any{map[string]any{"v": protocol.Version, "type": "error", "id": id, "code": forged}}, true
	}
	k.guest.mu.Unlock()
	k.place(t, "p-s1", "ath_a")
	k.s.handleSpawn(k.c, k.spawnReq("s1", "p-s1", "vlt_a1", nil))
	if m := k.next(t); m["type"] != "error" {
		t.Fatalf("a spawn whose place the guest refused answered %v", m)
	}
	said := log.String()
	for _, line := range strings.Split(said, "\n") {
		if strings.HasPrefix(line, "[cyfr-locus] error: the VM of another person ended") {
			t.Fatalf("a guest's code forged a line of the keeper's log:\n%s", said)
		}
	}
	if !strings.Contains(said, strconv.Quote(forged)) {
		t.Fatalf("the guest's code is not in the log quoted:\n%s", said)
	}
}

// A guest's pid for its session's leader is passed on only as a pid a
// Linux kernel gives, else as none known (5444's note): 2^40 and -5 reach
// the role as 0, 77 as 77.
func TestAGuestsPIDIsHeldToAPid(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1", "vlt_a2", "vlt_a3")
	pids := []int{1 << 40, -5, 77}
	n := 0
	k.guest.mu.Lock()
	k.guest.answer = func(_ *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] != protocol.TypeSpawn {
			return nil, false
		}
		id, _ := req["id"].(string)
		spawnID := fmt.Sprintf("%032x", 200+n)
		k.guest.mu.Lock()
		k.guest.spawns[spawnID] = true
		k.guest.mu.Unlock()
		pid := pids[n]
		n++
		return []any{protocol.NewSpawned(id, spawnID, 40001, pid)}, true
	}
	k.guest.mu.Unlock()
	for i, want := range []float64{0, 0, 77} {
		id := fmt.Sprintf("s%d", i+1)
		k.place(t, "p-"+id, "ath_a")
		k.s.handleSpawn(k.c, k.spawnReq(id, "p-"+id, fmt.Sprintf("vlt_a%d", i+1), nil))
		if m := k.expect(t, "spawned"); m["pid"] != want {
			t.Fatalf("a guest's pid %d reached the role as %v, want %v", pids[i], m["pid"], want)
		}
	}
}

// A guest's line that does not decode, its number past every integer, ends
// its VM with a reason whose guest bytes are quoted and cut: the keeper's
// log line about it is short.
func TestAnUndecodableGuestLineReachesTheLogCut(t *testing.T) {
	if _, err := parseAnswer([]byte(`{"type":"placed","id":"x","pid":1` + strings.Repeat("9", 1<<20) + `}`)); err == nil || len(err.Error()) > 300 {
		t.Fatalf("an undecodable line answered %d bytes: %.120q", len(fmt.Sprint(err)), err)
	}
}

// The budget of a guest's lines that answer no request: what a healthy
// guest sends never comes near it, its 32 sessions each exiting, released
// and refused a release every second for a minute, and a guest that floods
// valid lines at the line bound overdraws it at its second.
func TestAGuestsUnansweredLinesAreHeldToABudget(t *testing.T) {
	at := time.Unix(0, 0)
	healthy := &guestLink{}
	exited := len(`{"v":21,"type":"exited","spawn_id":"0123456789abcdef0123456789abcdef","code":0,"signal":null,"memory":null}`) + 1
	released := len(`{"v":21,"type":"released","spawn_id":"0123456789abcdef0123456789abcdef"}`) + 1
	refused := len(`{"v":21,"type":"error","spawn_id":"0123456789abcdef0123456789abcdef","code":"unknown_spawn"}`) + 1
	for second := 0; second < 60; second++ {
		for session := 0; session < 32; session++ {
			for _, n := range []int{exited, released, refused} {
				if !healthy.spend(n, at.Add(time.Duration(second)*time.Second)) {
					t.Fatalf("a healthy guest's lines overdrew the budget at second %d", second)
				}
			}
		}
	}
	if healthy.budget < unansweredBurst*0.9 {
		t.Fatalf("a healthy guest's busiest minute left %.0f of the budget's %.0f bytes", healthy.budget, unansweredBurst)
	}
	flood := &guestLink{}
	line := protocol.MaxLineBytes + 1
	if !flood.spend(line, at) {
		t.Fatal("one line at the bound overdrew the budget")
	}
	if flood.spend(line, at.Add(9*time.Millisecond)) {
		t.Fatal("a second line at the bound 9 ms later, as a flood at 115 MiB/s sends it, did not overdraw the budget")
	}
}

// A guest that sends lines answering no request past its budget ends its
// VM, as one that stops answering does.
func TestAGuestPastItsUnansweredBudgetEndsItsVM(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	f.mu.Lock()
	control := f.controls[0]
	f.mu.Unlock()
	junk := []byte(`{"v":21,"type":"error","code":"` + strings.Repeat("x", protocol.MaxLineBytes-64) + `"}` + "\n")
	go func() {
		for i := 0; i < 4; i++ {
			if _, err := control.Write(junk); err != nil {
				return
			}
		}
	}()
	vmEventually(t, "the VM's end past its guest's budget", f.ended)
	k.expect(t, "exited")
}
