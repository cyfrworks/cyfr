// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/tailscale/tailcat"
	"go4.org/mem"
	"tailscale.com/derp/derpserver"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/stun/stuntest"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/types/nettype"
	"tailscale.com/wgengine"
)

const testPort = 4000

// A key the endpoint does not list gets no answer; a listed key's
// requests, plain and upgraded, reach the endpoint with exactly one peer
// header, its own key, whatever peer headers it sent, and the Host it
// sent. The control channel opened with the secret, the protocol and no
// peer header, and sent the link first, which names the server's key and
// port; every message the service sent is the shape the vectors pin. No
// secret reaches the service's log.
func TestServiceAdmitsListedKeysAlone(t *testing.T) {
	t.Parallel()
	r := start(t, nil)

	listed := r.client(t, key.NodePrivate{})
	r.ep.list(listed.PublicKey())
	r.admitted(t, listed)

	unlisted := r.client(t, key.NodePrivate{})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	answered := make(chan error, 1)
	go func() {
		_, err := unlisted.Ping(ctx)
		answered <- err
	}()
	r.ep.await(t, "the service to ask about the unlisted key", func() bool {
		return slices.Contains(r.ep.asked, hexKey(unlisted.PublicKey()))
	})
	// No event marks a refusal: the unlisted client is given three
	// seconds, three of its retries, after the endpoint said no.
	select {
	case err := <-answered:
		if err == nil {
			t.Fatal("the unlisted key was answered")
		}
	case <-time.After(3 * time.Second):
	}

	host := r.host()
	conn := r.dial(t, listed)
	for _, forged := range []string{
		"X-Cyfr-Link-Peer: " + hexKey(unlisted.PublicKey()) + "\r\nx-cyfr-link-peer: forged\r\nX-CYFR-LINK-PEER: forged\r\n",
		// Named hop-by-hop, which a proxy removes before it sets its own.
		"X-Cyfr-Link-Peer: forged\r\nConnection: X-Cyfr-Link-Peer\r\n",
	} {
		fmt.Fprintf(conn, "GET /hello HTTP/1.1\r\nHost: %s\r\n%s\r\n", host, forged)
		if got := readBody(t, conn); got != hexKey(listed.PublicKey()) {
			t.Errorf("the endpoint saw the peer headers %q, want exactly %s", got, hexKey(listed.PublicKey()))
		}
	}
	r.ep.await(t, "the requests at the endpoint", func() bool { return len(r.ep.requests) == 2 })
	if got := r.ep.requests[0]; got.host != host || got.path != "/hello" {
		t.Errorf("the endpoint saw %+v, want host %s", got, host)
	}

	ws, _, err := websocket.Dial(context.Background(), "ws://"+host+"/socket", &websocket.DialOptions{
		HTTPClient: httpVia(listed),
		HTTPHeader: http.Header{PeerHeader: {"forged", hexKey(unlisted.PublicKey())}},
	})
	if err != nil {
		t.Fatalf("upgrade through the tunnel: %v", err)
	}
	_, got, err := ws.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	ws.CloseNow()
	if string(got) != hexKey(listed.PublicKey()) {
		t.Errorf("the upgraded request carried the peer headers %q, want exactly %s", got, hexKey(listed.PublicKey()))
	}

	r.ep.mu.Lock()
	defer r.ep.mu.Unlock()
	if len(r.ep.opens) != 1 {
		t.Fatalf("the control channel was opened %d times", len(r.ep.opens))
	}
	open := r.ep.opens[0]
	if open.Get(SecretHeader) != r.secret || open.Get("Sec-WebSocket-Protocol") != ControlProtocol || len(open.Values(PeerHeader)) != 0 {
		t.Errorf("the control channel opened with %v", open)
	}
	if len(r.ep.got) == 0 || r.ep.got[0].Type != "link" {
		t.Fatalf("the first message was not where the tunnel is: %v", r.ep.got)
	}
	address := r.ep.got[0].Address
	if r.ep.got[0].Port != testPort || address != string(r.svc.srv.TailcatAddr()) {
		t.Errorf("the tunnel is told to be at %q, port %d", address, r.ep.got[0].Port)
	}
	l, err := ParseLink(Link{Port: testPort, Tailcat: tailcat.Addr(address), Home: HomeKey{7}}.String())
	if err != nil || l.Public() != Public(r.cfg.Key.Public().Raw32()) {
		t.Errorf("the link of %q reads as %+v, %v", address, l, err)
	}
	for _, m := range r.ep.raw {
		strict(t, m)
	}
	// Whoever has the link of a CYFR reckons its next one by the key it is about
	// to have, and that is the one it then gives.
	other, err := Mint()
	if err != nil {
		t.Fatal(err)
	}
	before, err := l.Moved(other)
	if err != nil || string(before) == address {
		t.Fatalf("with another key the tunnel is at %q, %v", before, err)
	}
	if now, err := (Link{Tailcat: before}).Moved(r.keyText); err != nil || string(now) != address {
		t.Errorf("with this key it is reckoned at %q, %v, and is at %q", now, err, address)
	}
	private, psk, _ := ParseKey(r.keyText)
	logs := r.logs.String()
	if logs == "" {
		t.Error("the service logged nothing")
	}
	for _, secret := range []string{r.secret, fmt.Sprintf("%x", private), fmt.Sprintf("%x", psk), address} {
		if strings.Contains(logs, secret) {
			t.Errorf("the log holds a secret:\n%s", logs)
		}
	}
}

// A peer's request under /link/, however its path is spelled, one with a
// dot segment, and one with an opaque target are answered 403 by the
// service and never reach the endpoint, which sees only the service's own
// control channel; a path that only begins with "link", or has it further
// down, is forwarded.
func TestServiceForwardsNoControlPath(t *testing.T) {
	t.Parallel()
	r := start(t, nil)
	c := r.client(t, key.NodePrivate{})
	r.ep.list(c.PublicKey())
	r.admitted(t, c)
	hc := httpVia(c)
	for _, path := range []string{
		"/link/control", "/link/", "/link", "/link/other", "//link/control", "/%6Cink/control", "/link%2Fcontrol",
		"/./link/control", "/x/../link/control", "/link/../control", "/link/%2e%2e/control", "/link/..%2Fcontrol",
		"/link/..", "/x/%2e%2e/link/control",
	} {
		resp, err := hc.Get("http://" + r.host() + path)
		if err != nil {
			t.Fatalf("%s: %v", path, err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusForbidden {
			t.Errorf("%s answered %d", path, resp.StatusCode)
		}
	}
	if _, _, err := websocket.Dial(context.Background(), "ws://"+r.host()+ControlPath, &websocket.DialOptions{
		HTTPClient: hc, Subprotocols: []string{ControlProtocol}, HTTPHeader: http.Header{SecretHeader: {r.secret}},
	}); err == nil {
		t.Error("a peer opened the control channel")
	}
	opaque := r.dial(t, c)
	fmt.Fprintf(opaque, "GET x:link/control HTTP/1.1\r\nHost: %s\r\n\r\n", r.host())
	opaque.SetReadDeadline(time.Now().Add(10 * time.Second))
	if resp, err := http.ReadResponse(bufio.NewReader(opaque), nil); err != nil || resp.StatusCode != http.StatusForbidden {
		t.Errorf("an opaque target answered %v, %v", resp, err)
	}
	for _, path := range []string{"/linker", "/x/link/control"} {
		resp, err := hc.Get("http://" + r.host() + path)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
	}
	r.ep.await(t, "the forwarded requests", func() bool { return len(r.ep.requests) == 2 })
	r.ep.mu.Lock()
	defer r.ep.mu.Unlock()
	if paths := []string{r.ep.requests[0].path, r.ep.requests[1].path}; !slices.Equal(paths, []string{"/linker", "/x/link/control"}) {
		t.Errorf("the endpoint saw %v", paths)
	}
	if len(r.ep.opens) != 1 {
		t.Errorf("the control path was asked for %d times, the service's own once", len(r.ep.opens))
	}
}

// A peer that speaks is connected, by the path the engine has for it; one not
// heard from for longer than WireGuard keeps a tunnel's keys is away, and is
// named still, since it stays admitted.
func TestAPeerNotHeardFromIsAway(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_800_000_000, 0)
	for name, c := range map[string]struct {
		peer *ipnstate.PeerStatus
		want string
	}{
		"heard from, by an address": {&ipnstate.PeerStatus{LastHandshake: now.Add(-2 * time.Minute), CurAddr: "192.0.2.1:4"}, Direct},
		"heard from, by none":       {&ipnstate.PeerStatus{LastHandshake: now.Add(-3 * time.Minute)}, Relay},
		"not heard from since":      {&ipnstate.PeerStatus{LastHandshake: now.Add(-3*time.Minute - time.Second), CurAddr: "192.0.2.1:4"}, Away},
		"never heard from":          {&ipnstate.PeerStatus{}, Away},
		"not in the engine":         {nil, Away},
	} {
		if got := pathOf(c.peer, now); got != c.want {
			t.Errorf("%s: %s, want %s", name, got, c.want)
		}
	}
	r := start(t, realClock{})
	c := r.client(t, key.NewNode())
	r.ep.list(c.PublicKey())
	r.admitted(t, c)
	r.dial(t, c)
	r.ep.await(t, "the client connected", func() bool {
		last := r.ep.lastPeers()
		at := slices.Index(last.Keys, hexKey(c.PublicKey()))
		return at >= 0 && last.Paths[at] != Away
	})
}

// After the endpoint's drop the peer leaves the service's peers and hears its
// open connection end, and nothing more it sends is forwarded: not on that
// connection, nor on a new one while its tunnel still carries the close. A
// second after the drop the tunnel is cut, a new connection is refused, and
// the key is not asked about again while its refusal is remembered. The
// service's clock stands still but where the test moves it.
func TestServiceDrop(t *testing.T) {
	t.Parallel()
	clk := newFakeClock()
	r := start(t, clk)
	k := key.NewNode()
	c := r.client(t, k)
	r.ep.list(c.PublicKey())
	r.admitted(t, c)
	open := r.dial(t, c)
	fmt.Fprintf(open, "GET /before HTTP/1.1\r\nHost: %s\r\n\r\n", r.host())
	readBody(t, open)
	asked := r.ep.askedCount(hexKey(c.PublicKey()))
	r.drops(t, c.PublicKey())

	fmt.Fprintf(open, "GET /after HTTP/1.1\r\nHost: %s\r\n\r\n", r.host())
	open.SetReadDeadline(time.Now().Add(3 * time.Second))
	if b, err := io.ReadAll(open); len(b) > 0 || isTimeout(err) {
		t.Errorf("the open connection read %q, %v after the drop; want it to end", b, err)
	}
	if !r.holds(c) {
		t.Fatal("the tunnel was cut before its second was over")
	}
	if r.served(c) {
		t.Error("the dropped client was served before its tunnel was cut")
	}

	clk.Advance(partingWithin)
	if r.holds(c) {
		t.Error("the tunnel stands a second after the drop")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if conn, err := c.DialTCPPort(ctx, testPort); err == nil {
		conn.Close()
		t.Error("the dropped client opened a new connection")
	}
	again := r.client(t, k)
	ctx, cancel = context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if _, err := again.Ping(ctx); err == nil {
		t.Error("a new client with the dropped key was admitted")
	}
	if n := r.ep.askedCount(hexKey(c.PublicKey())); n != asked {
		t.Errorf("the dropped key was asked about %d times more while its refusal was remembered", n-asked)
	}
	r.ep.mu.Lock()
	defer r.ep.mu.Unlock()
	if len(r.ep.requests) != 1 {
		t.Errorf("the endpoint saw %v; want the one request before the drop", r.ep.requests)
	}
}

// Whoever is let in is told where the service is as the relay sees it, and no
// address that this computer has on its own networks.
func TestTheServiceNamesNoAddressOfItsOwn(t *testing.T) {
	t.Parallel()
	r := start(t, realClock{})
	c := r.client(t, key.NewNode())
	r.ep.list(c.PublicKey())
	r.admitted(t, c)
	own := map[netip.Addr]bool{}
	nets, err := net.InterfaceAddrs()
	if err != nil {
		t.Fatal(err)
	}
	for _, at := range nets {
		if at := netip.MustParsePrefix(at.String()).Addr(); !at.IsLoopback() {
			own[at.WithZone("")] = true
		}
	}
	if len(own) == 0 {
		t.Skip("this computer is on no network")
	}
	// The relay here is on this computer, and so is what it sees.
	waitUntil(t, "the service to know where it is", func() bool { return len(r.svc.srv.Status().Self.Addrs) > 0 })
	for _, at := range r.svc.srv.Status().Self.Addrs {
		if is := netip.MustParseAddrPort(at).Addr().WithZone(""); own[is] || !is.IsLoopback() {
			t.Errorf("the service names %s", at)
		}
	}
}

// Who was dropped and is let in again is spoken to directly as before: once a
// direct path stands, the relay may go.
func TestADroppedPeerLetInAgainNeedsNoRelay(t *testing.T) {
	t.Parallel()
	clk := newFakeClock()
	r := start(t, clk)
	k := key.NewNode()
	direct := func(c *tailcat.Client) {
		r.ep.list(c.PublicKey())
		r.admitted(t, c)
		waitUntil(t, "a direct path to the client", func() bool {
			is := r.svc.srv.Status().Peer[c.PublicKey()]
			return r.served(c) && is != nil && is.CurAddr != ""
		})
	}
	before := r.client(t, k)
	direct(before)
	before.Close()
	r.drops(t, k.Public())
	clk.Advance(partingWithin)
	clk.Advance(RefusalMemory)

	again := r.client(t, k)
	direct(again)
	r.noRelay()
	waitUntil(t, "an answer without the relay", func() bool { return r.served(again) })
}

// The device looks up who a computer is as that first shakes hands, and enters
// it after that. Where the tunnel is cut between the two, what was entered goes
// with the next look at who is there.
func TestACutAsTheDeviceEntersAPeerLeavesNothingBehind(t *testing.T) {
	t.Parallel()
	clk := newFakeClock()
	r := start(t, clk)
	c := r.client(t, key.NewNode())
	k := c.PublicKey()
	engine := engineOf(r.svc.srv)
	isIn := func() bool { _, is := engine.PeerByKey(k); return is }
	looked, enters := make(chan struct{}), make(chan struct{})
	wait := sync.OnceFunc(func() { close(looked); <-enters })
	afterLookup(engine, func(of key.NodePublic) {
		if of == k {
			wait()
		}
	})
	r.ep.list(k)
	r.admitted(t, c)
	go r.served(c)
	select {
	case <-looked:
	case <-time.After(10 * time.Second):
		t.Fatal("the device looked nobody up")
	}
	r.drops(t, k)
	clk.Advance(partingWithin)
	if r.holds(c) || isIn() {
		t.Fatal("the tunnel stands after the cut")
	}
	// It is entered at once, and the next look may have it out as soon.
	close(enters)
	time.Sleep(300 * time.Millisecond)
	waitUntil(t, "the device to have it no more", func() bool {
		clk.Advance(peersPoll)
		time.Sleep(10 * time.Millisecond)
		return !isIn()
	})
}

// afterLookup has the WireGuard device of engine call then between its lookup of
// a computer that it finds and its entry.
func afterLookup(engine wgengine.Engine, then func(key.NodePublic)) {
	field := func(of reflect.Value, name string) reflect.Value {
		f := of.FieldByName(name)
		return reflect.NewAt(f.Type(), f.Addr().UnsafePointer()).Elem()
	}
	device := field(reflect.ValueOf(engine).Elem(), "wgdev")
	lookup := reflect.ValueOf(field(field(device.Elem(), "peers"), "lookupFunc").Interface())
	waits := reflect.MakeFunc(lookup.Type(), func(args []reflect.Value) []reflect.Value {
		found := lookup.Call(args)
		if found[1].Bool() {
			var of [32]byte
			reflect.Copy(reflect.ValueOf(of[:]), args[0])
			then(key.NodePublicFromRaw32(mem.B(of[:])))
		}
		return found
	})
	device.MethodByName("SetPeerLookupFunc").Call([]reflect.Value{waits})
}

// What the endpoint takes of the service is shared out by the number it says,
// and leaves the control channel a place whatever that is.
func TestConnectionsAreSharedOut(t *testing.T) {
	t.Parallel()
	for most, want := range map[int][2]int{512: {448, 64}, 256: {224, 32}, 16: {14, 4}, 8: {7, 4}, 4: {3, 2}, 2: {1, 1}, 1: {0, 1}} {
		if all, each := shares(most); all != want[0] || each != want[1] {
			t.Errorf("of %d, peers have %d and one %d, want %v", most, all, each, want)
		}
	}
	for most := 4; most <= connsMax; most++ {
		if all, each := shares(most); each < 1 || each >= all || all >= most {
			t.Fatalf("of %d, peers have %d and one %d", most, all, each)
		}
	}
}

// At an endpoint that takes eight connections, a peer that has as many as one
// may has its next closed and another is served. Once the two have all that
// peers may, a request is answered that there is no more, and the control
// channel opens all the same. What ends makes room again, once the endpoint
// counts it no more, however long that is after it ended here.
func TestPeersLeaveRoomAtTheEndpoint(t *testing.T) {
	t.Parallel()
	r := startWith(t, realClock{}, func(r *rig) {
		r.ep.takes(8)
		r.ep.lingers = 100 * time.Millisecond
	})
	crowds, other := r.client(t, key.NodePrivate{}), r.client(t, key.NodePrivate{})
	r.ep.list(crowds.PublicKey(), other.PublicKey())
	r.admitted(t, crowds)
	r.admitted(t, other)
	holds := func(c *tailcat.Client) net.Conn {
		conn := r.dial(t, c)
		fmt.Fprintf(conn, "GET /held HTTP/1.1\r\nHost: %s\r\n\r\n", r.host())
		return conn
	}
	reached := func(n int) {
		t.Helper()
		r.ep.await(t, fmt.Sprintf("%d requests at the endpoint", n), func() bool { return len(r.ep.requests) == n })
	}
	first := holds(crowds)
	for range 3 {
		holds(crowds)
	}
	reached(4)
	if r.served(crowds) {
		t.Error("a peer was served on more connections than it may have")
	}
	for range 3 {
		holds(other)
	}
	reached(7)
	// All over one connection, the last that the peer may have. A new one each
	// time could come before the service has seen the one before it end.
	last := httpVia(other)
	last.Transport.(*http.Transport).DisableKeepAlives = false
	status := func() int {
		resp, err := last.Get("http://" + r.host() + "/one-more")
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if _, err := io.Copy(io.Discard, resp.Body); err != nil {
			t.Fatal(err)
		}
		return resp.StatusCode
	}
	if got := status(); got != http.StatusServiceUnavailable {
		t.Errorf("a request with no connection to the endpoint free was answered %d", got)
	}
	r.ep.closeControl()
	r.ep.await(t, "the control channel to open again", func() bool { return len(r.ep.opens) == 2 })
	waitUntil(t, "the service to hold the channel open", func() bool { return r.svc.channel() != nil })
	first.Close()
	waitUntil(t, "a request to be forwarded again", func() bool { return status() == http.StatusOK })
	if n := r.ep.turnedAway.Load(); n != 0 {
		t.Errorf("the endpoint turned %d connections away", n)
	}
}

// An endpoint that comes back and takes fewer connections has its number at
// once: a peer that had more loses what is over, what carries no request
// first, another peer is served, and the control channel opens again.
func TestASmallerNumberHoldsAtOnce(t *testing.T) {
	t.Parallel()
	r := start(t, nil)
	had, other := r.client(t, key.NodePrivate{}), r.client(t, key.NodePrivate{})
	r.ep.list(had.PublicKey(), other.PublicKey())
	r.admitted(t, had)
	r.admitted(t, other)
	open := func(c *tailcat.Client, path string) net.Conn {
		conn := r.dial(t, c)
		fmt.Fprintf(conn, "GET %s HTTP/1.1\r\nHost: %s\r\n\r\n", path, r.host())
		return conn
	}
	isOpen := func(conn net.Conn) bool {
		conn.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
		_, err := conn.Read(make([]byte, 1))
		return isTimeout(err)
	}
	var idle, busy []net.Conn
	for range 3 {
		conn := open(had, "/kept")
		readBody(t, conn)
		idle = append(idle, conn)
	}
	for range 6 {
		busy = append(busy, open(had, "/held"))
	}
	r.ep.await(t, "the requests at the endpoint", func() bool { return len(r.ep.requests) == 9 })

	r.ep.takes(8)
	r.ep.closeControl()
	r.ep.await(t, "the control channel to open again", func() bool { return len(r.ep.opens) == 2 })
	held := func() int {
		r.svc.mu.Lock()
		defer r.svc.mu.Unlock()
		return len(r.svc.conns[had.PublicKey()])
	}
	waitUntil(t, "the peer to have its share", func() bool { return held() == 4 })
	for _, conn := range idle {
		if isOpen(conn) {
			t.Error("a connection with no request stayed while one with a request was closed")
		}
	}
	left := 0
	for _, conn := range busy {
		if isOpen(conn) {
			left++
		}
	}
	if left != 4 {
		t.Errorf("%d of the peer's requests go on, want 4", left)
	}
	if r.served(had) {
		t.Error("the peer was served on more connections than it may have now")
	}
	for range 3 {
		open(other, "/held")
	}
	r.ep.await(t, "the other peer's requests", func() bool { return len(r.ep.requests) == 12 })
	r.ep.closeControl()
	r.ep.await(t, "the control channel to open once more", func() bool { return len(r.ep.opens) == 3 })
	if n := r.ep.turnedAway.Load(); n != 0 {
		t.Errorf("the endpoint turned %d connections away", n)
	}
}

// A control channel that does not say how many connections there are is none.
func TestAnEndpointSaysHowManyConnectionsItTakes(t *testing.T) {
	t.Parallel()
	r := start(t, nil)
	for _, said := range []string{"", "0", "-1", "08", "65537", "many"} {
		r.ep.mu.Lock()
		r.ep.says = said
		r.ep.mu.Unlock()
		if c, err := r.svc.openControl(); err == nil {
			c.close()
			t.Errorf("the control channel opened on %q", said)
		}
	}
}

// hungConn is a connection whose peer goes on sending and whose close never
// ends.
type hungConn struct {
	net.Conn
	closing, release chan struct{}
}

func (c hungConn) Read(b []byte) (int, error)  { return copy(b, "GET /"), nil }
func (c hungConn) Write(b []byte) (int, error) { return len(b), nil }
func (c hungConn) Close() error {
	close(c.closing)
	<-c.release
	return nil
}

// A close that hangs holds back nothing: its connection carries nothing more,
// the peer's other connections end, the other hung one's close among them,
// and the tunnel is cut in its second, a second drop of the key meanwhile
// putting that off by nothing. Two hang, so that whatever order the closes
// are made in, one waited on keeps another from beginning.
func TestServiceDropWaitsOnNoClose(t *testing.T) {
	t.Parallel()
	clk := newFakeClock()
	r := start(t, clk)
	c := r.client(t, key.NodePrivate{})
	k := c.PublicKey()
	r.ep.list(k)
	r.admitted(t, c)
	open := r.dial(t, c)
	fmt.Fprintf(open, "GET /before HTTP/1.1\r\nHost: %s\r\n\r\n", r.host())
	readBody(t, open)
	var hung []*peerConn
	for range 2 {
		pc := &peerConn{Conn: hungConn{closing: make(chan struct{}), release: make(chan struct{})}, key: k, s: r.svc}
		t.Cleanup(func() { close(pc.Conn.(hungConn).release) })
		hung = append(hung, pc)
		r.svc.mu.Lock()
		r.svc.conns[k][pc] = struct{}{}
		r.svc.mu.Unlock()
	}

	go r.svc.drop(k)
	for i, pc := range hung {
		select {
		case <-pc.Conn.(hungConn).closing:
		case <-time.After(3 * time.Second):
			t.Fatalf("hung connection %d was not closed within 3 s of the drop", i)
		}
		if n, err := pc.Read(make([]byte, 8)); n != 0 || !errors.Is(err, net.ErrClosed) {
			t.Errorf("a connection still closing read %d, %v", n, err)
		}
		if n, err := pc.Write([]byte("page")); n != 0 || !errors.Is(err, net.ErrClosed) {
			t.Errorf("a connection still closing wrote %d, %v", n, err)
		}
	}
	open.SetReadDeadline(time.Now().Add(3 * time.Second))
	if b, err := io.ReadAll(open); len(b) > 0 || isTimeout(err) {
		t.Errorf("the other connection read %q, %v after the drop; want it to end", b, err)
	}

	clk.Advance(partingWithin - time.Millisecond)
	r.svc.drop(k)
	if !r.holds(c) {
		t.Fatal("the tunnel was cut before its second was over")
	}
	clk.Advance(time.Millisecond)
	if r.holds(c) {
		t.Error("the tunnel stands a second after the first drop")
	}
}

// A key the tailcat server holds and the service does not, the state a
// drop between the hook's yes and tailcat's add leaves, is never served,
// by the connection gate alone before any sweep has run; the sweep, with
// no connection made, makes the tailcat server let such a key go; and
// neither key is served once the drop's refusal would have lapsed. The
// sweep runs on the service's clock, which stands still until the test
// moves it. This is the test that holds each part of the gate alone: the
// first check fails with the connection gate removed, the second with the
// sweep removed. TestServiceDropBeforeTheFirstConnection holds only the
// two together, so neither test covers the other.
func TestServiceServesNoKeyItDoesNotHold(t *testing.T) {
	t.Parallel()
	clk := newFakeClock()
	r := start(t, clk)
	gated := r.client(t, key.NodePrivate{})
	swept := r.client(t, key.NodePrivate{})
	r.ep.list(gated.PublicKey(), swept.PublicKey())
	for _, c := range []*tailcat.Client{gated, swept} {
		r.admitted(t, c)
		if k, held := r.svc.srv.PeerKey(tunnelAddr(c.PublicKey())); !held || k != c.PublicKey() {
			t.Fatal("an admitted key is not held at its tunnel address")
		}
	}
	forget := func(c *tailcat.Client) {
		r.svc.mu.Lock()
		delete(r.svc.admitted, c.PublicKey())
		r.svc.mu.Unlock()
	}

	forget(gated)
	if r.served(gated) {
		t.Error("a key the service does not hold was served")
	}

	forget(swept)
	clk.Advance(time.Second)
	// The sweep's effect is a state of the library's that no message
	// announces.
	waitUntil(t, "the tailcat server to let the key go", func() bool {
		_, held := r.svc.srv.PeerKey(tunnelAddr(swept.PublicKey()))
		return !held
	})

	clk.Advance(6 * time.Second)
	for _, c := range []*tailcat.Client{gated, swept} {
		if r.served(c) {
			t.Error("a key the service does not hold was served after five seconds")
		}
	}
	r.ep.mu.Lock()
	defer r.ep.mu.Unlock()
	if len(r.ep.requests) != 0 {
		t.Errorf("the endpoint saw %v", r.ep.requests)
	}
}

// A drop that the service takes after its hook said yes and before tailcat
// adds the client, and so before the client's first connection, leaves
// nothing forwarded, even once the drop's refusal has lapsed. The first
// connection is made only then: one refused while the refusal stands
// leaves this client unable to connect again at all, which would hide
// what the gate does. It fails only with both the connection gate and the
// sweep removed, as in round one, since either alone keeps the client
// out; each alone is TestServiceServesNoKeyItDoesNotHold's. Whether the
// drop's sweep runs before or after tailcat adds the client, the client's
// ping is answered: tailcat sends the acknowledgement of the admitting
// meow once the hook has said yes, whatever happens to the client after
// (tailcat.go:718-724 at v0.8.0).
func TestServiceDropBeforeTheFirstConnection(t *testing.T) {
	t.Parallel()
	clk := newFakeClock()
	r := start(t, clk)
	c := r.client(t, key.NodePrivate{})
	r.ep.list(c.PublicKey())
	r.svc.mu.Lock()
	r.svc.afterYes = func(k key.NodePublic) {
		// tailcat's goroutine, not the test's: it fails with Error alone.
		r.ep.list()
		r.ep.mu.Lock()
		ws := r.ep.ctl
		r.ep.mu.Unlock()
		b, _ := json.Marshal(endpointMessage{Type: "drop", Key: hexKey(k)})
		if err := ws.Write(context.Background(), websocket.MessageText, b); err != nil {
			t.Error(err)
			return
		}
		// The drop is the control reader's: the hook holds tailcat's add
		// back until the service has taken it, a state of the service's
		// own that no message announces, checked every millisecond.
		for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(time.Millisecond) {
			r.svc.mu.Lock()
			taken := !r.svc.admitted[k]
			r.svc.mu.Unlock()
			if taken {
				return
			}
			if time.Now().After(deadline) {
				t.Error("waited 10s for the service to take the drop")
				return
			}
		}
	}
	r.svc.mu.Unlock()
	r.admitted(t, c)
	clk.Advance(6 * time.Second)
	if r.served(c) {
		t.Error("the dropped client's first connection was served")
	}
	r.ep.mu.Lock()
	defer r.ep.mu.Unlock()
	if len(r.ep.requests) != 0 {
		t.Errorf("the endpoint saw %v", r.ep.requests)
	}
}

// With the control channel down no one is admitted and the endpoint is
// asked nothing; a peer already admitted is served until the channel has
// been down for 60 seconds, and then dropped.
func TestServiceChannelDown(t *testing.T) {
	t.Parallel()
	clk := newFakeClock()
	r := start(t, clk)
	a := r.client(t, key.NodePrivate{})
	b := r.client(t, key.NodePrivate{})
	r.ep.list(a.PublicKey(), b.PublicKey())
	r.admitted(t, a)

	r.ep.mu.Lock()
	r.ep.refuse = true
	r.ep.mu.Unlock()
	r.ep.closeControl()
	waitUntil(t, "the service to see the channel down", func() bool { return r.svc.channel() == nil })

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if _, err := b.Ping(ctx); err == nil {
		t.Error("a listed key was admitted with the channel down")
	}
	if n := r.ep.askedCount(hexKey(b.PublicKey())); n != 0 {
		t.Errorf("the endpoint was asked about %d keys with the channel down", n)
	}

	clk.Advance(60*time.Second - time.Millisecond)
	if !r.served(a) {
		t.Fatal("the admitted peer was not served within the grace")
	}
	// Nobody has said how many connections there are now: peers have one, and
	// the channel finds a place beside it.
	held := r.dial(t, a)
	fmt.Fprintf(held, "GET /held HTTP/1.1\r\nHost: %s\r\n\r\n", r.host())
	r.ep.await(t, "the held request", func() bool { return len(r.ep.requests) == 2 })
	if r.served(a) {
		t.Error("a second connection was made to an endpoint that has not said how many it takes")
	}
	held.Close()
	clk.Advance(time.Millisecond)
	if slices.Contains(r.svc.peers(), a.PublicKey()) {
		t.Error("the peer is held after the grace")
	}
	if r.served(a) {
		t.Error("the peer was served after the grace")
	}
}

// The service asks about at most 20 unknown keys in a second and refuses
// the rest unasked, and asks about a refused key again only once five
// seconds have passed.
func TestServiceAskLimits(t *testing.T) {
	t.Parallel()
	const perSecond, memory = 20, 5 * time.Second
	clk := newFakeClock()
	r := start(t, clk)
	var keys []key.NodePublic
	for range perSecond + 6 {
		keys = append(keys, key.NewNode().Public())
	}
	for _, k := range keys[:perSecond+5] {
		if r.svc.allow(k) {
			t.Fatal("an unlisted key was admitted")
		}
	}
	if got := r.ep.askedTotal(); got != perSecond {
		t.Fatalf("asked about %d keys in one instant, want %d", got, perSecond)
	}
	clk.Advance(time.Second - time.Millisecond)
	r.svc.allow(keys[perSecond+5])
	if got := r.ep.askedTotal(); got != perSecond {
		t.Errorf("asked again %v after the first asks", time.Second-time.Millisecond)
	}
	clk.Advance(time.Millisecond)
	for _, k := range keys[perSecond : perSecond+5] {
		r.svc.allow(k)
	}
	if got := r.ep.askedTotal(); got != perSecond+5 {
		t.Errorf("asked about %d keys after a second, want %d", got, perSecond+5)
	}

	clk.Advance(memory - time.Second - time.Millisecond)
	r.svc.allow(keys[0])
	if n := r.ep.askedCount(hexKey(keys[0])); n != 1 {
		t.Errorf("a refused key was asked about again %v later", memory-time.Millisecond)
	}
	clk.Advance(time.Millisecond)
	r.svc.allow(keys[0])
	if n := r.ep.askedCount(hexKey(keys[0])); n != 2 {
		t.Errorf("a refused key was not asked about %v later", memory)
	}
}

// Every refusal of the environment names the variable and never the
// value given; a minted key and a full environment are read.
func TestConfigFromEnv(t *testing.T) {
	keyText, err := Mint()
	if err != nil {
		t.Fatal(err)
	}
	secret := strings.Repeat("ab", 32)
	good := map[string]string{KeyVar: keyText, SecretVar: secret, SocketVar: "/run/cyfr-link/endpoint.sock", PortVar: "4000"}
	c, err := ConfigFromEnv(env(good, nil))
	if err != nil {
		t.Fatal(err)
	}
	private, psk, _ := ParseKey(keyText)
	if c.Key.Raw32() != private || [32]byte(c.PSK) != psk || c.Secret != secret || c.Socket != good[SocketVar] || c.Port != 4000 || c.Region != 0 || c.RegionFile != "" {
		t.Errorf("read as %+v", c)
	}
	zeroKey := "privkey:" + strings.Repeat("0", 64) + ",psk:" + strings.Repeat("1", 64)
	zeroPSK := "privkey:" + strings.Repeat("1", 64) + ",psk:" + strings.Repeat("0", 64)
	bads := []map[string]string{}
	for _, s := range readVectors(t).SecretRefusals {
		bads = append(bads, map[string]string{SecretVar: s.Text})
	}
	for _, bad := range append(bads, []map[string]string{
		{KeyVar: ""}, {KeyVar: strings.ToUpper(keyText)}, {KeyVar: keyText + ","}, {KeyVar: zeroKey}, {KeyVar: zeroPSK},
		{SocketVar: ""}, {SocketVar: "run/endpoint.sock"}, {SocketVar: "/run//endpoint.sock"}, {SocketVar: "/" + strings.Repeat("s", socketMax)},
		{PortVar: ""}, {PortVar: "0"}, {PortVar: "65536"}, {PortVar: "04000"}, {PortVar: "x"},
	}...) {
		_, err := ConfigFromEnv(env(good, bad))
		if err == nil {
			t.Errorf("%v is read", bad)
			continue
		}
		for name, value := range bad {
			if !strings.Contains(err.Error(), name) {
				t.Errorf("%v: the refusal %q does not name %s", bad, err, name)
			}
			if len(value) > 8 && strings.Contains(err.Error(), value[len(value)/2:]) {
				t.Errorf("%v: the refusal %q quotes the value", bad, err)
			}
		}
	}
	if _, err := ConfigFromEnv(env(good, map[string]string{SocketVar: "/" + strings.Repeat("s", socketMax-1)})); err != nil {
		t.Errorf("a socket path of %d bytes is refused: %v", socketMax, err)
	}
}

func env(base, over map[string]string) func(string) string {
	return func(name string) string {
		if v, ok := over[name]; ok {
			return v
		}
		return base[name]
	}
}

// rig is a running service on a relay of its own on loopback, proxying to
// a stub endpoint on a Unix socket.
type rig struct {
	svc     *Service
	cfg     Config
	ep      *endpoint
	secret  string
	keyText string
	noRelay func()
	logs    *syncBuffer
}

func start(t *testing.T, clk clock) *rig {
	t.Helper()
	r := startWith(t, clk, nil)
	if r.svc.Region() != 1 {
		t.Errorf("the service runs on region %d", r.svc.Region())
	}
	return r
}

// startWith is start with prepare run on the rig before its endpoint is
// served and the service starts: its Config set from the environment, on
// relay region 1 with no region file, and its endpoint made.
func startWith(t *testing.T, clk clock, prepare func(*rig)) *rig {
	t.Helper()
	dm, noRelay := relay(t)
	dir, err := os.MkdirTemp("", "link")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	socket := filepath.Join(dir, "endpoint.sock")
	keyText, err := Mint()
	if err != nil {
		t.Fatal(err)
	}
	r := &rig{secret: strings.Repeat("5e", 32), keyText: keyText, logs: &syncBuffer{}, noRelay: noRelay}
	r.ep = newEndpoint(r.secret)

	r.cfg, err = ConfigFromEnv(env(map[string]string{KeyVar: keyText, SecretVar: r.secret, SocketVar: socket, PortVar: fmt.Sprint(testPort)}, nil))
	if err != nil {
		t.Fatal(err)
	}
	r.cfg.Region = 1
	r.cfg.DERPMap = dm
	r.cfg.Logf = func(format string, args ...any) { fmt.Fprintf(r.logs, format+"\n", args...) }
	r.cfg.clock = clk
	if prepare != nil {
		prepare(r)
	}
	ln, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	hs := &http.Server{Handler: r.ep, ErrorLog: log.New(io.Discard, "", 0)}
	go hs.Serve(&takes{Listener: ln, ep: r.ep})
	t.Cleanup(func() { hs.Close(); r.ep.closeControl() })

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	r.svc, err = Start(ctx, r.cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { r.svc.Close() })
	r.ep.await(t, "the control channel to open", func() bool { return len(r.ep.got) > 0 })
	waitUntil(t, "the service to hold the channel open", func() bool { return r.svc.channel() != nil })
	return r
}

// host is the Host a peer's browser sends: the server's private address.
func (r *rig) host() string {
	return strings.TrimPrefix(HomeKey{7}.Address(testPort), "http://")
}

// client is a tailcat client of the rig's server.
func (r *rig) client(t *testing.T, k key.NodePrivate) *tailcat.Client {
	t.Helper()
	c := &tailcat.Client{Server: r.svc.Address(), Key: k, Logf: logger.Discard}
	t.Cleanup(func() { c.Close() })
	return c
}

// admitted waits for c to be admitted: its ping answered.
func (r *rig) admitted(t *testing.T, c *tailcat.Client) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	for {
		if _, err := c.Ping(ctx); err == nil {
			return
		} else if ctx.Err() != nil {
			t.Fatalf("the listed client was not admitted: %v", err)
		}
	}
}

func (r *rig) dial(t *testing.T, c *tailcat.Client) net.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, err := c.DialTCPPort(ctx, testPort)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	return conn
}

// drops has the endpoint list nobody any more and say that k is dropped, and
// waits until the service has taken that: k's second runs by then. The peers are
// without k before the service first named it, too, so that is waited for first.
func (r *rig) drops(t *testing.T, k key.NodePublic) {
	t.Helper()
	r.ep.await(t, "peers naming the client", func() bool { return r.ep.lastPeersHas(hexKey(k)) })
	r.ep.list()
	r.ep.send(t, endpointMessage{Type: "drop", Key: hexKey(k)})
	r.ep.await(t, "peers without the client", func() bool { return !r.ep.lastPeersHas(hexKey(k)) })
}

// holds is whether the tailcat server still carries c's packets.
func (r *rig) holds(c *tailcat.Client) bool {
	_, held := r.svc.srv.PeerKey(tunnelAddr(c.PublicKey()))
	return held
}

// served reports whether a request from c reaches the endpoint within
// five seconds.
func (r *rig) served(c *tailcat.Client) bool {
	hc := httpVia(c)
	hc.Timeout = 5 * time.Second
	resp, err := hc.Get("http://" + r.host() + "/served")
	if err != nil {
		return false
	}
	resp.Body.Close()
	return resp.StatusCode == http.StatusOK
}

func httpVia(c *tailcat.Client) *http.Client {
	return &http.Client{
		Timeout: 30 * time.Second,
		Transport: &http.Transport{
			DisableKeepAlives: true,
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return c.DialTCPPort(ctx, testPort)
			},
		},
	}
}

func readBody(t *testing.T, conn net.Conn) string {
	t.Helper()
	conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	conn.SetReadDeadline(time.Time{})
	return string(b)
}

// tunnelAddr is the tunnel address tailcat gives a client's key:
// Tailscale's ULA prefix fd7a:115c:a1e0::/48 and the key's first 80 bits
// (tailcat.go:1941-1953 at v0.8.0).
func tunnelAddr(k key.NodePublic) net.Addr {
	raw := k.Raw32()
	ip := append(net.IP{0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0}, raw[:10]...)
	return &net.TCPAddr{IP: ip, Port: 1}
}

func isTimeout(err error) bool {
	var ne net.Error
	return errors.As(err, &ne) && ne.Timeout()
}

// relay is tailscale.com's DERP server and a STUN server on loopback, as
// the one region of a relay map. The tests reach no network but loopback
// because this map is the only one the service and its clients are given:
// the service fetches none, and this build compiles in neither captive
// portal detection nor a port mapper.
func relay(t *testing.T) (_ *tailcfg.DERPMap, ends func()) {
	t.Helper()
	d := derpserver.New(key.NewNode(), logger.Discard)
	srv := httptest.NewUnstartedServer(derpserver.Handler(d))
	srv.Config.ErrorLog = log.New(io.Discard, "", 0)
	srv.Config.TLSNextProto = map[string]func(*http.Server, *tls.Conn, http.Handler){}
	srv.StartTLS()
	stun, stunDone := stuntest.ServeWithPacketListener(t, nettype.Std{})
	ends = sync.OnceFunc(func() {
		srv.CloseClientConnections()
		srv.Close()
		d.Close()
		stunDone()
	})
	t.Cleanup(ends)
	return &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{
		1: {RegionID: 1, RegionCode: "test", Nodes: []*tailcfg.DERPNode{{
			Name: "t1", RegionID: 1, HostName: "127.0.0.1", IPv4: "127.0.0.1", IPv6: "none",
			STUNPort: stun.Port, DERPPort: srv.Listener.Addr().(*net.TCPAddr).Port,
			InsecureForTests: true, STUNTestIP: "127.0.0.1",
		}}},
	}}, ends
}

// endpoint is a stub of the server's tunnel listener: it answers admits
// for the keys it lists, records what reaches it, and answers a peer's
// request with the peer headers it carried.
type endpoint struct {
	secret string
	// turnedAway is how many connections came past what the endpoint takes.
	turnedAway atomic.Int64
	// lingers is how long a connection that ended is counted still.
	lingers time.Duration

	mu      sync.Mutex
	changed chan struct{}
	// says is how many connections the endpoint says it takes, and most how
	// many it does.
	says     string
	most     int
	open     int
	listed   map[string]bool
	refuse   bool
	ctl      *websocket.Conn
	opens    []http.Header
	got      []endpointSeen
	raw      [][]byte
	asked    []string
	requests []forwarded
	// onMessage, a test's, sees each message from the service as it
	// arrives, before it is recorded.
	onMessage func(endpointSeen)
}

type endpointSeen struct {
	Type    string   `json:"type"`
	Port    int      `json:"port"`
	Address string   `json:"address"`
	Key     string   `json:"key"`
	Keys    []string `json:"keys"`
	Paths   []string `json:"paths"`
}

type forwarded struct{ host, path string }

func newEndpoint(secret string) *endpoint {
	ep := &endpoint{secret: secret, changed: make(chan struct{}), listed: map[string]bool{}}
	ep.takes(512)
	return ep
}

// takes has the endpoint take most connections at once, and say so.
func (e *endpoint) takes(most int) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.says, e.most = strconv.Itoa(most), most
}

// takes is the endpoint's listener: it closes a connection past as many as
// the endpoint takes, as the home's does.
type takes struct {
	net.Listener
	ep *endpoint
}

func (l *takes) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		l.ep.mu.Lock()
		full := l.ep.open >= l.ep.most
		if !full {
			l.ep.open++
		}
		l.ep.mu.Unlock()
		if full {
			l.ep.turnedAway.Add(1)
			c.Close()
			continue
		}
		leave := sync.OnceFunc(func() {
			l.ep.mu.Lock()
			l.ep.open--
			l.ep.mu.Unlock()
		})
		return &taken{Conn: c, lingers: l.ep.lingers, leave: leave}, nil
	}
}

type taken struct {
	net.Conn
	lingers time.Duration
	leave   func()
}

// Close gives its place back before it ends, as the home's does.
func (c *taken) Close() error {
	time.Sleep(c.lingers)
	c.leave()
	return c.Conn.Close()
}

func (e *endpoint) changeLocked() {
	close(e.changed)
	e.changed = make(chan struct{})
}

// await waits up to 30 seconds for cond, checked with e.mu held at each
// change the endpoint records.
func (e *endpoint) await(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.After(30 * time.Second)
	for {
		e.mu.Lock()
		ok, ch := cond(), e.changed
		e.mu.Unlock()
		if ok {
			return
		}
		select {
		case <-ch:
		case <-deadline:
			t.Fatalf("waited 30s for %s", what)
		}
	}
}

func (e *endpoint) list(keys ...key.NodePublic) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.listed = map[string]bool{}
	for _, k := range keys {
		e.listed[hexKey(k)] = true
	}
}

func (e *endpoint) askedCount(k string) int {
	e.mu.Lock()
	defer e.mu.Unlock()
	n := 0
	for _, a := range e.asked {
		if a == k {
			n++
		}
	}
	return n
}

func (e *endpoint) askedTotal() int {
	e.mu.Lock()
	defer e.mu.Unlock()
	return len(e.asked)
}

// lastPeersHas reports whether the last peers the service sent name k;
// e.mu is held.
func (e *endpoint) lastPeersHas(k string) bool { return slices.Contains(e.lastPeers().Keys, k) }

// lastPeers is the last peers the service sent, none where it sent none.
func (e *endpoint) lastPeers() (last peersMessage) {
	for _, m := range e.got {
		if m.Type == "peers" {
			last = peersMessage{Type: m.Type, Keys: m.Keys, Paths: m.Paths}
		}
	}
	return last
}

func (e *endpoint) send(t *testing.T, m endpointMessage) {
	t.Helper()
	e.mu.Lock()
	ws := e.ctl
	e.mu.Unlock()
	b, _ := json.Marshal(m)
	if err := ws.Write(context.Background(), websocket.MessageText, b); err != nil {
		t.Fatal(err)
	}
}

func (e *endpoint) closeControl() {
	e.mu.Lock()
	ws := e.ctl
	e.mu.Unlock()
	if ws != nil {
		ws.CloseNow()
	}
}

func (e *endpoint) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == ControlPath {
		e.control(w, r)
		return
	}
	peers := strings.Join(r.Header.Values(PeerHeader), ",")
	e.mu.Lock()
	e.requests = append(e.requests, forwarded{host: r.Host, path: r.URL.Path})
	e.changeLocked()
	e.mu.Unlock()
	if r.Header.Get("Upgrade") != "" {
		ws, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		ws.Write(context.Background(), websocket.MessageText, []byte(peers))
		ws.Close(websocket.StatusNormalClosure, "")
		return
	}
	if r.URL.Path == "/held" {
		<-r.Context().Done()
		return
	}
	io.WriteString(w, peers)
}

func (e *endpoint) control(w http.ResponseWriter, r *http.Request) {
	e.mu.Lock()
	e.opens = append(e.opens, r.Header.Clone())
	refuse, says := e.refuse, e.says
	e.changeLocked()
	e.mu.Unlock()
	if refuse || r.Header.Get(SecretHeader) != e.secret || len(r.Header.Values(PeerHeader)) != 0 {
		http.Error(w, "Forbidden", http.StatusForbidden)
		return
	}
	if says != "" {
		w.Header().Set(ConnectionsHeader, says)
	}
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{ControlProtocol}})
	if err != nil {
		return
	}
	e.mu.Lock()
	e.ctl = ws
	e.mu.Unlock()
	for {
		_, b, err := ws.Read(context.Background())
		if err != nil {
			return
		}
		var m endpointSeen
		json.Unmarshal(b, &m)
		e.mu.Lock()
		if e.onMessage != nil {
			e.onMessage(m)
		}
		e.got = append(e.got, m)
		e.raw = append(e.raw, b)
		yes := e.listed[m.Key]
		if m.Type == "admit" {
			e.asked = append(e.asked, m.Key)
		}
		e.changeLocked()
		e.mu.Unlock()
		if m.Type == "admit" {
			answer, _ := json.Marshal(endpointMessage{Type: "answer", Key: m.Key, Admit: &yes})
			ws.Write(context.Background(), websocket.MessageText, answer)
		}
	}
}

// strict fails unless b is one of the service's messages in the shape
// the vectors pin, with no field more.
func strict(t *testing.T, b []byte) {
	t.Helper()
	var head struct {
		Type string `json:"type"`
	}
	json.Unmarshal(b, &head)
	var m any
	switch head.Type {
	case "link":
		m = &linkMessage{}
	case "admit":
		m = &admitMessage{}
	case "peers":
		m = &peersMessage{}
	default:
		t.Errorf("the service sent %s", b)
		return
	}
	d := json.NewDecoder(bytes.NewReader(b))
	d.DisallowUnknownFields()
	if err := d.Decode(m); err != nil {
		t.Errorf("the service sent %s: %v", b, err)
	}
	sameJSON(t, "the service's message", m, b)
}

// waitUntil checks cond every millisecond for up to ten seconds, for
// state of the service's own that no message announces.
func waitUntil(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("waited 10s for %s", what)
		}
		time.Sleep(time.Millisecond)
	}
}

// fakeClock is a clock the test moves; Advance runs the functions that
// fall due.
type fakeClock struct {
	mu     sync.Mutex
	now    time.Time
	timers []*fakeTimer
}

type fakeTimer struct {
	c    *fakeClock
	at   time.Time
	f    func()
	done bool
}

func newFakeClock() *fakeClock { return &fakeClock{now: time.Unix(1_800_000_000, 0)} }

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) AfterFunc(d time.Duration, f func()) stopper {
	c.mu.Lock()
	defer c.mu.Unlock()
	ft := &fakeTimer{c: c, at: c.now.Add(d), f: f}
	c.timers = append(c.timers, ft)
	return ft
}

func (t *fakeTimer) Stop() bool {
	t.c.mu.Lock()
	defer t.c.mu.Unlock()
	was := !t.done
	t.done = true
	return was
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	c.now = c.now.Add(d)
	var due []func()
	for _, ft := range c.timers {
		if !ft.done && !c.now.Before(ft.at) {
			ft.done = true
			due = append(due, ft.f)
		}
	}
	c.mu.Unlock()
	for _, f := range due {
		f()
	}
}

type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}
