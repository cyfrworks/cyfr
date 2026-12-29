// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// The first process puts a person's programs to rest and wakes them, as the
// host asks over vm.RestPort. Held, every spawn's processes are frozen where
// they are, the keeper and the relay running on; standing, the person's disk is
// synced and frozen too, and every connection of the host's may end. That is
// what is saved. Resumed, the machine is the same but for what must not be: its
// generator is seeded with what the host gives it, and says so, before a
// program runs again, or two resumes of one state would draw alike; its clock
// is set, and its card has the address its route has now.

// rests is what the first process keeps of it. The work is behind seams its
// tests replace.
type rests struct {
	mu sync.Mutex
	// id is the rest under way, "" for none, which stays until everything it
	// held goes on again. frozen says that the person's disk is, from its
	// freezing until its thaw is known; stands that the machine is ready to be
	// saved, seeded that it was seeded since, and tells that its disk and its
	// keeper go on since that.
	id                            string
	frozen, stands, seeded, tells bool
	// relay asks the role's relay, and memory is the memory's connection.
	relay  func(q vm.RestAsk) (vm.RestAnswer, error)
	memory *memoryHost

	freeze func(bool) error
	still  func(bool) error
	seed   func(entropy []byte) (drawn []byte, err error)
	clock  func(now time.Time) error
	card   func(n vm.Network) error
}

// restsOf is the first process's, of a person's machine.
func restsOf(relay *relayLink, memory *memoryHost) *rests {
	return &rests{relay: relay.ask, memory: memory, freeze: freezeWork, still: freezeDisk, seed: reseed,
		clock: func(now time.Time) error {
			ts := unix.NsecToTimespec(now.UnixNano())
			return unix.ClockSettime(unix.CLOCK_REALTIME, &ts)
		}, card: renewCard}
}

// serve answers the host's connections on listener, one at a time: a resume
// ends the one it was saved with, and the host makes the next.
func (r *rests) serve(listener int) {
	for {
		conn, err := acceptHost(listener)
		if err != nil {
			logf("the rest's port: %v", err)
			return
		}
		lines := vm.NewRestReader(conn)
		for {
			q, err := vm.ReadRestAsk(lines)
			if err != nil {
				break
			}
			line, _ := jsonLine(r.answer(q))
			if _, err := conn.Write(line); err != nil {
				break
			}
		}
		_ = conn.Close()
	}
}

// answer does what q asks where it is its turn. What it does and cannot finish
// it takes back, but for a machine resumed, whose end is the host's to make.
func (r *rests) answer(q vm.RestAsk) vm.RestAnswer {
	r.mu.Lock()
	defer r.mu.Unlock()
	a := vm.RestAnswer{Ask: q.Ask, ID: q.ID}
	refuse := func(err error) vm.RestAnswer {
		a.Refused = err.Error()
		return a
	}
	if q.ID == "" || q.Ask != vm.AskHold && q.ID != r.id {
		a.None = true
		return refuse(errors.New("that is no rest of this machine"))
	}
	switch q.Ask {
	case vm.AskHold:
		if r.id != "" {
			return refuse(errors.New("the machine is at rest already"))
		}
		r.id, r.stands, r.seeded, r.tells = q.ID, false, false, false
		err := r.freeze(true)
		if err == nil {
			_, err = r.relay(q)
		}
		if err != nil {
			_, rerr := r.relay(vm.RestAsk{Ask: vm.AskGo, ID: q.ID})
			terr := r.freeze(false)
			if rerr == nil && terr == nil {
				r.id = ""
			}
			return refuse(errors.Join(err, rerr, terr))
		}
	case vm.AskStreams:
		got, err := r.relay(q)
		if err != nil {
			return refuse(err)
		}
		a.Streams = got.Streams
	case vm.AskStand:
		if r.stands {
			return refuse(errors.New("it stands already"))
		}
		if err := r.still(true); err != nil {
			return refuse(err)
		}
		r.frozen = true
		if _, err := r.relay(q); err != nil {
			return refuse(errors.Join(err, r.thaw()))
		}
		r.memory.stand()
		r.stands = true
	case vm.AskSeed:
		n, err := networkOf(q)
		switch {
		case err != nil:
			return refuse(err)
		case !r.stands || r.seeded:
			return refuse(errors.New("it is not to be seeded now"))
		case len(q.Entropy) != vm.SeedBytes || q.Now <= 0:
			return refuse(errors.New("that is no seed"))
		}
		drawn, err := r.seed(q.Entropy)
		if err == nil {
			err = r.clock(time.Unix(0, q.Now))
		}
		if err == nil {
			err = r.card(n)
		}
		if err != nil {
			return refuse(err)
		}
		a.Drawn, a.Proof = drawn, vm.SeedProof(q.Entropy, q.ID, drawn)
		r.seeded = true
	case vm.AskTell:
		if !r.seeded {
			return refuse(errors.New("a machine resumed is seeded before its keeper goes on"))
		}
		if err := r.thaw(); err != nil {
			return refuse(err)
		}
		if _, err := r.relay(q); err != nil {
			return refuse(err)
		}
		r.tells = true
	case vm.AskGo:
		if q.Again && !r.tells {
			return refuse(errors.New("a machine resumed is seeded, and its keeper told what goes on, before its programs do"))
		}
		if q.Again {
			if err := r.memory.awaitAgain(time.Now().Add(againWait)); err != nil {
				return refuse(err)
			}
		}
		if _, err := r.relay(q); err != nil {
			return refuse(err)
		}
		if r.stands {
			r.memory.goOn()
		}
		if err := r.thaw(); err != nil {
			return refuse(err)
		}
		if err := r.freeze(false); err != nil {
			return refuse(err)
		}
		r.id, r.stands, r.seeded, r.tells = "", false, false, false
	default:
		return refuse(errors.New("it is not asked that"))
	}
	return a
}

// thaw has the person's disk take writes again where it was frozen: one that
// does not is frozen still, and thawed at the next ask that would have it go on.
func (r *rests) thaw() error {
	if !r.frozen {
		return nil
	}
	err := r.still(false)
	r.frozen = err != nil
	return err
}

// networkOf is the address and gateway q gives.
func networkOf(q vm.RestAsk) (vm.Network, error) {
	inner, ierr := netip.ParseAddr(q.Inner)
	gateway, gerr := netip.ParseAddr(q.Gateway)
	if ierr != nil || gerr != nil || !inner.Is4() || !gateway.Is4() {
		return vm.Network{}, fmt.Errorf("%q and %q are no address and gateway", q.Inner, q.Gateway)
	}
	return vm.Network{Inner: inner, Gateway: gateway}, nil
}

// freezeWait bounds the kernel's freezing of every process of a group.
const freezeWait = 5 * time.Second

// freezeWork freezes every spawn's processes, the group under which the
// guest's keeper makes each one's (package cgroup's work), or thaws them, and
// waits until the kernel says so.
func freezeWork(on bool) error { return freezeGroup(filepath.Join(keeperGroup, "work"), on) }

func freezeGroup(group string, on bool) error {
	value, want := "0", "frozen 0"
	if on {
		value, want = "1", "frozen 1"
	}
	if err := os.WriteFile(filepath.Join(group, "cgroup.freeze"), []byte(value), 0o644); err != nil {
		return err
	}
	for deadline := time.Now().Add(freezeWait); ; time.Sleep(time.Millisecond) {
		events, err := os.ReadFile(filepath.Join(group, "cgroup.events"))
		if err != nil {
			return err
		}
		if strings.Contains(string(events), want) {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("its programs' group does not say %q within %s", want, freezeWait)
		}
	}
}

// The filesystem's freeze and thaw (linux/fs.h), each an _IOWR('X', n, int).
const (
	fiFreeze = 0xc0045877
	fiThaw   = 0xc0045878
)

// freezeDisk has the person's filesystem write out all it holds and take
// nothing more, or take writes again.
func freezeDisk(on bool) error {
	f, err := os.Open(vm.GuestKeptRoot)
	if err != nil {
		return err
	}
	defer f.Close()
	request := uintptr(fiThaw)
	if on {
		request = fiFreeze
	}
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, f.Fd(), request, 0); errno != 0 {
		return fmt.Errorf("freezing the person's disk (%t): %w", on, errno)
	}
	return nil
}

// The generator's ioctls (linux/random.h).
const (
	rndAddEntropy = 0x40085203
	rndReseedCRNG = 0x5207
)

// reseed adds entropy to the kernel's generator, credited, has it seeded from
// that at once, and draws from it after.
func reseed(entropy []byte) ([]byte, error) {
	f, err := os.OpenFile("/dev/urandom", os.O_RDWR, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	// struct rand_pool_info: the bits it is credited, its bytes, the bytes.
	var info struct {
		bits, size int32
		buf        [vm.SeedBytes]byte
	}
	info.bits, info.size = int32(8*len(entropy)), int32(copy(info.buf[:], entropy))
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, f.Fd(), rndAddEntropy, uintptr(unsafe.Pointer(&info))); errno != 0 {
		return nil, fmt.Errorf("adding entropy: %w", errno)
	}
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, f.Fd(), rndReseedCRNG, 0); errno != 0 {
		return nil, fmt.Errorf("seeding the generator: %w", errno)
	}
	drawn := make([]byte, vm.SeedBytes)
	if _, err := unix.Getrandom(drawn, 0); err != nil {
		return nil, err
	}
	return drawn, nil
}

// renewCard gives the person's card the address of the route it has now. The
// card goes down first, which takes what the kernel knew by its last address
// with it, the translations of connections made then among them.
func renewCard(n vm.Network) error {
	s, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer unix.Close(s)
	req, err := unix.NewIfreq(pool.RouteLink)
	if err != nil {
		return err
	}
	if err := unix.IoctlIfreq(s, unix.SIOCGIFFLAGS, req); err != nil {
		return fmt.Errorf("the person's card: %w", err)
	}
	req.SetUint16(req.Uint16() &^ unix.IFF_UP)
	if err := unix.IoctlIfreq(s, unix.SIOCSIFFLAGS, req); err != nil {
		return fmt.Errorf("the person's card down: %w", err)
	}
	return guard.GuestLink(n.Inner, n.Gateway)
}

// relayLink is the first process's connection to the role's relay, the one it
// took its listeners over: a relay started since has its own.
type relayLink struct {
	mu    sync.Mutex
	conn  net.Conn
	lines *bufio.Reader
}

// set makes conn the relay's, and closes the last one's.
func (l *relayLink) set(conn net.Conn) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.conn != nil {
		_ = l.conn.Close()
	}
	l.conn, l.lines = conn, vm.NewRestReader(conn)
}

// relayWait bounds the relay's answer, past what it waits for itself.
const relayWait = 20 * time.Second

// ask asks the relay q.
func (l *relayLink) ask(q vm.RestAsk) (vm.RestAnswer, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.conn == nil {
		return vm.RestAnswer{}, errors.New("the relay does not run")
	}
	_ = l.conn.SetDeadline(time.Now().Add(relayWait))
	line, _ := jsonLine(q)
	_, err := l.conn.Write(line)
	var said []byte
	if err == nil {
		said, err = l.lines.ReadSlice('\n')
	}
	var a vm.RestAnswer
	if err == nil {
		err = json.Unmarshal(said, &a)
	}
	switch {
	case err != nil:
		return vm.RestAnswer{}, fmt.Errorf("the relay: %w", err)
	case a.Ask != q.Ask || a.ID != q.ID:
		return vm.RestAnswer{}, errors.New("the relay answered another question")
	case a.Refused != "":
		return vm.RestAnswer{}, errors.New(a.Refused)
	}
	return a, nil
}
