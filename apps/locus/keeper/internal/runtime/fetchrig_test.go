// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"crypto/sha256"
	"io"
	"net"
	"net/http"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// openEgress is an edge's egress that admits what the fetch tests ask:
// every method, http and https, and the test hosts.
var openEgress = map[string]any{
	"domains": []any{"api.test", "*.test"},
	"methods": []any{"GET", "POST", "PUT", "DELETE", "HEAD", "PATCH", "OPTIONS"},
	"schemes": []any{"http", "https"}, "private_ips": []any{},
}

// answering is the runtime role's answering figure, the bound of a rig's
// count.
var answering = int64(locusroles.Runtime.Memory.Answering)

// answeringCount is a count as the runtime role makes its own.
func answeringCount() *count.Count {
	return count.Shared(answering, int64(*locusroles.Runtime.Memory.AnsweringShare))
}

// newFetchRig is a relay rig whose attempt's edge admits the test hosts,
// and whose host pins api.test and its subdomains to loopback, on the
// runtime's count.
func newFetchRig(t *testing.T, options ...func(*runtimetest.AttemptOptions)) *relayRig {
	t.Helper()
	return fetchRigOn(t, runtimetest.Start(t), answeringCount(), options...)
}

// fetchRigOn is newFetchRig's rig on host and count.
func fetchRigOn(t *testing.T, host *runtimetest.Host, answering *count.Count, options ...func(*runtimetest.AttemptOptions)) *relayRig {
	t.Helper()
	all := append([]func(*runtimetest.AttemptOptions){func(o *runtimetest.AttemptOptions) {
		o.Egress = openEgress
	}}, options...)
	host.Pins(map[string]string{"api.test": "127.0.0.1", "other.test": "127.0.0.1"}, time.Minute)
	return relayOn(t, host, answering, all...)
}

// ask is the number the rig's next guarded call takes.
func (r *relayRig) ask() uint64 {
	r.asks++
	return r.asks
}

// pin is the pin CYFR grants the runner's own egress_pin of url, through
// the relay, for purpose (from naming the pin a redirect came from), under
// a number of its own.
func (r *relayRig) pin(url, purpose, from string) string {
	r.t.Helper()
	args := map[string]any{"url": url, "purpose": purpose,
		"ask_no": wirejson.Number(strconv.FormatUint(r.ask(), 10))}
	if from != "" {
		args["from"] = from
	}
	seq, fields := r.sendCall(call{op: "egress_pin", args: args})
	answer := r.until("the pin's answer", answerTo(seq))
	if answer.Status != 200 {
		r.t.Fatalf("the runner's egress_pin was answered %d", answer.Status)
	}
	plain, err := workerauth.OpenCall(r.attempt.Keys.Seal, workerauth.Answer, fields, string(answer.Body))
	if err != nil {
		r.t.Fatal(err)
	}
	decoded, _ := wirejson.Read(plain)
	reading, value, name, _ := workerwire.ReadAnswer(decoded)
	pin, _ := value.(map[string]any)
	if reading != workerwire.Answered || pin == nil {
		r.t.Fatalf("the runner's egress_pin was refused %q", name)
	}
	return pin["id"].(string)
}

// fetch sends the runner's pinned fetch, and answers its seq.
func (r *relayRig) fetch(pin, method, path string, headers [][2]string, body []byte) uint64 {
	r.t.Helper()
	if headers == nil {
		headers = [][2]string{}
	}
	return r.frame(runnerwire.Frame{Kind: runnerwire.KindFetch, Attempt: r.attempt.Assignment.Attempt,
		Pin: pin, Method: method, Path: path, Headers: headers, Body: body})
}

// attached sends the runner's attached fetch under a number of its own,
// and answers its seq.
func (r *relayRig) attached(callID, method, url string, headers [][2]string, body []byte) uint64 {
	r.t.Helper()
	if headers == nil {
		headers = [][2]string{}
	}
	return r.frame(runnerwire.Frame{Kind: runnerwire.KindFetch, Attempt: r.attempt.Assignment.Attempt,
		CallID: callIDOf(callID), AskNo: r.ask(), Connection: "api_key", Purpose: "fetch", Method: method, URL: url,
		Headers: headers, Body: body})
}

// callIDOf is a call id named by name: 16 bytes, base64url, as a runner
// mints one.
func callIDOf(name string) string {
	sum := sha256.Sum256([]byte(name))
	return macenvelope.EncodeURL(sum[:16])
}

// credit grants a fetch bytes more of credit.
func (r *relayRig) credit(re uint64, bytes int) {
	r.t.Helper()
	r.frame(runnerwire.Frame{Kind: runnerwire.KindCredit, Attempt: r.attempt.Assignment.Attempt, Re: re,
		Bytes: uint64(bytes)})
}

// fetched is what a fetch brought the runner.
type fetched struct {
	status  int
	headers [][2]string
	body    []byte
	chunks  []int
	frames  [][]byte
	refusal *runnerwire.Frame
	end     string
}

// read reads a fetch to its end, granting back each chunk's and frame's
// bytes as a runner does when grant.
func (r *relayRig) read(re uint64, grant bool) fetched {
	r.t.Helper()
	var got fetched
	for {
		f := r.until("the fetch's next frame", func(f runnerwire.Frame) bool { return f.Re == re && f.Kind != runnerwire.KindHostAnswer })
		switch f.Kind {
		case runnerwire.KindFetchChunk:
			if f.Status != 0 {
				got.status, got.headers = f.Status, f.Headers
			}
			if len(f.Body) > 0 {
				got.body = append(got.body, f.Body...)
				got.chunks = append(got.chunks, len(f.Body))
				if grant {
					r.credit(re, len(f.Body))
				}
			}
		case runnerwire.KindAttachedFrame:
			got.frames = append(got.frames, f.Frame)
			if grant {
				r.credit(re, len(f.Frame))
			}
		case runnerwire.KindAttachedRefusal:
			refusal := f
			got.refusal = &refusal
		case runnerwire.KindFetchEnd:
			got.end = f.Error
			return got
		}
	}
}

// readAll reads every fetch of refs to its end at once, as a runner whose
// guests read all their streams does, granting back each chunk's and
// frame's bytes as it comes, and answers how each ended.
func (r *relayRig) readAll(refs []uint64) map[uint64]string {
	r.t.Helper()
	open := map[uint64]bool{}
	for _, re := range refs {
		open[re] = true
	}
	ended := map[uint64]string{}
	for len(open) > 0 {
		f := r.until("a fetch's next frame", func(f runnerwire.Frame) bool { return open[f.Re] && f.Kind != runnerwire.KindHostAnswer })
		switch f.Kind {
		case runnerwire.KindFetchChunk:
			if len(f.Body) > 0 {
				r.credit(f.Re, len(f.Body))
			}
		case runnerwire.KindAttachedFrame:
			r.credit(f.Re, len(f.Frame))
		case runnerwire.KindFetchEnd:
			ended[f.Re] = f.Error
			delete(open, f.Re)
		}
	}
	return ended
}

// drain takes what the service wrote so far, keeping it for the reads.
func (r *relayRig) drain() { r.seen = append(r.seen, r.end.frames()...) }

// received is the bytes of a fetch's chunks and frames taken so far.
func (r *relayRig) received(re uint64) int {
	n := 0
	for _, f := range r.seen {
		if f.Re == re {
			n += len(f.Body) + len(f.Frame)
		}
	}
	return n
}

// seenRequest is a request an upstream saw.
type seenRequest struct {
	method, path, host string
	header             http.Header
	body               []byte
}

// upstream is a destination a fetch reaches: an HTTP server on loopback
// that records what it saw.
type upstream struct {
	port int
	mu   sync.Mutex
	seen []seenRequest
}

func serveUpstream(t *testing.T, handler http.HandlerFunc) *upstream {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	u := &upstream{port: ln.Addr().(*net.TCPAddr).Port}
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		body, _ := io.ReadAll(req.Body)
		u.mu.Lock()
		u.seen = append(u.seen, seenRequest{method: req.Method, path: req.URL.RequestURI(), host: req.Host,
			header: req.Header.Clone(), body: body})
		u.mu.Unlock()
		handler(w, req)
	})}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	return u
}

func (u *upstream) requests() []seenRequest {
	u.mu.Lock()
	defer u.mu.Unlock()
	return append([]seenRequest(nil), u.seen...)
}

func (u *upstream) url(path string) string { return "http://api.test:" + strconv.Itoa(u.port) + path }

// reached answers "reached" and the request's path.
func reached(w http.ResponseWriter, req *http.Request) {
	w.Header().Set("x-upstream", "yes")
	_, _ = io.WriteString(w, "reached "+req.URL.Path)
}

// peer is a destination that speaks raw TCP as serve says, each
// connection one at a time.
func peer(t *testing.T, serve func(net.Conn)) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); serve(c) }()
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port
}
