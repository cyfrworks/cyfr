// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"crypto/rand"
	"errors"
	"math"
	goruntime "runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/frame"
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
	cancel   context.CancelFunc
	timer    *time.Timer

	// pending is a pinned fetch's piece not yet written, waiting on the
	// runner's credit; acked answers its worker once all of it is.
	pending []byte
	acked   chan struct{}
	// frame is an attached fetch's frame not yet written, written whole
	// once the credit covers it.
	frame      []byte
	frameAcked chan struct{}
	// refused is an attached fetch CYFR refused, whose end is refused.
	refused bool
	// done is set once the worker ended, end its code ("" for an answer
	// relayed whole).
	done bool
	end  string
}

// The words a fetch's worker gives the relay, in order: its head, then
// each piece or frame, each answered once written; and its end.
type fetchWord struct {
	re      uint64
	head    *fetchHead
	piece   []byte
	frame   []byte
	refusal *attachedRefusal
	ended   *string
	written chan struct{}
}

type fetchHead struct {
	status  int
	headers [][2]string
}

type attachedRefusal struct {
	header string
	body   []byte
}

// fetchFrame handles a runner's fetch: past max_fetches the channel closes;
// a pinned fetch names a pin CYFR granted the frame's attempt in an answer
// this relay passed on, which it takes out of the store whatever becomes of
// the fetch, so a pin serves one fetch, and a pin the store does not hold
// closes the channel.
func (s *relayState) fetchFrame(f runnerwire.Frame) (error, bool) {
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
		s.startWorker(ft, b, func(ctx context.Context) string { return s.attachedFetch(ctx, ft.re, b, request) })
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
	s.startWorker(ft, b, func(ctx context.Context) string { return s.pinnedFetch(ctx, ft.re, b, request) })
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
	headers [][2]string
	body    []byte
	purpose string
	from    string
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
		headers: f.Headers, body: f.Body, purpose: held.purpose, from: held.from}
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
	case authority.RequestBytes(url, f.Headers, f.Body) > b.limits.MaxRequestSize:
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
// goroutine, as the worker holds the word's room: the one point a test can
// fail a worker that holds what the count gave it, or see which fetch a
// worker is. Nothing the worker owns can be made to fail from outside: its
// dialer, its connection and its answer's reader are the standard
// library's over a real socket. It is read atomically, since tests set it
// while workers run.
var workerTells atomic.Pointer[func(r *relay, re uint64)]

// tell hands the relay a worker's word and waits until the relay has
// written it, or until the fetch ends.
func (s *relayState) tell(ctx context.Context, w *fetchWord) bool {
	if hook := workerTells.Load(); hook != nil {
		(*hook)(s.r, w.re)
	}
	w.written = make(chan struct{})
	s.r.in.Put(relayIn{fetch: w})
	select {
	case <-w.written:
		return true
	case <-ctx.Done():
		return false
	}
}

// onFetchWord takes a worker's word.
func (s *relayState) onFetchWord(w *fetchWord) (error, bool) {
	ft := s.fetches[w.re]
	if ft == nil {
		// Its fetch ended first; its worker is stopped.
		return nil, false
	}
	switch {
	case w.ended != nil:
		ft.done, ft.end = true, *w.ended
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
			if data, err = s.channel.Encode(head); err != nil {
				return s.writeFailed(err)
			}
		}
		if err, end := s.write(data); end {
			return err, true
		}
		close(w.written)
	case w.refusal != nil:
		f := runnerwire.Frame{Kind: runnerwire.KindAttachedRefusal, Attempt: ft.attempt, Re: ft.re,
			Header: w.refusal.header, Body: w.refusal.body}
		data, err := s.channel.Encode(f)
		if err != nil {
			close(w.written)
			return s.finish(ft, "bad_frame")
		}
		if err, end := s.write(data); end {
			return err, true
		}
		ft.refused = true
		close(w.written)
	case w.frame != nil:
		ft.frame, ft.frameAcked = w.frame, w.written
		return s.pump(ft)
	default:
		ft.pending, ft.acked = w.piece, w.written
		return s.pump(ft)
	}
	return nil, false
}

// onCredit is the runner's credit for a fetch, which the codec has counted:
// what waits on it goes.
func (s *relayState) onCredit(re uint64) (error, bool) {
	if ft := s.fetches[re]; ft != nil {
		return s.pump(ft)
	}
	return nil, false
}

// pump writes what a fetch holds as far as the runner's credit allows: a
// pinned fetch's piece in chunks of at most ChunkBytes, its worker told
// once all of it went; an attached fetch's frame whole, once the credit
// covers it. A fetch ends once its worker is done, nothing is held, and the
// runner has granted back every byte it was sent, so no credit crosses its
// end.
func (s *relayState) pump(ft *fetch) (error, bool) {
	for {
		credit, open := s.channel.Credit(ft.re)
		if !open {
			return nil, false
		}
		switch {
		case ft.attached && ft.frame != nil:
			if credit < uint64(len(ft.frame)) {
				return nil, false
			}
			data, err := s.channel.Encode(runnerwire.Frame{Kind: runnerwire.KindAttachedFrame, Attempt: ft.attempt,
				Re: ft.re, Frame: ft.frame})
			if err != nil {
				return s.writeFailed(err)
			}
			if err, end := s.write(data); end {
				return err, true
			}
			ft.frame = nil
			close(ft.frameAcked)
		case len(ft.pending) > 0:
			if credit == 0 {
				return nil, false
			}
			n := min(credit, uint64(runnerwire.ChunkBytes), uint64(len(ft.pending)))
			data, err := s.channel.Encode(runnerwire.Frame{Kind: runnerwire.KindFetchChunk, Attempt: ft.attempt,
				Re: ft.re, Body: ft.pending[:n]})
			if err != nil {
				return s.writeFailed(err)
			}
			if err, end := s.write(data); end {
				return err, true
			}
			ft.pending = ft.pending[n:]
			if len(ft.pending) == 0 {
				ft.pending = nil
				close(ft.acked)
			}
		case ft.done && credit >= runnerwire.InitialCredit:
			end := ft.end
			if ft.refused && end == "" {
				end = "refused"
			}
			return s.finish(ft, end)
		default:
			return nil, false
		}
	}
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
	return s.send(runnerwire.Frame{Kind: runnerwire.KindFetchEnd, Attempt: ft.attempt, Re: ft.re, Error: end})
}

// onFetchDeadline ends a fetch past the attempt's deadline, timeout.
func (s *relayState) onFetchDeadline(re uint64) (error, bool) {
	if ft := s.fetches[re]; ft != nil {
		return s.finish(ft, "timeout")
	}
	return nil, false
}

func (s *relayState) write(data []byte) (error, bool) {
	if err := s.p.Spawn.Write(context.Background(), frame.StreamRelay, data); err != nil {
		s.p.Log.Warn("runner %s's relay failed: a write failed", s.p.Runner)
		return errors.New("closed: write_failed"), true
	}
	return nil, false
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
// attempt's keys, presenting as the runner, posted to the member the
// assignment names, and asked again as the callback's class says. Its
// answer is asked for under the count, twice what it declares (the answer
// and its opening), by the call's window, as its reading begins, and given
// back once it is read and decoded. unsent is a call none of whose tries
// was sent: nothing of it happened, whatever its class. A host that speaks
// another version of the wire is logged; an answer lost and asked once
// more, and a body past the host's bound, are not.
func (s *relayState) ownCall(ctx context.Context, b *bound, callback string, args any) (result hostapi.Result, unsent bool) {
	plain, err := wirejson.Write(workerwire.RequestBody(callback, args))
	if err != nil {
		return hostapi.Result{Outcome: hostapi.Lost}, true
	}
	unsent = true
	var grants []*count.Grant
	defer func() {
		for _, g := range grants {
			g.Return()
		}
	}()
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
		posted := s.p.Options.Host.Post(cctx, b.hostURL, callback, header, []byte(sealed), func(n int64) bool {
			g, ok := s.p.Options.Count.Ask(cctx, 2*n)
			grants = append(grants, g)
			return ok
		})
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

// fetchReadBytes and fetchReadAhead are a pinned fetch's reads: 64 KiB at a
// time, or its read-ahead where its count's room allows
// (Prima.LocusRoles' runtime fetch_read_bytes, fetch_read_ahead_bytes).
var (
	fetchReadBytes = int(*locusroles.Runtime.Memory.FetchReadBytes)
	fetchReadAhead = int(*locusroles.Runtime.Memory.FetchReadAheadBytes)
	fetchHeadBytes = int64(*locusroles.Runtime.Memory.FetchHeadBytes)
)

// readAhead is a fetch's read: past one 64 KiB read only on its count's
// room for the larger read and the receive queue behind it, asked without
// waiting and given back at the fetch's end, leaving free beside it the
// answers' room and the largest piece a fetch asks for, a larger read's.
func (s *relayState) readAhead() (int, *count.Grant) {
	now, cancel := context.WithCancel(context.Background())
	cancel()
	g, ok := s.p.Options.Count.AskLeaving(now, 2*int64(fetchReadAhead),
		int64(runnerwire.AnswerRoom+runnerwire.PieceHeld(fetchReadAhead)))
	if ok && g != nil {
		return fetchReadAhead, g
	}
	return fetchReadBytes, nil
}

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
