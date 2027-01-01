// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package dial is the app's end of the link: the one connection it can make,
// to the port of the CYFR whose link it was given, and the pipe cyfr-dial
// carries it over (Carry).
//
// Its network use is the pinned tailcat library's as a client of an address
// that names its relay whole, so that nothing fetches a list of relays:
//   - to the link's relay alone, a TLS connection on its port and STUN; a
//     look whether the relay answers, one connection closed at once, where no
//     proxy carries what goes there (relayAnswers);
//   - to the addresses the server's end gives inside the tunnel for a direct
//     path, of which cyfr-link gives its public ones alone, over one UDP port
//     for IPv4 and one for IPv6;
//   - a network check every 5 minutes, and all of it anew once the network
//     changes.
//
// It listens on no TCP port, and takes no connection the server's end opens.
// It tells the server's end the public address the relay's STUN sees and none
// of this computer's own (TellNoLocalAddress), so that a direct path inside
// one network is the router's to make. The library's log goes nowhere.
package dial

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	_ "unsafe" // for netmonNew

	"github.com/tailscale/tailcat"
	"tailscale.com/envknob"
	"tailscale.com/net/netmon"
	"tailscale.com/net/tshttpproxy"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/util/eventbus"

	"github.com/cyfr/codex/internal/link"
)

const (
	// standingWithin bounds a connection through a client that something came
	// through before, and announcedWithin one that has to say first who it is.
	standingWithin  = 5 * time.Second
	announcedWithin = 10 * time.Second
	// relayWithin bounds the look whether the relay answers.
	relayWithin = 5 * time.Second
)

var (
	// ErrUnanswered is a server that said nothing: it is away, or does not let
	// this installation in, which it does not say.
	ErrUnanswered = errors.New("the CYFR does not answer")
	// ErrUnreached is a relay this computer cannot open a connection to.
	ErrUnreached = errors.New("this computer cannot reach the link's relay")
)

// netmonNew is how tailcat makes what tells it that the network changed. On a
// change it would take the UDP port it has again, by its number, and Windows
// asks a person whether to let a program in that takes a port by number,
// which it does not where the system chooses one. So tailcat is told of no
// change, and the Dialer begins anew on one instead.
//
//go:linkname netmonNew github.com/tailscale/tailcat.netmonNew
var netmonNew func(*eventbus.Bus, logger.Logf) (*netmon.Monitor, error)

func init() {
	netmonNew = func(*eventbus.Bus, logger.Logf) (*netmon.Monitor, error) { return netmon.NewStatic(), nil }
}

// TellNoLocalAddress keeps the addresses this computer has on its own networks
// from the server's end. It holds for the whole process, before the first
// Dialer.
func TellNoLocalAddress() { envknob.Setenv("TS_DEBUG_OMIT_LOCAL_ADDRS", "true") }

// Dialer is the way to one CYFR by its link.
type Dialer struct {
	logf   logger.Logf
	link   link.Link
	key    key.NodePrivate
	relays []relay
	events *eventbus.Bus
	watch  *netmon.Monitor

	mu     sync.Mutex
	client *client // nil once closed
	out    string  // outward, as it last was
}

// client is a tailcat client, and when something last came through it: a
// server that began anew knows it no more, and it never finds that out.
type client struct {
	tailcat.Client
	heard atomic.Pointer[time.Time]
	// over is done once another is in its place.
	over context.Context
	ends context.CancelFunc
}

// relay is one of the hosts the link's address names, by its name and as it is
// dialed.
type relay struct{ name, at string }

// Open is the way to the CYFR l leads to, under the installation's key. It
// starts nothing on the network: the first Dial does.
func Open(l link.Link, key key.NodePrivate) (*Dialer, error) {
	relays, err := relaysOf(l)
	if err != nil {
		return nil, err
	}
	return open(l, key, relays, logger.Discard)
}

func open(l link.Link, key key.NodePrivate, relays []relay, logf logger.Logf) (*Dialer, error) {
	d := &Dialer{logf: logf, link: l, key: key, relays: relays, events: eventbus.New()}
	d.client = d.anew()
	watch, err := netmon.New(d.events, logger.Discard)
	if err != nil {
		d.events.Close()
		return nil, fmt.Errorf("watch the network: %w", err)
	}
	d.watch, d.out = watch, outward(watch.InterfaceState())
	watch.RegisterChangeCallback(d.changed)
	watch.Start()
	return d, nil
}

// changed begins anew where this computer goes out another way than before,
// or has slept so long that what is open leads nowhere. A network beside that,
// as containers have, is nothing to it.
func (d *Dialer) changed(how *netmon.ChangeDelta) {
	// The newest there is: a change is told beside the ones before and after.
	out := outward(d.watch.InterfaceState())
	d.mu.Lock()
	isAnother := out != d.out
	d.out = out
	d.mu.Unlock()
	if isAnother || how.RebindLikelyRequired && how.TimeJumped() {
		d.renew(d.current())
	}
}

// outward is how a computer goes out: by which card, from which addresses, and
// by which proxy. Of IPv6 it is the networks alone, since a computer has another
// address there every day beside those of before.
func outward(state *netmon.State) string {
	var from []netip.Prefix
	for _, at := range state.InterfaceIPs[state.DefaultRouteInterface] {
		if at.Addr().Is6() {
			at = at.Masked()
		}
		from = append(from, at)
	}
	slices.SortFunc(from, netip.Prefix.Compare)
	return fmt.Sprint(state.DefaultRouteInterface, slices.Compact(from), state.HTTPProxy, state.PAC)
}

func (d *Dialer) anew() *client {
	c := &client{Client: tailcat.Client{Server: d.link.Tailcat, Key: d.key, Logf: d.logf}}
	c.over, c.ends = context.WithCancel(context.Background())
	return c
}

func (d *Dialer) current() *client {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.client
}

// renew puts a new client in the place of c, and ends every connection through
// c. One that is not there any more was replaced already.
func (d *Dialer) renew(c *client) {
	d.mu.Lock()
	if c == nil || d.client != c {
		d.mu.Unlock()
		return
	}
	d.client = d.anew()
	d.mu.Unlock()
	c.end()
}

// end ends c, whoever waits for a connection through it, and every one there is.
func (c *client) end() {
	c.ends()
	c.Close()
}

// Close ends the way and every connection through it.
func (d *Dialer) Close() {
	d.watch.Close()
	d.mu.Lock()
	c := d.client
	d.client = nil
	d.mu.Unlock()
	if c != nil {
		c.end()
	}
	d.events.Close()
}

// Dial opens a connection to the CYFR's port. Where nothing answers through a
// client, and nothing came through it for anybody else meanwhile, another
// takes its place and says anew who this is, once. One that is replaced while
// it is waited for, as by a change of the network, was no try.
func (d *Dialer) Dial(ctx context.Context) (net.Conn, error) {
	for tried := false; ; {
		c := d.current()
		if c == nil {
			return nil, net.ErrClosed
		}
		began := time.Now()
		conn, err := d.through(ctx, c)
		switch {
		case err == nil:
			return conn, nil
		case ctx.Err() != nil:
			return nil, ctx.Err()
		case c.over.Err() != nil:
			continue
		case errors.Is(err, ErrUnreached) || tried:
			return nil, err
		}
		if at := c.heard.Load(); at != nil && at.After(began) {
			return nil, err
		}
		tried = true
		d.renew(c)
	}
}

// through opens a connection through c. A client that nothing came through yet
// is given the longer time, and the relay is looked for beside it: where that
// says at once that nobody is there, nothing else is waited for.
func (d *Dialer) through(ctx context.Context, c *client) (net.Conn, error) {
	within, isKnown := announcedWithin, c.heard.Load() != nil
	if isKnown {
		within = standingWithin
	}
	ctx, cancel := context.WithTimeout(ctx, within)
	defer cancel()
	defer context.AfterFunc(c.over, cancel)()
	looked := make(chan error, 1)
	if isKnown {
		looked <- nil
	} else {
		go func() {
			err := d.relayAnswers(ctx)
			looked <- err
			if err != nil && !errors.Is(err, context.DeadlineExceeded) {
				cancel()
			}
		}()
	}
	conn, err := c.DialTCPPort(ctx, uint16(d.link.Port))
	if err == nil {
		c.hears()
		return &hearing{Conn: conn, through: c}, nil
	}
	if ctx.Err() == nil {
		// It was not waited for in vain: somebody said no.
		c.hears()
	}
	cancel()
	if relay := <-looked; relay != nil && !errors.Is(relay, context.Canceled) {
		return nil, fmt.Errorf("%w (%v)", ErrUnreached, relay)
	}
	return nil, fmt.Errorf("%w (%v)", ErrUnanswered, err)
}

func (c *client) hears() {
	now := time.Now()
	c.heard.Store(&now)
}

// hearing is a connection that says when something came through it.
type hearing struct {
	net.Conn
	through *client
}

func (h *hearing) Read(b []byte) (int, error) {
	n, err := h.Conn.Read(b)
	if n > 0 {
		h.through.hears()
	}
	return n, err
}

// CloseWrite says that nothing more is sent.
func (h *hearing) CloseWrite() error {
	if it, ok := h.Conn.(interface{ CloseWrite() error }); ok {
		return it.CloseWrite()
	}
	return nil
}

// relayAnswers is nil once one of the link's relays takes a connection, which
// is closed at once. Where a proxy carries what goes there, as the library's
// own connection asks (HTTPS_PROXY, and the system's on Windows), none is made
// and nil is answered: one made past it would leave the way the person set,
// and says nothing of the proxy's.
func (d *Dialer) relayAnswers(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, relayWithin)
	defer cancel()
	var why error
	for _, it := range d.relays {
		asked := &http.Request{Method: http.MethodGet, URL: &url.URL{Scheme: "https", Host: it.name, Path: "/"}}
		if by, err := tshttpproxy.ProxyFromEnvironment(asked); err == nil && by != nil {
			return nil
		}
		var dialer net.Dialer
		conn, err := dialer.DialContext(ctx, "tcp", it.at)
		if err == nil {
			return conn.Close()
		}
		why = err
	}
	return why
}

// ErrRelay is a link whose relay is none that the app goes to.
var ErrRelay = errors.New("the link names a relay the app does not go to")

// relaysOf is the hosts of l's one relay region. A link is a stranger's text:
// it can turn no check of a certificate off nor have it made against another
// name, and lead neither to this computer nor to one that only its own cable
// leads to, where clouds keep their keys.
func relaysOf(l link.Link) ([]relay, error) {
	ci, err := tailcat.ParseAddr(l.Tailcat)
	if err != nil {
		return nil, err
	}
	if len(ci.Region) != 1 {
		return nil, ErrRelay
	}
	var relays []relay
	for _, node := range ci.Region[0].Nodes {
		isNamed := node.CertName == "" || node.CertName == node.HostName
		if node.InsecureForTests || !isNamed || !mayLeadTo(node.HostName) {
			return nil, ErrRelay
		}
		host := node.HostName
		for _, ip := range []string{node.IPv6, node.IPv4} {
			if ip == "" || ip == "none" {
				continue
			}
			if at, err := netip.ParseAddr(ip); err != nil || !isAbroad(at) {
				return nil, ErrRelay
			}
			host = ip
		}
		port := node.DERPPort
		if port == 0 {
			port = 443
		}
		relays = append(relays, relay{name: node.HostName, at: net.JoinHostPort(host, strconv.Itoa(port))})
	}
	if len(relays) == 0 {
		return nil, ErrRelay
	}
	return relays, nil
}

// hostName is a name of the DNS as a certificate has it, in lowercase.
var hostName = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$`)

// mayLeadTo is whether a relay may be called host.
func mayLeadTo(host string) bool {
	if at, err := netip.ParseAddr(host); err == nil {
		return isAbroad(at)
	}
	return hostName.MatchString(host) && host != "localhost" && !strings.HasSuffix(host, ".localhost")
}

// isAbroad is whether at is an address of another computer that a router
// leads to.
func isAbroad(at netip.Addr) bool {
	at = at.Unmap()
	return at.Zone() == "" && (at.IsGlobalUnicast() || at.IsPrivate())
}
