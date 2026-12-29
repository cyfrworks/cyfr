// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
)

// The checkout's root and its built runner, the pair `scripts/runner.sh
// pair` names: a pair missing, or whose stamp is not the checkout's
// sources', refuses every test here, so no test runs a runner built from
// other sources than its own.
var runnerPath string

func TestMain(m *testing.M) {
	cmd := exec.Command("/bin/bash", filepath.Join(checkout, "scripts/runner.sh"), "pair")
	cmd.Dir = checkout
	var why strings.Builder
	cmd.Stderr = &why
	out, err := cmd.Output()
	if err != nil {
		fmt.Fprintf(os.Stderr, "runtime: the checkout's runner: %s (%v)\n", strings.TrimSpace(why.String()), err)
		os.Exit(1)
	}
	runnerPath = strings.TrimSpace(string(out))
	// Every runner's home, which the direct launcher makes in the temporary
	// folder, and every test's t.TempDir, are in a folder of this run's own,
	// removed at its end: a run leaves no homes in the folder it was given,
	// and one it could not remove is said and left to the janitor.
	tmp, err := os.MkdirTemp("", "runtime-test-")
	if err != nil {
		fmt.Fprintf(os.Stderr, "runtime: the run's temporary folder: %v\n", err)
		os.Exit(1)
	}
	if err := os.Setenv("TMPDIR", tmp); err != nil {
		fmt.Fprintf(os.Stderr, "runtime: TMPDIR: %v\n", err)
		os.Exit(1)
	}
	code := m.Run()
	if err := os.RemoveAll(tmp); err != nil {
		fmt.Fprintf(os.Stderr, "runtime: removing the run's temporary folder: %v\n", err)
	}
	os.Exit(code)
}

// reagent is a test reagent's bytes.
func reagent(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(checkout, "tests/wasm", name))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// rig is one test's service parts: CYFR's stand-in, the keeper (the direct
// launcher behind a scripted keeper), the count, the log, and what each
// handle tells its owner.
type rig struct {
	t         *testing.T
	host      *runtimetest.Host
	launcher  *DirectLauncher
	keeper    *scriptedKeeper
	count     *count.Count
	log       *testLog
	heard     *mailbox[HandleEvent]
	seen      []HandleEvent
	all       []HandleEvent
	forwarded *mailbox[runnerwire.Event]
}

func newRig(t *testing.T) *rig {
	t.Helper()
	launcher := NewDirectLauncher(runnerPath, locushomes.Folder(t.TempDir()))
	t.Cleanup(launcher.Close)
	return &rig{
		t: t, host: runtimetest.Start(t), launcher: launcher,
		keeper: &scriptedKeeper{inner: launcher},
		count:  count.New(int64(locusroles.Runtime.Memory.Answering)), log: &testLog{},
		heard: newMailbox[HandleEvent](), forwarded: newMailbox[runnerwire.Event](),
	}
}

var runners = struct {
	sync.Mutex
	n int
}{}

// start starts a runner's handle under the rig, shaped by each option.
func (r *rig) start(options ...func(*HandleOptions)) *Handle {
	runners.Lock()
	runners.n++
	id := fmt.Sprintf("runner_test_%d", runners.n)
	runners.Unlock()
	o := HandleOptions{
		ID: id, ServiceID: testService, Boot: testBoot, Keeper: r.keeper,
		Owner: r.heard.Put,
		Events: func(o *Opening, e runnerwire.Event) {
			if o != openingOf(r.t, r.host) {
				r.t.Errorf("an event of %v is given to another opening", e.Name)
			}
			r.forwarded.Put(e)
		},
		Relay: RelayOptions{Count: r.count},
		Log:   r.log, WatchdogGrace: 5 * time.Second,
	}
	for _, option := range options {
		option(&o)
	}
	h := StartHandle(o)
	r.t.Cleanup(func() {
		h.Release(0)
		select {
		case <-h.Done():
		case <-time.After(bounded):
			r.t.Errorf("%v did not end", h)
		}
	})
	return h
}

// attempt mints an attempt of the rig's service and boot running c.
func (r *rig) attempt(c []byte, options ...func(*runtimetest.AttemptOptions)) runtimetest.Attempt {
	o := runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: c}
	for _, option := range options {
		option(&o)
	}
	return r.host.Attempt(o)
}

// work is what an assign of a hands a runner.
func (r *rig) work(a runtimetest.Attempt) Work {
	return Work{Assignment: a.Assignment, Input: a.Input, Keys: a.Keys, Opening: openingOf(r.t, r.host),
		Deadline: time.Now().Add(30 * time.Second)}
}

// until waits for h's next event of kind, keeping the ones before it.
func (r *rig) until(h *Handle, kind HandleEventKind) HandleEvent {
	r.t.Helper()
	deadline := time.After(bounded)
	for {
		for i, e := range r.seen {
			if e.Handle == h && e.Kind == kind {
				r.seen = append(r.seen[:i:i], r.seen[i+1:]...)
				return e
			}
		}
		select {
		case <-r.heard.C():
			r.take()
		case <-deadline:
			r.t.Fatalf("%v told no %s within %v; it told %v", h, handleEventNames[kind], bounded, r.history(h))
		}
	}
}

// settle collects what came in d.
func (r *rig) settle(d time.Duration) {
	deadline := time.After(d)
	for {
		select {
		case <-r.heard.C():
			r.take()
		case <-deadline:
			return
		}
	}
}

func (r *rig) take() {
	came := r.heard.Take()
	r.seen = append(r.seen, came...)
	r.all = append(r.all, came...)
}

// history is every kind h told, in order.
func (r *rig) history(h *Handle) []string {
	r.take()
	var out []string
	for _, e := range r.all {
		if e.Handle == h {
			out = append(out, handleEventNames[e.Kind])
		}
	}
	return out
}

// told says h told exactly want, in order.
func (r *rig) toldExactly(h *Handle, want ...string) {
	r.t.Helper()
	if got := r.history(h); !reflect.DeepEqual(got, want) {
		r.t.Fatalf("%v told %v; want %v", h, got, want)
	}
}

// told is how many events of kind h told that the test has not taken.
func (r *rig) told(h *Handle, kind HandleEventKind) int {
	r.take()
	n := 0
	for _, e := range r.seen {
		if e.Handle == h && e.Kind == kind {
			n++
		}
	}
	return n
}

// scriptedKeeper is the keeper a test drives over the direct launcher: it
// records every assign and every drop, and can refuse every place, leave
// every assign unanswered, answer one late, hold its spawns' releases, or
// hand a spawn an event no runner makes. A spawn's release is sent as the
// keeper's client sends one: a grace past what the keeper takes is not.
type scriptedKeeper struct {
	inner Keeper

	mu           sync.Mutex
	assigns      []protocol.Request
	drops        []string
	refusePlace  error
	holdAssigns  bool
	lateAssigns  time.Duration
	holdReleases bool
	spawns       []*scriptedSpawn
}

func (k *scriptedKeeper) Place(ctx context.Context, req protocol.Request) (Placed, error) {
	k.mu.Lock()
	refused := k.refusePlace
	k.mu.Unlock()
	if refused != nil {
		return Placed{}, refused
	}
	return k.inner.Place(ctx, req)
}

func (k *scriptedKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	k.mu.Lock()
	k.assigns = append(k.assigns, req)
	hold, late := k.holdAssigns, k.lateAssigns
	k.mu.Unlock()
	if req.Type == protocol.TypeAssign {
		if hold {
			<-ctx.Done()
			return nil, ctx.Err()
		}
		time.Sleep(late) // sleep-ok: the keeper's answer made late on purpose, the delay the case is
	}
	return k.inner.Ask(context.Background(), req)
}

func (k *scriptedKeeper) Spawn(req protocol.Request) (Spawn, error) {
	s, err := k.inner.Spawn(req)
	if err != nil {
		return nil, err
	}
	k.mu.Lock()
	scripted := &scriptedSpawn{Spawn: s, holdRelease: k.holdReleases}
	k.spawns = append(k.spawns, scripted)
	k.mu.Unlock()
	return scripted, nil
}

func (k *scriptedKeeper) Drop(id string) {
	k.mu.Lock()
	k.drops = append(k.drops, id)
	k.mu.Unlock()
	k.inner.Drop(id)
}

// dropped are the places dropped, and how many spawns were asked.
func (k *scriptedKeeper) dropped() ([]string, int) {
	k.mu.Lock()
	defer k.mu.Unlock()
	return append([]string(nil), k.drops...), len(k.spawns)
}

// placeKinds are the kinds every assign asked, in order.
func (k *scriptedKeeper) placeKinds() []string {
	k.mu.Lock()
	defer k.mu.Unlock()
	var out []string
	for _, a := range k.assigns {
		if a.Type == protocol.TypeAssign {
			out = append(out, a.Kind+" "+a.Athanor)
		}
	}
	return out
}

func (k *scriptedKeeper) last() *scriptedSpawn {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.spawns[len(k.spawns)-1]
}

// scriptedSpawn is a spawn whose owner can be handed an event no runner
// makes, ahead of the runner's own.
type scriptedSpawn struct {
	Spawn

	mu          sync.Mutex
	injected    []keeperclient.Event
	waiting     context.CancelFunc
	holdRelease bool
}

// Release sends the release as the keeper's client does, none past what
// the keeper takes, and none while the test holds it.
func (s *scriptedSpawn) Release(graceMs int64) {
	s.mu.Lock()
	held := s.holdRelease
	s.mu.Unlock()
	if held || graceMs < 0 || graceMs > protocol.MaxGraceMs {
		return
	}
	s.Spawn.Release(graceMs)
}

func (s *scriptedSpawn) inject(e keeperclient.Event) {
	s.mu.Lock()
	s.injected = append(s.injected, e)
	cancel := s.waiting
	s.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

var errInjected = errors.New("injected")

func (s *scriptedSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	for {
		s.mu.Lock()
		if len(s.injected) > 0 {
			e := s.injected[0]
			s.injected = s.injected[1:]
			s.mu.Unlock()
			return e, nil
		}
		inner, cancel := context.WithCancelCause(ctx)
		s.waiting = func() { cancel(errInjected) }
		s.mu.Unlock()
		e, err := s.Spawn.Next(inner)
		cancel(nil)
		if err != nil && errors.Is(context.Cause(inner), errInjected) && ctx.Err() == nil {
			continue
		}
		return e, err
	}
}

// fakeRunner is a runner command that runs script under sh in place of the
// runner program: its control channel is its descriptor 3, its relay 4.
func fakeRunner(script string) func(*HandleOptions) {
	return func(o *HandleOptions) { o.Command = []string{"/bin/sh", "-c", script} }
}

// protocolExited is the keeper's exit of a runner that ended with code.
func protocolExited(code *int) protocol.Exited { return protocol.NewExited("", code, nil, nil) }
