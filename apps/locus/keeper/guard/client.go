// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package guard

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"runtime"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

const (
	dialTimeout = 2 * time.Second
	// replyTimeout bounds one request's answer: the guard's bound on one
	// change of a route's rules and a margin.
	replyTimeout = applyTimeout + 5*time.Second
	// heardBound bounds a wait for what the guard has said already (Heard).
	heardBound = time.Second
)

// ErrConnectionGone is a clear's answer when the route was made over a
// connection that has ended since: the guard withdrew it then, by its own
// rule, and nothing is asked of a connection that never knew it.
var ErrConnectionGone = errors.New("the route's connection to the guard has ended, and the guard withdrew every route made over it")

// Route names one admitted route by the connection it was made over.
type Route struct{ Conn uint64 }

// Client is a keeper's connection to its island's guard. It dials on first
// use and after the connection before it has ended, and takes a guard's
// answers only once its hello names the keeper's own network namespace.
// Requests are sent one at a time.
//
// A reader holds every connection from its hello to its end, so the end is
// seen as it happens, idle or not: the guard dying, an answer that is not
// one, or the keeper dropping a connection whose answer never came. At that
// end the client calls lost with the connection's number and waits for it
// to return before anything may dial again: the keeper kills there every
// space routed over it, whose route the guard withdraws or has lost with
// its namespace, so no space outlives the guard that held its route.
type Client struct {
	path  string
	netns string
	lost  func(conn uint64)
	// unreached takes what the guard says by itself: a host spawnID's space
	// asked for by name and does not reach. The reader calls it, so it waits
	// for nothing.
	unreached func(spawnID string, refused protocol.RefusedHost)

	mu   sync.Mutex
	link *link
	next uint64
	// machines is why the guard of the last hello routes no person's
	// machine, "" where it routes them (Machines).
	machines string
	// live is the connection standing, read without mu by Live.
	live atomic.Pointer[link]
	// answered, when set, is called by the reader after it hands an
	// answer on and before it reads again: a test holds it there.
	answered func()
}

// link is one connection and its reader.
type link struct {
	conn    *net.UnixConn
	number  uint64
	answers chan []byte
	ended   chan struct{}
	// waiting is set while a request awaits its answer; an answer the
	// reader reads while it is not set ends the connection.
	mu      sync.Mutex
	waiting bool
	// taking is held from a packet's reading until it was handed on.
	taking sync.Mutex
}

// Machines is why the guard routes no person's machine, as its last hello
// said: "" where it routes them, or before any hello.
func (c *Client) Machines() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.machines
}

// NewClient is a client of the guard serving path, for a keeper in the
// network namespace netns (what /proc/self/ns/net links to), calling lost
// at each connection's end and unreached, where it is given, for each host a
// space asks for by name and does not reach.
func NewClient(path, netns string, lost func(conn uint64), unreached func(spawnID string, refused protocol.RefusedHost)) *Client {
	return &Client{path: path, netns: netns, lost: lost, unreached: unreached}
}

// Admit asks the guard for a space's route: whose it is, "" for nobody's, its
// reach (ReachIsland, or
// ReachHosts with exactly hosts), its network namespace and its two name
// sockets. It answers the connection the route was made over once the guard
// says admitted, and an error for a refusal, for an answer that is not one,
// and for a connection that ended before the answer; in the last two the
// connection's end has been handled (lost) before Admit returns.
func (c *Client) Admit(spawnID, whose, reach string, hosts []Host, netns, udp, tcp *os.File) (Route, error) {
	if err := checkReach(Message{Reach: reach, Hosts: hosts}); err != nil {
		return Route{}, err
	}
	r, _, err := c.admit(Message{Type: TypeAdmit, SpawnID: spawnID, Whose: whose, Reach: reach, Hosts: hosts}, netns, udp, tcp)
	return r, err
}

// Machine is an admitted machine's route: its connection, the guest's address
// and gateway, a /30's two hosts, and the private hosts the operator named, each
// an IPv4 address or a CIDR.
type Machine struct {
	Route
	Inner, Gateway netip.Addr
	PrivateHosts   []string
}

// AdmitMachine asks the guard for the route of whose VM (control.go): the
// VMM's uid, which will own its tap, the reach of the person's live
// sessions together (ReachNone, ReachIsland, or ReachHosts with exactly
// hosts), and the VMM's space's namespace, two name sockets, bound to
// MachineNames:53, and route netlink socket. It answers as Admit does,
// with the guest's two addresses and the private hosts.
func (c *Client) AdmitMachine(spawnID, whose string, uid int, reach string, hosts []Host, netns, udp, tcp, nl *os.File) (Machine, error) {
	m := Message{Type: TypeAdmit, SpawnID: spawnID, Whose: whose, Reach: reach, Hosts: hosts, MachineUID: &uid}
	if err := checkReach(m); err != nil {
		return Machine{}, err
	}
	number, reply, err := c.hands(m, netns, udp, tcp, nl)
	r := Route{Conn: number}
	if err != nil {
		return Machine{Route: r}, err
	}
	inner, ierr := netip.ParseAddr(reply.Inner)
	gateway, gerr := netip.ParseAddr(reply.Gateway)
	if ierr != nil || gerr != nil {
		return Machine{Route: r}, fmt.Errorf("the guard admitted machine %s without its addresses", spawnID)
	}
	return Machine{Route: r, Inner: inner, Gateway: gateway, PrivateHosts: reply.PrivateHosts}, nil
}

// ErrRouteWithdrawn is a change the guard refused with its route withdrawn,
// its rules in no known state: the machine has no route any more, as when
// its connection ends (ErrConnectionGone). Any other refusal of a change
// leaves the old reach standing.
var ErrRouteWithdrawn = errors.New("the guard withdrew the route")

// Change asks the guard to replace the reach of the machine's route r and
// answers once it says changed. A refusal with the route withdrawn is
// ErrRouteWithdrawn, and a route whose connection has ended is not asked
// for, ErrConnectionGone: either way the route is gone. On any other error
// the old reach stands.
func (c *Client) Change(spawnID string, r Route, reach string, hosts []Host) error {
	m := Message{Type: TypeChange, SpawnID: spawnID, Reach: reach, Hosts: hosts}
	if err := checkReach(m); err != nil {
		return err
	}
	return c.onRoute(m, r)
}

// AdmitRole asks the guard for the route of a role's service process,
// which listens on port in its space: ReachRole, private or not, answered
// as Admit answers.
func (c *Client) AdmitRole(spawnID string, port uint16, private bool, netns, udp, tcp *os.File) (Route, error) {
	if port == 0 {
		return Route{}, errors.New("a role admit names a port of 1..65535")
	}
	p := int(port)
	r, _, err := c.admit(Message{Type: TypeAdmit, SpawnID: spawnID, Reach: ReachRole, Port: &p, Private: &private}, netns, udp, tcp)
	return r, err
}

func (c *Client) admit(m Message, netns, udp, tcp *os.File) (Route, Message, error) {
	number, reply, err := c.hands(m, netns, udp, tcp)
	return Route{Conn: number}, reply, err
}

// hands is request with files handed over beside m. They are open until it is
// answered, whoever else has them: a number alone holds none open, and the guard
// may be dialed first.
func (c *Client) hands(m Message, files ...*os.File) (uint64, Message, error) {
	fds := make([]int, len(files))
	for i, f := range files {
		fds[i] = int(f.Fd())
	}
	defer runtime.KeepAlive(files)
	return c.request(m, unix.UnixRights(fds...))
}

// Clear asks the guard to withdraw the route r and answers once it says
// cleared. A route whose connection has ended is not asked for:
// ErrConnectionGone.
func (c *Client) Clear(spawnID string, r Route) error {
	return c.onRoute(Message{Type: TypeClear, SpawnID: spawnID}, r)
}

// onRoute sends m, a request about the route r, over r's connection, and
// answers ErrConnectionGone for a connection that has ended.
func (c *Client) onRoute(m Message, r Route) error {
	c.mu.Lock()
	current := c.settle()
	c.mu.Unlock()
	if current == nil || current.number != r.Conn {
		return ErrConnectionGone
	}
	number, reply, err := c.request(m, nil)
	if err == nil && number != r.Conn {
		// A connection ended and another was dialed between the check
		// and the request: the route went with the first.
		return ErrConnectionGone
	}
	if err != nil && reply.Withdrawn {
		return fmt.Errorf("%w: %v", ErrRouteWithdrawn, err)
	}
	return err
}

// request sends one request and reads its answer, answering the number of
// the connection it went over and the answer.
func (c *Client) request(m Message, rights []byte) (uint64, Message, error) {
	packet, err := Encode(m)
	if err != nil {
		return 0, Message{}, err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	l := c.settle()
	if l == nil {
		if l, err = c.connect(); err != nil {
			return 0, Message{}, err
		}
	}
	l.mu.Lock()
	l.waiting = true
	l.mu.Unlock()
	_ = l.conn.SetWriteDeadline(time.Now().Add(replyTimeout))
	if _, _, err := l.conn.WriteMsgUnix(packet, rights, nil); err != nil {
		c.end(l)
		return l.number, Message{}, fmt.Errorf("the guard: sending the %s: %w", m.Type, err)
	}
	var answer []byte
	select {
	case answer = <-l.answers:
	case <-l.ended:
		c.link = nil
		return l.number, Message{}, fmt.Errorf("the guard's connection ended before it answered the %s of spawn %s", m.Type, m.SpawnID)
	case <-time.After(replyTimeout):
		c.end(l)
		return l.number, Message{}, fmt.Errorf("the guard did not answer the %s of spawn %s", m.Type, m.SpawnID)
	}
	l.mu.Lock()
	l.waiting = false
	l.mu.Unlock()
	reply, err := ParseAnswer(answer, m.Type, m.SpawnID)
	if err != nil {
		c.end(l)
		return l.number, Message{}, fmt.Errorf("the guard's answer to the %s of spawn %s: %w", m.Type, m.SpawnID, err)
	}
	if reply.Type == TypeRefused {
		return l.number, reply, fmt.Errorf("the guard refused the %s of spawn %s: %s", m.Type, m.SpawnID, reply.Reason)
	}
	if (reply.Inner != "") != (m.MachineUID != nil) {
		c.end(l)
		return l.number, Message{}, fmt.Errorf("the guard's answer to the %s of spawn %s names a machine's addresses where it should not, or lacks them", m.Type, m.SpawnID)
	}
	return l.number, reply, nil
}

// settle answers the connection standing, after forgetting one that has
// ended; c.mu is held.
func (c *Client) settle() *link {
	if c.link != nil {
		select {
		case <-c.link.ended:
			c.link = nil
		default:
		}
	}
	return c.link
}

// Live reports whether r's connection is the client's live one at this
// instant: it stands, its reader has not seen it end, and the guard has not
// closed it, whatever it said that is still unread. It takes no lock a request
// holds, so it may be asked under a lock the connection's end takes (the
// keeper's).
func (c *Client) Live(r Route) bool {
	l := c.live.Load()
	if l == nil || l.number != r.Conn {
		return false
	}
	select {
	case <-l.ended:
		return false
	default:
	}
	return !l.isClosed()
}

// end closes l and waits for its reader to have handled the end; c.mu is
// held.
func (c *Client) end(l *link) {
	_ = l.conn.Close()
	<-l.ended
	c.link = nil
}

// connect dials the guard and reads its hello, then starts the reader;
// c.mu is held, and every connection before has ended and been handled.
func (c *Client) connect() (*link, error) {
	conn, err := net.DialTimeout("unixpacket", c.path, dialTimeout)
	if err != nil {
		return nil, fmt.Errorf("the guard: %w", err)
	}
	uc := conn.(*net.UnixConn)
	_ = uc.SetReadDeadline(time.Now().Add(dialTimeout))
	hello, err := readHello(uc)
	switch {
	case err != nil:
		uc.Close()
		return nil, err
	case hello.Netns != c.netns:
		uc.Close()
		return nil, fmt.Errorf("the guard judges %s, not this keeper's %s: the service must be recreated behind its guard", hello.Netns, c.netns)
	}
	_ = uc.SetReadDeadline(time.Time{})
	c.machines = hello.Machines
	c.next++
	l := &link{conn: uc, number: c.next, answers: make(chan []byte, 1), ended: make(chan struct{})}
	c.link = l
	c.live.Store(l)
	go c.read(l)
	return l, nil
}

// readHello reads the guard's first packet on conn, which must be its
// hello.
func readHello(conn *net.UnixConn) (Message, error) {
	packet, err := readPacket(conn, nil)
	var hello Message
	if err == nil {
		hello, err = Decode(packet)
	}
	switch {
	case err != nil:
		return Message{}, fmt.Errorf("the guard's hello: %w", err)
	case hello.Type != TypeHello || hello.SpawnID != "" || hello.Reason != "":
		return Message{}, errors.New("the guard did not greet")
	}
	return hello, nil
}

// Greets dials the guard serving path once and reads its hello by ctx's
// deadline, then closes the connection having asked nothing: a guard that
// greets has made its ready file and serves its control. It answers the
// network namespace the guard judges, any keeper's, and an error where no
// guard listens on path, its connection ends before its hello, or ctx ends
// first.
func Greets(ctx context.Context, path string) (string, error) {
	var d net.Dialer
	conn, err := d.DialContext(ctx, "unixpacket", path)
	if err != nil {
		return "", fmt.Errorf("the guard: %w", err)
	}
	uc := conn.(*net.UnixConn)
	defer uc.Close()
	if deadline, ok := ctx.Deadline(); ok {
		_ = uc.SetReadDeadline(deadline)
	}
	// A cancel, not only the deadline, ends the read: its deadline is moved
	// into the past under it.
	stop := context.AfterFunc(ctx, func() { _ = uc.SetReadDeadline(time.Unix(1, 0)) })
	defer stop()
	hello, err := readHello(uc)
	if err != nil {
		return "", err
	}
	return hello.Netns, nil
}

// read holds l from its hello to its end, passing each answer to the
// request awaiting it and what the guard says by itself to unreached. Any other
// packet, a read that fails and the guard's end of the socket end the
// connection; lost is called, and only then is the end seen by anything that
// would dial again.
func (c *Client) read(l *link) {
	defer close(l.ended)
	defer c.live.CompareAndSwap(l, nil)
	defer func() {
		if c.lost != nil {
			c.lost(l.number)
		}
	}()
	defer l.conn.Close()
	for l.await() && c.take(l) {
	}
}

// take reads l's next packet and hands it on, and answers whether l goes on.
func (c *Client) take(l *link) bool {
	l.taking.Lock()
	defer l.taking.Unlock()
	packet, err := readPacket(l.conn, nil)
	if err != nil {
		return false
	}
	if m, err := Decode(packet); err == nil && m.Type == TypeUnreached {
		if checkUnreached(m) != nil {
			return false
		}
		if c.unreached != nil {
			c.unreached(m.SpawnID, protocol.RefusedHost{Host: m.Name, Reason: m.Reason})
		}
		return true
	}
	l.mu.Lock()
	waiting := l.waiting
	l.waiting = false
	l.mu.Unlock()
	if !waiting {
		return false
	}
	l.answers <- packet
	if c.answered != nil {
		c.answered()
	}
	return true
}

// await waits until something is there to read of l, and answers whether it
// can be waited for.
func (l *link) await() bool {
	raw, err := l.conn.SyscallConn()
	return err == nil && raw.Read(func(uintptr) bool { return !l.isQuiet() }) == nil
}

// isQuiet is whether nothing waits on l unread, its end among it: nothing does
// once the keeper's own side is closed.
func (l *link) isQuiet() bool {
	quiet := true
	if raw, err := l.conn.SyscallConn(); err == nil {
		_ = raw.Control(func(fd uintptr) {
			_, _, err := unix.Recvfrom(int(fd), make([]byte, 1), unix.MSG_PEEK|unix.MSG_DONTWAIT)
			quiet = errors.Is(err, unix.EAGAIN)
		})
	}
	return quiet
}

// isClosed is whether either side has closed l. The guard's close is seen from
// the instant it is made, behind whatever it said before that is still unread.
func (l *link) isClosed() bool {
	closed := true
	if raw, err := l.conn.SyscallConn(); err == nil {
		_ = raw.Control(func(fd uintptr) {
			fds := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLRDHUP}}
			_, err := unix.Poll(fds, 0)
			for errors.Is(err, unix.EINTR) {
				_, err = unix.Poll(fds, 0)
			}
			closed = err != nil || fds[0].Revents != 0
		})
	}
	return closed
}

// Heard returns once everything the guard has said until now was handed on, or
// heardBound has passed: the guard says what a space does not reach before it
// answers the space, so of one whose process has ended nothing is left unsaid.
func (c *Client) Heard() {
	l := c.live.Load()
	for by := time.Now().Add(heardBound); l != nil && time.Now().Before(by); time.Sleep(time.Millisecond) {
		l.taking.Lock()
		quiet := l.isQuiet()
		l.taking.Unlock()
		if quiet {
			return
		}
	}
}

// readPacket reads one packet of at most MaxMessageBytes, refusing one the
// kernel cut short, and the descriptors it carried into rights where rights
// is not nil; a packet that carries descriptors where none are taken is
// refused, its descriptors closed.
func readPacket(conn *net.UnixConn, rights *[]int) ([]byte, error) {
	buf := make([]byte, MaxMessageBytes+1)
	oob := make([]byte, unix.CmsgSpace(4*MachineDescriptors))
	n, oobn, flags, _, err := conn.ReadMsgUnix(buf, oob)
	if err != nil {
		return nil, err
	}
	var fds []int
	if oobn > 0 {
		msgs, perr := unix.ParseSocketControlMessage(oob[:oobn])
		if perr != nil {
			return nil, perr
		}
		for i := range msgs {
			got, perr := unix.ParseUnixRights(&msgs[i])
			if perr == nil {
				fds = append(fds, got...)
			}
		}
	}
	closeAll := func() {
		for _, fd := range fds {
			_ = unix.Close(fd)
		}
	}
	switch {
	case n == 0 && oobn == 0:
		return nil, errors.New("the connection ended")
	case flags&(unix.MSG_TRUNC|unix.MSG_CTRUNC) != 0 || n > MaxMessageBytes:
		closeAll()
		return nil, errors.New("a message longer than the control allows")
	case len(fds) > 0 && rights == nil:
		closeAll()
		return nil, errors.New("descriptors where none are taken")
	}
	if rights != nil {
		*rights = fds
	}
	return buf[:n], nil
}
