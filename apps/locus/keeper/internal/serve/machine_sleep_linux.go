// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/checkpoint"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
	"golang.org/x/sys/unix"
)

// A VM asleep. A person's VM whose programs all wait, and to which nothing has
// come for admission.SleepAfter, or that other work needs the room of, is saved
// to the checkpoint volume (package checkpoint) and its VMM ended: it is files
// there and no more, with no process, memory, processor, group, route or device
// of its own and nothing charged for it. Its sessions stay its sessions, their
// streams to their roles open. The first work that comes for any of them has
// another VMM resume it where it was, and waits for that (awaitWhole).
//
// One goroutine takes it there and back, the one that follows its memory
// (tendMemory), so one VM is never saved and resumed at once. To its sessions
// and to everything else that asks of it, a VM asleep is one that runs and
// whose end is a sleeper's: what ends a VM ends it so.
//
// To sleep, its programs are frozen in the guest, everything either side has
// sent is read by the other, its route is closed, its disk is synced and frozen,
// and only then is the machine paused and written. Work that comes before its
// VMM is ended has it go on as it was. What is on the volume is whole and signed
// before the VMM ends, and says of what disk, sessions and machine it is.
//
// To wake, what it takes to run is first reserved in the pool. Then everything
// its manifest says is held to what is there now, and its disk's record is made
// to say that the checkpoint is spent, before a VMM is given any of it: so it
// runs once, whatever fails after. The guest's generator is seeded anew, and its
// connections made again, before a program of it goes on. A checkpoint that is
// not what was saved, or that does not resume, ends the VM and every session in
// it, saying why; the next session boots one from the disk, which was whole
// when it was frozen.
const (
	// quietWait bounds the freezing of a guest's programs and the agreement of
	// both sides that nothing is on its way between them.
	quietWait = 15 * time.Second
	// agreeAgain is how often that is asked.
	agreeAgain = 2 * time.Millisecond
	// writeWait bounds the writing of a machine to the volume, and proveWait
	// the reading of it and its disk whole for its manifest or against it.
	writeWait = time.Minute
	proveWait = 5 * time.Minute
	// heldAgain is how often a release waits to know whether its VM sleeps.
	heldAgain = 5 * time.Millisecond
)

// rejoinWait bounds what a guest that goes on is given: its seed, each of its
// connections, and the end of every session released while it slept. A variable
// its tests shorten.
var rejoinWait = 30 * time.Second

// checkpointed is the checkpoint of a VM asleep.
type checkpointed struct {
	// manifest is what was published of it, and folder where its files are.
	manifest checkpoint.Manifest
	folder   string
	// rest is the rest's name in the guest, and streams every stream that was
	// joined there, by its token, "" the control connection's.
	rest    string
	streams map[string]*vm.Conn
	link    *guestLink
}

// sleeper is the VM of a machine asleep: nothing runs, and it ends when it is
// told to.
type sleeper struct {
	guestVM
	once   sync.Once
	ctx    context.Context
	cancel context.CancelFunc
	how    vm.Ended
}

func (sl *sleeper) end(how vm.Ended) vm.Ended {
	sl.once.Do(func() {
		sl.how = how
		sl.cancel()
	})
	return sl.how
}

var errAsleep = errors.New("the VM sleeps")

func (sl *sleeper) Kill()                            { sl.end(vm.EndKilled) }
func (sl *sleeper) End(time.Duration) vm.Ended       { return sl.end(vm.EndAcknowledged) }
func (sl *sleeper) Done() <-chan struct{}            { return sl.ctx.Done() }
func (sl *sleeper) HowEnded() vm.Ended               { return sl.how }
func (sl *sleeper) KilledFor() (cgroup.Cause, error) { return cgroup.NotKilled, nil }
func (sl *sleeper) Group() *cgroup.Group             { return nil }
func (sl *sleeper) Used() (cgroup.Use, error)        { return cgroup.Use{}, errAsleep }
func (sl *sleeper) Dial(uint32, time.Duration) (net.Conn, error) {
	return nil, errAsleep
}
func (sl *sleeper) ConnectWithin(time.Duration) (*vm.Control, error) { return nil, errAsleep }
func (sl *sleeper) Plugged(context.Context) (int, error)             { return 0, errAsleep }

// rester takes one VM to sleep and back.
type rester struct {
	s    *server
	m    *machine
	t    *tended
	line *memoryLine
	checkpointed
	// asked says the guest was asked to hold its programs, held that it said it
	// does, stood that its disk was synced and frozen beneath them, paused that
	// its processors were stopped, and written that its state was asked to be
	// written, which ends its connections.
	asked, held, stood, paused, written bool
	// handed is the VM's handing while it is this one's (takeOver).
	handed chan struct{}
	// bytes is what the VM takes to run again.
	bytes uint64
}

// restOf is what puts t's VM to sleep where it is to be now, nil where it is
// not: the ledger says so (admission's MaySleep), and nothing of it is on its
// way in or out. Decided and said in one step: work that comes after finds the
// VM not whole, and waits.
func (s *server) restOf(t *tended, line *memoryLine) *rester {
	s.mu.Lock()
	defer s.mu.Unlock()
	m := t.m
	if !s.ledger.MaySleep(m.entry, now()) || m.ending || m.lost || m.link == nil || !m.narrowing.IsZero() ||
		m.places != len(m.sessions) || !t.returning.IsZero() {
		return nil
	}
	r := &rester{s: s, m: m, t: t, line: line, bytes: m.entry.Room(),
		checkpointed: checkpointed{folder: m.booted.Save, rest: randomHex(16), link: m.link, streams: map[string]*vm.Conn{"": m.link.ctl.Conn()}}}
	for _, sp := range m.sessions {
		if sp.guest == "" || sp.stream == nil {
			return nil
		}
		if !sp.stream.Closed() {
			r.streams[sp.token] = sp.stream
		}
	}
	r.manifest = checkpoint.Manifest{Athanor: m.athanor, Sessions: m.roster(), VM: m.vmID, GuestBoot: m.bootID, Machine: s.identity(m)}
	if m.whole == nil {
		m.whole, m.drained = make(chan struct{}), false
		s.ledger.Lend(m.entry, 0)
	}
	return r
}

// roster is every session in m as its checkpoint names it, by the guest's name
// of each, those released since it slept among them; s.mu is held.
func (m *machine) roster() []checkpoint.Session {
	all := make([]checkpoint.Session, 0, len(m.sessions)+len(m.owed))
	for _, sp := range m.sessions {
		if slices.Contains(m.owed, sp) {
			continue
		}
		of := checkpoint.Session{Guest: sp.guest, Spawn: sp.id, Home: sp.keptHome, Packs: sp.packsDigest}
		if p := sp.client.places[sp.place]; p != nil {
			of.Subject, of.Kind = p.whose.Subject, p.whose.Kind
		}
		all = append(all, of)
	}
	if m.checkpoint != nil {
		for _, of := range m.checkpoint.manifest.Sessions {
			if slices.ContainsFunc(m.owed, func(sp *spawn) bool { return sp.guest == of.Guest }) {
				all = append(all, of)
			}
		}
	}
	slices.SortFunc(all, func(a, b checkpoint.Session) int { return cmp.Compare(a.Guest, b.Guest) })
	return all
}

// identity is what m runs as and on, as its checkpoint names it.
func (s *server) identity(m *machine) checkpoint.Machine {
	return checkpoint.Machine{Image: s.image, Host: s.host, VCPUs: m.booted.VCPUs, MemoryMiB: m.booted.MemoryMiB, BootMiB: m.booted.BootMiB}
}

// identities is the image's own digest, which every file a VMM is started from
// is under, its kernel, its programs and the VMM itself, and what a saved
// machine can be resumed on: this kernel, on these processors. One that does not
// read is an error, and a checkpoint is never bound to nothing. A variable its
// tests, which run in no image, replace.
var identities = func() (image, host string, err error) {
	image, ierr := identity(vm.DigestFile)
	kernel, kerr := identity("/proc/version")
	processors, perr := identity("/proc/cpuinfo")
	first, _, _ := strings.Cut(processors, "\n\n")
	return image, kernel + "\n" + first, errors.Join(ierr, kerr, perr)
}

// identity is what the file at path says, which is never nothing.
func identity(path string) (string, error) {
	raw, err := os.ReadFile(path)
	said := strings.TrimSpace(string(raw))
	if err == nil && said == "" {
		err = fmt.Errorf("%s says nothing", path)
	}
	return said, err
}

// openCheckpoints opens the checkpoint volume the keeper was given
// (CheckpointEnv), where it gives the wall. Without one, or with one the kernel
// is not found to encrypt, or where what a checkpoint is bound to does not read,
// no VM is ever saved: one left alone runs on, and ends
// once no session is left in it.
func (s *server) openCheckpoints() {
	if s.cfg.Checkpoints == "" {
		s.log.Info("a person's VM left alone keeps running: the keeper was given no encrypted volume to save it on (%s)", CheckpointEnv)
		return
	}
	store, err := checkpoint.Open(s.cfg.Checkpoints, s.boot, checkpoint.System)
	if err != nil {
		s.log.Error("a person's VM left alone keeps running, and nothing of it is written: %s: %v", CheckpointEnv, err)
		return
	}
	if s.image, s.host, err = identities(); err != nil {
		s.log.Error("a person's VM left alone keeps running, and nothing of it is written: this image and this machine are not known: %v", err)
		return
	}
	s.checkpoints = store
	s.log.Info("a person's VM left alone for %s is saved to the encrypted volume at %s and ended, and resumed by its next work", admission.SleepAfter, s.cfg.Checkpoints)
}

// sleep takes the VM to sleep, and answers what follows its memory once it runs
// again: at once where it was not put to sleep after all, and nil once it has
// ended.
func (r *rester) sleep() *memoryLine {
	s, m := r.s, r.m
	began := time.Now()
	ctx, came := r.untilWork()
	release, err := r.reserve(ctx)
	var asleep bool
	if err == nil {
		err = r.save(ctx)
		asleep = err == nil && r.end()
	}
	work := ctx.Err() != nil
	came()
	if !asleep {
		if err != nil && !work {
			s.log.Warn("a person's VM is not put to sleep, and runs on: %v", err)
			s.mu.Lock()
			if !s.ledger.Called(m.entry) {
				s.ledger.NotSlept(m.entry)
			}
			s.mu.Unlock()
		}
		// Before the VM's end goes on, where that has come: it may release it.
		r.discard()
		s.mu.Lock()
		r.handBack()
		s.mu.Unlock()
		err := r.undo()
		if release != nil {
			if err != nil && r.written {
				// A snapshot API timeout can leave the VMM writing. Its next
				// successful API call or its exit tells us that it has stopped.
				go func(g guestVM) {
					<-g.Done()
					release()
				}(r.t.vm)
			} else {
				release()
			}
		}
		if err != nil {
			if errors.Is(err, errEndBegan) && !r.stood && s.isEnding(m) {
				// Its programs are held for good. What they wrote may not all be
				// on its disk, and its guest's keeper still runs: the end it was
				// asked for sees to that, within its own bound.
				return r.line
			}
			r.line.close()
			s.loseMachine(m, fmt.Sprintf("it does not run on where it was not put to sleep: %v", err))
			return nil
		}
		m.wake()
		return r.line
	}
	release()
	s.log.Info("a person's VM sleeps: it and its %d sessions are on the checkpoint volume, written in %s, and nothing of it runs", len(r.manifest.Sessions), time.Since(began).Round(time.Millisecond))
	s.endUnused(m)
	if !r.awaitWork() {
		return nil
	}
	began = time.Now()
	if err := r.resume(); err != nil {
		r.line.close()
		s.loseMachine(m, fmt.Sprintf("its checkpoint is not resumed, and its sessions end: %v", err))
		return nil
	}
	s.log.Info("a person's VM is awake in %s, its guest's generator seeded anew before its programs went on", time.Since(began).Round(time.Millisecond))
	m.wake()
	return r.line
}

// untilWork is a context that ends once work comes to the VM, or its end does.
func (r *rester) untilWork() (context.Context, func()) {
	s, m, g := r.s, r.m, r.t.vm
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		for {
			s.mu.Lock()
			// What it was asked to give way for may have gone since: it goes
			// to sleep all the same.
			if s.ledger.Called(m.entry) || m.ending || m.lost {
				cancel()
			}
			s.mu.Unlock()
			select {
			case <-ctx.Done():
				return
			case <-g.Done():
				// Whatever ended its VMM: its end waits for what is under
				// way here, so nothing else would say so.
				cancel()
				return
			case <-m.tend:
			}
		}
	}()
	return ctx, cancel
}

// reserve holds room for what the VMM may write while saving the guest.
func (r *rester) reserve(ctx context.Context) (func(), error) {
	s := r.s
	if err := s.checkpoints.Check(r.folder); err != nil {
		return nil, err
	}
	plugged, err := r.t.vm.Plugged(ctx)
	if err != nil {
		return nil, err
	}
	// A previous request to plug memory may still be taking effect. This
	// goroutine makes the requests, so no new one can arrive during the save.
	boot, ceiling := r.manifest.Machine.BootMiB, r.manifest.Machine.MemoryMiB
	pluggedMax := max(plugged, r.t.plugged)
	if plugged < 0 || pluggedMax > ceiling-boot {
		return nil, fmt.Errorf("the VMM has %d MiB plugged with %d MiB requested, outside its memory configuration", plugged, r.t.plugged)
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return s.checkpoints.Reserve(r.folder, r.m.booted.UID, uint64(vm.SnapshotMemoryMiB(boot, ceiling, pluggedMax))<<20)
}

// save writes the VM to the volume, whole and signed, its VMM paused from
// there on.
func (r *rester) save(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	g := r.t.vm
	deadline := time.Now().Add(quietWait)
	for _, c := range r.streams {
		if err := c.Hold(deadline); err != nil {
			return err
		}
	}
	rest, err := g.Rest(time.Until(deadline))
	if err != nil {
		return err
	}
	defer rest.Close()
	r.asked = true
	if _, err := rest.Ask(vm.RestAsk{Ask: vm.AskHold, ID: r.rest}, deadline); err != nil {
		return err
	}
	r.held = true
	for {
		a, err := rest.Ask(vm.RestAsk{Ask: vm.AskStreams, ID: r.rest}, deadline)
		if err != nil {
			return err
		}
		why := r.agrees(a.Streams)
		if why == nil {
			break
		}
		if !time.Now().Before(deadline) {
			return why
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		time.Sleep(agreeAgain)
	}
	if err := r.shut(); err != nil {
		return err
	}
	for _, c := range r.streams {
		c.Stand()
	}
	if _, err := rest.Ask(vm.RestAsk{Ask: vm.AskStand, ID: r.rest}, time.Now().Add(quietWait)); err != nil {
		return err
	}
	r.stood = true
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := r.takeOver(); err != nil {
		return err
	}
	r.paused = true
	if err := g.Pause(ctx); err != nil {
		return err
	}
	// Once begun it is waited for: a VMM that writes does nothing else, nor
	// goes on before it has.
	r.written = true
	writing, done := context.WithTimeout(context.Background(), writeWait)
	defer done()
	if err := g.Snapshot(writing); err != nil {
		return err
	}
	return r.publish(ctx)
}

// takeOver has the VM's end wait until handBack while a checkpoint is being
// written or loaded. Its disk is already synced and frozen in either case.
func (r *rester) takeOver() error {
	s, m := r.s, r.m
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.endBegan(m) {
		return errEndBegan
	}
	r.handed = make(chan struct{})
	m.handing = r.handed
	return nil
}

var errEndBegan = errors.New("its end has begun")

// endBegan is whether m's end has, whatever began it; s.mu is held.
func (s *server) endBegan(m *machine) bool { return m.ending || m.lost || s.removing(m.athanor) }

// goesOn answers errEndBegan where m's end has begun, for what is about to let
// something of it go on.
func (s *server) goesOn(m *machine) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.endBegan(m) {
		return errEndBegan
	}
	return nil
}

// isEnding is whether m's end was asked of it, or its VMM's kill, by what sees
// to that end.
func (s *server) isEnding(m *machine) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return m.ending
}

// handBack lets the VM's end go on where it waited; s.mu is held.
func (r *rester) handBack() {
	if r.handed != nil {
		r.m.handing = nil
		close(r.handed)
		r.handed = nil
	}
}

// agrees answers nil once the guest and this side carried the same streams, and
// each read all the other wrote.
func (r *rester) agrees(guest []vm.Stream) error {
	open := 0
	for _, c := range r.streams {
		if !c.Closed() {
			open++
		}
	}
	for _, g := range guest {
		c := r.streams[g.Token]
		if c == nil {
			return errors.New("the guest carries a stream that is no session's")
		}
		if c.Closed() {
			return errors.New("the guest carries a stream that ended here")
		}
		if in, out := c.Carried(); in != g.Out || out != g.In {
			return fmt.Errorf("%d bytes are on their way out of the guest and %d into it", g.Out-in, out-g.In)
		}
		open--
	}
	if open != 0 {
		return fmt.Errorf("%d streams ended in the guest and not here", open)
	}
	return nil
}

// shut closes the VM's route, which no change of its sessions opens until it
// runs again (open).
func (r *rester) shut() error {
	s, m := r.s, r.m
	m.reachMu.Lock()
	defer m.reachMu.Unlock()
	s.mu.Lock()
	route, id, closed := m.route, m.id, m.reach == guard.ReachNone
	m.shut = true
	s.mu.Unlock()
	if route == nil {
		return errRouteLost
	}
	if closed {
		return nil
	}
	if err := s.guard.Change(id, *route, guard.ReachNone, nil); err != nil {
		return fmt.Errorf("its route is not closed: %w", err)
	}
	s.mu.Lock()
	m.reach, m.hosts = guard.ReachNone, nil
	s.mu.Unlock()
	return nil
}

// open gives the VM's route what its sessions may reach.
func (r *rester) open() error {
	s, m := r.s, r.m
	m.reachMu.Lock()
	defer m.reachMu.Unlock()
	s.mu.Lock()
	m.shut = false
	s.mu.Unlock()
	return s.routeToSessions(m)
}

// publish signs what the VMM wrote. The disk's record names the checkpoint
// before it is signed, and says that it may be resumed only after, so a keeper
// that ends in between leaves none that may be.
func (r *rester) publish(ctx context.Context) error {
	s, m := r.s, r.m
	ctx, done := context.WithTimeout(ctx, proveWait)
	defer done()
	d, err := s.changeDisk(m.athanor, func(d *home.Disk) error {
		d.Checkpoint, d.Resumable = d.Checkpoint+1, false
		return ctx.Err() // it may have waited for the record
	})
	if err != nil {
		return err
	}
	r.manifest.Sequence, r.manifest.Homes, r.manifest.Incarnation = d.Checkpoint, d.Homes, d.Incarnation
	if r.manifest, err = s.checkpoints.Publish(ctx, r.manifest, r.folder, m.booted.Disk, m.booted.UID); err != nil {
		return err
	}
	_, err = s.changeDisk(m.athanor, func(d *home.Disk) error {
		if d.Checkpoint != r.manifest.Sequence {
			return fmt.Errorf("the disk's record names checkpoint %d", d.Checkpoint)
		}
		d.Resumable = true
		return ctx.Err()
	})
	return err
}

// end ends the VMM of the VM that was saved, and answers whether the VM sleeps
// from then on: not where work or its end came first, and not where its VMM left
// anything, which holds it as at any end (machineEnded). Where it does not, what
// was saved is still to be discarded, and the VM's end waits for that (takeOver).
func (r *rester) end() bool {
	s, m, g := r.s, r.m, r.t.vm
	s.mu.Lock()
	if s.endBegan(m) || s.ledger.Called(m.entry) {
		s.mu.Unlock()
		return false
	}
	select {
	case <-g.Done():
		// It ended before it was to, whatever ended it.
		s.mu.Unlock()
		return false
	default:
	}
	// From here it sleeps or ends, and never goes on as it was: a session
	// released is owed its release, and wakes nothing.
	m.owes = true
	s.mu.Unlock()
	r.line.close()
	g.Reap()
	how, left := g.HowEnded(), g.Left()
	if left == nil {
		s.withdrawRoute(m.routeID, &m.route)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	// A VMM that ended by itself as it was to be ended is an end that came
	// first.
	if left != nil || m.route != nil || m.ending || m.lost || how != vm.EndSaved {
		return false
	}
	kept := r.checkpointed
	ctx, cancel := context.WithCancel(context.Background())
	m.vm, m.checkpoint = &sleeper{guestVM: g, ctx: ctx, cancel: cancel}, &kept
	m.turn++
	s.admit(s.ledger.Slept(m.entry, r.bytes, now()))
	r.handBack()
	return true
}

// undo has the VM go on that was not put to sleep, from however far it came,
// unless its end has begun: nothing of it goes on then.
func (r *rester) undo() error {
	s, m, g := r.s, r.m, r.t.vm
	select {
	case <-g.Done():
		return errors.New("its VMM ended")
	default:
	}
	if r.paused {
		// A VMM still writing past its time answers once it has written.
		ctx, done := context.WithTimeout(context.Background(), writeWait)
		defer done()
		for {
			if err := s.goesOn(m); err != nil {
				return err
			}
			err := g.Go(ctx)
			if err == nil {
				break
			}
			select {
			case <-ctx.Done():
				return err
			case <-g.Done():
				return err
			case <-time.After(agreeAgain):
			}
		}
	}
	if r.written {
		return r.rejoin(g)
	}
	if r.asked {
		deadline := time.Now().Add(rejoinWait)
		rest, err := g.Rest(rejoinWait)
		if err != nil {
			return err
		}
		defer rest.Close()
		if err := s.goesOn(m); err != nil {
			return err
		}
		// One that never held its programs, or let all of them go on itself,
		// knows of no such rest. Any other that does not say they go on may
		// hold them for good.
		if _, err := rest.Ask(vm.RestAsk{Ask: vm.AskGo, ID: r.rest}, deadline); err != nil && (r.held || !errors.Is(err, vm.ErrNoRest)) {
			return err
		}
	}
	for _, c := range r.streams {
		c.GoOn()
	}
	s.mu.Lock()
	shut := m.shut
	s.mu.Unlock()
	if shut {
		return r.open()
	}
	return nil
}

// awaitWork waits until work has come to the VM asleep and all it takes to run
// is reserved for it, and answers false once it has ended. Work there is no room
// for is refused, and the VM sleeps on.
func (r *rester) awaitWork() bool {
	s, m := r.s, r.m
	s.mu.Lock()
	g := m.vm
	s.mu.Unlock()
	var waking chan bool
	for {
		s.mu.Lock()
		if waking == nil && s.ledger.Wakes(m.entry) {
			waking = make(chan bool, 1)
			m.waking = waking
			s.admit(s.ledger.Wake(m.entry, now()))
		}
		s.mu.Unlock()
		select {
		case <-g.Done():
			return false
		case <-m.tend:
		case admitted := <-waking:
			if admitted {
				return true
			}
			waking = nil
			s.mu.Lock()
			close(m.refused)
			m.refused = make(chan struct{})
			s.mu.Unlock()
		}
	}
}

// resume has another VMM go on with the VM asleep, what it takes to run
// reserved, unless its end has begun or its home is known here no more. Nothing
// of the checkpoint reaches the VMM before all of it is found to be what was
// saved and its disk's record says it is spent.
func (r *rester) resume() error {
	s, m := r.s, r.m
	known, _ := s.admits(m.athanor)
	s.stepped("wakes")
	s.mu.Lock()
	s.endIfUnknown(m, known)
	if s.endBegan(m) {
		// The end has the VM, and what it has on the volume and of its disk,
		// unless it was handed this first (watchMachine).
		s.mu.Unlock()
		return errEndBegan
	}
	old := m.vm.(*sleeper)
	is := checkpoint.Manifest{Sequence: r.manifest.Sequence, Athanor: m.athanor, Sessions: m.roster(), VM: m.vmID, GuestBoot: m.bootID, Machine: s.identity(m)}
	b := m.booted
	s.mu.Unlock()
	ctx, done := context.WithTimeout(old.ctx, proveWait)
	defer done()
	if err := s.stands(&is, r.manifest.Homes); err != nil {
		return err
	}
	if _, err := s.checkpoints.Verify(ctx, is, r.folder, b.Disk, b.UID); err != nil {
		return err
	}
	// Verification only reads. The VM's end can remove the checkpoint during
	// that read, and waits only once the VM is about to spend and load it.
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := r.takeOver(); err != nil {
		return err
	}
	defer func() {
		s.mu.Lock()
		r.handBack()
		s.mu.Unlock()
	}()
	goesOn := func() error {
		if err := ctx.Err(); err != nil {
			return err
		}
		return s.goesOn(m)
	}
	if _, err := s.changeDisk(m.athanor, func(d *home.Disk) error {
		if err := goesOn(); err != nil {
			return err
		}
		return spend(d, r.manifest.Sequence)
	}); err != nil {
		return err
	}
	if err := goesOn(); err != nil {
		return err
	}
	b.ctx, b.Resume = ctx, r.folder
	g, _, err := s.startMachine(m, b, true)
	if err != nil {
		return err
	}
	// Its VMM has all it needs of the files, and no other is given them.
	s.dropFolder(r.folder)
	forgotten := again(func() error { return s.checkpoints.Forget(m.athanor, r.manifest.Sequence) })
	s.mu.Lock()
	lost := s.endBegan(m) || m.route == nil || s.lostRoutes[m.route.Conn]
	if !lost {
		m.vm, m.checkpoint = g, nil
		m.turn++
		s.ledger.Sleeps(m.entry, m.booted.Save != "")
	}
	s.mu.Unlock()
	if forgotten != nil {
		s.undropped(m, r.manifest.Sequence, forgotten)
	}
	if lost {
		g.Kill()
		s.withdrawRoute(m.routeID, &m.route)
		s.mu.Lock()
		m.left = g.Left()
		s.mu.Unlock()
		return errors.New("its end came as it woke")
	}
	r.t.vm = g
	old.end(vm.EndSaved)
	s.stepped("woken")
	if err := s.goesOn(m); err != nil {
		return err
	}
	if err := g.Go(context.Background()); err != nil {
		return err
	}
	if err := r.rejoin(g); err != nil {
		return err
	}
	s.mu.Lock()
	s.ledger.Woke(m.entry, now())
	s.mu.Unlock()
	return nil
}

// stands completes is, what is there now, by the disk's record: the homes the
// checkpoint was made with that the disk still holds, any made since being none
// of its own.
func (s *server) stands(is *checkpoint.Manifest, homes []string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	d := s.disks[is.Athanor]
	if d == nil {
		return errors.New("its disk has no record")
	}
	is.Incarnation = d.Incarnation
	is.Homes = slices.DeleteFunc(slices.Clone(homes), func(h string) bool { return !d.Holds(h) })
	return resumable(d, is.Sequence)
}

// resumable answers nil where d says that its checkpoint of sequence was not
// yet resumed.
func resumable(d *home.Disk, sequence uint64) error {
	switch {
	case d.Checkpoint != sequence:
		return fmt.Errorf("the disk's last checkpoint is %d, and this one is %d", d.Checkpoint, sequence)
	case !d.Resumable:
		return fmt.Errorf("checkpoint %d is spent", sequence)
	}
	return nil
}

// spend has d say that its checkpoint of sequence is spent, or answers that it
// is already.
func spend(d *home.Disk, sequence uint64) error {
	if err := resumable(d, sequence); err != nil {
		return err
	}
	d.Resumable = false
	return nil
}

// rejoin gives the guest in g, whose processors run and whose programs do not,
// what a machine that was saved is to have before they do: its generator seeded
// anew, its clock and its card, every connection it had, what it may reach and
// what it may hold. Then its programs go on.
func (r *rester) rejoin(g guestVM) error {
	s, m := r.s, r.m
	deadline := time.Now().Add(rejoinWait)
	rest, err := g.Rest(time.Until(deadline))
	if err != nil {
		return err
	}
	defer rest.Close()
	s.mu.Lock()
	network, bootID, holds := m.network, m.bootID, guestMiB(m.entry.Room())
	s.mu.Unlock()
	if err := rest.Seed(r.rest, network, time.Now(), deadline); err != nil {
		return err
	}
	control, err := g.ConnectWithin(time.Until(deadline))
	if err != nil {
		return fmt.Errorf("its control connection: %w", err)
	}
	if control.Hello.BootID != bootID {
		_ = control.Close()
		return errors.New("its guest answered from another boot")
	}
	if !r.link.ctl.Again(control) {
		_ = control.Close()
		return errors.New("its control connection ended meanwhile")
	}
	var over []string
	for token, c := range r.streams {
		if token == "" {
			continue
		}
		if c.Closed() {
			over = append(over, token)
			continue
		}
		conn, err := g.Dial(vm.AttachPort, time.Until(deadline))
		if err == nil {
			err = frame.Write(conn, frame.StreamAttach, []byte(token))
		}
		if err != nil {
			return fmt.Errorf("a session's streams: %w", err)
		}
		if !c.Again(conn) {
			_ = conn.Close()
			over = append(over, token)
		}
	}
	r.line.close()
	if r.line, err = s.followMemory(m, g, time.Until(deadline)); err != nil {
		return fmt.Errorf("its memory's connection: %w", err)
	}
	if err := r.line.say(holds); err != nil {
		return fmt.Errorf("its memory's connection: %w", err)
	}
	if err := r.open(); err != nil {
		return err
	}
	if _, err := rest.Ask(vm.RestAsk{Ask: vm.AskTell, ID: r.rest, Over: over}, deadline); err != nil {
		return err
	}
	r.link.ctl.Conn().GoOn()
	if err := r.release(rest, deadline); err != nil {
		return err
	}
	if err := s.goesOn(m); err != nil {
		return err
	}
	if _, err := rest.Ask(vm.RestAsk{Ask: vm.AskGo, ID: r.rest, Again: true}, deadline); err != nil {
		return err
	}
	for _, c := range r.streams {
		c.GoOn()
	}
	return nil
}

// release has the guest end every session released while the VM slept or since,
// and waits until it has released each: its programs, held still, are gone, every
// one of its group, before any other goes on. Once none is left a release is the
// guest's as at any time (releaseGuest).
func (r *rester) release(rest *vm.Rest, deadline time.Time) error {
	s, m, l := r.s, r.m, r.link
	for {
		s.mu.Lock()
		owed := m.owed
		m.owed = nil
		m.owes = m.owes && len(owed) > 0
		s.mu.Unlock()
		if len(owed) == 0 {
			return nil
		}
		// What the guest still holds for its streams goes nowhere, and holds
		// its relay's end up no more.
		over := make([]string, 0, len(owed))
		for _, sp := range owed {
			over = append(over, sp.token)
		}
		if _, err := rest.Ask(vm.RestAsk{Ask: vm.AskTell, ID: r.rest, Over: over}, deadline); err != nil {
			return err
		}
		var at int64
		for _, sp := range owed {
			if err := l.send(protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: sp.guest, GraceMs: &at}); err != nil {
				return fmt.Errorf("a session's release: %w", err)
			}
		}
		for _, sp := range owed {
			if err := l.awaitReleased(sp.guest, deadline); err != nil {
				return fmt.Errorf("session %s, released while it slept: %w", sp.id, err)
			}
		}
	}
}

// awaitReleased waits by deadline until the guest has said that it released its
// spawn, its group empty and gone, now or before. Its exit says less: its leader
// is gone, and what it started may not be.
func (l *guestLink) awaitReleased(spawn string, deadline time.Time) error {
	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()
	for {
		l.mu.Lock()
		_, there := l.spawns[spawn]
		left := l.left
		l.mu.Unlock()
		if !there {
			return nil
		}
		select {
		case <-left:
		case <-l.ended:
			return errors.New("the control connection ended before its guest released it")
		case <-timer.C:
			return errors.New("its guest did not release it in time")
		}
	}
}

// endUnused ends m where it sleeps and every session of it was released, before
// its VMM was gone or since: there is nothing in it to come back to.
func (s *server) endUnused(m *machine) {
	s.mu.Lock()
	unused := m.checkpoint != nil && m.handing == nil && len(m.sessions) == 0
	s.mu.Unlock()
	if unused {
		s.endMachine(m, "every session of it was released while it slept")
	}
}

// releaseGuest has sp's guest release it, by req, and answers true where its VM
// sleeps, is on its way to, or is about to go on: sp has ended then, none of its programs running,
// and is released in the guest before any program there goes on.
func (s *server) releaseGuest(l *guestLink, sp *spawn, req protocol.Request) bool {
	m := sp.machine
	for {
		s.mu.Lock()
		if m.owes {
			m.owed = append(m.owed, sp)
			stream := sp.stream
			s.mu.Unlock()
			if stream != nil {
				_ = stream.Close()
			}
			s.log.Info("spawn %s: ended while its person's VM sleeps, which it is released in as that wakes", sp.id)
			// Its exit goes before its release, which follows at once.
			killed := unix.SignalName(unix.SIGKILL)
			s.guestExit(sp, nil, &killed, nil, true)
			sp.gone(nil, false)
			return true
		}
		// Not yet past going on as it was, it does.
		s.ledger.Stir(m.entry, now())
		s.mu.Unlock()
		err := l.offer(req)
		if err == nil {
			return false
		}
		if !errors.Is(err, vm.ErrHeld) {
			s.loseMachine(m, fmt.Sprintf("spawn %s's release could not be sent: %v", sp.id, err))
			return false
		}
		m.wake()
		select {
		case <-m.gone:
			return false
		case <-time.After(heldAgain):
		}
	}
}

// incarnate holds the image at path, athanor's disk of uid, to be the one its
// record says it is, and answers whether a VM of it may be saved: one whose
// record says nothing has it say so now. No checkpoint an earlier VM of it left
// is resumed from here: what runs next changes the disk.
func (s *server) incarnate(athanor, path string, uid int) (bool, error) {
	is, err := home.ImageIncarnation(path, uid)
	s.mu.Lock()
	d := s.disks[athanor]
	recorded := d != nil && d.Incarnation != ""
	settled := d != nil && err == nil && d.Incarnation == is && !d.Resumable
	s.mu.Unlock()
	switch {
	case d == nil:
		return false, errors.New("its disk has no record")
	case err != nil && recorded:
		return false, err
	case err != nil:
		s.log.Warn("the VM of a person's disk of uid %d is never put to sleep: %v", uid, err)
		return false, nil
	case settled:
		return true, nil
	}
	_, err = s.changeDisk(athanor, func(d *home.Disk) error {
		if d.Incarnation != "" && d.Incarnation != is {
			return fmt.Errorf("the disk image at its path is not the person's: it is %s, and their record names %s", is, d.Incarnation)
		}
		d.Incarnation, d.Resumable = is, false
		return nil
	})
	return err == nil, err
}

// changeDisk changes athanor's disk's record, under its lock, and answers it as
// it is then; one being removed is its removal's.
func (s *server) changeDisk(athanor string, change func(d *home.Disk) error) (home.Disk, error) {
	defer s.lockDisk(athanor)()
	s.mu.Lock()
	recorded := s.disks[athanor]
	if recorded == nil || recorded.Removing {
		s.mu.Unlock()
		return home.Disk{}, errors.New("the person's disk is being removed")
	}
	d := *recorded
	s.mu.Unlock()
	if err := change(&d); err != nil {
		return d, err
	}
	return d, s.putDisk(d)
}

// discard removes what was written of a VM that was not put to sleep after all.
func (r *rester) discard() {
	s, m := r.s, r.m
	if sequence := r.manifest.Sequence; sequence > 0 {
		if err := s.dropManifest(m.athanor, sequence); err != nil {
			s.undropped(m, sequence, err)
		}
	}
	if r.written {
		if err := again(func() error { return s.checkpoints.Empty(r.folder, m.booted.UID) }); err != nil {
			s.log.Warn("the files of a checkpoint that is not to be resumed are not removed: %v", err)
		}
	}
}

// undropped has m, whose checkpoint of sequence is not removed for err, remove it
// at its end (dropCheckpoint), and have no other before.
func (s *server) undropped(m *machine, sequence uint64, err error) {
	s.log.Error("a checkpoint that is not to be resumed stays until its VM ends, which is put to sleep no more: %v", err)
	s.mu.Lock()
	defer s.mu.Unlock()
	m.undropped = sequence
	s.ledger.Sleeps(m.entry, false)
}

// dropCheckpoint removes what the ended m has on the volume: its checkpoint,
// where it slept or one could not be removed before, and the folder its VMM had
// for one. An error is a checkpoint that may be resumed still, or is still
// signed: no VM of its person is to follow m while it is.
func (s *server) dropCheckpoint(m *machine) error {
	if s.checkpoints == nil {
		return nil
	}
	s.mu.Lock()
	kept, folder, sequence := m.checkpoint, m.booted.Save, m.undropped
	s.mu.Unlock()
	if kept != nil {
		sequence = kept.manifest.Sequence
		if kept.folder != folder {
			s.dropFolder(kept.folder)
		}
	}
	var err error
	if sequence > 0 {
		err = s.dropManifest(m.athanor, sequence)
	}
	s.dropFolder(folder)
	s.mu.Lock()
	m.checkpoint, m.owed = nil, nil
	s.mu.Unlock()
	return err
}

// tries are how often what removes a checkpoint is tried, and againAfter how
// long after the first it is again, twice as long after each: a write that fails
// once is no reason to keep what it was to remove.
const (
	tries      = 5
	againAfter = 20 * time.Millisecond
)

// again tries do until it answers nil, tries times, and answers its last error.
func again(do func() error) (err error) {
	for n := range tries {
		if err = do(); err == nil {
			return nil
		}
		if n < tries-1 {
			time.Sleep(againAfter << n)
		}
	}
	return err
}

// dropManifest has athanor's checkpoint of sequence never be resumed, or answers
// why it may be still. The record of a disk being removed says so already
// (markRemoving).
func (s *server) dropManifest(athanor string, sequence uint64) error {
	recorded := again(func() error {
		s.mu.Lock()
		d := s.disks[athanor]
		// A record that did not read back after a failed write (putDisk) may say
		// otherwise than the index.
		spent := d == nil || d.Removing || d.Checkpoint != sequence || !d.Resumable && !s.keptWithheld[d.UID]
		s.mu.Unlock()
		if spent {
			return nil
		}
		_, err := s.changeDisk(athanor, func(d *home.Disk) error {
			if d.Checkpoint == sequence {
				d.Resumable = false
			}
			return nil
		})
		return err
	})
	return errors.Join(recorded, again(func() error { return s.checkpoints.Forget(athanor, sequence) }))
}

// dropFolder removes a VMM's folder on the volume, where it had one.
func (s *server) dropFolder(folder string) {
	if folder == "" {
		return
	}
	if err := again(func() error { return s.checkpoints.Remove(folder) }); err != nil {
		s.log.Warn("a VM's folder on the checkpoint volume is not removed: %v", err)
	}
}
