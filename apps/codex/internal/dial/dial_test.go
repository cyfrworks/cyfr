// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package dial

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tailscale/tailcat"
	"go4.org/mem"
	"tailscale.com/derp/derpserver"
	"tailscale.com/net/netmon"
	"tailscale.com/net/stun/stuntest"
	"tailscale.com/net/tshttpproxy"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/types/nettype"
	"tailscale.com/util/eventbus"

	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/repotest"
)

const port = 4000

// server is a CYFR's end of the link on a relay of its own on loopback, that
// says whose request it answers.
type server struct {
	key    key.NodePrivate
	psk    tailcat.PresharedKey
	region *tailcfg.DERPRegion
	relay  *httptest.Server
	link   link.Link

	mu     sync.Mutex
	stops  func()
	admits map[key.NodePublic]bool
	asked  int // how often the hook was
}

func newServer(t *testing.T) *server {
	t.Helper()
	minted, err := link.Mint()
	if err != nil {
		t.Fatal(err)
	}
	private, psk, err := link.ParseKey(minted)
	if err != nil {
		t.Fatal(err)
	}
	s := &server{key: key.NodePrivateFromRaw32(mem.B(private[:])), psk: psk, admits: map[key.NodePublic]bool{}}
	d := derpserver.New(key.NewNode(), logger.Discard)
	s.relay = httptest.NewUnstartedServer(derpserver.Handler(d))
	s.relay.Config.ErrorLog = log.New(io.Discard, "", 0)
	s.relay.Config.TLSNextProto = map[string]func(*http.Server, *tls.Conn, http.Handler){}
	s.relay.StartTLS()
	stun, stunDone := stuntest.ServeWithPacketListener(t, nettype.Std{})
	s.region = &tailcfg.DERPRegion{RegionID: 1, RegionCode: "test", Nodes: []*tailcfg.DERPNode{{
		Name: "t1", RegionID: 1, HostName: "127.0.0.1", IPv4: "127.0.0.1", IPv6: "none",
		STUNPort: stun.Port, DERPPort: s.relay.Listener.Addr().(*net.TCPAddr).Port,
		InsecureForTests: true, STUNTestIP: "127.0.0.1",
	}}}
	t.Cleanup(func() {
		s.stop()
		s.relay.CloseClientConnections()
		s.relay.Close()
		d.Close()
		stunDone()
	})
	s.start(t)
	return s
}

func (s *server) start(t *testing.T) {
	t.Helper()
	of := &tailcat.Server{Key: s.key, PresharedKey: s.psk, Region: s.region,
		Logf: logger.Discard,
		AllowClient: func(k key.NodePublic) bool {
			s.mu.Lock()
			defer s.mu.Unlock()
			s.asked++
			return s.admits[k]
		}}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	ln, err := of.Listen(ctx, "tcp", fmt.Sprintf(":%d", port))
	if err != nil {
		t.Fatal(err)
	}
	s.link = link.Link{Port: port, Tailcat: of.TailcatAddr(), Home: link.HomeKey{7}}
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go echo(conn)
		}
	}()
	s.stops = func() { ln.Close(); of.Close() }
}

func (s *server) stop() {
	if s.stops != nil {
		s.stops()
		s.stops = nil
	}
}

// echo says every line back, and "bye" after the other side has ended.
func echo(conn net.Conn) {
	defer conn.Close()
	lines := bufio.NewReader(conn)
	for {
		line, err := lines.ReadString('\n')
		if err != nil {
			io.WriteString(conn, "bye\n")
			return
		}
		io.WriteString(conn, line)
	}
}

// lets is the installation's key in the app's text, let in.
func (s *server) lets() (text string, k key.NodePrivate) {
	k = key.NewNode()
	raw := k.Raw32()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.admits[k.Public()] = true
	return hex.EncodeToString(raw[:]), k
}

// onLoopback is Open for a relay on this computer, which Open refuses.
func onLoopback(l link.Link, k key.NodePrivate) (*Dialer, error) {
	ci, err := tailcat.ParseAddr(l.Tailcat)
	if err != nil {
		return nil, err
	}
	node := ci.Region[0].Nodes[0]
	return open(l, k, []relay{{name: node.HostName, at: []netip.Addr{netip.MustParseAddr(node.IPv4)}}}, logger.Discard)
}

// relayAt is l with its relay at port of this computer.
func relayAt(t *testing.T, l link.Link, port int) link.Link {
	t.Helper()
	ci, err := tailcat.ParseAddr(l.Tailcat)
	if err != nil {
		t.Fatal(err)
	}
	ci.Region[0].Nodes[0].DERPPort = port
	l.Tailcat = ci.Addr()
	return l
}

func dialer(t *testing.T, s *server) *Dialer {
	t.Helper()
	_, k := s.lets()
	d, err := onLoopback(s.link, k)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	return d
}

// says is what comes back of line through conn.
func says(t *testing.T, conn net.Conn, line string) string {
	t.Helper()
	conn.SetDeadline(time.Now().Add(20 * time.Second))
	if _, err := io.WriteString(conn, line+"\n"); err != nil {
		t.Fatal(err)
	}
	back, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSuffix(back, "\n")
}

func opens(t *testing.T, d *Dialer) net.Conn {
	t.Helper()
	conn, err := d.Dial(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	return conn
}

// A server that began anew under its key knows no client of before. The next
// connection reaches it all the same, with nothing begun anew here.
func TestAServerThatBeganAnewIsReached(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	d := dialer(t, s)
	if back := says(t, opens(t, d), "one"); back != "one" {
		t.Fatalf("heard %q", back)
	}
	s.stop()
	s.start(t)
	if back := says(t, opens(t, d), "two"); back != "two" {
		t.Fatalf("heard %q", back)
	}
}

// A connection that the server's end refuses ends nobody else's: whoever says
// no is there.
func TestAnotherConnectionIsLeftAlone(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	d := dialer(t, s)
	conn := opens(t, d)
	says(t, conn, "one")
	c := d.current()
	if conn, err := d.dial(context.Background(), port+1); err == nil {
		conn.Close()
		t.Fatal("a port nobody has was answered")
	}
	if d.current() != c {
		t.Error("the client was replaced though somebody answered through it")
	}
	if back := says(t, conn, "two"); back != "two" {
		t.Errorf("the other connection heard %q", back)
	}
}

// The way out is another by another card, another address or another proxy, and
// by nothing beside.
func TestWhatTheWayOutIs(t *testing.T) {
	addr := netip.MustParsePrefix
	state := func(change func(*netmon.State)) string {
		st := &netmon.State{DefaultRouteInterface: "en0", InterfaceIPs: map[string][]netip.Prefix{
			"en0": {addr("192.0.2.4/24"), addr("2001:db8::4/64")}, "br0": {addr("172.17.0.1/16")},
		}}
		change(st)
		return outward(st)
	}
	as := state(func(*netmon.State) {})
	for name, row := range map[string]struct {
		change    func(*netmon.State)
		isAnother bool
	}{
		"nothing":          {func(*netmon.State) {}, false},
		"in another order": {func(st *netmon.State) { slices.Reverse(st.InterfaceIPs["en0"]) }, false},
		"a network beside": {func(st *netmon.State) { st.InterfaceIPs["br1"] = st.InterfaceIPs["br0"] }, false},
		"another card":     {func(st *netmon.State) { st.DefaultRouteInterface = "br0" }, true},
		"tomorrow's address": {func(st *netmon.State) {
			st.InterfaceIPs["en0"] = append(st.InterfaceIPs["en0"], addr("2001:db8::5/64"))
		}, false},
		"no card":            {func(st *netmon.State) { st.DefaultRouteInterface = "" }, true},
		"another address":    {func(st *netmon.State) { st.InterfaceIPs["en0"][0] = addr("192.0.2.5/24") }, true},
		"an address is gone": {func(st *netmon.State) { st.InterfaceIPs["en0"] = st.InterfaceIPs["en0"][:1] }, true},
		"a proxy":            {func(st *netmon.State) { st.HTTPProxy = "http://proxy.example:3128" }, true},
	} {
		if is := state(row.change) != as; is != row.isAnother {
			t.Errorf("%s: another way out: %t", name, is)
		}
	}
}

// Once the network changed a new client is in the old one's place: what was
// open is over, and the next connection is opened by the new one. No client
// watches the network itself: that would take its port again by its number.
func TestAChangeOfTheNetworkBeginsAnew(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	d := dialer(t, s)
	conn := opens(t, d)
	says(t, conn, "one")
	before := d.current()
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	// As once containers have a network of their own.
	d.changed(&netmon.ChangeDelta{RebindLikelyRequired: true, InterfaceIPsChanged: true})
	if d.current() != before {
		t.Fatal("a change beside the way out began anew")
	}
	// As if it had gone out another way until now.
	d.mu.Lock()
	d.out = "another"
	d.mu.Unlock()
	d.changed(&netmon.ChangeDelta{RebindLikelyRequired: true, InterfaceIPsChanged: true})
	if d.current() == before {
		t.Fatal("the client is the one of before the change")
	}
	if _, err := conn.Read(make([]byte, 1)); err == nil {
		t.Error("a connection outlived its client")
	}
	if back := says(t, opens(t, d), "two"); back != "two" {
		t.Fatalf("heard %q", back)
	}
}

// tailcat asks the Dialer's netmonNew for what watches the network, and is given
// what watches nothing. A tailcat that calls its own something else takes no
// heed of ours, which nothing says as it is built.
func TestNoClientWatchesTheNetwork(t *testing.T) {
	s := newServer(t)
	ours := netmonNew
	defer func() { netmonNew = ours }()
	var made []*netmon.Monitor
	netmonNew = func(events *eventbus.Bus, logf logger.Logf) (*netmon.Monitor, error) {
		it, err := ours(events, logf)
		made = append(made, it)
		return it, err
	}
	says(t, opens(t, dialer(t, s)), "one")
	if len(made) != 1 {
		t.Fatalf("the client asked %d times", len(made))
	}
	if watches(made[0]) {
		t.Error("the client watches the network itself")
	}
}

// A link may name more relays than one. One whose name nobody here knows is left
// out, and it is gone by the others; only with none left is that what is said.
func TestARelayThatIsNotFoundStopsNoOther(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	_, k := s.lets()
	ci, err := tailcat.ParseAddr(s.link.Tailcat)
	if err != nil {
		t.Fatal(err)
	}
	here := ci.Region[0].Nodes[0]
	named := *here
	named.Name, named.HostName, named.IPv4 = "", "gone.example", ""
	lost, known := relay{name: "gone.example"}, relay{name: here.HostName, at: []netip.Addr{netip.MustParseAddr(here.IPv4)}}
	for _, row := range []struct {
		nodes  []*tailcfg.DERPNode
		relays []relay
		goes   bool
	}{
		{[]*tailcfg.DERPNode{&named, here}, []relay{lost, known}, true},
		{[]*tailcfg.DERPNode{here, &named}, []relay{known, lost}, true},
		{[]*tailcfg.DERPNode{&named, &named}, []relay{lost, lost}, false},
	} {
		ci.Region[0].Nodes = row.nodes
		l := s.link
		l.Tailcat = ci.Addr()
		d, err := open(l, k, row.relays, logger.Discard)
		if err != nil {
			t.Fatal(err)
		}
		d.lookup = func(context.Context, string, string) ([]netip.Addr, error) { return nil, errors.New("no such host") }
		conn, err := d.Dial(t.Context())
		switch {
		case row.goes && err != nil:
			t.Errorf("by %d relays, one of them not found, it is told %v", len(row.relays), err)
		case row.goes:
			conn.Close()
		case !errors.Is(err, ErrUnreached) || !strings.Contains(err.Error(), "no such host"):
			t.Errorf("with none found it is told %v", err)
		}
		d.Close()
	}
}

// A relay's port that takes a connection and says nothing shows nobody whether it
// is the relay that is away or what is behind it: neither is blamed.
func TestAnOpenPortIsNoRelayThatAnswers(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	mute, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer mute.Close()
	_, k := s.lets()
	d, err := onLoopback(relayAt(t, s.link, mute.Addr().(*net.TCPAddr).Port), k)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if _, err := d.Dial(t.Context()); !errors.Is(err, ErrUnanswered) {
		t.Errorf("it is told %v", err)
	}
}

// A relay that comes up while it is waited for is gone through: no failure
// before it ends the wait.
func TestARelayThatComesUpMeanwhileIsGoneThrough(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	held, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	at := held.Addr().String()
	held.Close()
	_, k := s.lets()
	d, err := onLoopback(relayAt(t, s.link, held.Addr().(*net.TCPAddr).Port), k)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	c := d.current()
	heard := make(chan error, 1)
	go func() {
		conn, err := d.Dial(t.Context())
		if err == nil {
			conn.Close()
		}
		heard <- err
	}()
	for !c.isCutOff() {
		select {
		case err := <-heard:
			t.Fatalf("it gave up with %v before it was cut off", err)
		case <-time.After(10 * time.Millisecond):
		}
	}
	up, err := net.Listen("tcp", at)
	if err != nil {
		t.Skipf("the port is somebody else's by now: %v", err)
	}
	defer up.Close()
	go func() {
		for {
			from, err := up.Accept()
			if err != nil {
				return
			}
			to, err := net.Dial("tcp", s.relay.Listener.Addr().String())
			if err != nil {
				from.Close()
				continue
			}
			go func() { io.Copy(to, from); to.Close() }()
			go func() { io.Copy(from, to); from.Close() }()
		}
	}()
	if err := <-heard; err != nil {
		t.Error(err)
	}
}

// A server whose key gives it an address that the library keeps for another use
// refuses everybody, which is why none is minted (link.Mint). Where this goes red
// because it answers, that rule has nothing left to do.
func TestAServerAtAnAddressTheLibraryKeepsRefuses(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	s.stop()
	if err := s.key.UnmarshalText([]byte("privkey:e83b208c1facde41ee059849857febbf3440473641017dc8cb52480a25d29d59")); err != nil {
		t.Fatal(err)
	}
	s.start(t)
	_, k := s.lets()
	d, err := onLoopback(s.link, k)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if conn, err := d.Dial(t.Context()); !errors.Is(err, ErrUnanswered) || !strings.Contains(err.Error(), "connection was refused") {
		t.Errorf("it answered %v, %v", conn, err)
	}
}

// Who waits for an answer as the network changes waits for the new client's,
// and not for one that cannot come any more.
func TestWhoWaitsGoesOnWithTheNewClient(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	_, k := s.lets()
	s.mu.Lock()
	s.admits[k.Public()] = false
	s.mu.Unlock()
	d, err := onLoopback(s.link, k)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	first := d.current()
	opened := make(chan error, 1)
	began := time.Now()
	go func() {
		conn, err := d.Dial(context.Background())
		if err == nil {
			conn.Close()
		}
		opened <- err
	}()
	for asked := 0; asked == 0; time.Sleep(10 * time.Millisecond) {
		s.mu.Lock()
		asked = s.asked
		s.mu.Unlock()
	}
	s.mu.Lock()
	s.admits[k.Public()] = true
	s.mu.Unlock()
	d.renew(first)
	if err := <-opened; err != nil {
		t.Fatal(err)
	}
	if took := time.Since(began); took > announcedWithin*3/4 {
		t.Errorf("it waited %v", took)
	}
}

// watches is whether m tells anybody of a change: one that does not takes no
// callback.
func watches(m *netmon.Monitor) bool {
	told := make(chan struct{}, 1)
	defer m.RegisterChangeCallback(func(*netmon.ChangeDelta) { told <- struct{}{} })()
	m.Start()
	defer m.Close()
	m.InjectEvent()
	select {
	case <-told:
		return true
	case <-time.After(3 * time.Second):
		return false
	}
}

// Who is not let in hears that nothing answers by the link, and who gets through
// to no relay hears that.
func TestNobodyAndNoRelayAreTwoThings(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	stranger, err := onLoopback(s.link, key.NewNode())
	if err != nil {
		t.Fatal(err)
	}
	defer stranger.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	asked := time.Now()
	if _, err := stranger.Dial(ctx); !errors.Is(err, ErrUnanswered) {
		t.Errorf("one who is not let in heard %v", err)
	}
	if took := time.Since(asked); took > heardWithin*3/2 {
		t.Errorf("one who is not let in heard of it after %v", took)
	}
	closed, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	nobody := closed.Addr().(*net.TCPAddr).Port
	closed.Close()
	alone, err := onLoopback(relayAt(t, s.link, nobody), key.NewNode())
	if err != nil {
		t.Fatal(err)
	}
	defer alone.Close()
	began := time.Now()
	if _, err := alone.Dial(ctx); !errors.Is(err, ErrUnreached) {
		t.Errorf("one without a relay heard %v", err)
	}
	if took := time.Since(began); took > heardWithin*3/2 {
		t.Errorf("one without a relay heard of it after %v", took)
	}
}

// The server's end is told where this computer is on its own networks, beside
// the public address, and only once that end has let it through.
func TestTheServersEndIsToldTheWayInside(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	_, k := s.lets()
	told := make(chan string, 64)
	d, err := open(s.link, k, nil, func(format string, args ...any) {
		if line := fmt.Sprintf(format, args...); strings.Contains(line, "endpoints changed: ") {
			told <- line
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	says(t, opens(t, d), "one")
	within := time.After(20 * time.Second)
	for line := ""; !strings.Contains(line, "(stun)") || !strings.Contains(line, "(local)"); {
		select {
		case line = <-told:
		case <-within:
			t.Fatalf("it tells of itself %q", line)
		}
	}
}

// app is the app's end of the pipe.
type app struct {
	t     *testing.T
	in    *io.PipeWriter
	from  *bufio.Reader
	ended chan error
	http  *http.ClientConn
	by    *Dialer // what the program dials by, once it has begun
}

func newApp(t *testing.T) *app {
	in, say := io.Pipe()
	hear, out := io.Pipe()
	a := &app{t: t, in: say, from: bufio.NewReader(hear), ended: make(chan error, 1)}
	go func() {
		a.ended <- carry(in, out, func(l link.Link, k key.NodePrivate) (d *Dialer, err error) {
			a.by, err = onLoopback(l, k)
			return a.by, err
		})
	}()
	t.Cleanup(func() { say.Close(); hear.Close() })
	return a
}

func (a *app) begins(line string) map[string]string {
	a.t.Helper()
	if _, err := io.WriteString(a.in, line+"\n"); err != nil {
		a.t.Fatal(err)
	}
	said, err := a.from.ReadBytes('\n')
	if err != nil {
		a.t.Fatal(err)
	}
	var is map[string]string
	if err := json.Unmarshal(said, &is); err != nil {
		a.t.Fatalf("%q: %v", said, err)
	}
	return is
}

// speaks begins HTTP/2 over the pipe.
func (a *app) speaks() {
	var protocols http.Protocols
	protocols.SetUnencryptedHTTP2(true)
	over := &pipe{Reader: a.from, Writer: a.in, in: io.NopCloser(nil), out: a.in, over: make(chan struct{})}
	by := &http.Transport{Protocols: &protocols, DisableCompression: true,
		DialContext: func(context.Context, string, string) (net.Conn, error) { return over, nil }}
	var err error
	if a.http, err = by.NewClientConn(context.Background(), "http", "the-pipe:80"); err != nil {
		a.t.Fatal(err)
	}
}

func (a *app) connects(host string) (*http.Response, *io.PipeWriter) {
	a.t.Helper()
	body, send := io.Pipe()
	ask := &http.Request{Method: http.MethodConnect, URL: &url.URL{Scheme: "http", Host: host}, Host: host, Body: body, Header: http.Header{}}
	got, err := a.http.RoundTrip(ask)
	if err != nil {
		a.t.Fatal(err)
	}
	a.t.Cleanup(func() { send.Close(); got.Body.Close() })
	return got, send
}

func line(link, key string) string {
	b, _ := json.Marshal(asked{Key: key, Link: link})
	return string(b)
}

// The app says where it wants to go and by which key, is told what that is,
// and has as many connections there as it asks for, each its own.
func TestTheAppIsCarried(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	text, k := s.lets()
	a := newApp(t)
	is := a.begins(line(s.link.String(), text))
	own, public := k.Public().Raw32(), s.key.Public().Raw32()
	name := s.link.Home.Name()
	if is["own"] != hex.EncodeToString(own[:]) || is["server"] != hex.EncodeToString(public[:]) || is["home"] != fmt.Sprintf("http://%s.localhost:%d", name, port) {
		t.Fatalf("it leads to %v", is)
	}
	a.speaks()
	host := strings.TrimPrefix(is["home"], "http://")
	first, send := a.connects(host)
	second, sendMore := a.connects(host)
	opened := statuses(t)["open"]
	if first.StatusCode != opened || second.StatusCode != opened {
		t.Fatalf("answered %d and %d", first.StatusCode, second.StatusCode)
	}
	hears, hearsMore := bufio.NewReader(first.Body), bufio.NewReader(second.Body)
	big := strings.Repeat("x", 3<<20)
	for _, it := range []struct {
		to   *io.PipeWriter
		from *bufio.Reader
		says string
	}{{send, hears, "one"}, {sendMore, hearsMore, "two"}, {send, hears, big}, {sendMore, hearsMore, "three"}} {
		go io.WriteString(it.to, it.says+"\n")
		if back, err := it.from.ReadString('\n'); err != nil || back != it.says+"\n" {
			t.Fatalf("of %d characters %d came back, %v", len(it.says), len(back)-1, err)
		}
	}
	// The app ends its side, hears the rest, and the other goes on.
	send.Close()
	if rest, err := io.ReadAll(hears); err != nil || string(rest) != "bye\n" {
		t.Errorf("after its end the app heard %q, %v", rest, err)
	}
	go io.WriteString(sendMore, "four\n")
	if back, _ := hearsMore.ReadString('\n'); back != "four\n" {
		t.Errorf("the other connection heard %q", back)
	}
	// What the CYFR did not end is no end, and the pipe goes on.
	a.by.renew(a.by.current())
	broken := make(chan error, 1)
	go func() { _, err := io.ReadAll(hearsMore); broken <- err }()
	select {
	case err := <-broken:
		if err == nil {
			t.Error("a connection that broke looked ended")
		}
	case <-time.After(20 * time.Second):
		t.Error("a connection outlived what it went through")
	}
	if third, _ := a.connects(host); third.StatusCode != opened {
		t.Errorf("afterwards the app was answered %d", third.StatusCode)
	}
	a.in.Close()
	select {
	case err := <-a.ended:
		if err != nil {
			t.Errorf("the program ended with %v", err)
		}
	case <-time.After(20 * time.Second):
		t.Error("the program outlived its input")
	}
}

// It goes to the one host and port of the link and does nothing else.
func TestItGoesNowhereElse(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	text, _ := s.lets()
	a := newApp(t)
	host := strings.TrimPrefix(a.begins(line(s.link.String(), text))["home"], "http://")
	a.speaks()
	is := statuses(t)
	name, _, _ := strings.Cut(host, ":")
	for _, other := range []string{"127.0.0.1:4000", link.HomeKey{8}.Name() + ".localhost:4000", name + ":4010", "cyfr.run:443", strings.ToUpper(host)} {
		if got, _ := a.connects(other); got.StatusCode != is["elsewhere"] {
			t.Errorf("%s was answered %d", other, got.StatusCode)
		}
	}
	ask, _ := http.NewRequest(http.MethodGet, "http://"+host+"/", nil)
	if got, err := a.http.RoundTrip(ask); err != nil || got.StatusCode != is["not_connect"] {
		t.Errorf("a page was answered %v, %v", got, err)
	}
	// Nobody was asked for any of it.
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.asked != 0 {
		t.Error("the server's end heard of it")
	}
}

// What the app hears of a CYFR that lets it in no more, and of a relay that
// is away.
func TestTheAppHearsWhy(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	a := newApp(t)
	host := strings.TrimPrefix(a.begins(line(s.link.String(), strings.Repeat("5e", 32)))["home"], "http://")
	a.speaks()
	is := statuses(t)
	if got, _ := a.connects(host); got.StatusCode != is["unanswered"] {
		t.Errorf("one who is not let in was answered %d", got.StatusCode)
	}
	s.relay.CloseClientConnections()
	s.relay.Listener.Close()
	if got, _ := a.connects(host); got.StatusCode != is["relay_unreached"] {
		t.Errorf("without a relay the app was answered %d", got.StatusCode)
	}
}

// statuses are what a connection is answered by, as contracts/vectors/link.json
// has them beside the pipe's bounds.
func statuses(t *testing.T) map[string]int {
	t.Helper()
	var vectors struct {
		Pipe struct {
			LineBytes       int `json:"line_bytes"`
			MostConnections int `json:"most_connections"`
			Statuses        map[string]int
		}
	}
	if err := json.Unmarshal(repotest.Vector(t, "link.json"), &vectors); err != nil || len(vectors.Pipe.Statuses) != 5 {
		t.Fatal(vectors.Pipe, err)
	}
	if vectors.Pipe.LineBytes != maxLine || vectors.Pipe.MostConnections != maxOpen {
		t.Errorf("the pipe's bounds are %+v", vectors.Pipe)
	}
	return vectors.Pipe.Statuses
}

// What the app says first is answered as contracts/vectors/link.json has it.
func TestWhatTheAppIsAnswered(t *testing.T) {
	t.Parallel()
	var vectors struct {
		Dials []struct {
			Why    string
			Said   asked
			Answer map[string]string
		}
	}
	if err := json.Unmarshal(repotest.Vector(t, "link.json"), &vectors); err != nil || len(vectors.Dials) == 0 {
		t.Fatal(len(vectors.Dials), err)
	}
	for _, row := range vectors.Dials {
		var out bytes.Buffer
		err := Carry(io.NopCloser(strings.NewReader(line(row.Said.Link, row.Said.Key)+"\n")), nopWriteCloser{&out})
		var is map[string]string
		if json.Unmarshal(out.Bytes(), &is) != nil || !maps.Equal(is, row.Answer) {
			t.Errorf("%s: answered %q, %v", row.Why, out.String(), err)
		}
		if _, refused := row.Answer["refused"]; errors.Is(err, ErrRefused) != refused {
			t.Errorf("%s: ended with %v", row.Why, err)
		}
	}
}

// A first line that is none is answered with why, and with nothing of what it
// said.
func TestARefusedLine(t *testing.T) {
	good := strings.Repeat("5e", 32)
	for _, row := range []struct{ name, line, why string }{
		{"no object", "hello", "link"},
		{"another member", `{"key":"` + good + `","link":"` + linkBy(nil) + `","more":1}`, "link"},
		{"no link", line("https://alice.example", good), "link"},
		{"no key", line(linkBy(nil), ""), "key"},
		{"a long line", strings.Repeat("x", 2*maxLine), "link"},
	} {
		var out bytes.Buffer
		err := Carry(io.NopCloser(strings.NewReader(row.line+"\n")), nopWriteCloser{&out})
		if !errors.Is(err, ErrRefused) || out.String() != `{"refused":"`+row.why+`"}`+"\n" {
			t.Errorf("%s: answered %q, %v", row.name, out.String(), err)
		}
		if strings.Contains(fmt.Sprint(err), good) || strings.Contains(fmt.Sprint(err), "tc") {
			t.Errorf("%s: the refusal says what was refused: %v", row.name, err)
		}
	}
	if err := Carry(io.NopCloser(strings.NewReader("")), nopWriteCloser{io.Discard}); err != nil {
		t.Errorf("an app that says nothing ended it with %v", err)
	}
}

type nopWriteCloser struct{ io.Writer }

func (nopWriteCloser) Close() error { return nil }

// linkBy is the text of a link whose relay is a public one, changed by change.
func linkBy(change func(*tailcfg.DERPNode)) string {
	node := &tailcfg.DERPNode{Name: "a", RegionID: 1, HostName: "relay.example", IPv4: "192.0.2.1", IPv6: "2001:db8::1"}
	if change != nil {
		change(node)
	}
	server := key.NewNode()
	ci := tailcat.ConnInfo{
		ServerPublic: tailcat.NodePublic{NodePublic: server.Public()}, ServerDiscoPublic: tailcat.DiscoPublicForNode(server),
		PresharedKey: tailcat.NewPresharedKey(), Region: []*tailcfg.DERPRegion{{RegionID: 1, Nodes: []*tailcfg.DERPNode{node}}},
	}
	return link.Link{Port: port, Tailcat: ci.Addr(), Home: link.HomeKey{7}}.String()
}

// Once nobody asks any more nothing goes on: no relay is called that turned the
// last try away.
func TestNothingGoesOnUnasked(t *testing.T) {
	t.Parallel()
	turnsAway, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer turnsAway.Close()
	var calls atomic.Int64
	go func() {
		for {
			conn, err := turnsAway.Accept()
			if err != nil {
				return
			}
			calls.Add(1)
			conn.Close()
		}
	}()
	called := netip.MustParseAddrPort(turnsAway.Addr().String())
	l, err := link.ParseLink(linkBy(func(n *tailcfg.DERPNode) { n.IPv4, n.IPv6, n.DERPPort = "127.0.0.1", "none", int(called.Port()) }))
	if err != nil {
		t.Fatal(err)
	}
	d, err := open(l, key.NewNode(), []relay{{name: "relay.example", at: []netip.Addr{called.Addr()}}}, logger.Discard)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if _, err := d.Dial(context.Background()); !errors.Is(err, ErrUnreached) {
		t.Fatalf("it heard %v", err)
	}
	time.Sleep(200 * time.Millisecond)
	before := calls.Load()
	time.Sleep(3 * time.Second)
	if after := calls.Load(); before == 0 || after != before {
		t.Errorf("the relay was called %d times, and %d more once nobody asked", before, after-before)
	}
}

// A name leads to where it is now, and never to this computer nor into the
// person's own network, whoever gave it that address: nothing is opened there.
func TestANameLeadsToNoOwnAddress(t *testing.T) {
	t.Parallel()
	here, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer here.Close()
	came := make(chan struct{}, 64)
	go func() {
		for {
			conn, err := here.Accept()
			if err != nil {
				return
			}
			came <- struct{}{}
			conn.Close()
		}
	}()
	l, err := link.ParseLink(linkBy(func(n *tailcfg.DERPNode) {
		n.IPv4, n.IPv6, n.DERPPort = "", "", here.Addr().(*net.TCPAddr).Port
	}))
	if err != nil {
		t.Fatal(err)
	}
	for _, is := range []string{"127.0.0.1", "::1", "::ffff:127.0.0.1", "10.1.2.3", "192.168.1.1", "fd00::1", "169.254.169.254", "0.0.0.0", "0.0.0.1", "100.64.0.1", "255.255.255.255"} {
		d, err := Open(l, key.NewNode())
		if err != nil {
			t.Fatal(err)
		}
		d.lookup = func(_ context.Context, _, host string) ([]netip.Addr, error) {
			if host != "relay.example" {
				t.Errorf("it asked where %s is", host)
			}
			return []netip.Addr{netip.MustParseAddr(is)}, nil
		}
		// That nobody answers there says nothing of whether it was gone to.
		if at, err := d.find(context.Background(), d.relays[0]); err == nil {
			t.Errorf("a name leads to %s", at)
		}
		if _, err := d.Dial(context.Background()); !errors.Is(err, ErrUnreached) {
			t.Errorf("at %s: %v", is, err)
		}
		d.Close()
	}
	d, err := Open(l, key.NewNode())
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	d.lookup = func(context.Context, string, string) ([]netip.Addr, error) {
		return addresses("127.0.0.1", "10.1.2.3", "fd00::5", "192.0.2.7", "192.0.2.8"), nil
	}
	c := d.current()
	if err := d.ready(context.Background(), c); err != nil {
		t.Fatal(err)
	}
	ci, err := tailcat.ParseAddr(c.Server)
	if err != nil {
		t.Fatal(err)
	}
	if node := ci.Region[0].Nodes[0]; node.HostName != "relay.example" || node.IPv4 != "192.0.2.7" || node.IPv6 != "none" {
		t.Errorf("the client is led to %+v", node)
	}
	select {
	case <-came:
		t.Error("something was opened on this computer")
	case <-time.After(time.Second):
	}
}

// byProxy is the one host that goes by a proxy here.
const byProxy = "relay.by-proxy.example"

func init() {
	err := tshttpproxy.SetProxyFunc(func(to *url.URL) (*url.URL, error) {
		if to.Hostname() != byProxy {
			return nil, nil
		}
		return &url.URL{Scheme: "http", Host: "proxy.example:3128"}, nil
	})
	if err != nil {
		panic(err)
	}
}

// The library is given an address of each kind or the word that there is none, so
// that it looks no name up itself, whose answer nobody had looked at.
func TestTheLibraryLooksNoNameUp(t *testing.T) {
	t.Parallel()
	public := []netip.Addr{netip.MustParseAddr("192.0.2.7"), netip.MustParseAddr("2001:db8::7")}
	for name, row := range map[string]struct {
		ipv4, ipv6, host string
		known            []netip.Addr
		is4, is6         string
	}{
		"both kinds":                    {"192.0.2.1", "2001:db8::1", "", nil, "192.0.2.1", "2001:db8::1"},
		"IPv4 alone":                    {"192.0.2.1", "", "", nil, "192.0.2.1", "none"},
		"IPv6 alone":                    {"", "2001:db8::1", "", nil, "none", "2001:db8::1"},
		"one in a network of one's own": {"10.1.2.3", "", "", nil, "10.1.2.3", "none"},
		"its name alone":                {"", "", "", public, "192.0.2.7", "2001:db8::7"},
		"its name, known by IPv4":       {"", "", "", public[:1], "192.0.2.7", "none"},
		"its name, by a proxy":          {"", "", byProxy, public, "192.0.2.7", "2001:db8::7"},
		"a name the proxy alone knows":  {"", "", byProxy, nil, "none", "none"},
	} {
		t.Run(name, func(t *testing.T) {
			l, err := link.ParseLink(linkBy(func(n *tailcfg.DERPNode) {
				n.IPv4, n.IPv6, n.HostName = row.ipv4, row.ipv6, cmp.Or(row.host, n.HostName)
			}))
			if err != nil {
				t.Fatal(err)
			}
			d, err := Open(l, key.NewNode())
			if err != nil {
				t.Fatal(err)
			}
			defer d.Close()
			d.lookup = func(context.Context, string, string) ([]netip.Addr, error) {
				if row.known == nil {
					return nil, errors.New("no such host")
				}
				return row.known, nil
			}
			c := d.current()
			if err := d.ready(context.Background(), c); err != nil {
				t.Fatal(err)
			}
			ci, err := tailcat.ParseAddr(c.Server)
			if err != nil {
				t.Fatal(err)
			}
			if node := ci.Region[0].Nodes[0]; node.IPv4 != row.is4 || node.IPv6 != row.is6 {
				t.Errorf("the library is given %q and %q, want %q and %q", node.IPv4, node.IPv6, row.is4, row.is6)
			}
		})
	}
}

func addresses(of ...string) []netip.Addr {
	var all []netip.Addr
	for _, at := range of {
		all = append(all, netip.MustParseAddr(at))
	}
	return all
}

// A link turns no check of a certificate off, and leads the app to a relay
// alone: to no host of this computer's, and none its own cable leads to.
func TestWhichRelaysTheAppGoesTo(t *testing.T) {
	type node = tailcfg.DERPNode
	for name, row := range map[string]struct {
		change func(*node)
		goes   bool
	}{
		"as it is":                       {nil, true},
		"by its name alone":              {func(n *node) { n.IPv4, n.IPv6 = "", "" }, true},
		"at another port":                {func(n *node) { n.DERPPort = 8443 }, true},
		"on a network of one's own":      {func(n *node) { n.IPv4, n.IPv6 = "10.1.2.3", "none" }, true},
		"there and elsewhere":            {func(n *node) { n.IPv4, n.IPv6 = "10.1.2.3", "2606:4700::1111" }, false},
		"elsewhere at both":              {func(n *node) { n.IPv4, n.IPv6 = "1.1.1.1", "2606:4700::1111" }, true},
		"there, mapped":                  {func(n *node) { n.IPv4, n.IPv6 = "10.1.2.3", "::ffff:10.1.2.3" }, false},
		"by IPv6 where IPv4 goes":        {func(n *node) { n.IPv4, n.IPv6 = "fd00::5", "none" }, false},
		"without a check":                {func(n *node) { n.InsecureForTests = true }, false},
		"checked by another name":        {func(n *node) { n.CertName = "other.example" }, false},
		"checked by a certificate alone": {func(n *node) { n.CertName = "sha256-raw:" + strings.Repeat("ab", 32) }, false},
		"called this computer":           {func(n *node) { n.HostName = "localhost" }, false},
		"called more than the DNS has":   {func(n *node) { n.HostName = strings.Repeat("a.", 126) + "run" }, false},
		"called one of this computer's":  {func(n *node) { n.HostName = "relay.localhost" }, false},
		"called by no name":              {func(n *node) { n.HostName = "re lay.example" }, false},
		"at this computer":               {func(n *node) { n.IPv4 = "127.0.0.1" }, false},
		"at this computer by IPv6":       {func(n *node) { n.IPv6 = "::1" }, false},
		"at this computer, mapped":       {func(n *node) { n.IPv6 = "::ffff:127.0.0.1" }, false},
		"where clouds keep their keys":   {func(n *node) { n.IPv4 = "169.254.169.254" }, false},
		"on the cable":                   {func(n *node) { n.IPv6 = "fe80::1" }, false},
		"at everybody":                   {func(n *node) { n.IPv4 = "255.255.255.255" }, false},
		"at nobody":                      {func(n *node) { n.IPv4 = "0.0.0.0" }, false},
		"at one of nobody's":             {func(n *node) { n.IPv4 = "0.0.0.1" }, false},
		"in a Tailscale network":         {func(n *node) { n.IPv4, n.IPv6 = "100.64.0.1", "none" }, true},
		"at no address":                  {func(n *node) { n.IPv4 = "relay" }, false},
		"at a cloud's own machine":       {func(n *node) { n.IPv4 = "168.63.129.16" }, false},
		"at one in a shared network":     {func(n *node) { n.IPv4 = "100.100.100.200" }, false},
		"at one by IPv6":                 {func(n *node) { n.IPv6 = "fd00:ec2::254" }, false},
		"at the last port":               {func(n *node) { n.DERPPort, n.STUNPort = 65535, 65535 }, true},
		"without STUN":                   {func(n *node) { n.STUNPort = -1 }, true},
		"at no port":                     {func(n *node) { n.DERPPort = -1 }, false},
		"at a port past the last":        {func(n *node) { n.DERPPort = 65536 + 443 }, false},
		"with STUN at no port":           {func(n *node) { n.STUNPort = -2 }, false},
		"with STUN past the last":        {func(n *node) { n.STUNPort = 65536 + 53 }, false},
	} {
		l, err := link.ParseLink(linkBy(row.change))
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		d, err := Open(l, key.NewNode())
		if err == nil {
			d.Close()
		}
		if (err == nil) != row.goes || err != nil && !errors.Is(err, ErrRelay) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// A link that says an address which is not public names that one relay, and
// nothing public beside it. Whoever wrote one with a relay of their own besides
// would learn by when that is asked what there is in the reader's network, where
// an address kept for documentation may be in use as well.
func TestALinkIntoAPrivateNetworkNamesOneRelay(t *testing.T) {
	type node = tailcfg.DERPNode
	goes := func(nodes ...node) ([]relay, error) {
		region := &tailcfg.DERPRegion{RegionID: 1}
		for i, it := range nodes {
			it.Name, it.RegionID = fmt.Sprint("1", i), 1
			region.Nodes = append(region.Nodes, &it)
		}
		ci := tailcat.ConnInfo{ServerPublic: tailcat.NodePublic{NodePublic: key.NewNode().Public()}, PresharedKey: tailcat.NewPresharedKey(), Region: []*tailcfg.DERPRegion{region}}
		l, err := link.ParseLink(link.Link{Port: port, Tailcat: ci.Addr(), Home: link.HomeKey{7}}.String())
		if err != nil {
			t.Fatal(err)
		}
		return relaysOf(l)
	}
	there := map[string]node{
		"a private one":          {HostName: "printer.example", IPv4: "192.168.1.1", IPv6: "none", DERPPort: 22, STUNPort: 161},
		"one of a provider's":    {HostName: "printer.example", IPv4: "100.64.1.5"},
		"one by IPv6":            {HostName: "printer.example", IPv6: "fd00::1"},
		"one in a NAT64 address": {HostName: "printer.example", IPv6: "64:ff9b::c0a8:101"},
		"one in a 6to4 address":  {HostName: "printer.example", IPv6: "2002:c0a8:101::1"},
		"one in an ISATAP one":   {HostName: "printer.example", IPv6: "2001:470:1:2:0:5efe:c0a8:101"},
		"one for documentation":  {HostName: "printer.example", IPv4: "192.0.2.10", DERPPort: 22},
		"one of those by IPv6":   {HostName: "printer.example", IPv6: "2001:db8::10"},
		"two for documentation":  {HostName: "printer.example", IPv4: "192.0.2.10", IPv6: "2001:db8::10"},
	}
	for name, it := range there {
		if relays, err := goes(it); err != nil || len(relays) != 1 {
			t.Errorf("%s by itself: the app goes to %+v, %v", name, relays, err)
		}
		both := it
		if both.IPv4 == "" {
			both.IPv4 = "8.8.4.4"
		} else {
			both.IPv6 = "2606:4700::1111"
		}
		for what, nodes := range map[string][]node{
			"its writer's relay":             {it, {HostName: "relay.example"}},
			"its writer's first":             {{HostName: "relay.example"}, it},
			"its writer's, by where that is": {it, {HostName: "relay.example", IPv4: "8.8.4.4", IPv6: "none"}},
			"another there":                  {it, {HostName: "other.example", IPv4: "192.168.1.2", IPv6: "none"}},
			"itself at another port":         {it, {HostName: it.HostName, IPv4: it.IPv4, IPv6: it.IPv6, DERPPort: 8443}},
			"a public address of its own":    {both},
		} {
			if relays, err := goes(nodes...); !errors.Is(err, ErrRelay) {
				t.Errorf("%s and %s: the app goes to %+v, %v", name, what, relays, err)
			}
		}
	}
	// Of Tailscale's each region may have several.
	if relays, err := goes(node{HostName: "a.example", IPv4: "1.1.1.1", IPv6: "2606:4700::1111"}, node{HostName: "b.example", IPv4: "8.8.4.4"}); err != nil || len(relays) != 2 {
		t.Errorf("two that are public: the app goes to %+v, %v", relays, err)
	}
}

// Several who ask at once after a CYFR that says nothing hear of it at once, and
// one of them who gives up sends nobody back to the beginning.
func TestSeveralHearTogetherThatNobodyAnswers(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	d, err := onLoopback(s.link, key.NewNode())
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	first, began := d.current(), time.Now()
	soon, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if d.Dial(soon); d.current() == first {
		t.Error("a client goes on that nobody waits for")
	}
	first, began = d.current(), time.Now()
	soon, cancel = context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	var all sync.WaitGroup
	for i := range 4 {
		all.Go(func() {
			time.Sleep(time.Duration(i) * 100 * time.Millisecond)
			if i == 1 {
				d.Dial(soon)
				if d.current() != first {
					t.Error("who gave up took the client from those who wait")
				}
				return
			}
			if _, err := d.Dial(context.Background()); !errors.Is(err, ErrUnanswered) {
				t.Errorf("one heard %v", err)
			}
			if took := time.Since(began); took > heardWithin*3/2 {
				t.Errorf("one heard of it after %v", took)
			}
		})
	}
	all.Wait()
	if d.current() == first {
		t.Error("the client goes on though the last who waited is gone")
	}
}

// Two come first through one client, and one of them fails as the other has
// just come through: that one keeps its connection.
func TestWhoFailsFirstTakesNobodysConnection(t *testing.T) {
	t.Parallel()
	s := newServer(t)
	for range 30 {
		_, k := s.lets()
		d, err := onLoopback(s.link, k)
		if err != nil {
			t.Fatal(err)
		}
		c := d.current()
		var fails sync.WaitGroup
		fails.Go(func() {
			if conn, err := d.dial(context.Background(), port+1); err == nil {
				conn.Close()
				t.Error("a port nobody has was answered")
			}
		})
		conn, err := d.Dial(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		fails.Wait()
		conn.SetDeadline(time.Now().Add(4 * time.Second))
		io.WriteString(conn, "one\n")
		if back, err := bufio.NewReader(conn).ReadString('\n'); back != "one\n" {
			t.Errorf("who came through heard %q, %v", back, err)
		}
		if d.current() != c {
			t.Error("the client was replaced though somebody came through it")
		}
		d.Close()
	}
}

// How a client is left by whoever waited for it in vain.
func TestHowAClientIsLeft(t *testing.T) {
	t.Parallel()
	d, err := open(link.Link{}, key.NewNode(), nil, logger.Discard)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	began, wasHeard := d.current().enters()
	if wasHeard {
		t.Error("something came through a client nobody used")
	}
	c := d.current()
	c.enters()
	if is := c.leaves(began, false); is != awaited || c.over.Err() != nil {
		t.Errorf("one that another waits for is left as %d", is)
	}
	c.enters()
	if !c.hears() {
		t.Error("nothing comes through it")
	}
	if is := c.leaves(began, false); is != answered || c.over.Err() != nil {
		t.Errorf("one that something came through is left as %d", is)
	}
	began, wasHeard = c.enters()
	if !wasHeard {
		t.Error("nothing came through it")
	}
	c.enters()
	if is := c.leaves(began, true); is != answered || c.over.Err() != nil {
		t.Errorf("one that somebody gave up is left as %d", is)
	}
	if is := c.leaves(began, false); is != silent || c.over.Err() == nil {
		t.Errorf("one that nothing came through since is left as %d", is)
	}
	if c.hears() {
		t.Error("something comes through a client that is over")
	}
	if is := c.leaves(began, false); is != over {
		t.Errorf("one that is over is left as %d", is)
	}
}

// Clients that were replaced leave nothing behind.
func TestAReplacedClientLeavesNothing(t *testing.T) {
	s := newServer(t)
	d := dialer(t, s)
	says(t, opens(t, d), "one")
	most := runtime.NumGoroutine() + 20
	for range 3 {
		d.renew(d.current())
		says(t, opens(t, d), "again")
	}
	until := time.Now().Add(20 * time.Second)
	for runtime.NumGoroutine() > most {
		if time.Now().After(until) {
			t.Fatalf("%d goroutines, of at most %d", runtime.NumGoroutine(), most)
		}
		time.Sleep(50 * time.Millisecond)
	}
}
