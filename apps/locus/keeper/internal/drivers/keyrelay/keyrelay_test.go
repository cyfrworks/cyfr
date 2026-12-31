// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keyrelay

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// holder is one a test plays: what it is told, line by line.
type holder struct {
	mu     sync.Mutex
	bodies map[string][]byte
	told   chan string
	asked  chan Request
	closed bool
}

func (h *holder) say(line string) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closed {
		return io.ErrClosedPipe
	}
	h.told <- line
	return nil
}

func (h *holder) Request(r Request) error {
	if err := h.say("request " + r.ID); err != nil {
		return err
	}
	h.asked <- r
	return nil
}

func (h *holder) Body(id string, data []byte) error {
	h.mu.Lock()
	h.bodies[id] = append(h.bodies[id], data...)
	h.mu.Unlock()
	return h.say(fmt.Sprintf("body %s %d", id, len(data)))
}

func (h *holder) More(id string, n int) error { return h.say(fmt.Sprintf("more %s %d", id, n)) }
func (h *holder) Dropped(id string) error     { return h.say("dropped " + id) }

// goes has it take nothing more, as one that is no longer spoken to.
func (h *holder) goes() {
	h.mu.Lock()
	h.closed = true
	h.mu.Unlock()
}

func (h *holder) hears(t *testing.T, want string) {
	t.Helper()
	select {
	case got := <-h.told:
		if got != want {
			t.Fatalf("the holder is told %q, not %q", got, want)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("the holder is told nothing, not %q", want)
	}
}

func (h *holder) quiet(t *testing.T) {
	t.Helper()
	select {
	case got := <-h.told:
		t.Fatalf("the holder is told %q", got)
	case <-time.After(50 * time.Millisecond):
	}
}

var bounds = Bounds{Request: 1 << 20, Piece: 1000, Requests: 2, Headers: func(h []Header) bool { return len(h) < 10 }}

func listening(t *testing.T, providers ...string) (*Relay, *holder) {
	t.Helper()
	h := &holder{bodies: map[string][]byte{}, told: make(chan string, 10_000), asked: make(chan Request, 100)}
	r, err := Listen(providers, h, bounds)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.Close)
	return r, h
}

type came struct {
	status  int
	headers http.Header
	body    string
	err     error
}

// asks sends one request as a program would, and answers what came of it.
func asks(req *http.Request) <-chan came {
	done := make(chan came, 1)
	go func() {
		client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		resp, err := client.Do(req)
		if err != nil {
			done <- came{err: err}
			return
		}
		defer resp.Body.Close()
		body, err := io.ReadAll(resp.Body)
		done <- came{resp.StatusCode, resp.Header, string(body), err}
	}()
	return done
}

func asking(t *testing.T, method, url, body string, headers ...string) *http.Request {
	t.Helper()
	req, err := http.NewRequest(method, url, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < len(headers); i += 2 {
		req.Header.Add(headers[i], headers[i+1])
	}
	return req
}

func within(t *testing.T, done <-chan came) came {
	t.Helper()
	select {
	case c := <-done:
		return c
	case <-time.After(5 * time.Second):
		t.Fatal("the program is answered nothing")
		return came{}
	}
}

// It listens on the loopback address and no other, each provider under a token
// of its own that no other process has.
func TestItListensOnTheLoopbackAloneUnderATokenOfEachProvider(t *testing.T) {
	r, _ := listening(t, "anthropic", "openai")
	other, _ := listening(t, "anthropic")
	host, _, err := net.SplitHostPort(r.host)
	if err != nil || !net.ParseIP(host).IsLoopback() {
		t.Fatalf("it listens at %s", r.host)
	}
	keys := r.Keys()
	if len(keys) != 2 || keys[0].Provider != "anthropic" || keys[1].Provider != "openai" {
		t.Fatalf("a key for each provider, in their order: %v", keys)
	}
	seen := map[string]bool{}
	for _, k := range append(keys, other.Keys()...) {
		if len(k.Token) != 64 || seen[k.Token] {
			t.Fatalf("a token of 32 random bytes, each once: %q", k.Token)
		}
		seen[k.Token] = true
	}
}

// Whoever names no token, or another's, is turned away before the holder
// hears of it, and so is one who came by another name.
func TestNobodyWithoutTheTokenIsPassedOn(t *testing.T) {
	r, h := listening(t, "anthropic")
	k := r.Keys()[0]
	other, _ := listening(t, "anthropic")
	theirs := other.Keys()[0].Token
	for name, c := range map[string]struct {
		req    *http.Request
		status int
	}{
		"no token":                 {asking(t, "POST", k.Base+"/v1/messages", "{}"), 401},
		"a wrong bearer":           {asking(t, "POST", k.Base+"/v1/messages", "{}", "Authorization", "Bearer "+theirs), 401},
		"a wrong key":              {asking(t, "POST", k.Base+"/v1/messages", "{}", "X-Api-Key", theirs), 401},
		"a wrong token in a path":  {asking(t, "POST", k.Base+"/"+theirs+"/v1/messages", "{}"), 401},
		"the start of the token":   {asking(t, "POST", k.Base+"/v1/messages", "{}", "X-Api-Key", k.Token[:63]), 401},
		"a token in a query":       {asking(t, "POST", k.Base+"/v1/messages?x-api-key="+k.Token, "{}"), 401},
		"a socket":                 {asking(t, "GET", k.At()+"/responses", "", "Connection", "Upgrade", "Upgrade", "websocket"), 426},
		"a method of no model's":   {asking(t, "DELETE", k.At()+"/v1/files/1", ""), 405},
		"more headers than it may": {asking(t, "GET", k.At()+"/v1/models", "", slices.Repeat([]string{"X-A", "b"}, 12)...), 431},
	} {
		if got := within(t, asks(c.req)); got.status != c.status {
			t.Errorf("%s is answered %d, not %d (%v)", name, got.status, c.status, got.err)
		}
	}
	rebound := asking(t, "GET", k.At()+"/v1/models", "")
	rebound.Host = "evil.example"
	if got := within(t, asks(rebound)); got.status != 421 {
		t.Errorf("one by another name is answered %d", got.status)
	}
	h.quiet(t)
}

// A request goes with what the program said of it and none of what names the
// token or the connection, its body as the holder asks for it, and its answer
// comes as it comes.
func TestARequestIsPassedOnAndAnsweredAsItComes(t *testing.T) {
	r, h := listening(t, "anthropic", "openai")
	keys := r.Keys()
	body := strings.Repeat("x", 2500)
	done := asks(asking(t, "POST", keys[0].Base+"/v1/messages?beta=true", body,
		"Authorization", "Bearer "+keys[0].Token, "X-Api-Key", keys[0].Token, "Cookie", "a=b", "Accept-Encoding", "gzip", "Range", "bytes=0-1",
		"Anthropic-Version", "2023-06-01", "Anthropic-Beta", "a", "Anthropic-Beta", "b"))
	h.hears(t, "request r1")
	asked := <-h.asked
	slices.SortFunc(asked.Headers, func(a, b Header) int { return strings.Compare(a.Name+a.Value, b.Name+b.Value) })
	want := []Header{{"anthropic-beta", "a"}, {"anthropic-beta", "b"}, {"anthropic-version", "2023-06-01"}, {"user-agent", "Go-http-client/1.1"}}
	if asked.Provider != "anthropic" || asked.Method != "POST" || asked.Path != "/v1/messages?beta=true" || asked.Bytes != len(body) || !slices.Equal(asked.Headers, want) {
		t.Fatalf("the holder is told %+v", asked)
	}
	h.hears(t, fmt.Sprintf("more r1 %d", window))
	h.quiet(t)
	for _, step := range []struct {
		more int
		told []string
	}{{10, []string{"body r1 10"}}, {1490, []string{"body r1 1000", "body r1 490"}}, {5000, []string{"body r1 1000"}}} {
		if err := r.More("r1", step.more); err != nil {
			t.Fatal(err)
		}
		for _, told := range step.told {
			h.hears(t, told)
		}
	}
	h.quiet(t)
	if string(h.bodies["r1"]) != body {
		t.Fatal("the body goes whole, in its order")
	}
	if err := r.Response("r1", 200, []Header{{"content-type", "text/event-stream"}, {"content-length", "3"}, {"set-cookie", "a=b"}, {"request-id", "q"}}); err != nil {
		t.Fatal(err)
	}
	for _, piece := range []string{"data: 1\n\n", "data: 2\n\n"} {
		if err := r.Body("r1", []byte(piece)); err != nil {
			t.Fatal(err)
		}
		h.hears(t, fmt.Sprintf("more r1 %d", len(piece)))
	}
	if err := r.Over("r1", ""); err != nil {
		t.Fatal(err)
	}
	got := within(t, done)
	if got.err != nil || got.status != 200 || got.body != "data: 1\n\ndata: 2\n\n" || got.headers.Get("Request-Id") != "q" || got.headers.Get("Set-Cookie") != "" {
		t.Fatalf("the program is answered %+v", got)
	}
	// By the address that names the token, for the other provider.
	done = asks(asking(t, "GET", keys[1].At()+"/models?limit=2", ""))
	h.hears(t, "request r2")
	if asked := <-h.asked; asked.Provider != "openai" || asked.Path != "/models?limit=2" || asked.Bytes != 0 {
		t.Fatalf("the holder is told %+v", asked)
	}
	if err := errors.Join(r.Response("r2", 404, nil), r.Body("r2", []byte("no")), r.Over("r2", "")); err != nil {
		t.Fatal(err)
	}
	if got := within(t, done); got.status != 404 || got.body != "no" {
		t.Fatalf("a provider's error is an answer like any other: %+v", got)
	}
}

// What came to nothing is an error the program shows its person, and an answer
// that broke off is never taken for a whole one.
func TestWhatCameToNothingIsSaid(t *testing.T) {
	r, h := listening(t, "openai")
	at := r.Keys()[0].At()
	for n, why := range []string{Refused, Unfit, Busy, Unreached, Broken} {
		done := asks(asking(t, "POST", at+"/responses", "{}"))
		id := name(n + 1)
		h.hears(t, "request "+id)
		h.hears(t, fmt.Sprintf("more %s %d", id, window))
		if err := r.Over(id, why); err != nil {
			t.Fatal(err)
		}
		if got := within(t, done); got.status != words[why].status || !strings.Contains(got.body, words[why].message) {
			t.Errorf("%s is answered %+v", why, got)
		}
	}
	done := asks(asking(t, "POST", at+"/responses", "{}"))
	h.hears(t, "request r6")
	if err := errors.Join(r.Response("r6", 200, nil), r.Body("r6", []byte("half")), r.Over("r6", Broken)); err != nil {
		t.Fatal(err)
	}
	if got := within(t, done); got.err == nil {
		t.Fatalf("a part is taken for the whole: %+v", got)
	}
}

// A holder that goes in the middle of a request leaves its answer broken off
// as well, whichever way its bytes went, and one that had not begun an error.
func TestAnAnswerBreaksOffWithItsHolder(t *testing.T) {
	for name, c := range map[string]struct {
		begun bool
		next  func(r *Relay) error
	}{
		"as more of the answer is asked for": {true, func(r *Relay) error { return r.Body("r1", []byte("half")) }},
		"as more of the request is given":    {true, func(r *Relay) error { return r.More("r1", 1) }},
		"before there is an answer":          {false, func(r *Relay) error { return r.More("r1", 1) }},
	} {
		r, h := listening(t, "openai")
		done := asks(asking(t, "POST", r.Keys()[0].At()+"/responses", "{}"))
		h.hears(t, "request r1")
		h.hears(t, fmt.Sprintf("more r1 %d", window))
		if c.begun {
			if err := errors.Join(r.Response("r1", 200, nil), r.Body("r1", []byte("a "))); err != nil {
				t.Fatal(err)
			}
			h.hears(t, "more r1 2")
		}
		h.goes()
		if err := c.next(r); err != nil {
			t.Fatal(err)
		}
		got := within(t, done)
		if c.begun && got.err == nil {
			t.Errorf("%s, a part is taken for the whole: %+v", name, got)
		}
		if !c.begun && got.status != words[Unreached].status {
			t.Errorf("%s, it is answered %+v", name, got)
		}
	}
}

// A program that waits no longer has its request dropped, and what was on its
// way for it is passed over.
func TestARequestNobodyWaitsForIsDropped(t *testing.T) {
	r, h := listening(t, "openai")
	gone, leave := context.WithCancel(context.Background())
	done := asks(asking(t, "POST", r.Keys()[0].At()+"/responses", "{}").WithContext(gone))
	h.hears(t, "request r1")
	h.hears(t, fmt.Sprintf("more r1 %d", window))
	leave()
	h.hears(t, "dropped r1")
	within(t, done)
	for i := 0; i < 100; i++ {
		if q, _ := r.of("r1"); q == nil {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := errors.Join(r.More("r1", 5), r.Response("r1", 200, nil), r.Body("r1", []byte("late")), r.Over("r1", "")); err != nil {
		t.Fatalf("what is on its way is no fault: %v", err)
	}
	h.quiet(t)
}

// The holder is held to what was asked for and to the order of an answer.
func TestALineOutOfTurnIsNoLine(t *testing.T) {
	r, h := listening(t, "openai")
	for _, id := range []string{"r1", "r0", "r-1", "r01", "x", "r1x", ""} {
		if r.More(id, 1) == nil {
			t.Errorf("%q was never asked", id)
		}
	}
	at := r.Keys()[0].At()
	begin := func(id string) {
		asks(asking(t, "POST", at+"/responses", "{}"))
		h.hears(t, "request "+id)
		h.hears(t, fmt.Sprintf("more %s %d", id, window))
	}
	begin("r1")
	if r.Body("r1", []byte("x")) == nil {
		t.Error("a body before its head")
	}
	begin("r2")
	if r.Over("r2", "") == nil {
		t.Error("a whole answer with no head")
	}
	r2, h2 := listening(t, "openai")
	asks(asking(t, "POST", r2.Keys()[0].At()+"/responses", "{}"))
	h2.hears(t, "request r1")
	if err := r2.Response("r1", 200, nil); err != nil {
		t.Fatal(err)
	}
	if r2.Response("r1", 200, nil) == nil {
		t.Error("two heads")
	}
	if r2.Body("r1", bytes.Repeat([]byte("x"), window+1)) == nil {
		t.Error("more than was asked for")
	}
}

// So many go on at once, and the next waits for its turn; a body past its
// bound goes nowhere.
func TestItIsHeldToItsBounds(t *testing.T) {
	r, h := listening(t, "openai")
	at := r.Keys()[0].At()
	var done []<-chan came
	for range bounds.Requests + 1 {
		done = append(done, asks(asking(t, "POST", at+"/responses", "{}")))
	}
	for range 2 * bounds.Requests {
		<-h.told
	}
	h.quiet(t)
	if err := r.Over("r1", Busy); err != nil {
		t.Fatal(err)
	}
	h.hears(t, "request r3")
	h.hears(t, fmt.Sprintf("more r3 %d", window))
	if err := errors.Join(r.Over("r2", Busy), r.Over("r3", Busy)); err != nil {
		t.Fatal(err)
	}
	for _, d := range done {
		if got := within(t, d); got.status != 503 {
			t.Errorf("each is answered: %+v", got)
		}
	}
	if got := within(t, asks(asking(t, "POST", at+"/responses", strings.Repeat("x", bounds.Request+1)))); got.status != 413 {
		t.Errorf("a body past the bound is answered %d (%v)", got.status, got.err)
	}
	h.quiet(t)
}

// Closed, it lets go of everything at once.
func TestClosedItLetsGoOfEverything(t *testing.T) {
	r, h := listening(t, "openai")
	k := r.Keys()[0]
	done := asks(asking(t, "POST", k.At()+"/responses", "{}"))
	h.hears(t, "request r1")
	r.Close()
	if got := within(t, done); got.err == nil {
		t.Fatalf("a request goes on: %+v", got)
	}
	if got := within(t, asks(asking(t, "GET", k.At()+"/models", ""))); got.err == nil {
		t.Fatalf("it listens still: %+v", got)
	}
}
