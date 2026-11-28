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
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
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
// then one piece at a time, each asked for under the count and waiting
// until the relay has written it under the runner's credit. It answers how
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
	readBytes, grant := s.readAhead()
	defer grant.Return()
	return s.connect(ctx, re, b, req, pin, ip, readBytes)
}

// upstreamConn is a fetch's connection: each read waits at most idle, the
// node's timeout, so an upstream that stops answering ends the fetch
// timeout, while a read the fetch does not make, waiting on the runner's
// credit, waits on nothing; and it keeps the answer's head as it came, its
// headers in their order.
type upstreamConn struct {
	net.Conn
	idle time.Duration
	head *headCapture
}

func (c *upstreamConn) Read(p []byte) (int, error) {
	_ = c.Conn.SetReadDeadline(time.Now().Add(c.idle))
	n, err := c.Conn.Read(p)
	c.head.add(p[:n])
	return n, err
}

// headCapture keeps the bytes of an answer's last head, its interim heads
// passed over, up to the head's bound and its status line.
type headCapture struct {
	mu   sync.Mutex
	buf  []byte
	done bool
	head []byte
}

func (h *headCapture) add(p []byte) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for !h.done && len(p) > 0 {
		h.buf = append(h.buf, p...)
		p = nil
		end := bytes.Index(h.buf, []byte("\r\n\r\n"))
		if end < 0 {
			if int64(len(h.buf)) > fetchHeadBytes+8192 {
				h.done = true
			}
			return
		}
		head, rest := h.buf[:end], h.buf[end+4:]
		if isInterim(head) {
			h.buf = nil
			p = append([]byte(nil), rest...)
			continue
		}
		h.head, h.done, h.buf = head, true, nil
	}
}

func (h *headCapture) get() []byte {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.head
}

func isInterim(head []byte) bool {
	line, _, _ := bytes.Cut(head, []byte("\r\n"))
	fields := bytes.Fields(line)
	return len(fields) >= 2 && len(fields[1]) == 3 && fields[1][0] == '1'
}

// connect makes the request to exactly the pinned address, with the pin's
// host for TLS and as the one Host, over HTTP/1, within the node's timeout
// a read and the connect limit for its connect.
func (s *relayState) connect(ctx context.Context, re uint64, b *bound, req pinnedRequest, pin pinned.Pin, ip netip.Addr, readBytes int) string {
	timeout := max(min(nodeTimeout(b), time.Until(deadlineOf(b))), time.Millisecond)
	connectTimeout := min(time.Duration(network.ConnectTimeoutMs)*time.Millisecond, timeout)
	host := unbracket(pin.Host)
	address := netip.AddrPortFrom(ip.WithZone(""), uint16(pin.Port)).String()
	capture := &headCapture{}
	var connectFailed atomic.Bool
	dial := func(ctx context.Context) (net.Conn, error) {
		d := net.Dialer{Timeout: connectTimeout, Control: socketBuffers(readBytes / 2)}
		c, err := d.DialContext(ctx, "tcp", address)
		if err != nil {
			connectFailed.Store(true)
			return nil, err
		}
		conn := &upstreamConn{Conn: c, idle: timeout, head: capture}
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
	request, err := http.NewRequestWithContext(ctx, req.method, req.url, body)
	if err != nil {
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
	return s.answered(ctx, re, b, resp, capture, readBytes)
}

// answered hands the relay an answer's head, then its body a read at a
// time, each piece within the attempt's max_response_size.
func (s *relayState) answered(ctx context.Context, re uint64, b *bound, resp *http.Response, capture *headCapture, readBytes int) string {
	dctx, cancel := context.WithDeadline(ctx, deadlineOf(b))
	defer cancel()
	headers := responseHeaders(resp, capture.get())
	g, ok := s.p.Options.Count.Ask(dctx, int64(runnerwire.HeadHeld(headers)))
	if !ok {
		return "timeout"
	}
	told := s.tell(ctx, &fetchWord{re: re, head: &fetchHead{status: resp.StatusCode, headers: headers}})
	g.Return()
	if !told {
		return "timeout"
	}
	buf := make([]byte, readBytes)
	var total uint64
	for {
		n, err := resp.Body.Read(buf)
		if n > 0 {
			total += uint64(n)
			if total > b.limits.MaxResponseSize {
				return "response_too_large"
			}
			g, ok := s.p.Options.Count.AskLeaving(dctx, int64(runnerwire.PieceHeld(n)), int64(runnerwire.AnswerRoom))
			if !ok {
				return "timeout"
			}
			told := s.tell(ctx, &fetchWord{re: re, piece: append([]byte(nil), buf[:n]...)})
			g.Return()
			if !told {
				return "timeout"
			}
		}
		switch {
		case errors.Is(err, io.EOF):
			return ""
		case err != nil:
			return transportCode(err, false)
		}
	}
}

// transportCode is a transport failure's name, as the Elixir service names
// the same failure (Mint's reason through Req): a connect or a TLS
// handshake past its bound connect_timeout, a read past the node's timeout
// timeout, a connection refused econnrefused, an address that cannot be
// reached by its own errno's name, any close or reset of the connection,
// at once, after the request or within the answer, closed; and a malformed
// answer, a head past its bound or a TLS failure http_error.
func transportCode(err error, connecting bool) string {
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		if connecting {
			return "connect_timeout"
		}
		return "timeout"
	}
	for errno, name := range unreachable {
		if errors.Is(err, errno) {
			return name
		}
	}
	var tlsErr tls.AlertError
	var recordErr tls.RecordHeaderError
	var certErr *tls.CertificateVerificationError
	switch {
	case errors.As(err, &tlsErr), errors.As(err, &recordErr), errors.As(err, &certErr):
		return "http_error"
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF), errors.Is(err, syscall.ECONNRESET),
		errors.Is(err, syscall.EPIPE), errors.Is(err, net.ErrClosed):
		return "closed"
	}
	return "http_error"
}

// unreachable are the errnos a connect meets that the Elixir service names
// by their own names.
var unreachable = map[syscall.Errno]string{
	syscall.ECONNREFUSED:  "econnrefused",
	syscall.EHOSTUNREACH:  "ehostunreach",
	syscall.ENETUNREACH:   "enetunreach",
	syscall.EADDRNOTAVAIL: "eaddrnotavail",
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

// responseHeaders are the answer's headers a frame can carry, as the
// answer gave them, in their order, each name lowercased: a name that is an
// HTTP token of 1 to 256 bytes and a value of at most 8,192 bytes of UTF-8
// without control characters but tab, the first 128 of them; one that is
// not is left out rather than sent. Without the head's bytes (one past the
// capture's bound) they are the parsed answer's, by name.
func responseHeaders(resp *http.Response, head []byte) [][2]string {
	var all [][2]string
	if head != nil {
		all = headLines(head)
	} else {
		names := make([]string, 0, len(resp.Header))
		for name := range resp.Header {
			names = append(names, name)
		}
		sort.Strings(names)
		for _, name := range names {
			for _, v := range resp.Header[name] {
				all = append(all, [2]string{name, v})
			}
		}
	}
	out := [][2]string{}
	for _, h := range all {
		name, value := strings.ToLower(h[0]), h[1]
		if len(name) < 1 || len(name) > runnerwire.MaxHeaderNameBytes || !headerName.MatchString(name) ||
			len(value) > runnerwire.MaxHeaderValueBytes || !utf8.ValidString(value) || controls(value) {
			continue
		}
		out = append(out, [2]string{name, value})
		if len(out) == runnerwire.MaxHeaders {
			break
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

// headLines are a head's header lines, name and value, the value's
// surrounding whitespace trimmed and a folded line joined to the one before.
func headLines(head []byte) [][2]string {
	var out [][2]string
	sc := bufio.NewScanner(bytes.NewReader(head))
	sc.Buffer(make([]byte, 0, 64*1024), len(head)+1)
	first := true
	for sc.Scan() {
		line := strings.TrimSuffix(sc.Text(), "\r")
		if first {
			first = false
			continue
		}
		if line != "" && (line[0] == ' ' || line[0] == '\t') && len(out) > 0 {
			out[len(out)-1][1] += " " + strings.TrimSpace(line)
			continue
		}
		name, value, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		out = append(out, [2]string{name, strings.Trim(value, " \t")})
	}
	return out
}

// attachedFetch is an attached fetch's worker: CYFR's host call
// attached_fetch, composed, sealed and signed under the attempt's keys,
// presenting as the runner, posted once to the member the assignment
// names; CYFR makes the request with the connection's credential, which
// nothing here holds, and takes the rate itself. Its answer is relayed
// unopened: CYFR's refusal before admission as one attached_refusal, or an
// admitted request's frames one at a time, each asked for under the count
// and waiting until the relay has written it whole under the runner's
// credit. A call never sent ends uncertain, as one whose answer never came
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
	resp, err := s.p.Options.Host.Open(dctx, b.hostURL, "attached_fetch", header, []byte(sealed))
	if err != nil {
		// No status reached the service: what CYFR did is unknown.
		return "uncertain"
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "lost"
	}
	if hostapi.Frames(resp.Header.Values("Content-Type")) {
		return s.attachedFrames(ctx, dctx, re, b, resp)
	}
	return s.attachedRefused(ctx, dctx, re, resp, header)
}

// attachedFrames hands the relay an admitted answer's frames, each whole,
// their bodies within the attempt's max_response_size.
func (s *relayState) attachedFrames(ctx, dctx context.Context, re uint64, b *bound, resp *http.Response) string {
	buf := make([]byte, fetchReadBytes)
	var pending []byte
	var total uint64
	for {
		n, err := resp.Body.Read(buf)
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
				g, ok := s.p.Options.Count.AskLeaving(dctx, int64(runnerwire.Held(len(frame), 1)), int64(runnerwire.AnswerRoom))
				if !ok {
					return "timeout"
				}
				told := s.tell(ctx, &fetchWord{re: re, frame: append([]byte(nil), frame...)})
				g.Return()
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
func (s *relayState) attachedRefused(ctx, dctx context.Context, re uint64, resp *http.Response, header string) string {
	max := int64(hostapi.MaxAnswerBytes)
	r := bufio.NewReader(io.LimitReader(resp.Body, max+1))
	var g *Grant
	if _, err := r.Peek(1); err == nil {
		declared := max
		if resp.ContentLength >= 1 && resp.ContentLength <= max {
			declared = resp.ContentLength
		}
		var ok bool
		if g, ok = s.p.Options.Count.Ask(dctx, int64(runnerwire.RefusalHeld(int(declared)))); !ok {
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
	case int64(len(body)) > max:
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
