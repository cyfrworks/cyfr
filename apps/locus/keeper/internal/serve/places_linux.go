// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// readEvery is how often the reader reads every live spawn's group and
// retries the removal of every group a retirement could not remove.
var readEvery = time.Second

// readUse is the reader's one read of a group, removeGroup a retirement's
// removal of one, and now the clock readings and their ages are told by.
var (
	readUse     = (*cgroup.Group).Used
	removeGroup = (*cgroup.Group).Remove
	now         = time.Now
)

// limitsOf is the bounds the keeper sets a spawn of a kind to, on a pool
// of work W, a runner's at the keeper's runners' processors
// (admission.LimitsOf); a test sets the bound its spawns' work needs.
var limitsOf = admission.LimitsOf

// aloneSpare is how far under its person's machine's pool a session's bound
// is, so one alone in it meets its own bound before the pool's.
const aloneSpare = 32 << 20

// limits is limitsOf's for this keeper's pool. One person's machine's is
// theirs alone, so a session there may hold all of it but aloneSpare.
func (s *server) limits(kind string) admission.Limits {
	l := limitsOf(kind, s.ledger.Work(), s.runner)
	if s.cfg.Memory > 0 && admission.Kinds[kind] == admission.Session {
		l.MemoryBytes = s.ledger.Work() - min(s.ledger.Work(), aloneSpare)
	}
	return l
}

// place is one piece of work the keeper follows from before its preparation
// to its release (the protocol's package doc says how): whose it is, whether
// a spawn has named it, the spawn made in it and that spawn's last reading.
type place struct {
	whose protocol.Whose
	// entry is the place in the keeper's one admission (s.ledger): it has
	// room once entry.Admitted(), and only then may a spawn name it.
	entry *admission.Entry
	// named says a spawn has claimed the place: no drop frees it and no
	// other spawn may name it.
	named bool
	// spawn is the spawn made in the place, nil while its claim has made
	// none: a refusal before then frees the place, and from then only that
	// spawn's retirement does, in the step its group is removed, whether
	// the spawn started or was refused.
	spawn *spawn
	// reading is the last reading of its spawn's group, begun at readAt; a
	// zero readAt is no reading yet. A session's in a person's VM is the
	// guest's reading of it.
	reading protocol.Reading
	readAt  time.Time
	// machine is the person's VM a session place of a keeper that gives
	// the wall is in (machineFor), whose one charge holds it; nil for a
	// place on the host.
	machine *machine
	// known is what its athanor's home was known by here as it became theirs
	// (admitsPlace), and unknown that the home is known so no more (endUnknown):
	// no spawn may name the place then.
	known   macenvelope.Key
	unknown bool
}

// removal is what a retirement whose group could not be removed leaves to
// the reader's retry: whether to send `released` once the group is gone,
// and whether a pooled spawn's uid was found clean, to go back to its pool
// then. A kept spawn's is never clean: its uid is no pool's.
type removal struct {
	notify bool
	clean  bool
	// trying says a retry of the removal is out.
	trying bool
}

func whoseOf(req *protocol.Request) protocol.Whose {
	return protocol.Whose{Kind: req.Kind, Athanor: req.Athanor, Subject: req.Subject}
}

// placeRef is what a ledger entry's Ref holds: whose channel its place is
// on, and its id there.
type placeRef struct {
	c  *client
	id string
}

// kindOfRole says whether c's role places and assigns kind: the role that
// keeps the floor its runners' kinds alone, every other role every other
// kind.
func kindOfRole(c *client, kind string) bool {
	return admission.FloorKind(kind) == c.role.spec.Floor
}

// handlePlace enters a place of a new id in the keeper's one admission,
// answered `placed` once it has room or refused `no_memory` (admit); one
// of an id the keeper already holds, or of a kind its role does not place,
// is refused at once. One read before its role's end and handled after it
// enters nothing, and nothing answers it.
func (s *server) handlePlace(c *client, req *protocol.Request) {
	if !kindOfRole(c, req.Kind) {
		s.log.Warn("place %s refused: role %s does not place a %s", req.ID, c.role.spec.Name, req.Kind)
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeBadRequest))
		return
	}
	known, admitted := s.admitsPlace(c, req.Athanor)
	if !admitted {
		s.unadmitted(c, req)
		return
	}
	s.mu.Lock()
	if c.ended() {
		s.mu.Unlock()
		return
	}
	_, held := c.places[req.ID]
	// A session of a person whose disk is being removed is placed no more
	// (removeDisk).
	removed := c.role.spec.Kept && admission.Kinds[req.Kind] == admission.Session && req.Athanor != "" && s.removing(req.Athanor)
	if !held && !removed {
		e := &admission.Entry{Role: c.role.spec.Name, Floor: c.role.spec.Floor, Kind: req.Kind,
			Athanor: req.Athanor, Subject: req.Subject, Ref: placeRef{c: c, id: req.ID}}
		if req.AthanorMax != nil {
			e.AthanorMax = *req.AthanorMax
		}
		p := &place{whose: whoseOf(req), entry: e, known: known}
		// On a keeper that gives the wall every session of a person runs in
		// their VM, charged once by it.
		if s.wall && c.role.spec.Kept && admission.Kinds[req.Kind] == admission.Session && req.Athanor != "" {
			p.machine = s.machineFor(c.role, req.Athanor, req.AthanorMax, known)
			p.machine.places++
			e.Machine = p.machine.entry
		} else if s.cfg.Memory == 0 {
			// A person's own machine's pool is what that person may hold: the
			// relays there are of what the machine keeps beside it.
			e.Relay = admission.RelayBytes
		}
		c.places[req.ID] = p
		s.admit(s.ledger.Place(e, now()))
	}
	s.mu.Unlock()
	switch {
	case held:
		s.log.Warn("place %s refused: role %s already holds it", req.ID, c.role.spec.Name)
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeBadRequest))
		return
	case removed:
		s.log.Warn("place %s refused: its person's disk is being removed", req.ID)
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnavailable))
		return
	}
	s.drain(c)
}

// handleDrop frees a place no spawn has named, one still waiting for room
// among them; a named one is freed with its spawn. It answers nothing.
func (s *server) handleDrop(c *client, req *protocol.Request) {
	s.mu.Lock()
	if p := c.places[req.Place]; p != nil && !p.named {
		s.freePlace(c, req.Place)
	}
	s.mu.Unlock()
	s.drain(c)
}

// freePlace frees c's place id, in the keeper's admission too, with s.mu
// held: what then fits is queued for its clients. A named place of a
// person whose disk is being removed is a start or a session the removal
// waits for (endPersonsStanding): its freeing asks the removal's finish.
func (s *server) freePlace(c *client, id string) {
	if p := c.places[id]; p != nil {
		delete(c.places, id)
		s.admit(s.ledger.Drop(p.entry, now()))
		if p.machine != nil {
			s.unplaced(p.machine)
		}
		if a := personsPlace(c, p); a != "" && p.named {
			if n := s.named[a]; n > 1 {
				s.named[a] = n - 1
			} else {
				delete(s.named, a)
			}
			if s.removing(a) {
				go s.finishRemoval("the end of a start or a session of its person's", a)
			}
		}
	}
}

// personsPlace is the athanor whose session place p of c's is, where c's
// role keeps homes, "" for any other.
func personsPlace(c *client, p *place) string {
	if !c.role.spec.Kept {
		return ""
	}
	return p.whose.Athanor
}

// ending freezes the charge of sp's place until it is free, with s.mu held. A spawn
// ends once its start is over: one that has no relay by then gets none.
func (s *server) ending(sp *spawn) {
	if sp.relay == nil {
		s.relayEnded(sp)
	}
	if p := sp.client.places[sp.place]; p != nil && p.spawn == sp {
		s.ledger.Ending(p.entry, now())
	}
}

// admit queues, with s.mu held, what a step of the admission asks the
// keeper to send, on each client's own queue in its order (client.queue):
// each VM's ask for memory is answered (tendMemory),
// each place admitted is answered `placed` with its spawn's memory bound,
// each start refused is freed and answered `no_memory` with what holds the
// memory, and each work at rest asked to give way is named to its role. No
// step waits for a line to be written: a client that stops reading holds
// only its own lines. What the step changed of the places and their relays is
// told to slowPool.
func (s *server) admit(ev admission.Events) {
	s.heldChanged()
	for _, e := range ev.Settled {
		m := e.Ref.(machineRef).m
		m.settled++
		m.wake()
	}
	for _, e := range ev.Admitted {
		if vm, ok := e.Ref.(machineRef); ok {
			s.machineAnswered(vm.m, true)
			continue
		}
		ref := e.Ref.(placeRef)
		limits := s.limits(e.Kind)
		ref.c.queue(protocol.NewPlaced(ref.id, limits.MemoryBytes))
		if e.Machine != nil {
			// A quiet VM is given its memory back while the start is on its way.
			e.Machine.Ref.(machineRef).m.wake()
		}
	}
	for _, r := range ev.Refused {
		if vm, ok := r.Entry.Ref.(machineRef); ok {
			what := "a person's VM for a folder's operation is refused"
			if vm.m.waking != nil {
				what = "a person's VM sleeps on, and the work that came to it is refused"
			}
			s.log.Warn("%s: no room in the pool for it (needs %s, %s free)", what, describeBytes(r.Held.Need), describeBytes(r.Held.Free))
			s.machineAnswered(vm.m, false)
			continue
		}
		ref := r.Entry.Ref.(placeRef)
		p := ref.c.places[ref.id]
		delete(ref.c.places, ref.id)
		if p != nil && p.machine != nil {
			s.unplaced(p.machine)
		}
		s.log.Warn("place %s of role %s refused: no room in the pool for a %s (needs %s, %s free)", ref.id,
			ref.c.role.spec.Name, r.Entry.Kind, describeBytes(r.Held.Need), describeBytes(r.Held.Free))
		ref.c.queue(protocol.NewNoMemory(ref.id, heldOf(r.Held)))
	}
	for _, e := range ev.GiveWay {
		if vm, ok := e.Ref.(machineRef); ok {
			go s.giveWay(vm.m)
			continue
		}
		ref := e.Ref.(placeRef)
		ref.c.queue(protocol.NewGiveWay(ref.id))
	}
}

// machineAnswered tells what waits on m whether it was admitted: a folder's
// operation, for one placed alone (holdMachine), or its own waking (sleep);
// s.mu is held.
func (s *server) machineAnswered(m *machine, admitted bool) {
	if m.alone != nil {
		m.alone <- admitted
	}
	if m.waking != nil {
		m.waking <- admitted
		m.waking = nil
	}
}

func heldOf(h admission.Held) protocol.Held {
	held := protocol.Held{Need: h.Need, Free: h.Free, Others: h.Others, Mine: make([]protocol.Holding, 0, len(h.Mine))}
	for _, m := range h.Mine {
		held.Mine = append(held.Mine, protocol.Holding{Kind: m.Kind, Subject: m.Subject, Bytes: m.Bytes})
	}
	return held
}

// admitTick is the admission's second: starts admitted as room came,
// those that waited their time refused, work at rest asked to give way.
// A second in which uses went uncounted, every counter held, logs their
// count alone: no athanor, subject or role of theirs.
func (s *server) admitTick() {
	s.mu.Lock()
	s.admit(s.ledger.Tick(now()))
	for _, m := range s.vms {
		m.wake()
	}
	uncounted := s.ledger.Uncounted()
	grew := uncounted > s.uncounted
	s.uncounted = uncounted
	s.mu.Unlock()
	if grew {
		s.log.Warn("%d uses went uncounted since the keeper started: every counter is held and none may go yet", uncounted)
	}
}

// handleAssign makes a place whose the request says, an athanor or a subject
// it does not name cleared, answered `assigned`. Only the floor's role
// assigns, and within its place's class: an assign of another role, of
// another class or of a place the keeper does not hold is refused. No
// assign reaches a place whose spawn binds packs: only a kept role's do,
// and a kept role is never the floor's (ParseRole).
func (s *server) handleAssign(c *client, req *protocol.Request) {
	if !c.role.spec.Floor || !kindOfRole(c, req.Kind) {
		s.log.Warn("assign %s refused: role %s does not assign a %s", req.ID, c.role.spec.Name, req.Kind)
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeBadRequest))
		return
	}
	known, admitted := s.admitsPlace(c, req.Athanor)
	if !admitted {
		s.unadmitted(c, req)
		return
	}
	s.mu.Lock()
	p := c.places[req.Place]
	other := false
	if p != nil {
		if other = !s.ledger.Assign(p.entry, req.Kind, req.Athanor, req.Subject, now()); !other {
			p.whose, p.known, p.unknown = whoseOf(req), known, false
		}
	}
	s.mu.Unlock()
	switch {
	case other:
		s.log.Warn("assign %s refused: place %s is of another class than a %s", req.ID, req.Place, req.Kind)
	case p == nil:
		s.log.Warn("assign %s refused: role %s holds no place %s", req.ID, c.role.spec.Name, req.Place)
	default:
		s.send(c, protocol.NewAssigned(req.ID))
		return
	}
	s.send(c, protocol.NewError(req.ID, "", protocol.CodeBadRequest))
}

// handleRest makes the session of a place work at rest, or work again
// (admission's Rest). The guest of a session in a person's VM, whose own
// keeper admits by the same rule, has it with the next reading of the session
// (readGuest). It answers nothing.
func (s *server) handleRest(c *client, req *protocol.Request) {
	s.mu.Lock()
	s.placeRests(c, req)
	s.mu.Unlock()
	s.drain(c)
}

// placeRests applies what req says of its place's program; s.mu is held.
func (s *server) placeRests(c *client, req *protocol.Request) {
	if p := c.places[req.Place]; p != nil && p.spawn != nil && req.Rests != nil {
		s.admit(s.ledger.Rest(p.entry, *req.Rests, now()))
		if p.machine != nil {
			p.machine.wake()
		}
	}
}

// guestGivesWay passes to a session's role its guest's keeper's ask that it
// give way: the person's own VM is short of room.
func (s *server) guestGivesWay(l *guestLink, place string) {
	l.mu.Lock()
	sessions := make([]*spawn, 0, len(l.spawns))
	for _, sp := range l.spawns {
		sessions = append(sessions, sp)
	}
	l.mu.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, sp := range sessions {
		if sp.guestPlace == place {
			sp.client.queue(protocol.NewGiveWay(sp.place))
		}
	}
}

// What a spawn's claim of its place came to.
type claim int

const (
	claimed claim = iota
	// claimNone: c holds no such place, one still waiting for room, or
	// one another spawn named.
	claimNone
	// claimOthersPacks: the spawn names packs not its place's athanor's,
	// or of a role that keeps none; the place is freed.
	claimOthersPacks
	// claimRemoving: the place is a session's of a person whose disk is
	// being removed (removeDisk); the place is freed.
	claimRemoving
	// claimUnknown: the place is of a home that is known here no more
	// (endUnknown); the place is freed.
	claimUnknown
)

// claimPlace has a starting spawn of c name its place. Whose packs it
// binds is decided in the same step, under s.mu: only its place's
// athanor's, of the kept role whose keeper keeps them; no assign reaches
// that role's places (handleAssign), so the athanor checked is the athanor
// bound. Its home's file is read again first: a place is good for as long as
// that says what it said as the place was made, and not until the next look at
// it (endUnknown). A claimed spawn's bounds are those of its place's kind at its
// claim.
func (s *server) claimPlace(c *client, req *protocol.Request) (claim, admission.Limits) {
	athanor := ""
	s.mu.Lock()
	if p := c.places[req.Place]; p != nil {
		athanor = p.whose.Athanor
	}
	s.mu.Unlock()
	known, _ := s.admits(athanor)
	s.mu.Lock()
	defer s.mu.Unlock()
	p := c.places[req.Place]
	if p == nil || p.named || !p.entry.Admitted() {
		return claimNone, admission.Limits{}
	}
	if p.machine != nil {
		s.endIfUnknown(p.machine, known)
	}
	// One that became another's meanwhile was read for that (handleAssign).
	if p.whose.Athanor == athanor && athanor != "" && !s.isKnownBy(p.known, known) {
		p.unknown = true
	}
	if p.unknown {
		s.freePlace(c, req.Place)
		return claimUnknown, admission.Limits{}
	}
	a := personsPlace(c, p)
	if a != "" && s.removing(a) {
		s.freePlace(c, req.Place)
		return claimRemoving, admission.Limits{}
	}
	if req.Packs != nil {
		if req.Packs.Athanor != p.whose.Athanor || s.packs == nil || !c.role.spec.Kept {
			s.freePlace(c, req.Place)
			return claimOthersPacks, admission.Limits{}
		}
	}
	// Named, the place is a start of its person's that a removal of their
	// disk, marked after this step, waits for (s.named): the mark read above
	// and this count are one step under s.mu.
	p.named = true
	if a != "" {
		if s.named == nil {
			s.named = map[string]int{}
		}
		s.named[a]++
	}
	return claimed, s.limits(p.whose.Kind)
}

// madeIn makes sp the spawn made in the place id it claimed: from here its
// retirement frees the place, and no refusal does.
func (s *server) madeIn(id string, sp *spawn) {
	s.mu.Lock()
	defer s.mu.Unlock()
	sp.place = id
	p := sp.client.places[id]
	p.spawn = sp
	s.ledger.Spawned(p.entry, now())
}

// handleMeasure answers whose a place is, its last reading and that
// reading's age, from what the reader stored: it never reads a group itself.
// What it says of the place's program is a rest's word.
func (s *server) handleMeasure(c *client, req *protocol.Request) {
	var reply any = protocol.NewError(req.ID, "", protocol.CodeUnmeasured)
	s.mu.Lock()
	s.placeRests(c, req)
	if p := c.places[req.Place]; p != nil && !p.readAt.IsZero() {
		reply = protocol.NewMeasured(req.ID, p.whose, p.reading, uint64(now().Sub(p.readAt).Milliseconds()))
	}
	s.mu.Unlock()
	s.send(c, reply)
}

// handleReport answers the asking role's counters past the report's after, of
// the people of the home it names and of nobody, a page of them, beside the
// keeper's boot, the machine's numbers and the wall its start decided (giveWall):
// a role sees only its own counters, kept by its name across its process's
// restarts, and tells a home of no other's.
func (s *server) handleReport(c *client, req *protocol.Request) {
	after, _ := req.After.Rev()
	s.mu.Lock()
	r := s.ledger.Report(c.role.spec.Name, after, func(athanor string) bool {
		return athanor == "" || homeOf(athanor) == req.HomeID
	}, now())
	boot, budget, wall := s.boot, s.budget, s.wallClass
	s.mu.Unlock()
	report := protocol.Report{Boot: boot, Budget: budget, Work: r.Work, Floor: r.Floor, Used: r.Used, Wall: wall, Next: r.Next,
		Counters: make([]protocol.Counter, 0, len(r.Counters))}
	for _, k := range r.Counters {
		report.Counters = append(report.Counters, protocol.Counter{Rev: k.Rev, Day: k.Day, Athanor: k.Athanor, Kind: k.Kind,
			Subject: k.Subject, Bytes: k.Bytes, MiBMs: k.MiBMs, MeasuredMs: k.MeasuredMs, CPUMs: k.CPUMs, PeakBytes: k.PeakBytes,
			Cap: k.Cap, Machine: k.Machine, Either: k.Either})
	}
	s.send(c, protocol.NewReported(req.ID, report))
}

// reader reads every live spawn's group, retries the removal of every
// group a retirement could not remove, and steps the admission's second
// (admitTick), each readEvery until stop closes.
func (s *server) reader(stop <-chan struct{}) {
	tick := time.NewTicker(readEvery)
	defer tick.Stop()
	for {
		select {
		case <-stop:
			return
		case <-tick.C:
			s.read()
			s.retryRemovals()
			s.admitTick()
		}
	}
}

// read starts a read of the group of every live spawn, and of every one a
// retirement could not remove, each on a goroutine of its own, outside mu:
// no read however slow holds back a request or another group's read. A
// group whose read is still out is not read again until it returns, its
// place keeping the last reading meanwhile. A reading is dated by when it
// was begun, so nothing that came while it was under way is taken for older
// than it (Ledger.SlowAt). It is stored only while
// the place still names that spawn: a pooled spawn's group is named by its
// uid, which another spawn may take once this one's group is gone, and the
// place goes in the step the group does. A read that fails leaves the last
// reading as it was. A read of a group the kernel serves returns at once,
// and ends with an error once its group is removed, whether the removal
// came before its open of memory.stat or between its open and its read: a
// goroutine is left behind its spawn only by a read that never returns,
// which the kernel's cgroup files do not do, so only a test's gate that
// stays closed leaves one. The process that holds the network a person's
// sessions share is read with the one of them of the lowest number, so
// what it holds is charged to the person and to the pool, once. It answers a wait for the reads it started,
// which the reader does not wait for.
func (s *server) read() (wait func()) {
	// The seams are read here, on the caller's goroutine, which a test that
	// sets them joins before it puts them back.
	use, clock := readUse, now
	s.mu.Lock()
	due := make([]*spawn, 0, len(s.spawns)+len(s.unremoved))
	holders := map[*spawn]*cgroup.Group{}
	for _, sp := range s.spawns {
		due = append(due, sp)
		if h := sp.shared; h != nil && h.lowest() == sp {
			holders[sp] = h.group
		}
	}
	for sp := range s.unremoved {
		due = append(due, sp)
	}
	type vmRead struct {
		machine *machine
		vm      guestVM
		sample  admission.Sample
		at      time.Time
	}
	var machines []vmRead
	for _, m := range s.vms {
		if m.vm != nil && !m.ending && m.reading.CompareAndSwap(false, true) {
			machines = append(machines, vmRead{machine: m, vm: m.vm, sample: s.ledger.Sample(m.entry), at: clock()})
		}
	}
	s.mu.Unlock()
	var reads sync.WaitGroup
	// A person's VM is read by its VMM's group: the host's one charge for
	// it, whose counter is its charge less its sessions' readings.
	for _, read := range machines {
		m := read.machine
		reads.Add(1)
		go func() {
			defer reads.Done()
			defer m.reading.Store(false)
			got, err := read.vm.Used()
			if err != nil {
				return
			}
			s.mu.Lock()
			defer s.mu.Unlock()
			if !m.ending {
				s.ledger.ReadSample(m.entry, read.sample, got.Bytes, got.Lesser, got.CPUUsec, read.at)
				s.heldChanged()
			}
		}()
	}
	for _, sp := range due {
		if !sp.reading.CompareAndSwap(false, true) {
			continue
		}
		reads.Add(1)
		if sp.machine != nil {
			go func() {
				defer reads.Done()
				defer sp.reading.Store(false)
				s.readGuest(sp, clock)
			}()
			continue
		}
		go func() {
			defer reads.Done()
			defer sp.reading.Store(false)
			at := clock()
			got, err := use(sp.group)
			if err != nil {
				return
			}
			if holder := holders[sp]; holder != nil {
				if held, err := use(holder); err == nil {
					got.Bytes += held.Bytes
				}
			}
			s.mu.Lock()
			defer s.mu.Unlock()
			if p := sp.client.places[sp.place]; p != nil && p.spawn == sp {
				p.reading, p.readAt = protocol.Reading{Bytes: got.Bytes, Lesser: got.Lesser, CPUUs: got.CPUUsec}, at
				s.ledger.Read(p.entry, got.Bytes, got.Lesser, got.CPUUsec, at)
				s.heldChanged()
			}
		}()
	}
	return reads.Wait
}

// slowPool writes what the pool's work is slowed beyond (Ledger.SlowAt)
// where it changed, at each signal (heldChanged) until stop closes. It alone
// writes it and no one waits for it, since the write itself may take as long
// as the kernel needs to take memory back (cgroup.Tree's Slow). One that
// fails is said once until one works again, and tried again at the next.
func (s *server) slowPool(stop <-chan struct{}) {
	if s.slow == nil {
		return
	}
	var at uint64
	failing := false
	for {
		select {
		case <-stop:
			return
		case <-s.held:
		}
		s.mu.Lock()
		next := s.ledger.SlowAt()
		s.mu.Unlock()
		if next == at {
			continue
		}
		err := s.slow(next)
		if err == nil {
			at = next
		} else if !failing {
			s.log.Warn("what the pool's work is slowed beyond is not followed: %v", err)
		}
		failing = err != nil
	}
}

// heldChanged tells slowPool that a place was read or let hold more, or that places
// or their relays came or went. It
// never waits: signals not yet taken are one.
func (s *server) heldChanged() {
	select {
	case s.held <- struct{}{}:
	default:
	}
}

// retryRemovals retries the removal of every group a retirement could not
// remove, each on a goroutine of its own and one retry at a time per group,
// so that a removal however slow (it waits up to two seconds for the
// group's last process) delays no read. The retry that removes a group
// finishes its retirement: the spawn leaves spawns with its place, a clean
// pooled uid goes back to its pool, its egress cleared first, and the
// `released` is sent. It answers a wait for the retries it started, which
// the reader does not wait for.
func (s *server) retryRemovals() (wait func()) {
	remove := removeGroup
	s.mu.Lock()
	var due []*spawn
	for sp, r := range s.unremoved {
		if !r.trying {
			r.trying = true
			due = append(due, sp)
		}
	}
	s.mu.Unlock()
	var retries sync.WaitGroup
	for _, sp := range due {
		retries.Add(1)
		go func() {
			defer retries.Done()
			s.retryRemoval(sp, remove)
		}()
	}
	return retries.Wait
}

func (s *server) retryRemoval(sp *spawn, remove func(*cgroup.Group) error) {
	err := remove(sp.group)
	s.mu.Lock()
	r := s.unremoved[sp]
	if err != nil {
		r.trying = false
	}
	s.mu.Unlock()
	if err != nil {
		return
	}
	s.mu.Lock()
	if r.clean {
		_ = sp.pool.Release(sp.account.UID)
	}
	s.forget(sp)
	delete(s.unremoved, sp)
	s.mu.Unlock()
	s.log.Info("spawn %s: its memory group of uid %d removed on a retry; retired", sp.id, sp.account.UID)
	if r.notify {
		s.send(sp.client, protocol.NewReleased(sp.id))
	}
}
