// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package listener

import (
	"bufio"
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"
)

// answered is one answer read off a connection.
type answered struct {
	status int
	close  bool
	body   string
}

// serve serves h on a loopback listener of the test's, and answers its
// address.
func serve(t *testing.T, h http.HandlerFunc) string {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := NewServer(h, stdlog.New(io.Discard, "", 0))
	go func() { _ = srv.Serve(Accepting(ln)) }()
	t.Cleanup(func() { _ = srv.Close() })
	return ln.Addr().String()
}

// raw writes request on a new connection to addr, and reads one answer.
func raw(t *testing.T, addr, request string) (answered, error) {
	t.Helper()
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	go func() { _, _ = c.Write([]byte(request)) }()
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		return answered{}, err
	}
	b, _ := io.ReadAll(resp.Body)
	return answered{status: resp.StatusCode, close: resp.Close, body: string(b)}, nil
}

// The server waits ReadTimeout for a request's head and for a
// connection's next request, bounds the head at MaxHeaderBytes and what is
// written from each head on by AnswerTimeout, and lets the handler answer every
// request: the values a role's listener is made with (no test waits out 60 s).
func TestTheListenersServerIsMadeWithItsHeadsAndIdleWaitsAndItsHeadsBound(t *testing.T) {
	srv := NewServer(nil, nil)
	if srv.ReadHeaderTimeout != 60*time.Second || srv.IdleTimeout != 60*time.Second || srv.ReadTimeout != 0 ||
		srv.WriteTimeout != 15*time.Second || srv.MaxHeaderBytes != 510_000 || !srv.DisableGeneralOptionsHandler {
		t.Fatalf("the server is made with %+v", srv)
	}
	if ReadTimeout != 60*time.Second || BodyTimeout != 15*time.Second || AnswerTimeout != 15*time.Second {
		t.Fatalf("the timings are %v, %v and %v", ReadTimeout, BodyTimeout, AnswerTimeout)
	}
}

// An h2c preface is closed with nothing written, and any other request is
// the handler's; a route is the path as the request spells it, its query
// apart.
func TestAPrefaceIsClosedUnansweredAndARouteIsItsPathAsSpelled(t *testing.T) {
	addr := serve(t, func(w http.ResponseWriter, r *http.Request) {
		if Preface(w, r) {
			return
		}
		_, _ = io.WriteString(w, Route(r))
	})
	for request, route := range map[string]string{
		"GET /a/b?c=d HTTP/1.1\r\nHost: l\r\n\r\n":   "/a/b",
		"GET /a//b/ HTTP/1.1\r\nHost: l\r\n\r\n":     "/a//b/",
		"GET /a/%62?x HTTP/1.1\r\nHost: l\r\n\r\n":   "/a/%62",
		"OPTIONS * HTTP/1.1\r\nHost: l\r\n\r\n":      "*",
		"POST /pool?? HTTP/1.1\r\nHost: l\r\n\r\n":   "/pool",
		"GET /x HTTP/1.1\r\nHost: l\r\nA: b\r\n\r\n": "/x",
	} {
		if a, err := raw(t, addr, request); err != nil || a.status != 200 || a.body != route {
			t.Errorf("%q: answered %+v, %v; want the route %q", request, a, err, route)
		}
	}
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.Write(append([]byte("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"), 0, 0, 0, 4, 0, 0, 0, 0, 0)); err != nil {
		t.Fatal(err)
	}
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	n, err := c.Read(make([]byte, 64))
	var ne net.Error
	if n != 0 || err == nil || errors.As(err, &ne) && ne.Timeout() {
		t.Fatalf("the h2c preface was answered %d bytes, %v", n, err)
	}
}

// A request's auth header is its one x-cyfr-auth header: none, or two, is
// none.
func TestARequestsAuthHeaderIsItsOneHeader(t *testing.T) {
	addr := serve(t, func(w http.ResponseWriter, r *http.Request) {
		header, ok := AuthHeader(r)
		fmt.Fprintf(w, "%v %s", ok, header)
	})
	for headers, want := range map[string]string{
		"":                      "false ",
		"X-Cyfr-Auth: v1 a\r\n": "true v1 a",
		"x-cyfr-auth: v1 a\r\nx-cyfr-auth: b\r\n": "false ",
		"x-cyfr-auth: \r\n":                       "true ",
	} {
		if a, err := raw(t, addr, "POST / HTTP/1.1\r\nHost: l\r\n"+headers+"Content-Length: 0\r\n\r\n"); err != nil || a.body != want {
			t.Errorf("%q: read %+v, %v; want %q", headers, a, err, want)
		}
	}
}

// A body within its bound is read whole, declared or chunked; one that
// declares more is refused by its length with none of it read; one that
// declares none and runs past the bound as it is read is over once a byte past it
// is read; and one whose framing breaks cannot be read.
func TestABodyIsReadWithinItsBoundOrRefusedByItsLengthOrAsItRunsPast(t *testing.T) {
	const max = 16
	addr := serve(t, func(w http.ResponseWriter, r *http.Request) {
		body, err := ReadBody(context.Background(), w, r, max)
		switch {
		case errors.Is(err, ErrDeclared) && r.URL.Path == "/left":
			// It reads on, to show every byte left.
			left, _ := io.ReadAll(r.Body)
			fmt.Fprintf(w, "declared past, %q left", left)
		case errors.Is(err, ErrDeclared):
			w.Header().Set("Connection", "close")
			_, _ = io.WriteString(w, "declared past")
			CloseAfter(w)
		case errors.Is(err, ErrOver):
			w.Header().Set("Connection", "close")
			_, _ = io.WriteString(w, "read past")
			Drain(w, r, max)
		case err != nil:
			w.Header().Set("Connection", "close")
			_, _ = io.WriteString(w, "unread")
		default:
			fmt.Fprintf(w, "read %q", body)
		}
	})
	chunked := func(body string) string {
		return fmt.Sprintf("Transfer-Encoding: chunked\r\n\r\n%x\r\n%s\r\n0\r\n\r\n", len(body), body)
	}
	at := strings.Repeat("b", max)
	past := fmt.Sprintf("Content-Length: %d\r\n\r\n%sx", max+1, at)
	for _, c := range []struct {
		why, framing, want string
		closes             bool
		path               string
	}{
		{"a declared body within its bound", "Content-Length: 4\r\n\r\nbody", `read "body"`, false, ""},
		{"a declared body at its bound", fmt.Sprintf("Content-Length: %d\r\n\r\n%s", max, at), `read "` + at + `"`, false, ""},
		{"a chunked body at its bound", chunked(at), `read "` + at + `"`, false, ""},
		{"a declared length past the bound, none of it sent", fmt.Sprintf("Content-Length: %d\r\n\r\n", max+1), "declared past", true, ""},
		{"a chunked body past the bound", chunked(at + "x"), "read past", true, ""},
		{"a chunk that does not parse", "Transfer-Encoding: chunked\r\n\r\nnot a chunk\r\n", "unread", true, ""},
		{"a declared length past the bound, every byte of it left unread", past, `declared past, "` + at + `x" left`, false, "/left"},
	} {
		a, err := raw(t, addr, "POST "+cmp.Or(c.path, "/")+" HTTP/1.1\r\nHost: l\r\n"+c.framing)
		if err != nil || a.body != c.want || a.close != c.closes {
			t.Errorf("%s: answered %+v, %v; want %q (closes %v)", c.why, a, err, c.want, c.closes)
		}
	}
}

// A body past its bound is refused, then what its client still sends of
// it is read and dropped before the connection closes: a client that
// writes its whole body before it reads its answer reads the refusal and
// a clean close, never a reset.
func TestADrainedRefusalIsReadByAClientThatWritesItsWholeBodyFirst(t *testing.T) {
	const max = 64 << 10
	addr := serve(t, func(w http.ResponseWriter, r *http.Request) {
		if _, err := ReadBody(context.Background(), w, r, max); errors.Is(err, ErrOver) {
			w.Header().Set("Connection", "close")
			w.Header().Set("Content-Length", "7")
			_, _ = io.WriteString(w, "refused")
			Drain(w, r, max)
		}
	})
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := fmt.Fprintf(c, "POST / HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: chunked\r\n\r\n%x\r\n", 2*max); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Write([]byte(strings.Repeat("x", 2*max) + "\r\n0\r\n\r\n")); err != nil {
		t.Fatalf("the body was not all taken: %v", err)
	}
	br := bufio.NewReader(c)
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		t.Fatalf("no answer: %v", err)
	}
	b, _ := io.ReadAll(resp.Body)
	if string(b) != "refused" || !resp.Close {
		t.Fatalf("answered %q (closes %v)", b, resp.Close)
	}
	if n, err := br.Read(make([]byte, 1)); n != 0 || err != io.EOF {
		t.Fatalf("the connection ended %d bytes, %v; want a clean close", n, err)
	}
}

// A request's whole body must arrive within BodyTimeout of its head: one
// trickled a byte a second is not read on for as long as its sender keeps
// on.
func TestABodyThatDoesNotArriveWholeWithinItsTimeIsNotReadOn(t *testing.T) {
	t.Parallel()
	addr := serve(t, func(w http.ResponseWriter, r *http.Request) {
		if body, err := ReadBody(context.Background(), w, r, 1024); err == nil {
			t.Errorf("a trickled body was read: %q", body)
		}
		w.Header().Set("Connection", "close")
		_ = Answer(context.Background(), w, http.StatusRequestTimeout, "text/plain", nil)
	})
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	body := strings.Repeat("x", 60)
	if _, err := fmt.Fprintf(c, "POST / HTTP/1.1\r\nHost: role\r\nContent-Length: %d\r\n\r\n", len(body)); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	go func() {
		for i := range len(body) {
			if _, err := c.Write([]byte(body[i : i+1])); err != nil {
				return
			}
			time.Sleep(time.Second) // sleep-ok: a sender trickling its body a byte a second
		}
	}()
	_ = c.SetReadDeadline(time.Now().Add(BodyTimeout + 20*time.Second))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	took := time.Since(start)
	if err != nil {
		t.Fatalf("no answer: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusRequestTimeout || took < BodyTimeout-time.Second || took > BodyTimeout+5*time.Second {
		t.Fatalf("answered %d after %v", resp.StatusCode, took)
	}
}
