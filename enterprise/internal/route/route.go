// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package route takes each request to the home whose name it names. Of a
// request it reads the hostname and what a proxy says of itself, and of the
// rest nothing: it keeps no path, query, header or body, and writes none
// down.
package route

import (
	"bufio"
	"context"
	"errors"
	"io"
	stdlog "log"
	"log/slog"
	"net"
	"net/http"
	"net/http/httputil"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

// Homes are the homes requests go to.
type Homes interface {
	Enter(ctx context.Context, host string, client netip.Addr) (homes.Visit, error)
}

// maxAnswerHead is the most bytes of an answer's head that a home has kept
// here, in the memory that every home's requests go through.
const maxAnswerHead = 256 << 10

// keepsToTLS is the Strict-Transport-Security a browser is told, for two
// years, at a home's name and below it.
const keepsToTLS = "max-age=63072000; includeSubDomains"

// strictTransport is the header that says it.
const strictTransport = "Strict-Transport-Security"

// Seen is what came that was for no home, which is counted and of which
// nothing else is kept: what was asked for is written down nowhere.
type Seen struct {
	// Unknown are the requests for a name that no home of this node has.
	Unknown atomic.Int64
}

// router forwards every request to a home, or refuses it.
type router struct {
	homes Homes
	log   *slog.Logger
	seen  *Seen
	// lingers is how long a WebSocket has once its home is gone: enough for
	// what the home said last. A client may leave its side open for ever.
	lingers time.Duration
	// left is how long what is left of a request may take to come once its answer
	// is known, whoever's that is.
	left    time.Duration
	forward httputil.ReverseProxy
}

// NewServer serves the listener that an operator's proxy on this machine
// forwards to: what that says of the client is believed, and nothing the
// client says. With certificates it is everybody's who connects, by TLS, and
// nobody is believed. What comes for no home is counted in seen. Serve alone
// serves it.
func NewServer(homes Homes, log *slog.Logger, certificates Certificates, seen *Seen) *http.Server {
	server := &http.Server{
		Handler: newRouter(homes, log, time.Second, 10*time.Second, seen),
		// net/http would answer `OPTIONS *` by itself, whoever it is for.
		DisableGeneralOptionsHandler: true,
		// Longer than a proxy keeps a connection it may use again, which is
		// the one to close it. A stream may take as long as it does.
		ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 5 * time.Minute,
		// As much as a home reads of a request's head.
		MaxHeaderBytes: 64 << 10,
		// What it would say by itself may have in it what went through.
		ErrorLog:    silent,
		ConnContext: seated, ConnState: turned,
	}
	if certificates != nil {
		server.TLSConfig = terminates(certificates)
		server.Protocols = new(http.Protocols)
		server.Protocols.SetHTTP1(true)
	}
	return server
}

// Serve serves the listener until the server is closed.
func Serve(server *http.Server, listener net.Listener) error {
	on := bounds(listener, mostConnections, mostOfAClient, server.TLSConfig != nil)
	if on.direct {
		return server.ServeTLS(on, "", "")
	}
	return server.Serve(on)
}

// silent is where what net/http writes by itself goes.
var silent = stdlog.New(io.Discard, "", 0)

func newRouter(homes Homes, log *slog.Logger, lingers, left time.Duration, seen *Seen) http.Handler {
	if seen == nil {
		seen = new(Seen) // Whoever starts it reads no count.
	}
	return &router{homes: homes, log: log, seen: seen, lingers: lingers, left: left, forward: httputil.ReverseProxy{
		Rewrite: rewrite,
		// Each request has a connection of its own, whose place it has: one
		// that was kept would be one of a home that nobody visits.
		Transport: &http.Transport{
			DialContext: dial, DisableKeepAlives: true, DisableCompression: true,
			MaxResponseHeaderBytes: maxAnswerHead,
		},
		FlushInterval:  -1,
		ModifyResponse: answered,
		ErrorHandler:   unanswered,
		ErrorLog:       silent,
	}}
}

// passage is one request's way to a home and back, and all that is written
// down of it.
type passage struct {
	visit homes.Visit
	// host is the one it was asked at, as its Host has it.
	host string
	// asked is the body of the request.
	asked *body
	// answer is the header of what the client is answered.
	answer http.Header
	status int
	// in and out are the bytes to the home and from it.
	in, out atomic.Int64
}

type passageKey struct{}

func passageOf(ctx context.Context) *passage { return ctx.Value(passageKey{}).(*passage) }

func (r *router) ServeHTTP(w http.ResponseWriter, request *http.Request) {
	began := time.Now()
	through := &passage{host: request.Host, asked: &body{ReadCloser: request.Body, conn: http.NewResponseController(w), left: r.left}, answer: w.Header()}
	request.Body = through.asked
	// What was refused is answered once this is over, and what is left of it is
	// read then: it has this long.
	left := r.left
	defer func() { through.asked.isOver(time.Now().Add(left)) }()
	// A home that ends in the middle of an answer ends this one too, by a
	// panic that net/http knows.
	defer func() {
		r.log.Info("request", "home", through.visit.Home, "status", strconv.Itoa(through.status/100)+"xx",
			"bytes_in", through.in.Load(), "bytes_out", through.out.Load(), "ms", time.Since(began).Milliseconds())
	}()
	client := client(request)
	if !seatOf(request.Context()).takes(client) {
		// It is counted for nobody, so that nothing more of it is waited for.
		left = 0
		through.status = refuse(w, errCrowded)
		return
	}
	if !isOrigin(request) {
		through.status = http.StatusBadRequest
		http.Error(w, "This is no request a CYFR takes.", http.StatusBadRequest)
		return
	}
	if !isNamed(request) {
		r.seen.Unknown.Add(1)
		through.status = refuse(w, homes.ErrUnknown)
		return
	}
	visit, err := r.homes.Enter(request.Context(), hostname(request.Host), client)
	through.visit = visit
	if err != nil {
		if errors.Is(err, homes.ErrUnknown) {
			r.seen.Unknown.Add(1)
		} else {
			keeps(w.Header(), request.Host)
		}
		through.status = refuse(w, err)
		return
	}
	defer visit.Leave()
	done := make(chan struct{})
	defer close(done)
	r.forward.ServeHTTP(taken{w, visit, r.lingers, done}, request.WithContext(context.WithValue(request.Context(), passageKey{}, through)))
}

var (
	// errCrowded is of a client that has as many connections as one may, and
	// errSockets of one that has as many WebSockets, or of a node that has.
	errCrowded = &homes.Refused{Why: "the client has as many connections to the node as one may", After: time.Second}
	errSockets = &homes.Refused{Why: "the node has as many WebSockets as it takes, or as one client may have", After: time.Second}
)

// body is a request's. It comes for as long as it does until the home answers, or
// is gone. What is left then has so long to come and no longer, whoever reads it.
// No deadline is there once it is whole, since net/http looks by the same
// connection for a client that has gone.
type body struct {
	io.ReadCloser
	conn *http.ResponseController
	left time.Duration

	mu sync.Mutex
	// end is when what is left of it is to be there, once that is known.
	end time.Time
	// whole is whether nothing more is read of it, and over whether the connection
	// is another's to set a deadline of: the transport may close it later than that.
	whole, over bool
}

func (b *body) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	if err == io.EOF {
		b.isWhole()
	}
	return n, err
}

// Close reads what is left of it, so that the connection may serve another
// request.
func (b *body) Close() error {
	b.ends()
	defer b.isWhole()
	return b.ReadCloser.Close()
}

// ends has what is left of it come within its time from the first call on.
func (b *body) ends() {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.whole || b.over {
		return
	}
	if b.end.IsZero() {
		b.end = time.Now().Add(b.left)
	}
	_ = b.conn.SetReadDeadline(b.end)
}

func (b *body) isWhole() {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.whole = true; !b.over {
		_ = b.conn.SetReadDeadline(time.Time{})
	}
}

// isOver leaves the connection, with a last deadline or none.
func (b *body) isOver(end time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if !b.over {
		b.over = true
		_ = b.conn.SetReadDeadline(end)
	}
}

// keeps has an answer at a home's host tell the browser to come by TLS alone,
// which every home's address is of, in the place of whatever the home said of
// it: an answer says it once. This machine's own names are told nothing, since
// it would hold for every port of theirs.
func keeps(answer http.Header, host string) {
	answer.Del(strictTransport)
	if !isLoopback(host) {
		answer.Set(strictTransport, keepsToTLS)
	}
}

// isLoopback is whether a request's Host names this machine itself.
func isLoopback(host string) bool {
	if address, bracketed := strings.CutPrefix(host, "["); bracketed {
		address, _, _ = strings.Cut(address, "]")
		return address == "::1"
	}
	name := hostname(host)
	return name == "localhost" || name == "127.0.0.1" || strings.HasSuffix(name, ".localhost")
}

// isOrigin is whether the request asks for a path, or with OPTIONS for all
// of them. One that names a host beside its Host has two, of which net/http
// would take the one that no proxy chose the way by.
func isOrigin(request *http.Request) bool {
	path := strings.HasPrefix(request.RequestURI, "/")
	all := request.RequestURI == "*" && request.Method == http.MethodOptions
	return (path || all) && request.URL.Scheme == "" && request.URL.Host == ""
}

// refuse answers a request that no home is given, and with what.
func refuse(w http.ResponseWriter, why error) int {
	var refused *homes.Refused
	switch {
	case errors.Is(why, homes.ErrUnknown):
		http.Error(w, "There is no CYFR at this address.", http.StatusMisdirectedRequest)
		return http.StatusMisdirectedRequest
	case errors.As(why, &refused):
		again(w, refused.After)
	default:
		again(w, time.Second) // Whoever asked has gone, most likely.
	}
	return http.StatusServiceUnavailable
}

// again asks the client to come back later, in whole seconds: in a moment
// for what is over by itself, and later for what somebody has to see to
// first, as a home that is held for a restore.
func again(w http.ResponseWriter, after time.Duration) {
	seconds := max(1, int64((after+time.Second-1)/time.Second))
	w.Header().Set("Retry-After", strconv.FormatInt(seconds, 10))
	when := "in a moment"
	if after >= time.Minute {
		when = "later"
	}
	http.Error(w, "This CYFR cannot be reached right now. Try again "+when+".", http.StatusServiceUnavailable)
}

// hostname is the name a request's Host names, in lower case and without
// its port, or nothing where the port is none.
func hostname(host string) string {
	name, port, found := strings.Cut(host, ":")
	if found {
		if _, err := strconv.ParseUint(port, 10, 16); err != nil {
			return ""
		}
	}
	return strings.ToLower(name)
}

// rewrite takes out what the request says of the way it came, and says that
// anew: the name it was asked by, https, which every home's address is, and
// who asked. All else is as it came.
func rewrite(p *httputil.ProxyRequest) {
	p.Out.URL = target(p.In)
	for name := range p.Out.Header {
		if forwards(name) {
			delete(p.Out.Header, name)
		}
	}
	// One that came at the end would be another way to say it.
	p.Out.Trailer = nil
	p.Out.Header.Set("X-Forwarded-Host", p.In.Host)
	p.Out.Header.Set("X-Forwarded-Proto", "https")
	p.Out.Header.Set("X-Forwarded-For", client(p.In).String())
}

// forwards is whether a header says what a proxy saw.
func forwards(name string) bool {
	name = strings.ToLower(name)
	return name == "forwarded" || strings.HasPrefix(name, "x-forwarded-")
}

// target is what the request asks for, byte for byte, of the home that its
// connection goes to.
func target(in *http.Request) *url.URL {
	at := &url.URL{
		Scheme: "http", Host: hostname(in.Host),
		Path: in.URL.Path, RawPath: in.URL.RawPath, RawQuery: in.URL.RawQuery, ForceQuery: in.URL.ForceQuery,
	}
	// What begins with two slashes Go would write with a scheme before it.
	if path, _, _ := strings.Cut(in.RequestURI, "?"); !strings.HasPrefix(path, "//") {
		at.Opaque = path
	}
	return at
}

// client is the address the operator's proxy says it was asked from: the
// last it names, since those before are what it was told itself. Where it
// names none, it is the proxy's own. By TLS there is no proxy, and it is
// that of whoever connected.
func client(in *http.Request) netip.Addr {
	if in.TLS == nil {
		named := strings.Join(in.Header.Values("X-Forwarded-For"), ",")
		last := strings.TrimSpace(named[strings.LastIndex(named, ",")+1:])
		if at, err := netip.ParseAddr(last); err == nil {
			return at.Unmap().WithZone("")
		}
	}
	return address(in.RemoteAddr)
}

// address is where the other end of a connection is.
func address(remote string) netip.Addr {
	if at, err := netip.ParseAddrPort(remote); err == nil {
		return at.Addr().Unmap().WithZone("")
	}
	return netip.AddrFrom4([4]byte{127, 0, 0, 1})
}

// dial is the connection the request has to its home already.
func dial(ctx context.Context, _, _ string) (net.Conn, error) {
	through := passageOf(ctx)
	return &counted{through.visit.Conn, through}, nil
}

// counted counts what goes through a connection to a home.
type counted struct {
	net.Conn
	through *passage
}

func (c *counted) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	c.through.out.Add(int64(n))
	if err != nil {
		// The home says no more. The transport tells nobody before it has read all
		// of the request.
		c.through.asked.ends()
	}
	return n, err
}

func (c *counted) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	c.through.in.Add(int64(n))
	return n, err
}

func (c *counted) CloseWrite() error { return closeWrite(c.Conn) }

// closeWrite is how one side of a WebSocket ends before the other.
func closeWrite(conn net.Conn) error {
	if half, ok := conn.(interface{ CloseWrite() error }); ok {
		return half.CloseWrite()
	}
	return errors.ErrUnsupported
}

// taken is an answer whose connection is a WebSocket's from some point on.
// What the client sent by then was read with its request, and is read again:
// ReverseProxy goes on from the connection alone.
type taken struct {
	http.ResponseWriter
	visit   homes.Visit
	lingers time.Duration
	done    <-chan struct{}
}

func (t taken) Unwrap() http.ResponseWriter { return t.ResponseWriter }

func (t taken) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, read, err := http.NewResponseController(t.ResponseWriter).Hijack()
	if err != nil {
		return nil, nil, err
	}
	go func() {
		select {
		case <-t.visit.Over:
			end := time.Now().Add(t.lingers)
			_ = conn.SetDeadline(end)
			_ = t.visit.Conn.SetDeadline(end)
		case <-t.done:
		}
	}()
	return &resumed{conn, read.Reader}, read, nil
}

// resumed reads what was read of the connection first.
type resumed struct {
	net.Conn
	read *bufio.Reader
}

func (r *resumed) Read(p []byte) (int, error) {
	if left := r.read.Buffered(); left > 0 {
		return r.read.Read(p[:min(len(p), left)])
	}
	return r.Conn.Read(p)
}

func (r *resumed) CloseWrite() error { return closeWrite(r.Conn) }

func answered(answer *http.Response) error {
	through := passageOf(answer.Request.Context())
	if answer.StatusCode == http.StatusSwitchingProtocols {
		if err := through.visit.Upgrade(); err != nil {
			return err
		}
		if !seatOf(answer.Request.Context()).upgrade() {
			return errSockets
		}
		through.asked.isOver(time.Time{})
	} else if answer.Request.ContentLength != 0 {
		// What is left of the request goes to the home beside its answer, which
		// does not wait for it.
		_ = through.asked.conn.EnableFullDuplex()
		through.asked.ends()
	}
	through.status = answer.StatusCode
	if answer.StatusCode == http.StatusMisdirectedRequest {
		// The home knows no such name of its own, so it is told nothing.
		answer.Header.Del(strictTransport)
	} else {
		keeps(answer.Header, through.host)
	}
	// What the home leaves out, net/http is not to make up.
	for _, name := range []string{"Content-Type", "Date"} {
		if _, said := answer.Header[name]; !said {
			through.answer[name] = nil
		}
	}
	return nil
}

// unanswered answers for a home that was asked and did not answer. Whether
// it did what it was asked nobody knows, so nobody is told to ask again: but
// for a WebSocket that there is no place for, of which nothing was asked yet.
func unanswered(w http.ResponseWriter, request *http.Request, why error) {
	through := passageOf(request.Context())
	_ = through.asked.Close()
	keeps(w.Header(), through.host)
	if errors.As(why, new(*homes.Refused)) {
		through.status = refuse(w, why)
		return
	}
	through.status = http.StatusBadGateway
	http.Error(w, "This CYFR did not answer.", http.StatusBadGateway)
}
