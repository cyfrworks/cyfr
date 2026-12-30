// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package guard

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

// A route of reach `hosts` is held to its hosts by name, since one address
// serves many. Its connections to port 443 of its hosts' addresses come to a
// listener of its own, on its guard's end (rules.go): the guard reads the
// name the client asks for (sni.go), and only where that is one of the
// route's hosts, and the address the client dialled one of that host's, does
// it dial that address, send what the client sent, byte for byte, and pass
// the rest both ways. TLS stays between the program and the server.
//
// A machine's route has its listener as long as it stands, whatever its
// reach, so a connection of one session outlives a change that still allows
// it.

const (
	// tlsPort is the one port a route of reach hosts reaches.
	tlsPort = 443
	// maxSpliced bounds one route's connections at once, and maxGuarded
	// every route's together (places). One past the first is reset, and one
	// past the second unless another is reset for it.
	maxSpliced = 96
	maxGuarded = 240
	// helloTimeout bounds a client's ClientHello, dialBound the connection
	// to the server, and answerTimeout the server's answer, a second
	// ClientHello it asks for included.
	helloTimeout  = 5 * time.Second
	dialBound     = 10 * time.Second
	answerTimeout = 30 * time.Second
	// halfClosedBound bounds what one side still sends once the other has
	// ended.
	halfClosedBound = 5 * time.Minute
	// What a connection holds of the guard's memory is bounded, since that
	// is one bound for every route and a program may read nothing of what it
	// asked for: serverWindow is what may come of a server before its program
	// reads it, and so a connection's speed over distance, serverBuffer what
	// may wait to go there, routeBuffer either way on the route, a link of
	// this machine's, and copyBuffer the guard's own each way. The kernel
	// counts twice what a socket's buffer is set to, so a connection stalled
	// both ways holds 800 KiB, and maxGuarded of them 188 MiB, of the 256
	// the guard's container is given.
	serverWindow = 256 << 10
	serverBuffer = 64 << 10
	routeBuffer  = 32 << 10
	copyBuffer   = 16 << 10
)

// hostSet is what a route's connections are passed to: every host, or each
// host by name with its addresses.
type hostSet struct {
	every bool
	named map[string]map[netip.Addr]bool
}

func (h hostSet) holds(name string, to netip.Addr) bool { return h.every || h.named[name][to] }

// hostSetOf is what r's reach passes, with what it takes of the static
// rules st: the addresses its rules send here and no other.
func hostSetOf(r *route, st static) hostSet {
	switch r.reach {
	case ReachIsland:
		return hostSet{every: true}
	case ReachHosts:
		named := map[string]map[netip.Addr]bool{}
		for _, h := range r.hosts {
			named[h.Name] = map[netip.Addr]bool{}
			for _, a := range h.Addresses {
				if st.splices(a) {
					named[h.Name][netip.MustParseAddr(a)] = true
				}
			}
		}
		return hostSet{named: named}
	}
	return hostSet{}
}

// splice is one route's listener and the connections it passes.
type splice struct {
	listener *net.TCPListener
	// inner is the one address a connection comes from.
	inner netip.Addr
	// guarded holds a place of every route's connection at once, and whose
	// is who holds this route's.
	guarded *places
	whose   string
	// dialled answers where a connection was made to before it came here,
	// and dial makes the server's; tests stand in for both.
	dialled func(*net.TCPConn) (netip.AddrPort, error)
	dial    func(ctx context.Context, to netip.AddrPort) (*net.TCPConn, error)

	ctx  context.Context
	quit context.CancelFunc
	once sync.Once
	wg   sync.WaitGroup

	mu     sync.Mutex
	hosts  hostSet
	open   map[*spliced]bool
	closed bool
	// halfClosed is halfClosedBound, which tests shorten.
	halfClosed time.Duration
	// unreached takes each name a connection asks for and no host of the
	// route's has.
	unreached func(name, reason string)
	// passed and refused count its connections, which the route's
	// withdrawal logs: how many, never where to.
	passed, refused atomic.Uint64
}

// spliced is one connection. Its fields are the splice's lock's.
type spliced struct {
	place  *held
	client *net.TCPConn
	server *net.TCPConn
	cancel context.CancelFunc
	// name and to are set once the route's hosts hold them; ended once the
	// connection is to end.
	name  string
	to    netip.Addr
	ended bool
}

// spliceRoute listens for r's connections on its guard's end, on a port the
// kernel picks, which r's rules then name.
func spliceRoute(r *route, hosts hostSet, guarded *places, unreached func(name, reason string)) (*splice, error) {
	config := net.ListenConfig{Control: func(_, _ string, raw syscall.RawConn) error {
		return onDescriptor(raw, func(fd int) error {
			if err := unix.BindToDevice(fd, outerName(r.slot)); err != nil {
				return err
			}
			return buffers(fd, routeBuffer, routeBuffer)
		})
	}}
	l, err := config.Listen(context.Background(), "tcp4", netip.AddrPortFrom(r.gateway, 0).String())
	if err != nil {
		return nil, err
	}
	return startSplice(l.(*net.TCPListener), r.inner, hosts, guarded, r.whose, unreached, dialledAddress, dialServer), nil
}

// startSplice passes the connections l takes until stopped; l is the
// splice's to close.
func startSplice(l *net.TCPListener, inner netip.Addr, hosts hostSet, guarded *places, whose string, unreached func(name, reason string),
	dialled func(*net.TCPConn) (netip.AddrPort, error), dial func(context.Context, netip.AddrPort) (*net.TCPConn, error)) *splice {
	s := &splice{listener: l, inner: inner, hosts: hosts, guarded: guarded, whose: whose, unreached: unreached, dialled: dialled, dial: dial, open: map[*spliced]bool{}, halfClosed: halfClosedBound}
	s.ctx, s.quit = context.WithCancel(context.Background())
	s.wg.Add(1)
	go s.accept()
	return s
}

// port is the listener's.
func (s *splice) port() int { return s.listener.Addr().(*net.TCPAddr).Port }

// onDescriptor runs f on raw's descriptor and answers its error.
func onDescriptor(raw syscall.RawConn, f func(fd int) error) error {
	var err error
	if cerr := raw.Control(func(fd uintptr) { err = f(int(fd)) }); cerr != nil {
		return cerr
	}
	return err
}

// buffers bounds what the kernel holds of what the socket fd receives and
// sends, the first past the namespace's own bound where the guard may.
func buffers(fd, receives, sends int) error {
	if err := unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVBUF, receives); err != nil {
		return err
	}
	_ = unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVBUFFORCE, receives)
	return unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_SNDBUF, sends)
}

// dialledAddress is the address and port c was made to before the route's
// rules sent it to the guard, from the kernel's connection table.
func dialledAddress(c *net.TCPConn) (netip.AddrPort, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return netip.AddrPort{}, err
	}
	// The kernel answers a struct sockaddr_in, 16 bytes, which is what
	// x/sys's one 16-byte option reads: family, port, address.
	var in *unix.IPv6Mreq
	if err := onDescriptor(raw, func(fd int) (err error) {
		in, err = unix.GetsockoptIPv6Mreq(fd, unix.IPPROTO_IP, unix.SO_ORIGINAL_DST)
		return err
	}); err != nil {
		return netip.AddrPort{}, err
	}
	b := in.Multiaddr
	return netip.AddrPortFrom(netip.AddrFrom4([4]byte(b[4:8])), uint16(b[2])<<8|uint16(b[3])), nil
}

// dialServer connects to a server from the guard's own namespace, under the
// rules its processes are held to (CYFR_GUARD).
func dialServer(ctx context.Context, to netip.AddrPort) (*net.TCPConn, error) {
	d := net.Dialer{Timeout: dialBound, Control: func(_, _ string, raw syscall.RawConn) error {
		return onDescriptor(raw, func(fd int) error { return buffers(fd, serverWindow, serverBuffer) })
	}}
	c, err := d.DialContext(ctx, "tcp4", to.String())
	if err != nil {
		return nil, err
	}
	return c.(*net.TCPConn), nil
}

// allow makes hosts what the route's connections are passed to and ends
// every connection to a host it does not hold.
func (s *splice) allow(hosts hostSet) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.hosts = hosts
	for c := range s.open {
		if c.name != "" && !hosts.holds(c.name, c.to) {
			c.endLocked()
		}
	}
}

// stop closes the listener and every connection and waits until nothing of
// them is left.
func (s *splice) stop() {
	s.once.Do(func() {
		s.quit()
		_ = s.listener.Close()
		s.mu.Lock()
		s.closed = true
		for c := range s.open {
			c.endLocked()
		}
		s.mu.Unlock()
	})
	s.wg.Wait()
}

// endLocked resets both sides of c, with its splice's lock held.
func (c *spliced) endLocked() {
	c.ended = true
	c.cancel()
	reset(c.client)
	if c.server != nil {
		reset(c.server)
	}
}

// reset closes c at once, so its other end sees it broken off and not
// ended.
func reset(c *net.TCPConn) {
	_ = c.SetLinger(0)
	_ = c.Close()
}

func (s *splice) accept() {
	defer s.wg.Done()
	busy := make(chan struct{}, maxSpliced)
	for {
		client, err := s.listener.AcceptTCP()
		if err != nil {
			// Out of descriptors, say: the route's next connection is taken
			// once there are some.
			select {
			case <-s.ctx.Done():
				return
			case <-time.After(50 * time.Millisecond):
				continue
			}
		}
		if !placed(busy) {
			s.refused.Add(1)
			reset(client)
			continue
		}
		c := &spliced{client: client}
		ctx, cancel := context.WithCancel(s.ctx)
		c.cancel = cancel
		if c.place = s.guarded.take(s.whose, func() { s.end(c) }); c.place == nil {
			cancel()
			<-busy
			s.refused.Add(1)
			reset(client)
			continue
		}
		s.wg.Add(1)
		go func() {
			defer s.wg.Done()
			defer func() { s.guarded.leave(c.place); <-busy }()
			defer cancel()
			s.serve(ctx, c)
		}()
	}
}

// placed takes a place of places, or answers false where none is free.
func placed(places chan struct{}) bool {
	select {
	case places <- struct{}{}:
		return true
	default:
		return false
	}
}

// end resets c, whose place is another's.
func (s *splice) end(c *spliced) {
	s.mu.Lock()
	defer s.mu.Unlock()
	c.endLocked()
}

// serve passes one connection from its ClientHello to its end.
func (s *splice) serve(ctx context.Context, c *spliced) {
	client := c.client
	s.mu.Lock()
	if s.closed || c.ended {
		s.mu.Unlock()
		reset(client)
		return
	}
	s.open[c] = true
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.open, c)
		s.mu.Unlock()
	}()

	hello, to, err := s.greeted(client)
	if err != nil && !errors.Is(err, errHiddenName) {
		s.refused.Add(1)
		reset(client)
		return
	}
	if err != nil || !s.holds(c, hello.name, to.Addr()) {
		s.refused.Add(1)
		if err == nil && !s.names(hello.name) {
			s.unreached(hello.name, protocol.ReasonNotNamed)
		}
		_, _ = client.Write(unrecognizedName)
		_ = client.Close()
		return
	}
	server, err := s.dial(ctx, to)
	if err != nil {
		reset(client)
		return
	}
	if !s.joined(c, server) {
		return
	}
	s.passed.Add(1)
	if err := relay(client, server, hello, s.halfClosed, c.place.moves); err != nil {
		reset(client)
		reset(server)
		return
	}
	_ = client.Close()
	_ = server.Close()
}

// greeted is client's ClientHello and the address it was made to: from the
// route's own space, and through its rules.
func (s *splice) greeted(client *net.TCPConn) (clientHello, netip.AddrPort, error) {
	from, ok := client.RemoteAddr().(*net.TCPAddr)
	if !ok || from.AddrPort().Addr().Unmap() != s.inner {
		return clientHello{}, netip.AddrPort{}, fmt.Errorf("a connection from %v, not the route's space", client.RemoteAddr())
	}
	to, err := s.dialled(client)
	if err != nil {
		return clientHello{}, to, err
	}
	if to.Port() != tlsPort {
		return clientHello{}, to, fmt.Errorf("a connection made to %s", to)
	}
	_ = client.SetDeadline(time.Now().Add(helloTimeout))
	hello, err := readClientHello(client)
	return hello, to, err
}

// holds is whether the route's hosts hold name at to, and records both on c
// where they do, so a change that drops them ends c.
func (s *splice) holds(c *spliced, name string, to netip.Addr) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if c.ended || !s.hosts.holds(name, to) {
		return false
	}
	c.name, c.to = name, to
	return true
}

// names is whether the route's hosts have name at any address.
func (s *splice) names(name string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, held := s.hosts.named[name]
	return held || s.hosts.every
}

// joined records server as c's, or resets it where c was ended as it was
// dialled.
func (s *splice) joined(c *spliced, server *net.TCPConn) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if c.ended {
		reset(server)
		return false
	}
	c.server = server
	return true
}

// relay sends the server the client's hello and passes everything after it
// both ways, until both sides have ended: nil where each ended its own, and
// an error where the connection broke off.
//
// A server may ask for the ClientHello again, and the second one's name is
// then the one it serves: it must be the first's. Nothing the client sends
// after its first is passed before the server's answer says which it is.
//
// moves is told of whatever goes out to either.
//
// Once one side has ended, the other has halfClosed for all it still sends,
// whether it says nothing or is not read.
func relay(client, server *net.TCPConn, hello clientHello, halfClosed time.Duration, moves func()) error {
	deadline := time.Now().Add(answerTimeout)
	_ = client.SetDeadline(deadline)
	_ = server.SetDeadline(deadline)
	toServer, toClient := moved{server, moves}, moved{client, moves}
	if _, err := toServer.Write(hello.records); err != nil {
		return err
	}
	answer, again, err := readServerHello(server)
	if err != nil && !errors.Is(err, io.EOF) {
		return err
	}
	if _, werr := toClient.Write(answer); werr != nil || err != nil {
		return werr
	}
	_ = client.SetWriteDeadline(time.Time{})
	_ = server.SetReadDeadline(time.Time{})

	// The first side to end leaves the other its bound, and what the up side
	// clears once its hello is through never takes that bound away.
	var bounds sync.Mutex
	ended := false
	cleared := func() {
		bounds.Lock()
		defer bounds.Unlock()
		if !ended {
			_ = server.SetWriteDeadline(time.Time{})
			_ = client.SetReadDeadline(time.Time{})
		}
	}
	sides := make(chan error, 2)
	go func() { sides <- pass(client, server, moves) }()
	go func() {
		sides <- func() error {
			if again {
				second, err := passToSecondHello(toServer, client)
				if errors.Is(err, io.EOF) {
					return server.CloseWrite()
				}
				if err != nil {
					return err
				}
				if second.name != hello.name {
					return errors.New("a second ClientHello for another name")
				}
				if _, err := toServer.Write(second.records); err != nil {
					return err
				}
			}
			cleared()
			return pass(server, client, moves)
		}()
	}()
	first := <-sides
	if first != nil {
		// Broken off: both ends go, which ends the other side's copy.
		reset(client)
		reset(server)
		<-sides
		return first
	}
	bounds.Lock()
	ended = true
	bound := time.Now().Add(halfClosed)
	_ = client.SetDeadline(bound)
	_ = server.SetDeadline(bound)
	bounds.Unlock()
	return <-sides
}

// moved is a connection written to, which tells moves of each write that some
// bytes of went out.
type moved struct {
	to    io.Writer
	moves func()
}

func (m moved) Write(b []byte) (int, error) {
	n, err := m.to.Write(b)
	if n > 0 {
		m.moves()
	}
	return n, err
}

// pass copies from's bytes to to until from ends, then ends to's side. It
// copies through a buffer of its own: a TCP connection's own copy goes
// through a kernel pipe that may hold 1 MiB of what is not read.
func pass(to, from *net.TCPConn, moves func()) error {
	if _, err := io.CopyBuffer(moved{to, moves}, struct{ io.Reader }{from}, make([]byte, copyBuffer)); err != nil {
		return err
	}
	return to.CloseWrite()
}
