// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package place has the virtual machines of the homes' people run on whichever node of
// the hosting group has room for them.
//
// A home asks at a socket of its own for a place for what it calls by a name that says
// nothing to anybody else (wire.go, contracts/vectors/place_wire.json). This node picks
// a node that runs virtual machines and has room, has the home be known to the Locus
// there, and answers where that is and by which credential. The home dials it itself,
// and nothing of what it does there comes by here. Where a person has a disk already
// the home names the node, and no other is taken in its place.
//
// A node that runs virtual machines (runs.go) says of itself how much it has, as
// totals, to whoever this node's operator and its own have trust each other, by a
// connection at which each shows the key that the other pinned (peer.go). What it said
// counts for as long as FreshFor by the clock of whoever heard it, which nobody sets.
//
// hostd.db has a row for each home that is known at another node than its own, with a
// count that only rises, and for each node the totals. What a place is for, whose it is
// and how many a home has is written down nowhere, and the credential is in memory
// alone, and in the one file that the Locus reads.
package place

import (
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"maps"
	"net"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// FreshFor is how long what a node said of itself counts, from before it was
	// asked. A node that is silent for longer has no home placed on it.
	FreshFor = 15 * time.Second
	// looksEach is how often each node is asked, and how often what a home has left
	// somewhere is looked for.
	looksEach = 5 * time.Second
	// homeAtOnce is how many of one home's questions are answered at once, ahead how
	// many it may ask one after the other, and each how often it may once it did: each
	// has another node be asked, which is every home's.
	homeAtOnce = 8
	ahead      = 32
	each       = 500 * time.Millisecond
	// endsWithin is how long a node that stops goes on having its homes be known
	// nowhere. What is left is for the next that starts.
	endsWithin = 5 * time.Second
)

// Rows are where it is written down: hostd.db.
type Rows interface {
	Nodes() ([]store.Node, error)
	Trusted(node string) (ed25519.PublicKey, error)
	Known(home, node string) (c store.Credential, is bool, err error)
	Trusting
	Report(store.Node) (written bool, err error)
	Draw(home, node, by string, heard *store.Behind) (term, epoch int64, err error)
	Withdraw(home, node string, heard *store.Behind) (term, epoch int64, err error)
	Ended(home, node string) error
	Heed(c store.Credential, key ed25519.PublicKey, kept bool, shown [][]byte) error
	Heedable(c store.Credential, key ed25519.PublicKey, kept bool, shown [][]byte) error
	Forgot(home, node, by string) error
	Whose(home, node, by string, kept bool, shown [][]byte) error
	Drain() (store.Drain, error)
	SetDrain(store.Drain) error
	NextEpoch(least int64) (int64, error)
}

// Book is where the homes that are kept in the group's object storage keep something, as it
// stands beside each one's claim (internal/places).
type Book interface {
	// Adds has it stand there that the home may keep something at the nodes from now on,
	// beside all that is written down here. It is replica.ErrElsewhere for a home that is
	// not this node's by its claim.
	Adds(ctx context.Context, home string, nodes ...string) error
	// Drops has it stand there no more, of nodes that have said that nothing is there.
	Drops(ctx context.Context, home string, nodes ...string) error
	// Handovers are what the nodes that had the home before signed.
	Handovers(ctx context.Context, home string) ([][]byte, error)
}

// Config is what a node has to do with places.
type Config struct {
	Key   *identity.Key
	Rows  Rows
	Locus *locusdir.Locus
	Log   *slog.Logger
	// Places is whether this node's homes may ask for a place.
	Places bool
	// Book is nil on a node that is started with no object storage: none of its homes was
	// ever another's then, nor will be.
	Book Book
	// Gauge measures this machine, or is nil where it runs no virtual machines for the
	// group. Host is then where homes of other nodes dial its Locus.
	Gauge Gauge
	Host  string
	// Now is time.Now, or a test's.
	Now func() time.Time
}

// Pool is the nodes of the group that run virtual machines, as this node knows them,
// and this node as one of them.
type Pool struct {
	Config
	self  string
	shows tls.Certificate
	// runs is this node, where it runs virtual machines.
	runs *runs

	ends context.CancelFunc
	all  sync.WaitGroup
	// owes is told that there may be a home that is known somewhere it is not to be.
	owes chan struct{}

	mu sync.Mutex
	// fresh is when each node was asked for what it said last.
	fresh map[string]time.Time
	// seats are the homes at the nodes, by both, and openings those that may ask.
	seats    map[seat]*seated
	openings []*opening
	// saidOnce is what was written down and is not again before it was otherwise.
	saidOnce map[string]bool
	// strangers are the nodes that were written down as not trusted.
	strangers map[string]bool
}

type seat struct{ home, node string }

// seated is a home at a node.
type seated struct {
	// turn is whoever says something of it to the node, one at a time.
	turn chan struct{}
	// by is the opening of the home that it is known there for, and secret what by. All of these
	// are of mu.
	by     *opening
	secret control.Secret
	// term and epoch are those by which the node was told so.
	term, epoch int64
}

// opening is a home from when it may ask until it has ended.
type opening struct {
	home string
	pace homesock.Pace
	// loci is by what its teller knows whose word to take.
	loci *locusdir.Loci
}

// begin is the opening of a home, whose folder that is. Its teller knows the node's own Locus
// alone, whatever it knew before.
func (p *Pool) begin(home, folder string) (*opening, error) {
	loci, err := locusdir.BeginLoci(folder, p.who, p.Log)
	if err != nil {
		return nil, err
	}
	o := &opening{home: home, pace: homesock.Pace{Ahead: ahead, Each: each}, loci: loci}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.openings = append(p.openings, o)
	return o, nil
}

// New is the pool as the node that serves its homes has it. Homes may be answered from
// here on, and nothing is asked of any node before Start. Whether the Locus lets any home
// in is said before that (Hold).
func New(config Config) (*Pool, error) {
	p := &Pool{Config: config, self: config.Key.ID(), owes: make(chan struct{}, 1), fresh: map[string]time.Time{}, seats: map[seat]*seated{}, saidOnce: map[string]bool{}, strangers: map[string]bool{}}
	if p.Now == nil {
		p.Now = time.Now
	}
	var err error
	if p.shows, err = p.Key.Certificate(); err != nil || p.Gauge == nil {
		return p, err
	}
	p.runs = &runs{Pool: p, gauge: p.Gauge, host: p.Host, since: p.Now(), turn: make(chan struct{}, 1), ended: map[string]time.Time{}, promised: map[string][]promise{}}
	// Later than any before, also where hostd.db was put back.
	p.runs.epoch, err = p.Rows.NextEpoch(p.runs.since.Unix())
	return p, err
}

// Start has the other nodes be asked, and be answered at the listener, which is nil
// for a node that runs no virtual machines, until Stop.
func (p *Pool) Start(listener net.Listener) {
	ctx, ends := context.WithCancel(context.Background())
	p.ends = func() {
		ends()
		if listener != nil {
			_ = listener.Close()
		}
	}
	if listener != nil {
		p.all.Go(func() { p.serves(ctx, listener) })
	}
	if p.Places {
		p.all.Go(func() { p.looks(ctx) })
		p.all.Go(func() { p.owns(ctx) })
		p.all.Go(func() { p.settles(ctx) })
	}
}

// Stop ends it, once no home asks any more: each is known at no other node then, as
// far as those answer in time.
func (p *Pool) Stop() {
	if p.ends == nil {
		return
	}
	p.ends()
	p.all.Wait()
	if p.Places {
		ctx, over := context.WithTimeout(context.Background(), endsWithin)
		defer over()
		p.settle(ctx)
	}
}

// once writes something down, unless it was already and nothing has changed (news).
func (p *Pool) once(what, says string, more ...any) {
	p.mu.Lock()
	was := p.saidOnce[what]
	p.saidOnce[what] = true
	p.mu.Unlock()
	if !was {
		p.Log.Warn(says, more...)
	}
}

// mostStrangers is how many nodes that are not trusted are written down: whoever
// reaches the listener is as many of them as they like.
const mostStrangers = 64

// stranger writes down, once, that a node is not heeded which nobody trusts here.
func (p *Pool) stranger(id string) {
	p.mu.Lock()
	news := !p.strangers[id] && len(p.strangers) < mostStrangers
	if news {
		p.strangers[id] = true
	}
	p.mu.Unlock()
	if news {
		p.Log.Warn("a node that this one does not trust is connected, and is not heeded", "node", id)
	}
}

// news has the next that is said of it be written down.
func (p *Pool) news(what string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	delete(p.saidOnce, what)
}

// again does something again and again, and at once whenever it is told to.
func again(ctx context.Context, told <-chan struct{}, does func(context.Context)) {
	ticks := time.NewTicker(looksEach)
	defer ticks.Stop()
	for {
		does(ctx)
		select {
		case <-ctx.Done():
			return
		case <-ticks.C:
		case <-told:
		}
	}
}

func (p *Pool) looks(ctx context.Context) { again(ctx, nil, p.look) }

// look asks every node that this one knows a way to what it has.
func (p *Pool) look(ctx context.Context) {
	nodes, err := p.Rows.Nodes()
	if err != nil {
		p.once("nodes", "which nodes there are is not to be had", "why", err)
		return
	}
	p.news("nodes")
	var all sync.WaitGroup
	for _, node := range nodes {
		if node.Dials == "" || node.ID == p.self {
			continue
		}
		all.Go(func() {
			if err := p.hears(ctx, node); err != nil && ctx.Err() == nil {
				p.once("silent "+node.ID, "a node does not say what it has, and no home is placed on it meanwhile", "node", node.ID, "why", letters.Printed(err.Error()))
			} else if err == nil {
				p.news("silent " + node.ID)
			}
		})
	}
	all.Wait()
}

// hears has what the node says of itself be what is known of it. It counts from
// before it was asked, so nothing that was on its way for long is taken for new.
func (p *Pool) hears(ctx context.Context, node store.Node) error {
	asked := p.Now()
	is, err := p.asks(ctx, node.ID, asksReport, node.ID, ask{})
	if err != nil {
		return err
	}
	if is.Is != done || is.Report == nil {
		return errors.New("it does not know: " + is.Why)
	}
	if !locusdir.IsHost(is.Report.Address) {
		return errors.New("it does not say where its Locus is dialled")
	}
	written, err := p.Rows.Report(is.Report.node(node.ID, node.Public))
	if err != nil {
		return err
	}
	if !written {
		return errors.New("it says something older than it did before")
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.fresh[node.ID].Before(asked) {
		p.fresh[node.ID] = asked
	}
	return nil
}

// isFresh is whether what the node said last counts still.
func (p *Pool) isFresh(node string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	at, is := p.fresh[node]
	return is && p.Now().Sub(at) <= FreshFor
}

// errRoot is of a home that would be root's: nothing keeps it from another's then.
var errRoot = errors.New("a home that is root's is given no place anywhere")

// Answer answers the home at the socket, which its own user alone reaches, until that
// is closed. Nothing of the home is to be known at any other node from then on. The file
// in the home's folder, which is root's, says for as long who its Loci are
// (locusdir.Loci).
func (p *Pool) Answer(home, socket, folder string, user, group int) (io.Closer, error) {
	if user == 0 {
		return nil, errRoot
	}
	o, err := p.begin(home, folder)
	if err != nil {
		return nil, err
	}
	at, err := homesock.Open(socket, user, group, homeAtOnce, func(ctx context.Context, conn net.Conn) { p.answersHome(ctx, conn, o) })
	if err != nil {
		p.over(o)
		return nil, err
	}
	return closes(func() error {
		err := at.Close()
		p.over(o)
		return err
	}), nil
}

type closes func() error

func (c closes) Close() error { return c() }

// over is that the opening of a home has ended.
func (p *Pool) over(o *opening) {
	if err := o.loci.End(); err != nil {
		p.Log.Error("who the Loci of a home that has closed were is there still, and goes before it opens again", "home", o.home, "why", err)
	}
	p.mu.Lock()
	p.openings = slices.DeleteFunc(p.openings, func(one *opening) bool { return one == o })
	delete(p.saidOnce, "Loci of "+o.home)
	for _, one := range p.seats {
		if one.by == o {
			one.by, one.secret, one.term, one.epoch = nil, "", 0, 0
		}
	}
	p.mu.Unlock()
	p.settlesSoon()
}

func (p *Pool) settlesSoon() {
	select {
	case p.owes <- struct{}{}:
	default:
	}
}

// answersHome answers one question. What is none is not answered.
func (p *Pool) answersHome(ctx context.Context, conn net.Conn, o *opening) {
	within := time.Now().Add(answersWithin)
	_ = conn.SetReadDeadline(within)
	text, err := homesock.ReadText(conn, mostAsked)
	if err != nil {
		return
	}
	q, err := reads(text)
	if err != nil {
		return
	}
	_ = conn.SetWriteDeadline(within.Add(writesWithin))
	if q.home != o.home {
		_, _ = conn.Write(told{Is: refused, V: version}.text())
		return
	}
	ctx, over := context.WithDeadline(ctx, within)
	defer over()
	if !o.pace.Wait(ctx) {
		_, _ = conn.Write(answered(unavailable, q).text())
		return
	}
	is := p.places
	if q.releases {
		is = p.releases
	}
	_, _ = conn.Write(is(ctx, o, q).text())
}

// places is a place for what the home asks one for: on the node it names, or on the
// one that has most left of those that have room. One that is asked for again is held as
// another: it counts twice until the one before lapses, and a node with little room left may
// refuse it for so long.
func (p *Pool) places(ctx context.Context, o *opening, q question) told {
	all, err := p.candidates(q)
	if err != nil {
		p.Log.Error("where a home may be placed is not to be had", "home", o.home, "why", err)
		return answered(unavailable, q)
	}
	is := unavailable
	for _, node := range all.with {
		locus, came := p.gives(ctx, o, node, ask{Memory: q.memory, Processors: q.processors, Pinned: q.node != ""})
		if locus != nil {
			// Only now that it is known at the one is it known at the other no more.
			if q.leaves != "" {
				p.leaves(o, q.leaves)
			}
			return at(node, locus, q)
		}
		if came == noRoom && q.node != "" {
			return answered(full, q)
		}
		all.lacks = all.lacks && (came == noRoom || came == draining)
	}
	if q.node == "" && all.lacks {
		is = full
	}
	return answered(is, q)
}

// candidates are nodes that a home may be placed on.
type candidates struct {
	// with are those that have room, by what they said last, the most first.
	with []string
	// lacks is whether there are nodes that are known now, so that where none of them
	// takes the home there is no room, as far as anybody knows.
	lacks bool
}

// candidates are the nodes that may have what the home asks a place for.
func (p *Pool) candidates(q question) (is candidates, err error) {
	if q.node != "" {
		// It is there or nowhere: the disk is, and another would be a new one.
		if q.node == p.self && p.runs == nil {
			return is, nil
		}
		if q.node != p.self {
			nodes, err := p.Rows.Nodes()
			i := slices.IndexFunc(nodes, func(n store.Node) bool { return n.ID == q.node })
			if err != nil || i < 0 || !nodes[i].KVM || nodes[i].State == store.NodeOffline || !p.isFresh(q.node) {
				return is, err
			}
		}
		return candidates{with: []string{q.node}}, nil
	}
	nodes, err := p.Rows.Nodes()
	if err != nil {
		return is, err
	}
	nodes = slices.DeleteFunc(nodes, func(n store.Node) bool { return !p.isFresh(n.ID) })
	if p.runs != nil {
		now, err := p.runs.reports()
		if err != nil {
			p.once("unmeasured", "what the node has is not to be measured, and no home gets a place on it", "why", err)
		} else {
			nodes = append(nodes, now.node(p.self, p.Key.Public()))
		}
	}
	nodes = slices.DeleteFunc(nodes, func(n store.Node) bool { return !n.KVM || n.State != store.NodeReady || n.ID == q.leaves })
	left := func(n store.Node) int64 { return n.Available - n.Reserved }
	is.lacks = len(nodes) > 0
	nodes = slices.DeleteFunc(nodes, func(n store.Node) bool { return left(n) < q.memory || n.Processors < q.processors })
	slices.SortFunc(nodes, func(a, b store.Node) int { return cmp.Or(cmp.Compare(left(b), left(a)), cmp.Compare(a.ID, b.ID)) })
	for _, node := range nodes {
		is.with = append(is.with, node.ID)
	}
	return is, nil
}

// gives has the home be known to the Locus of the node, and is where that is, or why
// not. What cannot be known to have come to nothing is taken back (settle).
func (p *Pool) gives(ctx context.Context, o *opening, node string, q ask) (*control.Locus, string) {
	if node == p.self {
		return p.givesHere(ctx, o, q)
	}
	of := seat{o.home, node}
	one, left, err := p.enters(ctx, of)
	if err != nil {
		return nil, failed
	}
	defer left()
	p.mu.Lock()
	had, secret, term, epoch := one.by == o, one.secret, one.term, one.epoch
	p.mu.Unlock()
	is := reply{Is: unknown}
	if had {
		// Whoever of it is there next has what the first has: another credential would
		// end what that one does. So there is nothing to write, there or here.
		q.Term, q.Epoch = term, epoch
		is, err = p.asks(ctx, node, asksReserve, o.home, q)
	}
	if err == nil && is.Is == unknown {
		// One for each opening of the home at each node, and another where the last was let
		// go of there.
		var drawn [32]byte
		_, _ = rand.Read(drawn[:]) // It never fails.
		had, secret = false, control.Secret(hex.EncodeToString(drawn[:]))
		p.forgets(o, node, one)
		q.Secret = secret
		if err = p.lists(ctx, o.home, node); err == nil {
			is, q, err = p.tells(ctx, o.home, node, asksProvision, q, true, func(heard *store.Behind) (int64, int64, error) { return p.Rows.Draw(o.home, node, p.self, heard) })
			term, epoch = q.Term, q.Epoch
		}
	}
	if err == nil && is.Is == done && (!locusdir.IsHost(is.Host) || !locusdir.IsIdentities(is.Identities)) {
		err = errors.New("it does not say where or who its Locus is")
	}
	if err == nil && is.Is == done {
		// Its teller knows whose word to take before the home is told of a place there.
		err = o.loci.Place(node, is.Identities)
	}
	refused := "refused " + o.home + " at " + node
	if err != nil || is.Is != done {
		if err != nil || is.Is != noRoom && is.Is != draining {
			why := letters.Printed(is.Is + " " + is.Why)
			if err != nil {
				is.Is, why = failed, letters.Printed(err.Error())
			}
			p.once(refused, "a home gets no place at a node", "home", o.home, "node", node, "why", why)
		}
		if !had {
			p.settlesSoon()
		}
		return nil, is.Is
	}
	p.news(refused)
	p.mu.Lock()
	still := p.seats[of] == one
	if still {
		one.by, one.secret, one.term, one.epoch = o, secret, term, epoch
	}
	p.mu.Unlock()
	if !still {
		// Nobody trusts the node any more, since it was asked (Untrust).
		p.knows(o, o.loci.Leave(node))
		return nil, failed
	}
	return locusdir.At(is.Host, is.Identities, string(secret)), done
}

// unanswered is of a node that did not say what became of what it was asked: it would not
// of the next thing either.
type unanswered struct{ error }

// row is the home as it is written down, or store.ErrRemoved where it is not.
func (p *Pool) row(home string) (is store.Home, err error) {
	all, err := p.Rows.Homes()
	if err != nil {
		return is, err // Which is no word of whether the home is here.
	}
	i := slices.IndexFunc(all, func(row store.Home) bool { return row.ID == home })
	if i < 0 {
		return is, store.ErrRemoved
	}
	return all[i], nil
}

// lists has it be known that the home keeps something at the node from now on, to whoever
// has the home next: before there is anything. Where it was placed there before it is.
func (p *Pool) lists(ctx context.Context, home, node string) error {
	if _, is, err := p.Rows.Known(home, node); err != nil || is {
		return err
	}
	row, err := p.row(home)
	if err != nil || !row.Replicated {
		return err
	}
	if p.Book == nil {
		return errors.New("the home is kept in object storage, and this cyfr-hostd is started with none")
	}
	if err := p.Book.Adds(ctx, home, node); err != nil {
		return fmt.Errorf("where the home keeps something is not written down beside its claim: %w", err)
	}
	return nil
}

// tells says one thing of the home's credential at the node, by the term and the epoch that are
// drawn for it, and is what comes of it and what was said. Where the node is in another term, as
// once the home has come to this one, or heard a later epoch than this one knows of, as from this
// one before its hostd.db was put back, it is said once more by what is next there. Where it
// knows the home by another's word it is shown, once, what those have signed that had the home
// before.
//
// has is whether the home is this node's own. Of any other there is nothing to say but that it
// is known by this one's word no more: how far this node knows it to have come is another's
// opening, and nothing is shown that would have this one's word count.
func (p *Pool) tells(ctx context.Context, home, node, kind string, q ask, has bool, draws func(heard *store.Behind) (term, epoch int64, err error)) (is reply, says ask, err error) {
	if has {
		row, err := p.row(home)
		if err != nil {
			return is, q, err
		}
		q.Opening = row.Generation
	}
	var heard *store.Behind
	for behinds, shows := 0, has && p.Book != nil; ; {
		if q.Term, q.Epoch, err = draws(heard); err != nil {
			return is, q, err
		}
		if is, err = p.asks(ctx, node, kind, home, q); err != nil {
			return is, q, unanswered{err}
		}
		switch {
		case is.Is == others && shows:
			shows = false
			if q.Handovers, err = p.Book.Handovers(ctx, home); err != nil {
				return is, q, fmt.Errorf("the home is known there by another node's word, and what that one signed is not to be had: %w", err)
			}
			if len(q.Handovers) > 0 {
				continue
			}
		case is.Is == behind:
			if is.Epoch < 0 || is.Epoch >= store.MostEpoch-1 || is.Term < 0 || is.Term >= store.MostEpoch {
				return is, q, fmt.Errorf("it says that it heard epoch %d of term %d, after which there is none: `cyfr-hostd node rebind %s %s`, typed there, has it count anew", is.Epoch, is.Term, home, p.self)
			}
			heard = &store.Behind{Term: is.Term, Epoch: is.Epoch}
			if behinds++; behinds < 2 {
				continue
			}
		}
		return is, q, nil
	}
}

// givesHere is a place on this very node, whose Locus the home knows by the credential
// of its opening.
func (p *Pool) givesHere(ctx context.Context, o *opening, q ask) (*control.Locus, string) {
	gives, err := p.runs.takes(ctx)
	if err != nil {
		return nil, failed
	}
	defer gives()
	if is, _ := p.runs.admits(o.home, q); is != done {
		return nil, is
	}
	locus, err := p.Locus.Own(o.home)
	if err != nil {
		p.Log.Error("a home gets no place on its own node", "home", o.home, "why", err)
	}
	if locus == nil {
		return nil, failed
	}
	// Who that is may be another by now than it was a moment ago.
	if err := o.loci.Own(p.who); err != nil {
		p.knows(o, err)
		return nil, failed
	}
	p.runs.promises(o.home, q.Memory)
	return locus, done
}

// enters is the home at the node, for as long as nobody else says anything of it to that,
// until left is called. One that is there for no opening is forgotten then.
func (p *Pool) enters(ctx context.Context, of seat) (one *seated, left func(), err error) {
	for {
		p.mu.Lock()
		if one = p.seats[of]; one == nil {
			one = &seated{turn: make(chan struct{}, 1)}
			p.seats[of] = one
		}
		p.mu.Unlock()
		select {
		case one.turn <- struct{}{}:
		case <-ctx.Done():
			return nil, nil, context.Cause(ctx)
		}
		p.mu.Lock()
		is := p.seats[of] == one
		p.mu.Unlock()
		if is {
			return one, func() {
				p.mu.Lock()
				if one.by == nil && p.seats[of] == one {
					delete(p.seats, of)
				}
				p.mu.Unlock()
				<-one.turn
			}, nil
		}
		<-one.turn // It was forgotten meanwhile.
	}
}

// forgets has nothing of the opening be at the node any more, by what is known here. Its
// teller takes that node's word for nothing from then on.
func (p *Pool) forgets(o *opening, node string, one *seated) {
	p.mu.Lock()
	is := one != nil && one.by == o
	if is {
		one.by, one.secret, one.term, one.epoch = nil, "", 0, 0
	}
	p.mu.Unlock()
	if is {
		p.knows(o, o.loci.Leave(node))
	}
}

// at is the home at the node, or nil.
func (p *Pool) at(of seat) *seated {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.seats[of]
}

// isAt is whether something of the opening is at the node.
func (p *Pool) isAt(o *opening, node string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	one := p.seats[seat{o.home, node}]
	return one != nil && one.by == o
}

// leaves has nothing of the opening be at the node any more.
func (p *Pool) leaves(o *opening, node string) {
	if p.isAt(o, node) {
		p.forgets(o, node, p.at(seat{o.home, node}))
		p.settlesSoon()
	}
}

// releases has the node hold no room any more for what is not to come there, and the
// home be known there no more where nothing of it is there. The home counts on
// neither: the one runs out, and the other is tried until it is so.
func (p *Pool) releases(ctx context.Context, o *opening, q question) told {
	switch {
	case q.node == p.self:
		if p.runs != nil {
			p.runs.releases(o.home, q.memory)
		}
	case q.last:
		p.leaves(o, q.node)
	case p.isAt(o, q.node):
		// What does not come there runs out by itself.
		_, _ = p.asks(ctx, q.node, asksRelease, o.home, ask{Memory: q.memory})
	}
	return answered(released, q)
}

func (p *Pool) settles(ctx context.Context) { again(ctx, p.owes, p.settle) }

// settle has each home of this node's be known at no node where nothing of its opening
// is: after it has closed, after it has left there, after a node did not say what came
// of it, after another cyfr-hostd than this one had it be known, and after it has come here,
// where it may be known by what the node before had it be.
func (p *Pool) settle(ctx context.Context) {
	all, err := p.Rows.Credentials()
	if err != nil {
		p.once("credentials", "where homes are known is not to be had", "why", err)
		return
	}
	p.news("credentials")
	owed := map[string][]string{}
	for _, c := range all {
		if c.By == p.self && c.Live {
			owed[c.Node] = append(owed[c.Node], c.Home)
		}
	}
	var waits sync.WaitGroup
	for node, homes := range owed {
		waits.Go(func() {
			var failed error
			for _, home := range homes {
				err := p.takesBack(ctx, seat{home, node})
				if err == nil {
					continue
				}
				failed = err
				if ctx.Err() == nil {
					p.once("owed "+node, "a home that has left a node may be known to its Locus still, and it is told so again", "home", home, "node", node, "why", letters.Printed(err.Error()))
				}
				// What it says of one home it says of no other.
				if errors.As(err, new(unanswered)) {
					break
				}
			}
			if failed == nil {
				p.news("owed " + node)
			}
		})
	}
	waits.Wait()
}

// takesBack has the home be known at the node no more, unless it is there.
func (p *Pool) takesBack(ctx context.Context, of seat) error {
	one, left, err := p.enters(ctx, of)
	if err != nil {
		return err
	}
	defer left()
	p.mu.Lock()
	is := one.by != nil
	p.mu.Unlock()
	if is {
		return nil
	}
	// It has been this node's own once it was open here. One that this node stands by for, or
	// that is on its way here, has not been yet, whatever comes of that: nor has one that it
	// tries to take over, or that was offered to it and does not come.
	row, err := p.row(of.home)
	if err != nil && !errors.Is(err, store.ErrRemoved) {
		return err
	}
	has := row.Activation != ""
	came, _, err := p.tells(ctx, of.home, of.node, asksRevoke, ask{}, has, func(heard *store.Behind) (int64, int64, error) { return p.Rows.Withdraw(of.home, of.node, heard) })
	if err != nil {
		return err
	}
	// Where the home is the node's own, or known there by another's word, nothing of it is
	// known there by this one's.
	if came.Is != done && came.Is != own && came.Is != others {
		return errors.New("it answers " + came.Is)
	}
	if !has && row.State == store.Moving {
		return nil // Whose the home is by then is still to be said once it is open here.
	}
	return p.Rows.Ended(of.home, of.node)
}

// Drain has nothing new come to this node from now on, or has it be as any other again.
// No other node has a say in that, and this one none in any other's.
func (p *Pool) Drain(ctx context.Context, is bool) error {
	if p.runs == nil {
		if is {
			return errRunsNone
		}
		return Undrain(p.Rows, p.Locus)
	}
	gives, err := p.runs.takes(ctx)
	if err != nil {
		return err
	}
	defer gives()
	if is {
		return p.runs.drains()
	}
	return Undrain(p.Rows, p.Locus)
}

// Drained is nil once the node has said, signed by the key that it is known by here,
// that it is drained and that nothing of any home is on it. Its machine may be taken away
// then, and on no other word. This node is drained by being asked so, if it drains and is
// empty. Another is by its own operator alone, and nothing changes there.
func (p *Pool) Drained(ctx context.Context, node string) error {
	if node == p.self {
		if p.runs == nil {
			return errRunsNone
		}
		if err := p.seals(ctx); err != nil {
			return fmt.Errorf("this node is not drained: %w", err)
		}
	}
	is, err := p.asks(ctx, node, asksDrained, node, ask{})
	if err != nil {
		return err
	}
	if is.Is != done {
		return fmt.Errorf("the node %s: %s", node, letters.Printed(is.Why))
	}
	if is.Report == nil || is.Report.State != store.NodeDraining {
		return fmt.Errorf("the node %s does not say that it drains", node)
	}
	if has := is.Report.has(); has != "" {
		return fmt.Errorf("the node %s is not drained: %s", node, has)
	}
	if node == p.self {
		return nil
	}
	// It is the last that is known of it, should it be trusted no more after that: no
	// home of this node's has anything there (store.Untrust).
	public, err := p.Rows.Trusted(node)
	if err == nil {
		_, err = p.Rows.Report(is.Report.node(node, public))
	}
	return err
}

func (p *Pool) seals(ctx context.Context) error {
	gives, err := p.runs.takes(ctx)
	if err != nil {
		return err
	}
	defer gives()
	return p.runs.seals(ctx)
}

// Trusting is what is written down of which nodes are trusted, and of what is known here by
// whose word.
type Trusting interface {
	Credentials() ([]store.Credential, error)
	Homes() ([]store.Home, error)
	Emptied(node string) (homes []string, err error)
	Untrust(node string) error
	Binding
}

// Left is of a node that is trusted no more, homes of which are known to the Locus here
// still.
type Left struct {
	Node string
	// Homes are those, and Why is why each is, in the same order.
	Homes []string
	Why   []error
}

func (l *Left) Error() string {
	each := make([]string, len(l.Homes))
	for i, home := range l.Homes {
		each[i] = fmt.Sprintf("%s (%v)", home, l.Why[i])
	}
	return "the node " + l.Node + " is trusted no more, and homes of its are known to this node's Locus still. The same command, typed again, goes on with them: " + strings.Join(each, ", ")
}

// Untrust has the node be trusted no more, and takes from the Locus of this one, self, what
// each home is known by there by its word. It is done home by home, and for each only while
// that word is the last there was: a home that opens meanwhile keeps its own.
//
// Where the node said last that nothing is there it stands beside no home's claim any more
// that the home keeps something at it: whoever has the home next would ask a machine for that
// which may be gone. book may be nil.
//
// It is *Left where a home cannot be taken. Asked again it goes on with those, though the
// node is trusted no more by then, and is store.ErrUntrusted once there is none.
func Untrust(ctx context.Context, rows Trusting, book Book, locus *locusdir.Locus, self, node string) error {
	homes, err := rows.Emptied(node)
	if err != nil {
		return err
	}
	for _, home := range homes {
		if book == nil {
			break
		}
		// Of one that is another's by now that is for the other to say.
		if err := book.Drops(ctx, home, node); err != nil && !errors.Is(err, replica.ErrElsewhere) {
			return fmt.Errorf("the node is trusted still, since it is not written down that the home %s keeps nothing there: %w", home, err)
		}
	}
	// Also what is live no more: that is written down before it is taken.
	its, err := theirs(rows, self, func(c store.Credential) bool { return c.By == node })
	if err != nil {
		return err
	}
	if gone := rows.Untrust(node); errors.Is(gone, store.ErrUntrusted) {
		if len(its) == 0 {
			return gone // No home was ever known here by its word.
		}
		known, err := locus.Knows()
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return fmt.Errorf("the node %s is trusted no more, and what homes of its are known to this node's Locus is not to be looked at: %w", node, err)
		}
		its = slices.DeleteFunc(its, func(c store.Credential) bool { return !slices.Contains(known, c.Home) })
		if len(its) == 0 {
			return gone
		}
	} else if gone != nil {
		return gone
	}
	left := &Left{Node: node}
	for _, c := range its {
		if err := withdraws(rows, locus, c); err != nil && !isPast(err) {
			left.Homes, left.Why = append(left.Homes, c.Home), append(left.Why, err)
		}
	}
	if len(left.Homes) > 0 {
		return left
	}
	return nil
}

// Untrust has nothing be heeded any more that the node says, none of its homes be known
// to the Locus here, and nothing be known of it: trusted again it is as a new one.
func (p *Pool) Untrust(ctx context.Context, node string) error {
	left := p.untrusts(ctx, node)
	// Once it is trusted no more all of this goes, at each time that it is asked for.
	if left != nil && !errors.As(left, new(*Left)) && !errors.Is(left, store.ErrUntrusted) {
		return left
	}
	p.mu.Lock()
	delete(p.fresh, node)
	delete(p.saidOnce, "silent "+node)
	delete(p.saidOnce, "owed "+node)
	// Whoever is at one of these still finds the node untrusted, or the seat forgotten.
	maps.DeleteFunc(p.seats, func(of seat, _ *seated) bool { return of.node == node })
	p.mu.Unlock()
	for _, o := range p.opened() {
		p.knows(o, o.loci.Leave(node))
	}
	return left
}

func (p *Pool) untrusts(ctx context.Context, node string) error {
	if p.runs == nil {
		return Untrust(ctx, p.Rows, p.Book, p.Locus, p.self, node)
	}
	gives, err := p.runs.takes(ctx)
	if err != nil {
		return err
	}
	defer gives()
	its, err := theirs(p.Rows, p.self, func(c store.Credential) bool { return c.By == node })
	if err != nil {
		return err
	}
	left := Untrust(ctx, p.Rows, p.Book, p.Locus, p.self, node)
	if left == nil || errors.As(left, new(*Left)) {
		for _, c := range its {
			p.runs.frees(c.Home)
		}
	}
	return left
}

// Listed is a node that is trusted, for an operator.
type Listed struct {
	store.Node
	// Heard is how long ago it was asked for what it said last, by this node's own
	// clock, or nil where this cyfr-hostd has heard nothing of it: no home is placed on
	// it then, and none where that is longer than FreshFor.
	Heard *time.Duration
}

// List is every node that is trusted, where no cyfr-hostd that asks them serves.
func List(rows interface{ Nodes() ([]store.Node, error) }) ([]Listed, error) {
	nodes, err := rows.Nodes()
	all := make([]Listed, len(nodes))
	for i, node := range nodes {
		all[i].Node = node
	}
	return all, err
}

// List is every node that is trusted.
func (p *Pool) List() ([]Listed, error) {
	all, err := List(p.Rows)
	p.mu.Lock()
	defer p.mu.Unlock()
	for i := range all {
		if at, is := p.fresh[all[i].ID]; is {
			ago := p.Now().Sub(at)
			all[i].Heard = &ago
		}
	}
	return all, err
}

// Own is what this node says of itself, or nil where it runs no virtual machines for
// the group.
func (p *Pool) Own() (*store.Node, error) {
	if p.runs == nil {
		return nil, nil
	}
	is, err := p.runs.reports()
	if err != nil {
		return nil, err
	}
	node := is.node(p.self, p.Key.Public())
	return &node, nil
}
