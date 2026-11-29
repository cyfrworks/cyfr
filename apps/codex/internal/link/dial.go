// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tailscale/tailcat"
	"tailscale.com/net/tshttpproxy"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
)

// An installation's end of the link: the tunnel key it makes for one
// server, the request it shows to be let onto that server's device list,
// and the tunnel it reaches that server's private address through, and
// nothing else.
//
// Its network use is the pinned tailcat library's as a client of a
// self-contained address, which names its relay region whole, so nothing
// fetches a region list: the region's relay on 443 and its STUN, and a
// network check every 5 minutes and on a network change; and, after an ask
// the server did not answer, one TCP connection to that relay's host and
// port, closed at once, made only where no proxy carries the relay's
// traffic (relayAnswers). It advertises its
// own interface addresses and the public address STUN sees to the server
// alone, inside the tunnel's encrypted discovery messages, so that the
// server, which tells an installation none of its own (name.go), can reach
// an installation on its own network directly; the relay carries the
// traffic otherwise. The cyfr binary links neither tailscale.com's port
// mapper nor its captive portal detection (TestInstallationLinksNoProbe),
// and the library's log goes nowhere: nothing here makes a log policy,
// the one way its logs are uploaded, and the tunnel's own log is
// discarded.

// PingEvery is how often an open tunnel checks that its server still
// answers it, and Misses how many checks in a row may fail before the
// tunnel closes its tailcat client and opens a new one under the same key:
// a client whose server restarted is not answered again until it
// announces itself anew, which an open client never does.
const (
	PingEvery = 15 * time.Second
	Misses    = 2
)

// pingWithin bounds one check: a connection through the tunnel to the
// server's port, closed at once. relayWithin bounds the connection to the
// relay after an unanswered ask.
const (
	pingWithin  = 10 * time.Second
	relayWithin = 5 * time.Second
)

// ErrNotLetIn is a server's silence to an installation not on its device
// list: the tunnel did not open within the ask's time, its relay reached.
// ErrRelayUnreached is an unanswered ask whose relay this computer cannot
// open a connection to, with no network for one: tailcat's ask says
// neither, so the relay is asked apart (relayAnswers).
var (
	ErrNotLetIn       = errors.New("the CYFR has not let this installation in")
	ErrRelayUnreached = errors.New("this computer cannot reach the link's relay")
)

// NewInstallKey is a new installation key for one server: a tailcat client
// key in its text form, privkey:<64 hex>, which the installation keeps in
// that server's entry of its list of CYFRs.
func NewInstallKey() string {
	b, _ := key.NewNode().MarshalText() // a node key's text form never fails
	return string(b)
}

// errInstallKey is ParseInstallKey's one refusal; it never quotes the key.
var errInstallKey = errors.New("the installation key is not privkey:<64 hex>")

// ParseInstallKey reads an installation key as NewInstallKey writes it.
// A zero key is refused: tailcat takes one as "make a new one", which
// would give the installation another request at every start.
func ParseInstallKey(text string) (key.NodePrivate, error) {
	var k key.NodePrivate
	if !strings.HasPrefix(text, "privkey:") || !publicText.MatchString(strings.TrimPrefix(text, "privkey:")) ||
		k.UnmarshalText([]byte(text)) != nil || k.IsZero() {
		return key.NodePrivate{}, errInstallKey
	}
	return k, nil
}

// InstallPublic is the public half of an installation key, the key its
// request names.
func InstallPublic(k key.NodePrivate) Public { return Public(k.Public().Raw32()) }

// Tunnel is an installation's way to one server through its link: a
// tailcat client of the link's address under the installation's key. It
// dials the server's private address and no other (DialContext), asks to
// be let in (Ask), and once let in checks the server every PingEvery,
// opening a new client after Misses checks fail in a row (watch).
type Tunnel struct {
	server tailcat.Addr
	key    key.NodePrivate
	port   uint16
	host   string
	// relay is the relay's host and port as a dial names them, and
	// relayName the name its client asks a proxy for.
	relay, relayName string
	every            time.Duration
	misses           int

	mu      sync.Mutex
	client  *tailcat.Client
	closed  bool
	watched bool
	stop    chan struct{}
	done    chan struct{}
}

// OpenTunnel is the tunnel to l's server under the installation key
// keyText. It starts nothing on the network: the first Ask or dial does.
func OpenTunnel(l Link, keyText string) (*Tunnel, error) {
	k, err := ParseInstallKey(keyText)
	if err != nil {
		return nil, err
	}
	if err := selfContained(string(l.Tailcat)); err != nil {
		return nil, err
	}
	relay, relayName, err := relayOf(l.Tailcat)
	if err != nil {
		return nil, err
	}
	t := &Tunnel{server: l.Tailcat, key: k, port: uint16(l.Port), host: Host(l), relay: relay, relayName: relayName,
		every: PingEvery, misses: Misses,
		stop: make(chan struct{}), done: make(chan struct{})}
	t.client = t.newClient()
	return t, nil
}

// Host is the host and port an engine or an HTTP client names to reach
// l's server at its private address, the private name under localhost and
// the link's port, as Go's HTTP client and the engine's proxy request
// spell it: with the port, 80 included.
func Host(l Link) string {
	return net.JoinHostPort(l.Public().Name()+".localhost", strconv.Itoa(l.Port))
}

// relayOf is the host and port of the relay the self-contained address a
// names, as its client dials it, and its name: its region's first node
// that relays, at its IPv4 address, else its IPv6 one, else its name, and
// its relay port, 443 where it names none.
func relayOf(a tailcat.Addr) (relay, name string, err error) {
	ci, err := tailcat.ParseAddr(a)
	if err != nil {
		return "", "", err
	}
	for _, r := range ci.Region {
		for _, n := range r.Nodes {
			if n.STUNOnly {
				continue
			}
			host := n.HostName
			if ip := net.ParseIP(n.IPv6); ip != nil {
				host = n.IPv6
			}
			if ip := net.ParseIP(n.IPv4); ip != nil {
				host = n.IPv4
			}
			port := n.DERPPort
			if port == 0 {
				port = 443
			}
			return net.JoinHostPort(host, strconv.Itoa(port)), n.HostName, nil
		}
	}
	return "", "", errors.New("its address names no relay")
}

// relayAnswers is nil when a TCP connection to the link's relay opens
// within relayWithin: one connection, closed at once, to a host the
// tunnel uses already. Where a proxy carries the relay's traffic, as the
// library's own relay connection asks (tshttpproxy.ProxyFromEnvironment:
// HTTPS_PROXY and the environment's other proxy settings, and on Windows
// the system's), no connection is made and nil is answered: one direct
// would leave the proxy the person set, and says nothing of the proxy's
// way.
func (t *Tunnel) relayAnswers(ctx context.Context) error {
	asked := &http.Request{Method: http.MethodGet, URL: &url.URL{Scheme: "https", Host: t.relayName, Path: "/"}}
	if through, err := tshttpproxy.ProxyFromEnvironment(asked); err == nil && through != nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, relayWithin)
	defer cancel()
	var d net.Dialer
	conn, err := d.DialContext(ctx, "tcp", t.relay)
	if err != nil {
		return err
	}
	return conn.Close()
}

func (t *Tunnel) newClient() *tailcat.Client {
	// The library's log names keys and addresses: it says nothing here.
	return &tailcat.Client{Server: t.server, Key: t.key, Logf: logger.Discard}
}

// current is the client open now, or an error once the tunnel is closed.
func (t *Tunnel) current() (*tailcat.Client, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return nil, net.ErrClosed
	}
	return t.client, nil
}

// Ask announces the installation to the server and waits for the server
// to answer it, up to ten seconds (tailcat's own bound), ctx's end or the
// tunnel's close: nil once the server has let it in, ErrNotLetIn when it
// said nothing, as it says nothing to a key not on its device list, or
// ErrRelayUnreached when its relay cannot be reached either. A close ends
// it at once with net.ErrClosed. Once let in, the tunnel checks its server
// from here on (watch).
func (t *Tunnel) Ask(ctx context.Context) error {
	c, err := t.current()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		select {
		case <-t.stop:
			cancel()
		case <-ctx.Done():
		}
	}()
	if _, err := c.Ping(ctx); err != nil {
		select {
		case <-t.stop:
			return net.ErrClosed
		default:
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if relay := t.relayAnswers(ctx); relay != nil {
			return fmt.Errorf("%w (%v)", ErrRelayUnreached, relay)
		}
		return fmt.Errorf("%w (%v)", ErrNotLetIn, err)
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if !t.watched && !t.closed {
		t.watched = true
		go t.watch()
	}
	return nil
}

// DialContext opens a connection to the server's private address through
// the tunnel: network tcp and addr exactly Host. Any other address is
// refused, and nothing is sent anywhere for it.
func (t *Tunnel) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	if network != "tcp" && network != "tcp4" && network != "tcp6" {
		return nil, fmt.Errorf("the link carries tcp alone, not %s", network)
	}
	if !strings.EqualFold(addr, t.host) {
		return nil, fmt.Errorf("the link reaches %s alone", t.host)
	}
	c, err := t.current()
	if err != nil {
		return nil, err
	}
	return c.DialTCPPort(ctx, t.port)
}

// watch checks the server every t.every once the tunnel is let in: a
// connection to its port through the tunnel, closed at once. After
// t.misses failures in a row it closes the client and opens a new one
// under the same key, which announces itself again at its first use, so a
// server that restarted is reached again with nothing restarted here.
func (t *Tunnel) watch() {
	defer close(t.done)
	tick := time.NewTicker(t.every)
	defer tick.Stop()
	missed := 0
	for {
		select {
		case <-t.stop:
			return
		case <-tick.C:
		}
		if t.check() {
			missed = 0
			continue
		}
		if missed++; missed < t.misses {
			continue
		}
		missed = 0
		t.mu.Lock()
		if t.closed {
			t.mu.Unlock()
			return
		}
		old := t.client
		t.client = t.newClient()
		t.mu.Unlock()
		old.Close()
	}
}

// check is whether a connection to the server's port opens through the
// tunnel within pingWithin.
func (t *Tunnel) check() bool {
	ctx, cancel := context.WithTimeout(context.Background(), pingWithin)
	defer cancel()
	go func() {
		select {
		case <-t.stop:
			cancel()
		case <-ctx.Done():
		}
	}()
	conn, err := t.DialContext(ctx, "tcp", t.host)
	if err != nil {
		return false
	}
	conn.Close()
	return true
}

// Close closes the tunnel: its client, every connection through it and
// its checks. A dial or an ask after it is refused.
func (t *Tunnel) Close() error {
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return nil
	}
	t.closed = true
	c, watched := t.client, t.watched
	close(t.stop)
	t.mu.Unlock()
	err := c.Close()
	if watched {
		<-t.done
	}
	return err
}
