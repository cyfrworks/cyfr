// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homekeys

import (
	"context"
	"errors"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const (
	home  = "abcdefghijklmnop"
	other = "qrstuvwxyz234567"
)

var (
	keyHex     = strings.Repeat("0a", 32)
	anotherHex = strings.Repeat("0b", 32)
	bounded    = 10 * time.Second
)

// asked is one question the keeper was asked, answered once by the test.
type asked struct {
	ctx    context.Context
	req    protocol.Request
	answer chan<- answer
}

type answer struct {
	reply any
	err   error
}

func says(hex string) answer { return answer{reply: protocol.NewHomeKeyed("", hex)} }

func refuses(code string) answer { return answer{err: &keeperclient.Refusal{Code: code}} }

// keeper hands the test each question, and holds whoever asks until the test
// answered it, whatever their context.
type keeper struct{ questions chan asked }

func (k keeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	a := make(chan answer, 1)
	k.questions <- asked{ctx, req, a}
	got := <-a
	return got.reply, got.err
}

// next is the keeper's next question, within a bound.
func (k keeper) next(t *testing.T) asked {
	t.Helper()
	select {
	case a := <-k.questions:
		return a
	case <-time.After(bounded):
		t.Fatal("the keeper was not asked")
		return asked{}
	}
}

// answering is a keeper that answers each question as it says.
type answering func(req protocol.Request) answer

func (a answering) Ask(_ context.Context, req protocol.Request) (any, error) {
	got := a(req)
	return got.reply, got.err
}

// clock is the time the keys go by, which stands still but for the test.
type clock struct{ at atomic.Int64 }

func (c *clock) now() time.Duration       { return time.Duration(c.at.Load()) }
func (c *clock) advances(d time.Duration) { c.at.Add(int64(d)) }

func keysOf(k Keeper) (*Keys, *clock) {
	keys, c := New(k, "wrk_1"), &clock{}
	keys.Clock, keys.Every, keys.Again = c.now, time.Millisecond, time.Millisecond
	return keys, c
}

func known(t *testing.T, hex string) Known {
	t.Helper()
	key, ok := macenvelope.DecodeRoot(hex)
	if !ok {
		t.Fatalf("%q is no key", hex)
	}
	return Known{Key: key}
}

// A home is known by the key the keeper has for the role that asks, from when it
// was asked for on; by none where the keeper knows no such home; and nobody can
// say where it does not answer, or answers something else.
func TestAHomeIsWhatTheKeeperSaysItIs(t *testing.T) {
	k := keeper{make(chan asked)}
	keys, c := keysOf(k)
	c.advances(7 * time.Second)
	for what, a := range map[string]answer{
		"known": says(keyHex), "unknown": refuses(protocol.CodeUnknownHome), "a file not as it should be": refuses(protocol.CodeUnreadHome), "a file nobody could read": refuses(protocol.CodeUnavailable),
		"a channel lost": {err: keeperclient.ErrChannelLost}, "another reply": {reply: protocol.NewAssigned("")}, "no key": says("0a"), "nothing": {},
	} {
		type got struct {
			known Known
			err   error
		}
		done := make(chan got, 1)
		go func() {
			known, err := keys.Of(context.Background(), home)
			done <- got{known, err}
		}()
		q := k.next(t)
		if q.req.Type != protocol.TypeHomeKey || q.req.HomeID != home || q.req.Service != "wrk_1" {
			t.Fatalf("the keeper was asked %+v", q.req)
		}
		if by, bound := q.ctx.Deadline(); !bound || time.Until(by) > askedWithin {
			t.Errorf("%s: the keeper has until %v to say (%v)", what, by, bound)
		}
		began := c.now()
		c.advances(time.Second) // the word is as old as the question
		q.answer <- a
		g := <-done
		switch what {
		case "known":
			if g.err != nil || !g.known.Key.Equal(known(t, keyHex).Key) || g.known.Said != began {
				t.Errorf("%s: %v, said at %v, %v", what, g.known.Key, g.known.Said, g.err)
			}
		case "unknown":
			if !errors.Is(g.err, ErrUnknown) || errors.Is(g.err, ErrUnread) || !g.known.Key.Zero() {
				t.Errorf("%s: %v, %v", what, g.known.Key, g.err)
			}
		case "a file not as it should be":
			if !errors.Is(g.err, ErrUnknown) || !errors.Is(g.err, ErrUnread) || !g.known.Key.Zero() {
				t.Errorf("%s: %v, %v", what, g.known.Key, g.err)
			}
		default:
			if g.err == nil || errors.Is(g.err, ErrUnknown) || !g.known.Key.Zero() {
				t.Errorf("%s: %v, %v", what, g.known.Key, g.err)
			}
		}
	}
}

// What the keeper says once its asker's time is over is no answer.
func TestAWordAfterItsAskersEndIsNone(t *testing.T) {
	k := keeper{make(chan asked)}
	keys, _ := keysOf(k)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { _, err := keys.Of(ctx, home); done <- err }()
	q := k.next(t)
	cancel()
	q.answer <- says(keyHex)
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatalf("answered %v", err)
	}
}

// No more questions after homes that somebody only says to be are out at once
// than the bound, whoever asks: one more waits for one of them to be answered,
// or for its own end.
func TestQuestionsOutAtOnceAreBounded(t *testing.T) {
	k := keeper{make(chan asked)}
	keys, _ := keysOf(k)
	done := make(chan error, atOnce+1)
	of := func(ctx context.Context) { _, err := keys.Of(ctx, home); done <- err }
	var out []asked
	for range atOnce {
		go of(context.Background())
		out = append(out, k.next(t))
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	of(ctx) // a question asked of the keeper would hold it here
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatalf("one past the bound was answered %v", err)
	}
	go of(context.Background())
	out[0].answer <- says(keyHex)
	last := k.next(t)
	for _, q := range append(out[1:], last) {
		q.answer <- says(keyHex)
	}
	for range atOnce + 1 {
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
}

// until runs Until and answers its why, within a bound.
func until(t *testing.T, keys *Keys, ctx context.Context, by Known) <-chan string {
	t.Helper()
	why := make(chan string, 1)
	go func() { why <- keys.Until(ctx, home, by) }()
	return why
}

func isWhy(t *testing.T, why <-chan string, want string) {
	t.Helper()
	select {
	case got := <-why:
		if got != want {
			t.Fatalf("the home is known no more for %q, not %q", got, want)
		}
	case <-time.After(bounded):
		t.Fatalf("the home is still known; %q was due", want)
	}
}

func isKnown(t *testing.T, why <-chan string) {
	t.Helper()
	select {
	case got := <-why:
		t.Fatalf("the home is known no more for %q", got)
	default:
	}
}

// A home is asked after again and again, and is known for as long as the keeper
// says the same key, or cannot say for a while; and no more once it says another
// or none.
func TestAHomeIsKnownUntilTheKeeperSaysOtherwise(t *testing.T) {
	for what, c := range map[string]struct {
		last answer
		why  string
	}{"its file gone": {refuses(protocol.CodeUnknownHome), Gone}, "its file not as it should be": {refuses(protocol.CodeUnreadHome), Unread}, "another key": {says(anotherHex), Another}} {
		t.Run(what, func(t *testing.T) {
			k := keeper{make(chan asked)}
			keys, now := keysOf(k)
			why := until(t, keys, context.Background(), known(t, keyHex))
			// Each word of the key begins its time again; a keeper that cannot say
			// takes nothing from it.
			for _, a := range []answer{says(keyHex), refuses(protocol.CodeUnavailable), says(keyHex), {err: keeperclient.ErrChannelLost}, says(keyHex)} {
				q := k.next(t)
				isKnown(t, why)
				now.advances(GoodFor / 4)
				q.answer <- a
			}
			if now.now() <= GoodFor {
				t.Fatal("the first word is still good")
			}
			k.next(t).answer <- c.last
			isWhy(t, why, c.why)
		})
	}
}

// A keeper that cannot say for as long as its last word is good for: the home is
// known until then, and not a moment longer.
func TestAHomeNobodyCanSayOfIsKnownForAsLongAsTheLastWordIsGood(t *testing.T) {
	k := keeper{make(chan asked)}
	keys, now := keysOf(k)
	why := until(t, keys, context.Background(), known(t, keyHex))
	k.next(t).answer <- refuses(protocol.CodeUnavailable)
	now.advances(GoodFor - 1)
	for range 3 { // each looked at that time before it was asked
		q := k.next(t)
		isKnown(t, why)
		q.answer <- refuses(protocol.CodeUnavailable)
	}
	q := k.next(t)
	now.advances(1)
	q.answer <- refuses(protocol.CodeUnavailable)
	isWhy(t, why, Unsaid)
}

// A word that comes once that time is over does not begin it again, however late
// in it the keeper was asked.
func TestAWordThatComesTooLateBeginsNothingAgain(t *testing.T) {
	k := keeper{make(chan asked)}
	keys, now := keysOf(k)
	now.advances(GoodFor - time.Second)
	why := until(t, keys, context.Background(), known(t, keyHex)) // said at 0
	q := k.next(t)                                                // asked a second before that time is over
	now.advances(time.Second)
	q.answer <- says(keyHex)
	isWhy(t, why, Unsaid)
}

// A keeper that holds whoever asks it holds no home known here: that time is
// told while the question is out.
func TestAKeeperThatHoldsItsAskerHoldsNoHomeKnown(t *testing.T) {
	k := keeper{make(chan asked)}
	keys, now := keysOf(k)
	why := until(t, keys, context.Background(), known(t, keyHex))
	q := k.next(t)
	now.advances(GoodFor)
	isWhy(t, why, Unsaid)
	q.answer <- says(keyHex) // which nobody waits for, and holds nobody
}

// Until is over with its context, whether or not a question is out, and says
// nothing of the home.
func TestUntilIsOverWithItsContext(t *testing.T) {
	k := keeper{make(chan asked)}
	keys, _ := keysOf(k)
	ctx, cancel := context.WithCancel(context.Background())
	why := until(t, keys, ctx, known(t, keyHex))
	q := k.next(t)
	cancel()
	isWhy(t, why, "")
	q.answer <- refuses(protocol.CodeUnknownHome)

	keys.Every = time.Hour
	ctx, cancel = context.WithCancel(context.Background())
	why = until(t, keys, ctx, known(t, keyHex))
	cancel()
	isWhy(t, why, "")
}

// A home is asked after once at a time, however long the keeper takes to say:
// while it holds the question after one home, another is asked after again and
// again.
func TestAHomeIsAskedAfterOnceAtATime(t *testing.T) {
	var times, others atomic.Int64
	hold := make(chan struct{})
	enough := make(chan struct{})
	keys, _ := keysOf(answering(func(req protocol.Request) answer {
		if req.HomeID == home {
			times.Add(1)
			<-hold
		} else if others.Add(1) == 20 {
			close(enough)
		}
		return says(keyHex)
	}))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	why := until(t, keys, ctx, known(t, keyHex))
	go keys.Until(ctx, other, known(t, keyHex))
	select {
	case <-enough:
	case <-time.After(bounded):
		t.Fatal("the other home was not asked after again")
	}
	if got := times.Load(); got != 1 {
		t.Fatalf("the home was asked after %d times while its first question was out", got)
	}
	close(hold)
	for deadline := time.Now().Add(bounded); times.Load() < 3; time.Sleep(time.Millisecond) { // sleep-ok: a bounded poll of the keeper's count
		if time.Now().After(deadline) {
			t.Fatal("the home was not asked after again once the keeper answered")
		}
	}
	isKnown(t, why)
}
