// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"os"
	"reflect"
	"runtime"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/packview"
	"github.com/cyfr/locus/keeper/internal/proc"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// A person's machine. Where the keeper gives the VM wall (wall),
// every disk is an image and every session of a person runs in a VM of
// their own, a scratch one too, which boots at their first session the
// keeper admits: the person's disk is its one writable drive, the guard's machine route its
// one card, and the guest's keeper, under the guest's own guard, makes each
// session's space and route inside it as this keeper makes a space on the
// host. This keeper is the guest's keeper's one client: over the VM's
// control connection it places each session, makes its home, puts its
// packs and spawns it, by the keeper protocol's own lines, and joins its
// standard streams to the role's attach socket through the VM's attach
// port. The host binds the VM's traffic to the person: the guard allows the
// VM what the person's live sessions together may reach, changed at each
// admission and each release, and never trusts the guest to tell one
// session from another. The host is charged once for the VM, by its
// reading (admission.NewMachine). One left alone may sleep, its VMM ended and
// its sessions still in it (machine_sleep_linux.go).
//
// Every loss has its path, and the VM's place is released on one
// condition: the VMM's group is empty, its route withdrawn on the guard's
// word, and its device's lock free.
//   - The guard's connection ends (guardLost): the VMM is killed, and every
//     session in it ends as the VM's end.
//   - A change the guard refuses while the old reach stands refuses the
//     session that needed it; one that leaves the route withdrawn, or a
//     narrowing still refused past narrowWait, ends the VM.
//   - The VMM ends, the guest's first process with it: every session in it
//     ends with SIGKILL, said as the machine's memory where the VMM's group's
//     own counters say so.
//   - The control connection ends, the guest's relay with it: the guest's
//     keeper ends the relay's sessions, and here each ends with SIGKILL; the
//     VM stays, and its next session connects again.
//   - A guest that does not answer within its bound, or answers from
//     another boot: the VM is in no known state, and ends.
//   - The keeper stops or ends: once its sessions are retired each VM is
//     asked to end, its guest writing the person's disk first
//     (endMachines). A keeper killed, its container with it, asks nothing:
//     its VMMs end with it, losing what their guests had not written, and
//     its successor ends any it left in their groups before it admits
//     anything (cgroup.Tree.Role).

// guestWait bounds one answer of the guest's keeper: a place's past its
// own wait for room (admission.RoomWait), every other's alone. A variable
// its tests shorten.
var guestWait = 30 * time.Second

const (
	// attachDrain bounds the wait of a session's release for the last
	// bytes of its standard streams once its guest has released it.
	attachDrain = 5 * time.Second
	// narrowWait bounds how long a person's VM's route may allow more than
	// their live sessions together, a narrowing the guard refuses while
	// the old reach stands and which each sweep asks again: past it, the
	// VM ends as at the guard's loss.
	narrowWait = 30 * time.Second
	// machineBootWait bounds a session's wait for its person's VM's boot
	// to end: the device's making within its own bound (vm.MakeWait), the
	// VMM's stage and its relay's Hello (vm.ReadyWait).
	machineBootWait = vm.MakeWait + time.Minute
)

// vmEndWait bounds the wait of a control connection's end for its VMM's,
// so a session lost with its VM is said lost for the VM's memory where its
// counters say so: a variable its tests shorten.
var vmEndWait = 2 * time.Second

// guestVM is a person's VM as the keeper drives it: a *vm.Machine in
// production (startVM), a stand-in in tests.
type guestVM interface {
	ConnectWithin(left time.Duration) (*vm.Control, error)
	Dial(port uint32, within time.Duration) (net.Conn, error)
	// End asks the guest's first process to end the VM, and kills the VMM
	// past within (vm.Machine.End).
	End(within time.Duration) vm.Ended
	Kill()
	Done() <-chan struct{}
	HowEnded() vm.Ended
	KilledFor() (cgroup.Cause, error)
	// Status is how the VMM ended, and Left what its end could not clear,
	// its uid's processes, its folder or its group, once Done has closed.
	Status() (unix.WaitStatus, error)
	Left() error
	// Group is the VMM's group while it runs, which the guard's loss kills;
	// Used is its reading, the host's one charge for the VM.
	Group() *cgroup.Group
	Used() (cgroup.Use, error)
	PID() int
	// Plug and Plugged ask and read what memory it has beside its boot's
	// (vm.Machine.Plug).
	Plug(ctx context.Context, mib int) error
	Plugged(ctx context.Context) (int, error)
	// Inflate and Balloon ask and read what of its memory its balloon holds
	// (vm.Machine.Inflate).
	Inflate(ctx context.Context, mib int) error
	Balloon(ctx context.Context) (vm.Balloon, error)
	// Pause and Go stop and start the guest where it is, Snapshot writes the
	// paused one into its folder (vmBoot.Save), and Reap ends the VMM of one
	// that was written (vm.Machine).
	Pause(ctx context.Context) error
	Go(ctx context.Context) error
	Snapshot(ctx context.Context) error
	Reap()
	// Rest is a connection to what puts the guest's programs to rest.
	Rest(within time.Duration) (*vm.Rest, error)
}

// vmBoot is what a person's VM is started with (startVM).
type vmBoot struct {
	ctx            context.Context
	Disk, KeptRoot string
	UID            int
	MemoryMiB      int
	BootMiB        int
	VCPUs          int
	Groups         *cgroup.Manager
	// Save is the folder its VMM may write a checkpoint into, and Resume the
	// one it is resumed from in place of a boot, "" for none (vm.Config).
	Save, Resume     string
	SaveAt, ResumeAt string
	// Route makes the VM's route, as the VMM's uid's, from its space's
	// four descriptors (vm.Config.Route).
	Route func(uid int, netns, udp, tcp, nl *os.File) (vm.Network, error)
	// Start is the keeper's own (startTool): the device's maker, the VMM's
	// stage and its uid's retirement are its children, which its reaper
	// reaps.
	Start proc.Start
}

// machineOf is the production *vm.Machine as a guestVM.
type machineOf struct{ *vm.Machine }

// Used reads the VMM's group, by the reader's seam.
func (m machineOf) Used() (cgroup.Use, error) { return readUse(m.Group()) }

// startVM starts a person's VM (vm.Start), with the image's programs'
// device, which it holds from here to its end.
func startVM(b vmBoot) (guestVM, error) {
	device, _, err := vm.Programs(io.Discard, b.Start).Device()
	if err != nil {
		return nil, err
	}
	m, err := vm.Start(b.ctx, vm.Config{Device: device, VCPUs: b.VCPUs, MemoryMiB: b.MemoryMiB, BootMiB: b.BootMiB, Groups: b.Groups,
		Disk: b.Disk, KeptRoot: b.KeptRoot, UID: b.UID, Route: b.Route, Start: b.Start, Save: b.Save, SaveAt: b.SaveAt, Resume: b.Resume, ResumeAt: b.ResumeAt})
	if err != nil {
		return nil, err
	}
	return machineOf{m}, nil
}

// machineRef is a VM's own place's Ref in the ledger.
type machineRef struct{ m *machine }

// machine is one person's VM, from the first place of theirs on a keeper
// that gives the wall to its release. s.mu guards every field but those
// its own locks guard.
type machine struct {
	athanor string
	// known is what its athanor's home was known by here as it was made
	// (machineFor), the zero Key where the keeper runs for no home.
	known macenvelope.Key
	// id names its route at the guard, its spawn id there: each boot's own.
	id string
	// entry is its own place in the ledger (admission.NewMachine), admitted
	// with the first of its sessions' places to be.
	entry *admission.Entry
	// places counts the session places that name it, admitted or waiting,
	// and the folder operations that hold it (holdMachine): a VM never
	// booted goes with the last of them, and one that holds any is not idle.
	places int
	// alone is set while it waits for room placed alone, for a folder's
	// operation: its admission or refusal is sent there (admit).
	alone chan bool
	// prev is the VM of the person this one follows while that one ends:
	// this one boots only once it is released.
	prev *machine
	// bootMu holds one boot at a time; booted closes once vm is set, or
	// bootErr says why none is.
	bootMu sync.Mutex
	vm     guestVM
	// turn counts what vm was: another at each sleep and each waking.
	turn    int
	bootID  string
	booting bool
	// booted is what its VMM was last started with, and network its card's
	// address there.
	booted  vmBoot
	network vm.Network
	// route is its route at the guard, held until withdrawn, routeID the id
	// it was admitted under, which its withdrawal names, a later boot's id
	// aside; reach and hosts are what it allows now, the union of its live
	// sessions'.
	route   *guard.Route
	routeID string
	reach   string
	hosts   []guard.Host
	// reachMu orders the changes of its route.
	reachMu sync.Mutex
	// shut says that its route, where it has one, is held closed while it is
	// saved and asleep, whatever its sessions may reach.
	shut bool
	// narrowing is since when a narrowing of its route has been refused,
	// zero for none: while it stands no session joins.
	narrowing time.Time
	// link is its control connection standing, nil for none.
	link *guestLink
	// linkMu holds one connection's making at a time.
	linkMu sync.Mutex
	// sessions are the spawns in it, by spawn id, from their start to their
	// release.
	sessions map[string]*spawn
	// ceiling is the most memory it may ever have, in MiB, as the setting
	// was when it was made (machineCeiling); a change is its next VM's.
	ceiling int
	// settled counts what the ledger settled of its asks for memory, and
	// tend wakes what answers them (tendMemory).
	settled int
	tend    chan struct{}
	// whole is nil while it has all the memory it is to have. From the step
	// that finds it quiet, and before anything is taken from it, it is what
	// closes once it has it all again (awaitWhole). drained is that nothing
	// more was there to take when it was last looked at.
	whole   chan struct{}
	drained bool
	// checkpoint is its checkpoint while it sleeps, nil for a VM that runs,
	// whose vm is a sleeper then; owed are the sessions released meanwhile,
	// which end in the guest as it wakes.
	checkpoint *checkpointed
	owed       []*spawn
	// owes says that a session released is owed so: from when its VMM is ended
	// for its sleep, while it sleeps, and as it wakes until its programs are
	// about to go on.
	owes bool
	// vmID is which VM it is, drawn as it boots and its own for as long as it
	// lives, asleep too: another of the same disk has another (attests).
	vmID string
	// undropped is the sequence of a checkpoint of it that could not be removed
	// when it was to be, 0 for none: its end tries again.
	undropped uint64
	// handing stands while it is written to be put to sleep and its VMM ended for
	// that, or another is started for its waking: until it closes no end of vm is
	// the machine's.
	// waking is told whether it is let have what it takes to run, and refused
	// closes where it is not: what waited for it (awaitWhole) goes unserved.
	handing chan struct{}
	waking  chan bool
	refused chan struct{}
	// reading says a read of its VMM's group is out.
	reading atomic.Bool
	// ending says its end has begun: no session joins it; done closes at
	// its release, and gone once its VM has ended for good. cleared says that
	// its end went as far as removing what it has on the checkpoint volume,
	// before which nothing releases it. lost says that it
	// was told to end (loseMachine), whichever VMM runs it: it is given no new
	// place (machineFor). asked is why the
	// keeper asked its guest to end it
	// (endMachine, endMachines), empty for any other end. left is what its
	// VMM's end could not clear, or why a checkpoint of it is not removed,
	// which holds its release. cut is that the keeper killed it as the guard's
	// connection ended.
	ending  bool
	cleared bool
	lost    bool
	cut     bool
	asked   string
	left    error
	gone    chan struct{}
	done    chan struct{}
}

// machineFor is the VM a session place of athanor's names, made for it
// under the ceiling most (machineCeiling) where the person has none
// standing, or only one that ends or was told to: that one's release is waited
// for before the new one boots (bootMachine). known is what athanor's home is known by now
// (admits): a VM that was made for it as it is known no more ends, and is given
// to nobody (endUnknownMachine). s.mu is held.
func (s *server) machineFor(r *role, athanor string, most *uint64, known macenvelope.Key) *machine {
	if s.vms == nil {
		s.vms = map[string]*machine{}
	}
	prev := s.vms[athanor]
	if prev != nil {
		s.endIfUnknown(prev, known)
		if !prev.ending && !prev.lost {
			return prev
		}
	}
	if prev != nil && prev.vm == nil && !prev.booting {
		// Never booted, it holds nothing the next is to wait for.
		prev = prev.prev
	}
	m := &machine{athanor: athanor, id: randomHex(16), sessions: map[string]*spawn{}, reach: guard.ReachNone,
		done: make(chan struct{}), gone: make(chan struct{}), refused: make(chan struct{}),
		prev: prev, known: known, ceiling: s.machineCeiling(most), tend: make(chan struct{}, 1)}
	m.entry = admission.NewMachine(r.spec.Name, athanor, machineRef{m: m})
	s.vms[athanor] = m
	return m
}

// unplaced is a session place of m's that went, with s.mu held: a VM no
// place names any more and never booted goes with it.
func (s *server) unplaced(m *machine) {
	m.places--
	s.forgetUnbooted(m)
}

// forgetUnbooted lets m go, with s.mu held, where no place names it and no
// VM of it runs or boots: its place leaves the ledger and the person's map,
// so nothing of it is charged or found again. A boot that ends with its
// places gone lets it go so (bootMachine). The VM m followed, where its
// end has not yet released it, is the person's entry again: the keeper's
// end finds it (endMachines), the person's next VM waits for its release
// (machineFor), and their disk is not retired under it (settleDisk).
func (s *server) forgetUnbooted(m *machine) {
	if m.places > 0 || m.vm != nil || m.booting {
		return
	}
	if s.vms[m.athanor] == m {
		delete(s.vms, m.athanor)
		if p := m.prev; p != nil {
			select {
			case <-p.done:
			default:
				s.vms[m.athanor] = p
			}
		}
	}
	if m.entry.Admitted() {
		s.admit(s.ledger.Drop(m.entry, now()))
	}
	select {
	case <-m.done:
	default:
		close(m.done)
	}
	go s.settleDisk(m.athanor)
}

// bootFor boots m (bootMachine) for what c asked for. It answers as c's end
// begins, however long the boot still takes: that goes on for whoever else
// waits for it, and a VM that no place names by then is not booted, or rests.
func (s *server) bootFor(c *client, m *machine, at keptAt, what string) string {
	booted := make(chan string, 1)
	go func() { booted <- s.bootMachine(m, at, c.role, what) }()
	select {
	case code := <-booted:
		return code
	case <-c.gone:
		return protocol.CodeUnavailable
	}
}

// bootMachine boots m unless it runs, within machineBootWait, for what
// needs it (a session, or a folder's reset or retirement, which its log
// line names), and answers the code that is refused with: the device not
// made, the VMM not started, its route not made or its relay unheard
// (CodeUnavailable, or CodeGuardUnavailable for the route). Only a VM a
// place names is booted, a folder operation's hold among them
// (holdMachine): one whose places went, while its boot was asked or waited
// for the last VM's release, is not, and one whose places went as it
// booted and failed is let go (forgetUnbooted).
func (s *server) bootMachine(m *machine, at keptAt, r *role, what string) string {
	m.bootMu.Lock()
	defer m.bootMu.Unlock()
	// named says a place of the person's names m now; s.mu is held.
	named := func() bool { return s.vms[m.athanor] == m && m.places > 0 }
	s.mu.Lock()
	running, ending := m.vm != nil, m.ending
	unplaced := !named()
	// No VM of a person whose disk is being removed boots. One that began
	// booting before the mark is counted standing by the removal (booting),
	// which cannot kill a VM not yet set: it reads the mark again where its
	// VM is set below, and ends that VM itself (removeDisk).
	removed := !running && s.removing(m.athanor)
	if !running && !ending && !unplaced && !removed {
		m.booting = true
	}
	prev := m.prev
	s.mu.Unlock()
	switch {
	case ending:
		return protocol.CodeUnavailable
	case running:
		return ""
	case removed:
		s.log.Warn("the VM of a person's disk of uid %d is not booted: the disk is being removed", at.uid)
		return protocol.CodeUnavailable
	case unplaced:
		s.log.Warn("the VM of a person's disk of uid %d is not booted: no place of theirs names it now", at.uid)
		return protocol.CodeUnavailable
	}
	defer func() {
		s.mu.Lock()
		m.booting = false
		s.forgetUnbooted(m)
		s.mu.Unlock()
	}()
	if prev != nil {
		select {
		case <-prev.done:
		case <-time.After(machineBootWait):
			s.log.Warn("the VM of a person's disk of uid %d did not boot: their last VM was not yet released", at.uid)
			return protocol.CodeUnavailable
		}
	}
	s.mu.Lock()
	unplaced, removed = !named(), s.removing(m.athanor)
	s.mu.Unlock()
	switch {
	case removed:
		s.log.Warn("the VM of a person's disk of uid %d is not booted: the disk is being removed", at.uid)
		return protocol.CodeUnavailable
	case unplaced:
		s.log.Warn("the VM of a person's disk of uid %d is not booted: no place of theirs names it now", at.uid)
		return protocol.CodeUnavailable
	}
	// The image is given its VM only as its uid's alone: the stage's bind
	// of a file follows a link at its source.
	image := s.cfg.Kept.ImagePath(at.athanor)
	if err := home.CheckImage(image, at.uid); err != nil {
		s.log.Error("the VM of a person's disk of uid %d is not started: %v", at.uid, err)
		return protocol.CodeUnavailable
	}
	known, err := s.incarnate(at.athanor, image, at.uid)
	if err != nil {
		s.log.Error("the VM of a person's disk of uid %d is not started: %v", at.uid, err)
		return protocol.CodeUnavailable
	}
	g, code, err := s.startMachine(m, vmBoot{ctx: context.Background(), Disk: image, KeptRoot: s.keptRoot(), UID: at.uid, MemoryMiB: m.ceiling, BootMiB: vm.BootMiB(m.ceiling),
		VCPUs: s.machineVCPUs(r), Groups: r.groups.Machines(), Start: s.startTool}, known)
	if err != nil {
		s.log.Error("the VM of a person's disk of uid %d did not start: %v", at.uid, err)
		return code
	}
	// The guard's loss kills the VMs it finds routed over its connection
	// (machineRoutes), and m.vm is set under the same lock: one that came
	// after the route's look and before this is seen here.
	// The mark is read again here, in the step that sets the VM, under the
	// lock the removal looks under: a VM set before the mark is the
	// removal's to kill, and one set after it is killed here, its release
	// finishing the removal (settleDisk).
	s.mu.Lock()
	m.vm, m.vmID = g, randomHex(16)
	s.ledger.Spawned(m.entry, now())
	s.ledger.Sleeps(m.entry, m.booted.Save != "")
	lost := m.route == nil || s.lostRoutes[m.route.Conn]
	removed, ending = s.removing(m.athanor), m.ending
	s.mu.Unlock()
	go s.watchMachine(m)
	go s.tendMemory(m)
	if removed {
		s.loseMachine(m, "its person's disk is being removed")
		return protocol.CodeUnavailable
	}
	if ending {
		s.loseMachine(m, unknownHome)
		return protocol.CodeUnavailable
	}
	if lost {
		s.loseMachine(m, "the guard's connection its route was made over ended as it booted")
		return protocol.CodeGuardUnavailable
	}
	if _, code := s.machineLink(m); code != "" {
		return code
	}
	s.log.Info("the VM of a person's disk of uid %d booted for %s, its VMM pid %d", at.uid, what, g.PID())
	return ""
}

// startMachine starts m's VMM with b, its route the guard's, which allows
// nothing yet, and, where may says that it may be saved and there is somewhere
// to, with a folder of its own for that. It answers the code a start that
// failed is refused with: what it had made is let go again.
func (s *server) startMachine(m *machine, b vmBoot, may bool) (guestVM, string, error) {
	boot := s.bootVM
	if boot == nil {
		boot = startVM
	}
	if may && s.checkpoints != nil {
		var err error
		b.SaveAt = ""
		if b.Save, err = s.checkpoints.Folder(b.UID); err == nil {
			b.SaveAt, err = s.checkpoints.At(b.Save)
		}
		if err != nil {
			s.log.Warn("a person's VM will not be put to sleep: %v", err)
			s.dropFolder(b.Save)
			b.Save, b.SaveAt = "", ""
		}
	}
	if b.Resume != "" {
		var err error
		if b.ResumeAt, err = s.checkpoints.At(b.Resume); err != nil {
			s.dropFolder(b.Save)
			return nil, protocol.CodeUnavailable, err
		}
	}
	// Each boot's route has an id of its own at the guard, so a clear still
	// owed for an earlier boot's route is asked for that route alone, never
	// for this one (retryClears).
	s.mu.Lock()
	m.id = randomHex(16)
	s.mu.Unlock()
	code := protocol.CodeUnavailable
	b.Route = func(uid int, netns, udp, tcp, nl *os.File) (vm.Network, error) {
		mr, err := s.guard.AdmitMachine(m.id, m.athanor, uid, guard.ReachNone, nil, netns, udp, tcp, nl)
		if err != nil {
			code = protocol.CodeGuardUnavailable
			return vm.Network{}, err
		}
		// Admitted, the route is the VM's to withdraw, whatever follows;
		// it counts only while its connection is the live one, decided
		// under s.mu, which the guard's loss takes too.
		s.mu.Lock()
		defer s.mu.Unlock()
		route := mr.Route
		m.route, m.routeID, m.reach, m.hosts = &route, m.id, guard.ReachNone, nil
		m.network = vm.Network{Inner: mr.Inner, Gateway: mr.Gateway}
		if s.lostRoutes[mr.Conn] || !s.guard.Live(mr.Route) {
			code = protocol.CodeGuardUnavailable
			return vm.Network{}, errors.New("the guard's connection ended as the VM's route was admitted")
		}
		return m.network, nil
	}
	g, err := boot(b)
	if err != nil {
		// A start that failed after its route was made holds it here: it
		// is withdrawn now, as at the VM's end.
		s.withdrawRoute(m.routeID, &m.route)
		s.dropFolder(b.Save)
		return nil, code, err
	}
	b.ctx, b.Resume, b.ResumeAt = nil, "", ""
	s.mu.Lock()
	m.booted = b
	s.mu.Unlock()
	return g, "", nil
}

// machineVCPUs is a person's VM's processors: as many as its role's work
// is given, or as the machine has where that is unbounded, as a person's
// sessions on the host may together use; at least a session's, at most
// maxVCPUs.
func (s *server) machineVCPUs(r *role) int {
	n := runtime.NumCPU()
	if r.workCPU > 0 {
		n = int((r.workCPU + cgroup.CPUPeriod - 1) / cgroup.CPUPeriod)
	}
	return min(max(n, int(admission.Processors[admission.Session])), maxVCPUs)
}

// maxVCPUs is the most processors one VM is given: Firecracker's own bound.
const maxVCPUs = 32

// machineLink is m's control connection, made where none stands: within
// vm.ReadyWait, its Hello from the boot m first heard, or m is lost.
func (s *server) machineLink(m *machine) (*guestLink, string) {
	m.linkMu.Lock()
	defer m.linkMu.Unlock()
	s.mu.Lock()
	l, g, bootID, ending := m.link, m.vm, m.bootID, m.ending
	s.mu.Unlock()
	if ending || g == nil {
		return nil, protocol.CodeUnavailable
	}
	if l != nil {
		return l, ""
	}
	c, err := g.ConnectWithin(vm.ReadyWait)
	if err != nil {
		s.loseMachine(m, fmt.Sprintf("its relay did not greet it: %v", err))
		return nil, protocol.CodeUnavailable
	}
	if bootID != "" && c.Hello.BootID != bootID {
		// A guest that answers from another boot is no VM this keeper
		// started: what it says settles nothing.
		_ = c.Close()
		s.loseMachine(m, "its guest answered from another boot")
		return nil, protocol.CodeUnavailable
	}
	l = &guestLink{s: s, m: m, ctl: c, waiters: map[string]chan []byte{}, spawns: map[string]*spawn{},
		pending: map[string]*spawn{}, left: make(chan struct{}), ended: make(chan struct{}), guestWait: guestWait, endWait: vmEndWait}
	c.Conn().Waits = func() bool { return s.awaitWhole(m, nil) }
	s.mu.Lock()
	if m.ending {
		s.mu.Unlock()
		_ = c.Close()
		return nil, protocol.CodeUnavailable
	}
	m.bootID, m.link = c.Hello.BootID, l
	s.mu.Unlock()
	go l.read()
	return l, ""
}

// watchMachine waits for m's VMM to end, by any cause, and ends m, but where
// that VMM was ended for m's sleep, or another runs m since.
func (s *server) watchMachine(m *machine) {
	for {
		s.mu.Lock()
		g, turn := m.vm, m.turn
		s.mu.Unlock()
		<-g.Done()
		s.mu.Lock()
		for m.handing != nil {
			handed := m.handing
			s.mu.Unlock()
			<-handed
			s.mu.Lock()
		}
		same := m.turn == turn
		if same {
			// In the step that finds nothing of it handed: none is from here on
			// (takeOver).
			m.ending = true
		}
		s.mu.Unlock()
		if same {
			s.machineEnded(m)
			return
		}
	}
}

// loseMachine ends m at once: its VMM is killed, and its end follows
// (watchMachine).
func (s *server) loseMachine(m *machine, why string) {
	s.mu.Lock()
	g := m.vm
	m.lost = true
	m.wake()
	s.mu.Unlock()
	s.log.Warn("a person's VM ends: %s", why)
	if g != nil {
		go g.Kill()
	}
}

// machineEnded ends every session of m's ended VMM, as the VM's end, then
// withdraws its route and releases it (finishMachine).
// A session whose start is still under way is refused by its start, which
// finds its guest gone; every other is retired by its follower
// (followGuest), each in its own time, and the last to go releases m.
func (s *server) machineEnded(m *machine) {
	close(m.gone)
	s.mu.Lock()
	m.ending = true
	if s.vmsEnding == nil {
		s.vmsEnding = map[*machine]bool{}
	}
	s.vmsEnding[m] = true
	s.ledger.Ending(m.entry, now())
	l := m.link
	m.link = nil
	sessions := make([]*spawn, 0, len(m.sessions))
	for _, sp := range m.sessions {
		sessions = append(sessions, sp)
	}
	asked, cut := m.asked, m.cut
	s.mu.Unlock()
	memory := memoryOf(m.vm.KilledFor())
	// An end the keeper asked for, which its guest acknowledged, which the
	// kernel did not end for memory and which took no session, is the VM's
	// ordinary end; any other is said as a warning (an asked end not
	// acknowledged is warned of by its asker too).
	how := m.vm.HowEnded()
	byKeeper := cut || how != vm.EndOwnExit
	if asked != "" && how == vm.EndAcknowledged && memory == nil && len(sessions) == 0 {
		s.log.Info("a person's VM ended: %s (%s; its VMM %s)", asked, how, vmmEnd(m.vm))
	} else {
		s.log.Warn("a person's VM ended (%s; its VMM %s): its %d sessions end with it", how, vmmEnd(m.vm), len(sessions))
	}
	if left := m.vm.Left(); left != nil {
		s.mu.Lock()
		m.left = left
		s.mu.Unlock()
		s.log.Error("a person's VM is not released, its place still charged and their next VM refused until the keeper starts again: its end left %v", left)
	}
	// Before its last session goes, which may release it.
	kept := s.dropCheckpoint(m)
	s.mu.Lock()
	if m.cleared = true; kept != nil {
		m.left = errors.Join(m.left, kept)
	}
	s.mu.Unlock()
	if kept != nil {
		s.log.Error("a person's VM is not released, and their next VM refused until the keeper starts again: a checkpoint of it is not removed: %v", kept)
	}
	if l != nil {
		l.end(memory, byKeeper)
	}
	for _, sp := range sessions {
		sp.unheld()
		sp.gone(memory, byKeeper)
	}
	s.withdrawRoute(m.routeID, &m.route)
	s.finishMachine(m)
}

// vmmEnd says how an ended VM's VMM ended: its exit status or its signal.
func vmmEnd(g guestVM) string {
	if _, asleep := g.(*sleeper); asleep {
		return "ended before, as it went to sleep"
	}
	ws, err := g.Status()
	if err != nil {
		return "ended, how unknown: " + err.Error()
	}
	return "ended " + describeStatus(ws)
}

// memoryOf is what an ended VMM's group's counters say the kernel killed
// for: the VM's own bound or a limit above it, both the machine's to its
// sessions, or one of the two that they cannot tell apart; nil for none.
func memoryOf(cause cgroup.Cause, err error) *string {
	var memory string
	switch {
	case err != nil:
		return nil
	case cause == cgroup.AtBound, cause == cgroup.Above:
		memory = protocol.MemoryMachine
	case cause == cgroup.Either:
		memory = protocol.MemoryEither
	default:
		return nil
	}
	return &memory
}

// finishMachine releases an ended m once its VMM's end cleared all it held and
// no checkpoint of it stays (m.cleared, m.left), its route
// is withdrawn on the guard's word and every session of it has gone: its place
// leaves the ledger, and the person's next session boots a VM again. One whose route
// is not yet withdrawn is released by the sweep that withdraws it
// (retryClears lets m.route go, then finishMachines).
func (s *server) finishMachine(m *machine) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !m.cleared || m.left != nil || m.route != nil || len(m.sessions) > 0 {
		return
	}
	select {
	case <-m.done:
		return
	default:
	}
	if s.vms[m.athanor] == m {
		delete(s.vms, m.athanor)
	}
	delete(s.vmsEnding, m)
	s.admit(s.ledger.Drop(m.entry, now()))
	close(m.done)
	s.log.Info("a person's VM is released: its group is empty, its route withdrawn and its device let go")
	go s.settleDisk(m.athanor)
}

// finishMachines releases every ended VM whose route a sweep withdrew.
func (s *server) finishMachines() {
	s.mu.Lock()
	ended := make([]*machine, 0, len(s.vmsEnding))
	for m := range s.vmsEnding {
		ended = append(ended, m)
	}
	s.mu.Unlock()
	for _, m := range ended {
		s.finishMachine(m)
	}
}

// machineRoutes holds the VMs routed over conn, for the guard's loss: one told
// to end may run yet, followed by the person's next (machineFor).
func (s *server) machineRoutes(conn uint64) []*machine {
	var lost []*machine
	for _, last := range s.vms {
		for m := last; m != nil; m = m.prev {
			if m.route != nil && m.route.Conn == conn && m.vm != nil && !m.ending {
				lost = append(lost, m)
			}
		}
	}
	return lost
}

// killMachineGroup kills every process of m's VMM's group at once and
// answers whether the group is empty, or gone with the VMM's end.
func killMachineGroup(m *machine) bool {
	g := m.vm.Group()
	if g == nil || g.KillBy(time.Now()) {
		return true
	}
	_, err := g.Procs()
	return errors.Is(err, os.ErrNotExist)
}

// A route's reach: what one session may reach, and what a VM's sessions
// together may.

// unionOf is the reach of sessions together: none for none, the island's
// where any has it, otherwise every host any of them names, each once with
// every address it has in any of them, both in order.
func unionOf(sessions []*spawn) (string, []guard.Host) {
	if len(sessions) == 0 {
		return guard.ReachNone, nil
	}
	named := map[string][]string{}
	for _, sp := range sessions {
		if !sp.egress.listed {
			return guard.ReachIsland, nil
		}
		for _, h := range sp.egress.hosts {
			named[h.Name] = append(named[h.Name], h.Addresses...)
		}
	}
	hosts := make([]guard.Host, 0, len(named))
	for _, name := range slices.Sorted(maps.Keys(named)) {
		slices.Sort(named[name])
		hosts = append(hosts, guard.Host{Name: name, Addresses: slices.Compact(named[name])})
	}
	return guard.ReachHosts, hosts
}

// tooMany is whether hosts are more than the guard takes in one change.
func tooMany(hosts []guard.Host) bool {
	addresses := 0
	for _, h := range hosts {
		addresses += len(h.Addresses)
	}
	return len(hosts) > guard.MaxHosts || addresses > guard.MaxAddresses
}

// errTooManyHosts refuses a session whose hosts would carry its person's
// VM's route past the guard's bound.
var errTooManyHosts = fmt.Errorf("the person's live sessions together would name more than %d hosts or %d addresses of theirs", guard.MaxHosts, guard.MaxAddresses)

// errNarrowing refuses a session while its person's VM's route still
// allows more than their live sessions.
var errNarrowing = errors.New("the person's VM's route still allows a released session's hosts")

// errRouteLost is a change after which the VM has no route.
var errRouteLost = errors.New("the person's VM's route is lost")

// reroute takes leave out of m's sessions, where one is given, and changes
// m's route to the union of the sessions left, in one step under m.reachMu:
// no release or start of the person's between the two computes a union
// that still holds a session gone. It answers whether the guard holds the
// change: one refused while the old reach stands is the guard's error, and
// a narrowing so refused is asked again at each sweep (m.narrowing); a
// route withdrawn or gone ends the VM (errRouteLost).
func (s *server) reroute(m *machine, leave *spawn) error {
	m.reachMu.Lock()
	defer m.reachMu.Unlock()
	if leave == nil {
		return s.routeToSessions(m)
	}
	s.mu.Lock()
	delete(m.sessions, leave.id)
	s.mu.Unlock()
	err := s.routeToSessions(m)
	if err != nil && !errors.Is(err, errRouteLost) {
		s.mu.Lock()
		if !m.ending && m.narrowing.IsZero() {
			m.narrowing = now()
		}
		s.mu.Unlock()
	}
	return err
}

// routeToSessions changes m's route to its sessions' union, with
// m.reachMu held: a change refused while the old reach stands is the
// guard's error; a route withdrawn or gone ends the VM (errRouteLost).
func (s *server) routeToSessions(m *machine) error {
	s.mu.Lock()
	live := make([]*spawn, 0, len(m.sessions))
	for _, sp := range m.sessions {
		live = append(live, sp)
	}
	reach, hosts := unionOf(live)
	same := reach == m.reach && reflect.DeepEqual(hosts, m.hosts) || m.shut
	r, ending := m.route, m.ending
	s.mu.Unlock()
	if same {
		return nil
	}
	if ending {
		return errRouteLost
	}
	if tooMany(hosts) {
		return errTooManyHosts
	}
	if r == nil {
		return errRouteLost
	}
	err := s.guard.Change(m.id, *r, reach, hosts)
	switch {
	case err == nil:
		s.mu.Lock()
		m.reach, m.hosts = reach, hosts
		s.mu.Unlock()
		return nil
	case errors.Is(err, guard.ErrRouteWithdrawn), errors.Is(err, guard.ErrConnectionGone):
		s.mu.Lock()
		m.route = nil
		s.mu.Unlock()
		s.loseMachine(m, fmt.Sprintf("its route is lost: %v", err))
		return errRouteLost
	default:
		return err
	}
}

// joinMachine makes sp one of m's sessions and widens m's route to hold it,
// in one step under m.reachMu, answering the code sp is refused with: m's
// route still narrowing, its hosts past the guard's bound, or the guard
// refusing the change, which takes sp out again before the lock is let go.
func (s *server) joinMachine(m *machine, sp *spawn) string {
	m.reachMu.Lock()
	defer m.reachMu.Unlock()
	s.mu.Lock()
	switch {
	case m.ending:
		s.mu.Unlock()
		return protocol.CodeUnavailable
	case !m.narrowing.IsZero():
		s.mu.Unlock()
		s.log.Warn("spawn %s refused: %v", sp.id, errNarrowing)
		return protocol.CodeGuardUnavailable
	}
	m.sessions[sp.id] = sp
	m.wake()
	s.mu.Unlock()
	if err := s.routeToSessions(m); err != nil {
		s.mu.Lock()
		delete(m.sessions, sp.id)
		s.mu.Unlock()
		s.log.Warn("spawn %s refused: its person's VM's route: %v", sp.id, err)
		if errors.Is(err, errTooManyHosts) {
			return protocol.CodeUnavailable
		}
		return protocol.CodeGuardUnavailable
	}
	return ""
}

// leaveMachine takes sp out of its VM at its release: out of the VM's
// sessions, the VM's route narrowed to the sessions left (reroute), and only
// then its place out of the ledger (leave, as left says), so the ledger
// never counts at rest a VM a session is still leaving, whose idle time
// would be its last start's: the VM's idle time starts as its last session
// leaves it. An ended VM is released once every session of it has gone
// (finishMachine).
func (s *server) leaveMachine(sp *spawn, left removal) {
	m := sp.machine
	if err := s.reroute(m, sp); err != nil && !errors.Is(err, errRouteLost) {
		s.log.Warn("a person's VM's route still allows a released session's hosts, and is narrowed again at each sweep: %v", err)
	}
	s.mu.Lock()
	s.leave(sp, true, left)
	s.mu.Unlock()
	s.endUnused(m)
	s.finishMachine(m)
}

// retryNarrowing asks the guard again for every VM whose route still
// allows a released session's hosts; one past narrowWait ends as at the
// guard's loss.
func (s *server) retryNarrowing() {
	s.mu.Lock()
	var due []*machine
	for _, m := range s.vms {
		if !m.narrowing.IsZero() && !m.ending {
			due = append(due, m)
		}
	}
	s.mu.Unlock()
	for _, m := range due {
		err := s.reroute(m, nil)
		s.mu.Lock()
		since := m.narrowing
		if err == nil {
			m.narrowing = time.Time{}
		}
		s.mu.Unlock()
		switch {
		case err == nil:
			s.log.Info("a person's VM's route is narrowed to its live sessions again")
		case errors.Is(err, errRouteLost):
		case now().Sub(since) >= narrowWait:
			s.loseMachine(m, fmt.Sprintf("its route allowed a released session's hosts past %s: %v", narrowWait, err))
		}
	}
}

// startScratchInMachine starts a spawn of no kept home whose place is in
// its person's VM there, as every session of theirs runs: the person's
// disk is the VM's drive, so where they have none, their programs all
// scratch, its record and its image are made first, as a home's first make
// makes them, with no home. The guest's keeper runs the session in its own
// pool, its home on the guest's own tmpfs, and scrubs it at the release
// (vm.GuestPersonPoolSpec). It answers as startSpawn does.
func (s *server) startScratchInMachine(c *client, req *protocol.Request, athanor, reach string, e egress, limits admission.Limits) (*spawn, string) {
	unlock := s.lockDisk(athanor)
	d, code := s.recordDisk("spawn "+req.ID, athanor, "")
	switch {
	case code != "":
	case d.Form != home.FormImage:
		s.log.Warn("spawn %s refused: its person's disk is of the directory form, which this machine retires at its start, and its retirement has not finished", req.ID)
		code = protocol.CodeUnavailable
	default:
		if err := s.cfg.Kept.EnsureImage(athanor, d.UID, s.startTool); err != nil {
			s.log.Error("spawn %s: its person's disk: %v", req.ID, err)
			code = protocol.CodeInternal
		}
	}
	unlock()
	if code != "" {
		return nil, code
	}
	at := keptAt{athanor: athanor, disk: s.cfg.Kept.DiskPath(athanor), uid: d.UID, image: true}
	return s.startMachineSpawn(c, req, at, reach, e, limits)
}

// startMachineSpawn starts a spawn of an image disk's person in their VM,
// booting it where none runs: the VM's route widened to hold it, its place
// made in the guest and its home where it is kept, its packs put there
// where the guest holds none, its spawn there, and its standard streams
// joined to its role's attach socket. It answers as startSpawn does.
func (s *server) startMachineSpawn(c *client, req *protocol.Request, at keptAt, reach string, e egress, limits admission.Limits) (*spawn, string) {
	s.mu.Lock()
	p := c.places[req.Place]
	var m *machine
	if p != nil {
		m = p.machine
	}
	s.mu.Unlock()
	if m == nil || m.athanor != at.athanor {
		s.log.Warn("spawn %s refused: its place is no place in its person's VM", req.ID)
		return nil, protocol.CodeBadRequest
	}
	if code := s.bootFor(c, m, at, "a session"); code != "" {
		return nil, code
	}
	// One that sleeps has no route a session could join before it wakes.
	if !s.awaitWhole(m, c.gone) {
		return nil, protocol.CodeUnavailable
	}
	sp := &spawn{id: randomHex(16), client: c, kept: req.HomeMode == protocol.HomeKept, machine: m, account: KeptAccount(at.uid), keptHome: req.Home,
		home: at.path, work: at.work, disk: at.disk, reach: reach, egress: e, limits: limits,
		retired: make(chan struct{}), guestEnded: make(chan struct{}), announced: make(chan struct{}),
		guestEvents: make(chan []byte, 4)}
	s.madeIn(req.Place, sp)
	if code := s.joinMachine(m, sp); code != "" {
		return sp, code
	}
	l, code := s.machineLink(m)
	if code != "" {
		return sp, code
	}
	s.mu.Lock()
	sp.link = l
	s.mu.Unlock()
	if !s.awaitWhole(m, c.gone) {
		return sp, protocol.CodeUnavailable
	}
	if code := s.guestStart(l, sp, req, at); code != "" {
		return sp, code
	}
	// A VM that ends from here ends sp as one of its sessions
	// (machineEnded): its exit, SIGKILL, follows its spawned.
	if code := s.hold(sp); code != "" {
		return sp, code
	}
	s.log.Info("spawn %s: in the VM of kept uid %d, its spawn %s there", sp.id, at.uid, logx.Untrusted(sp.guest))
	s.announce(sp, protocol.NewSpawned(req.ID, sp.id, at.uid, sp.guestPID))
	close(sp.announced)
	return sp, ""
}

// reachName is the guard's name of an egress.
func (e egress) reachName() string {
	if e.listed {
		return guard.ReachHosts
	}
	return guard.ReachIsland
}

// guestStart makes sp in the guest over l: its place, its home, its packs
// and its spawn, then its standard streams joined. A refusal of the guest
// is answered as its code; an answer that does not come, or a line the
// guest should not send, ends the VM. Once sp's role's end has begun it asks
// the guest nothing more that the session would need, and gives its place there
// back, so the end waits for one answer at most and not for all of them.
func (s *server) guestStart(l *guestLink, sp *spawn, req *protocol.Request, at keptAt) string {
	s.mu.Lock()
	p := sp.client.places[req.Place]
	whose := p.whose
	s.mu.Unlock()
	place := randomHex(16)
	answer, err := l.ask(protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: place, Kind: whose.Kind,
		Athanor: whose.Athanor, Subject: whose.Subject}, admission.RoomWait+l.guestWait)
	if err != nil {
		return s.guestLost(l, sp, "placing", err)
	}
	if answer.Type != "placed" {
		s.log.Warn("spawn %s refused: its VM's keeper refused its place: %s", sp.id, logx.Untrusted(answer.Code))
		if answer.Held != nil && guestRoom(*answer.Held) {
			sp.roomHeld = answer.Held
			return protocol.CodeNoMemory
		}
		return protocol.CodeUnavailable
	}
	s.mu.Lock()
	sp.guestPlace = place
	s.mu.Unlock()
	drop := func() { _ = l.send(protocol.Request{V: protocol.Version, Type: protocol.TypeDrop, Place: place}) }
	if req.HomeMode == protocol.HomeKept {
		answer, err = l.ask(protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: randomHex(16), Home: req.Home,
			Athanor: at.athanor}, l.guestWait)
		if err != nil {
			return s.guestLost(l, sp, "making its home", err)
		}
		if answer.Type != "home_made" {
			drop()
			s.log.Warn("spawn %s refused: its VM's keeper refused its home: %s", sp.id, logx.Untrusted(answer.Code))
			return guestCode(answer.Code)
		}
	}
	var packs *protocol.SpawnPacks
	if req.Packs != nil && !sp.client.ended() {
		path, empty, release, err := s.packs.Acquire(req.Packs.Athanor, req.Packs.Digest)
		if err != nil {
			drop()
			s.log.Warn("spawn %s refused: its packs: %v", sp.id, err)
			if errors.Is(err, packview.ErrClosed) {
				return protocol.CodeUnavailable
			}
			return protocol.CodeBadRequest
		}
		s.mu.Lock()
		sp.packs, sp.packsDigest = release, req.Packs.Digest
		s.mu.Unlock()
		if !empty {
			if code := s.guestPacks(l, sp, req.Packs, path); code != "" {
				drop()
				return code
			}
			packs = req.Packs
		}
	}
	s.awaitShown(l.m)
	if sp.client.ended() {
		drop()
		return protocol.CodeUnavailable
	}
	token := randomHex(32)
	spawnReq := protocol.Request{V: protocol.Version, Type: protocol.TypeSpawn, ID: randomHex(16), Place: place,
		Pool: vm.GuestPool, Argv: req.Argv, Env: req.Env, Rlimits: req.Rlimits, Control: req.Control,
		Attach: &protocol.Attach{Path: vm.GuestAttachPath, Token: token}, HomeMode: req.HomeMode, Home: req.Home,
		HomeMaxBytes: req.HomeMaxBytes, Shared: req.Shared, Apart: req.Apart, Pty: req.Pty, Hosts: req.Hosts, Packs: packs}
	wait := l.expectSpawn(spawnReq.ID, sp)
	if err := l.send(spawnReq); err != nil {
		l.unexpect(spawnReq.ID)
		return s.guestLost(l, sp, "sending its spawn", err)
	}
	s.mu.Lock()
	sp.followed = make(chan struct{})
	s.mu.Unlock()
	go s.followGuest(sp)
	// The host's half of the space's streams, by the guest's token: the
	// guest's relay holds either half until the other comes.
	guestEnd, err := l.m.vm.Dial(vm.AttachPort, l.guestWait)
	if err == nil {
		err = frame.Write(guestEnd, frame.StreamAttach, []byte(token))
	}
	answer, aerr := l.wait(wait, spawnReq.ID, l.guestWait)
	if aerr != nil {
		if guestEnd != nil {
			_ = guestEnd.Close()
		}
		return s.guestLost(l, sp, "spawning it", aerr)
	}
	if answer.Type != "spawned" {
		if guestEnd != nil {
			_ = guestEnd.Close()
		}
		s.log.Warn("spawn %s refused: its VM's keeper refused its spawn: %s", sp.id, logx.Untrusted(answer.Code))
		return guestCode(answer.Code)
	}
	s.mu.Lock()
	sp.guestPID = guestPID(answer.PID)
	s.mu.Unlock()
	if err != nil {
		if guestEnd != nil {
			_ = guestEnd.Close()
		}
		s.log.Error("spawn %s: its VM's attach port: %v", sp.id, err)
		return protocol.CodeInternal
	}
	role := sp.client.role
	var roleEnd net.Conn
	err = home.AsFileIDs(role.account.UID, role.account.GID, func() error {
		var err error
		roleEnd, err = net.DialTimeout("unix", req.Attach.Path, stageTimeout)
		return err
	})
	if err == nil {
		err = frame.Write(roleEnd, frame.StreamAttach, []byte(req.Attach.Token))
	}
	if err != nil {
		_ = guestEnd.Close()
		if roleEnd != nil {
			_ = roleEnd.Close()
		}
		s.log.Error("spawn %s: its role's attach socket: %v", sp.id, err)
		return protocol.CodeInternal
	}
	stream := vm.NewConn(guestEnd)
	stream.Waits = func() bool { return s.awaitWhole(l.m, nil) }
	s.mu.Lock()
	sp.token, sp.stream = token, stream
	s.mu.Unlock()
	sp.splice(roleEnd, stream)
	return ""
}

// measureInMachine answers a home_measure of a home on an image, which
// only its person's VM reaches: through the VM standing, or one booted for
// it where a session place of the person's holds the VM's room, as the
// measure before a capped session's spawn does. The home is made in the
// guest first, as a session's start makes it, so a home never yet started
// there measures as empty. With no session of the person's placed, no VM
// is booted for it here, and it is refused unavailable; one of theirs that was
// made for their home as it is known no more ends (endIfUnknown), and measures
// nothing.
func (s *server) measureInMachine(c *client, req *protocol.Request, at keptAt) {
	known, is := s.admits(at.athanor)
	s.mu.Lock()
	m := s.vms[at.athanor]
	if m != nil {
		s.endIfUnknown(m, known)
	}
	held := m != nil && !m.ending && (m.vm != nil || m.entry.Admitted())
	s.mu.Unlock()
	if !is {
		s.unadmitted(c, req)
		return
	}
	if !held {
		s.log.Warn("home_measure %s refused: kept home %s is on a disk image, and no session of its person holds a place that boots their VM", req.ID, req.Home)
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnavailable))
		return
	}
	if code := s.bootFor(c, m, at, "a session"); code != "" {
		s.send(c, protocol.NewError(req.ID, "", code))
		return
	}
	l, code := s.machineLink(m)
	if code != "" {
		s.send(c, protocol.NewError(req.ID, "", code))
		return
	}
	if !s.awaitWhole(m, c.gone) {
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnavailable))
		return
	}
	answer, err := l.ask(protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: randomHex(16), Home: req.Home,
		Athanor: at.athanor}, l.guestWait)
	if err == nil && answer.Type == "home_made" {
		answer, err = l.ask(protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMeasure, ID: randomHex(16), Home: req.Home,
			Athanor: at.athanor}, l.guestWait)
	}
	switch {
	case err != nil:
		s.loseMachine(m, fmt.Sprintf("its guest did not answer home_measure %s: %v", req.ID, err))
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnavailable))
	case answer.Type == "home_measured":
		// A home is inside its image: the guest's word is held to it.
		s.send(c, protocol.NewHomeMeasured(req.ID, min(answer.Bytes, home.ImageBytes)))
	default:
		s.log.Warn("home_measure %s refused: its VM's keeper refused it: %s", req.ID, logx.Untrusted(answer.Code))
		s.send(c, protocol.NewError(req.ID, "", guestCode(answer.Code)))
	}
}

// homeInMachine resets or retires a home on an image through its person's
// VM: the one standing, or one booted for it, held for the
// operation (holdMachine) and an ordinary idle VM after it. The home's
// sessions end first, as on the host (endHomeSessions); then the guest's
// keeper is asked, over the link of the boot it greeted, so an answer of a
// replaced guest settles nothing (machineLink). A retired home leaves its
// disk's record (homeRetired).
func (s *server) homeInMachine(c *client, req *protocol.Request, at keptAt) {
	what := "a folder's reset"
	if req.Type == protocol.TypeHomeRetire {
		what = "a folder's retirement"
	}
	m, code := s.holdMachine(c.role, at, req)
	if code != "" {
		s.send(c, protocol.NewError(req.ID, "", code))
		return
	}
	defer s.releaseMachine(m)
	if code := s.bootFor(c, m, at, what); code != "" {
		s.send(c, protocol.NewError(req.ID, "", code))
		return
	}
	l, code := s.machineLink(m)
	if code != "" {
		s.send(c, protocol.NewError(req.ID, "", code))
		return
	}
	if !s.endHomeSessions(at) {
		s.log.Warn("%s %s: a session of kept home %s outlived its end", req.Type, req.ID, req.Home)
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeInternal))
		return
	}
	if !s.awaitWhole(m, c.gone) {
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnavailable))
		return
	}
	answer, err := l.ask(protocol.Request{V: protocol.Version, Type: req.Type, ID: randomHex(16), Home: req.Home,
		Athanor: at.athanor}, l.guestWait)
	switch {
	case err != nil:
		s.loseMachine(m, fmt.Sprintf("its guest did not answer %s %s: %v", req.Type, req.ID, err))
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnavailable))
	case answer.Type == "home_made" && req.Type == protocol.TypeHomeReset:
		s.log.Info("kept home %s of uid %d reset in its person's VM", req.Home, at.uid)
		s.send(c, protocol.NewHomeMade(req.ID, at.uid))
	case answer.Type == "home_retired" && req.Type == protocol.TypeHomeReset:
		// The guest holds nothing of a home the disk's record holds: the
		// home is empty, which is what a reset makes it, so it is answered
		// made and stays recorded, as the host's own reset of a recorded
		// home answers. Only a retirement takes a home out of the record.
		s.log.Info("kept home %s of uid %d reset in its person's VM, which held nothing of it", req.Home, at.uid)
		s.send(c, protocol.NewHomeMade(req.ID, at.uid))
	case answer.Type == "home_retired":
		s.homeRetired(c, req, at)
	default:
		s.log.Warn("%s %s refused: its VM's keeper refused it: %s", req.Type, req.ID, logx.Untrusted(answer.Code))
		s.send(c, protocol.NewError(req.ID, "", guestCode(answer.Code)))
	}
}

// holdMachine holds the VM of at's person for a folder's operation, req's,
// in the ledger (admission's Hold), so it is not at rest while the
// operation runs: it neither gives way nor ends idle, and the admission asks
// other idle work in its place. The hold names the VM as a place does, so
// one not yet booted is not let go meanwhile. Where it is not admitted, it
// is placed alone, on its own allowance, and waited for as a start waits.
// The operation names its person's ceiling as a session's place does, which
// a VM made for it is held to. A VM not yet admitted that waits for room
// for one of the person's sessions, or for another folder's operation,
// refuses this one as no room. It answers the code the operation is refused
// with.
func (s *server) holdMachine(r *role, at keptAt, req *protocol.Request) (*machine, string) {
	known, is := s.admits(at.athanor)
	if !is {
		s.log.Warn("%s %s refused: its person's home is not known here", req.Type, req.ID)
		return nil, protocol.CodeUnknownHome
	}
	s.mu.Lock()
	m := s.machineFor(r, at.athanor, req.AthanorMax, known)
	m.places++
	s.ledger.Hold(m.entry, now())
	if m.entry.Admitted() {
		s.mu.Unlock()
		return m, ""
	}
	if m.places > 1 || m.alone != nil {
		waits := "one of their sessions"
		if m.alone != nil {
			waits = "another operation on their folders"
		}
		s.letGo(m)
		s.mu.Unlock()
		s.log.Warn("%s %s refused: its person's VM is not yet started and waits for room for %s; asked again once that has room, it goes ahead", req.Type, req.ID, waits)
		return nil, protocol.CodeCapacity
	}
	alone := make(chan bool, 1)
	m.alone = alone
	s.admit(s.ledger.Place(m.entry, now()))
	s.mu.Unlock()
	admitted := <-alone
	s.mu.Lock()
	m.alone = nil
	if !admitted {
		s.letGo(m)
	}
	s.mu.Unlock()
	if !admitted {
		return nil, protocol.CodeCapacity
	}
	return m, ""
}

// releaseMachine lets go of a folder operation's hold on m: a VM then at
// rest is idle from now, and may be asked to give way.
func (s *server) releaseMachine(m *machine) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.letGo(m)
}

// letGo takes a folder operation's hold off m, in the ledger and as a place
// that names it, with s.mu held.
func (s *server) letGo(m *machine) {
	s.ledger.LetGo(m.entry, now())
	s.unplaced(m)
}

// guestRoom is whether a guest's refusal of a place for room, h, is what
// a person's own VM can hold: nothing of anyone else's, something of the
// person's holding some memory, and a need that stopping some of it makes
// room for. Only then is it passed on as the room refusal, its figures
// shown to that person alone (their session's open); any other is the
// guest's unavailability, so no guest's word reads as the pool's or as
// anyone else's work.
func guestRoom(h protocol.Held) bool {
	// Each count is within a reading's bound (protocol.Held.Valid), so
	// the free and the person's holdings, of fewer than 2^10 of them,
	// sum within a uint64.
	if h.Others != 0 || len(h.Mine) >= 1<<10 {
		return false
	}
	var mine uint64
	for _, m := range h.Mine {
		mine += m.Bytes
	}
	return mine > 0 && h.Need <= h.Free+mine
}

// guestCode is the code a refusal of the guest's keeper refuses its
// session with here: its own where a role reads it as this keeper's, the
// rest unavailable.
func guestCode(code string) string {
	switch code {
	case protocol.CodeHomeOverCap, protocol.CodeCapacity, protocol.CodeHostsUnresolved, protocol.CodeExecFailed,
		protocol.CodeUIDBusy, protocol.CodeGuardUnavailable:
		return code
	}
	return protocol.CodeUnavailable
}

// guestLost answers a session's start whose guest did not answer: the VM
// is in no known state for it, and ends.
func (s *server) guestLost(l *guestLink, sp *spawn, what string, err error) string {
	s.loseMachine(l.m, fmt.Sprintf("its guest did not answer spawn %s's %s: %v", sp.id, what, err))
	return protocol.CodeUnavailable
}

// guestPacks has the guest hold the generation sp's start names, putting
// the host's own copy, at path, over the control connection where it holds
// none: the host never reads the guest's copy back nor trusts it beyond
// "held". It is refused as sp's role's end begins, between two tries and
// between two parts, and what the guest has of an unfinished put goes there
// as any abandoned one does (packview.IdleFor).
func (s *server) guestPacks(l *guestLink, sp *spawn, packs *protocol.SpawnPacks, path string) string {
	lifetime := "vm-" + sp.id
	deadline := time.Now().Add(packview.HoldFor)
	for {
		answer, err := l.ask(protocol.Request{V: protocol.Version, Type: protocol.TypePacksHold, ID: randomHex(16),
			Athanor: packs.Athanor, Lifetime: lifetime, Digest: packs.Digest}, l.guestWait)
		if err != nil {
			return s.guestLost(l, sp, "holding its packs", err)
		}
		if answer.Type != "packs" {
			s.log.Warn("spawn %s refused: its VM's keeper refused its packs' hold: %s", sp.id, logx.Untrusted(answer.Code))
			return protocol.CodeUnavailable
		}
		if answer.State == protocol.PacksHeld {
			return ""
		}
		code, busy := s.putGuestPacks(l, sp, packs, lifetime, path)
		if !busy || time.Now().After(deadline) {
			return code
		}
		// Another start of the person's puts the same generation: it is
		// held again once that put has ended.
		select {
		case <-time.After(500 * time.Millisecond):
		case <-sp.client.gone:
			return protocol.CodeUnavailable
		}
	}
}

// putGuestPacks streams the generation at path to the guest as packs_put
// parts, and answers the code its start is refused with, and busy where
// the guest refused its first part for another put of the person's.
func (s *server) putGuestPacks(l *guestLink, sp *spawn, packs *protocol.SpawnPacks, lifetime, path string) (string, bool) {
	pr, pw := io.Pipe()
	go func() { _ = pw.CloseWithError(packview.Stream(path, pw)) }()
	defer pr.Close()
	buf := make([]byte, protocol.MaxPackPartBytes)
	next := make([]byte, 0, protocol.MaxPackPartBytes)
	n, err := io.ReadFull(pr, buf)
	for seq := uint64(0); ; seq++ {
		if err != nil && !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) {
			s.log.Error("spawn %s: streaming its packs: %v", sp.id, err)
			return protocol.CodeInternal, false
		}
		last := err != nil
		part := buf[:n]
		var nn int
		var nerr error
		if !last {
			// One part ahead, so the last is told apart before it is sent.
			next = next[:cap(next)]
			nn, nerr = io.ReadFull(pr, next)
			last = nn == 0 && nerr != nil
		}
		if sp.client.ended() {
			return protocol.CodeUnavailable, false
		}
		data := base64.StdEncoding.EncodeToString(part)
		answer, aerr := l.ask(protocol.Request{V: protocol.Version, Type: protocol.TypePacksPut, ID: randomHex(16),
			Athanor: packs.Athanor, Lifetime: lifetime, Digest: packs.Digest, Seq: &seq, Last: &last, Data: &data}, l.guestWait)
		if aerr != nil {
			return s.guestLost(l, sp, "putting its packs", aerr), false
		}
		if answer.Type != "packs" {
			s.log.Warn("spawn %s refused: its VM's keeper refused its packs at part %d: %s", sp.id, seq, logx.Untrusted(answer.Code))
			return protocol.CodeUnavailable, seq == 0 && answer.Code == protocol.CodePacksBusy
		}
		if last {
			if answer.State != protocol.PacksHeld {
				return protocol.CodeUnavailable, false
			}
			return "", false
		}
		buf, next = next[:cap(next)], buf[:0]
		n, err = nn, nerr
	}
}

// splice joins a session's two halves of its standard streams, the role's
// and the guest's, byte for byte both ways, each written as it was read:
// the frames are the relay's on either side. What the role sends is work, or
// may be: each write of it waits until the VM is ready for it (Conn.Waits),
// and one that is not to be ends the join. As a
// relay on the host ends once the space's streams have, the join ends once
// the guest's half does, its last byte handed to the role, or once the role
// closes its own; then both close, and spliced closes.
func (sp *spawn) splice(roleEnd net.Conn, guestEnd *vm.Conn) {
	sp.spliceMu.Lock()
	sp.ends = []io.Closer{roleEnd, guestEnd}
	sp.spliced = make(chan struct{})
	done := sp.spliced
	sp.spliceMu.Unlock()
	ended := make(chan struct{}, 2)
	copyOne := func(to io.Writer, from io.Reader) {
		_, _ = io.Copy(to, from)
		ended <- struct{}{}
	}
	go copyOne(roleEnd, guestEnd)
	go copyOne(readied{guestEnd, guestEnd.Waits}, roleEnd)
	go func() {
		<-ended
		_ = roleEnd.Close()
		_ = guestEnd.Close()
		<-ended
		close(done)
	}()
}

// readied is a writer each of whose writes waits for ready, and is not made
// where that answers false.
type readied struct {
	to    io.Writer
	ready func() bool
}

func (r readied) Write(p []byte) (int, error) {
	if !r.ready() {
		return 0, io.ErrClosedPipe
	}
	return r.to.Write(p)
}

// drainSplice waits up to attachDrain for sp's streams' last bytes, and
// cuts them past it.
func (sp *spawn) drainSplice() {
	sp.spliceMu.Lock()
	done, ends := sp.spliced, sp.ends
	sp.spliceMu.Unlock()
	if done == nil {
		return
	}
	select {
	case <-done:
	case <-time.After(attachDrain):
		for _, c := range ends {
			_ = c.Close()
		}
		<-done
	}
}

// unheld ends sp's standard streams where they waited for its VM to wake,
// which it does no more.
func (sp *spawn) unheld() {
	sp.spliceMu.Lock()
	defer sp.spliceMu.Unlock()
	if len(sp.ends) > 0 {
		sp.ends[1].(*vm.Conn).GoOn()
	}
}

// gone settles a session whose guest is lost to it, its VM or its
// connection ended: no released will come from the guest, and its exit is
// SIGKILL's, memory saying why where the VM's counters do, and byKeeper that
// the keeper ended the VM.
func (sp *spawn) gone(memory *string, byKeeper bool) {
	sp.goneOnce.Do(func() {
		sp.lostMemory, sp.lostByKeeper = memory, byKeeper
		sp.lost = true
		close(sp.guestEnded)
	})
}

// guestReleased settles a session its guest released.
func (sp *spawn) guestReleased() {
	sp.goneOnce.Do(func() { close(sp.guestEnded) })
}

// followGuest follows a session's guest from its spawn's sending: its
// exit, sent once its spawned has been, and its release, or its guest's
// loss, either of which retires it here.
func (s *server) followGuest(sp *spawn) {
	for ended := false; !ended; {
		select {
		case line := <-sp.guestEvents:
			ended = s.heardGuest(sp, line)
		case <-sp.guestEnded:
			// What its guest said of it before its loss goes first.
			for len(sp.guestEvents) > 0 {
				s.heardGuest(sp, <-sp.guestEvents)
			}
			ended = true
			s.mu.Lock()
			lost, memory, byKeeper := sp.lost, sp.lostMemory, sp.lostByKeeper
			s.mu.Unlock()
			if lost {
				name := "SIGKILL"
				s.guestExit(sp, nil, &name, memory, byKeeper)
			}
		}
	}
	close(sp.followed)
	s.retire(sp, 0, true)
}

// heardGuest takes one line of a session's guest, its exit or its release,
// and answers whether it was the release.
func (s *server) heardGuest(sp *spawn, line []byte) bool {
	var ev struct {
		Type    string  `json:"type"`
		Code    *int    `json:"code"`
		Signal  *string `json:"signal"`
		Memory  *string `json:"memory"`
		Retired bool    `json:"retired"`
	}
	if json.Unmarshal(line, &ev) != nil {
		return false
	}
	switch ev.Type {
	case "exited":
		s.guestExit(sp, ev.Code, ev.Signal, ev.Memory, ev.Retired)
	case "released":
		sp.guestReleased()
		return true
	}
	return false
}

// guestExit sends sp's one `exited`, once its `spawned` has gone: a spawn
// refused once made has its exit settled as none before. What its guest
// said of the end is read first (exitOf).
func (s *server) guestExit(sp *spawn, code *int, signal, memory *string, retired bool) {
	code, signal, memory = exitOf(code, signal, memory)
	<-sp.announced
	sp.exitOnce.Do(func() {
		if memory != nil {
			s.mu.Lock()
			sp.killedFor = *memory
			s.mu.Unlock()
		}
		exited := protocol.NewExited(sp.id, code, signal, memory)
		exited.Retired = retired && memory == nil
		s.send(sp.client, exited)
	})
}

// pidLimit is the most a Linux pid may be (PID_MAX_LIMIT on 64 bits).
const pidLimit = 1 << 22

// guestPID is the pid a guest said its session's leader has, as the host
// passes it on: one no Linux kernel gives is none known, 0, so what the
// role reads stays a pid or nothing (it reads a count up to 2^32-1).
func guestPID(pid int) int {
	if pid < 1 || pid > pidLimit {
		return 0
	}
	return pid
}

// exitOf is the end a guest said of a session, as the host takes it: an
// exit code an exit can have, or a signal's name the host knows, exactly
// one of them, else SIGKILL, the end of a session whose guest said nothing
// the host can read; and a memory word of an exited's own, else none. So a
// guest's line puts nothing in a session's exit, its kill counters or a
// report that its own keeper could not have.
func exitOf(code *int, signal, memory *string) (*int, *string, *string) {
	if memory != nil && *memory != protocol.MemoryCap && *memory != protocol.MemoryMachine && *memory != protocol.MemoryEither {
		memory = nil
	}
	switch {
	case signal == nil && code != nil && *code >= 0 && *code <= 255:
		return code, nil, memory
	case code == nil && signal != nil && unix.SignalNum(*signal) != 0:
		return nil, signal, memory
	}
	killed := unix.SignalName(unix.SIGKILL)
	return nil, &killed, memory
}

// retireGuest ends a session in a VM once: its guest asked to release it,
// within its grace and guestWait, past which the VM is in no known state
// for it and ends; its streams' last bytes; its place, its packs and its
// part of the VM's route let go. With notify, `released` follows.
func (s *server) retireGuest(sp *spawn, grace time.Duration, notify bool) {
	sp.retireOnce.Do(func() {
		s.mu.Lock()
		s.ending(sp)
		guest, l := sp.guest, sp.link
		s.mu.Unlock()
		go func() {
			defer close(sp.retired)
			select {
			case <-sp.guestEnded:
			default:
				if guest == "" || l == nil {
					break
				}
				ms := grace.Milliseconds()
				if s.releaseGuest(l, sp, protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: guest, GraceMs: &ms}) {
					break
				}
				select {
				case <-sp.guestEnded:
				case <-time.After(grace + l.guestWait):
					s.loseMachine(sp.machine, fmt.Sprintf("its guest did not release spawn %s within %s", sp.id, grace+l.guestWait))
					<-sp.guestEnded
				}
			}
			sp.drainSplice()
			// A spawn its guest never made, or refused, has no guest to
			// release it: its follower ends here.
			sp.guestReleased()
			if notify {
				// Its follower says how it ended, its VM's end among the
				// ways. A spawn its guest never made is owed no exit.
				s.mu.Lock()
				followed := sp.followed
				s.mu.Unlock()
				if followed != nil {
					<-followed
				}
				sp.exitOnce.Do(func() {})
			}
			s.leaveMachine(sp, removal{notify: notify})
			s.log.Info("spawn %s: released in its person's VM", sp.id)
			if notify {
				// Its guest may end it while its start is still being
				// refused: a `released` before that refusal names a spawn
				// its role never heard of.
				<-sp.announced
				s.send(sp.client, protocol.NewReleased(sp.id))
			}
		}()
	})
}

// guestSignal passes a signal to a session in a VM; the guest answers only
// a refusal, which comes back as this keeper's own.
func (s *server) guestSignal(sp *spawn, req *protocol.Request) {
	s.mu.Lock()
	l, guest := sp.link, sp.guest
	s.mu.Unlock()
	l.tell(protocol.Request{V: protocol.Version, Type: protocol.TypeSignal, SpawnID: guest, Sig: req.Sig}, func() {
		s.send(sp.client, protocol.NewError("", req.SpawnID, protocol.CodeNotRunning))
	})
}

// guestResize passes a resize to a session in a VM.
func (s *server) guestResize(sp *spawn, req *protocol.Request) {
	s.mu.Lock()
	l, guest := sp.link, sp.guest
	s.mu.Unlock()
	l.tell(protocol.Request{V: protocol.Version, Type: protocol.TypeResize, SpawnID: guest, Rows: req.Rows, Cols: req.Cols}, func() {
		s.send(sp.client, protocol.NewError("", req.SpawnID, protocol.CodeInternal))
	})
}

// readGuest reads a session in a VM as its guest measures it, outside
// s.mu: its reading is the guest's, a subject under its VM's charge. Each
// asking says whether the session's program waits now, so the guest's keeper
// knows it within a reading however often it changed between two.
func (s *server) readGuest(sp *spawn, clock func() time.Time) {
	s.mu.Lock()
	l, place := sp.link, sp.guestPlace
	p := sp.client.places[sp.place]
	rests := p != nil && s.ledger.Rests(p.entry)
	s.mu.Unlock()
	if l == nil || place == "" {
		return
	}
	at := clock()
	answer, err := l.asked(protocol.Request{V: protocol.Version, Type: protocol.TypeMeasure, ID: randomHex(16), Place: place, Rests: &rests}, readEvery*3, l.offer)
	if err != nil || answer.Type != "measured" {
		return
	}
	// The guest's word is held to its own memory: no number it sends
	// enters the ledger, a counter or a report beyond what it holds. Its
	// processor time is held to what a reading's number can be here, and
	// to its VMM's by the ledger (Ledger.Read).
	bytes := min(answer.Bytes, uint64(sp.machine.ceiling)<<20)
	cpu := min(answer.CPUUs, wirejson.MaxSafeInteger)
	s.mu.Lock()
	defer s.mu.Unlock()
	if p := sp.client.places[sp.place]; p != nil && p.spawn == sp {
		p.reading, p.readAt = protocol.Reading{Bytes: bytes, Lesser: answer.Lesser, CPUUs: cpu}, at
		s.ledger.Read(p.entry, bytes, answer.Lesser, cpu, at)
	}
}

// guestLink is one control connection to a VM's guest keeper: its lines
// read on one reader (read), each answer handed to the request that waits
// for it by its id, and each session's exit and release to that session.
type guestLink struct {
	s   *server
	m   *machine
	ctl *vm.Control
	mu  sync.Mutex
	// waiters wait for the answer naming their id; pending are spawns sent
	// whose answer will name the guest's spawn id; spawns are the
	// sessions by their spawn id in the guest.
	waiters map[string]chan []byte
	pending map[string]*spawn
	spawns  map[string]*spawn
	// left closes, and another is made, as the guest says it released one.
	left chan struct{}
	// told are the lines tell has yet to write, the first one being written.
	told    []func()
	ended   chan struct{}
	endOnce sync.Once
	memory  *string
	// budget is the bytes left to lines that answer no request, as at
	// budgetAt; the reader alone reads and writes them (spend).
	budget   float64
	budgetAt time.Time
	// guestWait and endWait are the bounds the link was made under
	// (guestWait, vmEndWait).
	guestWait, endWait time.Duration
}

// guestAnswer is what the keeper reads of a guest's answer. Its code is a
// refusal's word or an exit's number, each the other's line's.
type guestAnswer struct {
	Type    string          `json:"type"`
	ID      string          `json:"id"`
	SpawnID string          `json:"spawn_id"`
	Raw     json.RawMessage `json:"code"`
	PID     int             `json:"pid"`
	Place   string          `json:"place"`
	protocol.RefusedHost
	State  string `json:"state"`
	Bytes  uint64 `json:"bytes"`
	Lesser bool   `json:"lesser"`
	CPUUs  uint64 `json:"cpu_us"`
	// Code is a refusal's word, read from Raw; Held a refusal for room's
	// account, read as every reader of the keeper's replies reads one
	// (protocol.ParseReply), nil for any line that reader refuses.
	Code string         `json:"-"`
	Held *protocol.Held `json:"-"`
}

// parseAnswer reads a guest's line.
func parseAnswer(line []byte) (guestAnswer, error) {
	var a guestAnswer
	if err := json.Unmarshal(line, &a); err != nil {
		// A decode error quotes the guest's own bytes, which reach a log
		// line only quoted and cut.
		return guestAnswer{}, fmt.Errorf("a line of the guest's does not read: %s", logx.Untrusted(err.Error()))
	}
	if a.Type == "error" {
		_ = json.Unmarshal(a.Raw, &a.Code)
		if r, err := protocol.ParseReply(line); err == nil && a.Code == protocol.CodeNoMemory {
			if e, ok := r.(protocol.ErrorReply); ok {
				a.Held = e.Held
			}
		}
	}
	return a, nil
}

// send writes req to the guest's keeper, as the guest is asked it (ofItsPerson),
// and offer only where the VM does not rest (vm.Control.Offer). Nothing else
// writes to it.
func (l *guestLink) send(req protocol.Request) error  { return l.ctl.Send(ofItsPerson(req)) }
func (l *guestLink) offer(req protocol.Request) error { return l.ctl.Offer(ofItsPerson(req)) }

// ofItsPerson is req as a person's VM is asked it: in one there is one person, of
// one home, and its keeper, which runs for no home, knows them as their home does.
// So a disk's records name nobody's home, whichever keeper wrote them.
func ofItsPerson(req protocol.Request) protocol.Request {
	_, req.Athanor = locushomes.Of(req.Athanor)
	if req.Packs != nil {
		packs := *req.Packs
		_, packs.Athanor = locushomes.Of(packs.Athanor)
		req.Packs = &packs
	}
	return req
}

// ask sends req and waits within d for the answer naming its id.
func (l *guestLink) ask(req protocol.Request, d time.Duration) (guestAnswer, error) {
	return l.asked(req, d, l.send)
}

// asked is ask by send: what is asked of a VM only where it does not rest is
// offered to it (vm.Control.Offer).
func (l *guestLink) asked(req protocol.Request, d time.Duration, send func(protocol.Request) error) (guestAnswer, error) {
	ch := make(chan []byte, 1)
	l.mu.Lock()
	l.waiters[req.ID] = ch
	l.mu.Unlock()
	if err := send(req); err != nil {
		l.unexpect(req.ID)
		return guestAnswer{}, err
	}
	return l.wait(ch, req.ID, d)
}

// tell writes req to the guest after what was told it before, and never on
// its caller, which reads the requests of everyone's sessions: a guest that
// stops reading holds up its own person alone. failed runs if it is not
// written.
func (l *guestLink) tell(req protocol.Request, failed func()) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.told = append(l.told, func() {
		if l.send(req) != nil {
			failed()
		}
	})
	if len(l.told) > 1 {
		return
	}
	go func() {
		l.mu.Lock()
		defer l.mu.Unlock()
		for len(l.told) > 0 {
			send := l.told[0]
			l.mu.Unlock()
			send()
			l.mu.Lock()
			l.told = l.told[1:]
		}
	}()
}

// expectSpawn waits for the answer to the spawn of id, sp's: whatever spawn
// id it names is sp's in the guest from the line's reading on.
func (l *guestLink) expectSpawn(id string, sp *spawn) chan []byte {
	ch := make(chan []byte, 1)
	l.mu.Lock()
	l.waiters[id] = ch
	l.pending[id] = sp
	l.mu.Unlock()
	return ch
}

func (l *guestLink) unexpect(id string) {
	l.mu.Lock()
	delete(l.waiters, id)
	delete(l.pending, id)
	l.mu.Unlock()
}

// wait waits within d for the answer on ch.
func (l *guestLink) wait(ch chan []byte, id string, d time.Duration) (guestAnswer, error) {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case line := <-ch:
		return parseAnswer(line)
	case <-l.ended:
		l.unexpect(id)
		return guestAnswer{}, errors.New("its control connection ended")
	case <-timer.C:
		l.unexpect(id)
		return guestAnswer{}, fmt.Errorf("no answer within %s", d)
	}
}

// read reads the guest keeper's lines until the connection ends, then ends
// the link: its sessions end with it.
func (l *guestLink) read() {
	for {
		line, err := l.ctl.Next(time.Time{})
		if err != nil {
			if !errors.Is(err, io.EOF) && !errors.Is(err, net.ErrClosed) {
				l.s.log.Warn("a person's VM's control connection: %v", err)
			}
			break
		}
		if !l.dispatch(line) && !l.spend(len(line)+1, time.Now()) {
			l.s.loseMachine(l.m, fmt.Sprintf("its guest sent more lines that answer no request than its budget holds, %d bytes and %d a second", int(unansweredBurst), int(unansweredRate)))
			break
		}
	}
	l.s.mu.Lock()
	if l.m.link == l {
		l.m.link = nil
	}
	g, turn := l.m.vm, l.m.turn
	l.s.mu.Unlock()
	// A connection that ends with its VMM is the VM's end, said by the
	// VMM's group's counters: the end is waited for briefly.
	var memory *string
	var how vm.Ended
	ended, byKeeper := true, false
	select {
	case <-g.Done():
		how = g.HowEnded()
		memory, byKeeper = memoryOf(g.KilledFor()), how != vm.EndOwnExit
	case <-time.After(l.endWait):
		ended = false
	}
	l.s.mu.Lock()
	// Before its sessions are told: a start that follows on that is the next
	// VM's (machineFor). A VMM that ended for the VM's sleep, or that another
	// has followed, is not the VM's end.
	if ended && how != vm.EndSaved && l.m.turn == turn {
		l.m.ending = true
	}
	// What the keeper kills may take longer to clear than that.
	byKeeper = byKeeper || l.m.cut || !ended && l.m.lost
	l.s.mu.Unlock()
	l.end(memory, byKeeper)
}

// dispatch hands one guest line to the request or the session it names,
// and answers whether it was the answer a request waited for.
func (l *guestLink) dispatch(line []byte) bool {
	a, err := parseAnswer(line)
	if err != nil {
		return false
	}
	l.mu.Lock()
	if sp := l.pending[a.ID]; sp != nil && a.ID != "" && a.SpawnID != "" {
		delete(l.pending, a.ID)
		l.spawns[a.SpawnID] = sp
		l.s.mu.Lock()
		sp.guest = a.SpawnID
		l.s.mu.Unlock()
	}
	ch := l.waiters[a.ID]
	if ch != nil && a.ID != "" {
		delete(l.waiters, a.ID)
		delete(l.pending, a.ID)
	}
	var sp *spawn
	if a.ID == "" && a.SpawnID != "" {
		sp = l.spawns[a.SpawnID]
		if a.Type == "released" && sp != nil {
			delete(l.spawns, a.SpawnID)
			close(l.left)
			l.left = make(chan struct{})
		}
	}
	l.mu.Unlock()
	switch {
	case ch != nil:
		ch <- line
		return true
	case a.Type == protocol.TypeGiveWay:
		l.s.guestGivesWay(l, a.Place)
	case sp != nil && a.Type == protocol.TypeHostRefused:
		l.s.refusedHost(sp, a.RefusedHost)
	case sp != nil && (a.Type == "exited" || a.Type == "released"):
		select {
		case sp.guestEvents <- bytes.Clone(line):
		default:
		}
	}
	return false
}

// A guest's lines that answer no request (its sessions' exits and
// releases, refusals of a spawn it no longer holds, and any line it should
// not send) are held to a budget of bytes: a burst of one line at its bound,
// refilled at unansweredRate. A healthy guest's are a few hundred bytes
// each, its 32 sessions' at their busiest some tens of KiB a second; a guest
// past the budget is in no known state, and its VM ends as one that stops
// answering does. Variables its tests shorten.
var (
	unansweredBurst = float64(protocol.MaxLineBytes + 1)
	unansweredRate  = float64(64 << 10)
)

// spend charges n bytes of a line that answered no request to l's budget,
// at now, and answers whether the budget holds them.
func (l *guestLink) spend(n int, now time.Time) bool {
	if l.budgetAt.IsZero() {
		l.budget, l.budgetAt = unansweredBurst, now
	}
	l.budget = min(unansweredBurst, l.budget+now.Sub(l.budgetAt).Seconds()*unansweredRate)
	l.budgetAt = now
	l.budget -= float64(n)
	return l.budget >= 0
}

// end ends the link once: every session on it is lost to its guest.
func (l *guestLink) end(memory *string, byKeeper bool) {
	l.endOnce.Do(func() {
		_ = l.ctl.Close()
		l.mu.Lock()
		sessions := make([]*spawn, 0, len(l.spawns)+len(l.pending))
		for _, sp := range l.spawns {
			sessions = append(sessions, sp)
		}
		for _, sp := range l.pending {
			sessions = append(sessions, sp)
		}
		l.mu.Unlock()
		close(l.ended)
		for _, sp := range sessions {
			sp.gone(memory, byKeeper)
		}
	})
}
