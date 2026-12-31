// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"crypto/rand"
	"errors"
	"io"
	"math"
	goruntime "runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/authority"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/limits"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/network"
	"github.com/cyfr/locus/keeper/internal/wire/pinned"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// maxPins is the most pins a relay keeps for one attempt that no fetch has
// named yet; past it the one that expires first is forgotten.
const maxPins = 256

// heldPin is a pin CYFR granted an attempt in an answer the relay passed
// on, with the purpose and the from it was asked with, which the relay asks
// again with before it connects.
type heldPin struct {
	pin     pinned.Pin
	purpose string
	from    string
}

// fetch is one of the runner's fetches the relay carries: its worker, what
// it holds for the runner and how it ended.
type fetch struct {
	re       uint64
	attempt  string
	attached bool
	far      bool // it has one of the runner's farFetches
	cancel   context.CancelFunc
	timer    *time.Timer

	// waits is the worker's wait for the runner's credit, nil while it has none.
	waits *creditWait
	// sends is what its request sends, asked that the runner was asked for the next
	// piece of it, gave that it gave way to what waited, and late that its attempt's
	// deadline passed while that piece was on its way.
	sends      *unsent
	asked      bool
	gave, late bool
	// cut is how much its runner was sent of a frame that is not whole yet.
	cut uint64
	// refused is an attached fetch CYFR refused, whose end is refused.
	refused bool
	// done is set once the worker ended, end its code ("" for an answer
	// relayed whole).
	done bool
	end  string
}

// The words a fetch's worker gives the relay, in order: its head, then
// its wait for the runner's credit and the piece or the frame, in pieces, that the
// credit covers, one after another, each but a wait answered once the runner took it;
// and its end.
type fetchWord struct {
	re      uint64
	waits   *creditWait
	head    *fetchHead
	piece   []byte
	frame   []byte
	refusal *attachedRefusal
	left    uint64 // how much of the frame or the refusal comes after this piece
	ended   *string
	// written closes once the relay is through with the word, taken whether the
	// runner had it.
	written chan struct{}
	taken   bool
}

// creditWait is a wait for least bytes of a fetch's credit, answered on
// covered with all of the credit there is then.
type creditWait struct {
	least   uint64
	covered chan uint64 // buffered 1
}

type fetchHead struct {
	status  int
	headers [][2]string
}

// attachedRefusal is a piece of a refusal, the first with its header.
type attachedRefusal struct {
	header string
	body   []byte
}

// fetchFrame handles a runner's fetch: past max_fetches the channel closes;
// a pinned fetch names a pin CYFR granted the frame's attempt in an answer
// this relay passed on, which it takes out of the store whatever becomes of
// the fetch, so a pin serves one fetch, and a pin the store does not hold
// closes the channel.
func (s *relayState) fetchFrame(f runnerwire.Frame, room *request) (error, bool) {
	begun := false
	defer func() {
		if !begun {
			room.gone()
		}
	}()
	begins := func(ft *fetch) {
		begun = true
		// One that stands still while others wait gives way (gives).
		room.goes(func(*request) { s.r.in.Put(relayIn{gives: &ft.re}) })
	}
	if len(s.fetches) >= runnerwire.MaxFetches {
		return s.close("too_many_fetches")
	}
	b := s.attempts[f.Attempt]
	ft := &fetch{re: f.Seq, attempt: f.Attempt, attached: f.Connection != ""}
	if ft.attached {
		s.fetches[f.Seq] = ft
		request, code := attachedAdmitted(b, f)
		if code != "" {
			return s.finish(ft, code)
		}
		begins(ft)
		s.startWorker(ft, b, func(ctx context.Context) string {
			defer room.gone()
			return s.attachedFetch(ctx, ft.re, b, &request, room)
		})
		return nil, false
	}
	held, ok := b.pins[f.Pin]
	if !ok {
		return s.close("unknown_pin")
	}
	delete(b.pins, f.Pin)
	s.fetches[f.Seq] = ft
	request, code := pinnedAdmitted(b, held, f)
	if code != "" {
		return s.finish(ft, code)
	}
	begins(ft)
	request.socket, request.buffer, request.reads = nearBytes, headReadBytes, fetchReadBytes
	if s.far < farFetches {
		select {
		case s.p.Shared.far <- struct{}{}:
			request.socket, request.buffer, request.reads = farBytes, farBuffer, farReads
			s.far++
		default:
		}
	}
	far := request.socket == farBytes
	ft.far = far
	ft.sends = request.sends
	ft.sends.begins(room, func() { s.r.in.Put(relayIn{more: &ft.re}) })
	s.startWorker(ft, b, func(ctx context.Context) string {
		defer request.sends.over()
		// Whoever writes it may wait for a piece that never comes.
		defer context.AfterFunc(ctx, request.sends.over)()
		if far {
			defer func() { <-s.p.Shared.far }()
		}
		// Its runner waited for them. One that is past them all the same, as another that
		// was given up is just ending, waits here.
		place, ok := s.places.Ask(ctx, request.places())
		if !ok {
			return "timeout"
		}
		defer place.Return()
		return s.pinnedFetch(ctx, ft.re, b, request)
	})
	return nil, false
}

// pinnedRequest is a pinned fetch the relay admitted: the request's URL,
// as the pin's scheme, host and port and the frame's path, and what the
// runner's pin was asked with.
type pinnedRequest struct {
	url string
	// path and query are the frame's, as the guest wrote them: the
	// request's target.
	path    string
	query   *string
	uri     network.URI
	pin     pinned.Pin
	method  string
	sends   *unsent
	purpose string
	from    string
	// socket is what the kernel is asked to keep of its connection either way.
	socket int
	// buffer is what its connection reads its answer with, and reads how much of the
	// answer's body it reads ahead.
	buffer, reads int
}

// unsent is what a request sends, its headers and then its body a piece at a time,
// the next asked of the runner once the last is written. Nothing holds a piece that was
// written but the kernel, and it has its room until its server took it: a request that
// its server has holds none, however long that thinks.
type unsent struct {
	headers [][2]string
	length  int64 // of the body
	more    func()
	next    chan struct{} // has a value once a piece came, and closes as it is over

	mu    sync.Mutex
	conn  syscall.RawConn // nil until there is one
	piece []byte
	left  uint64
	sent  []sentPiece
	ended bool
}

type sentPiece struct {
	bytes int
	room  *request
}

func newUnsent(f runnerwire.Frame) *unsent {
	return &unsent{headers: f.Headers, piece: f.Body, left: f.Left, length: int64(len(f.Body)) + int64(f.Left),
		next: make(chan struct{}, 1)}
}

// begins gives its first piece, and its headers, their room, and has more ask for the
// next piece.
func (u *unsent) begins(room *request, more func()) {
	u.more, u.sent = more, []sentPiece{{len(u.piece), room}}
}

// goesTo is the connection it is written to.
func (u *unsent) goesTo(conn syscall.RawConn) {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.conn = conn
}

// comes takes the next piece, and its room.
func (u *unsent) comes(piece []byte, left uint64, room *request) {
	u.mu.Lock()
	defer u.mu.Unlock()
	if u.ended {
		room.gone()
		return
	}
	room.keeps(len(piece))
	u.piece, u.left = piece, left
	u.sent = append(u.sent, sentPiece{len(piece), room})
	u.next <- struct{}{}
}

// over ends it: nothing more of it is sent, and nothing holds room for it.
func (u *unsent) over() {
	u.mu.Lock()
	defer u.mu.Unlock()
	if !u.ended {
		u.ended = true
		close(u.next)
	}
	u.took(0)
}

// took gives back the room of all but the last behind bytes that were written. The
// mutex is held.
func (u *unsent) took(behind int) {
	for len(u.sent) > 0 {
		later := 0
		for _, p := range u.sent[1:] {
			later += p.bytes
		}
		if later < behind {
			break
		}
		u.sent[0].room.gone()
		u.sent = u.sent[1:]
	}
	for _, p := range u.sent {
		p.room.goes(nil)
	}
}

// waits waits for the next piece, or for the end of it, and meanwhile gives back the
// room of what its server takes, which is what has moved. It answers false once there is
// nothing more to wait for.
func (u *unsent) waits() bool {
	last := -1
	for wait := time.Millisecond; ; wait = min(2*wait, 100*time.Millisecond) {
		behind := 0
		u.mu.Lock()
		conn := u.conn
		u.mu.Unlock()
		if conn != nil {
			_ = conn.Control(func(fd uintptr) { behind, _ = unix.IoctlGetInt(int(fd), unix.TIOCOUTQ) })
		}
		u.mu.Lock()
		if behind != last {
			u.took(behind)
		}
		done := len(u.sent) == 0 && u.left == 0
		u.mu.Unlock()
		if done {
			return false
		}
		last = behind
		select {
		case _, came := <-u.next:
			return came
		case <-time.After(wait):
		}
	}
}

func (u *unsent) Read(p []byte) (int, error) {
	u.mu.Lock()
	defer u.mu.Unlock()
	if len(u.piece) == 0 && u.left > 0 && !u.ended {
		u.mu.Unlock()
		u.more()
		u.waits()
		u.mu.Lock()
	}
	if u.ended {
		return 0, errUntold
	}
	for _, s := range u.sent {
		s.room.goes(nil)
	}
	n := copy(p, u.piece)
	if u.piece = u.piece[n:]; len(u.piece) > 0 {
		return n, nil
	}
	if u.piece = nil; u.left == 0 {
		return n, io.EOF
	}
	return n, nil
}

// pinnedAdmitted makes the runner's checks again, outside it, before the
// attempt's deadline: the pin within its expiry, the method, the pin's
// scheme and host and the request's size within the attempt's edge and
// limits, and no header that frames, routes or overrides the request.
func pinnedAdmitted(b *bound, held heldPin, f runnerwire.Frame) (pinnedRequest, string) {
	now := time.Now().UnixMilli()
	path, query := splitTarget(f.Path)
	host := unbracket(held.pin.Host)
	url := uriString(held.pin.Scheme, host, held.pin.Port, path, query)
	r := pinnedRequest{url: url, path: path, query: query, uri: network.ParseURI(url), pin: held.pin, method: f.Method,
		sends: newUnsent(f), purpose: held.purpose, from: held.from}
	switch {
	case uint64(now) >= b.deadline:
		return r, "timeout"
	case held.pin.Expired(now):
		return r, runnerwire.PinCode("expired")
	case !b.edge.AllowsMethod(f.Method):
		return r, "method_blocked"
	case !b.edge.AllowsScheme(held.pin.Scheme):
		return r, "scheme_blocked"
	case !b.edge.AllowsDomain(host):
		return r, "domain_blocked"
	case framing(f.Headers):
		return r, "invalid_request"
	case authority.RequestBytes(url, f.Headers, f.Body)+f.Left > b.limits.MaxRequestSize:
		return r, "request_too_large"
	}
	return r, ""
}

// attachedAdmitted makes the runner's checks of an attached request again,
// outside it, before the attempt's deadline: the method, the URL's scheme
// and host and the request's size within the attempt's edge and limits.
// The request it answers carries the frame's call_id and ask_no as they
// came: the post's own id and the guarded call's number.
func attachedAdmitted(b *bound, f runnerwire.Frame) (network.AttachedRequest, string) {
	now := time.Now().UnixMilli()
	u := network.ParseURI(f.URL)
	host := ""
	if u.Host != nil {
		host = unbracket(*u.Host)
	}
	r := network.AttachedRequest{CallID: f.CallID, AskNo: f.AskNo, Connection: f.Connection, Method: f.Method,
		URL: f.URL, Headers: f.Headers, Body: f.Body, Purpose: f.Purpose}
	switch {
	case uint64(now) >= b.deadline:
		return r, "timeout"
	case !b.edge.AllowsMethod(f.Method):
		return r, "method_blocked"
	case !b.edge.AllowsScheme(network.Downcase(u.Scheme)):
		return r, "scheme_blocked"
	case !b.edge.AllowsDomain(host):
		return r, "domain_blocked"
	case authority.RequestBytes(f.URL, f.Headers, f.Body) > b.limits.MaxRequestSize:
		return r, "request_too_large"
	}
	return r, ""
}

// splitTarget is a frame's path as the guest wrote it: its path to the
// first ? or #, and its query from the first ? to the first #, none
// without a ?; its fragment is no part of the request. A path that begins
// with two slashes is a path: the frame names no authority.
func splitTarget(frame string) (string, *string) {
	frame, _, _ = strings.Cut(frame, "#")
	path, query, ok := strings.Cut(frame, "?")
	if !ok {
		return path, nil
	}
	return path, &query
}

func framing(headers [][2]string) bool {
	for _, h := range headers {
		if network.FramingOrOverrideHeader(h[0]) {
			return true
		}
	}
	return false
}

func unbracket(host string) string {
	if rest, ok := strings.CutPrefix(host, "["); ok {
		return strings.TrimRight(rest, "]")
	}
	return host
}

// uriString is the URL Elixir's URI.to_string/1 writes of these parts: the
// host bracketed where it holds a colon, the port left out where it is the
// scheme's default, and the query where there is one.
func uriString(scheme, host string, port int, path string, query *string) string {
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	out := scheme + "://" + host
	if port != defaultPort(scheme) {
		out += ":" + strconv.Itoa(port)
	}
	out += path
	if query != nil {
		out += "?" + *query
	}
	return out
}

func defaultPort(scheme string) int {
	switch scheme {
	case "http":
		return 80
	case "https":
		return 443
	}
	return -1
}

// startWorker runs a fetch's worker beside the relay, until the attempt's
// deadline at most, when the relay ends the fetch timeout and stops it. An
// abnormal end of the worker, its panic, ends its fetch fetch_failed, and
// its siblings go on.
func (s *relayState) startWorker(ft *fetch, b *bound, work func(context.Context) string) {
	ctx, cancel := context.WithCancel(s.ctx)
	ft.cancel = cancel
	left := time.Until(deadlineOf(b))
	re := ft.re
	ft.timer = time.AfterFunc(max(left, 0), func() {
		s.r.in.Put(relayIn{fetchDeadline: &re})
	})
	s.workers.Add(1)
	go func() {
		defer s.workers.Done()
		end := "fetch_failed"
		defer func() {
			if r := recover(); r != nil {
				why := "a panic"
				if re, ok := r.(goruntime.Error); ok {
					why = re.Error()
				}
				s.p.Log.Error("runner %s: a fetch's worker failed (%s); the fetch ends fetch_failed", s.p.Runner, why)
				end = "fetch_failed"
			}
			s.r.in.Put(relayIn{fetch: &fetchWord{re: re, ended: &end}})
		}()
		end = work(ctx)
	}()
}

// workerTells, nil but in this package's tests, is told each word a
// worker hands its relay, the relay and the fetch named, on the worker's own
// goroutine, as the worker has the relay's turn: the one point a test can
// fail a worker that has it, or see which fetch a
// worker is. Nothing the worker owns can be made to fail from outside: its
// dialer, its connection and its answer's reader are the standard
// library's over a real socket. It is read atomically, since tests set it
// while workers run.
var workerTells atomic.Pointer[func(r *relay, re uint64)]

// tell hands the relay a worker's word and waits until the runner took it, or answers
// false where its fetch, or the relay, is over. Its worker has the relay's turn until
// then, whatever ends meanwhile: what is being written is held.
func (s *relayState) tell(w *fetchWord) bool {
	if hook := workerTells.Load(); hook != nil {
		(*hook)(s.r, w.re)
	}
	w.written = make(chan struct{})
	s.r.in.Put(relayIn{fetch: w})
	select {
	case <-w.written:
		return w.taken
	case <-s.ctx.Done():
		return false
	}
}

// credited waits until the runner's credit for the fetch re is at least least
// bytes, and answers it, or false once ctx is over. Nobody spends it but the
// fetch's own worker, so it stands until the worker's next piece or frame.
func (s *relayState) credited(ctx context.Context, re, least uint64) (uint64, bool) {
	w := &creditWait{least: least, covered: make(chan uint64, 1)}
	s.r.in.Put(relayIn{fetch: &fetchWord{re: re, waits: w}})
	select {
	case credit := <-w.covered:
		return credit, true
	case <-ctx.Done():
		return 0, false
	}
}

// onFetchWord takes a worker's word.
func (s *relayState) onFetchWord(w *fetchWord) (error, bool) {
	ft := s.fetches[w.re]
	if ft == nil {
		// Its fetch ended first; its worker is stopped.
		if w.written != nil {
			close(w.written)
		}
		return nil, false
	}
	w.taken = true
	switch {
	case w.ended != nil:
		if ft.waits, ft.done, ft.end = nil, true, *w.ended; ft.gave {
			ft.end = "timeout"
		}
		return s.pump(ft)
	case w.waits != nil:
		ft.waits = w.waits
		return s.pump(ft)
	case w.head != nil:
		headers := w.head.headers
		if headers == nil {
			headers = [][2]string{}
		}
		head := runnerwire.Frame{Kind: runnerwire.KindFetchChunk, Attempt: ft.attempt, Re: ft.re,
			Status: w.head.status, Headers: headers}
		data, err := s.channel.Encode(head)
		if err != nil {
			// Headers the codec refuses whole are sent as none.
			head.Headers = [][2]string{}
			return s.send(head, w.written)
		}
		s.put(data, w.written)
	case w.refusal != nil:
		f := runnerwire.Frame{Kind: runnerwire.KindAttachedRefusal, Attempt: ft.attempt, Re: ft.re,
			Header: w.refusal.header, Left: w.left, Body: w.refusal.body}
		data, err := s.channel.Encode(f)
		if err != nil {
			close(w.written)
			return s.finish(ft, "bad_frame")
		}
		s.put(data, w.written)
		ft.refused = true
	case w.frame != nil:
		if ft.cut += uint64(len(w.frame)); w.left == 0 {
			ft.cut = 0
		}
		return s.send(runnerwire.Frame{Kind: runnerwire.KindAttachedFrame, Attempt: ft.attempt, Re: ft.re,
			Left: w.left, Frame: w.frame}, w.written)
	default:
		return s.send(runnerwire.Frame{Kind: runnerwire.KindFetchChunk, Attempt: ft.attempt, Re: ft.re,
			Body: w.piece}, w.written)
	}
	return nil, false
}

// onCredit is the runner's credit for a fetch, which the codec has counted:
// what waits on it goes on.
func (s *relayState) onCredit(re uint64) (error, bool) {
	if ft := s.fetches[re]; ft != nil {
		return s.pump(ft)
	}
	return nil, false
}

// pump answers a worker's wait once the runner's credit covers it, and ends a
// fetch once its worker is done, the runner has granted back every byte it was sent
// and a piece it was asked for came, so nothing of the runner's crosses its end. What it
// was sent of a frame that broke off it never grants back.
func (s *relayState) pump(ft *fetch) (error, bool) {
	credit, open := s.channel.Credit(ft.re)
	switch {
	case !open:
	case ft.waits != nil && credit >= ft.waits.least:
		ft.waits.covered <- credit
		ft.waits = nil
	case ft.done && credit+ft.cut >= runnerwire.InitialCredit && !ft.asked:
		end := ft.end
		if ft.refused && end == "" {
			end = "refused"
		}
		return s.finish(ft, end)
	}
	return nil, false
}

// finish ends a fetch: its worker is stopped, closing its connection, and
// the runner hears why, or no code for an answer delivered whole.
func (s *relayState) finish(ft *fetch, end string) (error, bool) {
	if ft.timer != nil {
		ft.timer.Stop()
	}
	if ft.cancel != nil {
		ft.cancel()
	}
	delete(s.fetches, ft.re)
	if ft.far {
		s.far--
	}
	return s.send(runnerwire.Frame{Kind: runnerwire.KindFetchEnd, Attempt: ft.attempt, Re: ft.re, Error: end}, nil)
}

// onFetchDeadline ends a fetch past the attempt's deadline, timeout.
func (s *relayState) onFetchDeadline(re uint64) (error, bool) {
	ft := s.fetches[re]
	switch {
	case ft == nil:
	case ft.asked:
		ft.late = true
		ft.cancel()
	default:
		return s.finish(ft, "timeout")
	}
	return nil, false
}

// askMore asks the runner for the next piece of a fetch's body, which its server has
// room for.
func (s *relayState) askMore(re uint64) (error, bool) {
	ft := s.fetches[re]
	if ft == nil || ft.done || ft.asked {
		return nil, false
	}
	ft.asked = true
	return s.send(runnerwire.Frame{Kind: runnerwire.KindFetchMore, Attempt: ft.attempt, Re: re}, nil)
}

// onFetchBody hands a fetch the piece of its body that it asked for.
func (s *relayState) onFetchBody(f runnerwire.Frame, room *request) (error, bool) {
	ft := s.fetches[f.Re]
	ft.asked = false
	room.goes(func(*request) { s.r.in.Put(relayIn{gives: &ft.re}) })
	ft.sends.comes(f.Body, f.Left, room)
	if ft.late {
		return s.finish(ft, "timeout")
	}
	return s.pump(ft)
}

func (s *relayState) writeFailed(err error) (error, bool) {
	s.p.Log.Warn("runner %s's relay failed: a frame did not encode (%v)", s.p.Runner, err)
	return errors.New("closed: unencodable"), true
}

// remember keeps a pin an egress_pin answer granted, with what it was asked
// with; one no fetch names is forgotten, the first to expire first, past
// maxPins.
func (b *bound) remember(h heldPin) {
	if len(b.pins) >= maxPins {
		var first string
		for id, p := range b.pins {
			if first == "" || p.pin.ExpiresAt < b.pins[first].pin.ExpiresAt {
				first = id
			}
		}
		delete(b.pins, first)
	}
	b.pins[h.pin.ID] = h
}

// ownCall is one of the service's own calls for an attempt, its take_rate
// or its egress_pin: sealed and signed afresh for each try under the
// attempt's keys, presenting as the runner, asked of the opening that
// started it, and asked again as the callback's class says. unsent is a call
// none of whose tries was sent: nothing of it happened, whatever its class. A host that speaks
// another version of the wire is logged; an answer lost and asked once
// more, and a body past the host's bound, are not.
func (s *relayState) ownCall(ctx context.Context, b *bound, callback string, args any) (result hostapi.Result, unsent bool) {
	plain, err := wirejson.Write(workerwire.RequestBody(callback, args))
	if err != nil {
		return hostapi.Result{Outcome: hostapi.Lost}, true
	}
	unsent = true
	try := func() (macenvelope.Message, hostapi.Sent) {
		fields := s.callFields(b)
		sealed, err := workerauth.SealCall(b.sealKey, workerauth.Body, fields, plain)
		if err != nil {
			return fields, hostapi.Sent{}
		}
		if len(sealed) > hostapi.MaxBodyBytes {
			// Refused before the host reads it: too large, never sent.
			return fields, hostapi.Sent{Arrived: true, Status: 413}
		}
		header, err := workerauth.HostCallHeader(b.callKey, fields, []byte(sealed))
		if err != nil {
			return fields, hostapi.Sent{}
		}
		cctx, cancel := context.WithTimeout(ctx, callWindow)
		defer cancel()
		posted := b.opening.Post(cctx, callback, header, []byte(sealed))
		unsent = unsent && posted.Unsent
		if posted.Status == 0 {
			return fields, hostapi.Sent{}
		}
		return fields, hostapi.Sent{Arrived: true, Status: posted.Status, Body: posted.Body}
	}
	result, err = hostapi.Call(callback, b.sealKey, try)
	if err != nil {
		return hostapi.Result{Outcome: hostapi.Lost}, unsent
	}
	if result.OtherVersion {
		// An operator's one sign of a wire's mismatch, under which every
		// fetch ends.
		s.p.Log.Warn("runner %s: %s was refused: the host speaks another version of the wire", s.p.Runner, callback)
	}
	return result, unsent && result.Outcome != hostapi.Answered
}

// callFields are a call's header fields for b's attempt: the attempt's,
// the assignment's boot and member, this runner, the clock and a fresh
// nonce.
func (s *relayState) callFields(b *bound) macenvelope.Message {
	f := macenvelope.Message{}
	for k, v := range b.attempt {
		f[k] = v
	}
	f["boot"] = b.boot
	f["runner"] = s.p.Runner
	f["member"] = b.member
	f["ts"] = uint64(time.Now().UnixMilli())
	f["nonce"] = nonce()
	return f
}

// rate takes one request from the attempt's consented rate for its
// entry's HTTP bucket; anything but CYFR's true ends the fetch
// rate_limited.
func (s *relayState) rate(ctx context.Context, b *bound) bool {
	r, unsent := s.ownCall(ctx, b, "take_rate", map[string]any{"bucket": "http:" + b.reagentRef})
	switch {
	case r.Outcome == hostapi.Answered && r.Reading.Kind == "ok" && r.Reading.Value == true:
		return true
	case r.Outcome == hostapi.Uncertain && !unsent:
		s.p.Log.Warn("runner %s: take_rate's answer was lost; its effect is uncertain", s.p.Runner)
	}
	return false
}

// decided asks CYFR for the request's pin again, as the runner asked it,
// under the number of the pin it holds and as its recheck, the decision
// that spends that number: only a pin naming the request's own scheme,
// host and port is connected to, and anything else ends the fetch naming
// why. A recheck whose answer was lost is asked once more, as egress_pin's
// class says; its number spent by then, it is answered spent and the
// fetch ends pin_spent.
func (s *relayState) decided(ctx context.Context, b *bound, req pinnedRequest) (pinned.Pin, string) {
	args, ok := pinned.RequestArgs(req.url, req.purpose, req.from, req.pin.AskNo, true)
	if !ok {
		return pinned.Pin{}, runnerwire.PinCode("malformed")
	}
	r, _ := s.ownCall(ctx, b, "egress_pin", args)
	switch {
	case r.Outcome != hostapi.Answered:
		return pinned.Pin{}, runnerwire.PinCode("lost")
	case r.Reading.Kind == "refused":
		return pinned.Pin{}, runnerwire.PinCode(r.Reading.Name)
	case r.Reading.Kind != "ok":
		return pinned.Pin{}, runnerwire.PinCode("lost")
	}
	pin, ok := pinned.Read(r.Reading.Value)
	if !ok {
		return pinned.Pin{}, runnerwire.PinCode("lost")
	}
	if !names(pin, req.uri) {
		return pinned.Pin{}, runnerwire.PinCode("elsewhere")
	}
	return pin, ""
}

// names is whether pin is the URL uri's own: its scheme, its port (the
// scheme's default when the URL names none) and its host, a hostname in any
// case or an IP literal, bracketed or not when it is IPv6.
func names(pin pinned.Pin, uri network.URI) bool {
	if uri.Host == nil || uri.Port == nil || pin.Scheme != uri.Scheme || strconv.Itoa(pin.Port) != *uri.Port {
		return false
	}
	return network.Downcase(unbracket(pin.Host)) == network.Downcase(unbracket(*uri.Host))
}

// places is how many of its runner's places the fetch has. One stands for 24 KiB of what a
// fetch holds beside the 15 that an attached one does, which has no connection of its own
// here and no place: over http a fetch holds 72 more, and TLS tlsHolds beside that. So what
// a runner's fetches hold at the most is all of its places, and sixteen attached.
func (r *pinnedRequest) places() int64 {
	if r.pin.Scheme == "https" {
		return runnerwire.SecuredPlaces
	}
	return runnerwire.PlainPlaces
}

const (
	// headReadBytes is what a pinned fetch's connection reads and writes at a time
	// of its heads.
	headReadBytes = 4 << 10
	// farBytes and nearBytes are what the kernel is asked to keep of a pinned
	// fetch's connection either way (socketBuffers): how much may be on its way at
	// once, and so how fast one from far away is, and what a runner that takes nothing
	// has the service hold. farAtOnce of all runners' fetches have the one, at most
	// farFetches of one runner's, and any more the other.
	farBytes   = 128 << 10
	nearBytes  = 32 << 10
	farAtOnce  = 16
	farFetches = 7
	// The far ones read their answers with more, from the head on: the kernel lets a
	// server send no more than what was read before suggests, and less costs a round
	// trip.
	farBuffer = 256 << 10
	farReads  = 64 << 10
)

// fetchReadBytes is what a pinned fetch reads of its answer's body ahead of the
// relay's turn, to know that some came, and fetchHeadBytes the most its head may be
// (Prima.LocusRoles' runtime fetch_read_bytes and fetch_head_bytes): what each open
// fetch holds of the service beside the relay's one piece.
var (
	fetchReadBytes = int(*locusroles.Runtime.Memory.FetchReadBytes)
	fetchHeadBytes = int64(*locusroles.Runtime.Memory.FetchHeadBytes)
)

// deadlineOf is the attempt's deadline as a context's. The assignment holds
// it to 2^53 - 1; the conversion keeps its own bound as well, which code
// scanning reads.
func deadlineOf(b *bound) time.Time {
	if b.deadline > math.MaxInt64 {
		return time.UnixMilli(math.MaxInt64)
	}
	return time.UnixMilli(int64(b.deadline))
}

// nodeTimeout is the node's consented timeout, which its limits held to a
// duration when they were read.
func nodeTimeout(b *bound) time.Duration {
	ms, _ := limits.Duration(b.limits.Timeout)
	return time.Duration(ms) * time.Millisecond
}

// nonce is a call's fresh nonce: 18 random bytes, base64url.
func nonce() string {
	b := make([]byte, 18)
	_, _ = rand.Read(b)
	return macenvelope.EncodeURL(b)
}
