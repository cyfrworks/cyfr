// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

// The table is the state of every owner of one home under one lock, and a
// reader holds this file and opens.go, homes.go and parts.go to three rules:
//
//  1. Control messages are applied strictly in the order of their (g, seq),
//     each only above every one applied before, checked again as it is
//     applied under the lock. Every message is taken only while the word its
//     header verified under holds (parts.go), checked there too.
//  2. Nothing waits and nothing does I/O while the lock is held: a method
//     decides under it and gathers what follows (a release, a drop, a
//     keeper ask) in a later, run once it is let go.
//  3. Every keeper ask runs on a goroutine of its own (a job, a session's
//     own, or a release's), on the context of the word the home is known by,
//     a session's place on the session's, which its ending ends, and its
//     result comes back under the lock; a waiter waits on a channel the table
//     closes, with its own bound on the role's clock and its request's
//     context, which is over with the home's word too.
//
// Every method of the table defers fatal first: a fault under its lock may
// leave the owners' state, which is authority, half changed, so the role
// ends and the keeper starts it again with a new boot.
//
// The locks are taken in one order: a home's nonces' (which judges an owner's
// standing under it) or the service's, of its doors, then the table's, then the
// buffers'. None is taken while a later one is held, and no table's while
// another's is.

import (
	"context"
	"crypto/sha256"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"slices"
	"sort"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// version is an owner version, ordered by generation, then epoch.
type version struct{ g, e uint64 }

func (v version) less(w version) bool { return v.g < w.g || v.g == w.g && v.e < w.e }

// route is an owner's athanor and server row.
type route struct{ athanor, server string }

// gateKey is a row's session key: one process at a time runs under it,
// whatever owner version opened it.
type gateKey struct{ athanor, server, program, homeID, key, mode string }

// lifeKey is a lifetime's identity: its text, the owner version that signs
// for it and its session key.
type lifeKey struct {
	gate     gateKey
	v        version
	lifetime string
}

// owner is one owner version the table routes.
type owner struct {
	route
	v        version
	programs []lb.Program
	env      map[string]map[string]string
	secrets  []string
	leaseEnd time.Time
	lease    Timer
	idle     time.Duration
	ceiling  uint64
	lapsed   bool
	retired  bool
	sessions []*session // oldest first, at most lb.MaxSessions; a retired owner's until each is released
	progs    map[string]*programState
	crashes  map[gateKey]*crashRecord // of at most maxCrashKeys keys
	bytes    int64                    // what its definition holds of the table's (weigh), until nothing of it is left
}

// programState is what a status reports of one program of an owner.
type programState struct {
	restarts  uint64
	lastError string
	last      *session        // its latest session, whose stderr a status shows, though it is forgotten
	homes     map[string]bool // the kept homes its sessions ran in, at most maxProgramHomes
}

// crashRecord is one session key's crashes within the crash window.
type crashRecord struct {
	at     []time.Time
	failed bool
}

// lifetime is one lifetime of this boot that a session runs, until that session
// holds nothing more, and whether it is over. Once its session is gone it is one
// of the home's spent, which hold what it is alone, no session, owner, output or
// secret, so an open of it said again starts nothing.
//
// A lifetime that ran or was closed is spent whatever becomes of its owner's
// version: a version retired may be synced again, at the same version or after a
// higher one was released, so no later state of the owner can stand for the
// record. What bounds the records is their number (spent says what that means).
// A refused open's lifetime, which ran nothing, is let go.
type lifetime struct {
	s    *session
	over bool
}

// answer is what a request is answered: a refusal's code (with held for a
// capacity of room), or, with no code, the 200's body.
type answer struct {
	code string
	held *protocol.Held
	body []byte
}

func refuse(code string) answer { return answer{code: code} }

// later gathers what the table does once its lock is let go.
type later []func()

func (l *later) add(f func()) { *l = append(*l, f) }
func (l later) run() {
	for _, f := range l {
		f()
	}
}

// table is the owners of one home and everything they hold.
type table struct {
	mu sync.Mutex

	homeID   string          // the home's own id
	ctx      context.Context // the role's: every session runs on it
	boot     string
	reads    Reader
	keeper   Keeper // the role's, as the home may ask it (ofHome)
	homeKeys *homekeys.Keys
	clock    Clock
	bufs     *buffers // every home's
	log      Logger
	mintID   func() string
	parked   func(ctx context.Context) // Options.parked
	running  sync.WaitGroup

	// word is what the home is known here by, and once that is over since when
	// it is not, on the clock of the homes' keys and on the role's. done is that
	// the table is let go of.
	word         *word
	unknownAt    time.Duration
	unknownSince time.Time
	done         bool

	mark      *version // the control messages' (g, seq) applied last
	owners    map[route]*owner
	live      map[*session]struct{} // every session admitted and not yet settled
	gate      map[gateKey]*session
	gateWake  map[gateKey]chan struct{}
	held      map[gateKey][]*heldOpen // the opens held behind each key, oldest first
	heldKey   map[*heldOpen]gateKey
	lifetimes map[lifeKey]*lifetime // each with its session
	spent     spent
	kept      int64 // what the owners' definitions hold together, at most maxKept
	homes     map[string]*home
	removals  map[string]*removal
}

// newTable is the table of the home whose id is homeID, which is not known here
// yet (knows), holding nothing.
func newTable(ctx context.Context, o Options, homeID string, bufs *buffers) *table {
	return &table{
		homeID: homeID, ctx: ctx, boot: o.Boot, reads: o.Reads, keeper: ofHome{o.Keeper, homeID}, homeKeys: o.Keys, clock: o.Clock, bufs: bufs, log: o.Log,
		mintID: o.SessionID, parked: o.parked, word: noWord(ctx), unknownSince: o.Clock.Now(),
		owners: map[route]*owner{}, live: map[*session]struct{}{}, gate: map[gateKey]*session{}, gateWake: map[gateKey]chan struct{}{},
		held: map[gateKey][]*heldOpen{}, heldKey: map[*heldOpen]gateKey{},
		lifetimes: map[lifeKey]*lifetime{}, spent: spent{of: map[[sha256.Size]byte]struct{}{}},
		homes: map[string]*home{}, removals: map[string]*removal{},
	}
}

// ————— the listener's checks —————

// park is the request of ctx beginning to wait.
func (t *table) park(ctx context.Context) { t.parked(ctx) }

// passed is whether a control header's (g, seq) is at or below the last
// applied, checked before its body is read.
func (t *table) passed(g, seq uint64) bool {
	defer fatal("table.passed")
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.mark != nil && !t.mark.less(version{g, seq})
}

// ownerCode is why a session message's or a close's owner version is
// refused, "" for one running at exactly it: w's refusal where w, the word it
// was let in on, is over, unknown_owner where none is routed, stale_epoch where
// a later version is, epoch_ahead an earlier one, lapsed one whose lease ended.
func (t *table) ownerCode(w *word, o lb.Owner) string {
	defer fatal("table.ownerCode")
	var fx later
	t.mu.Lock()
	_, code := t.ownerLocked(w, o, &fx)
	t.mu.Unlock()
	fx.run()
	return code
}

func (t *table) ownerLocked(w *word, o lb.Owner, fx *later) (*owner, string) {
	if code := w.refusal(); code != "" {
		return nil, code
	}
	own := t.owners[route{o.Athanor, o.Server}]
	v := version{o.Generation, o.Epoch}
	switch {
	case own == nil:
		return nil, "unknown_owner"
	case v.less(own.v):
		return nil, "stale_epoch"
	case own.v.less(v):
		return nil, "epoch_ahead"
	}
	t.lapseIfPassedLocked(own, fx)
	if own.lapsed {
		return own, "lapsed"
	}
	return own, ""
}

// ————— control messages —————

// toldLater is whether m asks for more than it says itself, so that its answer, of
// up to lb.MaxControlBytes, is made only once there is room for one: control
// applies it and answers nothing, and tell answers it.
func toldLater(m lb.ControlMessage) bool {
	switch m.(type) {
	case *lb.StatusMessage, *lb.Homes:
		return true
	}
	return false
}

// control applies one control message whose header is h, let in on w,
// answering it, or handing back the channel its job answers on, which holds
// held, its request's room, until it is done.
func (t *table) control(w *word, h lb.Control, m lb.ControlMessage, held *listener.Held) (answer, <-chan answer) {
	defer fatal("table.control")
	var fx later
	t.mu.Lock()
	a, wait := t.controlLocked(w, h, m, held, &fx)
	t.mu.Unlock()
	fx.run()
	return a, wait
}

// tell answers a message told later, once control applied it and there is room
// for its answer, as things stand then: at once, or on the channel of its job.
func (t *table) tell(w *word, m lb.ControlMessage, held *listener.Held) (answer, <-chan answer) {
	defer fatal("table.tell")
	var fx later
	t.mu.Lock()
	var a answer
	var finish func() answer
	var wait <-chan answer
	if code := w.refusal(); code != "" {
		a = refuse(code)
	} else if m, is := m.(*lb.StatusMessage); is {
		finish, wait = t.statusLocked(m, held, &fx)
	} else {
		wait = t.job(&fx, held, t.homesList)
	}
	t.mu.Unlock()
	fx.run()
	if finish != nil {
		a = finish()
	}
	return a, wait
}

func (t *table) controlLocked(w *word, h lb.Control, m lb.ControlMessage, held *listener.Held, fx *later) (answer, <-chan answer) {
	if code := w.refusal(); code != "" {
		return refuse(code), nil
	}
	seq := version{h.Generation, h.Seq}
	if t.mark != nil && !t.mark.less(seq) {
		return refuse("stale_control"), nil
	}
	t.mark = &seq
	switch m := m.(type) {
	case *lb.Hello:
		if m.G != h.Generation || m.CyfrBoot != h.CyfrBoot {
			return refuse("bad_request"), nil
		}
		return answer{}, t.job(fx, held, t.hello)
	case *lb.Sync:
		return t.syncLocked(w, h, m, fx), nil
	case *lb.Renew:
		return t.renewLocked(h, m, fx), nil
	case *lb.Release:
		return t.releaseLocked(h, m, fx), nil
	case *lb.Reconcile:
		return t.reconcileLocked(h, m, fx), nil
	case *lb.StatusMessage, *lb.Homes:
		return answer{}, nil // tell
	case *lb.Home:
		return t.homeLocked(m, held, fx)
	case *lb.RemoveDisk:
		return t.removeDiskLocked(m, held, fx)
	}
	return refuse("bad_request"), nil
}

// job runs work on a goroutine of its own once the lock is let go, on the
// context of the home's word, and hands back the channel its answer comes on. It
// goes on when its request's caller has left, and holds held for as long: so many
// jobs of a home run at once as its requests have room.
func (t *table) job(fx *later, held *listener.Held, work func(ctx context.Context) answer) <-chan answer {
	done := make(chan answer, 1)
	ctx, over := t.word.ctx, held.Keep()
	fx.add(func() {
		go func() {
			defer over()
			done <- work(ctx)
		}()
	})
	return done
}

// hello answers the service's boot, the backends pool as the keeper reports it and
// the key this boot's environments are sealed to.
func (t *table) hello(ctx context.Context) answer {
	reply, err := t.keeper.Ask(ctx, protocol.Request{Type: protocol.TypePool, Pool: lb.Pool})
	pool, ok := reply.(protocol.PoolReply)
	if err != nil || !ok {
		return refuse("unavailable")
	}
	return written(lb.WriteHello(lb.HelloAnswer{Boot: t.boot, Pool: lb.PoolStat{Size: uint64(pool.Size), Free: uint64(pool.Free)}, Recipient: t.reads.word()}))
}

// written is an answer a writer wrote, or the refusal its error names.
func written(body []byte, err error) answer {
	if err != nil {
		if r, ok := err.(*lb.ReadError); ok {
			return refuse(r.Refusal())
		}
		return refuse("internal")
	}
	return answer{body: body}
}

func (t *table) syncLocked(w *word, h lb.Control, m *lb.Sync, fx *later) answer {
	r := route{m.Owner.Athanor, m.Owner.Server}
	v := version{h.Generation, m.E}
	own := t.owners[r]
	now := t.clock.Now()
	if own != nil {
		t.lapseIfPassedLocked(own, fx)
		switch {
		case v.less(own.v):
			return refuse("stale_epoch")
		case v == own.v && !sameDefinition(own.programs, m.Programs):
			return refuse("conflict")
		case v == own.v && own.lapsed:
			return refuse("lapsed")
		case v == own.v:
			own.ceiling = m.AthanorMemoryBytes
			if idle := wireMs(m.IdleMs); idle != own.idle {
				own.idle = idle
				for _, s := range own.sessions {
					if s.idle != nil && s.stage == stageRunning && s.cause == causeNone {
						s.idle.Stop()
						t.armIdleLocked(s, max(s.lastUse.Add(idle).Sub(now), 0))
					}
				}
			}
			t.leaseLocked(own, now.Add(wireMs(m.LeaseMs)))
			return t.syncAnswerLocked(own)
		}
	}
	plain := m.Environment
	if m.Sealed != nil {
		opened, err := t.reads.Own.Open(recipient.Environment{Home: t.homeID, Athanor: r.athanor, Server: r.server,
			Generation: v.g, Epoch: v.e, Service: t.reads.Service, Boot: t.boot}, *m.Sealed)
		if err != nil {
			return refuse("bad_request")
		}
		plain = opened
	}
	env, ok := lb.ReadEnvironment(plain, m.Programs)
	if !ok {
		return refuse("bad_request")
	}
	next := &owner{route: r, v: v, programs: m.Programs, env: env, secrets: lb.Secrets(env), idle: wireMs(m.IdleMs),
		ceiling: m.AthanorMemoryBytes, progs: map[string]*programState{}, crashes: map[gateKey]*crashRecord{}}
	next.bytes = next.weigh()
	kept := t.kept + next.bytes
	if own != nil && !slices.ContainsFunc(own.sessions, (*session).holds) {
		kept -= own.bytes // nothing of the one it replaces is left
	}
	if kept > maxKept {
		return refuse("unavailable")
	}
	if own != nil {
		t.retireLocked(own, lb.StopGraceMs, fx)
	}
	own = next
	t.kept += own.bytes
	for _, p := range m.Programs {
		own.progs[p.Name] = &programState{homes: map[string]bool{}}
	}
	t.owners[r] = own
	t.leaseLocked(own, now.Add(wireMs(m.LeaseMs)))
	return t.syncAnswerLocked(own)
}

// sameDefinition is whether two syncs define the same programs: the same
// programs in the same order, each with the same members, its env_names
// compared as a set.
func sameDefinition(a, b []lb.Program) bool {
	return slices.EqualFunc(a, b, func(p, q lb.Program) bool {
		return p.Name == q.Name && p.Command == q.Command && p.Home == q.Home && p.Packs == q.Packs &&
			p.Shared == q.Shared && equalPtr(p.HomeMaxBytes, q.HomeMaxBytes) && slices.Equal(p.Hosts, q.Hosts) &&
			equalSet(p.EnvNames, q.EnvNames)
	})
}

func equalPtr(a, b *uint64) bool { return a == nil && b == nil || a != nil && b != nil && *a == *b }

func equalSet(a, b []string) bool {
	x, y := slices.Clone(a), slices.Clone(b)
	slices.Sort(x)
	slices.Sort(y)
	return slices.Equal(slices.Compact(x), slices.Compact(y))
}

func (t *table) syncAnswerLocked(own *owner) answer {
	a := lb.SyncAnswer{Status: "running", Programs: []lb.ProgramSummary{}}
	for _, p := range own.programs {
		a.Programs = append(a.Programs, lb.ProgramSummary{Name: p.Name, Status: t.programStatusLocked(own, p.Name)})
	}
	return written(lb.WriteSync(a))
}

// leaseLocked runs own's lease to end, its timer lapsing it there.
func (t *table) leaseLocked(own *owner, end time.Time) {
	own.leaseEnd = end
	if own.lease != nil {
		own.lease.Stop()
	}
	own.lease = t.clock.AfterFunc(end.Sub(t.clock.Now()), func() { t.lapse(own) })
}

// lapse is own's lease timer: an owner whose lease ended is lapsed.
func (t *table) lapse(own *owner) {
	defer fatal("table.lapse")
	var fx later
	t.mu.Lock()
	t.lapseIfPassedLocked(own, &fx)
	t.mu.Unlock()
	fx.run()
}

// lapseIfPassedLocked lapses own from its lease's end on: it stays routed,
// draining, while its sessions end with the stop grace.
func (t *table) lapseIfPassedLocked(own *owner, fx *later) {
	if own.lapsed || own.retired || t.clock.Now().Before(own.leaseEnd) {
		return
	}
	own.lapsed = true
	for _, s := range own.sessions {
		t.endLocked(s, causeOwner, lb.StopGraceMs, fx)
	}
}

// retireLocked takes own out of routing at once; its sessions end with
// grace, and each leaves the table and the unread count once it holds nothing
// (forgetLocked), those that hold nothing already now, and what its definition
// holds with the last; its lifetimes' records stay (spent).
func (t *table) retireLocked(own *owner, grace int64, fx *later) {
	if t.owners[own.route] == own {
		delete(t.owners, own.route)
	}
	own.retired = true
	if own.lease != nil {
		own.lease.Stop()
	}
	for _, ps := range own.progs {
		t.showsLocked(own, ps, nil)
	}
	for _, s := range slices.Clone(own.sessions) {
		if s.holds() {
			t.endLocked(s, causeOwner, grace, fx)
		} else {
			t.forgetLocked(s)
		}
	}
	t.emptiedLocked(own)
}

// forgetLocked takes s, which holds nothing, out of its owner's sessions
// and its output out of the unread count: no message reaches it again. Of its
// program's latest the stderr stays, counted, for the program's status.
func (t *table) forgetLocked(s *session) {
	own := s.owner
	if i := slices.Index(own.sessions, s); i >= 0 {
		own.sessions = slices.Delete(own.sessions, i, i+1)
	}
	if own.progs[s.program.Name].last == s {
		t.bufs.keepStderr(s.out)
	} else {
		t.bufs.forget(s.out)
	}
	t.emptiedLocked(own)
}

// showsLocked has the status of own's program ps show the stderr of s, nil for
// none, and lets go of that of the one it showed where that is forgotten.
func (t *table) showsLocked(own *owner, ps *programState, s *session) {
	if last := ps.last; last != nil && !slices.Contains(own.sessions, last) {
		t.bufs.forget(last.out)
	}
	ps.last = s
}

// emptiedLocked gives back what own's definition holds of the table's once own
// is retired and no session of its is left.
func (t *table) emptiedLocked(own *owner) {
	if own.retired && len(own.sessions) == 0 {
		t.kept -= own.bytes
		own.bytes = 0
	}
}

func (t *table) renewLocked(h lb.Control, m *lb.Renew, fx *later) answer {
	a := lb.RenewAnswer{Renewed: []lb.RenewedOwner{}, Unknown: []lb.OwnerEpoch{}}
	now := t.clock.Now()
	for _, entry := range m.Owners {
		own := t.owners[route{entry.Athanor, entry.Server}]
		if own != nil {
			t.lapseIfPassedLocked(own, fx)
		}
		if own == nil || own.v != (version{h.Generation, entry.E}) || own.lapsed {
			a.Unknown = append(a.Unknown, entry)
			continue
		}
		t.leaseLocked(own, now.Add(wireMs(m.LeaseMs)))
		a.Renewed = append(a.Renewed, lb.RenewedOwner{Athanor: entry.Athanor, Server: entry.Server, E: entry.E, State: "running"})
	}
	return written(lb.WriteRenew(a))
}

func (t *table) releaseLocked(h lb.Control, m *lb.Release, fx *later) answer {
	a := lb.ReleasedAnswer{Released: []lb.OwnerVersion{}}
	for _, entry := range m.Owners {
		own := t.owners[route{entry.Athanor, entry.Server}]
		if own == nil || (version{h.Generation, entry.E}).less(own.v) {
			continue
		}
		t.retireLocked(own, lb.StopGraceMs, fx)
		a.Released = append(a.Released, released(own))
	}
	return written(lb.WriteReleased(a))
}

func (t *table) reconcileLocked(h lb.Control, m *lb.Reconcile, fx *later) answer {
	keep := map[route]uint64{}
	for _, k := range m.Keep {
		keep[route{k.Athanor, k.Server}] = k.E
	}
	var gone []*owner
	for r, own := range t.owners {
		if e, kept := keep[r]; !kept || own.v != (version{h.Generation, e}) {
			gone = append(gone, own)
		}
	}
	sort.Slice(gone, func(i, j int) bool {
		return gone[i].athanor < gone[j].athanor || gone[i].athanor == gone[j].athanor && gone[i].server < gone[j].server
	})
	a := lb.ReleasedAnswer{Released: []lb.OwnerVersion{}}
	for _, own := range gone {
		t.retireLocked(own, lb.StopGraceMs, fx)
		a.Released = append(a.Released, released(own))
	}
	return written(lb.WriteReleased(a))
}

func released(own *owner) lb.OwnerVersion {
	return lb.OwnerVersion{Athanor: own.athanor, Server: own.server, G: own.v.g, E: own.v.e}
}

func (t *table) statusLocked(m *lb.StatusMessage, held *listener.Held, fx *later) (func() answer, <-chan answer) {
	a := lb.StatusAnswer{Owners: []lb.OwnerReport{}}
	var redact later
	running := map[int]string{}
	now := t.clock.Now()
	for _, ref := range m.Owners {
		own := t.owners[route{ref.Athanor, ref.Server}]
		if own == nil {
			continue
		}
		t.lapseIfPassedLocked(own, fx)
		r := lb.OwnerReport{Athanor: own.athanor, Server: own.server, G: own.v.g, E: own.v.e, State: "running",
			Programs: []lb.ProgramReport{}}
		if own.lapsed {
			r.State = "draining"
		} else if left := own.leaseEnd.Sub(now); left > 0 {
			r.LeaseMsLeft = uint64(left / time.Millisecond)
		}
		for _, p := range own.programs {
			r.Programs = append(r.Programs, t.programReportLocked(own, p, &redact))
		}
		if i := slices.IndexFunc(own.sessions, func(s *session) bool { return s.stage == stageRunning && s.refusal == "" }); i >= 0 {
			running[len(a.Owners)] = own.sessions[i].id
		}
		a.Owners = append(a.Owners, r)
	}
	// Keep the request's answer grant while masking, after the table unlocks.
	fx.add(redact.run)
	if len(running) == 0 {
		return func() answer { return written(lb.WriteStatus(a)) }, nil
	}
	return nil, t.status(fx, held, a, m.Nonce, running)
}

// programStatusLocked is failed while any of the program's keys is, else
// running with a process running, else idle.
func (t *table) programStatusLocked(own *owner, name string) string {
	for k, c := range own.crashes {
		if k.program == name && c.failed {
			return "failed"
		}
	}
	if t.runningLocked(own, name) > 0 {
		return "running"
	}
	return "idle"
}

func (t *table) runningLocked(own *owner, name string) uint64 {
	var n uint64
	for _, s := range own.sessions {
		if s.program.Name == name && s.stage == stageRunning {
			n++
		}
	}
	return n
}

func (t *table) programReportLocked(own *owner, p lb.Program, redact *later) lb.ProgramReport {
	ps := own.progs[p.Name]
	r := lb.ProgramReport{Name: p.Name, Status: t.programStatusLocked(own, p.Name), Restarts: ps.restarts, Home: p.Home,
		Sessions: t.runningLocked(own, p.Name)}
	if ps.lastError != "" {
		message, secrets := ps.lastError, own.secrets
		r.Error = &message
		redact.add(func() { message = lb.Mask(message, lb.Masked(secrets)) })
	}
	var tail string
	var bytes uint64
	if ps.last != nil {
		out := ps.last.out
		var stderr lb.StderrSnapshot
		stderr, bytes = t.bufs.stderrSnapshot(out, p.Home == "kept")
		if p.Home != "kept" {
			secrets := out.secrets
			redact.add(func() { tail = t.bufs.maskStderr(stderr, secrets) })
		}
	}
	if p.Home == "kept" {
		r.StderrBytes = &bytes
		var measured uint64
		any := false
		for id := range ps.homes {
			if h := t.homes[id]; h != nil && h.athanor == own.athanor {
				if h.measure != nil {
					measured += *h.measure
					any = true
				}
				r.OverCap = r.OverCap || h.overCap
			}
		}
		if any {
			r.HomeBytes = &measured
		}
	} else {
		r.StderrTail = &tail
	}
	return r
}

// ————— a session's end, by the service —————

// endLocked ends s for c, its process released with grace once the lock
// is let go; a session not yet spawned is refused at its next step, its
// ask for a place withdrawn. It reports whether this was the first cause.
func (t *table) endLocked(s *session, c cause, grace int64, fx *later) bool {
	if s.cause != causeNone || s.stage >= stageEnded {
		return false
	}
	s.cause, s.grace = c, grace
	close(s.stopped)
	s.cancel()
	if s.idle != nil {
		s.idle.Stop()
	}
	if sp := s.spawn; sp != nil {
		t.releaseLater(sp, grace, fx)
	}
	return true
}

// releaseLater asks sp's release with grace once the lock is let go, on a
// goroutine of its own, as every keeper ask is: a write to the keeper may
// wait out the channel's write bound, and no request's answer waits on it.
// Only the keeper's released frees what the session held.
func (t *table) releaseLater(sp Spawn, grace int64, fx *later) {
	fx.add(func() {
		t.running.Add(1)
		go func() {
			defer t.running.Done()
			sp.Release(grace)
		}()
	})
}

// relayFault ends a session whose relay broke. Its event loop records the
// reason before it handles the exit or release for that fault.
func (t *table) relayFault(s *session, stdinTimedOut bool) {
	defer fatal("table.relayFault")
	var fx later
	why := causeRelay
	if stdinTimedOut {
		why = causeStdinTimeout
	}
	t.mu.Lock()
	ended := t.endLocked(s, why, 0, &fx)
	t.mu.Unlock()
	if ended && stdinTimedOut {
		t.bufs.stdinTimeout(s.out)
	}
	fx.run()
}
