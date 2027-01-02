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
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

// scriptedGuard is a guard the test drives by hand: it greets with netns
// and hands each accepted connection to the test.
type scriptedGuard struct {
	path  string
	conns chan *net.UnixConn
}

func startScripted(t *testing.T, netns string) *scriptedGuard {
	t.Helper()
	g := &scriptedGuard{path: filepath.Join(t.TempDir(), "guard.sock"), conns: make(chan *net.UnixConn, 8)}
	l, err := net.ListenUnix("unixpacket", &net.UnixAddr{Name: g.path, Net: "unixpacket"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			c, err := l.AcceptUnix()
			if err != nil {
				return
			}
			t.Cleanup(func() { c.Close() })
			hello, _ := Encode(Message{Type: TypeHello, Netns: netns})
			_, _ = c.Write(hello)
			g.conns <- c
		}
	}()
	return g
}

func (g *scriptedGuard) accept(t *testing.T) *net.UnixConn {
	t.Helper()
	select {
	case c := <-g.conns:
		return c
	case <-time.After(10 * time.Second):
		t.Fatal("the keeper did not dial")
		return nil
	}
}

func (g *scriptedGuard) noDial(t *testing.T, within time.Duration) {
	t.Helper()
	select {
	case <-g.conns:
		t.Fatal("the keeper dialled again")
	case <-time.After(within):
	}
}

// request reads one request and the descriptors it came with.
func request(t *testing.T, c *net.UnixConn) (Message, int) {
	t.Helper()
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	var fds []int
	packet, err := readPacket(c, &fds)
	if err != nil {
		t.Fatal(err)
	}
	m, err := Decode(packet)
	if err != nil {
		t.Fatal(err)
	}
	return m, len(fds)
}

func answer(t *testing.T, c *net.UnixConn, m Message) {
	t.Helper()
	out, _ := Encode(m)
	if _, err := c.Write(out); err != nil {
		t.Fatal(err)
	}
}

// lostRecorder records each connection's end the client reports, and
// holds each report until it is let go when hold is set.
type lostRecorder struct {
	mu    sync.Mutex
	lost  []uint64
	hold  chan struct{}
	ended chan uint64
}

func newLost() *lostRecorder { return &lostRecorder{ended: make(chan uint64, 8)} }

func (l *lostRecorder) report(conn uint64) {
	l.mu.Lock()
	hold := l.hold
	l.mu.Unlock()
	l.ended <- conn
	if hold != nil {
		<-hold
	}
	l.mu.Lock()
	l.lost = append(l.lost, conn)
	l.mu.Unlock()
}

func (l *lostRecorder) wait(t *testing.T) uint64 {
	t.Helper()
	select {
	case c := <-l.ended:
		return c
	case <-time.After(10 * time.Second):
		t.Fatal("the connection's end was not reported")
		return 0
	}
}

// The keeper sends each request of the vectors as they are written, with
// the descriptors they name, and takes their answers.
func TestTheKeeperSendsTheVectors(t *testing.T) {
	v := loadVectors(t)
	g := startScripted(t, "net:[7]")
	c := NewClient(g.path, "net:[7]", nil, nil)
	netns, udp, tcp := descriptors(t)
	type call func() error
	calls := []call{
		func() error { _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); return err },
		func() error {
			_, err := c.Admit(testSpawn, "abcdefghijklmnop/ath_1", ReachHosts, []Host{{"api.example.com", []string{"1.2.3.4", "2606:4700::1111"}}, {"cdn.example.com", []string{"1.2.3.4"}}}, netns, udp, tcp)
			return err
		},
		func() error { _, err := c.AdmitRole(testSpawn, 4200, true, netns, udp, tcp); return err },
		func() error { _, err := c.AdmitRole(testSpawn, 4101, false, netns, udp, tcp); return err },
		func() error { return c.Clear(testSpawn, Route{Conn: 1}) },
		func() error {
			return machine(c.AdmitMachine(testSpawn, "abcdefghijklmnop/ath_1", 30201, ReachNone, nil, netns, udp, tcp, netlinkSocket(t)))
		},
		func() error {
			return machine(c.AdmitMachine(testSpawn, "", 30201, ReachIsland, nil, netns, udp, tcp, netlinkSocket(t)))
		},
		func() error {
			return machine(c.AdmitMachine(testSpawn, "", 30456, ReachHosts, []Host{{"api.example.com", []string{"1.2.3.4"}}}, netns, udp, tcp, netlinkSocket(t)))
		},
		func() error {
			return c.Change(testSpawn, Route{Conn: 1}, ReachHosts, []Host{{"api.example.com", []string{"1.2.3.4", "2606:4700::1111"}}})
		},
		func() error { return c.Change(testSpawn, Route{Conn: 1}, ReachIsland, nil) },
		func() error { return c.Change(testSpawn, Route{Conn: 1}, ReachNone, nil) },
	}
	if len(calls) != len(v.Requests) {
		t.Fatalf("%d calls for %d requests", len(calls), len(v.Requests))
	}
	done := make(chan error, 1)
	var conn *net.UnixConn
	for i, req := range v.Requests {
		go func() { done <- calls[i]() }()
		if conn == nil {
			conn = g.accept(t)
		}
		got, n := request(t, conn)
		out, _ := Encode(got)
		if !sameJSON(t, out, req.Message) || n != req.Descriptors {
			t.Fatalf("request %d sent as %s with %d descriptors, want %s with %d", i, out, n, req.Message, req.Descriptors)
		}
		reply := Message{Type: TypeAdmitted, SpawnID: got.SpawnID}
		switch {
		case got.Type == TypeClear:
			reply.Type = TypeCleared
		case got.Type == TypeChange:
			reply.Type = TypeChanged
		case got.MachineUID != nil:
			reply.Inner, reply.Gateway, reply.PrivateHosts = "10.213.0.2", "10.213.0.1", []string{"192.168.1.20", "10.9.0.0/16"}
		}
		answer(t, conn, reply)
		if err := <-done; err != nil {
			t.Fatalf("request %d: %v", i, err)
		}
	}
}

// machine checks an admitted machine's two addresses, the slot 0 pair, and its
// private hosts.
func machine(m Machine, err error) error {
	if err != nil {
		return err
	}
	if m.Inner != netip.MustParseAddr("10.213.0.2") || m.Gateway != netip.MustParseAddr("10.213.0.1") {
		return fmt.Errorf("the machine's addresses are %s and %s", m.Inner, m.Gateway)
	}
	if !slices.Equal(m.PrivateHosts, []string{"192.168.1.20", "10.9.0.0/16"}) {
		return fmt.Errorf("its private hosts are %v", m.PrivateHosts)
	}
	return nil
}

// A machine's admit answered without its addresses, or a space's with
// them, ends the connection and is refused: the keeper boots no guest it
// cannot address, and takes no word it did not ask for.
func TestAnAdmitAnsweredWithTheWrongAddressesIsRefused(t *testing.T) {
	g := startScripted(t, "net:[7]")
	c := NewClient(g.path, "net:[7]", nil, nil)
	netns, udp, tcp := descriptors(t)
	done := make(chan error, 1)
	go func() {
		_, err := c.AdmitMachine(testSpawn, "", 30201, ReachIsland, nil, netns, udp, tcp, netlinkSocket(t))
		done <- err
	}()
	conn := g.accept(t)
	request(t, conn)
	answer(t, conn, Message{Type: TypeAdmitted, SpawnID: testSpawn})
	if err := <-done; err == nil {
		t.Fatal("a machine admitted without its addresses was taken")
	}
	go func() { _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); done <- err }()
	conn = g.accept(t)
	request(t, conn)
	answer(t, conn, Message{Type: TypeAdmitted, SpawnID: testSpawn, Inner: "10.213.0.2", Gateway: "10.213.0.1"})
	if err := <-done; err == nil {
		t.Fatal("a space admitted with a machine's addresses was taken")
	}
}

// The files of an admit are open until the guard has them, though it is dialed
// first and nobody else has them any more: what is collected is closed.
func TestWhatIsHandedOverIsOpenUntilItIs(t *testing.T) {
	path := filepath.Join(t.TempDir(), "guard.sock")
	l, err := net.ListenUnix("unixpacket", &net.UnixAddr{Name: path, Net: "unixpacket"})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	had := make(chan int, 2)
	go func() {
		for {
			conn, err := l.AcceptUnix()
			if err != nil {
				return
			}
			for range 3 {
				runtime.GC()
				time.Sleep(10 * time.Millisecond)
			}
			hello, _ := Encode(Message{Type: TypeHello, Netns: "net:[1]"})
			_, _ = conn.Write(hello)
			var fds []int
			_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
			_, _ = readPacket(conn, &fds)
			had <- len(fds)
			for _, fd := range fds {
				_ = unix.Close(fd)
			}
			_ = conn.Close()
		}
	}()
	null := func() *os.File {
		f, err := os.Open(os.DevNull)
		if err != nil {
			t.Fatal(err)
		}
		return f
	}
	hosts := []Host{{Name: "allowed.test", Addresses: []string{"203.0.113.50"}}}
	for want, admit := range map[int]func(*Client) error{
		3: func(c *Client) error {
			_, err := c.Admit(testSpawn, "", ReachHosts, hosts, null(), null(), null())
			return err
		},
		4: func(c *Client) error {
			_, err := c.AdmitMachine(testSpawn, "", 40_001, ReachHosts, hosts, null(), null(), null(), null())
			return err
		},
	} {
		// It is sent, and its answer is none: the connection ends.
		if err := admit(NewClient(path, "net:[1]", nil, nil)); err == nil || strings.Contains(err.Error(), "sending") {
			t.Errorf("an admit of %d files: %v", want, err)
		}
		if got := <-had; got != want {
			t.Errorf("the guard was given %d files of %d", got, want)
		}
	}
}

// A connection that ends is reported before anything dials again, and an
// admit whose answer never came is refused, never counted admitted.
func TestAConnectionsEndIsHandledBeforeAnyRedial(t *testing.T) {
	g := startScripted(t, "net:[7]")
	lost := newLost()
	c := NewClient(g.path, "net:[7]", lost.report, nil)
	netns, udp, tcp := descriptors(t)
	done := make(chan error, 1)
	go func() { _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); done <- err }()
	first := g.accept(t)
	request(t, first)
	answer(t, first, Message{Type: TypeAdmitted, SpawnID: testSpawn})
	if err := <-done; err != nil {
		t.Fatal(err)
	}

	lost.mu.Lock()
	lost.hold = make(chan struct{})
	lost.mu.Unlock()
	first.Close()
	if n := lost.wait(t); n != 1 {
		t.Fatalf("connection %d reported, want 1", n)
	}
	go func() {
		_, err := c.Admit("ffeeddccbbaa99887766554433221100", "", ReachIsland, nil, netns, udp, tcp)
		done <- err
	}()
	g.noDial(t, 300*time.Millisecond)
	close(lost.hold)
	if err := <-done; err == nil {
		t.Fatal("an admit over the ended connection was counted admitted")
	}

	go func() {
		r, err := c.Admit("ffeeddccbbaa99887766554433221100", "", ReachIsland, nil, netns, udp, tcp)
		if err == nil && r.Conn != 2 {
			err = errors.New("not made over the second connection")
		}
		done <- err
	}()
	second := g.accept(t)
	request(t, second)
	answer(t, second, Message{Type: TypeAdmitted, SpawnID: "ffeeddccbbaa99887766554433221100"})
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

// An admit whose connection ends before its answer is refused once the end
// has been reported; a clear of a route of an ended connection asks
// nothing of the guard.
func TestAnAdmitWhoseConnectionEndsIsRefusedAfterTheEndIsHandled(t *testing.T) {
	g := startScripted(t, "net:[7]")
	lost := newLost()
	c := NewClient(g.path, "net:[7]", lost.report, nil)
	netns, udp, tcp := descriptors(t)
	done := make(chan error, 1)
	go func() { _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); done <- err }()
	conn := g.accept(t)
	request(t, conn)
	conn.Close()
	err := <-done
	lost.mu.Lock()
	reported := append([]uint64(nil), lost.lost...)
	lost.mu.Unlock()
	if err == nil || len(reported) != 1 || reported[0] != 1 {
		t.Fatalf("the admit answered %v with ends %v reported, want a refusal after connection 1's end", err, reported)
	}
	if err := c.Clear(testSpawn, Route{Conn: 1}); !errors.Is(err, ErrConnectionGone) {
		t.Fatalf("a clear of an ended connection's route: %v", err)
	}
	g.noDial(t, 200*time.Millisecond)
}

// A packet the guard sends unasked, and an answer that is not one, end the
// connection, and the end is reported.
func TestAnAnswerNotAskedForEndsTheConnection(t *testing.T) {
	g := startScripted(t, "net:[7]")
	lost := newLost()
	c := NewClient(g.path, "net:[7]", lost.report, nil)
	netns, udp, tcp := descriptors(t)
	done := make(chan error, 1)
	go func() { _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); done <- err }()
	conn := g.accept(t)
	request(t, conn)
	answer(t, conn, Message{Type: TypeAdmitted, SpawnID: testSpawn})
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	answer(t, conn, Message{Type: TypeAdmitted, SpawnID: testSpawn})
	if n := lost.wait(t); n != 1 {
		t.Fatalf("connection %d reported", n)
	}
	// The end is reported before it is seen (Client.read): a clear is
	// asked once it is.
	settled(t, c)

	if err := c.Clear(testSpawn, Route{Conn: 1}); !errors.Is(err, ErrConnectionGone) {
		t.Fatalf("a clear of an ended connection's route: %v", err)
	}
	go func() { _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); done <- err }()
	conn = g.accept(t)
	request(t, conn)
	answer(t, conn, Message{Type: TypeCleared, SpawnID: testSpawn})
	if err := <-done; err == nil {
		t.Fatal("a cleared answering an admit was taken")
	}
	if n := lost.wait(t); n != 2 {
		t.Fatalf("connection %d reported, want 2", n)
	}
}

// A guard whose hello names another namespace is no guard of this keeper.
func TestAGuardOfAnotherNamespaceIsRefused(t *testing.T) {
	g := startScripted(t, "net:[8]")
	c := NewClient(g.path, "net:[7]", nil, nil)
	netns, udp, tcp := descriptors(t)
	if _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); err == nil {
		t.Fatal("a guard of another namespace admitted")
	}
	if _, err := NewClient(filepath.Join(t.TempDir(), "none.sock"), "net:[7]", nil, nil).Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); err == nil {
		t.Fatal("no guard admitted")
	}
}

// An admitted the reader handed on just before the connection's end is not
// a live route: Live, asked before the reader reads the end, sees the end
// waiting unread.
func TestAnAdmittedJustBeforeTheEndIsNotLive(t *testing.T) {
	g := startScripted(t, "net:[7]")
	c := NewClient(g.path, "net:[7]", nil, nil)
	hold := make(chan struct{})
	c.answered = func() { <-hold }
	netns, udp, tcp := descriptors(t)
	type result struct {
		r   Route
		err error
	}
	done := make(chan result, 1)
	go func() { r, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); done <- result{r, err} }()
	conn := g.accept(t)
	request(t, conn)
	answer(t, conn, Message{Type: TypeAdmitted, SpawnID: testSpawn})
	got := <-done
	if got.err != nil {
		t.Fatal(got.err)
	}
	if !c.Live(got.r) {
		t.Fatal("a route of a standing connection is not live")
	}
	conn.Close()
	deadline := time.Now().Add(5 * time.Second)
	for c.Live(got.r) && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded poll for the peer's end to arrive
	}
	if c.Live(got.r) {
		t.Fatal("an admitted whose connection ended, its reader held before the end, is live")
	}
	close(hold)
}

// What the guard says by itself of one space ends no other's admit: a route is
// live with such a word unread behind its admitted, and is withdrawn over the
// same connection. The guard's close is seen behind the word all the same.
func TestARouteIsLiveWithAnotherSpacesWordUnread(t *testing.T) {
	v := loadVectors(t)
	g := startScripted(t, "net:[7]")
	told := make(chan struct{}, 1)
	c := NewClient(g.path, "net:[7]", nil, func(string, protocol.RefusedHost) { told <- struct{}{} })
	read := make(chan struct{})
	c.answered = func() { <-read }
	netns, udp, tcp := descriptors(t)
	const other = "ffeeddccbbaa99887766554433221100"
	var r Route
	done := make(chan error, 1)
	go func() { var err error; r, err = c.Admit(other, "", ReachIsland, nil, netns, udp, tcp); done <- err }()
	conn := g.accept(t)
	request(t, conn)
	answer(t, conn, Message{Type: TypeAdmitted, SpawnID: other})
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	say := func() {
		t.Helper()
		if _, err := conn.Write(v.Unreached); err != nil {
			t.Fatal(err)
		}
	}
	say()
	if !c.Live(r) {
		t.Fatal("a route is not live because the guard said something of another space")
	}
	read <- struct{}{}
	<-told
	go func() { done <- c.Clear(other, r) }()
	request(t, conn)
	answer(t, conn, Message{Type: TypeCleared, SpawnID: other})
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	say()
	conn.Close()
	if c.Live(r) {
		t.Fatal("a route is live though the guard closed its connection behind a word unread")
	}
	close(read)
}

// settled waits until c holds no connection: the one it held has ended and
// its end has been handled.
func settled(t *testing.T, c *Client) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		c.mu.Lock()
		l := c.settle()
		c.mu.Unlock()
		if l == nil {
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("the connection's end was never seen")
		}
		time.Sleep(time.Millisecond) // sleep-ok: polls the end the reader marks, within a bound
	}
}

// A change refused with its route withdrawn is ErrRouteWithdrawn, the route
// gone; any other refusal leaves the old reach, and is not.
func TestAChangeRefusedWithItsRouteWithdrawnIsToldApart(t *testing.T) {
	g := startScripted(t, "net:[7]")
	c := NewClient(g.path, "net:[7]", nil, nil)
	netns, udp, tcp := descriptors(t)
	admitted := make(chan Machine, 1)
	go func() {
		m, _ := c.AdmitMachine(testSpawn, "", 30201, ReachNone, nil, netns, udp, tcp, netlinkSocket(t))
		admitted <- m
	}()
	conn := g.accept(t)
	request(t, conn)
	answer(t, conn, Message{Type: TypeAdmitted, SpawnID: testSpawn, Inner: "10.213.0.2", Gateway: "10.213.0.1"})
	m := <-admitted
	done := make(chan error, 1)
	for _, refusal := range []Message{
		{Type: TypeRefused, SpawnID: testSpawn, Reason: "the old reach stands"},
		{Type: TypeRefused, SpawnID: testSpawn, Reason: "withdrawn", Withdrawn: true},
	} {
		go func() { done <- c.Change(testSpawn, m.Route, ReachIsland, nil) }()
		request(t, conn)
		answer(t, conn, refusal)
		err := <-done
		if err == nil || refusal.Withdrawn != errors.Is(err, ErrRouteWithdrawn) {
			t.Fatalf("a change refused as %+v returned %v", refusal, err)
		}
	}
}

// Greets answers the namespace a guard of any namespace judges once it
// greets, asks it nothing, and fails where nothing listens; a cancel ends
// its wait on a guard that has not greeted.
func TestGreetsAnswersTheGreetingGuardsNamespace(t *testing.T) {
	g := startScripted(t, "net:[4026532999]")
	netns, err := Greets(context.Background(), g.path)
	if err != nil || netns != "net:[4026532999]" {
		t.Fatalf("Greets answered %q, %v", netns, err)
	}
	c := g.accept(t)
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	if n, err := c.Read(make([]byte, MaxMessageBytes)); n != 0 || err == nil {
		t.Fatalf("Greets sent %d bytes and left the connection open: %v", n, err)
	}
	if _, err := Greets(context.Background(), filepath.Join(t.TempDir(), "none.sock")); err == nil {
		t.Fatal("Greets answered where no guard listens")
	}
	silent := filepath.Join(t.TempDir(), "silent.sock")
	l, err := net.ListenUnix("unixpacket", &net.UnixAddr{Name: silent, Net: "unixpacket"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	ctx, cancel := context.WithCancel(context.Background())
	answered := make(chan error, 1)
	go func() {
		_, err := Greets(ctx, silent)
		answered <- err
	}()
	// Dialled and accepted, Greets is waiting for the hello when the cancel
	// comes.
	held, err := l.AcceptUnix()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { held.Close() })
	cancel()
	select {
	case err := <-answered:
		if err == nil {
			t.Fatal("Greets answered a guard that never greeted")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the cancel did not end Greets' wait")
	}
}

// What the guard says by itself comes to its keeper between a request and its
// answer and while none waits; what is no such word ends the connection.
func TestTheKeeperIsToldEachNameTheGuardRefuses(t *testing.T) {
	v := loadVectors(t)
	g := startScripted(t, "net:[7]")
	lost, told := newLost(), make(chan string, 4)
	c := NewClient(g.path, "net:[7]", lost.report, func(spawnID string, refused protocol.RefusedHost) {
		told <- spawnID + " " + refused.Host + " " + refused.Reason
	})
	netns, udp, tcp := descriptors(t)
	done := make(chan error, 1)
	go func() { _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); done <- err }()
	conn := g.accept(t)
	request(t, conn)
	write := func(packet []byte) {
		t.Helper()
		if _, err := conn.Write(packet); err != nil {
			t.Fatal(err)
		}
	}
	write(v.Unreached)
	answer(t, conn, Message{Type: TypeAdmitted, SpawnID: testSpawn})
	if err := <-done; err != nil {
		t.Fatalf("the admit after an unreached: %v", err)
	}
	write(v.Unreached)
	for range 2 {
		if got := <-told; got != testSpawn+" raw.githubusercontent.com not_named" {
			t.Errorf("the keeper is told %q", got)
		}
	}
	for _, n := range v.NotUnreached {
		m, err := Decode(n.Message)
		if err != nil || checkUnreached(m) == nil {
			t.Errorf("%s is taken as an unreached (%v)", n.Why, err)
		}
	}
	write(v.NotUnreached[0].Message)
	lost.wait(t)
}

// Whoever asks what the guard has said has all of it that was said before: none
// is still on its way to them. A keeper that was given nobody to tell goes on.
func TestWhatTheGuardSaidIsHeardBeforeWhatIsAskedNext(t *testing.T) {
	v := loadVectors(t)
	for _, unheard := range []bool{false, true} {
		g := startScripted(t, "net:[7]")
		var told atomic.Int32
		tell := func(string, protocol.RefusedHost) {
			time.Sleep(time.Millisecond) // sleep-ok: a hearer that takes its time
			told.Add(1)
		}
		if unheard {
			tell = nil
		}
		c := NewClient(g.path, "net:[7]", nil, tell)
		c.Heard()
		netns, udp, tcp := descriptors(t)
		done := make(chan error, 1)
		go func() { _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); done <- err }()
		conn := g.accept(t)
		request(t, conn)
		answer(t, conn, Message{Type: TypeAdmitted, SpawnID: testSpawn})
		if err := <-done; err != nil {
			t.Fatal(err)
		}
		for round := range 20 {
			for range 3 {
				if _, err := conn.Write(v.Unreached); err != nil {
					t.Fatal(err)
				}
			}
			if c.Heard(); !unheard && int(told.Load()) != 3*(round+1) {
				t.Fatalf("%d of %d were told", told.Load(), 3*(round+1))
			}
		}
	}
}

// Once the guard's connection has ended it says nothing more: the exits of the
// spaces that are killed for it, as its loss is handled, wait for nothing.
func TestNothingIsWaitedForOfAConnectionThatHasEnded(t *testing.T) {
	g := startScripted(t, "net:[7]")
	var c *Client
	waited := make(chan time.Duration, 1)
	c = NewClient(g.path, "net:[7]", func(uint64) {
		at := time.Now()
		c.Heard()
		waited <- time.Since(at)
	}, nil)
	netns, udp, tcp := descriptors(t)
	done := make(chan error, 1)
	go func() { _, err := c.Admit(testSpawn, "", ReachIsland, nil, netns, udp, tcp); done <- err }()
	conn := g.accept(t)
	request(t, conn)
	answer(t, conn, Message{Type: TypeAdmitted, SpawnID: testSpawn})
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	conn.Close()
	if took := <-waited; took >= heardBound {
		t.Fatalf("an exit waited %s for a guard that had ended", took)
	}
}
