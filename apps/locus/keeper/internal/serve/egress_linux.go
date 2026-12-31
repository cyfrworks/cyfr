// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/stage"
)

// resolveTimeout bounds the resolution of one spawn's hosts.
const resolveTimeout = 10 * time.Second

var (
	// guardSuccessorTimeout bounds the keeper's wait for its lost guard's
	// successor (awaitGuard): Docker's longest delay between a container's
	// restarts, a minute, and the guard's own start.
	guardSuccessorTimeout = 90 * time.Second
	// guardRetryInterval is how often the wait dials the guard again.
	guardRetryInterval = 25 * time.Millisecond
)

// lookupHost answers a host's addresses: the resolver of the keeper's own
// namespace, or the one it is given (Config.Resolver, resolverAt).
var lookupHost = func(ctx context.Context, host string) ([]netip.Addr, error) {
	return net.DefaultResolver.LookupNetIP(ctx, "ip", host)
}

// resolverAt answers a host's addresses from the resolver at addr alone.
func resolverAt(addr string) func(context.Context, string) ([]netip.Addr, error) {
	r := &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(ctx, network, addr)
	}}
	return func(ctx context.Context, host string) ([]netip.Addr, error) { return r.LookupNetIP(ctx, "ip", host) }
}

// resolveHosts answers a spawn's hosts with the addresses each names, at
// this moment and only now, both in order: every host must resolve to an
// address, and an address is taken unmapped and without a zone, once for
// each host that names it. It answers the code a spawn is refused with when
// it cannot.
func resolveHosts(hosts []string) ([]guard.Host, string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), resolveTimeout)
	defer cancel()
	out, total := make([]guard.Host, 0, len(hosts)), 0
	for _, host := range hosts {
		addrs, err := lookupHost(ctx, host)
		if err == nil && len(addrs) == 0 {
			err = errors.New("no address")
		}
		if err != nil {
			return nil, protocol.CodeHostsUnresolved, fmt.Errorf("host %s resolves to no address: %w", host, err)
		}
		h := guard.Host{Name: host}
		for _, a := range addrs {
			h.Addresses = append(h.Addresses, a.Unmap().WithZone("").String())
		}
		slices.Sort(h.Addresses)
		h.Addresses = slices.Compact(h.Addresses)
		total += len(h.Addresses)
		out = append(out, h)
	}
	slices.SortFunc(out, func(a, b guard.Host) int { return strings.Compare(a.Name, b.Name) })
	if total > guard.MaxAddresses {
		return nil, protocol.CodeBadRequest, fmt.Errorf("the hosts resolve to %d addresses, more than the guard admits (%d)", total, guard.MaxAddresses)
	}
	return out, "", nil
}

// routeGuard is the island's guard as the keeper speaks to it:
// *guard.Client in production.
type routeGuard interface {
	Admit(spawnID, whose, reach string, hosts []guard.Host, netns, udp, tcp *os.File) (guard.Route, error)
	AdmitRole(spawnID string, port uint16, private bool, netns, udp, tcp *os.File) (guard.Route, error)
	// AdmitMachine and Change are a person's VM's route's
	// (machine_linux.go): its admit, from its VMM's space's four
	// descriptors, and a change of what it allows.
	AdmitMachine(spawnID, whose string, uid int, reach string, hosts []guard.Host, netns, udp, tcp, nl *os.File) (guard.Machine, error)
	Change(spawnID string, r guard.Route, reach string, hosts []guard.Host) error
	Clear(spawnID string, r guard.Route) error
	// Live reports whether r's connection is the live one at this instant,
	// not closed behind anything that waits unread on it.
	Live(r guard.Route) bool
	// Heard returns once what the guard has said until now was handed on.
	Heard()
	// Machines is why the guard of the last hello routes no person's VM,
	// "" where it routes them or before any hello (guard.Client.Machines).
	// It takes the client's lock, so it is read outside the keeper's.
	Machines() string
}

// egress is what a routed spawn may reach, read from its request before it
// starts: the island's rule, or exactly its hosts, each with its addresses.
type egress struct {
	listed bool
	hosts  []guard.Host
}

// spawnEgress resolves a routed spawn's hosts, or answers the code it is
// refused with.
func (s *server) spawnEgress(req *protocol.Request) (egress, string, error) {
	if req.Hosts == nil {
		return egress{}, "", nil
	}
	hosts, code, err := resolveHosts(req.Hosts)
	if err != nil {
		return egress{}, code, err
	}
	return egress{listed: true, hosts: hosts}, "", nil
}

// admitSpawn has the guard make the route of a routed spawn, the athanor
// whose's (admitRoute): the island's rule, or exactly its hosts.
func (s *server) admitSpawn(sp *spawn, whose string, route *os.File, e egress) (string, error) {
	reach := guard.ReachIsland
	if e.listed {
		reach = guard.ReachHosts
	}
	return s.admitRoute(route, &sp.route, sp.client, func(netns, udp, tcp *os.File) (guard.Route, error) {
		return s.guard.Admit(sp.id, whose, reach, e.hosts, netns, udp, tcp)
	})
}

// admitRoute takes the descriptors a routed stage handed up on route (its
// network namespace and two name sockets) and has the guard make the
// space's route with them (admit). A route the guard said admitted is held
// in held, whatever follows, for the space's end or its starter's failure
// path to withdraw. Only while its connection has not ended since is the
// stage told to go on: anything else refuses the space, and the stage, which
// waits for that word before it executes anything, is killed by its
// starter's failure path. A spawn's stage is told only while owner, its
// role's client, owns it (owns); a role's own start (owner nil) only while
// the keeper's end has not begun.
func (s *server) admitRoute(route *os.File, held **guard.Route, owner *client, admit func(netns, udp, tcp *os.File) (guard.Route, error)) (string, error) {
	if err := route.SetReadDeadline(time.Now().Add(stageTimeout)); err != nil {
		return protocol.CodeInternal, fmt.Errorf("the stage's route socket: %w", err)
	}
	files, err := receiveRoute(route)
	if err != nil {
		return protocol.CodeExecFailed, fmt.Errorf("the stage's route descriptors: %w", err)
	}
	defer func() {
		for _, f := range files {
			_ = f.Close()
		}
	}()
	r, err := admit(files[0], files[1], files[2])
	if err != nil {
		return protocol.CodeGuardUnavailable, fmt.Errorf("its route was not made: %w", err)
	}
	// The admitted counts only while its connection is the live one at the
	// instant the command is released: both are decided under s.mu, which
	// the connection's end (guardLost) takes too, so either the end comes
	// first and the space is refused, or the route is recorded first and
	// the end kills the space.
	s.mu.Lock()
	defer s.mu.Unlock()
	*held = &r
	if s.lostRoutes[r.Conn] || !s.guard.Live(r) {
		return protocol.CodeGuardUnavailable, errors.New("the guard's connection ended as its route was admitted")
	}
	if owner != nil && !s.owns(owner) || owner == nil && s.closing.Load() {
		return protocol.CodeInternal, errNotOwned
	}
	if err := route.SetWriteDeadline(time.Now().Add(stageTimeout)); err != nil {
		return protocol.CodeInternal, fmt.Errorf("the stage's route socket: %w", err)
	}
	if _, err := route.Write([]byte{stage.RouteGo}); err != nil {
		return protocol.CodeExecFailed, fmt.Errorf("telling the stage its route is made: %w", err)
	}
	return "", nil
}

// receiveRoute reads the one message of a routed stage: its network
// namespace, its UDP and its TCP name socket.
func receiveRoute(route *os.File) ([]*os.File, error) {
	fds, err := stage.ReceiveDescriptors(route, guard.AdmitDescriptors)
	if err != nil {
		return nil, err
	}
	return []*os.File{os.NewFile(uintptr(fds[0]), "netns"), os.NewFile(uintptr(fds[1]), "names-udp"), os.NewFile(uintptr(fds[2]), "names-tcp")}, nil
}

// unclearedRoute is a withdrawn route the guard has not yet said cleared,
// the hold it was withdrawn from (at) and where its holder holds it, which
// lets that hold go once the guard does, and never one taken since.
type unclearedRoute struct {
	route guard.Route
	at    *guard.Route
	held  **guard.Route
}

// withdrawRoute has the guard withdraw a space's route, held in held under
// its id, once its processes are gone: a retiring spawn's, an ended role
// process's or an ended VM's. The route stays the keeper's, held in held,
// until the guard says cleared, or its connection has ended (the guard's
// own rule withdraws every route made over it): one the guard refuses is
// asked again at each sweep (retryClears), which lets held go once it is
// cleared, and nothing counts it cleared before. A person's VM is released
// only once its route is let go (finishMachine), by the sweep's clear too.
func (s *server) withdrawRoute(id string, held **guard.Route) {
	s.mu.Lock()
	r := *held
	gone := r != nil && s.lostRoutes[r.Conn]
	s.mu.Unlock()
	if r == nil {
		return
	}
	if !gone {
		if err := s.guard.Clear(id, *r); err != nil && !errors.Is(err, guard.ErrConnectionGone) {
			s.log.Warn("space %s: its route is not yet withdrawn, and is asked again: %v", id, err)
			s.mu.Lock()
			if s.uncleared == nil {
				s.uncleared = map[string]unclearedRoute{}
			}
			s.uncleared[id] = unclearedRoute{route: *r, at: r, held: held}
			s.mu.Unlock()
			return
		}
	}
	s.mu.Lock()
	*held = nil
	s.mu.Unlock()
}

// retryClears asks the guard again for every route it has not yet said
// cleared, and forgets one only once it has, or once its connection ended:
// then its holder's hold on it is let go too.
func (s *server) retryClears() {
	s.mu.Lock()
	todo := make(map[string]unclearedRoute, len(s.uncleared))
	for id, u := range s.uncleared {
		todo[id] = u
	}
	s.mu.Unlock()
	for id, u := range todo {
		s.mu.Lock()
		gone := s.lostRoutes[u.route.Conn]
		s.mu.Unlock()
		if !gone {
			if err := s.guard.Clear(id, u.route); err != nil && !errors.Is(err, guard.ErrConnectionGone) {
				s.log.Warn("spawn %s: its route is still not withdrawn: %v", id, err)
				continue
			}
		}
		s.mu.Lock()
		delete(s.uncleared, id)
		if *u.held == u.at {
			*u.held = nil
		}
		s.mu.Unlock()
	}
}

// hostRefused is the guard client's word that the space of spawnID asked for a
// host by name and does not reach it. A route of no spawn's, a role's or a VM's,
// is not held to hosts of its own.
func (s *server) hostRefused(spawnID string, refused protocol.RefusedHost) {
	s.mu.Lock()
	sp := s.routing[spawnID]
	s.mu.Unlock()
	if sp != nil {
		s.refusedHost(sp, refused)
	}
}

// refusedHost records what the guard said that sp does not reach, or its
// guest's keeper, which is trusted for no more than the guard says: each host
// once, guard.MaxUnreached at most.
func (s *server) refusedHost(sp *spawn, refused protocol.RefusedHost) {
	s.mu.Lock()
	defer s.mu.Unlock()
	same := func(told protocol.RefusedHost) bool { return told.Host == refused.Host }
	if !refused.Valid() || len(sp.refusedHosts) == guard.MaxUnreached || slices.ContainsFunc(sp.refusedHosts, same) {
		return
	}
	sp.refusedHosts = append(sp.refusedHosts, refused)
	s.tellRefusedLocked(sp)
}

// announce sends the spawned of sp, which names it to its role, and then each
// host it was refused by then. From here on each is told as it is met.
func (s *server) announce(sp *spawn, spawned protocol.Spawned) {
	s.send(sp.client, spawned)
	s.mu.Lock()
	defer s.mu.Unlock()
	sp.hostsTold = true
	s.tellRefusedLocked(sp)
}

func (s *server) tellRefusedLocked(sp *spawn) {
	if !sp.hostsTold {
		return
	}
	for _, refused := range sp.refusedHosts[sp.toldHosts:] {
		sp.client.queue(protocol.NewHostRefused(sp.id, refused))
	}
	sp.toldHosts = len(sp.refusedHosts)
}

// guardLost is the guard client's word that connection conn has ended: the
// guard withdraws every route made over it, or has lost them with its
// namespace, and every space routed over it is killed here, before the
// client may dial again, so none outlives the guard that held its route. A
// space whose admit was answered over conn and not yet recorded is refused
// at its recording (admitRoute). The spawns end as every killed spawn does:
// their leaders' exits retire them. A role process routed over conn ends
// the keeper, every role and spawn with it, and no role runs while another
// guard is dialled: the keeper's exit waits for the guard's successor
// (awaitGuard), so its container starts again behind it.
func (s *server) guardLost(conn uint64) {
	s.mu.Lock()
	if s.lostRoutes == nil {
		s.lostRoutes = map[uint64]bool{}
	}
	s.lostRoutes[conn] = true
	var routed []*spawn
	for _, sp := range s.routing {
		if sp.route != nil && sp.route.Conn == conn {
			routed = append(routed, sp)
		}
	}
	// A network a person's sessions share whose route was over conn has
	// none now: the next of them to start makes another (shared_linux.go).
	for _, h := range s.shared {
		if h.route != nil && h.route.Conn == conn {
			s.close(h)
		}
	}
	// A role's start whose route is admitted counts as the role, from
	// before its command is released until it stands (publishRole).
	var roles []*role
	for _, r := range s.roles {
		for _, c := range []*client{r.client, r.starting} {
			if c != nil && c.route != nil && c.route.Conn == conn {
				roles = append(roles, r)
				break
			}
		}
	}
	// A person's VM routed over conn ends at once: the VMM's group is
	// killed, every session in it with it, before the client dials again.
	// Its end has begun, so nothing asks it to end after (endMachines).
	machines := s.machineRoutes(conn)
	for _, m := range machines {
		m.ending, m.cut = true, true
		m.wake()
	}
	// No role starts again from here, nor any spawn: the end is marked in
	// the critical section every start's last check takes (owns).
	if len(roles) > 0 {
		s.closing.Store(true)
	}
	s.mu.Unlock()
	for _, m := range machines {
		if !killMachineGroup(m) {
			s.log.Error("a person's VM's group outlived its kill after the guard's connection ended; the keeper ends")
			s.exitKeeper(ExitLost)
			return
		}
		go m.vm.Kill()
	}
	if len(machines) > 0 {
		s.log.Warn("egress: the guard's connection %d ended; %d people's VMs are killed", conn, len(machines))
	}
	if len(roles) > 0 {
		// The keeper's end, and why, are said and recorded before the roles
		// are killed: their end is what serve's loop sees, and it then ends
		// for this reason and with its code, every time. The VMs above are
		// killed first, so the line that says so comes before this one.
		s.log.Error("egress: the guard's connection %d ended under the routes of roles %s; the keeper ends", conn, roleNames(roles))
		s.lostGuard.Store(true)
		s.end(ExitLost)
		for _, r := range roles {
			if !r.leaf.KillBy(time.Now()) {
				s.log.Error("role %s: processes outlived its group's kill after the guard's connection ended", r.spec.Name)
				r.leaf.KillBy(time.Now())
				s.exitKeeper(ExitLost)
				return
			}
		}
		if s.rolesKilled != nil {
			s.rolesKilled()
		}
	}
	if len(routed) == 0 {
		return
	}
	// The group's kill (cgroup.kill, the deadline already passed) takes
	// every process of each space at once and answers, from the group's own
	// listing, whether the group is empty within its bound. Only when every
	// group is: the client dials again once this returns. A space that
	// outlives it ends the keeper at once, without awaitGuard's wait, and
	// the container's end takes it, so no routed space of a lost guard runs
	// while another is dialled.
	var wg sync.WaitGroup
	var survived atomic.Bool
	for _, sp := range routed {
		wg.Add(1)
		go func(sp *spawn) {
			defer wg.Done()
			s.mu.Lock()
			s.endLeader(sp, 0)
			s.mu.Unlock()
			if !s.killGroup(sp) {
				survived.Store(true)
				s.log.Error("spawn %s: processes outlived its group's kill after the guard's connection ended", sp.id)
			}
		}(sp)
	}
	wg.Wait()
	if survived.Load() {
		// What ends a space the keeper leaves behind is the kernel's own
		// group kill, written here as the keeper's last act: cgroup.kill
		// sends SIGKILL to every process of the group at once, and one the
		// kernel holds in an uninterruptible wait dies as it leaves it.
		// Inside a container the container's end then takes every process
		// too; on bare Linux nothing else would, so this kill is the end.
		for _, sp := range routed {
			if sp.group != nil {
				sp.group.KillBy(time.Now())
			}
		}
		s.log.Error("egress: a routed space of the guard's lost connection %d still ran; its group is killed and the keeper ends, so none runs while another guard is dialled", conn)
		s.exitKeeper(ExitLost)
		return
	}
	s.log.Warn("egress: the guard's connection %d ended; its %d routed spaces are killed", conn, len(routed))
}

// killGroup kills every process of sp's group at once and answers whether
// the group is empty, as its own listing says, within the kill's bound.
func (s *server) killGroup(sp *spawn) bool {
	if s.groupKilled != nil {
		return s.groupKilled(sp)
	}
	if sp.group == nil {
		return true
	}
	if sp.group.KillBy(time.Now()) {
		return true
	}
	// A group its retirement removed meanwhile holds nothing: its removal
	// waited for its last process.
	_, err := sp.group.Procs()
	return errors.Is(err, os.ErrNotExist)
}

// awaitGuard is the keeper's exit with code, serve's, once every role,
// spawn and person's VM has ended and every role's group is killed. Where
// the guard's loss ended the keeper (lostGuard), the exit waits first,
// within guardSuccessorTimeout, for a guard to greet on the control
// socket. The keeper's container shares the guard container's network
// namespace, and Docker restarts both: a container that ends while the
// guard's is still restarting cannot join its namespace, and Docker never
// tries its restart again (moby's container_operations.go and monitor.go,
// 29.1.3). Ending once the successor greets, the container's restart joins
// the successor's namespace. Docker's delay before a container's next
// restart doubles from 100 ms to at most a minute, so a guard that
// restarts over and over is still awaited until its next life has started;
// past the bound the keeper ends as it would have, and a guard that never
// comes back holds the container no longer. A termination signal on stop,
// one that came during the end included, ends the wait at once, and the
// keeper asked to stop before the guard was lost (stopping) does not wait
// at all: Docker does not restart a container it was told to stop. Nothing
// starts during it: the keeper's end has begun (closing), and no request
// reaches the guard's client, so it dials no guard and no second loss
// comes. The kill paths in guardLost that find a process outliving its
// group's kill exit at once and never wait: the container's end is what
// takes the survivor, which must not run beside a successor.
func (s *server) awaitGuard(code int, stop <-chan os.Signal) int {
	if !s.lostGuard.Load() || s.stopping.Load() {
		return code
	}
	s.log.Warn("egress: the keeper waits up to %v for the guard's successor before it ends, so its container starts again behind it", guardSuccessorTimeout)
	ctx, cancel := context.WithTimeout(context.Background(), guardSuccessorTimeout)
	defer cancel()
	// successor is set before greeted closes, and read only after.
	successor := false
	greeted := make(chan struct{})
	go func() {
		defer close(greeted)
		tick := time.NewTicker(guardRetryInterval)
		defer tick.Stop()
		for {
			if _, err := guard.Greets(ctx, s.cfg.Guard); err == nil {
				successor = true
				return
			}
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
			}
		}
	}()
	for {
		select {
		case sig := <-stop:
			if sig == syscall.SIGHUP {
				continue
			}
			cancel()
			<-greeted
			s.log.Warn("egress: a stop came while the keeper waited for the guard's successor; it ends")
			return code
		case <-greeted:
			if successor {
				s.log.Info("egress: the guard's successor greets; the keeper ends, and its container starts again behind it")
			} else {
				s.log.Error("egress: no guard greeted within %v; the keeper ends", guardSuccessorTimeout)
			}
			return code
		}
	}
}

// exitKeeper ends the keeper with code.
func (s *server) exitKeeper(code int) {
	if s.exit != nil {
		s.exit(code)
		return
	}
	os.Exit(code)
}
