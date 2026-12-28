// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/tailscale/tailcat"
)

// An installation key reads back as itself, and a zero key, a key in
// another form or with anything beside it is refused, its text unquoted.
func TestInstallKey(t *testing.T) {
	text := NewInstallKey()
	k, err := ParseInstallKey(text)
	if err != nil {
		t.Fatal(err)
	}
	if back, _ := k.MarshalText(); string(back) != text || text == NewInstallKey() {
		t.Errorf("the key %q read back as %q", text, back)
	}
	for _, bad := range []string{"", "privkey:" + strings.Repeat("0", 64), strings.TrimPrefix(text, "privkey:"),
		text + " ", " " + text, strings.ToUpper(text), text[:len(text)-1], "nodekey:" + strings.Repeat("ab", 32)} {
		if _, err := ParseInstallKey(bad); err == nil || strings.Contains(err.Error(), strings.TrimPrefix(text, "privkey:")) {
			t.Errorf("ParseInstallKey(%q) = %v", bad, err)
		}
	}
}

// The tunnel's host is the link's private name under localhost and its
// port, 80 included.
func TestTunnelHost(t *testing.T) {
	l, err := ParseLink(readVectors(t).Links[0].Text)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := Host(l), l.Public().Name()+".localhost:"+strconv.Itoa(l.Port); got != want {
		t.Errorf("Host = %q, want %q", got, want)
	}
	l.Port = 80
	if got := Host(l); got != l.Public().Name()+".localhost:80" {
		t.Errorf("Host on port 80 = %q", got)
	}
}

// Before the server lists the installation's key its ask goes unanswered
// and nothing it sends reaches the server; once listed, an HTTP request
// at the private address reaches the server through the tunnel with that
// Host, and a dial to any other address is refused before anything is
// sent.
func TestTunnelReachesThePrivateAddressAlone(t *testing.T) {
	t.Parallel()
	r := start(t, nil)
	l, err := ParseLink(r.svc.Link())
	if err != nil {
		t.Fatal(err)
	}
	text := NewInstallKey()
	tun, err := OpenTunnel(l, text)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { tun.Close() })
	k, _ := ParseInstallKey(text)

	if err := tun.Ask(context.Background()); !errors.Is(err, ErrNotLetIn) {
		t.Fatalf("an unlisted installation's ask answered %v", err)
	}
	r.ep.await(t, "the service to ask about the installation", func() bool {
		return slices.Contains(r.ep.asked, hexKey(k.Public()))
	})
	r.ep.list(k.Public())
	waitUntil(t, "the listed installation to be let in", func() bool { return tun.Ask(context.Background()) == nil })

	hc := &http.Client{Timeout: 20 * time.Second, Transport: &http.Transport{DialContext: tun.DialContext}}
	resp, err := hc.Get(l.Public().Address(l.Port) + "/served")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(body) != hexKey(k.Public()) {
		t.Fatalf("the private address answered %d %q", resp.StatusCode, body)
	}
	r.ep.mu.Lock()
	seen := slices.Clone(r.ep.requests)
	r.ep.mu.Unlock()
	if len(seen) != 1 || seen[0].host != r.host() || seen[0].path != "/served" {
		t.Errorf("the server saw %+v, want one request for %s", seen, r.host())
	}

	for _, at := range []struct{ network, addr string }{
		{"tcp", "127.0.0.1:" + strings.Split(Host(l), ":")[1]},
		{"tcp", "h-aaaaaaaaaaaaaaaa.localhost:" + strings.Split(Host(l), ":")[1]},
		{"tcp", strings.Split(Host(l), ":")[0] + ":4010"},
		{"udp", Host(l)},
		{"tcp", "cyfr.run:443"},
	} {
		if c, err := tun.DialContext(context.Background(), at.network, at.addr); err == nil {
			c.Close()
			t.Errorf("the tunnel dialled %s %s", at.network, at.addr)
		}
	}
	r.ep.mu.Lock()
	defer r.ep.mu.Unlock()
	if len(r.ep.requests) != 1 {
		t.Errorf("the refused dials reached the server: %+v", r.ep.requests)
	}
}

// The link service stopped and started again under the same key leaves an
// open tunnel's tailcat client unanswered: the tunnel's checks see it, open
// a new client under the same key, and its server is reached again within
// 60 seconds of its start, with nothing of the installation's restarted.
func TestTunnelFollowsARestartedServer(t *testing.T) {
	t.Parallel()
	r := start(t, nil)
	l, err := ParseLink(r.svc.Link())
	if err != nil {
		t.Fatal(err)
	}
	text := NewInstallKey()
	k, _ := ParseInstallKey(text)
	r.ep.list(k.Public())
	tun, err := OpenTunnel(l, text)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { tun.Close() })
	waitUntil(t, "the installation to be let in", func() bool { return tun.Ask(context.Background()) == nil })
	served := func() bool {
		hc := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{DialContext: tun.DialContext, DisableKeepAlives: true}}
		resp, err := hc.Get(l.Public().Address(l.Port) + "/served")
		if err != nil {
			return false
		}
		resp.Body.Close()
		return resp.StatusCode == http.StatusOK
	}
	if !served() {
		t.Fatal("the private address was not served before the restart")
	}

	r.svc.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	again, err := Start(ctx, r.cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { again.Close() })
	if again.Link() != r.svc.Link() {
		t.Fatal("the restarted service has another link")
	}
	restarted := time.Now()
	for !served() {
		if time.Since(restarted) > 60*time.Second {
			t.Fatal("the restarted server was not reached within 60 seconds")
		}
	}
	t.Logf("reached again %v after the restart", time.Since(restarted).Round(time.Second))
}

// The engine's proxy carries a CONNECT by name to its one host through
// dial, both ways, and refuses, dialling nothing, a CONNECT to another
// name or port, one by number, another command and a greeting that offers
// no way without authentication.
func TestSOCKSCarriesItsHostAlone(t *testing.T) {
	const host = "h-abcdefghijklmnop.localhost:4000"
	var dialled []string
	s, err := ServeSOCKS(host, func(_ context.Context, network, addr string) (net.Conn, error) {
		dialled = append(dialled, network+" "+addr)
		a, b := net.Pipe()
		go func() { io.Copy(b, b) }() // an echo
		return a, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	if !strings.HasPrefix(s.Proxy(), "socks5://127.0.0.1:") {
		t.Fatalf("Proxy = %q", s.Proxy())
	}
	at := strings.TrimPrefix(s.Proxy(), "socks5://")

	ask := func(greeting, request []byte) (net.Conn, []byte) {
		c, err := net.Dial("tcp", at)
		if err != nil {
			t.Fatal(err)
		}
		c.SetDeadline(time.Now().Add(5 * time.Second))
		c.Write(greeting)
		chose := make([]byte, 2)
		if _, err := io.ReadFull(c, chose); err != nil || chose[1] != 0 || request == nil {
			return c, chose
		}
		c.Write(request)
		got := make([]byte, 10)
		if _, err := io.ReadFull(c, got); err != nil {
			return c, nil
		}
		return c, got
	}
	byName := func(name string, port uint16) []byte {
		b := append([]byte{5, 1, 0, 3, byte(len(name))}, name...)
		return binary.BigEndian.AppendUint16(b, port)
	}

	c, got := ask([]byte{5, 1, 0}, byName("H-ABCDEFGHIJKLMNOP.localhost", 4000))
	if len(got) != 10 || got[1] != 0 {
		t.Fatalf("the CONNECT to the host answered %v", got)
	}
	c.Write([]byte("ping"))
	echo := make([]byte, 4)
	if _, err := io.ReadFull(c, echo); err != nil || !bytes.Equal(echo, []byte("ping")) {
		t.Errorf("the connection carried %q, %v", echo, err)
	}
	c.Close()

	for _, refused := range []struct {
		name              string
		greeting, request []byte
		chose, replied    byte
	}{
		{"another name", []byte{5, 1, 0}, byName("h-zzzzzzzzzzzzzzzz.localhost", 4000), 0, 2},
		{"another port", []byte{5, 1, 0}, byName("h-abcdefghijklmnop.localhost", 4001), 0, 2},
		{"loopback by name", []byte{5, 1, 0}, byName("localhost", 4000), 0, 2},
		{"an address by number", []byte{5, 1, 0}, []byte{5, 1, 0, 1, 127, 0, 0, 1, 0x0f, 0xa0}, 0, 8},
		{"bind", []byte{5, 1, 0}, []byte{5, 2, 0, 3, 1, 'x', 0, 80}, 0, 7},
		{"authentication alone", []byte{5, 1, 2}, nil, 0xff, 0},
	} {
		c, got := ask(refused.greeting, refused.request)
		c.Close()
		switch {
		case refused.request == nil && (len(got) != 2 || got[1] != refused.chose):
			t.Errorf("%s: the greeting answered %v", refused.name, got)
		case refused.request != nil && (len(got) != 10 || got[1] != refused.replied):
			t.Errorf("%s: answered %v, want reply %d", refused.name, got, refused.replied)
		}
	}
	if len(dialled) != 1 || dialled[0] != "tcp "+host {
		t.Errorf("the proxy dialled %v", dialled)
	}
}

// The cyfr binary, on each system the app runs on, links neither of the
// tailscale.com network probes that run once linked, which tailcat's build
// tags leave out of the link service: the port mapper (UPnP, NAT-PMP and
// PCP queries to the router) and captive portal detection (requests to
// detection addresses). An installation's tunnel therefore makes neither.
func TestInstallationLinksNoProbe(t *testing.T) {
	if _, err := exec.LookPath("go"); err != nil {
		t.Skip("no go command to list the binary's packages")
	}
	bad := []string{"tailscale.com/net/portmapper", "tailscale.com/net/captivedetection"}
	for _, goos := range []string{"linux", "darwin", "windows"} {
		cmd := exec.Command("go", "list", "-deps", "github.com/cyfr/codex")
		cmd.Env = append(cmd.Environ(), "GOOS="+goos, "GOARCH=arm64", "CGO_ENABLED=0")
		out, err := cmd.Output()
		if err != nil {
			t.Fatalf("go list for %s: %v", goos, err)
		}
		deps := strings.Fields(string(out))
		if !slices.Contains(deps, "github.com/tailscale/tailcat") {
			t.Fatalf("the %s binary does not link tailcat: the check proves nothing", goos)
		}
		for _, b := range bad {
			if slices.Contains(deps, b) {
				t.Errorf("the %s binary links %s", goos, b)
			}
		}
	}
}

// relayedAt is the vector link's server with its relay at 127.0.0.1:port
// under the given name.
func relayedAt(t *testing.T, name string, port int) Link {
	t.Helper()
	l, err := ParseLink(readVectors(t).Links[0].Text)
	if err != nil {
		t.Fatal(err)
	}
	ci, err := tailcat.ParseAddr(l.Tailcat)
	if err != nil {
		t.Fatal(err)
	}
	for _, n := range ci.Region[0].Nodes {
		n.HostName, n.IPv4, n.IPv6, n.DERPPort = name, "127.0.0.1", "", port
	}
	l.Tailcat = ci.Addr()
	return l
}

// refusingRelayPort is held by the client side of a loopback connection.
// Its port stays allocated throughout the test without accepting dials.
func refusingRelayPort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	var dialer net.Dialer
	conn, err := dialer.DialContext(t.Context(), "tcp4", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	return conn.LocalAddr().(*net.TCPAddr).Port
}

// The relay a tunnel asks after an unanswered ask is the one its link's
// own address names, at its IPv4 address and relay port: it answers while
// something listens there and not once nothing does.
func TestTheRelayIsAskedWhereTheLinkNamesIt(t *testing.T) {
	l, err := ParseLink(readVectors(t).Links[0].Text)
	if err != nil {
		t.Fatal(err)
	}
	if got, name, err := relayOf(l.Tailcat); err != nil || got != "192.0.2.1:443" || name != "relay.example" {
		t.Fatalf("the vector's relay reads as %q named %q, %v", got, name, err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port
	tun, err := OpenTunnel(relayedAt(t, "localhost", port), NewInstallKey())
	if err != nil {
		t.Fatal(err)
	}
	defer tun.Close()
	if err := tun.relayAnswers(context.Background()); err != nil {
		t.Fatalf("a relay that listens did not answer: %v", err)
	}
	refusing, err := OpenTunnel(relayedAt(t, "localhost", refusingRelayPort(t)), NewInstallKey())
	if err != nil {
		t.Fatal(err)
	}
	defer refusing.Close()
	if err := refusing.relayAnswers(context.Background()); err == nil {
		t.Fatal("a relay that refuses answered")
	}
}

// An ask whose relay refuses every connection says so (ErrRelayUnreached),
// not that the server has not let this installation in.
func TestAnAskWhoseRelayRefusesSaysSo(t *testing.T) {
	t.Parallel()
	tun, err := OpenTunnel(relayedAt(t, "localhost", refusingRelayPort(t)), NewInstallKey())
	if err != nil {
		t.Fatal(err)
	}
	defer tun.Close()
	if err := tun.Ask(context.Background()); !errors.Is(err, ErrRelayUnreached) || errors.Is(err, ErrNotLetIn) {
		t.Fatalf("the ask answered %v", err)
	}
}

// Closing the tunnel ends an ask in flight at once, not after its ten
// seconds.
func TestACloseEndsAnAskInFlight(t *testing.T) {
	t.Parallel()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	tun, err := OpenTunnel(relayedAt(t, "localhost", ln.Addr().(*net.TCPAddr).Port), NewInstallKey())
	if err != nil {
		t.Fatal(err)
	}
	asked := make(chan error, 1)
	began := time.Now()
	go func() { asked <- tun.Ask(context.Background()) }()
	time.Sleep(500 * time.Millisecond) // sleep-ok: the ask under way before the close; its end is what is measured
	tun.Close()
	select {
	case err := <-asked:
		if !errors.Is(err, net.ErrClosed) || time.Since(began) > 5*time.Second {
			t.Fatalf("the ask ended %v after %v", err, time.Since(began))
		}
	case <-time.After(8 * time.Second):
		t.Fatal("the ask ran on after the close")
	}
}

// Behind a proxy that carries the relay's traffic, as the environment's
// HTTPS_PROXY says, the relay is not asked: no connection is made, and the
// answer is that of a relay reached. Run in a process of its own, whose
// proxy lookup reads this environment first.
func TestTheRelayIsNotAskedBehindAProxy(t *testing.T) {
	if os.Getenv("CYFR_RELAY_PROXY_CHILD") != "1" {
		cmd := exec.Command(os.Args[0], "-test.run=^TestTheRelayIsNotAskedBehindAProxy$", "-test.count=1")
		cmd.Env = append(os.Environ(), "CYFR_RELAY_PROXY_CHILD=1", "HTTPS_PROXY=http://127.0.0.1:9", "https_proxy=", "NO_PROXY=", "no_proxy=")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("the child answered %v:\n%s", err, out)
		}
		return
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	accepted := make(chan struct{}, 1)
	go func() {
		if c, err := ln.Accept(); err == nil {
			c.Close()
			accepted <- struct{}{}
		}
	}()
	tun, err := OpenTunnel(relayedAt(t, "relay.example", ln.Addr().(*net.TCPAddr).Port), NewInstallKey())
	if err != nil {
		t.Fatal(err)
	}
	defer tun.Close()
	if err := tun.relayAnswers(context.Background()); err != nil {
		t.Fatalf("behind a proxy the relay check answered %v", err)
	}
	select {
	case <-accepted:
		t.Fatal("a connection was made to the relay outside the proxy")
	case <-time.After(300 * time.Millisecond): // sleep-ok: a dial made would have been accepted by now; none is the outcome
	}
}
