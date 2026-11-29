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
	"net/http/httptrace"
	"sync/atomic"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// HostClient posts host calls to CYFR's host API (Prima.HostAPI): a
// runner's, which its relay hands over signed and sealed (Post), the
// relay's own for a fetch (Post, through hostapi.Call, and Open for an
// attached fetch's streamed answer), and the service's own reports
// (runner_exited, report_events, through hostapi.Report). Every call
// reaches CYFR from the service, never from a runner.
//
// A call dials a connection of its own, over IPv4 alone, and closes it
// when its HTTP transaction ends: no connection is kept for a run or shared
// between calls, so the connections open are never more than the calls in
// flight, and no call waits for a connection another holds. Nothing is
// proxied, redirected, compressed or spoken as HTTP/2.
//
// Nothing a call carries (its header, its body, its answer) is logged or
// shows in any error this client answers.
type HostClient struct {
	client *http.Client
}

// NewHostClient is a client of CYFR's host API.
func NewHostClient() *HostClient {
	dialer := &net.Dialer{}
	transport := &http.Transport{
		Proxy: nil,
		// IPv4 alone, as the Elixir service's client dials CYFR: no space
		// has a route over IPv6, and a fallback to it would spend the call's
		// window on an address that cannot answer.
		DialContext: func(ctx context.Context, _, address string) (net.Conn, error) {
			return dialer.DialContext(ctx, "tcp4", address)
		},
		DisableKeepAlives:  true,
		DisableCompression: true,
		ForceAttemptHTTP2:  false,
		TLSNextProto:       map[string]func(string, *tls.Conn) http.RoundTripper{},
	}
	return &HostClient{client: &http.Client{
		Transport:     transport,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

// Posted is what one post came to: CYFR's status and answer, or none.
type Posted struct {
	// Status is CYFR's status, 0 when none reached the service.
	Status int
	// Body is the answer's bytes, read up to hostapi.MaxAnswerBytes; none
	// for a refusal past that bound.
	Body []byte
	// Unsent is a call of which nothing was sent: no connection to CYFR was
	// made before it failed or its context ended, so nothing of it
	// happened.
	Unsent bool
}

// Room is what an answer asks of the count as its first piece is read,
// for the whole answer: the length it declares, or the answer bound when it
// declares none or more. True keeps the answer; false stops its read, and
// the answer is then one that did not arrive.
type Room func(bytes int64) bool

// Post posts one host call of callback, its signed header and its body,
// to the host API at hostURL, once, by ctx's deadline (the callback's
// timeout): CYFR's status and the answer's bytes; no status for a transport
// failure, a 200 answer past the bound, one room refused, or an answer whose
// read failed (cut short, or not read whole by the deadline), whatever its
// status; and Unsent where nothing was sent. A refusal, any status but 200,
// keeps its status where its body was past the bound or room refused it,
// with none of its body: its status is what a refusal says. room, when not
// nil, is asked once, before any of the answer is kept; an answer with no
// body asks for nothing.
func (h *HostClient) Post(ctx context.Context, hostURL, callback, header string, body []byte, room Room) Posted {
	resp, unsent, err := h.open(ctx, hostURL, callback, header, body)
	if err != nil {
		return Posted{Unsent: unsent}
	}
	defer resp.Body.Close()
	answer, reading := readAnswer(resp, room)
	switch {
	case reading == answerRead:
		return Posted{Status: resp.StatusCode, Body: answer}
	case reading == answerUnkept && resp.StatusCode != http.StatusOK:
		return Posted{Status: resp.StatusCode}
	default:
		return Posted{}
	}
}

// Open posts one host call as Post does and answers CYFR's response, its
// body the caller's to read and close; an error where no status reached
// the service, whether or not anything of the call was sent.
func (h *HostClient) Open(ctx context.Context, hostURL, callback, header string, body []byte) (*http.Response, error) {
	resp, _, err := h.open(ctx, hostURL, callback, header, body)
	return resp, err
}

// open posts one call and answers its response, or the failure and whether
// nothing of the call was sent: no connection to CYFR was made.
func (h *HostClient) open(ctx context.Context, hostURL, callback, header string, body []byte) (*http.Response, bool, error) {
	route, ok := hostapi.Route(callback)
	if !ok {
		return nil, true, hostapi.ErrUnknownCallback
	}
	var connected atomic.Bool
	trace := &httptrace.ClientTrace{GotConn: func(httptrace.GotConnInfo) { connected.Store(true) }}
	req, err := http.NewRequestWithContext(httptrace.WithClientTrace(ctx, trace), http.MethodPost,
		hostURL+route, bytes.NewReader(body))
	if err != nil {
		return nil, true, err
	}
	req.Header.Set(workerwire.AuthHeader, header)
	req.Header.Set("content-type", "application/json")
	resp, err := h.client.Do(req)
	if err != nil {
		// A connection that was never made sent nothing.
		return nil, !connected.Load(), err
	}
	return resp, false, nil
}

// answerReading is how an answer's body read.
type answerReading int

const (
	// answerRead: whole, within the bound.
	answerRead answerReading = iota
	// answerUnkept: past the bound, or refused its room, so none of it was
	// kept; a refusal's status still stands.
	answerUnkept
	// answerFailed: its read failed before its end, so it did not arrive.
	answerFailed
)

// readAnswer reads resp's body within hostapi.MaxAnswerBytes, room asked
// once before any of it is kept, and answers it, or why not.
func readAnswer(resp *http.Response, room Room) ([]byte, answerReading) {
	max := int64(hostapi.MaxAnswerBytes)
	r := bufio.NewReader(io.LimitReader(resp.Body, max+1))
	if _, err := r.Peek(1); errors.Is(err, io.EOF) {
		return nil, answerRead
	} else if err != nil {
		return nil, answerFailed
	}
	if room != nil {
		declared := max
		if resp.ContentLength >= 1 && resp.ContentLength <= max {
			declared = resp.ContentLength
		}
		if !room(declared) {
			return nil, answerUnkept
		}
	}
	answer, err := io.ReadAll(r)
	switch {
	case err != nil:
		return nil, answerFailed
	case int64(len(answer)) > max:
		return nil, answerUnkept
	}
	return answer, answerRead
}

// callWindow is a host call's own window, the callback's timeout.
const callWindow = time.Duration(hostapi.TimeoutMs) * time.Millisecond
