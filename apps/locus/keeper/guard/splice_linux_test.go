// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package guard

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// certified is a certificate of its own key for names, and the pool that
// trusts it alone.
func certified(names ...string) (tls.Certificate, *x509.CertPool, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: names[0]}, DNSNames: names,
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), IsCA: true, BasicConstraintsValid: true}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	pool := x509.NewCertPool()
	pool.AddCert(leaf)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key, Leaf: leaf}, pool, nil
}

// hosting is one TLS server for every name on one address, as a content
// network's is: it echoes each connection until its client ends it, and then
// says goodbye. It counts the connections made to it and keeps every byte
// that came.
type hosting struct {
	net.Listener
	config *tls.Config
	pool   *x509.CertPool
	// guarded is the places of every route that reaches it.
	guarded *places
	// whose is who the next splice to it is of.
	whose string
	// silent has it send nothing once its client has ended.
	silent bool
	ended  atomic.Int32
	made   atomic.Int32
	mu     sync.Mutex
	came   bytes.Buffer
}

func hostNames(t *testing.T, change func(*tls.Config)) *hosting {
	t.Helper()
	cert, pool, err := certified("allowed.test", "other.test", "second.test")
	if err != nil {
		t.Fatal(err)
	}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	s := &hosting{guarded: newPlaces(maxGuarded), whose: "home/person", Listener: l, config: &tls.Config{Certificates: []tls.Certificate{cert}}, pool: pool}
	if change != nil {
		change(s.config)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			s.made.Add(1)
			go func() {
				defer c.Close()
				conn := tls.Server(&keeping{Conn: c, s: s}, s.config)
				_, _ = io.Copy(conn, conn)
				if s.silent {
					s.ended.Add(1)
					<-t.Context().Done()
					return
				}
				_, _ = conn.Write([]byte("goodbye"))
				_ = conn.CloseWrite()
			}()
		}
	}()
	return s
}

// keeping keeps what is read of a connection in s.
type keeping struct {
	net.Conn
	s *hosting
}

func (k *keeping) Read(b []byte) (int, error) {
	n, err := k.Conn.Read(b)
	k.s.mu.Lock()
	k.s.came.Write(b[:n])
	k.s.mu.Unlock()
	return n, err
}

func (s *hosting) bytes() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	return bytes.Clone(s.came.Bytes())
}

// The two addresses the tests' connections were made to.
var firstAddress, secondAddress = netip.MustParseAddr("203.0.113.50"), netip.MustParseAddr("203.0.113.51")

// splicing is a splice on the loopback, whose connections were made to `to`,
// and which, once dialling is set, closes it and never reaches a server.
type splicing struct {
	*splice
	// unreached are the names it refused as none of its hosts.
	unreached chan string
	to        atomic.Pointer[netip.AddrPort]
	dialling  atomic.Pointer[chan struct{}]
}

func named(hosts map[string]netip.Addr) hostSet {
	out := hostSet{named: map[string]map[netip.Addr]bool{}}
	for h, a := range hosts {
		out.named[h] = map[netip.Addr]bool{a: true}
	}
	return out
}

func spliceTo(t *testing.T, s *hosting, hosts hostSet) *splicing {
	t.Helper()
	return spliceFrom(t, s, netip.MustParseAddr("127.0.0.1"), hosts)
}

func spliceFrom(t *testing.T, s *hosting, inner netip.Addr, hosts hostSet) *splicing {
	t.Helper()
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	out := &splicing{unreached: make(chan string, 64)}
	at := netip.AddrPortFrom(firstAddress, tlsPort)
	out.to.Store(&at)
	out.splice = startSplice(l.(*net.TCPListener), inner, hosts, s.guarded, s.whose, func(name, _ string) { out.unreached <- name },
		func(*net.TCPConn) (netip.AddrPort, error) { return *out.to.Load(), nil },
		func(ctx context.Context, _ netip.AddrPort) (*net.TCPConn, error) {
			if dialling := out.dialling.Load(); dialling != nil {
				close(*dialling)
				<-ctx.Done()
				return nil, ctx.Err()
			}
			c, err := (&net.Dialer{}).DialContext(ctx, "tcp4", s.Addr().String())
			if err != nil {
				return nil, err
			}
			return c.(*net.TCPConn), nil
		})
	t.Cleanup(out.stop)
	return out
}

func (s *splicing) connect(t *testing.T) *net.TCPConn {
	t.Helper()
	c, err := net.Dial("tcp4", s.listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	_ = c.SetDeadline(time.Now().Add(20 * time.Second))
	t.Cleanup(func() { c.Close() })
	return c.(*net.TCPConn)
}

func (s *splicing) ask(t *testing.T, server *hosting, name string, change func(*tls.Config)) (*tls.Conn, error) {
	t.Helper()
	config := &tls.Config{ServerName: name, RootCAs: server.pool}
	if change != nil {
		change(config)
	}
	c := tls.Client(s.connect(t), config)
	return c, c.Handshake()
}

// echoes is whether c still carries a line there and back.
func echoes(c net.Conn, line string) error {
	if _, err := c.Write([]byte(line)); err != nil {
		return err
	}
	got := make([]byte, len(line))
	if _, err := io.ReadFull(c, got); err != nil {
		return err
	}
	if string(got) != line {
		return fmt.Errorf("%q came back as %q", line, got)
	}
	return nil
}

func mustEcho(t *testing.T, c net.Conn, line string) {
	t.Helper()
	if err := echoes(c, line); err != nil {
		t.Fatalf("%s: %v", line, err)
	}
}

// A connection asking for a host of the route's is the program's and the
// server's own: the server's certificate is what the client is shown, the
// server is sent the client's bytes alone, and each side's end reaches the
// other with what was still to come. Another name at the same address is
// refused, and nothing of it reaches the server.
func TestAConnectionIsPassedByTheNameItAsksFor(t *testing.T) {
	server := hostNames(t, nil)
	s := spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress}))

	for _, version := range []uint16{tls.VersionTLS12, tls.VersionTLS13} {
		at := func(c *tls.Config) { c.MinVersion, c.MaxVersion = version, version }
		before := server.made.Load()
		_, err := s.ask(t, server, "other.test", at)
		if err == nil || !strings.Contains(err.Error(), "remote error: tls: unrecognized name") {
			t.Errorf("version %x: another name at the address: %v, want the alert unrecognized_name", version, err)
		}
		if server.made.Load() != before || len(server.bytes()) != 0 && version == tls.VersionTLS12 {
			t.Fatalf("version %x: a refused name reached the server", version)
		}
		c, err := s.ask(t, server, "Allowed.TEST", at)
		if err != nil {
			t.Fatalf("version %x: %v", version, err)
		}
		if shown := c.ConnectionState().PeerCertificates[0]; !shown.Equal(server.config.Certificates[0].Leaf) {
			t.Fatalf("version %x: the client is shown another certificate than the server's", version)
		}
		mustEcho(t, c, "over the route")
		if err := c.CloseWrite(); err != nil {
			t.Fatal(err)
		}
		if rest, err := io.ReadAll(c); err != nil || string(rest) != "goodbye" {
			t.Errorf("version %x: after the client's end the server's last words are %q (%v)", version, rest, err)
		}
	}
	for range 2 {
		if name := <-s.unreached; name == "" || name == "allowed.test" {
			t.Errorf("the name refused is told as %q", name)
		}
	}
	if s.passed.Load() != 2 || s.refused.Load() != 2 {
		t.Errorf("%d passed and %d refused, want 2 and 2", s.passed.Load(), s.refused.Load())
	}
}

// The server is sent a ClientHello byte for byte, in the records it came in.
func TestAClientHelloReachesItsServerAsItCame(t *testing.T) {
	server := hostNames(t, nil)
	s := spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress}))
	sent := inRecords(goHello(t, "allowed.test")[recordHeaderBytes:], 11)
	c := s.connect(t)
	for part := range len(sent) {
		if part%200 == 0 {
			time.Sleep(time.Millisecond) // sleep-ok: the hello comes in many segments
		}
		if _, err := c.Write(sent[part : part+1]); err != nil {
			t.Fatal(err)
		}
	}
	if kind, _, _, err := readRecordHeader(c); err != nil || kind != recordHandshake {
		t.Fatalf("the server answered a record of type %d: %v", kind, err)
	}
	if got := server.bytes(); !bytes.Equal(got, sent) {
		t.Errorf("the server was sent %d bytes, not the client's own %d", len(got), len(sent))
	}
}

// Whatever names no host of the route's at the address it was made to is
// refused, and the server never hears of it.
func TestWhatTheRouteDoesNotHoldReachesNoServer(t *testing.T) {
	server := hostNames(t, nil)
	s := spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress, "second.test": secondAddress}))
	refused := func(s *splicing, why string, stream []byte) {
		t.Helper()
		// One refused as it is taken may be reset before it is whole here.
		dialled, err := net.Dial("tcp4", s.listener.Addr().String())
		if errors.Is(err, unix.ECONNRESET) {
			return
		}
		if err != nil {
			t.Fatal(err)
		}
		defer dialled.Close()
		c := dialled.(*net.TCPConn)
		_ = c.SetDeadline(time.Now().Add(20 * time.Second))
		_, _ = c.Write(stream)
		_ = c.CloseWrite()
		if got, _ := io.ReadAll(c); len(got) != 0 && !bytes.Equal(got, unrecognizedName) {
			t.Errorf("%s was answered %q", why, got)
		}
	}
	for why, stream := range map[string][]byte{
		"HTTP": []byte("GET / HTTP/1.1\r\nHost: allowed.test\r\n\r\n"), "SSH": []byte("SSH-2.0-x\r\n"), "nothing": nil,
		"no name": inRecords(hello(), 512), "an address": inRecords(hello(asks("203.0.113.50")), 512),
		"another host's name": inRecords(hello(asks("second.test")), 512), "a name under it": inRecords(hello(asks("a.allowed.test")), 512),
		"a name over it": inRecords(hello(asks("test")), 512), "two names": inRecords(hello(asks("allowed.test", "other.test")), 512),
	} {
		refused(s, why, stream)
	}
	ok := inRecords(goHello(t, "allowed.test")[recordHeaderBytes:], 512)
	for why, to := range map[string]string{"another port": "203.0.113.50:8443", "another host's address": "203.0.113.51:443", "an address of none": "203.0.113.52:443"} {
		at := netip.MustParseAddrPort(to)
		s.to.Store(&at)
		refused(s, why, ok)
	}
	at := netip.AddrPortFrom(firstAddress, tlsPort)
	s.to.Store(&at)
	refused(spliceFrom(t, server, netip.MustParseAddr("127.0.0.2"), named(map[string]netip.Addr{"allowed.test": firstAddress})), "another source", ok)
	if n := server.made.Load(); n != 0 {
		t.Fatalf("the server was reached %d times", n)
	}
	if _, err := s.ask(t, server, "allowed.test", nil); err != nil || server.made.Load() != 1 {
		t.Fatalf("the control: %v, %d reached", err, server.made.Load())
	}
}

// A client that hides the name it asks for, or sends a decoy of one as
// Chromium does, is told by an alert, and its server never hears of it.
func TestAHiddenNameIsRefusedByAnAlert(t *testing.T) {
	server := hostNames(t, nil)
	s := spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress}))
	for _, kind := range []int{extensionEncryptedHello, extensionEncryptedName} {
		c := s.connect(t)
		if _, err := c.Write(inRecords(hello(asks("allowed.test"), extension(kind, 0)), 512)); err != nil {
			t.Fatal(err)
		}
		if got, err := io.ReadAll(c); err != nil || !bytes.Equal(got, unrecognizedName) {
			t.Errorf("extension %#x was answered %x (%v)", kind, got, err)
		}
	}
	if n := server.made.Load(); n != 0 || s.refused.Load() != 2 {
		t.Errorf("the server was reached %d times, %d refused", n, s.refused.Load())
	}
}

// Once one side has ended, the other has its bound for all it still sends: a
// side that ended and reads nothing more holds its place no longer than that,
// whichever side it is.
func TestAHalfClosedPeerThatReadsNothingIsLetGo(t *testing.T) {
	const bound = 300 * time.Millisecond
	for _, c := range []struct {
		name string
		// ends is what one side does once greeted, and floods the other.
		clientEnds bool
	}{{"the client ends and reads nothing", true}, {"the server ends and reads nothing", false}} {
		t.Run(c.name, func(t *testing.T) {
			greeted := make(chan net.Conn, 1)
			server := hostNames(t, nil)
			raw, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer raw.Close()
			go func() {
				conn, err := raw.Accept()
				if err != nil {
					return
				}
				if _, err := readClientHello(conn); err != nil {
					t.Errorf("the server's hello: %v", err)
				}
				_, _ = conn.Write(inRecords(message(handshakeServerHello, join([]byte{3, 3}, make([]byte, 32), vec(1), []byte{0x13, 1, 0}, vec(2))), 512))
				greeted <- conn
			}()
			server.Listener.Close()
			server.Listener = raw
			s := spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress}))
			s.mu.Lock()
			s.halfClosed = bound
			s.mu.Unlock()
			client := net.Conn(s.connect(t))
			if _, err := client.Write(goHello(t, "allowed.test")); err != nil {
				t.Fatal(err)
			}
			far := <-greeted
			defer far.Close()
			ended, floods := client, far
			if !c.clientEnds {
				ended, floods = far, client
			}
			if err := ended.(*net.TCPConn).CloseWrite(); err != nil {
				t.Fatal(err)
			}
			// More than every buffer between the two holds, so its writer waits
			// on the side that reads nothing.
			_ = floods.SetDeadline(time.Now().Add(20 * time.Second))
			began := time.Now()
			if _, err := io.Copy(floods, io.LimitReader(&repeated{make([]byte, 1<<16)}, 256<<20)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
				t.Errorf("a peer that reads nothing was sent everything or held on: %v after %s", err, time.Since(began))
			}
			for deadline := time.Now().Add(10 * time.Second); server.guarded.count() != 0; time.Sleep(5 * time.Millisecond) { // sleep-ok: a bounded poll of the places held
				if time.Now().After(deadline) {
					t.Fatal("its place is still held")
				}
			}
		})
	}
}

// A server that asks for the ClientHello again is asked for the same name or
// for nothing: a second hello for another, which that server would serve, is
// not passed.
func TestASecondClientHelloIsForTheFirstsName(t *testing.T) {
	// Which of the two curves the client sends a share for at once is its
	// own to say: the server that takes the other alone asks it again.
	curves := []tls.CurveID{tls.X25519, tls.CurveP384}
	again := func(c *tls.Config) { c.MinVersion, c.CurvePreferences = tls.VersionTLS13, curves }
	var server *hosting
	var s *splicing
	var c *tls.Conn
	for _, curve := range curves {
		server = hostNames(t, func(c *tls.Config) { c.CurvePreferences = []tls.CurveID{curve} })
		s = spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress}))
		var err error
		if c, err = s.ask(t, server, "allowed.test", again); err != nil {
			t.Fatalf("a server that takes %s alone: %v", curve, err)
		}
		if c.ConnectionState().HelloRetryRequest {
			break
		}
	}
	if !c.ConnectionState().HelloRetryRequest {
		t.Fatal("neither server asked the client for its hello again")
	}
	mustEcho(t, c, "after its second hello")

	// The same exchange, its second hello for another name.
	near, far := net.Pipe()
	defer near.Close()
	defer far.Close()
	config := &tls.Config{ServerName: "allowed.test"}
	again(config)
	go func() { _ = tls.Client(near, config).Handshake() }()
	first, err := readClientHello(far)
	if err != nil {
		t.Fatal(err)
	}
	before := len(server.bytes())
	conn := s.connect(t)
	// Sent at once, before the server's answer says that it asks again.
	// Its records are of TLS 1.2's version, as the server holds every record
	// after the first hello's to.
	second := inRecords(hello(asks("other.test")), 512)
	second[2] = 3
	if _, err := conn.Write(join(first.records, []byte{recordChangeCipherSpec, 3, 3, 0, 1, 1}, second)); err != nil {
		t.Fatal(err)
	}
	if read, asked, err := readServerHello(conn); err != nil || !asked {
		t.Fatalf("the server answered %x, %v", read, err)
	}
	if _, err := io.Copy(io.Discard, conn); err == nil {
		t.Error("a second hello for another name ended the connection as any other")
	}
	if got := server.bytes()[before:]; bytes.Contains(got, []byte("other.test")) || !bytes.HasPrefix(got, first.records) {
		t.Errorf("the server was sent the second hello for another name: %x", got[min(len(got), len(first.records)):])
	}
}

// A change ends each connection to a host the route no longer holds, at that
// address, as it answers, and no other; a reach of every host ends none.
func TestAChangeEndsTheConnectionsItDrops(t *testing.T) {
	server := hostNames(t, nil)
	both := map[string]netip.Addr{"allowed.test": firstAddress, "other.test": firstAddress}
	s := spliceTo(t, server, named(both))
	opened := func(name string) *tls.Conn {
		t.Helper()
		c, err := s.ask(t, server, name, nil)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		mustEcho(t, c, "opened")
		return c
	}
	kept, dropped := opened("allowed.test"), opened("other.test")
	s.allow(hostSet{every: true})
	mustEcho(t, kept, "every host")
	mustEcho(t, dropped, "every host")
	s.allow(named(map[string]netip.Addr{"allowed.test": firstAddress}))
	if err := echoes(dropped, "dropped"); err == nil {
		t.Error("a dropped host's connection still passes")
	}
	mustEcho(t, kept, "still held")
	if _, err := s.ask(t, server, "other.test", nil); err == nil {
		t.Error("a dropped host is still reached")
	}
	s.allow(named(map[string]netip.Addr{"allowed.test": secondAddress}))
	if err := echoes(kept, "moved"); err == nil {
		t.Error("a connection to an address no longer the host's still passes")
	}
	s.allow(named(both))
	last := opened("allowed.test")
	s.allow(hostSet{})
	if err := echoes(last, "none"); err == nil {
		t.Error("a connection still passes under a reach of none")
	}
}

// The route's end leaves nothing: a connection that has said nothing yet,
// one whose server is being dialled and one that passes have all ended when
// stop answers, and so has every goroutine of theirs.
func TestAStoppedSpliceLeavesNothing(t *testing.T) {
	server := hostNames(t, nil)
	s := spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress, "second.test": secondAddress}))
	passing, err := s.ask(t, server, "allowed.test", nil)
	if err != nil {
		t.Fatal(err)
	}
	mustEcho(t, passing, "passing")
	silent := s.connect(t)
	at, dialling := netip.AddrPortFrom(secondAddress, tlsPort), make(chan struct{})
	s.to.Store(&at)
	s.dialling.Store(&dialling)
	waiting := s.connect(t)
	if _, err := waiting.Write(goHello(t, "second.test")); err != nil {
		t.Fatal(err)
	}
	<-dialling
	began := time.Now()
	s.stop()
	if took := time.Since(began); took > 2*time.Second {
		t.Errorf("the stop took %s", took)
	}
	for name, c := range map[string]net.Conn{"passing": passing.NetConn(), "silent": silent, "waiting": waiting} {
		if _, err := io.ReadAll(c); err == nil {
			t.Errorf("the %s connection ended as if its server had ended it", name)
		}
	}
	s.mu.Lock()
	left := len(s.open)
	s.mu.Unlock()
	if left != 0 {
		t.Errorf("%d connections are still held", left)
	}
	if c, err := net.Dial("tcp4", s.listener.Addr().String()); err == nil {
		c.Close()
		t.Error("the listener still takes connections")
	}
}

// A client that says nothing is let go once its time is up, and one past the
// route's bound, or past every route's together, at once.
func TestASilentClientIsLetGo(t *testing.T) {
	server := hostNames(t, nil)
	s := spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress}))
	began := time.Now()
	silent := make([]*net.TCPConn, maxSpliced)
	for i := range silent {
		silent[i] = s.connect(t)
	}
	turnedAway := func(what string, s *splicing) {
		t.Helper()
		past, err := net.Dial("tcp4", s.listener.Addr().String())
		if err == nil {
			defer past.Close()
			_, err = io.ReadAll(past)
		}
		if !errors.Is(err, unix.ECONNRESET) || time.Since(began) >= helloTimeout {
			t.Errorf("a connection past %s ended with %v after %s", what, err, time.Since(began))
		}
	}
	turnedAway("the route's bound", s)
	another := spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress}))
	var others []*held
	for server.guarded.count() < maxGuarded {
		others = append(others, server.guarded.take("home/person", func() {}))
	}
	turnedAway("every route's bound", another)
	for _, h := range others {
		server.guarded.leave(h)
	}
	for _, c := range silent {
		if _, err := io.ReadAll(c); err == nil {
			t.Fatal("a silent connection ended as if its server had ended it")
		}
	}
	if took := time.Since(began); took < helloTimeout || took > helloTimeout+10*time.Second {
		t.Errorf("the silent connections were let go after %s", took)
	}
	if _, err := s.ask(t, server, "allowed.test", nil); err != nil {
		t.Errorf("the next connection: %v", err)
	}
}

// newPlace is the place in p that is not in seen yet, which it is then.
func newPlace(t *testing.T, p *places, seen map[*held]bool) *held {
	t.Helper()
	p.mu.Lock()
	defer p.mu.Unlock()
	for h := range p.held {
		if !seen[h] {
			seen[h] = true
			return h
		}
	}
	t.Fatal("no place is taken anew")
	return nil
}

// rests waits until what went through the connection of h is noted. That is done
// after the bytes came out, so whoever read them may be ahead of the note, and
// use another connection before it is made.
func rests(h *held) {
	last := h.passed.Load()
	for still := 0; still < 50; still++ {
		time.Sleep(2 * time.Millisecond) // sleep-ok: the note has no other sign than that it stands
		if now := h.passed.Load(); now != last {
			last, still = now, 0
		}
	}
}

// With every place taken, another home's next connection is served, and the
// one it takes the place of is broken off: that which passed nothing longest.
func TestAFullGuardServesWhoeverHoldsLess(t *testing.T) {
	server := hostNames(t, nil)
	server.guarded = newPlaces(3)
	of := func(whose string) *splicing {
		server.whose = whose
		return spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress}))
	}
	one, other := of("a/one"), of("b/one")
	var open []*tls.Conn
	var places []*held
	seen := map[*held]bool{}
	for i := range 3 {
		c, err := one.ask(t, server, "allowed.test", nil)
		if err != nil {
			t.Fatal(err)
		}
		mustEcho(t, c, fmt.Sprint("connection ", i))
		open, places = append(open, c), append(places, newPlace(t, server.guarded, seen))
		rests(places[i])
	}
	mustEcho(t, open[0], "still at work")
	rests(places[0])
	c, err := other.ask(t, server, "allowed.test", nil)
	if err != nil {
		t.Fatalf("another home's connection: %v", err)
	}
	mustEcho(t, c, "served")
	if err := echoes(open[1], "idle"); err == nil {
		t.Error("the idlest connection still passes")
	}
	mustEcho(t, open[0], "still at work")
	mustEcho(t, open[2], "and this one")
}

// What a connection passed is what went through it. One that its client only
// ended says nothing by that and is still the idlest, and one that a server
// alone sends on, or that is as far as its handshake, is at work.
func TestTheIdlestIsWhatNothingWentThroughLongest(t *testing.T) {
	server := hostNames(t, nil)
	server.guarded, server.silent = newPlaces(3), true
	server.whose = "a/one"
	hosts := named(map[string]netip.Addr{"allowed.test": firstAddress})
	one := spliceTo(t, server, hosts)
	server.whose = "b/one"
	other := spliceTo(t, server, hosts)
	var open []*tls.Conn
	var places []*held
	seen := map[*held]bool{}
	for range 3 {
		c, err := one.ask(t, server, "allowed.test", nil)
		if err != nil {
			t.Fatal(err)
		}
		open, places = append(open, c), append(places, newPlace(t, server.guarded, seen))
	}
	for i, c := range open {
		mustEcho(t, c, "in turn")
		rests(places[i])
	}
	// The first is the idlest, and ends its side with nothing more to say.
	if err := open[0].NetConn().(*net.TCPConn).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(10 * time.Second); server.ended.Load() == 0; time.Sleep(time.Millisecond) { // sleep-ok: a bounded poll for the end to come through
		if time.Now().After(deadline) {
			t.Fatal("its end did not come to the server")
		}
	}
	if _, err := other.ask(t, server, "allowed.test", nil); err != nil {
		t.Fatalf("another home's connection: %v", err)
	}
	mustEcho(t, open[1], "still at work")
	mustEcho(t, open[2], "still at work")
	_ = open[0].SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := open[0].NetConn().Read(make([]byte, 1)); !errors.Is(err, unix.ECONNRESET) {
		t.Errorf("the one that only ended its side goes on: %v", err)
	}
	// What goes out counts either way, the handshake's bytes among it.
	moves, near, far := 0, moved{io.Discard, nil}, []int{0, 1, 5}
	near.moves = func() { moves++ }
	for _, n := range far {
		_, _ = near.Write(make([]byte, n))
	}
	if moves != 2 {
		t.Errorf("%d writes of %v bytes count", moves, far)
	}
}

// A connection either side breaks off is broken off on the other.
func TestABrokenConnectionIsBrokenOnBothSides(t *testing.T) {
	server := hostNames(t, nil)
	s := spliceTo(t, server, named(map[string]netip.Addr{"allowed.test": firstAddress}))
	c, err := s.ask(t, server, "allowed.test", nil)
	if err != nil {
		t.Fatal(err)
	}
	mustEcho(t, c, "whole")
	reset(c.NetConn().(*net.TCPConn))
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(5 * time.Millisecond) { // sleep-ok: a bounded poll of the splice's record
		s.mu.Lock()
		left := len(s.open)
		s.mu.Unlock()
		if left == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the server's side outlives the client's")
		}
	}
}

// A connection no rule sent to the listener was made to the listener itself,
// or to nothing the kernel knows: either way to no host's port.
func TestAConnectionMadeToTheListenerItselfIsNoHosts(t *testing.T) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	c, err := net.Dial("tcp4", l.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	taken, err := l.(*net.TCPListener).AcceptTCP()
	if err != nil {
		t.Fatal(err)
	}
	defer taken.Close()
	if to, err := dialledAddress(taken); err == nil && to.String() != l.Addr().String() || err != nil && !errors.Is(err, unix.ENOENT) && !errors.Is(err, unix.ENOPROTOOPT) {
		t.Errorf("made to %s (%v)", to, err)
	}
}
