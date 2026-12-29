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
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const (
	// maxStrangers is how many connections may be open at once whose hello
	// was not taken yet: one more is closed as it comes.
	maxStrangers = 64
	// maxOfOneHost is how many of them may be of one address, so that no
	// neighbour keeps every home out.
	maxOfOneHost = 16
	// knownEvery is how often a home that is here is asked after again: one
	// whose file is gone has nothing here within 5 seconds.
	knownEvery = 4 * time.Second
	// knownAgain is how soon it is asked after again where the keeper did not
	// say. What the keeper last said is good for endsAfter: nobody is here for
	// longer than that on a word that was not said again.
	knownAgain = time.Second
	// askedWithin is how long the keeper has to say what a home is known by.
	askedWithin = 4 * time.Second
	// looksEvery is how often an opening's silence is looked at at the most:
	// a machine that slept shows by then.
	looksEvery = time.Second
	// maxUntaken is how many refusals of a hello are known at once to have
	// been said, and untakenKept how long one is after it was last met.
	maxUntaken  = 64
	untakenKept = 10 * time.Minute
)

// errUnknownHome is a home this Locus has not, or no more.
var errUnknownHome = errors.New("runtime: no such home")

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
	// The tests' own: the clock (sinceStart), how often a home is asked after
	// (knownEvery, knownAgain) and what answers a home (Service.Serve).
	clock                  func() time.Duration
	knownEvery, knownAgain time.Duration
	serve                  func(*Opening, *stream.Asked)

	mu        sync.Mutex
	homes     map[string]*home
	strangers map[string]int // by address
	stranger  int
	// untaken are the refusals the log was told of, by when each was last
	// met, and unnamed that it was told there are more than it names.
	untaken map[refusal]time.Duration
	unnamed bool
}

// refusal is why hellos of home, as they say, are not taken.
type refusal struct{ home, why string }

// home is one that said a hello which was taken.
type home struct {
	// turn is whose turn it is to decide what of it is here: one hello, or
	// one end of its opening, at a time.
	turn chan struct{}
	// last is the last opening whose hello was taken, which no earlier one
	// comes back after: nil for none, and again once the home is known here
	// no more.
	last *locusstream.Opening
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
	config, err := stream.ServerTLS(locushomes.NewIdentity(identified.Name, seed))
	if err != nil {
		return nil, fmt.Errorf("runtime: %w", err)
	}
	h := &Homes{service: service, keeper: keeper, tls: config, log: log, clock: sinceStart, knownEvery: knownEvery, knownAgain: knownAgain, serve: service.Serve, ctx: ctx,
		homes: map[string]*home{}, strangers: map[string]int{}, untaken: map[refusal]time.Duration{}}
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
		from := hostOf(raw)
		if !h.enters(from) {
			_ = raw.Close()
			continue
		}
		go h.take(raw, from)
	}
}

func hostOf(c net.Conn) string {
	host, _, err := net.SplitHostPort(c.RemoteAddr().String())
	if err != nil {
		return ""
	}
	return host
}

func (h *Homes) enters(from string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.stranger >= maxStrangers || h.strangers[from] >= maxOfOneHost {
		return false
	}
	h.stranger++
	h.strangers[from]++
	return true
}

func (h *Homes) entered(from string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.stranger--
	if h.strangers[from]--; h.strangers[from] == 0 {
		delete(h.strangers, from)
	}
}

// news is whether the log is to be told that a hello of home is not taken for
// why. A home dials again and again, and anybody can name one: each reason is
// told once for each home, for as long as it is met, over maxUntaken of them,
// and past those once that there are more.
func (h *Homes) news(home, why string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.clock()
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

// take takes one connection: it is a stranger's until its hello is taken,
// and its home's stream until it is over. Anybody who reaches the port can
// make one, so what is wrong with a stranger's is not logged but where it
// names a home and does not prove it (news).
func (h *Homes) take(raw net.Conn, from string) {
	defer raw.Close()
	greeted := sync.OnceFunc(func() { h.entered(from) })
	defer greeted()
	ctx, cancel := context.WithTimeout(h.ctx, stream.GreetedWithin)
	defer cancel()
	_ = raw.SetDeadline(time.Now().Add(stream.GreetedWithin))
	conn := tls.Server(raw, h.tls)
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
	said := h.clock()
	key, err := h.keyOf(ctx, hello.Home)
	if err == nil && ctx.Err() != nil {
		// The keeper held it for longer than a hello has.
		err = ctx.Err()
	}
	switch {
	case errors.Is(err, errUnknownHome):
		refuse(locusstream.UnknownHome)
		return
	case err != nil:
		if h.news(hello.Home, "not judged") {
			h.log.Error("the hello of %s was not judged: %v", hello.Home, err)
		}
		return
	case !hello.IsOf(key, exporter):
		refuse(locusstream.BadMAC)
		return
	}
	greeted()
	o, why, err := h.welcomed(ctx, hello, key, said)
	switch {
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

// keyOf is the key home and this service have, as the keeper reads it from
// the home's file now. The keeper has askedWithin to say it, and a while longer
// where it holds whoever asks (keeperclient.ChannelWriteBound).
func (h *Homes) keyOf(ctx context.Context, home string) (macenvelope.Key, error) {
	ctx, cancel := context.WithTimeout(ctx, askedWithin)
	defer cancel()
	reply, err := h.keeper.Ask(ctx, protocol.Request{Type: protocol.TypeHomeKey, HomeID: home, Service: h.service.o.ServiceID})
	var refused *keeperclient.Refusal
	switch {
	case errors.As(err, &refused) && refused.Code == protocol.CodeUnknownHome:
		return macenvelope.Key{}, errUnknownHome
	case err != nil:
		return macenvelope.Key{}, err
	}
	keyed, ok := reply.(protocol.HomeKeyed)
	if !ok {
		return macenvelope.Key{}, errors.New("the keeper answered with another reply")
	}
	key, ok := macenvelope.DecodeRoot(string(keyed.Key))
	if !ok {
		return macenvelope.Key{}, errors.New("the keeper gave no key")
	}
	return key, nil
}

// welcomed is the opening a hello that verified is of, or why the hello is
// not taken, or ctx's error where what was before it had not ended by then.
// Everything of an earlier opening ends first. said is when the keeper was
// asked for key.
func (h *Homes) welcomed(ctx context.Context, hello locusstream.Hello, key macenvelope.Key, said time.Duration) (*Opening, locusstream.Unwelcome, error) {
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
	next := locusstream.Opening{Generation: hello.Generation, Activation: hello.Activation}
	fenced := locusstream.Fence(it.last, next)
	if fenced.Refused != "" {
		return nil, fenced.Refused, nil
	}
	it.last = &next
	if o := it.opening; o != nil && !o.Ended() {
		switch {
		case fenced.TakesOver:
			h.endOpening(it, "a later one is here")
		case !o.worker.Equal(key):
			h.endOpening(it, knownByAnother)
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
	}
	o := NewOpening(h.ctx, hello.Home, next, key, h.clock)
	o.reports = it.reports
	h.service.begins(o)
	it.opening, it.ended = o, nil
	go h.listens(it, o)
	go h.knows(it, o, said)
	h.log.Info("%s is here, opening %d", o.Home, o.Of.Generation)
	return o, "", nil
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

// Why an opening is ended.
const (
	tooSilent      = "nothing was heard of the home for too long"
	knownByAnother = "the home is known by another key"
)

// endOpening ends it's opening and everything it runs; it's turn is its
// caller's.
func (h *Homes) endOpening(it *home, why string) {
	o := it.opening
	h.log.Warn("%s, opening %d, has ended here, and what it runs with it: %s", o.Home, o.Of.Generation, why)
	o.close()
	it.ended = h.service.EndOpening(o)
}

// ends ends o where it is it's opening still, in its turn; forgets is that
// the home is known here no more, so that whoever has its id next begins
// anew.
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
	s := stream.New(conn, stream.Options{Own: locusstream.Locus, Heard: o.hears, Serve: func(a *stream.Asked) { h.answers(o, a) }, Context: o.ctx})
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

// knows ends o once its home has no file here, or one that says another key
// or is not as it should be, and itself with o. A keeper that does not answer,
// or could not read the file, says nothing of the home, and is asked again
// sooner. What it last said, as it was asked at said, is good for endsAfter,
// which is timed here whatever the keeper does: it may hold whoever asks it
// longer than they have, as while it does not read its channel, and is asked
// once at a time.
func (h *Homes) knows(it *home, o *Opening, said time.Duration) {
	type word struct {
		asked time.Duration
		key   macenvelope.Key
		err   error
	}
	words, asking := make(chan word, 1), false
	ask := time.NewTimer(h.knownEvery)
	defer ask.Stop()
	for {
		why := ""
		left := endsAfter - (h.clock() - said)
		if left <= 0 {
			why = "nobody could say for too long that the home is known here"
		} else {
			select {
			case <-ask.C:
				if !asking {
					asking = true
					go func() {
						asked := h.clock()
						key, err := h.keyOf(o.ctx, o.Home)
						words <- word{asked, key, err}
					}()
				}
			case w := <-words:
				asking = false
				switch {
				case errors.Is(w.err, errUnknownHome):
					why = "the home's file is gone, or not as it should be"
				case w.err != nil:
					ask.Reset(h.knownAgain)
				case !o.worker.Equal(w.key):
					why = knownByAnother
				case h.clock()-said >= endsAfter:
					// It came once the opening's time was over, which it does not
					// begin again: the next look ends it.
				default:
					said = w.asked
					ask.Reset(h.knownEvery)
				}
			case <-time.After(min(left, looksEvery)):
			case <-o.ctx.Done():
				return
			}
		}
		if why != "" {
			h.ends(it, o, why, true)
			return
		}
	}
}
