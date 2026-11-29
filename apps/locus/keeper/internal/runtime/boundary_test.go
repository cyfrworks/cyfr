// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
)

// A pinned fetch at its boundary with the upstream, each case as the Elixir
// relay meets it (measured on Locus.Runtime.Relay and Mint 1.11; the
// probes' records are under /var/tmp/cyfr/native/n3/).

// rawUpstream is an upstream that speaks raw HTTP: it records each
// request's head as it came and answers it with answer, then closes, or,
// for an answer past a stall mark, holds the connection open after it.
type rawUpstream struct {
	port int
	mu   sync.Mutex
	seen []string
}

// stall, ending an answer, holds the connection open after what came before
// it until the test ends.
const stall = "\x00stall"

func serveRaw(t *testing.T, answer string, over *tls.Config) *rawUpstream {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	if over != nil {
		ln = tls.NewListener(ln, over)
	}
	done := make(chan struct{})
	t.Cleanup(func() { close(done); _ = ln.Close() })
	u := &rawUpstream{port: ln.Addr().(*net.TCPAddr).Port}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				r := bufio.NewReader(c)
				var head strings.Builder
				for {
					line, err := r.ReadString('\n')
					head.WriteString(line)
					if err != nil || line == "\r\n" {
						break
					}
				}
				u.mu.Lock()
				u.seen = append(u.seen, head.String())
				u.mu.Unlock()
				text, stalls := strings.CutSuffix(answer, stall)
				_, _ = io.WriteString(c, text)
				if stalls {
					<-done
				}
			}()
		}
	}()
	return u
}

func (u *rawUpstream) requests() []string {
	u.mu.Lock()
	defer u.mu.Unlock()
	return append([]string(nil), u.seen...)
}

func (u *rawUpstream) url(scheme, path string) string {
	return scheme + "://api.test:" + strconv.Itoa(u.port) + path
}

// fetchRaw fetches path from an upstream answering answer, and answers how
// the fetch went and what the upstream saw.
func fetchRaw(t *testing.T, answer, path string, options ...func(*runtimetest.AttemptOptions)) (fetched, []string) {
	t.Helper()
	u := serveRaw(t, answer, nil)
	r := newFetchRig(t, options...)
	got := r.read(r.fetch(r.pin(u.url("http", "/"), "fetch", ""), "GET", path, nil, nil), true)
	return got, u.requests()
}

func joined(headers [][2]string) string {
	var out []string
	for _, h := range headers {
		out = append(out, h[0]+": "+h[1])
	}
	return strings.Join(out, ", ")
}

// An answer's headers reach the runner by name, a name's values in the
// order they came, as the Elixir relay's client keeps them: whatever order
// the upstream wrote them in, with transfer-encoding, which Go's client
// takes out, put back. A connection header naming close is not given: Go's
// client takes it out and keeps nothing of it, where Elixir gives it (a
// stated difference).
func TestAnAnswersHeadersComeByNameAsTheElixirRelayGivesThem(t *testing.T) {
	for _, c := range []struct{ name, answer, want, body string }{
		{"in any order", "HTTP/1.1 200 OK\r\nzeta: 1\r\nalpha: 2\r\nMid: 3\r\nalpha: 4\r\ncontent-length: 2\r\n\r\nok",
			"alpha: 2, alpha: 4, content-length: 2, mid: 3, zeta: 1", "ok"},
		{"chunked", "HTTP/1.1 200 OK\r\nzeta: 1\r\ntransfer-encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n",
			"transfer-encoding: chunked, zeta: 1", "ok"},
		{"with connection: close", "HTTP/1.1 200 OK\r\nz-first: 1\r\na-second: 2\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
			"a-second: 2, content-length: 2, z-first: 1", "ok"},
	} {
		got, _ := fetchRaw(t, c.answer, "/")
		if got.end != "" || got.status != 200 || joined(got.headers) != c.want || string(got.body) != c.body {
			t.Errorf("%s: ended %q, %d, headers %q, body %q; want %q", c.name, got.end, got.status, joined(got.headers), got.body, c.want)
		}
	}
}

// The head goes to the runner with the answer's first body byte, or at its
// end where it has none: an answer that closes, gives a bad first chunk or
// stalls past the node's timeout before any body byte ends as the Elixir
// relay ends it, and no head is told, so the runner's http.request event
// reads as Elixir's.
func TestAnAnswersHeadIsToldWithItsFirstBodyByte(t *testing.T) {
	timeout := func(o *runtimetest.AttemptOptions) {
		o.Limits = map[string]any{"timeout": "1s"}
		o.Timeout = time.Minute
	}
	for _, c := range []struct {
		name, answer, end string
		status            int
		options           []func(*runtimetest.AttemptOptions)
	}{
		{"closed before its body", "HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\n", "closed", 0, nil},
		{"a bad first chunk", "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\nzz\r\nok\r\n0\r\n\r\n", "http_error", 0, nil},
		{"stalled before its body", "HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\n" + stall, "timeout", 0,
			[]func(*runtimetest.AttemptOptions){timeout}},
		{"no body", "HTTP/1.1 204 No Content\r\n\r\n", "", 204, nil},
		{"closed within its body", "HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nabc", "closed", 200, nil},
	} {
		got, _ := fetchRaw(t, c.answer, "/", c.options...)
		if got.end != c.end || got.status != c.status {
			t.Errorf("%s: ended %q with a head of %d; want %q and %d", c.name, got.end, got.status, c.end, c.status)
		}
	}
}

// A request's target is the guest's path and query as written, sent as it
// is or not at all: one Mint refuses as invalid_request_target ends the
// fetch http_error with nothing sent, in the path and the query alike
// (/var/tmp/cyfr/native/n3/probes-b2/mint_targets.out, Mint 1.11). A
// fragment is no part of it, nor an empty query's mark; a path that begins
// with two slashes is sent as written, where the Elixir relay takes its
// first segment for an authority and drops it (a stated difference).
func TestARequestsTargetIsSentAsWrittenOrNotAtAll(t *testing.T) {
	ok := "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"
	for _, path := range []string{`/a"b`, "/a{b}", "/a}b", "/a|b", `/a\b`, "/a^b", "/a`b", "/a<b>", "/%zz", "/a%2", "/a%", "/%g0",
		`/q?x="y"`, "/q?x={y}", "/q?x=%", "/q?x=%4", "/q?x=%zz", "/q?x=|"} {
		got, seen := fetchRaw(t, ok, path)
		if got.end != "http_error" || len(seen) != 0 {
			t.Errorf("%s: ended %q, the upstream saw %q", path, got.end, seen)
		}
	}
	for path, target := range map[string]string{
		"/a%2Fb": "/a%2Fb", "/a%41%7e%7E": "/a%41%7e%7E", "/!$&'()*+,;=:@[]~_-.": "/!$&'()*+,;=:@[]~_-.",
		"/q?a=1&b=[2]&c=:@/?": "/q?a=1&b=[2]&c=:@/?", "/a#frag": "/a", "//evil.test/x": "//evil.test/x", "/q?": "/q",
		"/a?x=1#f": "/a?x=1",
	} {
		got, seen := fetchRaw(t, ok, path)
		if got.end != "" || len(seen) != 1 || !strings.HasPrefix(seen[0], "GET "+target+" HTTP/1.1\r\n") {
			t.Errorf("%s: ended %q, the upstream saw %q; want the target %s", path, got.end, seen, target)
		}
	}
}

// Answers the Elixir relay reads otherwise: a status line of another major
// version than 1 ends the fetch http_error, as Mint refuses it
// (invalid_status_line). Two are stated differences, each held here as Go
// does it: a length beside chunked transfer encoding is read chunked, as the
// RFC says, where Elixir ends the fetch http_error; a 101 with no upgrade is
// answered 101 with no body, where Elixir relays the bytes after it.
func TestAnswersTheElixirRelayReadsOtherwise(t *testing.T) {
	for _, c := range []struct {
		name, answer, end, body string
		status                  int
	}{
		{"HTTP/2.0", "HTTP/2.0 200 OK\r\ncontent-length: 2\r\n\r\nok", "http_error", "", 0},
		{"HTTP/1.0", "HTTP/1.0 200 OK\r\ncontent-length: 2\r\n\r\nok", "", "ok", 200},
		{"a length and chunked", "HTTP/1.1 200 OK\r\ncontent-length: 2\r\ntransfer-encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n", "", "ok", 200},
		{"a 101 with no upgrade", "HTTP/1.1 101 Switching Protocols\r\n\r\nRAWBYTES", "", "", 101},
	} {
		got, _ := fetchRaw(t, c.answer, "/")
		if got.end != c.end || got.status != c.status || string(got.body) != c.body {
			t.Errorf("%s: ended %q, %d, body %q; want %q, %d, %q", c.name, got.end, got.status, got.body, c.end, c.status, c.body)
		}
	}
}

// A socket's error is named as the Elixir relay names it, any errno by its
// own name lowercased, a close or a reset closed, and an error that is no
// errno as before.
func TestASocketsErrorIsNamedByItsErrno(t *testing.T) {
	op := func(err error) error {
		return &net.OpError{Op: "dial", Net: "tcp", Err: os.NewSyscallError("connect", err)}
	}
	for err, want := range map[error]string{
		op(syscall.ECONNREFUSED): "econnrefused", op(syscall.EACCES): "eacces", op(syscall.ENETUNREACH): "enetunreach",
		op(syscall.EHOSTDOWN): "ehostdown", op(syscall.ETIMEDOUT): "etimedout", op(syscall.ECONNRESET): "closed",
		op(syscall.EPIPE): "closed", io.ErrUnexpectedEOF: "closed", errors.New("malformed"): "http_error",
		// net/http's words for a connection closed before the answer's
		// first byte, as its client hands them on.
		&url.Error{Op: "Get", URL: "http://api.test/", Err: errors.New("http: server closed idle connection")}: "closed",
	} {
		if got := transportCode(err, false); got != want {
			t.Errorf("%v is named %q; want %q", err, got, want)
		}
	}
	// A pin to an address no route reaches, on this host and on the pull
	// request's runners alike: the kernel's own errno.
	r := newFetchRig(t)
	r.host.Pins(map[string]string{"api.test": "224.0.0.1"}, time.Minute)
	if got := r.read(r.fetch(r.pin("http://api.test:80/x", "fetch", ""), "GET", "/x", nil, nil), true); got.end != "enetunreach" {
		t.Errorf("a pin to a multicast address ended %q", got.end)
	}
}

// The service's own call meeting a host that speaks another version of the
// wire is logged in Locus.Runtime.HostClient's words, the one sign an
// operator has of the mismatch; the fetch ends as one whose rate was not
// taken.
func TestAnOwnCallMeetingAnotherVersionIsLogged(t *testing.T) {
	up := serveUpstream(t, reached)
	r := newFetchRig(t)
	pin := r.pin(up.url("/x"), "fetch", "")
	r.host.Answer("take_rate", runtimetest.Status(400, []byte(`{"error":"unknown_version","v":4}`)))
	if got := r.read(r.fetch(pin, "GET", "/x", nil, nil), true); got.end != "rate_limited" {
		t.Fatalf("ended %q", got.end)
	}
	want := fmt.Sprintf("runner %s: take_rate was refused: the host speaks another version of the wire", relayRunner)
	if !r.log.has(want) {
		t.Fatalf("the log: %v", r.log.all())
	}
}

// A guest's path never puts another host on the request line, whatever it
// begins with: the target goes out in origin form, as written, its first
// byte a slash, and an upstream routes it by the Host the pin names. Read
// as the raw request line, and at a Go server, which routes an absolute
// target by the host it names.
func TestATargetNeverNamesAnotherHost(t *testing.T) {
	routed := serveUpstream(t, func(w http.ResponseWriter, req *http.Request) {
		_, _ = io.WriteString(w, req.Host+" "+req.RequestURI)
	})
	for _, path := range []string{"////evil.test/x", "/////evil.test/x", "//x//evil.test/p", "//evil.test/x", "//evil.test:80/x?y=1"} {
		got, seen := fetchRaw(t, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok", path)
		if got.end != "" || len(seen) != 1 || !strings.HasPrefix(seen[0], "GET "+path+" HTTP/1.1\r\nHost: api.test:") {
			t.Errorf("%s: ended %q, the upstream saw %q", path, got.end, seen)
		}
		r := newFetchRig(t)
		at := r.read(r.fetch(r.pin(routed.url("/"), "fetch", ""), "GET", path, nil, nil), true)
		if want := "api.test:" + strconv.Itoa(routed.port) + " " + path; at.end != "" || string(at.body) != want {
			t.Errorf("%s: a Go server routed it as %q, ended %q; want %q", path, at.body, at.end, want)
		}
	}
}

// Every target the check passes goes out as the guest wrote it, and every
// other is refused before the dial: a table of targets drawn, from a fixed
// seed, from the bytes the check takes, with runs of slashes, dots, colons,
// at signs and percent pairs good and bad, each received at the upstream
// with a request line whose target is the guest's bytes in origin form and
// whose Host is the pinned host's, or refused with nothing sent.
func TestEveryTargetTheCheckPassesGoesOutAsWritten(t *testing.T) {
	const seed, count = 20261129, 1200
	rnd := rand.New(rand.NewPCG(seed, seed))
	plain := "!$&'()*+,-.0123456789:;=@ABCDEFGHIJKLMNOPQRSTUVWXYZ[]_abcdefghijklmnopqrstuvwxyz~"
	runs := []string{"/", "//", "////", ".", "..", "/./", "/../", ":", "::", "@", "@@", "%2F", "%2f", "%41", "%00", "%7e",
		"%zz", "%4", "%", "%g0", "?", "=", "&"}
	ok := "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"
	u := serveRaw(t, ok, nil)
	r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Timeout = 10 * time.Minute })
	sent, refused := 0, 0
	for i := range count {
		var b strings.Builder
		b.WriteByte('/')
		for n := rnd.IntN(12); n >= 0; n-- {
			if rnd.IntN(3) == 0 {
				b.WriteString(runs[rnd.IntN(len(runs))])
			} else {
				b.WriteByte(plain[rnd.IntN(len(plain))])
			}
		}
		path := b.String()
		if strings.HasSuffix(path, "?") {
			path += "q"
		}
		bad := false
		for j := 0; j < len(path); j++ {
			if path[j] == '%' {
				hex := func(c byte) bool { return strings.IndexByte("0123456789abcdefABCDEF", c) >= 0 }
				if j+2 >= len(path) || !hex(path[j+1]) || !hex(path[j+2]) {
					bad = true
					break
				}
				j += 2
			}
		}
		before := len(u.requests())
		got := r.read(r.fetch(r.pin(u.url("http", "/"), "fetch", ""), "GET", path, nil, nil), true)
		seen := u.requests()[before:]
		switch {
		case bad && (got.end != "http_error" || len(seen) != 0):
			t.Fatalf("target %d, %q: ended %q, the upstream saw %q; a bad percent pair is refused before the dial", i, path, got.end, seen)
		case bad:
			refused++
		case got.end != "" || len(seen) != 1 || !strings.HasPrefix(seen[0], "GET "+path+" HTTP/1.1\r\nHost: api.test:"+strconv.Itoa(u.port)+"\r\n"):
			t.Fatalf("target %d, %q: ended %q, the upstream saw %q", i, path, got.end, seen)
		default:
			sent++
		}
	}
	t.Logf("seed %d: %d targets, %d sent as written, %d refused", seed, count, sent, refused)
	if sent < count/2 || refused < count/20 {
		t.Fatalf("the table drew %d sent and %d refused of %d", sent, refused, count)
	}
}

// An upstream status no frame carries, outside 100 to 599, ends that fetch
// http_error and nothing else: a second fetch on the same relay completes.
// For 600 and more it is a stated difference: the Elixir relay ends there.
func TestAStatusOutsideItsRangeEndsItsFetchAlone(t *testing.T) {
	up := serveUpstream(t, reached)
	for _, status := range []string{"000", "099", "600", "999"} {
		bad := serveRaw(t, "HTTP/1.1 "+status+" Odd\r\ncontent-length: 2\r\n\r\nok", nil)
		r := newFetchRig(t)
		one := r.fetch(r.pin(bad.url("http", "/"), "fetch", ""), "GET", "/", nil, nil)
		two := r.fetch(r.pin(up.url("/two"), "fetch", ""), "GET", "/two", nil, nil)
		if got := r.read(one, true); got.end != "http_error" || got.status != 0 {
			t.Errorf("a status %s ended %q with a head of %d", status, got.end, got.status)
		}
		if got := r.read(two, true); got.end != "" || string(got.body) != "reached /two" {
			t.Errorf("beside a status %s a second fetch ended %q", status, got.end)
		}
	}
}

// Answers Go's client reads otherwise than the Elixir relay's, each a
// stated difference held as Go does it.
func TestAnswersGosClientReadsOtherwise(t *testing.T) {
	for _, c := range []struct{ name, answer, end, headers, body string }{
		{"gzip and chunked", "HTTP/1.1 200 OK\r\ntransfer-encoding: gzip, chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n", "http_error", "", ""},
		{"chunked twice", "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ntransfer-encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n", "http_error", "", ""},
		{"two equal lengths", "HTTP/1.1 200 OK\r\ncontent-length: 2\r\ncontent-length: 2\r\n\r\nok", "", "content-length: 2", "ok"},
		{"a space before a colon", "HTTP/1.1 200 OK\r\nx-odd : 1\r\ncontent-length: 2\r\n\r\nok", "", "content-length: 2", "ok"},
		{"Chunked", "HTTP/1.1 200 OK\r\nTransfer-Encoding: Chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n", "", "transfer-encoding: chunked", "ok"},
		{"HTTP/0.9", "ok, and no status line", "http_error", "", ""},
	} {
		got, _ := fetchRaw(t, c.answer, "/")
		if got.end != c.end || joined(got.headers) != c.headers || string(got.body) != c.body {
			t.Errorf("%s: ended %q, headers %q, body %q; want %q, %q, %q", c.name, got.end, joined(got.headers), got.body, c.end, c.headers, c.body)
		}
	}
}
