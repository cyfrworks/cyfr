// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"slices"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// promisedFor is how long room is held for what a home was given a place for. By
	// then it is there, and is measured, or it does not come.
	promisedFor = time.Minute
	// mostPromises is for how much of one home room is held at once at the most. All of
	// it together is half of the node's memory at the most: no home has others get none.
	mostPromises = 32
)

// errRunsNone is of a node that has no virtual machines of the group's.
var errRunsNone = errors.New("this node runs no virtual machines for the group: `cyfr-hostd serve --kvm-listen` has one do so")

var (
	// errNotDraining is of a node that is asked whether it is drained, and that nobody
	// has drained, and errNotDrained of one that has yet to be found empty.
	errNotDraining = errors.New("it is not draining: `cyfr-hostd node drain`, typed there, has it be")
	errNotDrained  = errors.New("it drains, and is not known to be empty: `cyfr-hostd node drained`, typed there, says so once it is")
)

// runs is this node as one that runs virtual machines for the homes of the group.
type runs struct {
	*Pool
	gauge Gauge
	host  string
	// epoch is that of its reports, and since when it counts within that: by a clock
	// that nobody sets. last is the last moment that one was of, and is of mu.
	epoch int64
	since time.Time
	last  int64
	// turn is whoever changes what homes are known here, or how the node stands, one
	// at a time.
	turn chan struct{}
	// ended is since when each home that is removed is known here no more, as far as this
	// process knows. It is of whoever has the turn.
	ended map[string]time.Time

	mu sync.Mutex
	// promised is what is held for each home, and until when. For what of the home's it
	// is, is not known.
	promised map[string][]promise
}

type promise struct {
	bytes int64
	until time.Time
}

// reserved is how much is held now for all homes together, and for the one and in how
// many parts.
func (r *runs) reserved(of string) (all, its int64, parts int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := r.Now()
	for home, held := range r.promised {
		held = slices.DeleteFunc(held, func(one promise) bool { return !now.Before(one.until) })
		if r.promised[home] = held; len(held) == 0 {
			delete(r.promised, home)
		}
		for _, one := range held {
			all += one.bytes
			if home == of {
				its += one.bytes
				parts++
			}
		}
	}
	return all, its, parts
}

func (r *runs) promises(home string, bytes int64) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.promised[home] = append(r.promised[home], promise{bytes, r.Now().Add(promisedFor)})
}

// releases has as much not be held any more for the home, if it is.
func (r *runs) releases(home string, bytes int64) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if i := slices.IndexFunc(r.promised[home], func(one promise) bool { return one.bytes == bytes }); i >= 0 {
		r.promised[home] = slices.Delete(r.promised[home], i, i+1)
	}
}

// reports is what the node says of itself now.
func (r *runs) reports() (is report, err error) {
	drain, err := r.Rows.Drain()
	if err != nil {
		return is, err
	}
	m, err := r.gauge.Measure()
	if err != nil {
		return is, err
	}
	reserved, _, _ := r.reserved("")
	is = report{
		Address: r.host, KVM: m.KVM, Capacity: m.Capacity, Available: m.Available, Processors: m.Processors,
		Active: m.Active, Reserved: reserved, Hibernated: m.Hibernated, HibernatedBytes: m.HibernatedBytes, KeptDisks: m.KeptDisks, DiskFree: m.DiskFree,
		State: store.NodeDraining, Epoch: r.epoch, At: r.moment(),
	}
	if drain == store.DrainReady {
		is.State = store.NodeReady
	}
	return is, nil
}

// moment is when a report is made, in Unix milliseconds: no two are of one.
func (r *runs) moment() int64 {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.last = max(r.last+1, r.since.UnixMilli()+r.Now().Sub(r.since).Milliseconds())
	return r.last
}

// room is whether that much more has room on a node that says so of itself.
func (r report) room(memory, processors int64) bool {
	return r.KVM && r.Available-r.Reserved >= memory && r.Processors >= processors
}

// admits is why a home gets no place here, or done. A node that drains takes what is
// for a disk that is here already, and nothing else, and one that is drained nothing.
func (r *runs) admits(home string, q ask) (is, why string) {
	drain, err := r.Rows.Drain()
	if err != nil {
		r.Log.Error("whether the node drains is not to be had, and no home gets a place on it", "why", err)
		return failed, "it is not known whether it drains"
	}
	if drain == store.Drained {
		return draining, ""
	}
	_, its, parts := r.reserved(home)
	if parts >= mostPromises {
		return noRoom, ""
	}
	now, err := r.reports()
	if err != nil {
		r.Log.Error("what the node has is not to be measured, and no home gets a place on it", "why", err)
		return failed, "it cannot be measured"
	}
	if now.State != store.NodeReady {
		disks, err := r.Locus.DisksOf(home)
		if err != nil {
			r.Log.Error("what a home keeps here is not to be looked at", "home", home, "why", err)
			return failed, "what it keeps cannot be looked at"
		}
		if !q.Pinned || disks == 0 {
			return draining, ""
		}
	}
	if its+q.Memory > now.Capacity/2 || !now.room(q.Memory, q.Processors) {
		return noRoom, ""
	}
	return done, ""
}

// takes is the turn to change something, until gives is called.
func (r *runs) takes(ctx context.Context) (gives func(), err error) {
	select {
	case r.turn <- struct{}{}:
		if ctx.Err() == nil {
			return func() { <-r.turn }, nil
		}
		<-r.turn
		return nil, context.Cause(ctx)
	case <-ctx.Done():
		return nil, context.Cause(ctx)
	}
}

// isBounded is whether the question is of as much as there may be: what a peer says is
// counted here for every home, and is never less than nothing.
func (q ask) isBounded() bool {
	return q.Memory > 0 && q.Memory <= homesock.Greatest && q.Processors > 0 && q.Processors <= mostProcessors
}

// does is the answer to what the node from asks, which is known by the key.
func (r *runs) does(ctx context.Context, kind, about, from string, public ed25519.PublicKey, q ask) reply {
	nothing := reply{Is: failed, Why: "nothing is asked of it that it knows"}
	switch kind {
	case asksReport, asksDrained:
		if about != r.self {
			return nothing
		}
	case asksProvision, asksReserve, asksRevoke, asksRelease, asksForget:
		if !homes.IsID(about) || q.Opening < 0 || q.Opening >= homesock.Greatest {
			return nothing
		}
		// Whatever is said of a credential is of a term and an epoch.
		if kind != asksRelease && (q.Epoch <= 0 || q.Epoch >= store.MostEpoch || q.Term < 0 || q.Term >= store.MostEpoch) {
			return reply{Is: failed, Why: "it is of an epoch that there is none of"}
		}
	default:
		return nothing
	}
	if kind == asksReport {
		is, err := r.reports()
		if err != nil {
			r.once("unmeasured", "what the node has is not to be measured, and no home gets a place on it", "why", err)
			return reply{Is: failed, Why: "it cannot be measured"}
		}
		r.news("unmeasured")
		return reply{Is: done, Report: &is}
	}
	gives, err := r.takes(ctx)
	if err != nil {
		return reply{Is: failed, Why: "it is busy"}
	}
	defer gives()
	says := store.Credential{Home: about, Node: r.self, By: from, Term: q.Term, Epoch: q.Epoch, Live: kind == asksProvision, Opening: q.Opening}
	switch kind {
	case asksProvision:
		return r.provisions(says, public, q)
	case asksReserve:
		return r.reserves(about, from, q)
	case asksRevoke:
		return r.revokes(says, public, q.Handovers)
	case asksForget:
		return r.erases(says, public, q.Handovers)
	case asksRelease:
		if c, is, err := r.Rows.Known(about, r.self); err != nil || !is || !c.Live || c.By != from || q.Memory <= 0 || q.Memory > homesock.Greatest {
			return reply{Is: unknown}
		}
		r.releases(about, q.Memory)
		return reply{Is: done}
	}
	is, err := r.attests()
	if err != nil {
		return reply{Is: failed, Why: err.Error()}
	}
	return reply{Is: done, Report: &is}
}

// refuses is the answer where a home of another node gets no place for a reason that is
// this machine's.
func (r *runs) refuses(home, node string, why error) reply {
	r.Log.Error("a home of another node gets no place here", "home", home, "node", node, "why", why)
	return reply{Is: failed, Why: "its Locus does not know the home"}
}

// isOthers is whether what is kept here for the home, if anything is, is not by the word of
// the node that asks, by what is written down and by the handovers that it shows. A home that
// is known by nobody's word keeps nothing here that anybody may have: what is there all the
// same is for this node's operator to see to.
func (r *runs) isOthers(home, from string, shown [][]byte) (kept, is bool, err error) {
	if kept, err = r.Locus.KeepsOf(home); err == nil {
		err = r.Rows.Whose(home, r.self, from, kept, shown)
	}
	if errors.As(err, new(*store.Elses)) {
		return kept, true, nil
	}
	return kept, false, err
}

// provisions has the home be known here by the credential. That it is to be is on the
// disk first, and then the credential is, before it is answered.
func (r *runs) provisions(c store.Credential, public ed25519.PublicKey, q ask) reply {
	if !locusdir.IsSecret(string(q.Secret)) || !q.isBounded() {
		return reply{Is: failed, Why: "it is no credential, or for no room that there may be"}
	}
	// A home of this node's own keeps what it has here itself (store.ErrOwn).
	is, err := r.isOwn(c.Home)
	if err != nil {
		return r.refuses(c.Home, c.By, err)
	}
	if is {
		return reply{Is: own}
	}
	kept, is, err := r.isOthers(c.Home, c.By, q.Handovers)
	if err != nil {
		return r.refuses(c.Home, c.By, err)
	}
	if is {
		return r.isAnothers(c)
	}
	if is, why := r.admits(c.Home, q); is != done {
		return reply{Is: is, Why: why}
	}
	who, err := r.Locus.Who()
	if err != nil {
		return r.refuses(c.Home, c.By, err)
	}
	if is := r.heeds(c, public, kept, q.Handovers, func(err error) reply { return r.refuses(c.Home, c.By, err) }); is.Is != done {
		return is
	}
	delete(r.ended, c.Home)
	err = r.Rows.While(c, func() error { return r.Locus.Give(c.Home, string(q.Secret)) })
	if is := r.counts(c, err, func(err error) reply { return r.refuses(c.Home, c.By, err) }); is.Is != done {
		return is
	}
	r.promises(c.Home, q.Memory)
	return reply{Is: done, Host: r.host, Identities: who}
}

// isAnothers is the answer to a node that says something of a home which is known here by
// another's word. It is written down once for each of the two.
func (r *runs) isAnothers(c store.Credential) reply {
	r.once("another's "+c.By, "a node asks for a home that is known here by another node's word, or of which something is kept here by nobody's, and is refused", "home", c.Home, "node", c.By)
	return reply{Is: others}
}

// reserves holds room for more of a home that is known here by the credential of that term and
// epoch, and by the word of the node that asks. Nothing is written for it.
func (r *runs) reserves(home, from string, q ask) reply {
	if !q.isBounded() {
		return reply{Is: failed, Why: "it is for no room that there may be"}
	}
	c, is, err := r.Rows.Known(home, r.self)
	if err != nil {
		return r.refuses(home, from, err)
	}
	if !is || !c.Live || c.By != from || c.Term != q.Term || c.Epoch != q.Epoch {
		return reply{Is: unknown}
	}
	if is, why := r.admits(home, q); is != done {
		return reply{Is: is, Why: why}
	}
	who, err := r.Locus.Who()
	if err != nil {
		return r.refuses(home, from, err)
	}
	if known, err := r.Locus.Knows(); err != nil {
		return r.refuses(home, from, err)
	} else if !slices.Contains(known, home) {
		return reply{Is: unknown}
	}
	r.promises(home, q.Memory)
	return reply{Is: done, Host: r.host, Identities: who}
}

// revokes has the home be known here no more, if that is by the word of the node that says
// so. So a node to which a home has come says whose it is by now, before anything of the
// home is here again: what it was known by before ends with it. Where the word is another's
// there is nothing of that node's to end.
func (r *runs) revokes(c store.Credential, public ed25519.PublicKey, shown [][]byte) reply {
	wrong := func(err error) reply {
		r.Log.Error("a home of another node is known to the Locus still", "home", c.Home, "node", c.By, "why", err)
		return reply{Is: failed}
	}
	kept, is, err := r.isOthers(c.Home, c.By, shown)
	if err != nil {
		return wrong(err)
	}
	if is {
		return reply{Is: others}
	}
	if is := r.heeds(c, public, kept, shown, wrong); is.Is != done {
		return is
	}
	return r.counts(c, r.forgets(c), wrong)
}

// forgets has the home be known here no more, which was withdrawn as c has it, unless it is
// this node's own by now, or known by a later word (store.While).
func (r *runs) forgets(c store.Credential) error {
	r.frees(c.Home)
	return withdraws(r.Rows, r.Locus, c)
}

// withdraws is forgets where no room is held for any home.
func withdraws(rows Binding, locus *locusdir.Locus, c store.Credential) error {
	c.Live = false
	return rows.While(c, func() error { return locus.Take(c.Home) })
}

// frees holds room for the home no more.
func (r *runs) frees(home string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.promised, home)
}

// isPast is whether nothing was done since the home is another matter by now.
func isPast(err error) bool {
	return errors.Is(err, store.ErrOwn) || errors.As(err, new(*store.Elses)) || errors.As(err, new(*store.Behind))
}

// drains has nothing new come to the node from now on.
func (r *runs) drains() error {
	now, err := r.Rows.Drain()
	if err != nil || now != store.DrainReady {
		return err
	}
	return r.Rows.SetDrain(store.DrainDraining)
}

// Undrain has the node be as any other again.
func Undrain(rows interface{ SetDrain(store.Drain) error }, locus *locusdir.Locus) error {
	if err := rows.SetDrain(store.DrainReady); err != nil {
		return err
	}
	locus.Shut(false)
	return nil
}

// Hold has no home be known to the Locus of a node that is drained, whatever the node is
// started as: it said that nothing comes there any more.
func Hold(rows interface{ Drain() (store.Drain, error) }, locus *locusdir.Locus) error {
	is, err := rows.Drain()
	if err == nil {
		locus.Shut(is == store.Drained)
	}
	return err
}

// attests is what a node says of itself that is drained, and it fails for any other. It
// changes nothing, whoever asks.
func (r *runs) attests() (is report, err error) {
	was, err := r.Rows.Drain()
	if err != nil {
		return is, err
	}
	switch was {
	case store.DrainReady:
		return is, errNotDraining
	case store.DrainDraining:
		return is, errNotDrained
	}
	known, err := r.Locus.Knows()
	if err != nil {
		return is, err
	}
	if len(known) > 0 {
		return is, locusdir.Known(len(known))
	}
	return r.bare()
}

// seals has a node that drains be drained, once it is rid of all it had: no virtual
// machine runs or sleeps, no disk is kept, no room is promised, and no home of its own is
// open with its Locus. From then on no home is known to that, of this node or another,
// until Undrain. So what it says of itself stays so: homes of other nodes that had
// nothing here are let go of before that, and nothing can have begun by then that was not
// seen.
//
// Where it is not so nothing has changed but, at the latest, that such homes were let go
// of. A node that is drained already is never less than that for having been asked again.
func (r *runs) seals(ctx context.Context) (err error) {
	was, err := r.Rows.Drain()
	if err != nil {
		return err
	}
	switch was {
	case store.DrainReady:
		return errNotDraining
	case store.Drained:
		r.Locus.Shut(true)
		return nil
	}
	if _, err := r.bare(); err != nil {
		return err
	}
	r.Locus.Shut(true)
	defer func() {
		if err == nil {
			return
		}
		// It is let be as it was once that is on the disk, and is shut until then.
		if failed := r.Rows.SetDrain(store.DrainDraining); failed != nil {
			err = errors.Join(err, failed)
			return
		}
		r.Locus.Shut(false)
	}()
	if err := r.letsGo(); err != nil {
		return err
	}
	if err := r.Locus.Empty(ctx); err != nil {
		return err
	}
	if err := r.Rows.SetDrain(store.Drained); err != nil {
		return err
	}
	// What began in the last moment is there by now.
	_, err = r.bare()
	return err
}

// letsGo has no home of another node's be known here any more, unless one of this node's
// own is: then none is let go of. It goes by the Locus's own files, and each goes before
// that is written down: what failed is done the next time.
func (r *runs) letsGo() error {
	known, err := r.Locus.Knows()
	if err != nil {
		return err
	}
	mine, err := owned(r.Rows)
	if err != nil {
		return err
	}
	open := 0
	for _, home := range known {
		if mine[home] {
			open++
		}
	}
	if open > 0 {
		return locusdir.Known(open)
	}
	live, err := theirs(r.Rows, r.self, func(c store.Credential) bool { return c.Live })
	if err != nil {
		return err
	}
	for _, home := range known {
		// The Locus is shut, so none of these is of an opening of this node's own.
		r.frees(home)
		if err := r.Locus.Take(home); err != nil {
			return err
		}
	}
	for _, c := range live {
		if err := r.Rows.Ended(c.Home, r.self); err != nil {
			return err
		}
	}
	return nil
}

// bare is what the node says of itself, and fails unless it is rid of all it had.
func (r *runs) bare() (is report, err error) {
	if is, err = r.reports(); err != nil {
		return is, fmt.Errorf("it cannot be measured: %w", err)
	}
	if has := is.has(); has != "" {
		return is, errors.New(has)
	}
	return is, nil
}

// owned are the homes that are this node's own (store.Home). Of none is anything given to
// another node here, nor taken from it: also of one that is removed, until all of it is gone
// that is to be deleted.
func owned(rows interface{ Homes() ([]store.Home, error) }) (map[string]bool, error) {
	all, err := rows.Homes()
	mine := map[string]bool{}
	for _, row := range all {
		mine[row.ID] = !row.Theirs
	}
	return mine, err
}

func (r *runs) isOwn(home string) (bool, error) {
	mine, err := owned(r.Rows)
	return mine[home], err
}

// theirs is what homes of other nodes are known by at this one, self, or were, of what is such
// a credential. A home that this node has itself by now has none: what it is known by here is
// of its own opening.
func theirs(rows Trusting, self string, such func(store.Credential) bool) (known []store.Credential, err error) {
	all, err := rows.Credentials()
	if err != nil {
		return nil, err
	}
	mine, err := owned(rows)
	if err != nil {
		return nil, err
	}
	for _, c := range all {
		if c.Node == self && !mine[c.Home] && such(c) {
			known = append(known, c)
		}
	}
	return known, nil
}
