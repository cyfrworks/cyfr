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
)

// control is where a hold takes its steps, inside its own container.
const control = "127.0.0.1:7000"

// peerHeader is the header the link service sets on every request it
// carries, the peer's tunnel key (apps/codex/internal/link).
const peerHeader = "X-Cyfr-Link-Peer"

// readyPath answers 200 to any caller cyfrd serves, and is none of the
// little that a provisional peer is served.
const readyPath = "/api/health/ready"

// loginPath says where accounts live, and livePath is the WebSocket liveSocket
// opens, the devices'. A provisional peer is served both.
const (
	loginPath = "/login"
	livePath  = "/device/websocket"
)

// holder is one computer with the CYFR application on it: each installation
// a cyfr-dial of its own (app.go), under a key of its own, with what it holds
// open between steps. Its steps run one at a time, each answering its lines.
type holder struct {
	file string // where its link is, which is another once it is changed

	mu      sync.Mutex
	apps    map[string]*app
	refusal answer // the tunnel listener's refusal, as the provisional step read it
}

type app struct {
	secret string // its key, 32 bytes in hexadecimal
	by     *program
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

// refuses is whether a is the home's one refusal, where this computer has read
// that, or another's that reads the same.
func (h *holder) refuses(a answer) bool {
	return a.status == http.StatusForbidden && (h.refusal == answer{} || a == h.refusal)
}

// hold serves its steps on control and prints "holding" once it does.
func hold(args []string) error {
	fs := flag.NewFlagSet("hold", flag.ContinueOnError)
	file := fs.String("link", "", "the file holding the server's link")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *file == "" {
		return errors.New("usage: link-proof hold --link FILE")
	}
	h := &holder{file: *file, apps: map[string]*app{}}
	mux := http.NewServeMux()
	h.step(mux, "/relay", h.relayStep)
	h.step(mux, "/names", h.namesStep)
	h.step(mux, "/key", h.keyStep)
	h.step(mux, "/again", h.againStep)
	h.step(mux, "/provisional", h.provisionalStep)
	h.step(mux, "/open", h.openStep)
	h.step(mux, "/ended", h.endedStep)
	h.step(mux, "/unlisted", h.unlistedStep)
	h.step(mux, "/listed", h.listedStep)
	h.step(mux, "/removed", h.removedStep)
	h.step(mux, "/cut", h.cutStep)
	h.step(mux, "/reaches", h.reachesStep)
	h.step(mux, "/cutoff", h.cutoffStep)
	h.step(mux, "/holds", h.holdsStep)
	h.step(mux, "/held", h.heldStep)
	mux.HandleFunc("/through", h.through)
	ln, err := net.Listen("tcp", control)
	if err != nil {
		return err
	}
	fmt.Println("holding")
	return (&http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second}).Serve(ln)
}

// link reads the link as it is now.
func (h *holder) link() (string, error) {
	text, err := os.ReadFile(h.file)
	return strings.TrimSpace(string(text)), err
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

func (h *holder) named(q url.Values) (string, *app, error) {
	name := q.Get("name")
	p, ok := h.apps[name]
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
	address, err := h.address()
	if err != nil {
		return err
	}
	ci, err := tailcat.ParseAddr(address)
	if err != nil {
		return fmt.Errorf("the link's address does not read: %v", err)
	}
	if len(ci.Region) != 1 || len(ci.Region[0].Nodes) != 1 {
		return fmt.Errorf("the link's address names %d relay regions, not one region of one relay", len(ci.Region))
	}
	n := ci.Region[0].Nodes[0]
	say("host=%s port=%d", n.HostName, n.DERPPort)
	return nil
}

// keyStep: a new installation NAME by the link as it is now, under a key of its
// own, its public key printed in hex, by which its cyfr-dial says that the
// CYFR's end knows it. The link leads, it says, to HOST, the tunnel listener's
// own, which every request of its names.
func (h *holder) keyStep(q url.Values, say sayer) error {
	name := q.Get("name")
	if name == "" || h.apps[name] != nil {
		return fmt.Errorf("the installation %q is not new", name)
	}
	text, err := h.link()
	if err != nil {
		return err
	}
	k := key.NewNode()
	p := &app{secret: k.UntypedHexString()}
	if p.by, err = begins(p.secret, text); err != nil {
		return err
	}
	if host := q.Get("host"); p.by.home != host {
		return fmt.Errorf("cyfr-dial says the link leads to %s, not %s", p.by.home, host)
	}
	raw := k.Public().Raw32()
	public := hex.EncodeToString(raw[:])
	if p.by.own != public {
		return fmt.Errorf("cyfr-dial says the CYFR's end knows %s by %s, not %s", name, p.by.own, public)
	}
	h.apps[name] = p
	say("%s", public)
	return nil
}

// againStep: NAME's app is closed and opened again, under the same key. Its
// cyfr-dial is over with its input, and another takes its place.
func (h *holder) againStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	text, err := h.link()
	if err != nil {
		return err
	}
	if err := p.by.ends(); err != nil {
		return fmt.Errorf("%s's cyfr-dial did not end as it should: %v", name, err)
	}
	p.open, p.ws = nil, nil
	if p.by, err = begins(p.secret, text); err != nil {
		return err
	}
	say("%s's app was closed, and its cyfr-dial with it, and is open again", name)
	return nil
}

// provisionalStep, while no person is set up: a connection of NAME's
// opens, /login is served, which says where accounts live, and NAME's live
// socket opens and answers a ping. /setup, the ready path and a path that does
// not exist all answer the one refusal, 403. The refusal is kept for the steps after setup.
func (h *holder) provisionalStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if err := admitted(p.by, time.Minute); err != nil {
		return fmt.Errorf("%s was not let through: %v", name, err)
	}
	say("%s is let through: cyfr-dial answers its CONNECT 200", name)
	login, err := h.get(p.by, loginPath, 20*time.Second)
	if err != nil {
		return fmt.Errorf("%s's GET %s was not answered: %v", name, loginPath, err)
	}
	if !login.served() {
		return fmt.Errorf("%s's GET %s answered %v, not the sign-in page", name, loginPath, login)
	}
	say("%s: GET %s answered %d", name, loginPath, login.status)
	var nonce [6]byte
	rand.Read(nonce[:])
	absent := "/link-proof-absent-" + hex.EncodeToString(nonce[:])
	var refusals []answer
	for _, path := range []string{absent, readyPath, "/setup"} {
		a, err := h.get(p.by, path, 20*time.Second)
		if err != nil {
			return fmt.Errorf("%s's GET %s was not answered: %v", name, path, err)
		}
		if a.status != http.StatusForbidden {
			return fmt.Errorf("%s's GET %s answered %v, not 403", name, path, a)
		}
		refusals = append(refusals, a)
		if a != refusals[0] {
			return fmt.Errorf("the refusals differ, so they show a route: %s answered %v and %s %v", absent, refusals[0], path, a)
		}
	}
	h.refusal = refusals[0]
	say("%s: GET %s and GET /setup, which exist, and GET %s, which does not, answered the same 403", name, readyPath, absent)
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

// endedStep, once the first person is set up: NAME's live socket is closed
// within 20 seconds, and its next request is not served: the tunnel
// listener's refusal, or no answer once the link service has dropped it.
func (h *holder) endedStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if p.ws == nil {
		return fmt.Errorf("%s holds no live socket", name)
	}
	select {
	case <-p.ended:
	case <-time.After(20 * time.Second):
		return fmt.Errorf("%s's live socket is not closed in 20 s", name)
	}
	say("%s's live socket is closed", name)
	next, err := h.get(p.by, loginPath, 10*time.Second)
	switch {
	case err != nil:
		say("%s's next request, GET %s, is not carried: %v", name, loginPath, err)
	case next == h.refusal:
		say("%s's next request, GET %s, answered the tunnel listener's 403", name, loginPath)
	default:
		return fmt.Errorf("%s's next request, GET %s, answered %v", name, loginPath, next)
	}
	return nil
}

// unlistedStep: cyfr-dial answers NAME's CONNECT 504: nobody says to it that
// there is a CYFR.
func (h *holder) unlistedStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	took, err := answers(p.by, http.StatusGatewayTimeout, 0)
	if err != nil {
		return fmt.Errorf("%s: %v", name, err)
	}
	say("%s gets no connection: cyfr-dial answers its CONNECT 504 after %s", name, took)
	return nil
}

// listedStep, once NAME is on the device list: a connection of
// NAME's opens, and on it the ready path answers 200 to a request that
// sends peer headers of its own (another key's, several, and one its
// Connection header names), and a socket's upgrade carrying them is
// served. cyfrd answers 400 to no peer header or two and 403 to a
// key that does not stand, so each 200 is exactly one header, a standing
// key's. The connection and the live socket are kept open for the removal.
func (h *holder) listedStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	other := q.Get("forged")
	if err := admitted(p.by, time.Minute); err != nil {
		return fmt.Errorf("%s was not let through: %v", name, err)
	}
	say("%s is let through: cyfr-dial answers its CONNECT 200", name)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	conn, err := p.by.opens(ctx)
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
		a, err := roundTrip(p.open, p.openR, p.by.home, readyPath, forged.headers, 20*time.Second)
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
	say("%s: a live socket's upgrade with two peer headers of its own is served", name)
	return nil
}

// removedStep, once NAME is removed: its live socket is ended, though nothing is
// asked on it, or an app that is open and idle would go on showing a dead page.
// The connection it holds, and a new one, carry it nothing but the home's one
// refusal, 403: all it may do is say hello, by which its device hears that it was
// removed (person.mjs, told).
func (h *holder) removedStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if p.open == nil || p.ws == nil {
		return fmt.Errorf("%s holds no open connection or no live socket", name)
	}
	select {
	case <-p.ended:
		p.ws = nil
		say("%s's live socket is ended, though nothing was asked on it", name)
	case <-time.After(15 * time.Second):
		return fmt.Errorf("%s's live socket is not ended within 15 s of the removal, and its app, which asks nothing, is not told", name)
	}
	held, err := roundTrip(p.open, p.openR, p.by.home, readyPath, "", 20*time.Second)
	if err != nil {
		return fmt.Errorf("the connection %s holds does not answer: %v", name, err)
	}
	fresh, err := h.get(p.by, readyPath, 20*time.Second)
	if err != nil {
		return fmt.Errorf("a new connection of %s's does not answer: %v", name, err)
	}
	for _, a := range []answer{held, fresh} {
		if !h.refuses(a) {
			return fmt.Errorf("after the removal %s's GET %s answered %v, not the home's one refusal", name, readyPath, a)
		}
	}
	say("%s: GET %s answers the same 403 as to a stranger, on the connection it holds and on a new one", name, readyPath)
	return nil
}

// cutStep, once NAME is removed: within so many seconds its tunnel is cut, by
// which the connection it holds is ended though nothing is asked on it. Its app
// may come again after that, and is refused all but a hello as before.
func (h *holder) cutStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	within, err := strconv.Atoi(q.Get("within"))
	if err != nil {
		return err
	}
	began := time.Now()
	p.open.SetReadDeadline(began.Add(time.Duration(within) * time.Second))
	_, err = p.openR.Peek(1)
	if err == nil || stalled(err) {
		return fmt.Errorf("%s's tunnel is not cut within %d s: %v", name, within, err)
	}
	p.open = nil
	say("%s's tunnel is cut after %s: %v", name, since(began), err)
	// For a second after its connections are closed the link still takes one,
	// and closes it unread: what comes again is heard by its answer.
	var a answer
	for asked := time.Now(); ; time.Sleep(250 * time.Millisecond) {
		if a, err = h.get(p.by, readyPath, 20*time.Second); err == nil {
			break
		}
		if time.Since(asked) > time.Minute {
			return fmt.Errorf("%s does not come as far as a hello again: %v", name, err)
		}
	}
	if !h.refuses(a) {
		return fmt.Errorf("%s, come again, is answered %v, not the home's one refusal", name, a)
	}
	say("%s may come again, and is refused all but a hello", name)
	return nil
}

// reachesStep: within so many seconds the CYFR answers NAME's request for the
// ready path 200.
func (h *holder) reachesStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	within, err := strconv.Atoi(q.Get("within"))
	if err != nil {
		return err
	}
	began, last := time.Now(), error(nil)
	for time.Since(began) < time.Duration(within)*time.Second {
		a, err := h.get(p.by, readyPath, opensWithin)
		if err == nil && a.status == http.StatusOK {
			say("%s reaches the CYFR: GET %s answered 200 after %s", name, readyPath, since(began))
			return nil
		}
		if last = err; err == nil {
			last = errors.New(a.String())
		}
		time.Sleep(250 * time.Millisecond)
	}
	return fmt.Errorf("%s does not reach the CYFR within %d s: %v", name, within, last)
}

// cutoffStep: within half a minute cyfr-dial answers NAME's CONNECT 503: it is
// the relay that this computer does not reach, and not the CYFR that is away.
func (h *holder) cutoffStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	took, err := answers(p.by, http.StatusServiceUnavailable, 30*time.Second)
	if err != nil {
		return fmt.Errorf("%s: %v", name, err)
	}
	say("%s is told that it does not reach the relay: cyfr-dial answers its CONNECT 503 after %s", name, took)
	return nil
}

// holdsStep: NAME opens a connection and holds it. With FOR it asks something
// on it every half second for that many seconds, in which a direct path opens
// where one can.
func (h *holder) holdsStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if p.open != nil {
		p.open.Close()
	}
	ctx, cancel := context.WithTimeout(context.Background(), opensWithin)
	defer cancel()
	if p.open, err = p.by.opens(ctx); err != nil {
		p.open = nil
		return fmt.Errorf("%s opened no connection: %v", name, err)
	}
	p.openR = bufio.NewReader(p.open)
	busy, _ := strconv.Atoi(q.Get("for"))
	for began := time.Now(); ; time.Sleep(500 * time.Millisecond) {
		a, err := roundTrip(p.open, p.openR, p.by.home, readyPath, "", 20*time.Second)
		if err != nil || a.status != http.StatusOK {
			return fmt.Errorf("%s's GET %s on the connection it is to hold: %v, %v", name, readyPath, a, err)
		}
		if time.Since(began) >= time.Duration(busy)*time.Second {
			say("%s holds a connection open", name)
			return nil
		}
	}
}

// heldStep: a request on the connection NAME holds is answered or finds it
// closed within half a minute, since an app that is told nothing would show a
// dead page; with goes=on it has to be answered.
func (h *holder) heldStep(q url.Values, say sayer) error {
	name, p, err := h.named(q)
	if err != nil {
		return err
	}
	if p.open == nil {
		return fmt.Errorf("%s holds no connection", name)
	}
	began := time.Now()
	a, err := roundTrip(p.open, p.openR, p.by.home, readyPath, "", 30*time.Second)
	p.open.Close()
	p.open = nil
	switch {
	case stalled(err):
		return fmt.Errorf("the connection %s held stalls: no answer and no end in 30 s", name)
	case err != nil && q.Get("goes") == "on":
		return fmt.Errorf("the connection %s held does not go on: %v", name, err)
	case err != nil:
		say("the connection %s held is closed, which its app is told after %s", name, since(began))
	case a.status != http.StatusOK:
		return fmt.Errorf("the connection %s held answers %v", name, a)
	default:
		say("the connection %s held goes on: GET %s on it answered 200 after %s", name, readyPath, since(began))
	}
	return nil
}

// through gives who asks a connection of NAME's to the CYFR, as the bytes of
// this one after its 101: what a proof's device on the host comes by.
func (h *holder) through(w http.ResponseWriter, r *http.Request) {
	h.mu.Lock()
	name, p, err := h.named(r.URL.Query())
	h.mu.Unlock()
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), opensWithin)
	conn, err := p.by.opens(ctx)
	cancel()
	if err != nil {
		http.Error(w, fmt.Sprintf("%s opened no connection: %v", name, err), http.StatusBadGateway)
		return
	}
	defer conn.Close()
	its, from, err := http.NewResponseController(w).Hijack()
	if err != nil {
		return
	}
	defer its.Close()
	io.WriteString(its, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: bytes\r\n\r\n")
	over := make(chan struct{}, 2)
	go func() { io.Copy(conn, from); over <- struct{}{} }()
	go func() { io.Copy(its, conn); over <- struct{}{} }()
	<-over
}

// carries is through's other end, for whoever runs this program in the
// computer's container: NAME's connection on the standard input and output.
func carries(args []string) error {
	if len(args) != 1 {
		usage()
	}
	conn, err := net.Dial("tcp", control)
	if err != nil {
		return err
	}
	defer conn.Close()
	if _, err := fmt.Fprintf(conn, "GET /through?name=%s HTTP/1.1\r\nHost: %s\r\nConnection: Upgrade\r\nUpgrade: bytes\r\n\r\n", url.QueryEscape(args[0]), control); err != nil {
		return err
	}
	from := bufio.NewReader(conn)
	said, err := http.ReadResponse(from, nil)
	if err != nil {
		return err
	}
	if said.StatusCode != http.StatusSwitchingProtocols {
		why, _ := io.ReadAll(said.Body)
		return errors.New(strings.TrimSpace(string(why)))
	}
	over := make(chan struct{}, 2)
	go func() { io.Copy(conn, os.Stdin); over <- struct{}{} }()
	go func() { io.Copy(os.Stdout, from); over <- struct{}{} }()
	<-over
	return nil
}

// liveSocket opens p's live socket through the tunnel with header added to the
// upgrade, and pings it.
func (h *holder) liveSocket(p *app, header http.Header) error {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, "ws://"+p.by.home+livePath, &websocket.DialOptions{
		HTTPClient: h.httpVia(p.by, 0),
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

// httpVia is a client whose every connection is a CONNECT of its own to p; it
// follows no redirect.
func (h *holder) httpVia(p *program, within time.Duration) *http.Client {
	return &http.Client{
		Timeout: within,
		Transport: &http.Transport{
			DisableKeepAlives: true,
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return p.opens(ctx)
			},
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func (h *holder) get(p *program, path string, within time.Duration) (answer, error) {
	resp, err := h.httpVia(p, within).Get("http://" + p.home + path)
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

// admitted waits up to within for a connection to p's CYFR.
func admitted(p *program, within time.Duration) error {
	var last error
	for began := time.Now(); time.Since(began) < within; time.Sleep(250 * time.Millisecond) {
		ctx, cancel := context.WithTimeout(context.Background(), opensWithin)
		conn, err := p.opens(ctx)
		cancel()
		if err == nil {
			return conn.Close()
		}
		last = err
	}
	return fmt.Errorf("no connection opened in %v: %v", within, last)
}

// answers asks for connections until p answers one with want, and the first
// has to where within is zero. It says how long that took.
func answers(p *program, want notOpened, within time.Duration) (string, error) {
	began := time.Now()
	for {
		ctx, cancel := context.WithTimeout(context.Background(), opensWithin)
		conn, err := p.opens(ctx)
		cancel()
		if errors.Is(err, want) {
			return since(began), nil
		}
		if err == nil {
			conn.Close()
			err = errors.New("a connection was opened")
		}
		if time.Since(began) >= within {
			return "", fmt.Errorf("its CONNECT is not answered %d: %v", int(want), err)
		}
		time.Sleep(250 * time.Millisecond)
	}
}

func since(began time.Time) string { return time.Since(began).Round(100 * time.Millisecond).String() }
