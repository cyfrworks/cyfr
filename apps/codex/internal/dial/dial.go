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
// Once the server's end has let it through, it tells that end alone, sealed to
// its key, the public address the relay's STUN sees and those this computer has
// on its own networks: cyfr-link tells none of its own, so a direct path inside
// one network begins with the server's end. The library's log goes nowhere.
package dial

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"math"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
	_ "unsafe" // for netmonNew

	"github.com/tailscale/tailcat"
	"tailscale.com/net/netmon"
	"tailscale.com/net/tshttpproxy"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/util/eventbus"

	"github.com/cyfr/codex/internal/link"
)

const (
	// standingWithin bounds a connection through a client that something came
	// through before.
	standingWithin = 4 * time.Second
	// heardWithin bounds how long a client that says first who it is waits to be
	// let through, which it asks for every second, and announcedWithin that and
	// its connection: a server's end that has just had another client under the
	// key answers that one for some seconds more.
	heardWithin     = 5 * time.Second
	announcedWithin = 12 * time.Second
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

// Dialer is the way to one CYFR by its link.
type Dialer struct {
	logf   logger.Logf
	link   link.Link
	key    key.NodePrivate
	relays []relay
	// lookup asks the system where a name is.
	lookup func(ctx context.Context, network, host string) ([]netip.Addr, error)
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
	// readies gives Server, once: the addresses of the link's relays.
	readies sync.Mutex
	// over is done once another is in its place, or is to be.
	over context.Context
	ends context.CancelFunc

	mu    sync.Mutex
	heard time.Time // zero while nothing came through
	wait  int       // how many wait for a connection through it
}

// relay is one of the hosts the link's address names.
type relay struct {
	name string
	port uint16
	// at is where the link says it is, and empty for one it gives the name of
	// alone, which is asked for as a client begins (find).
	at []netip.Addr
}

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
	d := &Dialer{logf: logf, link: l, key: key, relays: relays, lookup: net.DefaultResolver.LookupNetIP, events: eventbus.New()}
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
	c := &client{Client: tailcat.Client{Key: d.key, Logf: d.logf}}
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
	c.mu.Lock()
	c.ends()
	c.mu.Unlock()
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
// client that something came through before, and nothing came through it for
// anybody else meanwhile, another takes its place and says anew who this is,
// once. One that is replaced while it is waited for, as by a change of the
// network, was no try. A client that nobody ever answered is over once the last
// who waits for it is gone, so that nothing goes on once nobody asks.
func (d *Dialer) Dial(ctx context.Context) (net.Conn, error) {
	return d.dial(ctx, uint16(d.link.Port))
}

func (d *Dialer) dial(ctx context.Context, port uint16) (net.Conn, error) {
	for {
		c := d.current()
		if c == nil {
			return nil, net.ErrClosed
		}
		began, wasHeard := c.enters()
		conn, err := d.through(ctx, c, port, wasHeard)
		left := c.leaves(began, ctx.Err() != nil)
		if err == nil {
			return conn, nil
		}
		if left == silent {
			d.renew(c)
		}
		switch {
		case ctx.Err() != nil:
			return nil, ctx.Err()
		// Another client is in its place, or this one is known to lead there now.
		case left == over, wasHeard && left == silent, !wasHeard && left == answered:
			continue
		}
		return nil, err
	}
}

// through opens a connection through c. A client that nothing came through yet
// says first who it is, and the relay is looked for beside it: where that says
// at once that nobody is there, nothing else is waited for.
func (d *Dialer) through(ctx context.Context, c *client, port uint16, isKnown bool) (net.Conn, error) {
	within := announcedWithin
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
		if err := d.ready(ctx, c); err != nil {
			return nil, fmt.Errorf("%w (%w)", ErrUnreached, err)
		}
		go func() {
			err := d.relayAnswers(ctx)
			looked <- err
			if err != nil && !errors.Is(err, context.DeadlineExceeded) {
				cancel()
			}
		}()
	}
	conn, err := c.opens(ctx, port, isKnown)
	if err == nil {
		if c.hears() {
			return &hearing{Conn: conn, through: c}, nil
		}
		// It came as the client was given up.
		conn.Close()
		err = net.ErrClosed
	}
	if ctx.Err() == nil && isKnown {
		// It was not waited for in vain: somebody said no.
		c.hears()
	}
	cancel()
	if relay := <-looked; relay != nil && !errors.Is(relay, context.Canceled) {
		return nil, fmt.Errorf("%w (%w)", ErrUnreached, relay)
	}
	return nil, fmt.Errorf("%w (%w)", ErrUnanswered, err)
}

func (c *client) opens(ctx context.Context, port uint16, isKnown bool) (net.Conn, error) {
	if !isKnown {
		ctx, cancel := context.WithTimeout(ctx, heardWithin)
		defer cancel()
		if _, err := c.Ping(ctx); err != nil {
			return nil, err
		}
	}
	return c.DialTCPPort(ctx, port)
}

// enters is when somebody began to wait for a connection through c, and whether
// anything had come through it by then.
func (c *client) enters() (began time.Time, wasHeard bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.wait++
	return time.Now(), !c.heard.IsZero()
}

// hears notes that something came through c, and is false where c is over.
func (c *client) hears() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.over.Err() != nil {
		return false
	}
	c.heard = time.Now()
	return true
}

// left is how somebody who waited leaves a client.
type left int

const (
	// answered is one that something came through since they began, or before,
	// where they gave up by themselves, which says nothing of it.
	answered left = iota
	// awaited is one that nothing ever came through, and that others wait for.
	awaited
	// silent is one that nothing came through since they began. It is over.
	silent
	// over is one that was over already.
	over
)

// leaves is how c is left by who began to wait then, and ends it where it is
// silent. That is one step: whoever comes through meanwhile either keeps it or
// is told that it is over.
func (c *client) leaves(began time.Time, gaveUp bool) left {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.wait--
	switch {
	case c.over.Err() != nil:
		return over
	case c.heard.After(began) || gaveUp && !c.heard.IsZero():
		return answered
	case c.heard.IsZero() && c.wait > 0:
		return awaited
	}
	c.ends()
	return silent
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

// goesByProxy is whether a proxy carries what goes to it, as the library's own
// connection asks (HTTPS_PROXY, and the system's on Windows).
func (r relay) goesByProxy() bool {
	asked := &http.Request{Method: http.MethodGet, URL: &url.URL{Scheme: "https", Host: r.name, Path: "/"}}
	by, err := tshttpproxy.ProxyFromEnvironment(asked)
	return err == nil && by != nil
}

// relayAnswers is nil once one of the link's relays takes a connection, which
// is closed at once. Where a proxy carries what goes there none is made and nil
// is answered: one made past it would leave the way the person set, and says
// nothing of the proxy's.
func (d *Dialer) relayAnswers(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, relayWithin)
	defer cancel()
	var why error
	for _, it := range d.relays {
		if it.goesByProxy() {
			return nil
		}
		at, err := d.find(ctx, it)
		if err != nil {
			why = err
			continue
		}
		for _, at := range at {
			var dialer net.Dialer
			conn, err := dialer.DialContext(ctx, "tcp", netip.AddrPortFrom(at, it.port).String())
			if err == nil {
				return conn.Close()
			}
			why = err
		}
	}
	return why
}

// ErrRelay is a link whose relay is none that the app goes to.
var ErrRelay = errors.New("the link names a relay the app does not go to")

// relaysOf is the hosts of l's one relay region. A link is a stranger's text:
// it can turn no check of a certificate off nor have it made against another
// name, and lead neither to this computer nor to one that only its own cable
// leads to, where clouds keep their keys. To a private address it leads only
// where it says that one itself, as a link does whose CYFR has a relay of its
// own.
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
		if node.InsecureForTests || !isNamed || !hostName.MatchString(node.HostName) || strings.HasSuffix(node.HostName, ".localhost") {
			return nil, ErrRelay
		}
		// None says 443, and of STUN 3478, or by -1 that there is none.
		if node.DERPPort < 0 || node.DERPPort > math.MaxUint16 || node.STUNPort < -1 || node.STUNPort > math.MaxUint16 {
			return nil, ErrRelay
		}
		it := relay{name: node.HostName, port: uint16(cmp.Or(node.DERPPort, 443))}
		for _, ip := range []string{node.IPv4, node.IPv6} {
			if ip == "" || ip == "none" {
				continue
			}
			at, err := netip.ParseAddr(ip)
			if err != nil || !isAbroad(at) {
				return nil, ErrRelay
			}
			it.at = append(it.at, at.Unmap())
		}
		relays = append(relays, it)
	}
	if len(relays) == 0 {
		return nil, ErrRelay
	}
	return relays, nil
}

// hostName is a name of the DNS as a certificate has it, in lowercase.
var hostName = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$`)

// clouds are the addresses by which a cloud's own machine gives keys away, where
// a router could lead there (contracts/vectors/egress_blocks.json).
var clouds = []netip.Addr{
	netip.MustParseAddr("100.100.100.200"),
	netip.MustParseAddr("168.63.129.16"),
	netip.MustParseAddr("192.0.0.192"),
	netip.MustParseAddr("fd00:ec2::254"),
	netip.MustParseAddr("fd20:ce::254"),
}

// isAbroad is whether at is an address of another computer that a router
// leads to, and no cloud's own.
func isAbroad(at netip.Addr) bool {
	at = at.Unmap()
	isNobodys := at.Is4() && (at.As4()[0] == 0 || at.As4()[0] >= 240)
	return at.Zone() == "" && !isNobodys && at.IsGlobalUnicast() && !slices.Contains(clouds, at)
}

// shared is what providers, and Tailscale's networks, give to computers that
// the internet does not reach (RFC 6598).
var shared = netip.MustParsePrefix("100.64.0.0/10")

// isPrivate is whether at is of a network that not everybody reaches.
func isPrivate(at netip.Addr) bool {
	at = at.Unmap()
	return at.IsPrivate() || shared.Contains(at)
}

// find is where r is. Of a name it is the public addresses the name has: a
// name that leads to this computer or into the person's own network leads
// nowhere.
func (d *Dialer) find(ctx context.Context, r relay) ([]netip.Addr, error) {
	if len(r.at) > 0 {
		return r.at, nil
	}
	all, err := d.lookup(ctx, "ip", r.name)
	if err != nil {
		return nil, err
	}
	var public []netip.Addr
	for _, at := range all {
		if at = at.Unmap(); isAbroad(at) && !isPrivate(at) {
			public = append(public, at)
		}
	}
	if len(public) == 0 {
		return nil, fmt.Errorf("%s has no public address", r.name)
	}
	return public, nil
}

// ready gives c the link's address with its relays where they are now, so that
// the library looks no name up itself, and goes to no other address than one
// that was looked at. A proxy looks a relay's name up for itself: where nobody
// here knows it, the library has no address of it, and goes by the proxy alone.
func (d *Dialer) ready(ctx context.Context, c *client) error {
	c.readies.Lock()
	defer c.readies.Unlock()
	if c.Server != "" {
		return nil
	}
	ci, err := tailcat.ParseAddr(d.link.Tailcat)
	if err != nil {
		return err
	}
	for i, it := range d.relays {
		node := ci.Region[0].Nodes[i]
		all, err := d.find(ctx, it)
		if err != nil && !it.goesByProxy() {
			return err
		}
		// "none" has the library ask for no address of that kind, where the
		// link says nothing of it too.
		node.IPv4, node.IPv6 = "none", "none"
		for _, at := range slices.Backward(all) {
			if at.Is4() {
				node.IPv4 = at.String()
			} else {
				node.IPv6 = at.String()
			}
		}
	}
	c.Server = ci.Addr()
	return nil
}
