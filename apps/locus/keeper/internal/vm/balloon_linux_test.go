// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package vm

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeVMM is a VMM's API on a machine's own socket: it keeps each request and
// answers by answer.
type fakeVMM struct {
	mu     sync.Mutex
	asked  []string
	answer func(w http.ResponseWriter, r *http.Request)
}

// vmm is a machine whose VMM is f, under this test's own ids.
func vmm(t *testing.T, f *fakeVMM) *Machine {
	t.Helper()
	dir, err := os.MkdirTemp("", "vmm") // short, for a socket's path
	if err != nil {
		t.Fatal(err)
	}
	m := &Machine{dir: dir, uid: os.Getuid(), gid: os.Getgid()}
	ln, err := net.Listen("unix", m.api())
	if err != nil {
		t.Fatal(err)
	}
	s := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		f.mu.Lock()
		f.asked = append(f.asked, strings.TrimSpace(r.Method+" "+r.URL.Path+" "+string(body)))
		f.mu.Unlock()
		f.answer(w, r)
	})}
	go func() { _ = s.Serve(ln) }()
	t.Cleanup(func() { _ = s.Close(); _ = os.RemoveAll(dir) })
	return m
}

func says(status int, body string) func(http.ResponseWriter, *http.Request) {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(status)
		_, _ = io.WriteString(w, body)
	}
}

// Every machine boots with an empty balloon that gives its pages back before
// the guest ends a process, reports free pages and says what the guest holds.
func TestAMachineBootsWithAnEmptyBalloonThatSaysWhatItsGuestHolds(t *testing.T) {
	m := &Machine{dir: "/run/locus/machines/30201-x"}
	for _, p := range m.puts(Config{Device: &Device{Path: "/x.sqfs"}, VCPUs: 1, MemoryMiB: 256, BootMiB: 256}) {
		if p.path != "/balloon" {
			continue
		}
		got, _ := json.Marshal(p.body)
		if want := `{"amount_mib":0,"deflate_on_oom":true,"free_page_reporting":true,"stats_polling_interval_s":1}`; string(got) != want {
			t.Fatalf("the balloon is made with %s", got)
		}
		return
	}
	t.Fatal("the machine has no balloon")
}

func TestABalloonIsAskedForASize(t *testing.T) {
	f := &fakeVMM{answer: says(http.StatusNoContent, "")}
	m := vmm(t, f)
	for _, mib := range []int{128, 0} {
		if err := m.Inflate(t.Context(), mib); err != nil {
			t.Fatal(err)
		}
	}
	if err := m.Inflate(t.Context(), -1); err == nil {
		t.Fatal("a balloon of less than nothing was asked for")
	}
	if want := []string{`PATCH /balloon {"amount_mib":128}`, `PATCH /balloon {"amount_mib":0}`}; !reflect.DeepEqual(f.asked, want) {
		t.Fatalf("the VMM was asked %q", f.asked)
	}
}

// What the balloon holds is the device's, there from its start; what the
// guest says is there once its driver has said it, whole.
func TestABalloonSaysWhatItHoldsAndWhatItsGuestSaid(t *testing.T) {
	const sizes = `"target_pages":32768,"actual_pages":16385,"target_mib":128,"actual_mib":64`
	for _, c := range []struct {
		body string
		want Balloon
	}{
		{`{` + sizes + `}`, Balloon{TargetMiB: 128, HeldBytes: 16385 << 12}},
		{`{` + sizes + `,"free_memory":7,"minor_faults":8}`, Balloon{TargetMiB: 128, HeldBytes: 16385 << 12}},
		{`{` + sizes + `,"swap_in":0,"minor_faults":8,"free_memory":7,"total_memory":9,"available_memory":5,"disk_caches":3,"oom_kill":1,"alloc_stall":2}`,
			Balloon{TargetMiB: 128, HeldBytes: 16385 << 12, Guest: GuestMemory{Told: true, Total: 9, Available: 5, Caches: 3, Free: 7, MinorFaults: 8, OOMKills: 1}}},
	} {
		f := &fakeVMM{answer: says(http.StatusOK, c.body)}
		got, err := vmm(t, f).Balloon(t.Context())
		if err != nil || got != c.want {
			t.Fatalf("%s: %+v, %v", c.body, got, err)
		}
		if want := []string{"GET /balloon/statistics"}; !reflect.DeepEqual(f.asked, want) {
			t.Fatalf("the VMM was asked %q", f.asked)
		}
	}
}

// A VMM that refuses, or answers what is no balloon, is an error that says
// what it was asked.
func TestABalloonThatIsRefusedOrUnreadableIsAnError(t *testing.T) {
	for _, c := range []struct {
		status     int
		body, says string
	}{
		{http.StatusBadRequest, `{"fault_message":"Statistics for the balloon device are not enabled"}`, "are not enabled"},
		{http.StatusOK, `{}`, "says no size"},
		{http.StatusOK, `{"target_mib":1}`, "says no size"},
		{http.StatusOK, `{"target_mib":1,"actual_pages":-1}`, "actual_pages"},
		{http.StatusOK, `nothing`, "invalid"},
	} {
		if _, err := vmm(t, &fakeVMM{answer: says(c.status, c.body)}).Balloon(t.Context()); err == nil ||
			!strings.Contains(err.Error(), "/balloon/statistics") || !strings.Contains(err.Error(), c.says) {
			t.Fatalf("%d %s: %v", c.status, c.body, err)
		}
	}
	if err := vmm(t, &fakeVMM{answer: says(http.StatusBadRequest, "too much")}).Inflate(t.Context(), 64); err == nil || !strings.Contains(err.Error(), "too much") {
		t.Fatalf("a refused size: %v", err)
	}
}

// A VMM that does not answer holds its caller no longer than the API's bound.
func TestABalloonThatDoesNotAnswerIsGivenUpAtTheBound(t *testing.T) {
	saved := apiWait
	apiWait = 100 * time.Millisecond
	t.Cleanup(func() { apiWait = saved })
	let := make(chan struct{})
	m := vmm(t, &fakeVMM{answer: func(http.ResponseWriter, *http.Request) { <-let }})
	defer close(let)
	began := time.Now()
	_, err := m.Balloon(t.Context())
	if err == nil {
		t.Fatal("a VMM that said nothing was read")
	}
	if err := m.Inflate(t.Context(), 64); err == nil {
		t.Fatal("a VMM that said nothing took a size")
	}
	if took := time.Since(began); took > 5*time.Second {
		t.Fatalf("two requests bound by %s took %s", apiWait, took)
	}
	// Nor longer than the caller's own bound, one that has passed included.
	apiWait = time.Minute
	began = time.Now()
	ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
	defer cancel()
	m.plugs = true
	for range 2 {
		if _, err := m.Plugged(ctx); !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("past its caller's bound: %v", err)
		}
	}
	if took := time.Since(began); took > 5*time.Second {
		t.Fatalf("two requests bound by 100 ms took %s", took)
	}
}

// A VMM whose guest booted with all it may have knows of no memory to plug,
// and refuses to be asked of it: the machine has none plugged, takes none back
// and says so itself. One that has the device is asked.
func TestAMachineWithNothingToPlugHasNonePlugged(t *testing.T) {
	refuses := &fakeVMM{answer: says(http.StatusBadRequest, `{"fault_message":"Device not found"}`)}
	m := vmm(t, refuses)
	if got, err := m.Plugged(t.Context()); got != 0 || err != nil {
		t.Fatalf("it has %d MiB plugged, %v", got, err)
	}
	if err := m.Plug(t.Context(), 0); err != nil {
		t.Fatal(err)
	}
	if err := m.Plug(t.Context(), PlugMiB); err == nil {
		t.Fatal("it plugged what it may not have")
	}
	if len(refuses.asked) != 0 {
		t.Fatalf("its VMM was asked %q", refuses.asked)
	}
	has := &fakeVMM{answer: says(http.StatusOK, `{"plugged_size_mib":256}`)}
	m = vmm(t, has)
	m.plugs = true
	if got, err := m.Plugged(t.Context()); got != 256 || err != nil {
		t.Fatalf("one that can has %d MiB plugged, %v", got, err)
	}
	if err := m.Plug(t.Context(), PlugMiB); err != nil {
		t.Fatal(err)
	}
	if want := []string{"GET /hotplug/memory", `PATCH /hotplug/memory {"requested_size_mib":128}`}; !reflect.DeepEqual(has.asked, want) {
		t.Fatalf("its VMM was asked %q", has.asked)
	}
}
