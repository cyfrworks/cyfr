// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"maps"
	"slices"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// promisedFor is how long room is held for what a home was given a place for. By
// then it is there, and is measured, or it does not come.
const promisedFor = time.Minute

// errRunsNone is of a node that has no virtual machines of the group's.
var errRunsNone = errors.New("this node runs no virtual machines for the group: `cyfr-hostd serve --kvm-listen` has one do so")

// errNotDraining is of a node that is asked whether it is drained, and that nobody
// has drained.
var errNotDraining = errors.New("it is not draining: `cyfr-hostd node drain` has it be")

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

	mu sync.Mutex
	// promised is what is held for each home, and until when. For what of the home's it
	// is, is not known.
	promised map[string][]promise
}

type promise struct {
	bytes int64
	until time.Time
}

// reserved is how much is held now, for all homes together.
func (r *runs) reserved() (bytes int64) {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := r.Now()
	for home, all := range r.promised {
		all = slices.DeleteFunc(all, func(one promise) bool { return !now.Before(one.until) })
		if r.promised[home] = all; len(all) == 0 {
			delete(r.promised, home)
		}
		for _, one := range all {
			bytes += one.bytes
		}
	}
	return bytes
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
	is = report{
		Address: r.host, KVM: m.KVM, Capacity: m.Capacity, Available: m.Available, Processors: m.Processors,
		Active: m.Active, Reserved: r.reserved(), Hibernated: m.Hibernated, HibernatedBytes: m.HibernatedBytes, KeptDisks: m.KeptDisks, DiskFree: m.DiskFree,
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
// for a disk that is here already, and nothing else.
func (r *runs) admits(home string, q ask) (is, why string) {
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
	if !now.room(q.Memory, q.Processors) {
		return noRoom, ""
	}
	return done, ""
}

// takes is the turn to change something, until gives is called.
func (r *runs) takes(ctx context.Context) (gives func(), err error) {
	select {
	case r.turn <- struct{}{}:
		return func() { <-r.turn }, nil
	case <-ctx.Done():
		return nil, context.Cause(ctx)
	}
}

// does is the answer to what the node from asks, which is known by the key.
func (r *runs) does(ctx context.Context, kind, about, from string, public ed25519.PublicKey, q ask) reply {
	ofHome := kind == asksProvision || kind == asksRevoke || kind == asksRelease
	if ofHome != homes.IsID(about) || !ofHome && about != r.self {
		return reply{Is: failed, Why: "nothing is asked of it that it knows"}
	}
	if kind == asksReport {
		is, err := r.reports()
		if err != nil {
			r.once("unmeasured", "what the node has is not to be measured, and no home gets a place on it", "why", err)
			return reply{Is: failed, Why: "it cannot be measured"}
		}
		r.again("unmeasured")
		return reply{Is: done, Report: &is}
	}
	gives, err := r.takes(ctx)
	if err != nil {
		return reply{Is: failed, Why: "it is busy"}
	}
	defer gives()
	switch kind {
	case asksProvision:
		return r.provisions(store.Credential{Home: about, Node: r.self, By: from, Epoch: q.Epoch, Live: true}, public, q)
	case asksRevoke:
		return r.revokes(store.Credential{Home: about, Node: r.self, By: from, Epoch: q.Epoch}, public)
	case asksRelease:
		r.releases(about, q.Memory)
		return reply{Is: done}
	case asksDrain, asksUndrain:
		if err := r.drains(kind == asksDrain); err != nil {
			r.Log.Error("whether the node drains is not to be written down", "why", err)
			return reply{Is: failed, Why: "it cannot be written down there"}
		}
		r.Log.Info(kind, "by", from)
		return reply{Is: done}
	case asksDrained:
		is, err := r.drained(ctx)
		if err != nil {
			return reply{Is: failed, Why: err.Error()}
		}
		return reply{Is: done, Report: &is}
	}
	return reply{Is: failed, Why: "nothing is asked of it that it knows"}
}

// provisions has the home be known here by the credential. That it is to be is on the
// disk first, and then the credential is, before it is answered.
func (r *runs) provisions(c store.Credential, public ed25519.PublicKey, q ask) reply {
	if !locusdir.IsSecret(string(q.Secret)) {
		return reply{Is: failed, Why: "it is no credential"}
	}
	if is, why := r.admits(c.Home, q); is != done {
		return reply{Is: is, Why: why}
	}
	wrong := func(err error) reply {
		r.Log.Error("a home of another node gets no place here", "home", c.Home, "node", c.By, "why", err)
		return reply{Is: failed, Why: "its Locus does not know the home"}
	}
	who, err := r.Locus.Who()
	if err != nil {
		return wrong(err)
	}
	var last *store.Behind
	switch err := r.Rows.Heed(c, public); {
	case errors.As(err, &last):
		return reply{Is: behind, Epoch: last.Epoch}
	case errors.Is(err, store.ErrOwn):
		return reply{Is: own}
	case err != nil:
		return wrong(err)
	}
	if err := r.Locus.Give(c.Home, string(q.Secret)); err != nil {
		return wrong(err)
	}
	r.promises(c.Home, q.Memory)
	return reply{Is: done, Host: r.host, Identities: who}
}

// revokes has the home be known here no more, if that is by the word of the node that
// says so. Where it is by another's by now there is nothing of the one's left.
func (r *runs) revokes(c store.Credential, public ed25519.PublicKey) reply {
	var last *store.Behind
	switch err := r.Rows.Heed(c, public); {
	case errors.As(err, &last) && last.By == c.By:
		return reply{Is: behind, Epoch: last.Epoch}
	case last != nil, errors.Is(err, store.ErrOwn):
		return reply{Is: done}
	case err != nil:
		r.Log.Error("a home of another node is known to the Locus still", "home", c.Home, "node", c.By, "why", err)
		return reply{Is: failed}
	}
	if err := r.forgets(c.Home); err != nil {
		r.Log.Error("a home of another node is known to the Locus still", "home", c.Home, "node", c.By, "why", err)
		return reply{Is: failed}
	}
	return reply{Is: done}
}

func (r *runs) forgets(home string) error {
	r.mu.Lock()
	delete(r.promised, home)
	r.mu.Unlock()
	return r.Locus.Take(home)
}

// drains has nothing new come to the node from now on, or has it be as any other
// again.
func (r *runs) drains(is bool) error {
	if !is {
		if err := r.Rows.SetDrain(store.DrainReady); err != nil {
			return err
		}
		r.Locus.Shut(false)
		return nil
	}
	now, err := r.Rows.Drain()
	if err != nil || now != store.DrainReady {
		return err
	}
	return r.Rows.SetDrain(store.DrainDraining)
}

// drained is what a node says of itself that drains and is rid of all it had, and it
// fails for any other: while a virtual machine runs or sleeps, a disk is kept or room
// is promised. From then on no home is known to its Locus, of this node or another,
// until the node is drained no more. So what it says stays so: those that had nothing
// here are let go of before it is said, and nothing can have begun by then that was not
// seen.
func (r *runs) drained(ctx context.Context) (is report, err error) {
	was, err := r.Rows.Drain()
	if err != nil {
		return is, err
	}
	if was == store.DrainReady {
		return is, errNotDraining
	}
	if is, err = r.bare(); err != nil {
		return is, err
	}
	r.Locus.Shut(true)
	defer func() {
		if err != nil {
			r.Locus.Shut(false)
			err = errors.Join(err, r.Rows.SetDrain(store.DrainDraining))
		}
	}()
	known, err := r.theirs(func(store.Credential) bool { return true })
	if err != nil {
		return is, err
	}
	for _, home := range known {
		if err := errors.Join(r.Rows.Ended(home, r.self), r.forgets(home)); err != nil {
			return is, err
		}
	}
	if err := r.Locus.Empty(ctx); err != nil {
		return is, err
	}
	// Before it is said: a cyfr-hostd that is started again holds to it.
	if err := r.Rows.SetDrain(store.Drained); err != nil {
		return is, err
	}
	// What began in the last moment is there by now.
	return r.bare()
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

// theirs are the homes of other nodes that may be known here, of those whose credential
// is such a one. A home that this node has itself by now is none: what it is known by
// here is of its own opening.
func (r *runs) theirs(such func(store.Credential) bool) (homes []string, err error) {
	all, err := r.Rows.Credentials()
	if err != nil {
		return nil, err
	}
	rows, err := r.Rows.Homes()
	if err != nil {
		return nil, err
	}
	own := map[string]bool{}
	for _, row := range rows {
		own[row.ID] = row.State != store.Removed
	}
	for _, c := range all {
		if c.Node == r.self && c.Live && !own[c.Home] && such(c) {
			homes = append(homes, c.Home)
		}
	}
	return homes, nil
}

// held are the homes that room is held for, for a test.
func (r *runs) held() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return slices.Sorted(maps.Keys(r.promised))
}
