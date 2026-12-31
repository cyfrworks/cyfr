// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/netip"
	"net/textproto"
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
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/network"
	"github.com/cyfr/locus/keeper/internal/wire/pinned"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// pinnedFetch is a pinned fetch's worker beside the relay: the rate, then
// CYFR's decision on the request as it leaves, then the connect to the
// address CYFR just answered, whose answer reaches the relay a head and
// then one piece at a time, each once the runner's credit covers it, in the
// relay's turn. It answers how the fetch ended, "" for an answer read whole.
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
	return s.connect(ctx, re, b, req, pin, ip)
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

// headConn is an upstream's connection that ends as its answer's heads come to more than
// fetchHeadBytes in memory: their text, and headerHolds for each of their lines, the
// status line and the empty one that ends a head among them. It hands
// on one head and no byte behind it, so that whoever reads them says which was the last:
// after an interim one (1xx) another comes, and is counted with it.
type headConn struct {
	net.Conn
	held int64
	line int    // how long the line is that comes, its end apart
	over bool   // a head came whole, and none is known to follow
	next []byte // what came behind it
}

// headerHolds is what a header read holds beside its text at the most: its place in a map,
// its list and the two texts' own (at most 119 bytes measured).
const headerHolds = 128

var errLongHead = errors.New("runtime: an answer's heads are past what they may hold")

func (c *headConn) Read(p []byte) (int, error) {
	if len(c.next) == 0 && c.over {
		return c.Conn.Read(p)
	}
	n := copy(p, c.next)
	c.next = c.next[n:]
	if n == 0 {
		// Into what it is asked with: one that waits holds nothing for it.
		var err error
		if n, err = c.Conn.Read(p[:min(len(p), headReadBytes)]); n == 0 {
			return 0, err
		}
	}
	if !c.over {
		whole := c.takes(p[:n])
		if c.held > fetchHeadBytes {
			return 0, errLongHead
		}
		if whole < n {
			c.next = append(append([]byte(nil), p[whole:n]...), c.next...)
			n = whole
		}
	}
	if len(c.next) == 0 {
		c.next = nil
	}
	return n, nil
}

// takes counts b to the end of its head, or all of it, and answers how much that is.
func (c *headConn) takes(b []byte) int {
	for i, char := range b {
		c.held++
		switch char {
		case '\r':
		case '\n':
			c.held += headerHolds
			if c.line == 0 {
				c.over = true
				return i + 1
			}
			c.line = 0
		default:
			c.line++
		}
	}
	return len(b)
}

// interim is that the head that came was an interim one: another comes.
func (c *headConn) interim() { c.over = false }

// connect makes the request to exactly the pinned address, with the pin's
// host for TLS and as the one Host, over HTTP/1, within the node's timeout
// a read and the connect limit for its connect. Its target is the guest's
// path and query as written, or nothing is sent at all.
func (s *relayState) connect(ctx context.Context, re uint64, b *bound, req pinnedRequest, pin pinned.Pin, ip netip.Addr) string {
	target, ok := requestTarget(req.path, req.query)
	if !ok {
		return "http_error"
	}
	timeout := max(min(nodeTimeout(b), time.Until(deadlineOf(b))), time.Millisecond)
	connectTimeout := min(time.Duration(network.ConnectTimeoutMs)*time.Millisecond, timeout)
	host := unbracket(pin.Host)
	address := netip.AddrPortFrom(ip.WithZone(""), uint16(pin.Port)).String()
	var connectFailed atomic.Bool
	var heads *headConn
	dial := func(ctx context.Context) (net.Conn, error) {
		d := net.Dialer{Timeout: connectTimeout, Control: socketBuffers(req.socket)}
		c, err := d.DialContext(ctx, "tcp", address)
		if err != nil {
			connectFailed.Store(true)
			return nil, err
		}
		raw, err := c.(*net.TCPConn).SyscallConn()
		if err != nil {
			connectFailed.Store(true)
			_ = c.Close()
			return nil, err
		}
		req.sends.goesTo(raw)
		conn := &upstreamConn{Conn: c, idle: timeout}
		if pin.Scheme != "https" {
			heads = &headConn{Conn: conn}
			return heads, nil
		}
		t := secures(conn, host, req.buffer)
		if err := t.handshakes(ctx, s.p.Shared.handshakes, b.opening.Home, connectTimeout); err != nil {
			connectFailed.Store(true)
			_ = c.Close()
			return nil, err
		}
		heads = &headConn{Conn: t}
		return heads, nil
	}
	above := req.buffer
	if pin.Scheme == "https" {
		above = headReadBytes
	}
	transport := &http.Transport{
		Proxy:                  nil,
		DialContext:            func(ctx context.Context, _, _ string) (net.Conn, error) { return dial(ctx) },
		DialTLSContext:         func(ctx context.Context, _, _ string) (net.Conn, error) { return dial(ctx) },
		DisableKeepAlives:      true,
		DisableCompression:     true,
		TLSNextProto:           map[string]func(string, *tls.Conn) http.RoundTripper{},
		MaxResponseHeaderBytes: fetchHeadBytes,
		ReadBufferSize:         above,
		WriteBufferSize:        headReadBytes,
	}
	defer transport.CloseIdleConnections()
	var body io.Reader = http.NoBody
	if req.sends.length > 0 {
		body = req.sends
	}
	var request *http.Request
	// The transport keeps the request for as long as its answer is read, and reads
	// its headers no more once they are written.
	written := httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{WroteHeaders: func() { clear(request.Header) },
		// It is told on the goroutine that reads the connection, before that reads on.
		Got1xxResponse: func(int, textproto.MIMEHeader) error { heads.interim(); return nil },
		WroteRequest: func(wrote httptrace.WroteRequestInfo) {
			if wrote.Err == nil {
				go req.sends.waits()
			}
		}})
	request, err := http.NewRequestWithContext(written, req.method, pin.Scheme+"://"+address+"/", body)
	if err != nil {
		return "http_error"
	}
	request.ContentLength = req.sends.length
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
	for _, h := range req.sends.headers {
		request.Header.Add(h[0], h[1])
	}
	req.sends.headers = nil
	if request.Header.Get("User-Agent") == "" {
		// No user agent of the service's own: the request is the guest's.
		request.Header["User-Agent"] = []string{""}
	}
	resp, err := transport.RoundTrip(request)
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
	return s.answered(ctx, re, b, resp, req.reads)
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
// answer's end where it has no body, and then its body a piece at a time,
// each within the attempt's max_response_size: an answer that fails
// before its first body byte hands on no head. Once the runner's credit covers a
// piece, some of the body is waited for, in a buffer of so many bytes since a
// body's framing and its encryption hide what is there, and the piece is taken from
// it in the relay's turn. A guest that reads nothing leaves the rest with its
// upstream.
func (s *relayState) answered(ctx context.Context, re uint64, b *bound, resp *http.Response, reads int) string {
	dctx, cancel := context.WithDeadline(ctx, deadlineOf(b))
	defer cancel()
	// What a frame carries of its head is kept, and no more, for as long as its body takes
	// to come.
	head := &fetchHead{status: resp.StatusCode, headers: responseHeaders(resp)}
	resp.Header = nil
	ahead := bufio.NewReaderSize(resp.Body, reads)
	var total uint64
	for {
		credit, ok := s.credited(dctx, re, 1)
		if !ok {
			return "timeout"
		}
		_, ended := ahead.Peek(1)
		if ended != nil && !errors.Is(ended, io.EOF) {
			return transportCode(ended, false)
		}
		resp.Trailer = nil // no frame carries it
		end := "timeout"   // where the turn never comes, or nobody takes what is told
		told := false
		s.inTurn(dctx, func() {
			if head != nil {
				if !s.tell(&fetchWord{re: re, head: head}) {
					return
				}
				head = nil
			}
			n := min(credit, uint64(ahead.Buffered()))
			if total += n; total > b.limits.MaxResponseSize {
				end = "response_too_large"
				return
			}
			if n > 0 {
				piece := make([]byte, n)
				_, _ = ahead.Read(piece)
				told = s.tell(&fetchWord{re: re, piece: piece})
			} else {
				end = ""
			}
		})
		if !told {
			return end
		}
	}
}

// transportCode is a transport failure's name, the one a guest's words
// carry: a close or reset of the connection, at once, after the request or
// within the answer, closed, and so is one that was made and is refused or
// reached no more, which the kernel can say of one the request went out on:
// econnrefused, ehostunreach and enetunreach are only of one that was never
// made, so that nothing was sent; any other errno its own name, lowercased
// (errnoName); a connect or a TLS handshake past its bound connect_timeout,
// a read past the node's timeout timeout; a head past fetchHeadBytes
// in memory response_headers_too_large; and a malformed answer or a TLS failure http_error.
func transportCode(err error, connecting bool) string {
	var errno syscall.Errno
	if errors.As(err, &errno) {
		switch errno {
		case syscall.ECONNRESET, syscall.EPIPE:
			return "closed"
		case syscall.ECONNREFUSED, syscall.EHOSTUNREACH, syscall.ENETUNREACH:
			if !connecting {
				return "closed"
			}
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
	case errors.Is(err, errLongHead):
		return "response_headers_too_large"
	case errors.As(err, &tlsErr), errors.As(err, &recordErr), errors.As(err, &certErr):
		return "http_error"
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF), errors.Is(err, net.ErrClosed), closedBeforeAnswer(err):
		return "closed"
	case strings.Contains(err.Error(), "server response headers exceeded"):
		// net/http's own words, which have no error of theirs.
		return "response_headers_too_large"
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

// socketBuffers asks for a connection's receive and send buffers of bytes each,
// which Linux doubles for what it keeps beside them: the most the kernel queues of
// what the peer sent and the service has not read, or the other way about.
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
// unopened, in pieces: CYFR's refusal before admission, or an admitted request's
// frames one at a time. A call
// never sent ends uncertain, as one whose answer never came
// does: no code tells a runner it was not sent.
func (s *relayState) attachedFetch(ctx context.Context, re uint64, b *bound, req *network.AttachedRequest, room *request) string {
	plain, err := wirejson.Write(workerwire.RequestBody("attached_fetch", req.Args()))
	req.Headers, req.Body = nil, nil // they are in the call, which is let go of once it was sent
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
	reply, err := b.opening.Open(dctx, "attached_fetch", header, &stream.Question{Body: []byte(sealed), Went: func() { room.goes(nil) }, Sent: room.gone})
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
		return s.attachedFrames(dctx, re, b, reply)
	}
	return s.attachedRefused(dctx, re, reply, header)
}

// attachedFrames hands the relay an admitted answer's frames, their bodies within
// the attempt's max_response_size. A frame is taken once its length came and the
// runner's credit covers all of it: so a guest that reads nothing leaves it with its
// home.
func (s *relayState) attachedFrames(dctx context.Context, re uint64, b *bound, reply *stream.Reply) string {
	failed := func(err error) string {
		switch {
		case dctx.Err() != nil:
			return "timeout"
		case errors.Is(err, errUntold):
			return "timeout"
		case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
			return "bad_frame"
		}
		return "http_error"
	}
	var total uint64
	for {
		var head [workerauth.FrameHeadBytes]byte
		if _, err := io.ReadFull(reply.Body, head[:]); errors.Is(err, io.EOF) {
			return ""
		} else if err != nil {
			return failed(err)
		}
		n, err := workerauth.FrameBytes(head)
		if err != nil {
			return "bad_frame"
		}
		if _, ok := s.credited(dctx, re, uint64(n)); !ok {
			return "timeout"
		}
		begins, tooLarge := true, false
		err = s.passes(dctx, reply.Body, uint64(n), func(piece []byte, left uint64) bool {
			if begins {
				total += uint64(workerauth.FrameBodyBytes(piece[0], n))
				begins, tooLarge = false, total > b.limits.MaxResponseSize
			}
			return !tooLarge && s.tell(&fetchWord{re: re, frame: piece, left: left})
		})
		switch {
		case tooLarge:
			return "response_too_large"
		case err != nil:
			return failed(err)
		}
	}
}

// attachedRefused hands the relay CYFR's refusal of an attached request, its call's
// header with the first piece.
func (s *relayState) attachedRefused(dctx context.Context, re uint64, reply *stream.Reply, header string) string {
	if n := *reply.Bytes; n == 0 || n > smallAnswer {
		return "uncertain"
	}
	err := s.passes(dctx, reply.Body, *reply.Bytes, func(piece []byte, left uint64) bool {
		told := s.tell(&fetchWord{re: re, refusal: &attachedRefusal{header: header, body: piece}, left: left})
		header = ""
		return told
	})
	switch {
	case err == nil:
		return ""
	case dctx.Err() != nil, errors.Is(err, errUntold):
		return "timeout"
	}
	return "http_error"
}
