// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"cmp"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/tailscale/tailcat"
	"tailscale.com/envknob"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/tsd"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/wgengine"
)

// The rest of the link service's environment, beside KeyVar: the key to
// its control channel, the endpoint's tunnel listener, and the server's
// port, which is the one tunnel port served and the port the private
// address carries. The relay region is the service's own (RegionFile).
const (
	SecretVar = "CYFR_LINK_SECRET"
	SocketVar = "CYFR_LINK_SOCKET"
	PortVar   = "CYFR_PORT"
)

// The service's admission bounds. A key the endpoint refused, or told the
// service to drop, is not asked about again for RefusalMemory; across keys
// at most AsksPerSecond are asked about in any second, and the rest are
// refused unasked. With the control channel down no one is admitted, and
// once it has been down for DownGrace every peer is dropped. The peers are
// reported every PeersEvery and on change.
const (
	RefusalMemory = 5 * time.Second
	AsksPerSecond = 20
	DownGrace     = 60 * time.Second
	PeersEvery    = 30 * time.Second
)

// shares is how the connections the endpoint takes of the service at once are
// shared out, most being how many it said that is. All peers' requests
// together have all but an eighth of them, and one at least is left, so that
// however many peers there are the control channel finds a place. One peer has
// at most each, an eighth, or up to four where that is no more than half. A
// number that becomes smaller holds at once for what is open already (fits).
func shares(most int) (all, each int) {
	return most - max(1, most/8), max(1, most/8, min(most, 8)/2)
}

// connsMax is the most connections an endpoint may say it takes.
const connsMax = 65536

const (
	// answerWithin bounds the wait for the endpoint's answer to an admit;
	// no answer is a refusal, and is not remembered.
	answerWithin = 5 * time.Second
	// leavesWithin is how long the endpoint has to end a connection that was
	// ended here.
	leavesWithin = 5 * time.Second
	// writeWithin bounds a write or a ping on the control channel; one
	// that does not finish closes it.
	writeWithin = 10 * time.Second
	// peersPoll is how often the service looks for a change in its peers.
	peersPoll = time.Second
	// redialMax caps the wait between attempts to open the control
	// channel.
	redialMax = 10 * time.Second
	// partingWithin is how long after a key is dropped its tunnel still
	// carries packets: the closes of its connections, so that its app hears
	// them end. Nothing is served to it meanwhile.
	partingWithin = time.Second
	// socketMax is the longest path a Unix socket's address holds with
	// its terminating NUL.
	socketMax = 107
)

// Config is what the service runs with. ConfigFromEnv fills it from the
// environment; RegionFile, Region, DERPMap and Logf are a caller's.
type Config struct {
	Key    key.NodePrivate
	PSK    tailcat.PresharedKey
	Secret string
	Socket string
	Port   uint16
	// RegionFile is where the relay region is kept (cyfr-link's is
	// RegionFile): Start runs on the region it holds, and when it holds
	// none, chooses one and keeps it there before the endpoint is sent
	// the link. The relay map is kept beside it (relayMap). Empty keeps
	// neither.
	RegionFile string
	// Own is the one relay region the service runs on where the operator has a
	// relay of their own (RelayVar): nothing is fetched, and neither RegionFile
	// nor what is beside it is read or written, so that without it the service
	// runs on the region it had.
	Own *tailcfg.DERPRegion
	// Region is the relay region's number while RegionFile keeps none;
	// zero picks the nearest.
	Region tailcfg.DERPRegionID
	// DERPMap is the relay regions to pick from; nil is tailcat's,
	// fetched from tailcat.DefaultDERPMapURL (https://tailcat.dev/derpmap.json)
	// at every start, the region set or not, and the one kept beside
	// RegionFile where none is given.
	DERPMap *tailcfg.DERPMap
	// Logf is where the service says what it does; nil is log.Printf.
	Logf logger.Logf

	clock clock
	// mapURL, a test's, is where the relay map is fetched from.
	mapURL string
}

var secretText = regexp.MustCompile(`^[0-9a-f]{64}$`)

// ValidSecret reports whether text is a control channel key as the first run
// mints one, 64 lowercase hexadecimal digits, the one form the service and
// the endpoint take.
func ValidSecret(text string) bool { return secretText.MatchString(text) }

// debugAddrVar is tailcat's debug knob that prints the server's address,
// its pre-shared key inside, to the standard log whenever the address is
// made (tailcat.go:1096-1098, :1145-1148 at v0.8.0), whatever Logf is.
// tailcat reads it as a boolean in a package variable before main runs
// (tailcat.go:1079): a boolean value reaches ConfigFromEnv, which refuses
// any but an empty one, and cyfr-link exits 2 naming the variable; any
// other value ends the process in that start, exit 1 with the value
// quoted by the library, before any address or key exists.
const debugAddrVar = "TS_DEBUG_ADDR"

// Unprinted refuses an environment in which tailcat prints the link's address
// (debugAddrVar).
func Unprinted(getenv func(string) string) error {
	if getenv(debugAddrVar) != "" {
		return errors.New(debugAddrVar + " is set: with it tailcat prints the link's address, pre-shared key and all, so nothing starts")
	}
	return nil
}

// ConfigFromEnv reads the service's configuration from getenv. Every
// value but RelayVar's is required; a refusal names the variable and what it must be,
// never its value.
func ConfigFromEnv(getenv func(string) string) (Config, error) {
	var c Config
	if err := Unprinted(getenv); err != nil {
		return c, err
	}
	private, psk, err := ParseKey(getenv(KeyVar))
	if err != nil {
		return c, err
	}
	if err := c.Key.UnmarshalText([]byte("privkey:" + hex.EncodeToString(private[:]))); err != nil {
		return c, errKeyText
	}
	c.PSK = tailcat.PresharedKey(psk)
	if c.Secret = getenv(SecretVar); !ValidSecret(c.Secret) {
		return Config{}, errors.New(SecretVar + " is not 64 lowercase hexadecimal digits")
	}
	c.Socket = getenv(SocketVar)
	if !filepath.IsAbs(c.Socket) || filepath.Clean(c.Socket) != c.Socket || len(c.Socket) > socketMax {
		return Config{}, fmt.Errorf("%s is not a clean absolute path of at most %d bytes", SocketVar, socketMax)
	}
	port, err := strconv.Atoi(getenv(PortVar))
	if err != nil || port < 1 || port > 65535 || strconv.Itoa(port) != getenv(PortVar) {
		return Config{}, errors.New(PortVar + " is not a port from 1 to 65535")
	}
	c.Port = uint16(port)
	if text := getenv(RelayVar); text != "" {
		relay, ok := ParseRelay(text)
		if !ok {
			return Config{}, errors.New(RelayVar + " is not " + RelayRule)
		}
		c.Own = relay.Region()
	}
	return c, nil
}

// Service is a running link service: a tailcat server that admits the
// keys the endpoint answers yes for and proxies its one tunnel port to the
// endpoint's tunnel listener, naming each request's peer.
type Service struct {
	cfg     Config
	logf    logger.Logf
	clock   clock
	srv     *tailcat.Server
	ln      net.Listener
	http    *http.Server
	region  tailcfg.DERPRegionID
	address tailcat.Addr
	gate    gate
	ctx     context.Context
	cancel  context.CancelFunc
	wg      sync.WaitGroup
	failed  chan error
	nudge   chan struct{}

	mu      sync.Mutex
	ctl     *control // nil while the channel is down
	downGen int      // counts the channel's downs, so a stale grace does nothing
	grace   stopper
	poll    stopper // the next look at the peers
	conns   map[key.NodePublic]map[*peerConn]struct{}
	// most is how many connections the endpoint takes of the service, as it
	// said when the channel last opened, and forwards those that peers'
	// requests have. No peer is admitted before the first. While the channel
	// is down the endpoint may be another that takes fewer: a new one is made
	// for peers only while they have none, so that the channel finds a place.
	most     int
	forwards map[*homeConn]struct{}
	forward  *http.Transport // what peers' requests go over
	// admitted is the keys allow said yes to and nothing dropped since,
	// and the one gate: a connection is served only while its key is
	// here, and a key the tailcat server holds that
	// is not here is disconnected, a parting one once its time is over.
	// tailcat adds a client only after the hook returns,
	// so a drop in between leaves it holding a key the service dropped.
	// Its Status cannot stand in for the set, since the WireGuard engine
	// can enter a peer as the server forgets it.
	admitted map[key.NodePublic]bool
	// parting is the keys dropped within the last partingWithin, whose
	// tunnels are still to be cut.
	parting map[key.NodePublic]bool
	// afterYes, a test's, runs once allow has said yes and before it
	// returns, the window in which a drop finds no client to disconnect.
	afterYes func(key.NodePublic)
}

// What the service logs of how it stands, each as its line begins. Every other
// line, as one of a request that was not answered or of the relays' map, says
// nothing of that.
const (
	saysServing = "serving tunnel port "
	saysOpen    = "the control channel is open"
	saysNotOpen = "the control channel did not open: "
	saysClosed  = "the control channel closed: "
	saysStopped = "the tunnel port stopped: "
	// SaysNotStarted is for a start that failed or was refused.
	SaysNotStarted = "cannot start: "
)

// Down is the last of lines, as the service logged them, that says how it
// stands, where that is that it serves nobody: "" where it serves, and where
// none of them says.
func Down(lines []string) string {
	begins := func(line string, with ...string) bool {
		return slices.ContainsFunc(with, func(says string) bool { return strings.HasPrefix(line, says) })
	}
	for _, line := range slices.Backward(lines) {
		switch {
		case begins(line, saysServing, saysOpen):
			return ""
		case begins(line, saysNotOpen, saysClosed, saysStopped, SaysNotStarted):
			return line
		}
	}
	return ""
}

// tellsNoOwnAddress has the library name no address of an interface here to
// those it lets in, the container's own among them: they are told the one the
// relay sees. It is the library's setting for a whole process, and cyfr-dial's
// is another.
var tellsNoOwnAddress = sync.OnceFunc(func() { envknob.Setenv("TS_DEBUG_OMIT_LOCAL_ADDRS", "true") })

// Start starts the tailcat server on cfg's relay region, serves the
// tunnel port and opens the control channel, which it keeps reopening
// while the service runs. ctx bounds the start alone.
//
// The region is the one cfg.RegionFile keeps; with none kept, cfg.Region
// or the nearest, which is then kept before anything listens, so the
// endpoint is never sent a link whose region a later start could choose
// differently. A region file that does not read is a RegionRefusal, before
// anything else. A kept region the relay map no longer holds, or holds with no
// relay in it, fails every start, as any region set beforehand does: the
// service never chooses another by itself, since that would change the link; it
// serves again once the map has a relay there, or once the file is removed,
// with a new link to give out.
//
// The relay map is the one tailcat.dev gives, which is then kept beside the
// region's file. A start that is given none, or one without a relay, runs by the
// one kept, since its relays serve without tailcat.dev.
//
// With a relay of the operator's own (cfg.Own) the service runs on that, and
// none of this is done.
func Start(ctx context.Context, cfg Config) (*Service, error) {
	tellsNoOwnAddress()
	if cfg.Own != nil {
		cfg.RegionFile = ""
	}
	kept := tailcfg.DERPRegionID(0)
	if cfg.RegionFile != "" {
		var err error
		if kept, err = ReadRegion(cfg.RegionFile); err != nil {
			return nil, err
		}
	}
	// A start that fails on a kept region says so, whatever failed: the
	// region may be the reason, and its file is the one way to another.
	failed := func(err error) error {
		if kept == 0 {
			return err
		}
		return fmt.Errorf("%w (on relay region %d, kept in %s; removing that file chooses a region anew, which is a new link to give every installation)", err, kept, cfg.RegionFile)
	}
	s := &Service{
		cfg:    cfg,
		logf:   cfg.Logf,
		clock:  cmp.Or[clock](cfg.clock, realClock{}),
		failed: make(chan error, 1),
		nudge:  make(chan struct{}, 1),
		conns:  map[key.NodePublic]map[*peerConn]struct{}{},

		forwards: map[*homeConn]struct{}{},

		admitted: map[key.NodePublic]bool{},
		parting:  map[key.NodePublic]bool{},
	}
	if s.logf == nil {
		s.logf = log.Printf
	}
	s.gate.now = s.clock.Now
	s.ctx, s.cancel = context.WithCancel(context.Background())
	ci := tailcat.ConnInfo{RegionID: cmp.Or(kept, cfg.Region, -1)}
	if cfg.Own != nil {
		// A region that is there is taken as it is.
		ci = tailcat.ConnInfo{Region: []*tailcfg.DERPRegion{cfg.Own}}
	}
	relays := cfg.DERPMap
	if relays == nil && cfg.Own == nil {
		var err error
		if relays, err = keptRelayMap(cfg.RegionFile, s.logf).now(ctx, cmp.Or(cfg.mapURL, tailcat.DefaultDERPMapURL)); err != nil {
			s.cancel()
			return nil, failed(fmt.Errorf("choose the relay region: %w", err))
		}
	}
	reg, err := regionOf(ctx, ci, relays)
	if err != nil {
		s.cancel()
		return nil, failed(err)
	}
	s.region = reg.RegionID
	if cfg.RegionFile != "" && kept == 0 {
		if err := writeRegion(cfg.RegionFile, s.region); err != nil {
			s.cancel()
			return nil, fmt.Errorf("keep the relay region in %s: %w", cfg.RegionFile, err)
		}
	}
	s.srv = &tailcat.Server{
		Key:          cfg.Key,
		PresharedKey: cfg.PSK,
		Region:       reg,
		Logf:         logger.Discard,
		AllowClient:  s.allow,
	}
	ln, err := s.srv.Listen(ctx, "tcp", ":"+strconv.Itoa(int(cfg.Port)))
	if err != nil {
		s.cancel()
		s.srv.Close()
		return nil, failed(fmt.Errorf("serve the tunnel port: %w", err))
	}
	s.ln = &peerListener{Listener: ln, s: s}
	s.address = s.srv.TailcatAddr()
	s.http = &http.Server{
		Handler:           s.proxy(),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
		ErrorLog:          log.New(logWriter(s.logf), "", 0),
		ConnContext: func(ctx context.Context, c net.Conn) context.Context {
			if pc, ok := c.(*peerConn); ok {
				return context.WithValue(ctx, peerKey{}, pc.key)
			}
			return ctx
		},
		ConnState: func(c net.Conn, state http.ConnState) {
			if pc, ok := c.(*peerConn); ok {
				pc.idle.Store(state == http.StateNew || state == http.StateIdle)
			}
		},
	}
	s.wg.Add(3)
	go func() {
		defer s.wg.Done()
		if err := s.http.Serve(s.ln); !errors.Is(err, http.ErrServerClosed) {
			s.fail(fmt.Errorf(saysStopped+"%w", err))
		}
	}()
	go func() { defer s.wg.Done(); s.keepControl() }()
	go func() { defer s.wg.Done(); s.reportPeers() }()
	s.logf(saysServing+"%d on relay region %d", cfg.Port, s.region)
	return s, nil
}

// Region is the relay region the service runs on: the one kept, or the
// one this start chose and kept.
func (s *Service) Region() tailcfg.DERPRegionID { return s.region }

// Address is where the tunnel is. It carries the pre-shared key, so it goes
// to the endpoint alone, which writes the server's link of it, and never to a
// log.
func (s *Service) Address() tailcat.Addr { return s.address }

// Failed answers once if the service stops serving its tunnel port by
// itself.
func (s *Service) Failed() <-chan error { return s.failed }

// Close stops the service: the tunnel port and every connection through
// it, the control channel, and the tailcat server.
func (s *Service) Close() error {
	s.cancel()
	s.http.Close()
	s.mu.Lock()
	var open []*peerConn
	for _, set := range s.conns {
		for pc := range set {
			open = append(open, pc)
		}
	}
	if s.grace != nil {
		s.grace.Stop()
	}
	if s.poll != nil {
		s.poll.Stop()
	}
	s.mu.Unlock()
	for _, pc := range open {
		pc.Close()
	}
	s.wg.Wait()
	return s.srv.Close()
}

func (s *Service) fail(err error) {
	select {
	case s.failed <- err:
	default:
	}
}

// allow is the tailcat server's admission hook, asked when a key that is
// not connected announces itself. It is an early filter: the endpoint
// decides each request again.
func (s *Service) allow(k key.NodePublic) bool {
	c := s.channel()
	if c == nil || !s.gate.mayAsk(k) {
		return false
	}
	ctx, cancel := context.WithTimeout(s.ctx, answerWithin)
	defer cancel()
	yes, err := c.ask(ctx, k)
	if err != nil {
		return false
	}
	if !yes {
		s.gate.refuse(k)
		return false
	}
	// A drop for k that arrived while the endpoint was answering wins.
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.gate.refused(k) || s.ctl != c {
		return false
	}
	s.admitted[k] = true
	s.poke()
	if s.afterYes != nil {
		after := s.afterYes
		s.mu.Unlock()
		after(k)
		s.mu.Lock()
	}
	return true
}

// drop is the endpoint's drop: k is refused unasked for RefusalMemory and
// disconnected.
func (s *Service) drop(k key.NodePublic) {
	s.gate.refuse(k)
	s.disconnect(k)
	s.poke()
}

// disconnect ends k here: from its first line nothing more is served to k,
// its connections are closed, and partingWithin later its tunnel is cut. The
// cut is last because tailcat's DisconnectClient resets nothing: a connection
// closed behind it stalls at the peer, whose app then shows this CYFR's last
// page until its own check fails. The cut waits on no close. Until it, tailcat
// still acknowledges k's announcement, as of a client it knows, and a
// connection k opens is closed with nothing read of it.
func (s *Service) disconnect(k key.NodePublic) {
	s.mu.Lock()
	delete(s.admitted, k)
	if !s.parting[k] {
		s.parting[k] = true
		s.clock.AfterFunc(partingWithin, func() { s.cut(k) })
	}
	var open []*peerConn
	for pc := range s.conns[k] {
		pc.dropped.Store(true)
		open = append(open, pc)
	}
	s.mu.Unlock()
	for _, pc := range open {
		go pc.Close()
	}
}

// cut ends k's tunnel, the parting over.
func (s *Service) cut(k key.NodePublic) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.parting, k)
	if s.ctx.Err() == nil && !s.admitted[k] {
		s.forget(k)
	}
}

// forget has the tailcat server forget k whole, under s.mu, so that k is not
// let in meanwhile. DisconnectClient alone leaves k in the WireGuard device,
// with the way there that it had: everything sent to k would take the relay
// from then on, however often k is let in again. The device is asked whether or
// not the server knew k: it enters k a moment after it looked up who that is,
// and a cut can fall between the two. The next sweep finds it then.
func (s *Service) forget(k key.NodePublic) {
	s.srv.DisconnectClient(k)
	engineOf(s.srv).SyncDevicePeer(k)
}

// engineOf is the WireGuard engine of srv, which has started. Tailcat has no
// word for it.
func engineOf(srv *tailcat.Server) wgengine.Engine {
	sys := reflect.ValueOf(srv).Elem().FieldByName("lb").Elem().FieldByName("sys")
	return (*tsd.System)(sys.Addr().UnsafePointer()).Engine.Get()
}

// dropAll drops every peer once the channel has been down for DownGrace,
// unless it opened again meanwhile.
func (s *Service) dropAll(gen int) {
	s.mu.Lock()
	stale := s.ctl != nil || s.downGen != gen
	s.mu.Unlock()
	if stale {
		return
	}
	peers := s.peers()
	for _, k := range peers {
		s.disconnect(k)
	}
	s.logf("the control channel has been down for %v: dropped %d peers", DownGrace, len(peers))
	s.poke()
}

func (s *Service) channel() *control {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.ctl
}

// keepControl opens the control channel and opens it again a second
// after it closes, until the service stops.
func (s *Service) keepControl() {
	wait := time.Second
	quiet := false
	for s.ctx.Err() == nil {
		c, err := s.openControl()
		if err != nil {
			if !quiet {
				s.logf(saysNotOpen+"%v", err)
				quiet = true
			}
			select {
			case <-s.ctx.Done():
				return
			case <-time.After(wait):
			}
			wait = min(wait*2, redialMax)
			continue
		}
		wait, quiet = time.Second, false
		s.mu.Lock()
		s.ctl, s.most = c, c.most
		if s.grace != nil {
			s.grace.Stop()
			s.grace = nil
		}
		s.mu.Unlock()
		s.fits()
		s.logf(saysOpen)
		s.poke()
		err = c.run(s.ctx)
		s.mu.Lock()
		s.ctl = nil
		s.downGen++
		gen := s.downGen
		if s.ctx.Err() == nil {
			s.grace = s.clock.AfterFunc(DownGrace, func() { s.dropAll(gen) })
		}
		s.mu.Unlock()
		if s.ctx.Err() == nil {
			s.logf(saysClosed+"%v", err)
		}
		select {
		case <-s.ctx.Done():
			return
		case <-time.After(time.Second):
		}
	}
}

// openControl opens the control channel to the endpoint and says first where
// the tunnel is.
func (s *Service) openControl() (*control, error) {
	ctx, cancel := context.WithTimeout(s.ctx, writeWithin)
	defer cancel()
	ws, resp, err := websocket.Dial(ctx, "ws://"+ControlHost+ControlPath, &websocket.DialOptions{
		HTTPClient:   &http.Client{Transport: socketTransport(s.dialHome)},
		HTTPHeader:   http.Header{SecretHeader: {s.cfg.Secret}},
		Subprotocols: []string{ControlProtocol},
	})
	if err != nil {
		if resp != nil {
			return nil, fmt.Errorf("the endpoint answered %d", resp.StatusCode)
		}
		return nil, errors.New("the endpoint's tunnel listener cannot be reached")
	}
	if ws.Subprotocol() != ControlProtocol {
		ws.CloseNow()
		return nil, errors.New("the endpoint does not speak " + ControlProtocol)
	}
	most, err := strconv.Atoi(resp.Header.Get(ConnectionsHeader))
	if err != nil || most < 1 || most > connsMax || strconv.Itoa(most) != resp.Header.Get(ConnectionsHeader) {
		ws.CloseNow()
		return nil, errors.New("the endpoint does not say how many connections it takes")
	}
	c := &control{s: s, ws: ws, most: most, waiting: map[key.NodePublic]chan bool{}, done: make(chan struct{})}
	if err := c.send(ctx, linkMessage{Type: "link", Port: int(s.cfg.Port), Address: string(s.address)}); err != nil {
		ws.CloseNow()
		return nil, errors.New("the tunnel's address could not be sent")
	}
	return c, nil
}

// reportPeers looks at the peers every peersPoll and when nudged: it
// sweeps the tailcat server's clients and sends the peers when they
// change and every PeersEvery, on each channel that opens.
func (s *Service) reportPeers() {
	tick := make(chan struct{}, 1)
	var schedule func()
	schedule = func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.ctx.Err() == nil {
			s.poll = s.clock.AfterFunc(peersPoll, func() {
				select {
				case tick <- struct{}{}:
				default:
				}
				schedule()
			})
		}
	}
	schedule()
	var sentTo *control
	var sent peersMessage
	var at time.Time
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-tick:
		case <-s.nudge:
		}
		s.sweep()
		c := s.channel()
		if c == nil {
			continue
		}
		now := s.peersMessage()
		if c == sentTo && slices.Equal(now.Keys, sent.Keys) && slices.Equal(now.Paths, sent.Paths) && s.clock.Now().Sub(at) < PeersEvery {
			continue
		}
		ctx, cancel := context.WithTimeout(s.ctx, writeWithin)
		err := c.send(ctx, now)
		cancel()
		if err != nil {
			c.close()
			continue
		}
		sentTo, sent, at = c, now, s.clock.Now()
	}
}

// sweep disconnects every key the tailcat server reports that the
// service does not hold admitted and is not parting: a client tailcat
// added after a drop that came between the hook's yes and the add.
func (s *Service) sweep() {
	status := s.srv.Status().Peer
	s.mu.Lock()
	defer s.mu.Unlock()
	for k := range status {
		if !s.admitted[k] && !s.parting[k] {
			s.forget(k)
		}
	}
}

func (s *Service) poke() {
	select {
	case s.nudge <- struct{}{}:
	default:
	}
}

// peers is the keys the tailcat server holds as connected clients.
func (s *Service) peers() []key.NodePublic {
	s.mu.Lock()
	defer s.mu.Unlock()
	var ks []key.NodePublic
	for k := range s.admitted {
		ks = append(ks, k)
	}
	return ks
}

// heardWithin is how long after its last handshake a peer counts as
// connected: an app that runs speaks more often than that, and WireGuard
// shakes hands again within two minutes of a tunnel in use and drops its
// keys after three.
const heardWithin = 3 * time.Minute

// pathOf is the path of the peer whose state in the WireGuard engine is ps,
// nil for none, at now: direct while the engine has a direct address for it,
// else the relay, and Away once it was not heard from within heardWithin.
func pathOf(ps *ipnstate.PeerStatus, now time.Time) string {
	switch {
	case ps == nil || now.Sub(ps.LastHandshake) > heardWithin:
		return Away
	case ps.CurAddr != "":
		return Direct
	}
	return Relay
}

// peersMessage is the peers, each with its path (pathOf). One that is away is
// named too, since it stays admitted and the endpoint may still drop it.
func (s *Service) peersMessage() peersMessage {
	m := peersMessage{Type: "peers", Keys: []string{}, Paths: []string{}}
	status := s.srv.Status().Peer
	paths := map[string]string{}
	for _, k := range s.peers() {
		paths[hexKey(k)] = pathOf(status[k], time.Now())
	}
	for k := range paths {
		m.Keys = append(m.Keys, k)
	}
	slices.Sort(m.Keys)
	for _, k := range m.Keys {
		m.Paths = append(m.Paths, paths[k])
	}
	return m
}

// dialHome dials the endpoint's tunnel listener.
func (s *Service) dialHome(ctx context.Context) (*net.UnixConn, error) {
	var d net.Dialer
	c, err := d.DialContext(ctx, "unix", s.cfg.Socket)
	if err != nil {
		return nil, err
	}
	return c.(*net.UnixConn), nil
}

// errHomeFull is that peers' requests have every connection to the endpoint
// they may.
var errHomeFull = errors.New("peers have every connection to the endpoint they may")

// dialForPeer is dialHome for a peer's request: one of those peers share until
// it is closed, and refused at once while there is none.
func (s *Service) dialForPeer(ctx context.Context) (*homeConn, error) {
	hc := &homeConn{s: s}
	s.mu.Lock()
	all, _ := shares(s.most)
	if s.ctl == nil {
		all = min(all, 1)
	}
	full := len(s.forwards) >= all
	if !full {
		s.forwards[hc] = struct{}{}
	}
	s.mu.Unlock()
	if full {
		return nil, errHomeFull
	}
	c, err := s.dialHome(ctx)
	if err != nil {
		hc.leave()
		return nil, err
	}
	s.mu.Lock()
	hc.UnixConn = c
	all, _ = shares(s.most)
	over := len(s.forwards) > all
	s.mu.Unlock()
	if over {
		// The endpoint said a smaller number while this was dialed.
		hc.Close()
		return nil, errHomeFull
	}
	return hc, nil
}

// homeConn is a connection of peers' requests to the endpoint.
type homeConn struct {
	*net.UnixConn
	s     *Service
	ended bool // whether it was closed here; s.mu's
}

func (c *homeConn) leave() {
	c.s.mu.Lock()
	delete(c.s.forwards, c)
	c.s.mu.Unlock()
}

// Close ends the connection. The endpoint counts it until it has ended its own
// side, and so it is one of those that peers share until then: another in its
// place could be past what the endpoint takes.
func (c *homeConn) Close() error {
	c.s.mu.Lock()
	was := c.ended
	c.ended = true
	c.s.mu.Unlock()
	if was {
		return nil
	}
	err := c.UnixConn.CloseWrite()
	go func() {
		defer c.leave()
		defer c.UnixConn.Close()
		defer context.AfterFunc(c.s.ctx, func() { c.UnixConn.Close() })()
		c.UnixConn.SetReadDeadline(time.Now().Add(leavesWithin))
		io.Copy(io.Discard, c.UnixConn)
	}()
	return err
}

// fits holds what is open to the shares of what the endpoint takes now: each
// peer has no more than its own, and all of them no more than theirs. What is
// over is closed, what carries no request first.
func (s *Service) fits() {
	s.mu.Lock()
	all, each := shares(s.most)
	var over []io.Closer
	for _, held := range s.conns {
		var idle, busy []io.Closer
		for pc := range held {
			if pc.idle.Load() {
				idle = append(idle, pc)
			} else {
				busy = append(busy, pc)
			}
		}
		over = append(over, append(idle, busy...)[:max(0, len(held)-each)]...)
	}
	s.mu.Unlock()
	for _, c := range over {
		c.Close()
	}
	s.forward.CloseIdleConnections()
	s.mu.Lock()
	over = nil
	stay := 0
	for hc := range s.forwards {
		if !hc.ended {
			stay++
		}
	}
	for hc := range s.forwards {
		// One that is still being dialed is looked at once it is open.
		if stay > all && !hc.ended && hc.UnixConn != nil {
			over = append(over, hc)
			stay--
		}
	}
	s.mu.Unlock()
	for _, c := range over {
		c.Close()
	}
}

// socketTransport sends every request over what dial dials, whatever the
// request's host.
func socketTransport[C net.Conn](dial func(context.Context) (C, error)) *http.Transport {
	return &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			c, err := dial(ctx)
			if err != nil {
				return nil, err
			}
			return c, nil
		},
		MaxIdleConnsPerHost: 64,
		IdleConnTimeout:     90 * time.Second,
	}
}

type peerKey struct{}

// proxy forwards a peer's request, upgrades included, to the endpoint's
// tunnel listener with the Host it was sent and exactly one PeerHeader,
// the peer's; a request whose path is under /link/ is not forwarded, and one
// that finds no connection to the endpoint free is answered 503.
func (s *Service) proxy() http.Handler {
	upstream := &url.URL{Scheme: "http", Host: "link"}
	s.forward = socketTransport(s.dialForPeer)
	rp := &httputil.ReverseProxy{
		Transport: s.forward,
		ErrorLog:  log.New(logWriter(s.logf), "", 0),
		ErrorHandler: func(w http.ResponseWriter, _ *http.Request, err error) {
			if errors.Is(err, errHomeFull) {
				http.Error(w, "Service Unavailable", http.StatusServiceUnavailable)
				return
			}
			s.logf("a peer's request was not answered: %v", err)
			w.WriteHeader(http.StatusBadGateway)
		},
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(upstream)
			r.Out.Host = r.In.Host
			for name := range r.Out.Header {
				if strings.EqualFold(name, PeerHeader) {
					delete(r.Out.Header, name)
				}
			}
			k := r.In.Context().Value(peerKey{}).(key.NodePublic)
			r.Out.Header[PeerHeader] = []string{hexKey(k)}
		},
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, ok := r.Context().Value(peerKey{}).(key.NodePublic); !ok || refusedTarget(r.URL) {
			http.Error(w, "Forbidden", http.StatusForbidden)
			return
		}
		rp.ServeHTTP(w, r)
	})
}

// refusedTarget reports whether a peer's request target is not
// forwarded: an opaque one, one under /link/, or one holding a dot
// segment. The path is read both as it is forwarded, split on / with
// each segment percent-decoded once, as Plug reads it, and as Go decodes
// it whole; under /link/ means a first non-empty segment of link in
// either. A dot segment, . or .., refuses whatever follows it: no honest
// client sends one, and so no router's resolving of them counts.
func refusedTarget(u *url.URL) bool {
	if u.Opaque != "" {
		return true
	}
	var forwarded []string
	for _, seg := range strings.Split(u.EscapedPath(), "/") {
		decoded, err := url.PathUnescape(seg)
		if err != nil {
			return true
		}
		forwarded = append(forwarded, decoded)
	}
	return linkOrDots(forwarded) || linkOrDots(strings.Split(u.Path, "/"))
}

func linkOrDots(segs []string) bool {
	first := ""
	for _, seg := range segs {
		if seg == "." || seg == ".." {
			return true
		}
		if first == "" {
			first = seg
		}
	}
	return first == "link"
}

// peerListener is the tunnel port's listener: it accepts only connections
// whose peer is admitted and has fewer than its share, and tracks each by its
// peer, in the same critical section, so a drop closes every connection it let
// through.
type peerListener struct {
	net.Listener
	s *Service
}

func (l *peerListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		k, ok := l.s.srv.PeerKey(c.RemoteAddr())
		if !ok {
			c.Close()
			continue
		}
		l.s.mu.Lock()
		if !l.s.admitted[k] {
			if !l.s.parting[k] {
				l.s.forget(k)
			}
			l.s.mu.Unlock()
			c.Close()
			continue
		}
		if _, each := shares(l.s.most); len(l.s.conns[k]) >= each {
			l.s.mu.Unlock()
			c.Close()
			continue
		}
		pc := &peerConn{Conn: c, key: k, s: l.s}
		if l.s.conns[k] == nil {
			l.s.conns[k] = map[*peerConn]struct{}{}
		}
		l.s.conns[k][pc] = struct{}{}
		l.s.mu.Unlock()
		return pc, nil
	}
}

// peerConn is one connection of an admitted peer. Once its key is dropped it
// carries nothing more either way, its close done or not.
type peerConn struct {
	net.Conn
	key     key.NodePublic
	s       *Service
	once    sync.Once
	dropped atomic.Bool
	idle    atomic.Bool // whether it carries no request
}

func (c *peerConn) Read(b []byte) (int, error) {
	n, err := c.Conn.Read(b)
	if c.dropped.Load() {
		return 0, net.ErrClosed
	}
	return n, err
}

func (c *peerConn) Write(b []byte) (int, error) {
	if c.dropped.Load() {
		return 0, net.ErrClosed
	}
	return c.Conn.Write(b)
}

func (c *peerConn) Close() error {
	c.once.Do(func() {
		c.s.mu.Lock()
		delete(c.s.conns[c.key], c)
		if len(c.s.conns[c.key]) == 0 {
			delete(c.s.conns, c.key)
		}
		c.s.mu.Unlock()
	})
	return c.Conn.Close()
}

// control is one open control channel.
type control struct {
	s       *Service
	ws      *websocket.Conn
	most    int // how many connections the endpoint takes of the service
	mu      sync.Mutex
	waiting map[key.NodePublic]chan bool
	done    chan struct{}
	once    sync.Once
}

// run reads the endpoint's messages and pings it every PeersEvery until
// the channel closes or ctx ends; a read ends at either, since closing
// the channel or ending ctx closes the connection.
func (c *control) run(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	defer c.close()
	go func() {
		tick := time.NewTicker(PeersEvery)
		defer tick.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-c.done:
				return
			case <-tick.C:
				pctx, pcancel := context.WithTimeout(ctx, writeWithin)
				err := c.ws.Ping(pctx)
				pcancel()
				if err != nil {
					c.close()
					return
				}
			}
		}
	}()
	for {
		typ, b, err := c.ws.Read(ctx)
		if err != nil {
			return errors.New("the endpoint closed it or stopped answering")
		}
		if typ != websocket.MessageText {
			return errMessage
		}
		m, k, err := readEndpointMessage(b)
		if err != nil {
			return err
		}
		switch m.Type {
		case "answer":
			c.mu.Lock()
			ch := c.waiting[k]
			delete(c.waiting, k)
			c.mu.Unlock()
			if ch != nil {
				ch <- *m.Admit
			}
		case "drop":
			c.s.drop(k)
		}
	}
}

// ask sends admit for k and waits for the endpoint's answer. Only one ask
// for a key is open at a time; tailcat asks about a key once at a time.
func (c *control) ask(ctx context.Context, k key.NodePublic) (bool, error) {
	ch := make(chan bool, 1)
	c.mu.Lock()
	if _, busy := c.waiting[k]; busy {
		c.mu.Unlock()
		return false, errors.New("already asking")
	}
	c.waiting[k] = ch
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		if c.waiting[k] == ch {
			delete(c.waiting, k)
		}
		c.mu.Unlock()
	}()
	if err := c.send(ctx, admitMessage{Type: "admit", Key: hexKey(k)}); err != nil {
		c.close()
		return false, err
	}
	select {
	case yes := <-ch:
		return yes, nil
	case <-ctx.Done():
		return false, ctx.Err()
	case <-c.done:
		return false, errors.New("the control channel closed")
	}
}

func (c *control) send(ctx context.Context, m any) error {
	b, err := json.Marshal(m)
	if err != nil {
		return err
	}
	return c.ws.Write(ctx, websocket.MessageText, b)
}

func (c *control) close() {
	c.once.Do(func() {
		close(c.done)
		c.ws.CloseNow()
	})
}

// gate holds the refusals the service remembers and the asks of the last
// second.
type gate struct {
	now     func() time.Time
	mu      sync.Mutex
	refusal map[key.NodePublic]time.Time // until when each key is refused unasked
	asks    [AsksPerSecond]time.Time     // the last asks, oldest at next
	next    int
}

// mayAsk reports whether k may be asked about now, and counts the ask if
// so: not while a refusal of k is remembered, and not while
// AsksPerSecond asks have been made in the last second.
func (g *gate) mayAsk(k key.NodePublic) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	now := g.now()
	if g.refusedLocked(k, now) {
		return false
	}
	if oldest := g.asks[g.next]; !oldest.IsZero() && now.Sub(oldest) < time.Second {
		return false
	}
	g.asks[g.next] = now
	g.next = (g.next + 1) % AsksPerSecond
	return true
}

func (g *gate) refuse(k key.NodePublic) {
	g.mu.Lock()
	defer g.mu.Unlock()
	now := g.now()
	for k, until := range g.refusal {
		if !now.Before(until) {
			delete(g.refusal, k)
		}
	}
	if g.refusal == nil {
		g.refusal = map[key.NodePublic]time.Time{}
	}
	g.refusal[k] = now.Add(RefusalMemory)
}

func (g *gate) refused(k key.NodePublic) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.refusedLocked(k, g.now())
}

func (g *gate) refusedLocked(k key.NodePublic, now time.Time) bool {
	until, ok := g.refusal[k]
	return ok && now.Before(until)
}

// clock is the time the service's admission bounds, its grace and its
// looks at the peers run on.
type clock interface {
	Now() time.Time
	AfterFunc(time.Duration, func()) stopper
}

type stopper interface{ Stop() bool }

type realClock struct{}

func (realClock) Now() time.Time { return time.Now() }

func (realClock) AfterFunc(d time.Duration, f func()) stopper { return time.AfterFunc(d, f) }

// logWriter carries the HTTP server's and the proxy's own lines to logf.
type logWriter logger.Logf

func (w logWriter) Write(p []byte) (int, error) {
	w("%s", strings.TrimSuffix(string(p), "\n"))
	return len(p), nil
}
