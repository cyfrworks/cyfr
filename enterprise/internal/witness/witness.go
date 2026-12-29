// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package witness is this node as the rollback witness of its homes: it keeps, in
// hostd.db and so outside of all that a home has, how far each has come, and says
// so to that home before it opens. A home whose files were put back finds out by
// that. What is kept is two numbers that only rise, and nothing of what is in a
// home. contracts/vectors/witness_wire.json has what the two say to each other.
package witness

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"log/slog"
	"net"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Rows are where it is written down: hostd.db.
type Rows interface {
	Witnessed(home string) (store.Mark, error)
	// Witness has the greater of each number be on the disk once it answers.
	Witness(home string, told store.Mark) (store.Mark, error)
}

// Witness is the one of this node.
type Witness struct {
	Rows Rows
	Log  *slog.Logger

	mu sync.Mutex
	// rises are closed as the home of that id comes further, for whoever waits.
	rises map[string]chan struct{}
}

// Kept is how far the home has come, as it is on the disk.
func (w *Witness) Kept(home string) (store.Mark, error) { return w.Rows.Witnessed(home) }

// Keep has it be known that the home has come so far, and is the furthest that is
// known by then: both are on the disk once this answers. Neither number ever goes
// down, whoever says what.
func (w *Witness) Keep(home string, told store.Mark) (store.Mark, error) {
	if is, err := w.Kept(home); err != nil || is.Covers(told) {
		return is, err
	}
	is, err := w.Rows.Witness(home, told)
	if err != nil {
		return is, err
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if rises := w.rises[home]; rises != nil {
		close(rises)
		delete(w.rises, home)
	}
	return is, nil
}

// Rises is closed once the home has come further than it had as this was asked.
func (w *Witness) Rises(home string) <-chan struct{} {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.rises == nil {
		w.rises = map[string]chan struct{}{}
	}
	if w.rises[home] == nil {
		w.rises[home] = make(chan struct{})
	}
	return w.rises[home]
}

const (
	// atOnce is how many of a home's questions are answered at once.
	atOnce = 2
	// ahead is how often at once a home that comes further has that written down as
	// it says so, and each how often it has once it did so many times: every home's
	// row is in one file, which none is to keep busy. What waits is answered all the
	// same within what the wire has.
	ahead = 10
	each  = time.Second
)

// answers is the witness as one home is answered by it.
type answers struct {
	*Witness
	home string

	mu sync.Mutex
	// next is when the home has had as much written down as one each would be.
	next time.Time
	// silent is whether what is kept was not to be had the last time.
	silent bool
}

// errRoot is of a home that would be root's: nothing keeps it from another's then.
var errRoot = errors.New("a home that is root's has no witness")

// Answer answers the home at the socket, which its own user alone reaches, until
// that is closed: how far the home has come, and that it has come further. No
// other home is told anything there, or changes anything.
func (w *Witness) Answer(home, socket string, user, group int) (io.Closer, error) {
	if user == 0 {
		return nil, errRoot
	}
	a := &answers{Witness: w, home: home}
	return homesock.Open(socket, user, group, atOnce, a.answer)
}

// answer answers one question. What is none is not answered.
func (a *answers) answer(ctx context.Context, conn net.Conn) {
	within := time.Now().Add(answersWithin)
	_ = conn.SetReadDeadline(within)
	var length [prefix]byte
	if _, err := io.ReadFull(conn, length[:]); err != nil {
		return
	}
	long := binary.BigEndian.Uint32(length[:])
	if long > mostText {
		return
	}
	text := make([]byte, long)
	if _, err := io.ReadFull(conn, text); err != nil {
		return
	}
	question, err := reads(text)
	if err != nil {
		return
	}
	_ = conn.SetWriteDeadline(within.Add(writesWithin))
	if question.home != a.home {
		_, _ = conn.Write(answered(refused, store.Mark{}))
		return
	}
	// The disk may take longer than whoever asks waits. What it comes to then is as
	// it is, and is not said: it is asked for again.
	says := make(chan []byte, 1)
	go func() { says <- a.keeps(ctx, question.told) }()
	timer := time.NewTimer(time.Until(within))
	defer timer.Stop()
	select {
	case said := <-says:
		_, _ = conn.Write(said)
	case <-timer.C:
		_, _ = conn.Write(answered(unknown, store.Mark{}))
		_ = conn.Close()
		<-says // Nothing is written down of the home once its socket is closed.
	}
}

// keeps is what is said to a home that asks how far it has come, or that tells it
// where told is not nil.
func (a *answers) keeps(ctx context.Context, told *store.Mark) []byte {
	is, err := a.Kept(a.home)
	if err == nil && told != nil && !is.Covers(*told) {
		if !a.paces(ctx) {
			return answered(unknown, store.Mark{})
		}
		is, err = a.Keep(a.home, *told)
	}
	if err == nil && (is.Generation > mostNumber || is.AuthorityRev > mostNumber) {
		err = errors.New("it is more than anybody spells")
	}
	a.mu.Lock()
	news := err != nil && !a.silent
	a.silent = err != nil
	a.mu.Unlock()
	switch {
	case news:
		a.Log.Error("how far a home has come is not to be had or kept, and it is told so", "home", a.home, "why", err)
		fallthrough
	case err != nil:
		return answered(unknown, store.Mark{})
	case is.Generation == 0:
		return answered(nothing, store.Mark{})
	}
	return answered(kept, is)
}

// paces waits until one more may be written down of the home, and is whether its
// socket is there still.
func (a *answers) paces(ctx context.Context) bool {
	a.mu.Lock()
	if first := time.Now().Add(-ahead * each); a.next.Before(first) {
		a.next = first
	}
	a.next = a.next.Add(each)
	wait := time.Until(a.next)
	a.mu.Unlock()
	if wait <= 0 {
		return true
	}
	select {
	case <-time.After(wait):
		return true
	case <-ctx.Done():
		return false
	}
}
