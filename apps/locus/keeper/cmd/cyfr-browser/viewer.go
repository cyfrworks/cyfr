// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"slices"
	"syscall"
	"time"
)

// A person sees and uses the browser over one connection to its screen's
// VNC server at a time (screen.go), whose bytes the driver carries both
// ways and never reads. A `req` of op `screen` ends the connection that stands,
// brings its window to the front and opens its own, and its id names it from
// then on. Its `screensize` says that the person sees it at another size: the
// screen takes that, and the connection goes on. Each way the bytes go in order, numbered from 0, each
// message at most screenPart of them, and at most screenInFlight messages
// are unacknowledged: the vectors' screen. That is what keeps the driver's
// output within the tail its session keeps, with a response's chunk and a
// call beside it. A stream with a piece missing is no stream, so a message
// out of turn ends the connection, as does either side's `screenend`; the
// screen itself, and what is on it, stays as it is for the next.
const (
	screenPart     = 16 << 10
	screenInFlight = 4
)

// The server draws at most screenRate pictures a second, and its bytes go
// up in turns, no more often, each of as many messages as may be on their
// way: the host takes a turn's in a call or two and acknowledges them in
// one. The service that carries its calls takes a bounded number of one
// person's for all their programs (Prima.LocusBackends.max_nonces/0), which
// a screen sent on piece by piece, as its server writes it, would use up.
// What the server writes within screenPause of its last goes in the same
// message.
const (
	screenRate  = 30
	screenTurn  = time.Second / screenRate
	screenPause = 2 * time.Millisecond
	// restWait is how long the screen keeps the size of a view that ended.
	restWait = time.Second
)

type screenMessage struct {
	T     string `json:"t"`
	ID    int64  `json:"id"`
	Seq   int64  `json:"seq"`
	Bytes string `json:"bytes"`
}

type screenackMessage struct {
	T   string `json:"t"`
	ID  int64  `json:"id"`
	Seq int64  `json:"seq"`
}

type screenendMessage struct {
	T  string `json:"t"`
	ID int64  `json:"id"`
}

// viewer is one connection, to see thread win. done closes when it ends and
// wrote once nothing more of the host's is written to it; room holds a token
// for each message to the host not yet acknowledged, and typed the bytes of
// the host's not yet written.
type viewer struct {
	id            int64
	win           string
	conn          net.Conn
	done          chan struct{}
	readDone      chan struct{}
	wrote         chan struct{}
	room          chan struct{}
	typed         chan []byte
	sent, acked   int64
	next, written int64
}

// viewers orders every change of the one connection there is, on the serve
// loop's goroutine: the one that stands is retired first, and only once its
// server has let go of it, and an opening before it has finished, does the
// window come to the front and its connection open. So nothing typed for one
// window reaches another. The screen takes the size of each one's view in
// that same order, as it changes the last alone, and its own once nobody sees
// it.
type viewers struct {
	b       *browser
	s       *slot
	ctx     context.Context
	events  chan<- event
	now     *viewer
	retired <-chan struct{}
	last    *opening
	closing *viewer
}

// opening is a connection being made, waited for until it is made, ended or
// superseded, or the screen taking another size; end has it given up, with what
// brings its window to the front, and done closes once it has finished either
// way.
type opening struct {
	id     int64
	win    string
	waited bool
	// later is the size its view took while it was being made, if any.
	later *size
	// rest says that it is no connection, but the screen going back to its
	// unwatched size.
	rest bool
	end  context.CancelFunc
	done chan struct{}
}

// errEnded answers a request for a screen that was ended, or superseded by a
// newer one's, before it opened.
var errEnded = &failure{Code: "ended", Message: "The screen was closed before it opened."}

var errRetiring = &failure{Code: "not_shown", Message: "The screen has not finished closing its earlier connection."}

// open ends the connection that stands, and one still opening, and makes the
// request's, beside the serve loop.
func (vs *viewers) open(r request) error {
	var view struct{ Width, Height int }
	if json.Unmarshal(r.Args, &view) != nil || view.Width < 1 || view.Height < 1 {
		return vs.s.ready(r.ID, answer(nil, badRequest("The request says no size to show the screen at.")))
	}
	err := vs.end()
	vs.next(&opening{id: r.ID, win: r.Win, waited: true}, func(ctx context.Context) {
		conn, err := vs.b.watch(ctx, r.Win, size{view.Width, view.Height})
		vs.events <- event{kind: "opened", id: r.ID, conn: conn, err: err}
	})
	return err
}

// rest has the screen go back to its unwatched size once nobody has seen it
// for restWait, in which another page may take it over.
func (vs *viewers) rest() {
	if vs.now != nil || vs.last == nil || vs.last.waited || vs.last.rest {
		return
	}
	vs.next(&opening{rest: true}, func(ctx context.Context) {
		select {
		case <-time.After(restWait):
		case <-ctx.Done():
			return
		}
		vs.give(ctx, unwatched)
	})
}

// fit gives the screen the size of its connection's view, now view. One that
// still waits for its turn gives way to it, and it to the connection's end.
func (vs *viewers) fit(view size) {
	vs.next(&opening{}, func(ctx context.Context) { vs.give(ctx, screenFor(view)) })
}

func (vs *viewers) give(ctx context.Context, to size) {
	if err := <-vs.b.screen.resize(ctx, to); err != nil && ctx.Err() == nil {
		fmt.Fprintf(vs.b.log, "cyfr-browser: %v\n", err)
	}
}

// next runs do, which makes o, beside the serve loop once the connection
// that stood is retired and the opening before o, now given up, has finished.
func (vs *viewers) next(o *opening, do func(context.Context)) {
	ctx, end := context.WithCancelCause(vs.ctx)
	before, retired := vs.last, vs.retired
	if before != nil {
		before.end()
	}
	o.end, o.done = func() { end(context.Canceled) }, make(chan struct{})
	vs.last = o
	waited := o.waited
	go func() {
		defer close(o.done)
		if before != nil {
			<-before.done
		}
		if retired != nil {
			select {
			case <-retired:
			default:
				var timeout <-chan time.Time
				if waited {
					timer := time.NewTimer(retireWait)
					defer timer.Stop()
					timeout = timer.C
				}
				select {
				case <-retired:
				case <-timeout:
					end(errRetiring)
				case <-ctx.Done():
				}
			}
		}
		do(ctx)
	}()
}

// opened takes a connection made, or answers why there is none.
func (vs *viewers) opened(e event) error {
	if !vs.opening(e.id) {
		if e.conn != nil {
			e.conn.Close()
		}
		return vs.s.ready(e.id, answer(nil, errEnded))
	}
	vs.last.waited = false
	if e.err != nil {
		return vs.s.ready(e.id, answer(nil, e.err))
	}
	if !slices.Contains(vs.b.stand().Names, vs.last.win) {
		e.conn.Close()
		return vs.s.ready(e.id, answer(nil, errNoWindow))
	}
	if err := vs.s.ready(e.id, answer(struct{}{}, nil)); err != nil {
		e.conn.Close()
		return err
	}
	v := &viewer{id: e.id, win: vs.last.win, conn: e.conn, done: make(chan struct{}), readDone: make(chan struct{}), wrote: make(chan struct{}),
		room: make(chan struct{}, screenInFlight), typed: make(chan []byte, screenInFlight)}
	vs.now = v
	go v.read(vs.events)
	go v.write(vs.events)
	if later := vs.last.later; later != nil {
		vs.fit(*later)
	}
	return nil
}

// opening says whether id names the connection being made.
func (vs *viewers) opening(id int64) bool {
	return vs.last != nil && vs.last.waited && vs.last.id == id
}

// read carries the screen's bytes to the serve loop, a turn at a time, as
// the host makes room.
func (v *viewer) read(events chan<- event) {
	defer close(v.readDone)
	for {
		var turn <-chan time.Time
		for n := range screenInFlight {
			select {
			case v.room <- struct{}{}:
			case <-v.done:
				return
			}
			data, err := v.part(n == 0)
			if n == 0 {
				turn = time.After(screenTurn)
			}
			if len(data) > 0 {
				v.emit(events, event{kind: "drawn", id: v.id, text: data})
			} else {
				<-v.room
			}
			if err != nil {
				v.emit(events, event{kind: "closed", id: v.id})
				return
			}
			if len(data) < screenPart {
				break
			}
		}
		select {
		case <-turn:
		case <-v.done:
			return
		}
	}
}

// part reads the screen's next bytes, at most a message's, until the server
// pauses; it waits for the first of them when wait says so.
func (v *viewer) part(wait bool) ([]byte, error) {
	data, n := make([]byte, screenPart), 0
	for n < len(data) {
		var until time.Time
		if !wait || n > 0 {
			until = time.Now().Add(screenPause)
		}
		if err := v.conn.SetReadDeadline(until); err != nil {
			return data[:n], err
		}
		select {
		case <-v.done:
			return data[:n], net.ErrClosed
		default:
		}
		got, err := v.conn.Read(data[n:])
		n += got
		if errors.Is(err, os.ErrDeadlineExceeded) {
			break
		}
		if err != nil {
			return data[:n], err
		}
	}
	return data[:n], nil
}

// write writes the host's bytes to the screen and says each piece written.
func (v *viewer) write(events chan<- event) {
	defer close(v.wrote)
	for {
		select {
		case data := <-v.typed:
			select {
			case <-v.done:
				return
			default:
			}
			if _, err := v.conn.Write(data); err != nil {
				v.emit(events, event{kind: "closed", id: v.id})
				return
			}
			v.emit(events, event{kind: "written", id: v.id})
		case <-v.done:
			return
		}
	}
}

func (v *viewer) emit(events chan<- event, e event) {
	select {
	case events <- e:
	case <-v.done:
	}
}

// of answers the connection id names, nil when it has ended.
func (vs *viewers) of(id int64) *viewer {
	if vs.now == nil || vs.now.id != id {
		return nil
	}
	return vs.now
}

// keep stops the view of a thread without windows. Its notification waits
// for Xvnc even while the serve loop answers other requests.
func (vs *viewers) keep(names []string) {
	if vs.now != nil && !slices.Contains(names, vs.now.win) {
		vs.closing = vs.now
		vs.stop()
		vs.rest()
	}
}

func (vs *viewers) closedView() <-chan struct{} {
	if vs.closing == nil {
		return nil
	}
	return vs.retired
}

// end ends the connection and says so.
func (vs *viewers) end() error {
	v := vs.now
	if v == nil {
		return nil
	}
	vs.stop()
	return vs.s.write(screenendMessage{T: "screenend", ID: v.id})
}

// stop ends the connection with nothing said.
func (vs *viewers) stop() {
	v := vs.now
	if v == nil {
		return
	}
	vs.now = nil
	close(v.done)
	retired := make(chan struct{})
	vs.retired = retired
	go func() {
		if v.retire(vs.ctx) {
			close(retired)
		}
	}()
}

// retire drops pending writes and waits for the server to process the input it
// already received. An unconfirmed retirement keeps the next view from opening.
func (v *viewer) retire(ctx context.Context) bool {
	defer v.conn.Close()
	cancel := context.AfterFunc(ctx, func() { _ = v.conn.Close() })
	defer cancel()
	_ = v.conn.SetDeadline(time.Now())
	<-v.wrote
	<-v.readDone
	half, ok := v.conn.(interface{ CloseWrite() error })
	if !ok {
		return true
	}
	_ = half.CloseWrite()
	_ = v.conn.SetReadDeadline(time.Time{})
	_, err := io.Copy(io.Discard, v.conn)
	return err == nil || errors.Is(err, syscall.ECONNRESET)
}

// take acts on one event of a connection's; one of a connection that has
// ended is passed over.
func (vs *viewers) take(e event) error {
	if vs.opening(e.id) {
		switch e.kind {
		case "screenend":
			vs.last.waited = false
			vs.last.end()
		case "screensize":
			vs.last.later = &e.view
		}
		return nil
	}
	v := vs.of(e.id)
	if v == nil {
		return nil
	}
	switch e.kind {
	case "drawn":
		seq := v.sent
		v.sent++
		return vs.s.write(screenMessage{T: "screen", ID: v.id, Seq: seq, Bytes: base64.StdEncoding.EncodeToString(e.text)})
	case "written":
		seq := v.written
		v.written++
		return vs.s.write(screenackMessage{T: "screenack", ID: v.id, Seq: seq})
	case "screen":
		if e.failed || e.seq != v.next || len(e.text) > screenPart || v.next-v.written >= screenInFlight {
			return vs.end()
		}
		v.next++
		v.typed <- e.text
	case "screenack":
		// The host holds every message up to this one.
		for ; v.acked <= e.seq && v.acked < v.sent; v.acked++ {
			<-v.room
		}
	case "screensize":
		vs.fit(e.view)
	case "screenend":
		vs.stop()
	case "closed":
		return vs.end()
	}
	return nil
}
