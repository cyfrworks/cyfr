// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	goruntime "runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const (
	// maxStrangers is how many connections may be open at once whose hello
	// was not taken yet: one more takes the place of a silent one (enters).
	maxStrangers = 64
	// maxOfOneHost is how many of them may be of one address, so that no
	// neighbour keeps every home out.
	maxOfOneHost = 16
	// looksEvery is how often an opening's silence is looked at at the most:
	// a machine that slept shows by then.
	looksEvery = time.Second
	// maxUntaken is how many refusals of a hello are known at once to have
	// been said, and untakenKept how long one is after it was last met.
	maxUntaken  = 64
	untakenKept = 10 * time.Minute
)

// Homes are the homes the service runs for, each by the one stream it makes:
// they take a home's connection, hold its hello to the key its file gives,
// keep the stream for whatever either asks, and end everything the home runs
// once it is gone.
//
// A connection is a stranger's until its hello is taken, and has
// stream.GreetedWithin for all of it. A hello is taken as
// contracts/vectors/locus_stream.json's fences say: a later opening's once
// everything of the one before it has ended, and the same opening's once
// more, which carries on with what it runs here while the opening lasts.
type Homes struct {
	service *Service
	keeper  Keeper
	tls     *tls.Config
	log     Logger
	ctx     context.Context
	// keys are what the homes are known by here, whose clock is the openings'
	// too, and serve what answers a home (Service.Serve), or a test's.
	keys *homekeys.Keys
	// locus is who this is to the homes, by the key their streams are held to,
	// which vouches for their runners' keys too.
	locus locushomes.Identity
	serve func(*Opening, *stream.Asked)

	mu        sync.Mutex
	homes     map[string]*home
	strangers []*stranger // in the order they came
	// chosen, a test's, is told of each stranger chosen to give its place up,
	// before it does.
	chosen func(*stranger)
	// untaken are the refusals the log was told of, by when each was last
	// met, and unnamed that it was told there are more than it names.
	untaken map[refusal]time.Duration
	unnamed bool
}

// stranger is a connection from an address whose hello was not taken yet.
type stranger struct {
	net.Conn
	from string
	is   atomic.Int32
}

// What a stranger is: silent until anything of its handshake has come, and from
// then on heard; or put out while it was silent. Each is so for good, whichever of
// the two came first.
const (
	silent int32 = iota
	heard
	putOut
)

func (it *stranger) Read(b []byte) (int, error) {
	n, err := it.Conn.Read(b)
	if n > 0 && !it.is.CompareAndSwap(silent, heard) && it.is.Load() == putOut {
		return 0, net.ErrClosed
	}
	return n, err
}

// refusal is why hellos of home, as they say, are not taken.
type refusal struct{ home, why string }

// home is one that said a hello which was taken.
type home struct {
	// turn is whose turn it is to decide what of it is here: one hello, or
	// one end of its opening, at a time.
	turn chan struct{}
	// last is the last opening whose hello was taken, welcomed since or not, and
	// by the key it was held to: no earlier one by that key comes back after it.
	// It is nil for none, and again once the home's file is gone.
	last *locusstream.Opening
	by   macenvelope.Key
	// opening is what of it is here, or was last, and ended closes once
	// nothing of one that has ended is left.
	opening *Opening
	ended   <-chan struct{}
	// reports has a place for each question of its that the keeper has,
	// whichever of its openings asked it (Opening.reports).
	reports chan struct{}
}

// NewHomes are the homes service runs for, served by the Locus the keeper
// says this is, until ctx ends.
func NewHomes(ctx context.Context, service *Service, keeper Keeper, log Logger) (*Homes, error) {
	ask, cancel := context.WithTimeout(ctx, poolAskWait)
	defer cancel()
	reply, err := keeper.Ask(ask, protocol.Request{Type: protocol.TypeIdentity})
	if err != nil {
		return nil, fmt.Errorf("runtime: who this Locus is: %w", err)
	}
	identified, ok := reply.(protocol.Identified)
	if !ok {
		return nil, errors.New("runtime: the keeper answered who this Locus is with another reply")
	}
	var seed [32]byte
	if n, err := hex.Decode(seed[:], []byte(identified.TLSSeed)); err != nil || n != len(seed) {
		return nil, errors.New("runtime: the keeper gave this Locus no key")
	}
	locus := locushomes.NewIdentity(identified.Name, seed)
	clear(seed[:])
	config, err := stream.ServerTLS(locus)
	if err != nil {
		return nil, fmt.Errorf("runtime: %w", err)
	}
	h := &Homes{service: service, keeper: keeper, tls: config, locus: locus, log: log, keys: homekeys.New(keeper, service.o.ServiceID), serve: service.Serve, ctx: ctx,
		homes: map[string]*home{}, untaken: map[refusal]time.Duration{}}
	config.GetConfigForClient = h.meets
	if service.o.homes != nil {
		service.o.homes(h)
	}
	return h, nil
}

// Serve takes the connections of ln until it fails, and answers why.
func (h *Homes) Serve(ln net.Listener) error {
	wait := 5 * time.Millisecond
	for {
		raw, err := ln.Accept()
		if err != nil {
			// A listener out of descriptors for a moment is not one that
			// failed.
			if temporary, ok := err.(interface{ Temporary() bool }); ok && temporary.Temporary() {
				h.log.Warn("a connection was not taken: %v; trying again in %v", err, wait)
				time.Sleep(wait)
				wait = min(2*wait, time.Second)
				continue
			}
			return err
		}
		wait = 5 * time.Millisecond
		if it := h.enters(raw); it != nil {
			go h.take(it)
		} else {
			_ = raw.Close()
		}
	}
}

func hostOf(c net.Conn) string {
	host, _, err := net.SplitHostPort(c.RemoteAddr().String())
	if err != nil {
		return ""
	}
	return host
}

// enters is conn as a stranger, or nil where there is no place for it. Homes may
// share one address, so where all of its places are taken, or all there are, a
// silent one gives its own up: of the same address, or of the one that has most
// silent ones, and there the one that came first. Whoever holds places and says
// nothing so keeps no home out, however slowly that one says who it is. One that is
// heard as it is chosen keeps its place, and another is chosen.
func (h *Homes) enters(conn net.Conn) *stranger {
	it := &stranger{Conn: conn, from: hostOf(conn)}
	h.mu.Lock()
	defer h.mu.Unlock()
	here := 0
	for _, other := range h.strangers {
		if other.from == it.from {
			here++
		}
	}
	if full := here >= maxOfOneHost; full || len(h.strangers) >= maxStrangers {
		gives := h.silentest(full, it.from)
		for gives != nil && !gives.is.CompareAndSwap(silent, putOut) {
			gives = h.silentest(full, it.from)
		}
		if gives == nil {
			return nil
		}
		_ = gives.Close()
		h.strangers = slices.DeleteFunc(h.strangers, func(other *stranger) bool { return other == gives })
	}
	h.strangers = append(h.strangers, it)
	return it
}

// silentest is who gives its place up, with h.mu held: of from's silent strangers
// where of says so and else of all of them, the first of the address that has the
// most; nil where none is silent.
func (h *Homes) silentest(of bool, from string) *stranger {
	var are []*stranger
	each := map[string]int{}
	for _, it := range h.strangers {
		if it.is.Load() == silent && (!of || it.from == from) {
			are = append(are, it)
			each[it.from]++
		}
	}
	var gives *stranger
	for _, it := range are {
		if gives == nil || each[it.from] > each[gives.from] {
			gives = it
		}
	}
	if gives != nil && h.chosen != nil {
		h.chosen(gives)
	}
	return gives
}

// entered is that it is a stranger no more.
func (h *Homes) entered(it *stranger) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.strangers = slices.DeleteFunc(h.strangers, func(other *stranger) bool { return other == it })
}

// news is whether the log is to be told that a hello of home is not taken for
// why. A home dials again and again, and anybody can name one: each reason is
// told once for each home, for as long as it is met, over maxUntaken of them,
// and past those once that there are more.
func (h *Homes) news(home, why string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.keys.Clock()
	for it, met := range h.untaken {
		if now-met >= untakenKept {
			delete(h.untaken, it)
			h.unnamed = false
		}
	}
	it := refusal{home, why}
	_, told := h.untaken[it]
	if !told && len(h.untaken) >= maxUntaken {
		if !h.unnamed {
			h.unnamed = true
			h.log.Warn("hellos are refused of more homes than are named here")
		}
		return false
	}
	h.untaken[it] = now
	return !told
}

// taken forgets what was told of home, whose hello was taken.
func (h *Homes) taken(home string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for it := range h.untaken {
		if it.home == home {
			delete(h.untaken, it)
			h.unnamed = false
		}
	}
}

// meets tells the log of a home of another release as TLS begins, which refuses it:
// it names this protocol at another version alone.
func (h *Homes) meets(hello *tls.ClientHelloInfo) (*tls.Config, error) {
	protocol, _, _ := strings.Cut(locusstream.ALPN, "/")
	speaks := func(its string) bool { return strings.HasPrefix(its, protocol+"/") }
	if at := slices.IndexFunc(hello.SupportedProtos, speaks); at >= 0 && !slices.Contains(hello.SupportedProtos, locusstream.ALPN) && h.news("", "another release") {
		h.log.Warn("a home of another release was refused: it speaks %q and this Locus %s; bring both to the same release", hello.SupportedProtos[at], locusstream.ALPN)
	}
	return nil, nil
}

// take takes one connection: it is a stranger's until its hello is taken,
// and its home's stream until it is over. Anybody who reaches the port can
// make one, so what is wrong with a stranger's is not logged but where it
// names a home and does not prove it (news), or is of another release (meets).
func (h *Homes) take(it *stranger) {
	defer it.Close()
	defer h.entered(it)
	ctx, cancel := context.WithTimeout(h.ctx, stream.GreetedWithin)
	defer cancel()
	_ = it.SetDeadline(time.Now().Add(stream.GreetedWithin))
	conn := tls.Server(it, h.tls)
	if conn.HandshakeContext(ctx) != nil || conn.ConnectionState().NegotiatedProtocol != locusstream.ALPN {
		return
	}
	exporter, err := stream.Exported(conn)
	if err != nil {
		return
	}
	f, err := stream.ReadFrame(conn)
	if err != nil || f.Says == nil || f.Says.Hello == nil {
		return
	}
	hello := *f.Says.Hello
	refuse := func(why locusstream.Unwelcome) {
		if h.news(hello.Home, string(why)) {
			h.log.Warn("the hello of %s, opening %d, was refused: %s", hello.Home, hello.Generation, why)
		}
		_ = stream.Say(conn, locusstream.Control{Refused: why})
	}
	if hello.V != locusstream.Version {
		refuse(locusstream.UnknownVersion)
		return
	}
	unjudged := func(err error) {
		if h.news(hello.Home, "not judged") {
			h.log.Error("the hello of %s was not judged: %v", hello.Home, err)
		}
	}
	known, err := h.keys.Of(ctx, hello.Home)
	switch {
	case errors.Is(err, homekeys.ErrUnknown):
		refuse(locusstream.UnknownHome)
		return
	case err != nil:
		unjudged(err)
		return
	case !hello.IsOf(known.Key, exporter):
		refuse(locusstream.BadMAC)
		return
	}
	h.entered(it)
	o, why, err := h.welcomed(ctx, hello, known)
	switch {
	case err != nil && ctx.Err() == nil:
		unjudged(err)
		return
	case err != nil:
		if h.news(hello.Home, "not in time") {
			h.log.Warn("%s, opening %d, was not welcomed in time: what its opening before runs is still ending", hello.Home, hello.Generation)
		}
		return
	case why != "":
		refuse(why)
		return
	}
	h.taken(hello.Home)
	h.stream(conn, o)
}

// welcomed is the opening a hello that verified is of, or why the hello is
// not taken, or an error where that cannot be said: ctx's where what was
// before it had not ended by then. Everything of an earlier opening ends first.
// known is what the hello was held to.
func (h *Homes) welcomed(ctx context.Context, hello locusstream.Hello, known homekeys.Known) (*Opening, locusstream.Unwelcome, error) {
	h.mu.Lock()
	it := h.homes[hello.Home]
	if it == nil {
		it = &home{turn: make(chan struct{}, 1), reports: make(chan struct{}, reportsAtOnce)}
		h.homes[hello.Home] = it
	}
	h.mu.Unlock()
	select {
	case it.turn <- struct{}{}:
		defer func() { <-it.turn }()
	case <-ctx.Done():
		return nil, "", ctx.Err()
	}
	if it.last != nil && !it.by.Equal(known.Key) {
		// The home is not who had its id before: no opening of theirs, here or
		// over, says anything of this one's.
		if _, why, err := h.still(ctx, it, hello.Home, known); why != "" || err != nil {
			return nil, why, err
		}
		if o := it.opening; o != nil && !o.Ended() {
			h.endOpening(it, homekeys.Another)
		}
		it.last = nil
	}
	next := locusstream.Opening{Generation: hello.Generation, Activation: hello.Activation}
	fenced := locusstream.Fence(it.last, next)
	if fenced.Refused != "" {
		return nil, fenced.Refused, nil
	}
	it.last, it.by = &next, known.Key
	if o := it.opening; o != nil && !o.Ended() {
		switch {
		case fenced.TakesOver:
			h.endOpening(it, "a later one is here")
		case o.hears():
			return o, "", nil
		default:
			h.endOpening(it, tooSilent)
		}
	}
	if it.ended != nil {
		select {
		case <-it.ended:
		case <-ctx.Done():
			return nil, "", ctx.Err()
		}
		// The home may have been given another key meanwhile.
		now, why, err := h.still(ctx, it, hello.Home, known)
		if why != "" || err != nil {
			return nil, why, err
		}
		known = now
	}
	o := NewOpening(h.ctx, hello.Home, next, known.Key, h.keys.Clock)
	o.reports, o.signs = it.reports, h.locus.Sign
	it.opening, it.ended = o, nil
	go h.listens(it, o)
	go h.knows(it, o, known)
	h.log.Info("%s is here, opening %d", o.Home, o.Of.Generation)
	return o, "", nil
}

// still is what the home of that id is known by now, where that is the key known
// says, or why a hello that was held to it is not taken: the key the keeper said
// last is the one a home has. One whose file is gone begins anew, once nothing of
// it is here; it's turn is its caller's.
func (h *Homes) still(ctx context.Context, it *home, id string, known homekeys.Known) (homekeys.Known, locusstream.Unwelcome, error) {
	now, err := h.keys.Of(ctx, id)
	switch {
	case errors.Is(err, homekeys.ErrUnknown):
		if homekeys.WhyUnknown(err) == homekeys.Gone && (it.opening == nil || it.opening.Ended()) {
			it.last = nil
		}
		return homekeys.Known{}, locusstream.UnknownHome, nil
	case err != nil:
		return homekeys.Known{}, "", err
	case !now.Key.Equal(known.Key):
		return homekeys.Known{}, locusstream.BadMAC, nil
	}
	return now, "", nil
}

// answers has the service answer one question of o's home. A handler holds
// nothing to leave half changed, so its panic fails that question alone,
// which the home hears that nobody can say.
func (h *Homes) answers(o *Opening, a *stream.Asked) {
	defer func() {
		if r := recover(); r != nil {
			why := "a panic"
			if err, ok := r.(goruntime.Error); ok {
				why = err.Error()
			}
			h.log.Error("%s's %.32q failed (%s); nobody can say what became of it", o.Home, a.Op, why)
		}
	}()
	h.serve(o, a)
}

// tooSilent is why an opening is ended that was not heard of.
const tooSilent = "nothing was heard of the home for too long"

// endOpening ends it's opening and everything it runs; it's turn is its
// caller's.
func (h *Homes) endOpening(it *home, why string) {
	o := it.opening
	h.log.Warn("%s, opening %d, has ended here, and what it runs with it: %s", o.Home, o.Of.Generation, why)
	o.close()
	it.ended = h.service.EndOpening(o)
}

// ends ends o where it is it's opening still, in its turn; forgets is that
// the home's file is gone, so that whoever has its id next begins anew.
func (h *Homes) ends(it *home, o *Opening, why string, forgets bool) {
	it.turn <- struct{}{}
	defer func() { <-it.turn }()
	if it.opening != o || o.Ended() {
		return
	}
	h.endOpening(it, why)
	if forgets {
		it.last = nil
	}
}

// stream welcomes o on conn and runs the stream until it is over.
func (h *Homes) stream(conn *tls.Conn, o *Opening) {
	attempts, err := h.service.Attempts(o.ctx, o)
	if err != nil {
		return
	}
	attempts = attempts[:min(len(attempts), locusstream.MaxWelcomed)]
	welcome := locusstream.Welcome{Service: h.service.o.ServiceID, Boot: h.service.o.Boot, Attempts: attempts}
	if stream.Say(conn, locusstream.Control{Welcome: &welcome}) != nil {
		return
	}
	_ = conn.SetDeadline(time.Time{})
	s := stream.New(conn, stream.Options{Own: locusstream.Locus, Heard: o.hears, Lends: o.lends, Serve: func(a *stream.Asked) { h.answers(o, a) }, Context: o.ctx})
	o.attach(s)
	if o.Ended() {
		// It ended as it was attached, and what ended it may not have seen
		// this stream.
		s.Close()
	}
	err = s.Run()
	o.detach(s)
	if !errors.Is(err, stream.ErrClosed) {
		h.log.Info("%s's stream is over: %v", o.Home, err)
	}
}

// listens ends o once its home was silent for too long, and itself with o.
func (h *Homes) listens(it *home, o *Opening) {
	for {
		left := endsAfter - o.silentFor()
		if left <= 0 {
			h.ends(it, o, tooSilent, false)
			return
		}
		select {
		case <-time.After(min(left, looksEvery)):
		case <-o.ctx.Done():
			return
		}
	}
}

// knows ends o once its home is known here no more as it was when o was welcomed
// (homekeys.Keys.Until), and itself with o.
func (h *Homes) knows(it *home, o *Opening, known homekeys.Known) {
	if why := h.keys.Until(o.ctx, o.Home, known); why != "" {
		h.ends(it, o, why, why == homekeys.Gone)
	}
}
