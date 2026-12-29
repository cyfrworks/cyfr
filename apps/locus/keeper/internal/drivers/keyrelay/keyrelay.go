// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package keyrelay is where a program asks a provider with a key it does not
// have. A brain driver whose program was given a provider's key is told the
// provider's name and nothing of the key. It listens here, on the loopback
// address alone, and has the program send what it asks of the provider to it
// under a token of its own. Each request is passed to the driver's holder, who
// decides whether it goes and where, has the key attached outside the machine
// the program runs on, and answers it (contracts/vectors/brain_wire.json).
//
// The token says which provider is asked, and that whoever asks is the
// program or something it started: any other process beside it, which can
// reach the same address, is turned away. It is made anew for each driver
// process, is good at this address alone and buys nothing anywhere else.
package keyrelay

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

// Why a request came to nothing, or its answer is not whole.
const (
	// Refused: the key may not be used, or not for this.
	Refused = "refused"
	// Unfit: no request the provider's key is for.
	Unfit = "unfit"
	// Busy: too much is asked at once.
	Busy = "busy"
	// Unreached: it did not get to the provider.
	Unreached = "unreached"
	// Broken: it may have got there, and no answer came, or no whole one.
	Broken = "broken"
)

// window is how much of an answer is asked for before the program has read
// what came: an answer is written to it as it comes, and one that reads
// nothing holds no more than this.
const window = 256 << 10

// Header is one header of a request or of its answer.
type Header struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

// Request is one request as the holder is told it.
type Request struct {
	ID, Provider, Method, Path string
	Headers                    []Header
	Bytes                      int
}

// Holder is who the requests go to. Each call is one line, written from any
// goroutine; an error of one is the end of the driver's output.
type Holder interface {
	Request(Request) error
	Body(id string, data []byte) error
	More(id string, bytes int) error
	Dropped(id string) error
}

// Bounds are what the wire holds a request to.
type Bounds struct {
	// Request and Piece are the bytes of a whole body and of one line's part of
	// it, and Requests how many go on at once.
	Request, Piece, Requests int
	// Headers says whether the wire carries these.
	Headers func([]Header) bool
}

// Key is how a program asks one provider.
type Key struct {
	Provider string
	// Base is the address it asks at when it can name Token in a header, as a
	// bearer or an `x-api-key`; At is the same address with the token in it,
	// for a program that names none.
	Base, Token string
}

// At is the address that names the token itself.
func (k Key) At() string { return k.Base + "/" + k.Token }

// ErrOutOfTurn is a line of the holder's for a request that was never made,
// or past what was asked for.
var ErrOutOfTurn = errors.New("a line for no request that takes it")

// Relay listens for one driver process.
type Relay struct {
	keys   []Key
	host   string
	holder Holder
	bounds Bounds
	server *http.Server
	slots  chan struct{}

	mu     sync.Mutex
	made   int
	open   map[string]*request
	closed bool
}

// request is one that goes on: what the holder said of it that its handler
// has not taken yet, and who is told when there is more.
type request struct {
	mu sync.Mutex
	// credit is how much more of its body the holder takes, and asked how much
	// more of the answer the program was said to take.
	credit, asked int
	answer        *answer
	pieces        [][]byte
	over          bool
	why           string
	stirred       chan struct{}
}

type answer struct {
	status  int
	headers []Header
}

func (q *request) says(what func() bool) bool {
	q.mu.Lock()
	ok := what()
	q.mu.Unlock()
	select {
	case q.stirred <- struct{}{}:
	default:
	}
	return ok
}

// Listen begins to listen for what a program asks `providers`.
func Listen(providers []string, holder Holder, bounds Bounds) (*Relay, error) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	at, ok := listener.Addr().(*net.TCPAddr)
	if !ok || !at.IP.IsLoopback() {
		_ = listener.Close()
		return nil, fmt.Errorf("it listens at %v, which is not the loopback address", listener.Addr())
	}
	r := &Relay{host: at.String(), holder: holder, bounds: bounds, slots: make(chan struct{}, bounds.Requests), open: map[string]*request{}}
	for _, provider := range providers {
		r.keys = append(r.keys, Key{Provider: provider, Base: "http://" + r.host, Token: token()})
	}
	r.server = &http.Server{Handler: r, ReadHeaderTimeout: 10 * time.Second, IdleTimeout: time.Minute, MaxHeaderBytes: 64 << 10}
	go func() { _ = r.server.Serve(listener) }()
	return r, nil
}

func token() string {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b)
}

// Keys are how the program asks each provider.
func (r *Relay) Keys() []Key { return append([]Key{}, r.keys...) }

// Close stops listening and lets go of every request.
func (r *Relay) Close() {
	r.mu.Lock()
	r.closed = true
	r.mu.Unlock()
	_ = r.server.Close()
}

// --- What the holder says ---

// of is the request `id`, nil for one that was let go of, whose lines still
// under way are passed over.
func (r *Relay) of(id string) (*request, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if q := r.open[id]; q != nil {
		return q, nil
	}
	var n int
	if _, err := fmt.Sscanf(id, "r%d", &n); err != nil || n < 1 || n > r.made || id != name(n) {
		return nil, ErrOutOfTurn
	}
	return nil, nil
}

func (r *Relay) tell(id string, what func(q *request) bool) error {
	q, err := r.of(id)
	if q == nil {
		return err
	}
	if !q.says(func() bool { return !q.over && what(q) }) {
		return ErrOutOfTurn
	}
	return nil
}

// More is that the holder takes so many more bytes of a request's body.
func (r *Relay) More(id string, bytes int) error {
	return r.tell(id, func(q *request) bool {
		q.credit = min(q.credit+max(bytes, 0), r.bounds.Request)
		return true
	})
}

// Response is the provider's status and headers.
func (r *Relay) Response(id string, status int, headers []Header) error {
	return r.tell(id, func(q *request) bool {
		if q.answer != nil {
			return false
		}
		q.answer = &answer{status, headers}
		return true
	})
}

// Body is the next of the provider's answer.
func (r *Relay) Body(id string, data []byte) error {
	return r.tell(id, func(q *request) bool {
		if q.answer == nil || q.asked < len(data) {
			return false
		}
		q.asked -= len(data)
		q.pieces = append(q.pieces, data)
		return true
	})
}

// Over is the end of a request: whole, or for `why`.
func (r *Relay) Over(id, why string) error {
	return r.tell(id, func(q *request) bool {
		if why == "" && q.answer == nil {
			return false
		}
		q.over, q.why = true, why
		return true
	})
}

// --- What the program asks ---

func name(n int) string { return fmt.Sprintf("r%d", n) }

// begins is a request under an id of its own.
func (r *Relay) begins() (string, *request) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		return "", nil
	}
	r.made++
	id, q := name(r.made), &request{asked: window, stirred: make(chan struct{}, 1)}
	r.open[id] = q
	return id, q
}

func (r *Relay) ends(id string) {
	r.mu.Lock()
	delete(r.open, id)
	r.mu.Unlock()
}

// asks is which provider a request is for and the path past its base
// address, by the token it names: in its path, or in the header a key goes
// in. Every token is looked at whole, so no time it takes says how near one
// came.
func (r *Relay) asks(q *http.Request) (provider, path string, ok bool) {
	named := func(given string) (string, bool) {
		var provider string
		for _, k := range r.keys {
			if subtle.ConstantTimeCompare([]byte(given), []byte(k.Token)) == 1 {
				provider = k.Provider
			}
		}
		return provider, provider != ""
	}
	path = q.RequestURI
	first, rest, _ := strings.Cut(strings.TrimPrefix(path, "/"), "/")
	if provider, ok := named(first); ok {
		return provider, "/" + rest, true
	}
	bearer, _ := strings.CutPrefix(q.Header.Get("Authorization"), "Bearer ")
	for _, given := range []string{bearer, q.Header.Get("X-Api-Key")} {
		if provider, ok := named(given); ok {
			return provider, path, true
		}
	}
	return "", "", false
}

// own are the headers of a request the provider is told: none that carries a
// credential, the token above all, none about this connection, and none that
// asks for an answer the key could not be found in.
func own(h http.Header) []Header {
	headers := []Header{}
	for name, values := range h {
		name = strings.ToLower(name)
		if notPassed[name] || strings.HasPrefix(name, "proxy-") || strings.HasPrefix(name, "sec-websocket-") {
			continue
		}
		for _, value := range values {
			headers = append(headers, Header{name, value})
		}
	}
	return headers
}

var notPassed = map[string]bool{
	"authorization": true, "x-api-key": true, "api-key": true, "cookie": true, "cookie2": true,
	"connection": true, "keep-alive": true, "te": true, "trailer": true, "transfer-encoding": true, "upgrade": true,
	"host": true, "content-length": true, "expect": true, "accept-encoding": true, "range": true, "if-range": true,
}

// notAnswered are the headers of an answer that are of the connection it came
// over, or would have the program keep something of the provider's.
var notAnswered = map[string]bool{
	"connection": true, "keep-alive": true, "te": true, "trailer": true, "transfer-encoding": true, "upgrade": true,
	"content-length": true, "set-cookie": true, "set-cookie2": true, "proxy-authenticate": true, "alt-svc": true,
}

// words are what the program is answered where a request came to nothing, in
// the shape both of the APIs it may speak have for an error.
var words = map[string]struct {
	status        int
	kind, message string
}{
	Refused:   {http.StatusForbidden, "permission_error", "CYFR did not let this key be used. Look at the program's keys and at your vault in CYFR."},
	Unfit:     {http.StatusNotFound, "not_found_error", "CYFR sends no such request with a provider's key."},
	Busy:      {http.StatusServiceUnavailable, "overloaded_error", "Too much is asked through CYFR at once. Try again."},
	Unreached: {http.StatusBadGateway, "api_error", "CYFR could not reach the provider."},
	Broken:    {http.StatusBadGateway, "api_error", "The provider's answer broke off."},
}

func say(w http.ResponseWriter, status int, kind, message string) {
	body, _ := json.Marshal(map[string]any{"type": "error", "error": map[string]any{"type": kind, "message": message}})
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

func fail(w http.ResponseWriter, why string) {
	said := words[why]
	say(w, said.status, said.kind, said.message)
}

// ServeHTTP passes one request of the program's on, and answers it.
func (r *Relay) ServeHTTP(w http.ResponseWriter, q *http.Request) {
	provider, path, ok := r.asks(q)
	switch {
	// A page a browser beside the program opened reaches this address under
	// another name.
	case q.Host != r.host || !strings.HasPrefix(q.RequestURI, "/"):
		say(w, http.StatusMisdirectedRequest, "invalid_request_error", "Nothing of that name is here.")
		return
	case !ok:
		say(w, http.StatusUnauthorized, "authentication_error", "This address is the program's alone.")
		return
	// Both programs that try a socket first ask plainly once they are told so.
	case q.Header.Get("Upgrade") != "":
		w.Header().Set("Upgrade", "HTTP/1.1")
		w.Header().Set("Connection", "Upgrade")
		say(w, http.StatusUpgradeRequired, "invalid_request_error", "Ask this without a WebSocket.")
		return
	case q.Method != http.MethodGet && q.Method != http.MethodPost:
		w.Header().Set("Allow", "GET, POST")
		say(w, http.StatusMethodNotAllowed, "invalid_request_error", "A provider is asked by GET and POST.")
		return
	}
	headers := own(q.Header)
	if !r.bounds.Headers(headers) {
		say(w, http.StatusRequestHeaderFieldsTooLarge, "invalid_request_error", "These headers are more, or other, than CYFR passes on.")
		return
	}
	select {
	case r.slots <- struct{}{}:
		defer func() { <-r.slots }()
	case <-q.Context().Done():
		return
	}
	// Whole, since the provider is told how long it is, and a program need not
	// say so.
	body, err := io.ReadAll(http.MaxBytesReader(w, q.Body, int64(r.bounds.Request)))
	if err != nil {
		var past *http.MaxBytesError
		if errors.As(err, &past) {
			say(w, http.StatusRequestEntityTooLarge, "request_too_large", "This request is larger than CYFR passes on.")
		}
		return
	}
	id, asked := r.begins()
	if asked == nil {
		fail(w, Unreached)
		return
	}
	defer r.ends(id)
	sent := r.holder.Request(Request{ID: id, Provider: provider, Method: q.Method, Path: path, Headers: headers, Bytes: len(body)})
	if sent == nil {
		sent = r.holder.More(id, window)
	}
	if sent != nil {
		fail(w, Unreached)
		return
	}
	r.answers(q.Context(), w, id, asked, body)
}

// answers gives the holder `body` as it asks for it, and the program the
// answer as it comes.
func (r *Relay) answers(gone context.Context, w http.ResponseWriter, id string, q *request, body []byte) {
	begun := false
	// broke ends a request whose answer did not come whole. The program is to
	// take neither a part of one for the whole, nor nothing for an answer.
	broke := func(why string) {
		if begun {
			panic(http.ErrAbortHandler)
		}
		fail(w, why)
	}
	for {
		q.mu.Lock()
		give := min(len(body), q.credit, r.bounds.Piece)
		q.credit -= give
		answer, pieces, over, why := q.answer, q.pieces, q.over, q.why
		q.pieces = nil
		q.mu.Unlock()

		if answer != nil && !begun {
			begun = true
			for _, h := range answer.headers {
				if !notAnswered[h.Name] {
					w.Header().Add(h.Name, h.Value)
				}
			}
			w.WriteHeader(answer.status)
			_ = http.NewResponseController(w).Flush()
		}
		took := 0
		for _, piece := range pieces {
			if _, err := w.Write(piece); err != nil {
				_ = r.holder.Dropped(id)
				return
			}
			took += len(piece)
		}
		if took > 0 {
			_ = http.NewResponseController(w).Flush()
		}
		switch {
		case over && why != "":
			broke(why)
			return
		case over:
			return
		}
		if took > 0 {
			q.says(func() bool { q.asked += took; return true })
			if r.holder.More(id, took) != nil {
				broke(Unreached)
				return
			}
		}
		if give > 0 {
			if r.holder.Body(id, body[:give]) != nil {
				broke(Unreached)
				return
			}
			body = body[give:]
			continue
		}
		select {
		case <-q.stirred:
		case <-gone.Done():
			_ = r.holder.Dropped(id)
			return
		}
	}
}
