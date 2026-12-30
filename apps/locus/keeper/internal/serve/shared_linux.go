// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sort"
	"sync"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/stage"
)

// shared is what the sessions of one person share while any of them is
// open: a network, held by a process of the keeper's own (stage.NetworkArg)
// with the one route the guard made it, and a folder of temporary files on
// the person's disk. The first to start makes it (join), and the last to
// leave removes it (part). Its id, and so its folder, its group and its
// route's name, is never another's, so one being removed is nothing the
// next one meets.
type shared struct {
	id      string
	athanor string
	acct    Account
	folder  string
	// mu is held while it is made and while its holder is asked for a stage:
	// a holder that is slow holds up its own person's starts alone, never
	// the keeper's lock.
	mu     sync.Mutex
	made   bool
	holder *child
	start  *os.File
	// The rest is under the keeper's lock. group holds the holder, in the
	// pool's work. in are the sessions in it, by number. over says that
	// none starts in it any more: s.shared names it until then. route is as
	// a spawn's.
	group *cgroup.Group
	in    map[int]*spawn
	over  bool
	route *guard.Route
}

// holderBytes bounds a holder's memory, a few MiB in use: a process that
// does one thing.
const holderBytes = 64 << 20

// Files in one folder of temporary files are named by their process's
// number (a shell's $$, a lock, a socket), so two of a person's
// sessions must not begin with the same ones: each starts its own
// pidsApart past the one before, within pidSlots, which is under the
// kernel's least default pid_max. A session that has had more than pidsApart
// processes goes on into the next one's numbers, and one past pidSlots open
// at once begins where the first did: two processes may then have one
// number, and what names a file by it alone may meet the other's.
const (
	pidsApart = 500
	pidSlots  = 60
)

// join has sp share what its person's sessions do, made here for the
// first of them. One that ended while sp waited for it is left for the next.
func (s *server) join(sp *spawn, athanor string) error {
	for {
		h := s.enter(sp, athanor)
		h.mu.Lock()
		s.mu.Lock()
		over := h.over
		s.mu.Unlock()
		if !over && !h.made {
			if err := s.makeShared(h, sp.client); err != nil {
				s.mu.Lock()
				s.close(h)
				s.mu.Unlock()
				h.mu.Unlock()
				return fmt.Errorf("what the person's sessions share: %w", err)
			}
			h.made = true
			go s.watchHolder(h)
		}
		h.mu.Unlock()
		if !over {
			return nil
		}
		s.part(sp)
	}
}

// enter counts sp among the sessions of its person's shared, a new one
// where there is none, under the lowest number none of them has.
func (s *server) enter(sp *spawn, athanor string) *shared {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.shared == nil {
		s.shared = map[int]*shared{}
	}
	h := s.shared[sp.account.UID]
	if h == nil {
		id := randomHex(16)
		h = &shared{id: id, athanor: athanor, acct: sp.account, folder: s.cfg.Kept.SharedOf(athanor, id), in: map[int]*spawn{}}
		s.shared[sp.account.UID] = h
	}
	sp.slot = 0
	for h.in[sp.slot] != nil {
		sp.slot++
	}
	h.in[sp.slot] = sp
	sp.shared = h
	return h
}

// close has no other session start in h, and answers whether it is the
// first to; s.mu is held.
func (s *server) close(h *shared) bool {
	first := !h.over
	h.over = true
	if s.shared[h.acct.UID] == h {
		delete(s.shared, h.acct.UID)
	}
	return first
}

// lowest is the session of the lowest number in h, nil for none; the
// keeper's lock is held.
func (h *shared) lowest() *spawn {
	var low *spawn
	for _, sp := range h.in {
		if low == nil || sp.slot < low.slot {
			low = sp
		}
	}
	return low
}

// firstPID is the number sp's processes start past.
func (sp *spawn) firstPID() int { return sp.slot % pidSlots * pidsApart }

// makeShared makes h's folder, its holder's group, its holder and its route,
// in that order. What a failure leaves is removed as h is (removeShared).
func (s *server) makeShared(h *shared, c *client) error {
	if err := home.AsFileIDs(h.acct.UID, h.acct.GID, func() error { return home.MakeShared(h.folder) }); err != nil {
		return err
	}
	group, err := c.role.groups.Create(cgroup.SpawnName(h.id), holderBytes, cgroup.CPUPeriod)
	if err != nil {
		return err
	}
	s.mu.Lock()
	h.group = group
	s.mu.Unlock()
	var opened []*os.File
	defer func() {
		for _, f := range opened {
			_ = f.Close()
		}
	}()
	specR, specW, err := os.Pipe()
	if err != nil {
		return err
	}
	opened = append(opened, specR, specW)
	statusR, statusW, err := os.Pipe()
	if err != nil {
		return err
	}
	opened = append(opened, statusR, statusW)
	stageRoute, keeperRoute, err := keeperPair("route")
	if err != nil {
		return err
	}
	opened = append(opened, stageRoute, keeperRoute)
	stageStart, keeperStart, err := keeperPairOf(unix.SOCK_SEQPACKET, "start")
	if err != nil {
		return err
	}
	opened = append(opened, stageStart)
	h.start = keeperStart
	devnull, err := os.Open(os.DevNull)
	if err != nil {
		return err
	}
	opened = append(opened, devnull)
	holder, err := s.startSpace([]string{"cyfr-locus", "stage", stage.NetworkArg}, stage.NetworkAttr(),
		[]uintptr{devnull.Fd(), devnull.Fd(), devnull.Fd(), specR.Fd(), statusW.Fd(), stageStart.Fd(), stageRoute.Fd()}, h.acct, group)
	h.holder = holder
	if err != nil {
		return err
	}
	for _, f := range []*os.File{specR, statusW, stageStart, stageRoute} {
		_ = f.Close()
	}
	spec, err := json.Marshal(stage.Network{UID: h.acct.UID, GID: h.acct.GID})
	if err != nil {
		return err
	}
	if _, err := specW.Write(spec); err != nil {
		return err
	}
	_ = specW.Close()
	if _, err := s.admitRoute(keeperRoute, &h.route, c, func(netns, udp, tcp *os.File) (guard.Route, error) {
		return s.guard.Admit(h.id, h.athanor, guard.ReachIsland, nil, netns, udp, tcp)
	}); err != nil {
		// One that failed by itself said why; one still waiting never will.
		s.signalChild(holder, unix.SIGKILL)
		reason, _ := readStatus(statusR)
		return fmt.Errorf("%w %s", err, reason)
	}
	return nil
}

// watchHolder says once that h's holder ended before the last of its
// sessions. Those open go on, all of them: each is in the network and
// sees the folder by itself, and the route stands until the last of them
// has gone. The next to start makes another, and shares nothing with them.
func (s *server) watchHolder(h *shared) {
	<-h.holder.done
	s.mu.Lock()
	first, open := s.close(h), len(h.in)
	s.mu.Unlock()
	if first {
		s.log.Error("kept uid %d: the process that holds its sessions' network ended (%s); the %d open go on, and the next to start shares another", h.acct.UID, describeStatus(h.holder.status), open)
	}
}

// startShared starts a space's stage in the network of h, as the keeper's
// own child, and places it in group, as startStage does. A holder that does
// not answer is ended, so no later start takes a late answer for its own;
// one that answers a refusal refuses this start alone.
func (s *server) startShared(h *shared, files []uintptr, group *cgroup.Group) (*child, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	pid, err := stage.AskStart(h.start, files, time.Now().Add(stageTimeout))
	if err != nil {
		if !errors.As(err, new(stage.Refused)) {
			s.signalChild(h.holder, unix.SIGKILL)
			h.group.KillBy(time.Now())
		}
		return nil, fmt.Errorf("the process that holds the person's network: %w", err)
	}
	c, err := s.adopt(pid)
	if err != nil {
		return nil, err
	}
	return c, group.Add(pid)
}

// adopt takes the child pid, which another process started as the keeper's
// own, for one the reaper wakes a waiter of. One already reaped, as nobody's,
// is an error: it is a child of the keeper's no more, whatever has its
// number now.
func (s *server) adopt(pid int) (*child, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := unix.Waitid(unix.P_PID, pid, nil, unix.WEXITED|unix.WNOHANG|unix.WNOWAIT, nil); err != nil {
		return nil, fmt.Errorf("the stage %d ended before it was given its spec: %w", pid, err)
	}
	c := &child{pid: pid, done: make(chan struct{})}
	s.waiters[pid] = c
	return c, nil
}

// routed has sp's route be that of the network it shares, whose loss is then
// its own (guardLost), or answers the code it is refused with where the
// guard's connection has ended; s.mu is held.
func (s *server) routed(sp *spawn) (string, error) {
	r := sp.shared.route
	if s.lostRoutes[r.Conn] {
		return protocol.CodeGuardUnavailable, errors.New("the guard's connection ended with the route of the person's network")
	}
	sp.route = r
	return "", nil
}

// part has sp, whose processes are gone, share nothing any more; the last to
// part removes what was shared.
func (s *server) part(sp *spawn) {
	h := sp.shared
	s.mu.Lock()
	sp.route, sp.shared = nil, nil
	delete(h.in, sp.slot)
	last := len(h.in) == 0
	if last {
		s.close(h)
	}
	s.mu.Unlock()
	if last {
		s.removeShared(h)
	}
}

// removeShared removes h, which nobody is in: its holder, its route and its
// holder's group, whatever of them was made. Its folder goes after that
// (removeTemporary).
func (s *server) removeShared(h *shared) {
	if h.start != nil {
		_ = h.start.Close()
	}
	if h.holder != nil {
		s.signalChild(h.holder, unix.SIGKILL)
		<-h.holder.done
	}
	s.withdrawRoute(h.id, &h.route)
	if h.group != nil {
		// A stage its holder started and the keeper never took is in it still.
		h.group.KillBy(time.Now())
		if err := removeGroup(h.group); err != nil {
			s.log.Warn("kept uid %d: the group of its network's holder stays: %v", h.acct.UID, err)
		}
	}
	go s.removeTemporary(h)
}

// removeTemporary removes the folder of temporary files of h, after any
// other of its person's. A helper under their disk's uid does it, however
// long it takes, and nobody waits for it: their next session has a folder of
// its own. A retirement of the uid ends the helper with every process of it,
// and another then goes on with what is left; so each is started under the
// uid's lock, which a retirement holds. A disk that is being removed takes
// its folders along.
func (s *server) removeTemporary(h *shared) {
	defer s.lockIn(&s.clearings, h.athanor)()
	lock := s.keptLock(h.acct.UID)
	for {
		lock.Lock()
		s.mu.Lock()
		d := s.disks[h.athanor]
		stands := d != nil && d.UID == h.acct.UID && !d.Removing
		s.mu.Unlock()
		if !stands {
			lock.Unlock()
			return
		}
		c, result, err := s.startHomeHelper(h.acct, home.HelperSpec{Op: home.OpRemove, Path: h.folder, UID: h.acct.UID})
		lock.Unlock()
		if err == nil {
			_ = result.Close()
			<-c.done
			if c.status.Signaled() && c.status.Signal() == unix.SIGKILL {
				continue
			}
			if c.status.ExitStatus() == home.ExitDone {
				return
			}
			err = fmt.Errorf("home %s ended %s", home.OpRemove, describeStatus(c.status))
		}
		s.log.Warn("kept uid %d: some of its temporary files stay, and the keeper's next start tries again: %v", h.acct.UID, err)
		return
	}
}

// leftTemporary are the folders of temporary files that an earlier keeper
// left on the disks of the directory form, each as what one person's
// sessions shared. It is asked while nobody's session is open.
func (s *server) leftTemporary() (left []*shared) {
	if s.cfg.Kept == nil {
		return nil
	}
	s.mu.Lock()
	s.keptMaps()
	var disks []home.Disk
	for _, d := range s.disks {
		if d.Form == home.FormDirectory && !d.Removing {
			disks = append(disks, *d)
		}
	}
	s.mu.Unlock()
	sort.Slice(disks, func(i, j int) bool { return disks[i].UID < disks[j].UID })
	for _, d := range disks {
		acct := KeptAccount(d.UID)
		var folders []os.DirEntry
		err := home.AsFileIDs(acct.UID, acct.GID, func() (err error) {
			folders, err = os.ReadDir(s.cfg.Kept.SharedRoot(d.Athanor))
			return err
		})
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			s.log.Warn("kept uid %d: the temporary files an earlier keeper left stay: %v", d.UID, err)
		}
		for _, f := range folders {
			left = append(left, &shared{id: f.Name(), athanor: d.Athanor, acct: acct, folder: s.cfg.Kept.SharedOf(d.Athanor, f.Name())})
		}
	}
	return left
}
