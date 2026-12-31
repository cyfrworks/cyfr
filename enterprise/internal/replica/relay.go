// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
)

const (
	// mostHead is the most bytes that say what a home asks for, mostKey how
	// long a key may be and mostPage the most a list of them has.
	mostHead = 4096
	mostKey  = 256
	mostPage = 1 << 20
	// mostBody is the most an S3 storage takes at once.
	mostBody = 5 << 30
	// smallWithin is how long the storage has for a claim, a delete and a list,
	// and bodyWithin for anything else, with bodyEach more for each mebibyte.
	// No home waits longer than a second more. What is not known to be done by
	// then may be done long after, and nobody counts on that it is not.
	smallWithin = 5 * time.Second
	bodyWithin  = 60 * time.Second
	bodyEach    = time.Second
	// headWithin is how long whoever connects has to say what it asks for.
	headWithin = 10 * time.Second
	// atOnce is how many things of one home are asked at once: what it commits,
	// a copy of it, the blobs that are stored, and what it has back.
	atOnce = 16
)

// claimKey is where a home's claim is, among what is its own.
const claimKey = "claim"

// families are what every other key of a home's begins with.
var families = []string{"log/", "base/", "blobs/"}

// isHomes is whether a home may name the key.
func isHomes(key string) bool {
	if key == claimKey {
		return true
	}
	for _, family := range families {
		if strings.HasPrefix(key, family) {
			return len(key) <= mostKey && IsKey(key)
		}
	}
	return false
}

// Group is the storage of a hosting group, as this node of it has it.
type Group struct {
	Storage Storage
	// Node is this node's id, and Prefix what every key begins with that is the
	// group's: nothing, or names that end with a slash.
	Node, Prefix string
	Log          *slog.Logger

	mu sync.Mutex
	// held is whether the storage was found to hold a write to its condition,
	// and unheld that it does not, which nothing here changes.
	held   bool
	unheld error
	// trial is the one that is under way, or nil.
	trial *trial
}

// trial is the storage being asked whether it holds a write to its condition,
// once for all who wait to know. There is one at a time, until what came of it is
// known: what it has found of the storage already may be yet to be said.
type trial struct {
	// over is closed once err is what came of it.
	over chan struct{}
	err  error
	// These are the group's mu's: waits is how many wait for it, and given whether it
	// was given up since nobody did, by ends.
	waits int
	given bool
	ends  context.CancelFunc
}

// Ready fails unless the storage answers, and holds a write to what is to be
// so for it. That it does is asked until it was once, for all who wait for it
// together. Each of them waits as long as it has itself.
func (g *Group) Ready(ctx context.Context) error {
	for {
		g.mu.Lock()
		if g.held || g.unheld != nil {
			defer g.mu.Unlock()
			return g.unheld
		}
		if ctx.Err() != nil {
			defer g.mu.Unlock()
			return fmt.Errorf("%w: %w", ErrSilent, context.Cause(ctx))
		}
		if g.trial == nil {
			g.trial = g.tries()
		}
		now := g.trial
		now.waits++
		g.mu.Unlock()
		over := false
		select {
		case <-now.over:
			over = true
		case <-ctx.Done():
		}
		g.mu.Lock()
		if now.waits--; now.waits == 0 && !over {
			now.given = true
			now.ends()
		}
		given := now.given
		g.mu.Unlock()
		if over && !(given && errors.Is(now.err, ErrSilent)) {
			return now.err
		}
		// It was given up before this one asked, and says nothing: there is another.
	}
}

// tries begins a trial. It is called with mu.
func (g *Group) tries() *trial {
	ctx, ends := context.WithTimeout(context.Background(), 2*smallWithin)
	now := &trial{over: make(chan struct{}), ends: ends}
	go func() {
		defer ends()
		now.err = Probe(ctx, prefixed{g.Storage, g.Prefix}, g.Node)
		g.mu.Lock()
		defer g.mu.Unlock()
		switch {
		case now.err == nil:
			g.held = true
		case errors.Is(now.err, ErrUnheld):
			g.unheld = now.err
		}
		g.trial = nil
		close(now.over)
	}()
	return now
}

// of is what is the home's own.
func (g *Group) of(home string) prefixed {
	return prefixed{g.Storage, g.Prefix + "homes/" + home + "/"}
}

// prefixed is a part of a storage, which has no name for anything else.
type prefixed struct {
	all    Storage
	prefix string
}

func (p prefixed) Get(ctx context.Context, key string) (Is, string, io.ReadCloser, int64) {
	return p.all.Get(ctx, p.prefix+key)
}
func (p prefixed) Put(ctx context.Context, key string, body Body, when If) (Is, string) {
	return p.all.Put(ctx, p.prefix+key, body, when)
}
func (p prefixed) Delete(ctx context.Context, key string) Is { return p.all.Delete(ctx, p.prefix+key) }
func (p prefixed) List(ctx context.Context, under, after string) (Is, []Listed, bool) {
	if after != "" {
		after = p.prefix + after
	}
	is, page, more := p.all.List(ctx, p.prefix+under, after)
	for i, one := range page {
		key, is := strings.CutPrefix(one.Key, p.prefix)
		if !is {
			return Unknown, nil, false
		}
		page[i].Key = key
	}
	return is, page, more
}

// Relay answers the home at the socket, which its own user alone reaches, with
// what of the storage is the home's: until that is closed.
func (g *Group) Relay(home, socket string, user, group int) (io.Closer, error) {
	own := g.of(home)
	return homesock.Open(socket, user, group, atOnce, func(ctx context.Context, conn net.Conn) {
		g.answer(ctx, own, conn)
	})
}

// asked is one question of a home's.
type asked struct {
	op, key, under, after string
	body                  Body
	when                  If
}

var errAsked = errors.New("it asks for nothing there is")

var isHash = regexp.MustCompile(`^[0-9a-f]{64}$`)

// asks reads the head of a question with a body of that size, which is all
// that one has and nothing else.
func asks(head []byte, size int64) (a asked, err error) {
	var said map[string]json.RawMessage
	if json.Unmarshal(head, &said) != nil {
		return a, errAsked
	}
	text := func(name string, is func(string) bool) (text string) {
		value, there := said[name]
		delete(said, name)
		if !there || len(value) == 0 || value[0] != '"' || json.Unmarshal(value, &text) != nil || !is(text) {
			err = errAsked
		}
		return text
	}
	any := func(string) bool { return true }
	switch a.op = text("op", any); a.op {
	case "get", "delete":
		a.key = text("key", isHomes)
	case "put":
		a.key = text("key", isHomes)
		a.body = Body{Size: size, Digest: text("sha256", isHash.MatchString)}
		if when, there := said["if"]; there {
			delete(said, "if")
			if a.when, err = conditions(when, err); err != nil {
				return a, errAsked
			}
		}
	case "list":
		a.under = text("under", func(under string) bool { return slices.Contains(families, under) })
		if _, there := said["after"]; there {
			a.after = text("after", func(after string) bool { return isHomes(after) && strings.HasPrefix(after, a.under) })
		}
	default:
		return a, errAsked
	}
	if err != nil || len(said) > 0 || size > mostBody || size > 0 && a.op != "put" ||
		a.key == claimKey && size > mostClaim {
		return a, errAsked
	}
	return a, nil
}

// conditions is what has to be so for a write: "absent", or a version.
func conditions(when json.RawMessage, before error) (If, error) {
	var word string
	if json.Unmarshal(when, &word) == nil && word == "absent" {
		return If{Absent: true}, before
	}
	var is map[string]string
	if json.Unmarshal(when, &is) != nil || len(is) != 1 || is["is"] == "" || strings.ContainsAny(is["is"], "\r\n") {
		return If{}, errAsked
	}
	return If{Is: is["is"]}, before
}

// within is how long the storage has for it, with a body of that size.
func (a asked) within(size int64) time.Duration {
	if a.key == claimKey || a.op == "delete" || a.op == "list" {
		return smallWithin
	}
	return bodyWithin + time.Duration(size>>20)*bodyEach
}

// said is an answer's head.
type said struct {
	Is      Is     `json:"is"`
	Version string `json:"version,omitempty"`
}

// answer answers the one question that comes by conn. What is none is not.
func (g *Group) answer(ctx context.Context, own prefixed, conn net.Conn) {
	_ = conn.SetReadDeadline(time.Now().Add(headWithin))
	head, size, err := homesock.Read(conn, mostHead)
	if err != nil {
		return
	}
	a, err := asks(head, size)
	if err != nil {
		return
	}
	within := a.within(a.body.Size)
	ctx, done := context.WithCancel(ctx)
	defer done()
	over := time.AfterFunc(within, done)
	defer over.Stop()
	_ = conn.SetDeadline(time.Now().Add(within))
	from := &io.LimitedReader{R: conn, N: size}
	answers := func(is said, body io.Reader, size int64) {
		// All of what was asked is read before it is answered, whatever the
		// storage took of it.
		if _, err := io.Copy(io.Discard, from); err != nil || from.N > 0 {
			return
		}
		head, err := json.Marshal(is)
		if err != nil {
			return
		}
		_ = conn.SetWriteDeadline(time.Now().Add(within))
		_ = homesock.Write(conn, head, body, size)
	}
	if err := g.Ready(ctx); err != nil {
		is := Unknown
		if errors.Is(err, ErrUnheld) {
			is = Refused
		}
		answers(said{Is: is}, nil, 0)
		return
	}
	switch a.op {
	case "get":
		is, version, body, size := own.Get(ctx, a.key)
		if is != Done {
			answers(said{Is: is}, nil, 0)
			return
		}
		defer body.Close()
		// How long it is, is known only now.
		within = a.within(size)
		over.Reset(within)
		answers(said{is, version}, body, size)
	case "put":
		a.body.Reader = from
		is, version := own.Put(ctx, a.key, a.body, a.when)
		answers(said{is, version}, nil, 0)
	case "delete":
		answers(said{Is: own.Delete(ctx, a.key)}, nil, 0)
	case "list":
		is, page, more := own.List(ctx, a.under, a.after)
		if is != Done {
			answers(said{Is: is}, nil, 0)
			return
		}
		text, err := pageOf(page, more)
		if err != nil {
			answers(said{Is: Unknown}, nil, 0)
			return
		}
		answers(said{Is: Done}, bytes.NewReader(text), int64(len(text)))
	}
}

// pageOf is a list as a home reads it.
func pageOf(page []Listed, more bool) ([]byte, error) {
	type listed struct {
		Key string `json:"key"`
		Age int64  `json:"age_s"`
	}
	keys := make([]listed, 0, len(page))
	for _, one := range page {
		keys = append(keys, listed{one.Key, int64(one.Age / time.Second)})
	}
	text, err := json.Marshal(struct {
		Keys []listed `json:"keys"`
		More bool     `json:"more"`
	}{keys, more})
	if err == nil && len(text) > mostPage {
		err = fmt.Errorf("a page of %d bytes", len(text))
	}
	return text, err
}

// Claim is the home's claim and its version, or nil where it has none.
func (g *Group) Claim(ctx context.Context, home string) (*Claim, string, error) {
	if err := g.Ready(ctx); err != nil {
		return nil, "", err
	}
	ctx, done := context.WithTimeout(ctx, smallWithin)
	defer done()
	is, version, body, _ := g.of(home).Get(ctx, claimKey)
	switch is {
	case Missing:
		return nil, "", nil
	case Done:
	default:
		return nil, "", failed("reading the home's claim", is)
	}
	defer body.Close()
	text, err := io.ReadAll(io.LimitReader(body, mostClaim+1))
	if err != nil {
		return nil, "", fmt.Errorf("%w: %w", ErrSilent, err)
	}
	claim, err := ReadClaim(text)
	if err == nil && claim.Home != home {
		err = ErrNoClaim
	}
	return &claim, version, err
}

// Forget takes all there is of the home out of the storage, where the home is
// this node's. It is written down first that it is removed, so that no node
// opens it by what is there still, and the claim goes last: where not all of it
// went, asking again takes the rest. What is another node's stays.
func (g *Group) Forget(ctx context.Context, home string) error {
	claim, version, err := g.Claim(ctx, home)
	if err != nil {
		return err
	}
	if claim == nil {
		return nil
	}
	if claim.Owner != g.Node || claim.OfferedTo != "" {
		g.Log.Warn("a home that is removed here is another node's, and stays in the object storage", "home", home)
		return nil
	}
	own := g.of(home)
	if !claim.Retired {
		text, err := claim.removed().text()
		if err != nil {
			return err
		}
		put, done := context.WithTimeout(ctx, smallWithin)
		is, _ := own.Put(put, claimKey, bodyOf(text), If{Is: version})
		done()
		if is != Done {
			return failed("writing down that the home is removed", is)
		}
	}
	for _, family := range families {
		for after := ""; ; {
			listing, done := context.WithTimeout(ctx, smallWithin)
			is, page, more := own.List(listing, family, after)
			done()
			if is != Done {
				return failed("a list of what the home has there", is)
			}
			if more && (len(page) == 0 || page[len(page)-1].Key <= after) {
				return fmt.Errorf("%w: a list of what the home has there does not go on", ErrSilent)
			}
			for _, one := range page {
				deleting, done := context.WithTimeout(ctx, smallWithin)
				is := own.Delete(deleting, one.Key)
				done()
				if is != Done {
					return failed("deleting what the home has there", is)
				}
				after = one.Key
			}
			if !more {
				break
			}
		}
	}
	deleting, done := context.WithTimeout(ctx, smallWithin)
	defer done()
	if is := g.pages().Delete(deleting, home); is != Done {
		return failed("deleting where the home kept something", is)
	}
	if is := own.Delete(deleting, claimKey); is != Done {
		return failed("deleting the home's claim", is)
	}
	return nil
}
