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
	"log/slog"
	"net"
	"slices"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// FreshFor is how long what a node said of itself counts, from before it was
	// asked. A node that is silent for longer has no home placed on it.
	FreshFor = 15 * time.Second
	// looksEach is how often each node is asked, and how often what a home has left
	// somewhere is looked for.
	looksEach = 5 * time.Second
	// homeAtOnce is how many of one home's questions are answered at once.
	homeAtOnce = 8
	// endsWithin is how long a node that stops goes on having its homes be known
	// nowhere. What is left is for the next that starts.
	endsWithin = 5 * time.Second
)

// Rows are where it is written down: hostd.db.
type Rows interface {
	Homes() ([]store.Home, error)
	Nodes() ([]store.Node, error)
	Trusted(node string) (ed25519.PublicKey, error)
	Untrust(node string) error
	Report(store.Node) (written bool, err error)
	Credentials() ([]store.Credential, error)
	Draw(home, node, by string, after int64) (epoch int64, err error)
	Withdraw(home, node string, after int64) (epoch int64, err error)
	Ended(home, node string) error
	Heed(c store.Credential, key ed25519.PublicKey) error
	Drain() (store.Drain, error)
	SetDrain(store.Drain) error
	NextEpoch(least int64) (int64, error)
}

// Config is what a node has to do with places.
type Config struct {
	Key   *identity.Key
	Rows  Rows
	Locus *locusdir.Locus
	Log   *slog.Logger
	// Places is whether this node's homes may ask for a place.
	Places bool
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
	// seats are the homes at the nodes, by both.
	seats map[seat]*seated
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
	// by is the opening of the home that it is known there for, and secret what by.
	// It is of mu.
	by     *opening
	secret control.Secret
}

// opening is a home from when it may ask until it has ended.
type opening struct{ home string }

// New is the pool as the node that serves its homes has it. Homes may be answered from
// here on, and nothing is asked of any node before Start.
func New(config Config) (*Pool, error) {
	p := &Pool{Config: config, self: config.Key.ID(), owes: make(chan struct{}, 1), fresh: map[string]time.Time{}, seats: map[seat]*seated{}, saidOnce: map[string]bool{}, strangers: map[string]bool{}}
	if p.Now == nil {
		p.Now = time.Now
	}
	var err error
	if p.shows, err = p.Key.Certificate(); err != nil || p.Gauge == nil {
		return p, err
	}
	is, err := p.Rows.Drain()
	if err != nil {
		return nil, err
	}
	p.Locus.Shut(is == store.Drained)
	p.runs = &runs{Pool: p, gauge: p.Gauge, host: p.Host, since: p.Now(), turn: make(chan struct{}, 1), promised: map[string][]promise{}}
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

// once writes something down, unless it was already and nothing has changed (again).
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

func (p *Pool) again(what string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	delete(p.saidOnce, what)
}

// each does something again and again, and at once whenever it is told to.
func each(ctx context.Context, told <-chan struct{}, does func(context.Context)) {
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

func (p *Pool) looks(ctx context.Context) { each(ctx, nil, p.look) }

// look asks every node that this one knows a way to what it has.
func (p *Pool) look(ctx context.Context) {
	nodes, err := p.Rows.Nodes()
	if err != nil {
		p.once("nodes", "which nodes there are is not to be had", "why", err)
		return
	}
	p.again("nodes")
	var all sync.WaitGroup
	for _, node := range nodes {
		if node.Dials == "" {
			continue
		}
		all.Go(func() {
			if err := p.hears(ctx, node); err != nil && ctx.Err() == nil {
				p.once("silent "+node.ID, "a node does not say what it has, and no home is placed on it meanwhile", "node", node.ID, "why", letters.Printed(err.Error()))
			} else if err == nil {
				p.again("silent " + node.ID)
			}
		})
	}
	all.Wait()
}

// hears has what the node says of itself be what is known of it. It counts from
// before it was asked, so nothing that was on its way for long is taken for new.
func (p *Pool) hears(ctx context.Context, node store.Node) error {
	asked := p.Now()
	is, err := p.asks(ctx, node.ID, asksReport, node.ID, ask{}, asksWithin)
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
// is closed. Nothing of the home is to be known at any other node from then on.
func (p *Pool) Answer(home, socket string, user, group int) (io.Closer, error) {
	if user == 0 {
		return nil, errRoot
	}
	o := &opening{home}
	at, err := homesock.Open(socket, user, group, homeAtOnce, func(ctx context.Context, conn net.Conn) { p.answersHome(ctx, conn, o) })
	if err != nil {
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
	p.mu.Lock()
	for _, one := range p.seats {
		if one.by == o {
			one.by, one.secret = nil, ""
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
	is := p.places
	if q.releases {
		is = p.releases
	}
	_, _ = conn.Write(is(ctx, o, q).text())
}

// places is a place for what the home asks one for: on the node it names, or on the
// one that has most left of those that have room.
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
	one := p.seatOf(seat{o.home, node})
	select {
	case one.turn <- struct{}{}:
		defer func() { <-one.turn }()
	case <-ctx.Done():
		return nil, failed
	}
	p.mu.Lock()
	had := one.by == o
	q.Secret = one.secret
	p.mu.Unlock()
	if !had {
		// One for each opening of the home at each node. Whoever of it is there next
		// has the same: another would end what the first has.
		var drawn [32]byte
		_, _ = rand.Read(drawn[:]) // It never fails.
		q.Secret = control.Secret(hex.EncodeToString(drawn[:]))
	}
	is, err := p.tells(ctx, o.home, node, asksProvision, q, func(after int64) (int64, error) { return p.Rows.Draw(o.home, node, p.self, after) })
	if err == nil && is.Is == done && (!locusdir.IsHost(is.Host) || !locusdir.IsIdentities(is.Identities)) {
		err = errors.New("it does not say where or who its Locus is")
	}
	if err != nil || is.Is != done {
		if err != nil || is.Is != noRoom && is.Is != draining {
			why := letters.Printed(is.Is + " " + is.Why)
			if err != nil {
				is.Is, why = failed, letters.Printed(err.Error())
			}
			p.Log.Warn("a home gets no place at a node", "home", o.home, "node", node, "why", why)
		}
		if !had {
			p.settlesSoon()
		}
		return nil, is.Is
	}
	p.mu.Lock()
	one.by, one.secret = o, q.Secret
	p.mu.Unlock()
	return locusdir.At(is.Host, is.Identities, string(q.Secret)), done
}

// tells says one thing of the home's credential at the node, by the epoch that is
// drawn for it, and is what comes of it. Where the node heard a later one than this
// one knows of, as from the node that had the home before or from this one before its
// hostd.db was put back, it is said once more by one later than that.
func (p *Pool) tells(ctx context.Context, home, node, kind string, q ask, draws func(after int64) (int64, error)) (is reply, err error) {
	for range 2 {
		if q.Epoch, err = draws(is.Epoch); err != nil {
			return is, err
		}
		if is, err = p.asks(ctx, node, kind, home, q, asksWithin); err != nil || is.Is != behind {
			return is, err
		}
	}
	return is, nil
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
	p.runs.promises(o.home, q.Memory)
	return locus, done
}

func (p *Pool) seatOf(of seat) *seated {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.seats[of] == nil {
		p.seats[of] = &seated{turn: make(chan struct{}, 1)}
	}
	return p.seats[of]
}

// leaves has nothing of the opening be at the node any more.
func (p *Pool) leaves(o *opening, node string) {
	p.mu.Lock()
	if one := p.seats[seat{o.home, node}]; one != nil && one.by == o {
		one.by, one.secret = nil, ""
	}
	p.mu.Unlock()
	p.settlesSoon()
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
	default:
		if _, err := p.asks(ctx, q.node, asksRelease, o.home, ask{Memory: q.memory}, asksWithin); err != nil {
			p.once("silent "+q.node, "a node does not answer, and no home is placed on it meanwhile", "node", q.node, "why", letters.Printed(err.Error()))
		}
	}
	return answered(released, q)
}

func (p *Pool) settles(ctx context.Context) { each(ctx, p.owes, p.settle) }

// settle has each home of this node's be known at no node where nothing of its opening
// is: after it has closed, after it has left there, after a node did not say what came
// of it, and after another cyfr-hostd than this one had it be known.
func (p *Pool) settle(ctx context.Context) {
	all, err := p.Rows.Credentials()
	if err != nil {
		p.once("credentials", "where homes are known is not to be had", "why", err)
		return
	}
	p.again("credentials")
	owed := map[string][]string{}
	for _, c := range all {
		if c.By == p.self && c.Live {
			owed[c.Node] = append(owed[c.Node], c.Home)
		}
	}
	var each sync.WaitGroup
	for node, homes := range owed {
		each.Go(func() {
			for _, home := range homes {
				if err := p.takesBack(ctx, seat{home, node}); err != nil {
					if ctx.Err() == nil {
						p.once("owed "+node, "a home that has left a node may be known to its Locus still, and it is told so again", "home", home, "node", node, "why", letters.Printed(err.Error()))
					}
					return // It would not answer the next either.
				}
				p.again("owed " + node)
			}
		})
	}
	each.Wait()
}

// takesBack has the home be known at the node no more, unless it is there.
func (p *Pool) takesBack(ctx context.Context, of seat) error {
	one := p.seatOf(of)
	select {
	case one.turn <- struct{}{}:
		defer func() { <-one.turn }()
	case <-ctx.Done():
		return ctx.Err()
	}
	p.mu.Lock()
	is := one.by != nil
	p.mu.Unlock()
	if is {
		return nil
	}
	came, err := p.tells(ctx, of.home, of.node, asksRevoke, ask{}, func(after int64) (int64, error) { return p.Rows.Withdraw(of.home, of.node, after) })
	if err != nil {
		return err
	}
	if came.Is != done {
		return errors.New("it answers " + came.Is)
	}
	return p.Rows.Ended(of.home, of.node)
}

// Drain has nothing new come to the node from now on, which is this one or another
// that trusts it, or has it be as any other again.
func (p *Pool) Drain(ctx context.Context, node string, is bool) error {
	_, err := p.asksOf(ctx, node, map[bool]string{true: asksDrain, false: asksUndrain}[is], asksWithin)
	return err
}

// Drained is nil once the node has said, signed by the key that it is known by here,
// that it drains and that nothing of any home is on it. Its machine may be taken away
// then, and on no other word.
func (p *Pool) Drained(ctx context.Context, node string) error {
	is, err := p.asksOf(ctx, node, asksDrained, drainsWithin)
	if err != nil {
		return err
	}
	if is.Report == nil || is.Report.State != store.NodeDraining {
		return fmt.Errorf("the node %s does not say that it drains", node)
	}
	if has := is.Report.has(); has != "" {
		return fmt.Errorf("the node %s is not drained: %s", node, has)
	}
	return nil
}

// asksOf asks the node something of itself for an operator, who is told why not.
func (p *Pool) asksOf(ctx context.Context, node, kind string, within time.Duration) (is reply, err error) {
	if node == p.self && p.runs == nil {
		return is, errRunsNone
	}
	is, err = p.asks(ctx, node, kind, node, ask{}, within)
	if err == nil && is.Is != done {
		err = fmt.Errorf("the node %s: %s", node, letters.Printed(is.Why))
	}
	return is, err
}

// Untrust has nothing be heeded any more that the node says, and none of its homes be
// known to the Locus here.
func (p *Pool) Untrust(ctx context.Context, node string) error {
	if p.runs == nil {
		return p.Rows.Untrust(node)
	}
	gives, err := p.runs.takes(ctx)
	if err != nil {
		return err
	}
	defer gives()
	known, err := p.runs.theirs(func(c store.Credential) bool { return c.By == node })
	if err != nil {
		return err
	}
	// With the node's row each of these is live no more.
	if err := p.Rows.Untrust(node); err != nil {
		return err
	}
	for _, home := range known {
		err = errors.Join(err, p.runs.forgets(home))
	}
	return err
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
