// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	"encoding/base64"
	"errors"
	"net"
	"os"
	"time"
)

// A person sees and uses the browser over one connection to its screen's
// VNC server at a time (screen.go), whose bytes the driver carries both
// ways and never reads. A `req` of op `screen` brings its window to the
// front and opens the connection, and its id names it from then on; a newer
// one ends the older. Each way the bytes go in order, numbered from 0, each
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
// up in turns, as often at the most, each of
// as many messages as may be on their way: the host takes a turn's in a
// call or two and acknowledges them in one, and the service that carries
// its calls takes a bounded number of one person's for all their programs
// (Prima.LocusBackends.max_nonces/0), which a screen drawn piece by piece
// as its server writes it would use up. What the server writes within
// screenPause of its last goes in the same message.
const (
	screenRate  = 30
	screenTurn  = time.Second / screenRate
	screenPause = 2 * time.Millisecond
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

// viewer is one connection. done closes when it ends; room holds a token
// for each message to the host not yet acknowledged, and typed the bytes
// of the host's not yet written.
type viewer struct {
	id            int64
	conn          net.Conn
	done          chan struct{}
	room          chan struct{}
	typed         chan []byte
	sent, acked   int64
	next, written int64
}

// viewers holds the one connection there is, on the serve loop's goroutine.
type viewers struct {
	b      *browser
	s      *slot
	events chan<- event
	now    *viewer
}

// open brings the request's window to the front and connects to the screen,
// beside the serve loop.
func (vs *viewers) open(r request) {
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), opWait)
		defer cancel()
		conn, err := vs.b.watch(ctx, r.Win)
		vs.events <- event{kind: "opened", id: r.ID, conn: conn, err: err}
	}()
}

// opened takes a connection made, or answers why there is none.
func (vs *viewers) opened(e event) error {
	if e.err != nil {
		return vs.s.ready(e.id, answer(nil, e.err))
	}
	if err := vs.s.ready(e.id, answer(struct{}{}, nil)); err != nil {
		e.conn.Close()
		return err
	}
	if vs.now != nil && vs.now.id > e.id {
		e.conn.Close()
		return vs.s.write(screenendMessage{T: "screenend", ID: e.id})
	}
	if err := vs.end(); err != nil {
		e.conn.Close()
		return err
	}
	v := &viewer{id: e.id, conn: e.conn, done: make(chan struct{}), room: make(chan struct{}, screenInFlight),
		typed: make(chan []byte, screenInFlight)}
	vs.now = v
	go v.read(vs.events)
	go v.write(vs.events)
	return nil
}

// read carries the screen's bytes to the serve loop, a turn at a time, as
// the host makes room.
func (v *viewer) read(events chan<- event) {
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
				events <- event{kind: "drawn", id: v.id, text: data}
			} else {
				<-v.room
			}
			if err != nil {
				events <- event{kind: "closed", id: v.id}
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
	for {
		select {
		case data := <-v.typed:
			if _, err := v.conn.Write(data); err != nil {
				events <- event{kind: "closed", id: v.id}
				return
			}
			events <- event{kind: "written", id: v.id}
		case <-v.done:
			return
		}
	}
}

// of answers the connection id names, nil when it has ended.
func (vs *viewers) of(id int64) *viewer {
	if vs.now == nil || vs.now.id != id {
		return nil
	}
	return vs.now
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
	if vs.now != nil {
		close(vs.now.done)
		vs.now.conn.Close()
		vs.now = nil
	}
}

// take acts on one event of a connection's; one of a connection that has
// ended is passed over.
func (vs *viewers) take(e event) error {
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
		if e.failed || e.seq != v.next || len(e.text) > screenPart {
			return vs.end()
		}
		v.next++
		select {
		case v.typed <- e.text:
		default:
			return vs.end()
		}
	case "screenack":
		// The host holds every message up to this one.
		for ; v.acked <= e.seq && v.acked < v.sent; v.acked++ {
			<-v.room
		}
	case "screenend":
		vs.stop()
	case "closed":
		return vs.end()
	}
	return nil
}
