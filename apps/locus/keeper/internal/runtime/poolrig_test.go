// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
)

// The pool's tests run it over the real handles and codec and the direct
// launcher's runners, behind a keeper the test scripts (poolKeeper): it can
// hold each place until the test answers it, refuse places, spawns and the
// warm assign, answer its runner pool's size, hold a runner's release so the
// runner is never retired, ask a runner to give way, and lose its channel.
// A runner is a shell (poolRunner) that reads its control channel and obeys
// two words the test writes there: close, which closes its end of the
// channel, and exit N. What a runner says on its control channel the test
// hands its handle through the spawn (scriptedSpawn.inject).

// poolRunner is a runner that holds its channel open, closes its end of it
// at "close" and exits with N at "exit N", and writes each other line it
// reads to record, after its id, when one is named. It outlives a term
// signal, so a release's grace runs whole before its kill.
func poolRunner(record string) []string {
	keep := ":"
	if record != "" {
		keep = `printf '%s %s\n' "$RUNTIME_RUNNER_ID" "$line" >> '` + record + `'`
	}
	return []string{"/bin/sh", "-c", `trap '' TERM
while IFS= read -r line <&3; do
  case "$line" in
    close) exec 3<&-; exec sleep 600 ;;
    "exit "*) exit "${line#exit }" ;;
    *) ` + keep + ` ;;
  esac
done
exec sleep 600`}
}

// poolKeeper is the keeper a pool's test scripts, over the direct launcher.
type poolKeeper struct {
	t     *testing.T
	inner *DirectLauncher

	mu sync.Mutex
	// uids is its runner pool's size, the image's when 0; refusePool refuses
	// the ask of it.
	uids       int
	poolAsks   int
	refusePool error
	// holdPlaces holds each place until the test answers it (answerPlace),
	// or its caller gives it up; past the caller's end too with
	// answerAfterCancel, as a keeper whose answer is already sent.
	holdPlaces        bool
	answerAfterCancel bool
	held              map[string]chan error
	refusePlace       error
	memory            uint64 // the bound each place is placed with
	refuseWarm        bool   // refuse the warm assign of a clean completion
	refuseRun         bool   // refuse every run assign
	// refuseSpawn refuses every spawn with its code: once made, its release
	// following at releaseMade, with made; when the test opens the gate,
	// with gate.
	refuseSpawn *spawnRefusal
	refusals    int
	madeRelease chan struct{}
	lost        bool
	// unattached makes every spawn one whose runner ends before it
	// attaches (unattachedSpawn), counted in unattachedSpawns.
	unattached       bool
	unattachedSpawns int

	places map[string]string // each place it made, as "kind athanor"
	asked  []protocol.Request
	// silent are the kinds of question it does not answer, by how long their
	// asker is left to wait for that, and wedged those whose asker is not let
	// go of before the channel closes, whatever its context says, as by a
	// write that does not end, and is answered then where it still waits;
	// waiting is how many wait now and waited the
	// most that ever did.
	silent map[string]time.Duration
	wedged map[string]chan struct{}
	// late are the kinds whose answer comes that much later.
	late            map[string]time.Duration
	waiting, waited int
	spawns          map[string]*poolSpawn
	releases        []string // "id grace", in order
	drops           []string
	unheld          map[string]bool // places whose releases are held
	holdAll         bool            // every release is held
	// holdSpawns, while set, holds every spawn's events from its owner
	// until the test closes it.
	holdSpawns chan struct{}
	// The service's tests' own: every control write refused with
	// refuseWrite, unwritten; every run assign held until its caller gives
	// up (holdRuns); every run assign a panic in its asker (panicRun).
	refuseWrite  error
	refuseWrites int // how many more writes refuseWrite refuses
	holdRuns     bool
	panicRun     bool
	// runGate, while set, holds every run assign until it closes, then
	// answers it as the keeper does.
	runGate chan struct{}
}

type spawnRefusal struct {
	code string
	made bool
	gate chan struct{}
}

func newPoolKeeper(t *testing.T) *poolKeeper {
	launcher := NewDirectLauncher(runnerPath, locushomes.Folder(t.TempDir()))
	t.Cleanup(launcher.Close)
	k := &poolKeeper{t: t, inner: launcher, held: map[string]chan error{}, places: map[string]string{},
		spawns: map[string]*poolSpawn{}, unheld: map[string]bool{}, madeRelease: make(chan struct{})}
	t.Cleanup(func() {
		// Every place still held is refused, so no handle waits past the test.
		k.mu.Lock()
		held := k.held
		k.held = map[string]chan error{}
		k.mu.Unlock()
		for _, c := range held {
			c <- &keeperclient.Refusal{Code: protocol.CodeUnavailable}
		}
	})
	return k
}

func (k *poolKeeper) Place(ctx context.Context, req protocol.Request) (Placed, error) {
	k.mu.Lock()
	if k.lost {
		k.mu.Unlock()
		return Placed{}, keeperclient.ErrChannelLost
	}
	if refused := k.refusePlace; refused != nil {
		k.mu.Unlock()
		return Placed{}, refused
	}
	var answer chan error
	if k.holdPlaces {
		answer = make(chan error, 1)
		k.held[req.ID] = answer
	}
	afterCancel := k.answerAfterCancel
	k.mu.Unlock()
	if answer != nil {
		var err error
		if afterCancel {
			err = <-answer
		} else {
			select {
			case err = <-answer:
			case <-ctx.Done():
				k.mu.Lock()
				delete(k.held, req.ID)
				k.mu.Unlock()
				return Placed{}, ctx.Err()
			}
		}
		if err != nil {
			return Placed{}, err
		}
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	k.places[req.ID] = req.Kind
	return Placed{MemoryBytes: k.memory}, nil
}

// heldPlaces are the places waiting for the test's answer, by id.
func (k *poolKeeper) heldPlaces() []string {
	k.mu.Lock()
	defer k.mu.Unlock()
	var out []string
	for id := range k.held {
		out = append(out, id)
	}
	slices.Sort(out)
	return out
}

// answerPlace answers the held place id: placed with nil, refused with err.
func (k *poolKeeper) answerPlace(id string, err error) {
	k.mu.Lock()
	answer := k.held[id]
	delete(k.held, id)
	k.mu.Unlock()
	if answer == nil {
		k.t.Fatalf("no place %s is held", id)
	}
	answer <- err
}

func (k *poolKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	k.mu.Lock()
	k.asked = append(k.asked, req)
	if late := k.late[req.Type]; late > 0 {
		k.mu.Unlock()
		time.Sleep(late) // sleep-ok: how long the keeper takes is what is tested
		k.mu.Lock()
	}
	if wedge := k.wedged[req.Type]; wedge != nil {
		k.waiting++
		k.waited = max(k.waited, k.waiting)
		k.mu.Unlock()
		<-wedge
		k.mu.Lock()
		k.waiting--
		if ctx.Err() != nil {
			k.mu.Unlock()
			return nil, keeperclient.ErrChannelLost
		}
	}
	if long, silent := k.silent[req.Type]; silent {
		k.waiting++
		k.waited = max(k.waited, k.waiting)
		k.mu.Unlock()
		select {
		case <-ctx.Done():
		case <-time.After(long):
		}
		k.mu.Lock()
		k.waiting--
		k.mu.Unlock()
		return nil, context.DeadlineExceeded
	}
	switch req.Type {
	case protocol.TypePool:
		k.poolAsks++
		refused, uids := k.refusePool, k.uids
		k.mu.Unlock()
		if refused != nil {
			return nil, refused
		}
		if uids > 0 {
			return protocol.NewPoolReply(req.ID, req.Pool, uids, uids, 0), nil
		}
		return k.inner.Ask(ctx, req)
	case protocol.TypeAssign:
		if k.refuseWarm && req.Kind == protocol.KindWarm || k.refuseRun && req.Kind == protocol.KindRun {
			k.mu.Unlock()
			return nil, &keeperclient.Refusal{Code: "unknown_place"}
		}
		if req.Kind == protocol.KindRun && k.panicRun {
			k.mu.Unlock()
			panic("the keeper's assign failed its asker")
		}
		if req.Kind == protocol.KindRun && k.holdRuns {
			k.mu.Unlock()
			<-ctx.Done()
			return nil, ctx.Err()
		}
		if gate := k.runGate; req.Kind == protocol.KindRun && gate != nil {
			k.mu.Unlock()
			select {
			case <-gate:
			case <-ctx.Done():
				return nil, ctx.Err()
			}
			k.mu.Lock()
		}
		k.places[req.Place] = strings.TrimSpace(req.Kind + " " + req.Athanor)
	}
	k.mu.Unlock()
	return k.inner.Ask(ctx, req)
}

func (k *poolKeeper) Spawn(req protocol.Request) (Spawn, error) {
	k.mu.Lock()
	k.asked = append(k.asked, req)
	if r := k.refuseSpawn; r != nil {
		k.refusals++
		spawnID := ""
		if r.made {
			spawnID = "made-" + req.Place
		} else {
			delete(k.places, req.Place)
		}
		k.mu.Unlock()
		return &refusedSpawn{k: k, place: req.Place, code: r.code, spawnID: spawnID, gate: r.gate, release: k.madeRelease}, nil
	}
	if k.unattached {
		k.unattachedSpawns++
		k.mu.Unlock()
		return &unattachedSpawn{k: k, place: req.Place, release: make(chan struct{})}, nil
	}
	k.mu.Unlock()
	s, err := k.inner.Spawn(req)
	if err != nil {
		return nil, err
	}
	k.mu.Lock()
	gate := k.holdSpawns
	k.mu.Unlock()
	ps := &poolSpawn{scriptedSpawn: &scriptedSpawn{Spawn: s}, k: k, place: req.Place, gate: gate}
	k.mu.Lock()
	k.spawns[req.Place] = ps
	k.mu.Unlock()
	return ps, nil
}

func (k *poolKeeper) Drop(id string) {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.drops = append(k.drops, id)
	delete(k.places, id)
}

// spawned are the spawns asked, in order.
func (k *poolKeeper) spawned() []protocol.Request {
	k.mu.Lock()
	defer k.mu.Unlock()
	var out []protocol.Request
	for _, r := range k.asked {
		if r.Argv != nil {
			out = append(out, r)
		}
	}
	return out
}

func (k *poolKeeper) placeOf(id string) (string, bool) {
	k.mu.Lock()
	defer k.mu.Unlock()
	p, ok := k.places[id]
	return p, ok
}

func (k *poolKeeper) placeIDs() []string {
	k.mu.Lock()
	defer k.mu.Unlock()
	var out []string
	for id := range k.places {
		out = append(out, id)
	}
	slices.Sort(out)
	return out
}

func (k *poolKeeper) released() []string {
	k.mu.Lock()
	defer k.mu.Unlock()
	return append([]string(nil), k.releases...)
}

func (k *poolKeeper) refused() int {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.refusals
}

func (k *poolKeeper) set(f func(k *poolKeeper)) {
	k.mu.Lock()
	defer k.mu.Unlock()
	f(k)
}

// neverRetired runs f with id's releases held, so the runner is never
// retired, and sends a release held once f has ended.
func (k *poolKeeper) neverRetired(id string, f func()) {
	k.mu.Lock()
	k.unheld[id] = true
	k.mu.Unlock()
	defer k.retire(id)
	f()
}

// retire sends id's release if one is held, and holds none from now.
func (k *poolKeeper) retire(id string) {
	// The hold ends and the release held is taken in one step under the
	// keeper's lock, under which a release is held: one never falls
	// between them, held and never sent.
	k.mu.Lock()
	delete(k.unheld, id)
	ps := k.spawns[id]
	var grace *int64
	if ps != nil {
		ps.mu.Lock()
		grace, ps.pending = ps.pending, nil
		ps.mu.Unlock()
	}
	k.mu.Unlock()
	if grace != nil {
		ps.scriptedSpawn.Release(*grace)
	}
}

// retireAll holds no release from now, and sends every one held.
func (k *poolKeeper) retireAll() {
	k.mu.Lock()
	k.holdAll = false
	var ids []string
	for id := range k.spawns {
		ids = append(ids, id)
	}
	k.mu.Unlock()
	for _, id := range ids {
		k.retire(id)
	}
}

// releaseMade releases every spawn refused once made.
func (k *poolKeeper) releaseMade() { close(k.madeRelease) }

// lose loses the keeper's channel: every spawn hears it last, and every
// place is refused.
func (k *poolKeeper) lose() {
	k.mu.Lock()
	k.lost = true
	spawns := make([]*poolSpawn, 0, len(k.spawns))
	for _, ps := range k.spawns {
		spawns = append(spawns, ps)
	}
	k.mu.Unlock()
	for _, ps := range spawns {
		ps.inject(keeperclient.Event{Kind: keeperclient.EventChannelLost})
	}
}

// poolSpawn is a spawn of the direct launcher's whose releases the keeper
// records, and holds while the test holds them.
type poolSpawn struct {
	*scriptedSpawn
	k     *poolKeeper
	place string

	mu      sync.Mutex
	pending *int64
	words   int           // the owner's words for data events taken
	gate    chan struct{} // its events are held until it closes, when set
}

// Write refuses a control write unwritten while the keeper's test refuses
// writes.
func (ps *poolSpawn) Write(ctx context.Context, stream byte, data []byte) error {
	ps.k.mu.Lock()
	refused := ps.k.refuseWrite
	if refused != nil && stream == frame.StreamControl {
		if ps.k.refuseWrites--; ps.k.refuseWrites <= 0 {
			ps.k.refuseWrite = nil
		}
		ps.k.mu.Unlock()
		return refused
	}
	ps.k.mu.Unlock()
	return ps.scriptedSpawn.Write(ctx, stream, data)
}

func (ps *poolSpawn) Taken() {
	ps.mu.Lock()
	ps.words++
	ps.mu.Unlock()
	ps.scriptedSpawn.Taken()
}

func (ps *poolSpawn) taken() int {
	ps.mu.Lock()
	defer ps.mu.Unlock()
	return ps.words
}

func (ps *poolSpawn) Release(graceMs int64) {
	ps.k.mu.Lock()
	ps.k.releases = append(ps.k.releases, fmt.Sprintf("%s %d", ps.place, graceMs))
	if ps.k.unheld[ps.place] || ps.k.holdAll {
		// Held under the keeper's lock, as retire takes it.
		ps.mu.Lock()
		ps.pending = &graceMs
		ps.mu.Unlock()
		ps.k.mu.Unlock()
		return
	}
	ps.k.mu.Unlock()
	ps.scriptedSpawn.Release(graceMs)
}

func (ps *poolSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	if ps.gate != nil {
		select {
		case <-ps.gate:
		case <-ctx.Done():
			return keeperclient.Event{}, ctx.Err()
		}
	}
	e, err := ps.scriptedSpawn.Next(ctx)
	if err == nil && e.Kind == keeperclient.EventReleased {
		ps.k.mu.Lock()
		delete(ps.k.places, ps.place)
		ps.k.mu.Unlock()
	}
	return e, err
}

// refusedSpawn is a spawn the keeper refuses: having made nothing, or once
// made, its release following when the test releases it.
type refusedSpawn struct {
	k             *poolKeeper
	place, code   string
	spawnID       string
	gate, release chan struct{}
	step          int
}

func (r *refusedSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	wait := func(c chan struct{}) error {
		if c == nil {
			return nil
		}
		select {
		case <-c:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	switch r.step {
	case 0:
		if err := wait(r.gate); err != nil {
			return keeperclient.Event{}, err
		}
		r.step = 1
		return keeperclient.Event{Kind: keeperclient.EventRefused, Code: r.code, SpawnID: r.spawnID}, nil
	case 1:
		if r.spawnID != "" {
			if err := wait(r.release); err != nil {
				return keeperclient.Event{}, err
			}
			r.step = 2
			r.k.mu.Lock()
			delete(r.k.places, r.place)
			r.k.mu.Unlock()
			return keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: r.spawnID}, nil
		}
	}
	return keeperclient.Event{}, keeperclient.ErrSpawnDone
}

// unattachedSpawn is a spawn the keeper made whose runner ended before it
// attached: spawned, then exited, then released at its release.
type unattachedSpawn struct {
	k       *poolKeeper
	place   string
	step    int
	release chan struct{}
	once    sync.Once
}

func (u *unattachedSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	id := "unattached-" + u.place
	u.step++
	switch u.step {
	case 1:
		return keeperclient.Event{Kind: keeperclient.EventSpawned, SpawnID: id}, nil
	case 2:
		code := 1
		return keeperclient.Event{Kind: keeperclient.EventExited, SpawnID: id, Exit: protocolExited(&code)}, nil
	case 3:
		select {
		case <-u.release:
		case <-ctx.Done():
			return keeperclient.Event{}, ctx.Err()
		}
		u.k.mu.Lock()
		delete(u.k.places, u.place)
		u.k.mu.Unlock()
		return keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: id}, nil
	}
	return keeperclient.Event{}, keeperclient.ErrSpawnDone
}

func (u *unattachedSpawn) Taken() {}
func (u *unattachedSpawn) Write(context.Context, byte, []byte) error {
	return keeperclient.ErrSpawnDone
}
func (u *unattachedSpawn) CloseRelay()   {}
func (u *unattachedSpawn) Release(int64) { u.once.Do(func() { close(u.release) }) }

func (r *refusedSpawn) Taken() {}
func (r *refusedSpawn) Write(context.Context, byte, []byte) error {
	return keeperclient.ErrSpawnDone
}
func (r *refusedSpawn) CloseRelay()   {}
func (r *refusedSpawn) Release(int64) {}

// poolRig is a pool under test, its keeper and what it told its owner.
type poolRig struct {
	t      *testing.T
	keeper *poolKeeper
	log    *testLog
	pool   *Pool
	heard  *mailbox[PoolEvent]
	seen   []PoolEvent
	all    []PoolEvent
	host   *runtimetest.Host
	labels atomic.Int64
}

// startPool starts a pool over k, its runners poolRunner's, shaped by each
// option.
func startPool(t *testing.T, k *poolKeeper, options ...func(*PoolOptions)) *poolRig {
	t.Helper()
	p := &poolRig{t: t, keeper: k, log: &testLog{}, heard: newMailbox[PoolEvent](), host: runtimetest.Start(t)}
	o := PoolOptions{
		ServiceID: testService, Boot: testBoot, Keeper: k, Command: poolRunner(""),
		Owner: p.heard.Put, Relay: RelayOptions{Count: count.New(int64(locusroles.Runtime.Memory.Answering))},
		WatchdogGrace: 5 * time.Second, IdleTTL: 15 * time.Minute, Log: p.log,
	}
	for _, option := range options {
		option(&o)
	}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	pool, err := StartPool(ctx, o)
	if err != nil {
		t.Fatalf("the pool did not start: %v", err)
	}
	p.pool = pool
	return p
}

// scriptedClock has the pool read an idle runner's time on a clock the test
// sets: ms's milliseconds past the pool's start.
func scriptedClock(ms *atomic.Int64) func(*PoolOptions) {
	return func(o *PoolOptions) {
		start := time.Now()
		o.clock = func() time.Time { return start.Add(time.Duration(ms.Load()) * time.Millisecond) }
	}
}

// idleDue has the pool read h's idle time now, as its timer does when it
// fires, and waits until it has.
func (p *poolRig) idleDue(h *Handle) {
	p.pool.box.Put(poolMsg{timer: &poolTimer{kind: idleDue, runner: h.ID()}})
	_ = p.status()
}

// status is the pool's status as the rig's home has it.
func (p *poolRig) status() PoolStatus { return p.pool.Status(p.host.Home) }

// ask asks for a runner for athanor's execution by deadline, and answers the
// take's label.
func (p *poolRig) ask(athanor, execution string, deadline time.Time) any {
	if athanor != "" {
		athanor = p.host.ID(athanor)
	}
	label := p.labels.Add(1)
	p.pool.Take(Take{Athanor: athanor, ExecutionID: execution, Deadline: deadline, Label: label})
	return label
}

func soon() time.Time { return time.Now().Add(10 * time.Second) }

// answer is the take label's answer.
func (p *poolRig) answer(label any) (*Handle, error) {
	p.t.Helper()
	e := p.until(func(e PoolEvent) bool { return e.Kind == PoolTaken && e.Label == label }, "the take's answer")
	return e.Runner, e.Err
}

// take is a runner for athanor's execution.
func (p *poolRig) take(athanor, execution string) *Handle {
	p.t.Helper()
	h, err := p.answer(p.ask(athanor, execution, soon()))
	if err != nil {
		p.t.Fatalf("the take of %s for %s answered %v", athanor, execution, err)
	}
	return h
}

// until waits for the first event match takes that the test has not taken.
func (p *poolRig) until(match func(PoolEvent) bool, what string) PoolEvent {
	p.t.Helper()
	deadline := time.After(bounded)
	for {
		for i, e := range p.seen {
			if match(e) {
				p.seen = append(p.seen[:i:i], p.seen[i+1:]...)
				return e
			}
		}
		select {
		case <-p.heard.C():
			p.collect()
		case <-deadline:
			p.t.Fatalf("the pool told no %s within %v; it told %v", what, bounded, p.all)
		}
	}
}

func (p *poolRig) collect() {
	came := p.heard.Take()
	p.seen = append(p.seen, came...)
	p.all = append(p.all, came...)
}

// of matches h's events of kind.
func of(h *Handle, kind PoolEventKind) func(PoolEvent) bool {
	return func(e PoolEvent) bool { return e.Runner == h && e.Kind == kind }
}

// told is every event of h the pool told, its kinds in order.
func (p *poolRig) told(h *Handle) []string {
	_ = p.status()
	p.collect()
	var out []string
	for _, e := range p.all {
		if e.Runner == h && e.Kind != PoolTaken {
			out = append(out, poolEventNames[e.Kind])
		}
	}
	return out
}

// toldNothingMore says h was told nothing the test has not taken, once d
// has passed.
func (p *poolRig) toldNothingMore(h *Handle, d time.Duration) {
	p.t.Helper()
	time.Sleep(d) // sleep-ok: a span in which nothing more of h may be told
	_ = p.status()
	p.collect()
	for _, e := range p.seen {
		if e.Runner == h && e.Kind != PoolTaken {
			p.t.Fatalf("%v told %v more", h, e)
		}
	}
}

// counts is the status's counts, as "fresh N idle N busy N tainted N".
func (p *poolRig) counts() string {
	c := p.status().Runners
	return fmt.Sprintf("fresh %d idle %d busy %d tainted %d", c["fresh"], c["idle"], c["busy"], c["tainted"])
}

func (p *poolRig) waitCounts(want string) {
	p.t.Helper()
	deadline := time.Now().Add(bounded)
	for got := p.counts(); got != want; got = p.counts() {
		if time.Now().After(deadline) {
			p.t.Fatalf("the pool counted %s; want %s", got, want)
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded poll of the pool's counts
	}
}

// waitUntil waits for cond, a condition only the pool's or keeper's state
// shows, within the bound.
func (p *poolRig) waitUntil(what string, cond func() bool) {
	p.t.Helper()
	deadline := time.Now().Add(bounded)
	for !cond() {
		if time.Now().After(deadline) {
			p.t.Fatalf("%s did not come within %v", what, bounded)
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded poll of a condition only the pool's or keeper's state shows
	}
}

// runner is h as the pool holds it, and whether it does.
func (p *poolRig) runner(h *Handle) (PoolRunner, bool) {
	for _, r := range p.pool.Runners() {
		if r.Handle == h {
			return r, true
		}
	}
	return PoolRunner{}, false
}

func (p *poolRig) state(h *Handle) string {
	r, _ := p.runner(h)
	return r.State
}

// left waits for h to leave the pool.
func (p *poolRig) left(h *Handle) {
	p.t.Helper()
	p.waitUntil("runner "+h.ID()+"'s leaving the pool", func() bool { _, held := p.runner(h); return !held })
}

// fresh is the pool's fresh runner, once one is attached.
func (p *poolRig) fresh() *Handle {
	p.t.Helper()
	var h *Handle
	p.waitUntil("a fresh runner", func() bool {
		for _, r := range p.pool.Runners() {
			if r.State == "fresh" {
				h = r.Handle
				return true
			}
		}
		return false
	})
	return h
}

// spawnOf is h's spawn, once the keeper made it.
func (p *poolRig) spawnOf(h *Handle) *poolSpawn {
	p.t.Helper()
	var ps *poolSpawn
	p.waitUntil("runner "+h.ID()+"'s spawn", func() bool {
		p.keeper.mu.Lock()
		defer p.keeper.mu.Unlock()
		ps = p.keeper.spawns[h.ID()]
		return ps != nil
	})
	return ps
}

// frame hands h's handle the runner's control lines of messages.
func (p *poolRig) frame(h *Handle, messages ...runnerwire.Message) {
	p.t.Helper()
	var lines []byte
	for _, m := range messages {
		line, err := runnerwire.Encode(m)
		if err != nil {
			p.t.Fatal(err)
		}
		lines = append(lines, line...)
	}
	p.spawnOf(h).inject(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl, Data: lines})
}

// say writes word to h's runner's control channel.
func (p *poolRig) say(h *Handle, word string) {
	p.t.Helper()
	if err := p.spawnOf(h).Write(context.Background(), frame.StreamControl, []byte(word+"\n")); err != nil {
		p.t.Fatal(err)
	}
}

// complete has h's runner complete execution, and waits for the pool to tell
// it.
func (p *poolRig) complete(h *Handle, execution string, clean bool) {
	p.t.Helper()
	p.frame(h, runnerwire.Complete{ExecutionID: execution, Clean: clean})
	e := p.until(of(h, PoolComplete), "the complete of "+execution)
	if c := e.Message.(runnerwire.Complete); c.ExecutionID != execution || c.Clean != clean {
		p.t.Fatalf("the pool told the complete %+v", c)
	}
}

// idle is a runner kept idle for athanor, its subtree execution completed
// cleanly.
func (p *poolRig) idle(athanor, execution string) *Handle {
	p.t.Helper()
	h := p.take(athanor, execution)
	p.complete(h, execution, true)
	p.waitUntil("runner "+h.ID()+" idle", func() bool { return p.state(h) == "idle" })
	return h
}

// work is an assign's work of an attempt of athanor, on the rig's host.
func (p *poolRig) work(athanor string, c []byte) (Work, runtimetest.Attempt) {
	a := p.host.Attempt(runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: c, AthanorID: athanor})
	return Work{Assignment: a.Assignment, Input: a.Input, Keys: a.Keys, Opening: openingOf(p.t, p.host), Deadline: time.Now().Add(30 * time.Second)}, a
}

// assign hands h work of athanor running c, and answers its root.
func (p *poolRig) assign(h *Handle, athanor string, c []byte) string {
	p.t.Helper()
	w, a := p.work(athanor, c)
	if err := h.Assign(w); err != nil {
		p.t.Fatalf("the assign answered %v", err)
	}
	return a.Assignment.ExecutionID
}

// gone is h's end as the pool told it.
func (p *poolRig) gone(h *Handle) Gone {
	p.t.Helper()
	return p.until(of(h, PoolGone), "runner "+h.ID()+"'s end").Gone
}

var errTest = errors.New("the test's")
