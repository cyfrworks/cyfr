// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/network"
	"github.com/cyfr/locus/keeper/internal/wire/pinned"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// pinnedFetch is a pinned fetch's worker beside the relay: the rate, then
// CYFR's decision on the request as it leaves, then the connect to the
// address CYFR just answered, whose answer reaches the relay a head and
// then one piece at a time, each asked for under the count once the runner's
// credit covers it and held until the relay has written it. It answers how
// the fetch ended, "" for an answer read whole.
func (s *relayState) pinnedFetch(ctx context.Context, re uint64, b *bound, req pinnedRequest) string {
	if !s.rate(ctx, b) {
		return "rate_limited"
	}
	pin, code := s.decided(ctx, b, req)
	if code != "" {
		return code
	}
	// The pin's address is read as an address and never resolved; a
	// metadata address is refused whatever pin names it.
	ip, err := netip.ParseAddr(pin.IP)
	if err != nil || guard.Metadata(ip) {
		return "private_ip_blocked"
	}
	readBytes, grant := s.readAhead(b)
	defer grant.Return()
	return s.connect(ctx, re, b, req, pin, ip, readBytes)
}

// upstreamConn is a fetch's connection: each read waits at most idle, the
// node's timeout, so an upstream that stops answering ends the fetch
// timeout, while a read the fetch does not make, waiting on the runner's
// credit, waits on nothing.
type upstreamConn struct {
	net.Conn
	idle time.Duration
}

func (c *upstreamConn) Read(p []byte) (int, error) {
	_ = c.Conn.SetReadDeadline(time.Now().Add(c.idle))
	return c.Conn.Read(p)
}

// connect makes the request to exactly the pinned address, with the pin's
// host for TLS and as the one Host, over HTTP/1, within the node's timeout
// a read and the connect limit for its connect. Its target is the guest's
// path and query as written, or nothing is sent at all.
func (s *relayState) connect(ctx context.Context, re uint64, b *bound, req pinnedRequest, pin pinned.Pin, ip netip.Addr, readBytes int) string {
	target, ok := requestTarget(req.path, req.query)
	if !ok {
		return "http_error"
	}
	timeout := max(min(nodeTimeout(b), time.Until(deadlineOf(b))), time.Millisecond)
	connectTimeout := min(time.Duration(network.ConnectTimeoutMs)*time.Millisecond, timeout)
	host := unbracket(pin.Host)
	address := netip.AddrPortFrom(ip.WithZone(""), uint16(pin.Port)).String()
	var connectFailed atomic.Bool
	dial := func(ctx context.Context) (net.Conn, error) {
		d := net.Dialer{Timeout: connectTimeout, Control: socketBuffers(readBytes / 2)}
		c, err := d.DialContext(ctx, "tcp", address)
		if err != nil {
			connectFailed.Store(true)
			return nil, err
		}
		conn := &upstreamConn{Conn: c, idle: timeout}
		if pin.Scheme != "https" {
			return conn, nil
		}
		t := tls.Client(conn, &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1"}})
		hctx, cancel := context.WithTimeout(ctx, connectTimeout)
		defer cancel()
		if err := t.HandshakeContext(hctx); err != nil {
			connectFailed.Store(true)
			_ = c.Close()
			return nil, err
		}
		return t, nil
	}
	transport := &http.Transport{
		Proxy:                  nil,
		DialContext:            func(ctx context.Context, _, _ string) (net.Conn, error) { return dial(ctx) },
		DialTLSContext:         func(ctx context.Context, _, _ string) (net.Conn, error) { return dial(ctx) },
		DisableKeepAlives:      true,
		DisableCompression:     true,
		TLSNextProto:           map[string]func(string, *tls.Conn) http.RoundTripper{},
		MaxResponseHeaderBytes: fetchHeadBytes,
		ReadBufferSize:         readBytes,
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	var body io.Reader = http.NoBody
	if len(req.body) > 0 {
		body = bytes.NewReader(req.body)
	}
	request, err := http.NewRequestWithContext(ctx, req.method, pin.Scheme+"://"+address+"/", body)
	if err != nil {
		return "http_error"
	}
	// The target goes out in origin form, the path as written in RawPath
	// beside its reading: an Opaque that begins with two slashes is written
	// as an absolute target naming another host. Whatever Go's client would
	// write is checked against the guest's bytes, and a target it would
	// write otherwise is refused, never rewritten.
	decoded, err := url.PathUnescape(target.path)
	if err != nil {
		return "http_error"
	}
	request.URL.Opaque, request.URL.Path, request.URL.RawPath = "", decoded, target.path
	request.URL.RawQuery, request.URL.ForceQuery = target.query, false
	if request.URL.RequestURI() != target.String() {
		return "http_error"
	}
	request.Host = network.HostHeader(pin.Scheme, host, strconv.Itoa(pin.Port))
	for _, h := range req.headers {
		request.Header.Add(h[0], h[1])
	}
	if request.Header.Get("User-Agent") == "" {
		// No user agent of the service's own: the request is the guest's.
		request.Header["User-Agent"] = []string{""}
	}
	resp, err := client.Do(request)
	if err != nil {
		return transportCode(err, connectFailed.Load())
	}
	defer resp.Body.Close()
	if resp.ProtoMajor != 1 || resp.StatusCode < 100 || resp.StatusCode > 599 {
		// A status line naming another version than 1 is no answer Mint
		// reads (invalid_status_line), nor one whose status no frame
		// carries: only this fetch ends.
		return "http_error"
	}
	return s.answered(ctx, re, b, resp, readBytes)
}

// target is a request's target, its path and its query.
type target struct{ path, query string }

// String is the target as its request line carries it.
func (t target) String() string {
	if t.query == "" {
		return t.path
	}
	return t.path + "?" + t.query
}

// requestTarget is the target a pinned fetch sends, in origin form: the
// guest's path as written, its first byte a slash, and its query where it
// is not empty (Finch's request_path/1); or false for one that begins with
// no slash, or that Mint refuses as invalid_request_target, which is then
// never sent. Mint takes a byte that URI.char_unescaped?/1 takes (an
// unreserved or a reserved character) or a % before two hexadecimal
// digits, and no other.
func requestTarget(path string, query *string) (target, bool) {
	t := target{path: path}
	if query != nil {
		t.query = *query
	}
	return t, strings.HasPrefix(t.path, "/") && validTarget(t.path) && validTarget(t.query)
}

func validTarget(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c == '%':
			if i+2 >= len(s) || !hexDigit(s[i+1]) || !hexDigit(s[i+2]) {
				return false
			}
			i += 2
		case !targetByte[c]:
			return false
		}
	}
	return true
}

func hexDigit(c byte) bool {
	return c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F'
}

// targetByte is URI.char_unescaped?/1: the unreserved characters and the
// reserved ones.
var targetByte = func() (set [256]bool) {
	for _, c := range []byte("!#$&'()*+,-./0123456789:;=?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[]_abcdefghijklmnopqrstuvwxyz~") {
		set[c] = true
	}
	return set
}()

// answered hands the relay an answer's head with its first piece, or at the
// answer's end where it has no body, and then its body a read at a time,
// each piece within the attempt's max_response_size: an answer that fails
// before its first body byte hands on no head. A read goes on in pieces no
// longer than the runner's credit, each waited for before its room is asked:
// a guest that reads nothing has its fetch hold no room beside its read-ahead.
// What the count gave for the head or a piece is held until the relay has
// written it, and given back on every path, the worker's failure among them.
func (s *relayState) answered(ctx context.Context, re uint64, b *bound, resp *http.Response, readBytes int) string {
	dctx, cancel := context.WithDeadline(ctx, deadlineOf(b))
	defer cancel()
	var held *count.Grant
	defer func() { held.Return() }()
	headed := false
	head := func() bool {
		if headed {
			return true
		}
		headers := responseHeaders(resp)
		g, ok := s.room(dctx, b, int64(runnerwire.HeadHeld(headers)))
		if !ok {
			return false
		}
		held = g
		told := s.tell(ctx, &fetchWord{re: re, head: &fetchHead{status: resp.StatusCode, headers: headers}})
		held.Return()
		headed = told
		return told
	}
	buf := make([]byte, readBytes)
	var total uint64
	for {
		n, err := resp.Body.Read(buf)
		if n > 0 {
			if !head() {
				return "timeout"
			}
			total += uint64(n)
			if total > b.limits.MaxResponseSize {
				return "response_too_large"
			}
			for rest := buf[:n]; len(rest) > 0; {
				credit, ok := s.credited(dctx, re, 1)
				if !ok {
					return "timeout"
				}
				piece := rest[:min(credit, uint64(len(rest)))]
				g, ok := s.room(dctx, b, int64(runnerwire.PieceHeld(len(piece))))
				if !ok {
					return "timeout"
				}
				held = g
				told := s.tell(ctx, &fetchWord{re: re, piece: append([]byte(nil), piece...)})
				held.Return()
				if !told {
					return "timeout"
				}
				rest = rest[len(piece):]
			}
		}
		switch {
		case errors.Is(err, io.EOF):
			if !head() {
				return "timeout"
			}
			return ""
		case err != nil:
			return transportCode(err, false)
		}
	}
}

// transportCode is a transport failure's name, the one a guest's words
// carry: a close or reset of the connection, at once, after the request or
// within the answer, closed; any other errno its own name, lowercased
// (errnoName); a connect or a TLS handshake past its bound connect_timeout,
// a read past the node's timeout timeout; and a malformed answer, a head
// past its bound or a TLS failure http_error.
func transportCode(err error, connecting bool) string {
	var errno syscall.Errno
	if errors.As(err, &errno) {
		switch errno {
		case syscall.ECONNRESET, syscall.EPIPE:
			return "closed"
		}
		if name, ok := errnoName[errno]; ok {
			return name
		}
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		if connecting {
			return "connect_timeout"
		}
		return "timeout"
	}
	var tlsErr tls.AlertError
	var recordErr tls.RecordHeaderError
	var certErr *tls.CertificateVerificationError
	switch {
	case errors.As(err, &tlsErr), errors.As(err, &recordErr), errors.As(err, &certErr):
		return "http_error"
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF), errors.Is(err, net.ErrClosed), closedBeforeAnswer(err):
		return "closed"
	}
	return "http_error"
}

// closedBeforeAnswer is whether err is net/http's word for a connection the
// server closed before the answer's first byte: its readLoopPeekFailLocked
// answers an EOF there as errServerClosedIdle, undecorated, which wraps no
// EOF and is not exported, so it is known by its words. A fresh connection,
// as every fetch's is, is never asked again on it.
func closedBeforeAnswer(err error) bool {
	for ; err != nil; err = errors.Unwrap(err) {
		if err.Error() == "http: server closed idle connection" {
			return true
		}
	}
	return false
}

// socketBuffers sets a connection's receive and send buffers each to half
// what it reads at a time, which Linux reports doubled: the kernel queues
// at most about one read of what the peer sent and the service has not
// read.
func socketBuffers(bytes int) func(string, string, syscall.RawConn) error {
	return func(_, _ string, raw syscall.RawConn) error {
		return raw.Control(func(fd uintptr) {
			_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_RCVBUF, bytes)
			_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_SNDBUF, bytes)
		})
	}
}

var headerName = regexp.MustCompile(`\A[!#$%&'*+\-.^_` + "`" + `|~0-9A-Za-z]+\z`)

// responseHeaders are the answer's headers a frame can carry, by name: the
// answer's own header set, each name lowercased, sorted by name, a name's
// values in the order they came, with transfer-encoding, which Go's client
// takes out of it, put back. A name that is an HTTP token of 1 to 256 bytes
// and a value of at most 8,192 bytes of UTF-8 without control characters
// but tab, the first 128 of them; one that is not is left out rather than
// sent.
func responseHeaders(resp *http.Response) [][2]string {
	values := map[string][]string{}
	for name, v := range resp.Header {
		lower := strings.ToLower(name)
		values[lower] = append(values[lower], v...)
	}
	if len(resp.TransferEncoding) > 0 {
		values["transfer-encoding"] = append(values["transfer-encoding"], strings.Join(resp.TransferEncoding, ", "))
	}
	names := make([]string, 0, len(values))
	for name := range values {
		names = append(names, name)
	}
	sort.Strings(names)
	out := [][2]string{}
	for _, name := range names {
		for _, value := range values[name] {
			if len(name) < 1 || len(name) > runnerwire.MaxHeaderNameBytes || !headerName.MatchString(name) ||
				len(value) > runnerwire.MaxHeaderValueBytes || !utf8.ValidString(value) || controls(value) {
				continue
			}
			out = append(out, [2]string{name, value})
			if len(out) == runnerwire.MaxHeaders {
				return out
			}
		}
	}
	return out
}

func controls(v string) bool {
	for i := 0; i < len(v); i++ {
		if c := v[i]; (c < 0x20 && c != '\t') || c == 0x7f {
			return true
		}
	}
	return false
}

// attachedFetch is an attached fetch's worker: CYFR's host call
// attached_fetch, composed, sealed and signed under the attempt's keys,
// presenting as the runner, asked once of the opening that started it; the
// home makes the request with the connection's credential, which
// nothing here holds, and takes the rate itself. Its answer is relayed
// unopened: CYFR's refusal before admission as one attached_refusal, or an
// admitted request's frames one at a time, each asked for under the count
// once the runner's credit covers it and held until the relay has written it
// whole. A call never sent ends uncertain, as one whose answer never came
// does: no code tells a runner it was not sent.
func (s *relayState) attachedFetch(ctx context.Context, re uint64, b *bound, req network.AttachedRequest) string {
	plain, err := wirejson.Write(workerwire.RequestBody("attached_fetch", req.Args()))
	if err != nil {
		return "lost"
	}
	fields := s.callFields(b)
	sealed, err := workerauth.SealCall(b.sealKey, workerauth.Body, fields, plain)
	if err != nil {
		return "lost"
	}
	header, err := workerauth.HostCallHeader(b.callKey, fields, []byte(sealed))
	if err != nil {
		return "lost"
	}
	dctx, cancel := context.WithDeadline(ctx, deadlineOf(b))
	defer cancel()
	reply, err := b.opening.Open(dctx, "attached_fetch", header, []byte(sealed))
	if err != nil {
		// No status reached the service: what CYFR did is unknown.
		return "uncertain"
	}
	defer reply.Close()
	if reply.Status != http.StatusOK {
		return "lost"
	}
	// An admitted request's frames come as they do, so nobody can say how
	// long they are; a refusal says.
	if reply.Bytes == nil {
		return s.attachedFrames(ctx, dctx, re, b, reply)
	}
	return s.attachedRefused(ctx, dctx, re, b, reply, header)
}

// attachedFrames hands the relay an admitted answer's frames, each whole,
// their bodies within the attempt's max_response_size. A frame waits for the
// runner's credit to cover it before its room is asked, and what the count
// gave it is held until the relay has written it, and given back on every
// path, the worker's failure among them.
func (s *relayState) attachedFrames(ctx, dctx context.Context, re uint64, b *bound, reply *stream.Reply) string {
	var held *count.Grant
	defer func() { held.Return() }()
	buf := make([]byte, fetchReadBytes)
	var pending []byte
	var total uint64
	for {
		n, err := reply.Body.Read(buf)
		if n > 0 {
			if dctx.Err() != nil {
				return "timeout"
			}
			frames, rest, split := workerauth.SplitFrames(append(pending, buf[:n]...))
			if split != nil {
				return "bad_frame"
			}
			pending = append([]byte(nil), rest...)
			for _, frame := range frames {
				total += uint64(workerauth.FrameBodyBytes(frame))
				if total > b.limits.MaxResponseSize {
					return "response_too_large"
				}
				if _, ok := s.credited(dctx, re, uint64(len(frame))); !ok {
					return "timeout"
				}
				g, ok := s.room(dctx, b, int64(runnerwire.Held(len(frame), 1)))
				if !ok {
					return "timeout"
				}
				held = g
				told := s.tell(ctx, &fetchWord{re: re, frame: append([]byte(nil), frame...)})
				held.Return()
				if !told {
					return "timeout"
				}
			}
		}
		switch {
		case errors.Is(err, io.EOF):
			if len(pending) > 0 {
				return "bad_frame"
			}
			return ""
		case dctx.Err() != nil:
			return "timeout"
		case err != nil:
			return "http_error"
		}
	}
}

// attachedRefused hands the relay CYFR's refusal of an attached request,
// read whole within the answer bound; its room is asked once, with its
// first piece in hand, for the whole of it, and no room by the deadline
// ends the fetch timeout.
func (s *relayState) attachedRefused(ctx, dctx context.Context, re uint64, b *bound, reply *stream.Reply, header string) string {
	r := bufio.NewReader(io.LimitReader(reply.Body, hostapi.MaxAnswerBytes+1))
	var g *count.Grant
	if _, err := r.Peek(1); err == nil {
		var ok bool
		if g, ok = s.room(dctx, b, int64(runnerwire.RefusalHeld(int(declared(reply))))); !ok {
			return "timeout"
		}
	} else if !errors.Is(err, io.EOF) {
		if dctx.Err() != nil {
			return "timeout"
		}
		return "http_error"
	}
	defer g.Return()
	body, err := io.ReadAll(r)
	switch {
	case len(body) > hostapi.MaxAnswerBytes:
		return "uncertain"
	case err != nil && dctx.Err() != nil:
		return "timeout"
	case err != nil:
		return "http_error"
	}
	if !s.tell(ctx, &fetchWord{re: re, refusal: &attachedRefusal{header: header, body: body}}) {
		return "timeout"
	}
	return ""
}
