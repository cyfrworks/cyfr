// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package listener

import (
	"context"
	"errors"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
)

const (
	// RequestBytes is what a request holds beside its body: its goroutines'
	// stacks, its connection's buffers and its head as read. So a role's room for
	// bodies bounds how many requests it has under way as well.
	RequestBytes = 16 << 10
	// ValueBytes is what one value of a body holds at most as its JSON is read,
	// its list's growth among it: the smallest, a number or a text of no more
	// than its quotes, takes 94 to 114. So a body of nothing but such values
	// holds some fifty times its length, and is asked for as that.
	ValueBytes = 128
)

// Why a home's body was not taken, beside one that was not read whole.
var (
	// ErrNoRoom is one the role had no room for within the body's own time. Its
	// request is refused as one that may be made again; the body may have been
	// read or not.
	ErrNoRoom = errors.New("listener: there was no room for the body")
	// ErrHeavy is one that holds more, once read, than one home may at all.
	ErrHeavy = errors.New("listener: the body holds more values than are read")
)

// Held is the room one request has of its role's count for what it says, from
// before its body is read until the last who needs it is done: the request
// itself, until Return, and whoever Keeps it, for what goes on when the request
// is over. A nil Held is no room, and needs no giving back.
type Held struct {
	holders  atomic.Int64
	grants   []*count.Grant
	returned sync.Once
}

// Keep has the room held until done is called, too.
func (h *Held) Keep() (done func()) {
	if h == nil {
		return func() {}
	}
	h.holders.Add(1)
	return sync.OnceFunc(h.leaves)
}

// Return is the request's own end of the room.
func (h *Held) Return() {
	if h != nil {
		h.returned.Do(h.leaves)
	}
}

func (h *Held) leaves() {
	if h.holders.Add(-1) > 0 {
		return
	}
	for _, g := range h.grants {
		g.Return()
	}
}

// TakeBody is the body of home's request r, read to max bytes, and the room it
// has of room, its caller's to give back: asked for before the body is read, by
// its declared length, or by max for one that declares none, with RequestBytes
// beside it, and once it is read for the values it holds, before anyone reads
// them. The waits for room and the read are within BodyTimeout together, and no
// longer than ctx lasts. A body that is not taken holds nothing.
func TakeBody(ctx context.Context, w http.ResponseWriter, r *http.Request, room *count.Count, home string, max int) ([]byte, *Held, error) {
	most := int64(max)
	switch {
	case r.ContentLength > most:
		return nil, nil, ErrDeclared
	case r.ContentLength >= 0:
		most = r.ContentLength
	}
	by := time.Now().Add(BodyTimeout)
	asking, cancel := context.WithDeadline(ctx, by)
	defer cancel()
	h := &Held{}
	h.holders.Store(1)
	if !h.asks(asking, room, home, RequestBytes+most) {
		return nil, nil, ErrNoRoom
	}
	body, err := readBody(ctx, w, r, max, by)
	if err != nil {
		h.Return()
		return nil, nil, err
	}
	// The room beside the body is what the few values of a common message hold.
	if more := ValueBytes*values(body) - RequestBytes; more > 0 {
		switch {
		case RequestBytes+most+more > room.Share():
			err = ErrHeavy
		case !h.asks(asking, room, home, more):
			err = ErrNoRoom
		}
		if err != nil {
			h.Return()
			return nil, nil, err
		}
	}
	return body, h, nil
}

func (h *Held) asks(ctx context.Context, room *count.Count, home string, bytes int64) bool {
	g, ok := room.AskOf(ctx, home, bytes)
	if ok {
		h.grants = append(h.grants, g)
	}
	return ok
}

// values is how many values body holds as JSON, or more: a value begins the
// document, or follows an opening, a comma or a colon outside its strings. A
// string runs from an unescaped quote to the next, as JSON's reader reads one
// (wirejson.Depth), so what a line of text holds is one value.
func values(body []byte) int64 {
	n := int64(1)
	inString, escaped := false, false
	for _, b := range body {
		switch {
		case !inString:
			switch b {
			case '"':
				inString = true
			case '[', '{', ',', ':':
				n++
			}
		case escaped:
			escaped = false
		case b == '\\':
			escaped = true
		case b == '"':
			inString = false
		}
	}
	return n
}
