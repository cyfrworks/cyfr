// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/vm"
)

// A person's VM holds what its host's keeper has let it: the first process
// asks for more over vm.MemoryPort before its programs need it and gives
// back what they no longer do, and holds the keeper's group to the answer.
// The group's memory.high is an alarm, a little beyond what is held:
// programs that pass it are slowed at once and this process woken, which
// lifts it, as far as what the machine may hold, and asks for more. So a
// program that takes memory faster than an answer comes is slowed for that
// moment and not ended. Only where the host has no room, and no more than a
// little file cache is left to give way, is what the machine may hold a
// memory.max, at which the kernel ends the largest program.
//
// The file cache a drop could take is no part of what a machine needs: on
// the host it is memory that no one can take back, of files the disk gives
// again. So nothing is asked for it, and the alarm, which it does not lift,
// is where the kernel takes it back at the latest.
//
// What it may hold and what is plugged are apart: programs size themselves
// by the memory they see, so the host shows them more than they may touch.
//
// What the machine's balloon holds (vm.Machine.Inflate) is the host's, and no
// part of what is plugged here until it is given back: the kernel still counts
// it in MemTotal, since the balloon empties itself where a process would be
// ended (deflate_on_oom), and taken as memory in use it would be asked for
// again.
const (
	// alarmAhead is how far beyond what is held the alarm is, what a fast
	// program takes while an ask is answered, and so where the kernel begins
	// to take the group's file cache back.
	alarmAhead = vm.GuestAlarmBytes
	// askAhead is the least an ask is beyond what is held, or a quarter of
	// that where it is more, so a large program asks no oftener than a
	// small one. What stays unused is given back to askAhead.
	askAhead = 384 << 20
	// askStep is what an ask is rounded up to, and spare what may lie unused
	// beyond askAhead before it is given back, after calmTicks of it.
	askStep   = 64 << 20
	spare     = 128 << 20
	calmTicks = 3
	// leastGroup is the least bound the group is given.
	leastGroup = 64 << 20

	memoryTick = time.Second
	// plugPoll is how often what is plugged is read while a program waits
	// for it.
	plugPoll = time.Millisecond

	unbounded = math.MaxUint64
)

// memory is what a person's VM may hold.
type memory struct {
	// ceiling is the most it may ever hold, and reserved what of its
	// memory the kernel took before MemTotal.
	ceiling, reserved uint64
	// room is what it may hold, by the host's last line, and asked an ask
	// not yet answered, 0 for none.
	room, asked uint64
	// wall is what the group is held to since the host refused the machine
	// more, 0 while it did not. It is set at a refusal alone: MemFree falls
	// by up to 128 MiB for a moment while free pages are reported to the
	// host, and a bound that followed it would end a program for that.
	wall uint64
	calm int
}

// held is one reading: MemTotal less what the balloon holds, MemFree, the
// keeper's group's own, and the file cache a drop could take (droppable).
type held struct{ total, free, group, cache uint64 }

func (h held) used() uint64 { return h.total - min(h.free, h.total) }

// needs is what is held but for the file cache. Where a program maps tmpfs
// pages, as much file cache is counted as held (droppable), and asked for.
func (h held) needs() uint64 { return h.used() - min(h.cache, h.used()) }

// in is the group's part of machine bytes: all but what lies outside it.
func (h held) in(machine uint64) uint64 {
	outside := h.used() - min(h.group, h.used())
	return max(machine-min(outside, machine), leastGroup)
}

// bounds are the group's memory.high and memory.max.
type bounds struct{ high, max uint64 }

// step is what one reading asks for: the group's bounds, more or less of
// the host (0 for nothing), and whether a program waits for memory the host
// has let it hold and not yet plugged. tick says a second has passed.
func (m *memory) step(h held, tick bool) (b bounds, ask uint64, plugging bool) {
	needs := h.needs()
	whole := h.total+m.reserved+askStep > m.ceiling
	plugged := vm.GuestPlugged(h.total)
	short := needs+alarmAhead > m.room && m.room < m.ceiling
	b.max = h.in(h.total - min(h.total, guestReserve))
	switch {
	case short && m.wall > 0 && h.cache <= cacheFloor:
		b.high, b.max = unbounded, min(b.max, m.wall)
	default:
		top := needs + alarmAhead
		if !whole {
			top = min(top, plugged)
			plugging = needs+alarmAhead > plugged
		}
		if m.room < m.ceiling {
			top = min(top, m.room)
		}
		b.high = h.in(top)
	}
	if !short {
		m.wall = 0
	}
	if m.asked > 0 {
		return b, 0, plugging
	}
	up := func(n uint64) uint64 { return min((n+askStep-1)/askStep*askStep, m.ceiling) }
	switch least := up(needs + askAhead); {
	case short && (m.wall == 0 || tick):
		m.asked = up(needs + max(askAhead, needs/4))
	case short || !tick:
	case least+spare >= m.room:
		m.calm = 0
	default:
		if m.calm++; m.calm >= calmTicks {
			m.asked = least
		}
	}
	return b, m.asked, plugging
}

// answered is the host's line: what the machine may hold from now, h being
// what it holds. An ask for more that brought none is a refusal: the group
// is held to what the machine may hold, or to a little more than it holds
// where that is more, since a refusal takes nothing already held. Refused
// again, it is held to no more than before for what it has come to hold
// since, or a program that grows slowly would never be stopped; what the
// machine may hold is read anew, since MemFree may have been low before.
func (m *memory) answered(room uint64, h held) {
	if m.asked > m.room && room <= m.room {
		wall := h.group + 16<<20
		if m.wall > 0 {
			wall = min(wall, m.wall)
		}
		m.wall = max(h.in(m.room), wall)
	} else {
		m.wall = 0
	}
	m.room, m.asked, m.calm = room, 0, 0
}

// memoryHost is the host's end of what the machine may hold: one connection for
// the guest's life, but where the machine is saved and resumed, which ends it
// and has the host make another (rests).
type memoryHost struct {
	accept func() (io.ReadWriteCloser, error)
	mu     sync.Mutex
	// standing says its end is not the machine's, and fresh that another was
	// made since.
	standing, fresh bool
}

func newMemoryHost(accept func() (io.ReadWriteCloser, error)) *memoryHost {
	return &memoryHost{accept: accept}
}

func (h *memoryHost) stand() {
	h.mu.Lock()
	h.standing, h.fresh = true, false
	h.mu.Unlock()
}

func (h *memoryHost) goOn() {
	h.mu.Lock()
	h.standing = false
	h.mu.Unlock()
}

// again is the connection made in the place of one that ended for err: err
// itself where that was the end.
func (h *memoryHost) again(err error) (io.ReadWriteCloser, error) {
	h.mu.Lock()
	standing := h.standing
	h.mu.Unlock()
	if !standing {
		return nil, err
	}
	conn, err := h.accept()
	if err == nil {
		h.mu.Lock()
		h.fresh = true
		h.mu.Unlock()
	}
	return conn, err
}

// awaitAgain waits until deadline for a connection made since it stood.
func (h *memoryHost) awaitAgain(deadline time.Time) error {
	for {
		h.mu.Lock()
		fresh := h.fresh
		h.mu.Unlock()
		if fresh {
			return nil
		}
		if !time.Now().Before(deadline) {
			return errors.New("the memory's connection was not made again")
		}
		time.Sleep(time.Millisecond)
	}
}

// fromHost is what one connection of the host's brings: a line, or its end.
type fromHost struct {
	room uint64
	err  error
}

// readHost reads the lines of conn until its end, which is the last it brings.
func readHost(conn io.Reader) <-chan fromHost {
	said := make(chan fromHost)
	go func() {
		r := vm.NewMemoryLines(conn)
		for {
			mib, err := r.Next()
			if err != nil {
				said <- fromHost{err: fmt.Errorf("the host's line: %w", err)}
				return
			}
			said <- fromHost{room: uint64(mib) << 20}
		}
	}()
	return said
}

// keepMemory holds a person's VM to what its host lets it, for the guest's
// life: over the host's connection, by the keeper's group's bounds. It
// answers only when it cannot, which ends the machine: a guest that no
// longer asks would hold what its host has given to others.
func keepMemory(host *memoryHost, ceiling, reserved uint64) error {
	conn, err := host.accept()
	if err != nil {
		return err
	}
	said, failed := readHost(conn), make(chan error, 1)
	m := &memory{ceiling: ceiling, reserved: reserved}
	first := <-said
	if first.err != nil {
		return first.err
	}
	m.room = first.room
	alarm := make(chan struct{}, 1)
	go func() { failed <- watchAlarm(filepath.Join(keeperGroup, "memory.events.local"), alarm) }()
	// ended goes on over another connection where this one's end, for err, is
	// not the machine's: what was asked over the last is asked anew.
	ended := func(err error) error {
		_ = conn.Close()
		if conn, err = host.again(err); err != nil {
			return err
		}
		said, m.asked = readHost(conn), 0
		return nil
	}
	var set bounds
	next := time.Now().Add(memoryTick)
	tick := false
	for {
		h, err := holds()
		if err != nil {
			return err
		}
		b, ask, plugging := m.step(h, tick)
		// Raised before anything else, so what the alarm slowed goes on.
		if b.high != set.high {
			if err := bound("memory.high", b.high); err != nil {
				return err
			}
		}
		if b.max != set.max {
			if err := bound("memory.max", b.max); err != nil {
				return err
			}
		}
		set = b
		if ask > 0 {
			// A connection that has ended says so below.
			_, _ = conn.Write(vm.MemoryLine(int(ask >> 20)))
		}
		wait := time.Until(next)
		if plugging {
			wait = min(wait, plugPoll)
		}
		timer := time.NewTimer(wait)
		select {
		case <-alarm:
		case <-timer.C:
		case line := <-said:
			if line.err != nil {
				if err := ended(line.err); err != nil {
					return err
				}
				break
			}
			if h, err = holds(); err != nil {
				return err
			}
			m.answered(line.room, h)
		case err := <-failed:
			return err
		}
		timer.Stop()
		if tick = !time.Now().Before(next); tick {
			next = time.Now().Add(memoryTick)
			if err := fault(); err != nil {
				return err
			}
		}
	}
}

// fault takes one page and lets it go, which counts one minor fault. The
// host's keeper reads that count with the rest of what the balloon's driver
// says (vm.GuestMemory), and takes nothing more from a guest whose word stands
// still: with this one goes a sign, each second, that the guest runs, however
// little else happens in it.
func fault() error {
	page, err := unix.Mmap(-1, 0, os.Getpagesize(), unix.PROT_READ|unix.PROT_WRITE, unix.MAP_PRIVATE|unix.MAP_ANONYMOUS)
	if err != nil {
		return fmt.Errorf("a page to fault: %w", err)
	}
	page[0] = 1
	if err := unix.Munmap(page); err != nil {
		return fmt.Errorf("the page faulted: %w", err)
	}
	return nil
}

// bound writes one of the keeper's group's bounds.
func bound(file string, n uint64) error {
	value := "max"
	if n != unbounded {
		value = strconv.FormatUint(n, 10)
	}
	return os.WriteFile(filepath.Join(keeperGroup, file), []byte(value), 0o644)
}

// alarmRest is the least time between two alarms: a group held at a wall
// counts one for every page it is refused.
const alarmRest = 5 * time.Millisecond

// watchAlarm tells alarm of each change of the group's own event counts,
// the group's passing of memory.high among them.
func watchAlarm(events string, alarm chan<- struct{}) error {
	fd, err := unix.Open(events, unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	buf := make([]byte, 512)
	for {
		// A read is what a next change is told from.
		if _, err := unix.Pread(fd, buf, 0); err != nil {
			return fmt.Errorf("the memory's events: %w", err)
		}
		if _, err := unix.Poll([]unix.PollFd{{Fd: int32(fd), Events: unix.POLLPRI}}, -1); err != nil {
			if err == unix.EINTR {
				continue
			}
			return fmt.Errorf("the memory's events: %w", err)
		}
		select {
		case alarm <- struct{}{}:
		default:
		}
		time.Sleep(alarmRest) // a rest between alarms, not a wait for an event
	}
}

// holds reads what the guest holds now.
func holds() (held, error) {
	stat, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return held{}, err
	}
	raw, err := os.ReadFile(filepath.Join(keeperGroup, "memory.current"))
	if err != nil {
		return held{}, err
	}
	group, err := strconv.ParseUint(strings.TrimSpace(string(raw)), 10, 64)
	if err != nil {
		return held{}, fmt.Errorf("the keeper's memory.current: %w", err)
	}
	return heldOf(stat, group)
}

// heldOf is a reading of stat, a /proc/meminfo, and of the group's own.
func heldOf(stat []byte, group uint64) (held, error) {
	info, err := meminfoOf(stat, "MemTotal", "MemFree", "Balloon")
	if err != nil {
		return held{}, err
	}
	cache, err := droppable(stat)
	if err != nil {
		return held{}, err
	}
	total := info["MemTotal"]
	return held{total: total - min(info["Balloon"], total), free: info["MemFree"], group: group, cache: cache}, nil
}

// bootSized are what the kernel sizes once, by the memory it boots with,
// and a person's programs meet: the files a person's programs may watch,
// the threads the guest may run and the pages its connections may hold.
var bootSized = []string{"fs/inotify/max_user_watches", "kernel/threads-max", "net/ipv4/tcp_mem"}

// sizeToCeiling sets what the kernel sized by total, the memory it booted
// with, as it would for ceiling, and has it grant a mapping larger than
// what is plugged now: the memory comes as the mapping is touched.
func sizeToCeiling(total, ceiling uint64) error {
	if err := os.WriteFile("/proc/sys/vm/overcommit_memory", []byte("1"), 0o644); err != nil {
		return err
	}
	for _, name := range bootSized {
		path := filepath.Join("/proc/sys", name)
		raw, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		sized, err := scaled(string(raw), total, ceiling)
		if err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
		if err := os.WriteFile(path, []byte(sized), 0o644); err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
	}
	return nil
}

// scaled is each number of values times ceiling over total.
func scaled(values string, total, ceiling uint64) (string, error) {
	fields := strings.Fields(values)
	for i, f := range fields {
		n, err := strconv.ParseUint(f, 10, 32)
		if err != nil {
			return "", err
		}
		fields[i] = strconv.FormatUint(n*(ceiling>>20)/(total>>20), 10)
	}
	return strings.Join(fields, " "), nil
}
