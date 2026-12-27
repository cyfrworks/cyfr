// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/tailscale/tailcat"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
)

// control is where a hold takes its steps, inside its own container.
const control = "127.0.0.1:7000"

// peerHeader is the header the link service sets on every request it
// carries, the peer's tunnel key (apps/codex/internal/link).
const peerHeader = "X-Cyfr-Link-Peer"

// readyPath answers 200 to any caller the endpoint serves, and is outside
// the setup surface a provisional peer is served.
const readyPath = "/api/health/ready"

// holder is the installations of the CYFR application the proof
// connects through the server's link: each a tailcat client of the
// link's address under a key of its own, with what it holds open between
// steps. Its steps run one at a time, each answering its lines.
type holder struct {
	addr     tailcat.Addr
	port     uint16
	host     string // the Host a request names: the server's private address
	livePath string // the WebSocket path opened by liveSocket

	mu      sync.Mutex
	peers   map[string]*peer
	refusal answer // the tunnel listener's refusal, as the provisional step read it
	proxyLn net.Listener
}

type peer struct {
	key    key.NodePrivate
	client *tailcat.Client
	ws     *websocket.Conn
	ended  chan struct{} // closed once the live socket's reads end
	open   net.Conn
	openR  *bufio.Reader
}

// answer is an HTTP answer's status and body.
type answer struct {
	status int
	body   string
}

func (a answer) String() string { return fmt.Sprintf("%d %q", a.status, a.body) }

func (a answer) served() bool { return a.status >= 200 && a.status < 400 }

// hold reads the link from FILE, serves its steps on control and prints
// "holding" once it does.
func hold(args []string) error {
	fs := flag.NewFlagSet("hold", flag.ContinueOnError)
	file := fs.String("link", "", "the file holding the server's link")
	host := fs.String("host", "", "the Host every request names")
	livePath := fs.String("live-path", "/live/websocket?vsn=2.0.0", "the WebSocket path opened by liveSocket")
	if err := fs.Parse(args); err != nil {
		return err
	}
	text, err := os.ReadFile(*file)
	if err != nil {
		return err
	}
	addr, port, err := parseLink(string(text))
	if err != nil {
		return err
	}
	if *host == "" {
		return errors.New("usage: link-proof hold --link FILE --host HOST [--live-path PATH]")
	}
	h := &holder{addr: addr, port: port, host: *host, livePath: *livePath, peers: map[string]*peer{}}
	mux := http.NewServeMux()
	h.step(mux, "/relay", h.relayStep)
	h.step(mux, "/key", h.keyStep)
	h.step(mux, "/provisional", h.provisionalStep)
	h.step(mux, "/open", h.openStep)
	h.step(mux, "/ended", h.endedStep)
	h.step(mux, "/unlisted", h.unlistedStep)
	h.step(mux, "/listed", h.listedStep)
	h.step(mux, "/removed", h.removedStep)
	h.step(mux, "/proxy", h.proxyStep)
	h.step(mux, "/unproxy", h.unproxyStep)
	ln, err := net.Listen("tcp", control)
	if err != nil {
		return err
	}
	fmt.Println("holding")
	return (&http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second}).Serve(ln)
}

// parseLink reads the link the endpoint keeps, with no role: the port its
// private address carries and its self-contained tailcat address
// (apps/codex/internal/link's grammar, tests/fixtures/link.json).
func parseLink(text string) (tailcat.Addr, uint16, error) {
	rest, ok := strings.CutPrefix(strings.TrimSpace(text), "cyfr://link/1/")
	if !ok {
		return "", 0, errors.New("the link does not begin cyfr://link/1/")
	}
	parts := strings.Split(rest, "/")
	if len(parts) != 2 {
		return "", 0, errors.New("the link is not a port and an address alone")
	}
	port, err := strconv.ParseUint(parts[0], 10, 16)
	if err != nil || port == 0 {
		return "", 0, errors.New("the link's port is not a port")
	}
	addr := tailcat.Addr(parts[1])
	if _, err := tailcat.ParseAddr(addr); err != nil {
		return "", 0, fmt.Errorf("the link's address does not read: %v", err)
	}
	return addr, uint16(port), nil
}

// ask runs one step of the hold in this container and prints its lines.
func ask(args []string) error {
	if len(args) < 1 {
		usage()
	}
	q := url.Values{}
	for _, kv := range args[1:] {
		k, v, ok := strings.Cut(kv, "=")
		if !ok {
			usage()
		}
		q.Set(k, v)
	}
	resp, err := (&http.Client{Timeout: 5 * time.Minute}).Get("http://" + control + "/" + args[0] + "?" + q.Encode())
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if _, err := io.Copy(os.Stdout, resp.Body); err != nil {
		return err
	}
	if resp.StatusCode != http.StatusOK {
		os.Exit(1)
	}
	return nil
}

type sayer func(format string, args ...any)

// step serves one step at path: its lines, and FAIL with why when it
// fails, answered 500.
func (h *holder) step(mux *http.ServeMux, path string, run func(url.Values, sayer) error) {
	mux.HandleFunc(path, func(w http.ResponseWriter, r *http.Request) {
		h.mu.Lock()
		defer h.mu.Unlock()
		var lines []string
		err := run(r.URL.Query(), func(format string, args ...any) {
			lines = append(lines, fmt.Sprintf(format, args...))
		})
		if err != nil {
			lines = append(lines, "FAIL: "+err.Error())
			w.WriteHeader(http.StatusInternalServerError)
		}
		io.WriteString(w, strings.Join(lines, "\n")+"\n")
	})
}

func (h *holder) named(q url.Values) (string, *peer, error) {
	name := q.Get("name")
	p, ok := h.peers[name]
	if !ok {
		return name, nil, fmt.Errorf("no installation %q", name)
	}
	return name, p, nil
}

// relayStep: the one relay the link's address names, as host= and port=
// words. The address keeps a region's nodes and drops its number, which a
// decoded address reads as its place in the list, so no region's number
// is said.
func (h *holder) relayStep(_ url.Values, say sayer) error {
	ci, err := tailcat.ParseAddr(h.addr)
	if err != nil {
		return err
	}
	if len(ci.Region) != 1 || len(ci.Region[0].Nodes) != 1 {
		return fmt.Errorf("the link's address names %d relay regions, not one region of one relay", len(ci.Region))
	}
	n := ci.Region[0].Nodes[0]
	say("host=%s port=%d", n.HostName, n.DERPPort)
	return nil
}

// keyStep: a new installation NAME under a key of its own, its public key
// printed in hex.
func (h *holder) keyStep(q url.Values, say sayer) error {
	name := q.Get("name")
	if name == "" || h.peers[name] != nil {
		return fmt.Errorf("the installation %q is not new", name)
	}
	k := key.NewNode()
	h.peers[name] = &peer{key: k, client: h.client(k)}
	raw := k.Public().Raw32()
	say("%s", hex.EncodeToString(raw[:]))
	return nil
}

func (h *holder) client(k key.NodePrivate) *tailcat.Client {
	return &tailcat.Client{Server: h.addr, Key: k, Logf: logger.Discard}
}

// provisionalStep, while no person is set up: NAME's ping is answered,
// /setup is served, the ready path and a path that does not exist both
// answer the one refusal, 403, and NAME's live socket opens and answers a
// ping. The refusal is kept for the steps after setup.
func (h *holder) provisionalStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if err := admitted(p.client, time.Minute); err != nil {
		return fmt.Errorf("%s was not let through: %v", name, err)
	}
	say("%s is let through: its ping is answered", name)
	setup, err := h.get(p.client, "/setup", 20*time.Second)
	if err != nil {
		return fmt.Errorf("%s's GET /setup was not answered: %v", name, err)
	}
	if !setup.served() {
		return fmt.Errorf("%s's GET /setup answered %v, not the setup page", name, setup)
	}
	say("%s: GET /setup answered %d", name, setup.status)
	var nonce [6]byte
	rand.Read(nonce[:])
	absent := "/link-proof-absent-" + hex.EncodeToString(nonce[:])
	var refusals []answer
	for _, path := range []string{readyPath, absent} {
		a, err := h.get(p.client, path, 20*time.Second)
		if err != nil {
			return fmt.Errorf("%s's GET %s was not answered: %v", name, path, err)
		}
		if a.status != http.StatusForbidden {
			return fmt.Errorf("%s's GET %s answered %v, not 403", name, path, a)
		}
		refusals = append(refusals, a)
	}
	if refusals[0] != refusals[1] {
		return fmt.Errorf("the refusals differ, so they show a route: %s answered %v and %s %v", readyPath, refusals[0], absent, refusals[1])
	}
	h.refusal = refusals[0]
	say("%s: GET %s, which exists, and GET %s, which does not, answered the same 403", name, readyPath, absent)
	if err := h.liveSocket(p, nil); err != nil {
		return fmt.Errorf("%s's live socket: %v", name, err)
	}
	say("%s's live socket is open and answers a ping", name)
	return nil
}

// openStep: NAME's live socket still answers a ping.
func (h *holder) openStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if p.ws == nil {
		return fmt.Errorf("%s holds no live socket", name)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := p.ws.Ping(ctx); err != nil {
		return fmt.Errorf("%s's live socket answers no ping: %v", name, err)
	}
	say("%s's live socket still answers a ping", name)
	return nil
}

// endedStep, once the first person is set up: NAME's live socket ends
// within 20 seconds, closed or no longer answering a ping, and its next
// request is not served: the tunnel listener's refusal, or no answer
// once the link service has dropped it.
func (h *holder) endedStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if p.ws == nil {
		return fmt.Errorf("%s holds no live socket", name)
	}
	how, err := ends(p, 20*time.Second)
	if err != nil {
		return fmt.Errorf("%s's live socket: %v", name, err)
	}
	say("%s's live socket ended: %s", name, how)
	next, err := h.get(p.client, "/setup", 10*time.Second)
	switch {
	case err != nil:
		say("%s's next request, GET /setup, is not carried: %v", name, err)
	case next == h.refusal:
		say("%s's next request, GET /setup, answered the tunnel listener's 403", name)
	default:
		return fmt.Errorf("%s's next request, GET /setup, answered %v", name, next)
	}
	return nil
}

// unlistedStep: NAME's ping goes unanswered for ten seconds.
func (h *holder) unlistedStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if err := unanswered(p.client, 10*time.Second); err != nil {
		return fmt.Errorf("%s: %v", name, err)
	}
	say("%s gets no connection: its ping is unanswered for 10 s", name)
	return nil
}

// listedStep, once NAME is on the device list: NAME's ping is answered,
// and on one connection the ready path answers 200 to a request that
// sends peer headers of its own (another key's, several, and one its
// Connection header names), and a socket's upgrade carrying them is
// served. The endpoint answers 400 to no peer header or two and 403 to a
// key that does not stand, so each 200 is exactly one header, a standing
// key's. The connection is kept open for the removal.
func (h *holder) listedStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	other := q.Get("forged")
	if err := admitted(p.client, time.Minute); err != nil {
		return fmt.Errorf("%s was not let through: %v", name, err)
	}
	say("%s is let through: its ping is answered", name)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	conn, err := p.client.DialTCPPort(ctx, h.port)
	if err != nil {
		return fmt.Errorf("%s opened no connection: %v", name, err)
	}
	p.open, p.openR = conn, bufio.NewReader(conn)
	for _, forged := range []struct{ what, headers string }{
		{"no peer header", ""},
		{"another key's peer header", peerHeader + ": " + other + "\r\n"},
		{"three peer headers", peerHeader + ": " + other + "\r\nx-cyfr-link-peer: forged\r\nX-CYFR-LINK-PEER: forged\r\n"},
		{"a peer header its Connection header names", peerHeader + ": forged\r\nConnection: " + peerHeader + "\r\n"},
	} {
		a, err := roundTrip(p.open, p.openR, h.host, readyPath, forged.headers, 20*time.Second)
		if err != nil {
			return fmt.Errorf("%s's GET %s with %s was not answered: %v", name, readyPath, forged.what, err)
		}
		if a.status != http.StatusOK {
			return fmt.Errorf("%s's GET %s with %s answered %v", name, readyPath, forged.what, a)
		}
		say("%s: GET %s with %s answered 200", name, readyPath, forged.what)
	}
	if err := h.liveSocket(p, http.Header{peerHeader: {"forged", other}}); err != nil {
		return fmt.Errorf("%s's live socket with two peer headers of its own: %v", name, err)
	}
	p.ws.CloseNow()
	p.ws = nil
	say("%s: a live socket's upgrade with two peer headers of its own is served", name)
	return nil
}

// removedStep, once NAME is removed: the connection it held open closes,
// never stalls, which would leave its app showing a dead page (a request on
// it the endpoint refuses while the link service still carries it is asked
// again); a new connection carries nothing and, once the link has cut the
// tunnel, a second after the drop, is refused; and from then on a new
// client under its key gets no answer for ten seconds.
func (h *holder) removedStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if p.open == nil {
		return fmt.Errorf("%s holds no open connection", name)
	}
	deadline := time.Now().Add(15 * time.Second)
	for {
		a, err := roundTrip(p.open, p.openR, h.host, readyPath, "", 5*time.Second)
		if stalled(err) {
			return fmt.Errorf("%s's open connection %s: its app is told nothing", name, broken(err))
		}
		if err != nil {
			say("%s's open connection %s", name, broken(err))
			break
		}
		if a.served() {
			return fmt.Errorf("%s's open connection was served after the removal: %v", name, a)
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("the link still carries %s's open connection 15 s after the removal: the endpoint answers %v", name, a)
		}
		time.Sleep(time.Second)
	}
	for deadline = time.Now().Add(5 * time.Second); ; time.Sleep(250 * time.Millisecond) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		conn, err := p.client.DialTCPPort(ctx, h.port)
		cancel()
		if err != nil {
			say("%s's new connection is refused: %v", name, err)
			break
		}
		a, err := roundTrip(conn, bufio.NewReader(conn), h.host, readyPath, "", 5*time.Second)
		conn.Close()
		if err == nil {
			return fmt.Errorf("the link carried a new connection of %s's after the removal: the endpoint answered %v", name, a)
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("the link still opens a new connection of %s's 5 s after its open one closed", name)
		}
	}
	again := h.client(p.key)
	defer again.Close()
	if err := unanswered(again, 10*time.Second); err != nil {
		return fmt.Errorf("a new client under %s's key: %v", name, err)
	}
	say("a new client under %s's key gets no connection: its ping is unanswered for 10 s", name)
	return nil
}

// proxyStep opens a TCP forwarder on :7001 carrying connections through NAME's
// tailcat client to the server's port, so a host helper can complete a real
// device handshake through that peer's tunnel.
func (h *holder) proxyStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if h.proxyLn != nil {
		h.proxyLn.Close()
		h.proxyLn = nil
	}
	ln, err := net.Listen("tcp", "0.0.0.0:7001")
	if err != nil {
		return err
	}
	h.proxyLn = ln
	go func() {
		for {
			in, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				if err := admitted(p.client, 30*time.Second); err != nil {
					return
				}
				ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
				out, err := p.client.DialTCPPort(ctx, h.port)
				cancel()
				if err != nil {
					return
				}
				defer out.Close()
				done := make(chan struct{}, 2)
				go func() { io.Copy(out, c); done <- struct{}{} }()
				go func() { io.Copy(c, out); done <- struct{}{} }()
				<-done
			}(in)
		}
	}()
	say("%s proxy listening on :7001", name)
	return nil
}

func (h *holder) unproxyStep(_ url.Values, say sayer) error {
	if h.proxyLn != nil {
		h.proxyLn.Close()
		h.proxyLn = nil
	}
	say("proxy closed")
	return nil
}

// liveSocket opens p's live socket through the tunnel with header added to the
// upgrade, and pings it.
func (h *holder) liveSocket(p *peer, header http.Header) error {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, "ws://"+h.host+h.livePath, &websocket.DialOptions{
		HTTPClient: h.httpVia(p.client, 0),
		HTTPHeader: header,
	})
	if err != nil {
		return err
	}
	ended := make(chan struct{})
	go func() {
		defer close(ended)
		for {
			if _, _, err := ws.Read(context.Background()); err != nil {
				return
			}
		}
	}()
	if err := ws.Ping(ctx); err != nil {
		ws.CloseNow()
		return fmt.Errorf("it answers no ping: %v", err)
	}
	p.ws, p.ended = ws, ended
	return nil
}

// ends waits up to within for p's live socket to end: "closed" once its
// reads end, "answers no ping" once a ping goes unanswered for three
// seconds.
func ends(p *peer, within time.Duration) (string, error) {
	deadline := time.Now().Add(within)
	for time.Now().Before(deadline) {
		select {
		case <-p.ended:
			return "closed", nil
		default:
		}
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		err := p.ws.Ping(ctx)
		cancel()
		select {
		case <-p.ended:
			return "closed", nil
		default:
		}
		if err != nil {
			return "it answers no ping", nil
		}
		time.Sleep(500 * time.Millisecond)
	}
	return "", fmt.Errorf("it still answers a ping %v later", within)
}

// httpVia is a client whose every connection is a new one through c's
// tunnel to the link's port; it follows no redirect.
func (h *holder) httpVia(c *tailcat.Client, within time.Duration) *http.Client {
	return &http.Client{
		Timeout: within,
		Transport: &http.Transport{
			DisableKeepAlives: true,
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return c.DialTCPPort(ctx, h.port)
			},
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func (h *holder) get(c *tailcat.Client, path string, within time.Duration) (answer, error) {
	resp, err := h.httpVia(c, within).Get("http://" + h.host + path)
	if err != nil {
		return answer{}, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	return answer{resp.StatusCode, string(b)}, err
}

// roundTrip sends GET path with the extra header lines on conn and reads
// its answer, all within the bound.
func roundTrip(conn net.Conn, r *bufio.Reader, host, path, extra string, within time.Duration) (answer, error) {
	conn.SetDeadline(time.Now().Add(within))
	defer conn.SetDeadline(time.Time{})
	if _, err := fmt.Fprintf(conn, "GET %s HTTP/1.1\r\nHost: %s\r\n%s\r\n", path, host, extra); err != nil {
		return answer{}, err
	}
	resp, err := http.ReadResponse(r, nil)
	if err != nil {
		return answer{}, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	return answer{resp.StatusCode, string(b)}, err
}

func stalled(err error) bool {
	var ne net.Error
	return errors.As(err, &ne) && ne.Timeout()
}

// broken says how a connection failed a request: it stalled (no answer
// within the bound) or it closed.
func broken(err error) string {
	if stalled(err) {
		return "stalls: no answer in 5 s"
	}
	return "is closed: " + err.Error()
}

// admitted waits up to within for c's ping to be answered.
func admitted(c *tailcat.Client, within time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), within)
	defer cancel()
	for {
		_, err := c.Ping(ctx)
		if err == nil {
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("no ping answered in %v: %v", within, err)
		case <-time.After(250 * time.Millisecond):
		}
	}
}

// unanswered pings c for the whole of within and fails if any ping is
// answered.
func unanswered(c *tailcat.Client, within time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), within)
	defer cancel()
	for ctx.Err() == nil {
		if _, err := c.Ping(ctx); err == nil {
			return errors.New("its ping was answered")
		}
		select {
		case <-ctx.Done():
		case <-time.After(250 * time.Millisecond):
		}
	}
	return nil
}
