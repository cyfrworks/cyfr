// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package standby has one node of a hosting group stand by for a home of another,
// so that it may take the home over once that one is silent. The two speak as those
// of a transfer do, by the object storage they share, and whose the home is, and who
// stands by for it, its claim alone says:
//
//	naming    on the node that has the home, until the claim names the other
//	named     from then on: each change of what the home's teller keeps is sent
//	clearing  until the claim names nobody any more
//	standing  on the node that stands by: it has what the teller keeps, and watches
//	taking    from before it first tries to take the home over, until it has or cannot
//	leaving   from before it first takes away what it made for the home, until that is gone
//	taken     over: the home is the other's, by its claim
//	cleared   over: the node stands by no more
//
// The home's files are in the storage as they are for its own node. What is not,
// and what no node reads, is the teller's: that is sealed by the one teller to a key
// of the other, each time to another.
//
// No home is taken over by itself: an operator has it be (TakeOver).
package standby

import (
	"cmp"
	"context"
	"crypto/ed25519"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// looksEach is how often a node looks at each home that it stands by for or that
	// has a standby, and for what other nodes ask of it.
	looksEach = 5 * time.Second
	// again is how long after a step failed it is tried once more, and longest the
	// most that is: twice as long each time.
	again   = time.Second
	longest = time.Minute
)

// Homes are the homes of the node.
type Homes interface {
	// These are of a home of this node's.
	Shares(id string) (homes.Leaving, error)
	Appoints(ctx context.Context, id, node string, written func(context.Context) error) error
	Stirs(id string) (<-chan struct{}, error)
	Follow(ctx context.Context, id string, heard func(store.Custody)) error
	Custody(ctx context.Context, id string) (store.Custody, error)
	Seal(ctx context.Context, id, standby string, to homes.Recipient) (homes.Sealed, error)
	// And these of one that this node stands by for.
	Expect(ctx context.Context, is homes.Leaving, as store.State, written func(home store.Home, kept bool) error) error
	Await(ctx context.Context, id, standby string, first *homes.Had, anew bool) (homes.Recipient, error)
	Receive(ctx context.Context, id, standby string, bundle []byte, is store.Custody) error
	Holds(ctx context.Context, id string) (store.Custody, error)
	Opening(id string) bool
	As(id string) store.State
	Claim(ctx context.Context, id, version string) error
	Settle(id string) error
	// Withdraw is *homes.Unanswered where no other node has just said that it has the home.
	Withdraw(ctx context.Context, id string, had homes.Had) error
	// Keys fails unless what opens the home is here.
	Keys(ctx context.Context, id string) error
	// Spent is whether what was sealed for the home to a key of this node is of no use any more.
	Spent(ctx context.Context, id string, had homes.Had) (bool, error)
	Reclaim(ctx context.Context, id string, as homes.Stays, written func(from, to store.State) error) error
}

// Rows are the standbys as they are written down, and the nodes that are trusted:
// hostd.db.
type Rows interface {
	Standbys() ([]store.Stand, error)
	// Appoint and StandBy are of a node that is trusted by the key as they are
	// written.
	Appoint(b store.Stand, key ed25519.PublicKey) error
	// Alone fails while another standby of the home is not over here, and Stays while a
	// transfer of it is not.
	Alone(home string) error
	Stays(home string) error
	StandBy(home store.Home, kept bool, shown [][]byte, b store.Stand, key ed25519.PublicKey) error
	// AddStand is of one that is over before anything was made by it.
	AddStand(store.Stand) error
	MoveStand(store.Stand) error
	ShiftStand(b store.Stand, from, to store.State) error
	Trusted(node string) (ed25519.PublicKey, error)
	// Follows says whose a home is by now that was taken over, of one that was known here
	// by another node's word before it came, or, with kept, that may keep something here.
	Follows(home, node, to string, last int64, kept bool) error
}

// Book is where the homes keep something on other nodes, and whose each is by the word of
// those that had it: internal/places.
type Book interface {
	// Adds has it stand beside the claim of a home of this node's, for the one that may
	// take it over. Takes has it be known here of a home that was, and Passes signs one
	// over that was taken over from here.
	Adds(ctx context.Context, home string, nodes ...string) error
	Takes(ctx context.Context, home, from string, opening int64, handed bool) error
	Passes(ctx context.Context, home, to string, opening int64) error
	Handovers(ctx context.Context, home string) ([][]byte, error)
	// Signed is what this node signed as it handed a home over last, or nothing.
	Signed(ctx context.Context, home string) (identity.Handover, error)
}

// Witness is this node's rollback witness: how far each home has come, that one has
// come so far, and when one comes further than it had.
type Witness interface {
	Kept(home string) (store.Mark, error)
	Keep(home string, told store.Mark) (store.Mark, error)
	Rises(home string) <-chan struct{}
}

// Config is what a node's standbys are of.
type Config struct {
	Key   *identity.Key
	Homes Homes
	Rows  Rows
	Book  Book
	// Witness is what this node's own homes tell how far they have come, which is said
	// to the node that stands by, and what a home is held to that this node takes
	// over: nobody opens one here with less than it was known to have where it was.
	Witness Witness
	Group   *replica.Group
	Log     *slog.Logger
	// Looks is how often it looks, Silent how long a claim has to stand, and Now what
	// the time is, or nothing for the usual.
	Looks, Silent time.Duration
	Now           func() time.Time
	// Answers is how long the home's own node is waited for to say that it has the home, before what
	// is here of it stays.
	Answers time.Duration
}

// Standbys are those of one node: of its homes that another stands by for, and of
// the others' that it does.
type Standbys struct {
	Config
	self string
	box  *letters.Box

	ctx  context.Context
	end  context.CancelFunc
	work sync.WaitGroup

	mu sync.Mutex
	// under are those that are not over, by their ids, and lately why those that were
	// ended since this process began were.
	under  map[string]*under
	lately map[string]string
	// yet is what the other node has of the home of one that is over, by its id, and kept whether this
	// process has told the other one that what is here stays.
	yet  map[string]string
	kept map[string]bool
}

// under is a standby that is under way.
type under struct {
	// at has room for one at a time: whoever does a step of it.
	at chan struct{}
	// stirred has it be looked at at once.
	stirred chan struct{}
	// unsure has the home's teller be asked anew what it keeps, where nobody follows it
	// now.
	unsure chan struct{}
	// over is closed once it is.
	over chan struct{}

	// These are the Standbys' mu's: the standby as its row has it, why its last step
	// failed, why the home did not open as it was last taken over, why this node leaves
	// it, what the home's teller keeps by its own last word and the opening it was so
	// after, and since when the claim stands.
	store.Stand
	why    string
	shut   string
	left   string
	now    store.Custody
	covers int64
	watch  replica.Watch

	// These are whoever's who is at it: what the other node was told by this process,
	// of each kind, and the key that this node waits by.
	told map[string]said
	key  homes.Recipient
	// counted is whether this process has counted what it says of the teller on from
	// what was written down, which may have been put back.
	counted bool
}

// Start has every standby that is not over go on, and this node be asked for
// others, until Stop.
func Start(config Config) (*Standbys, error) {
	e := still(config)
	rows, err := e.Rows.Standbys()
	if err != nil {
		return nil, err
	}
	for _, row := range rows {
		switch {
		case row.State.Finished():
		case e.own(row):
			e.goes(row)
		default:
			e.Log.Error("a standby is of two other nodes, and stays as it is: hostd.db is another node's", "standby", row.ID, "home", row.Home, "primary", row.Primary, "node", row.Node, "state", row.State)
		}
	}
	e.work.Go(e.listens)
	return e, nil
}

// still is a node of which no standby goes on yet.
func still(config Config) *Standbys {
	e := &Standbys{Config: config, self: config.Key.ID(), under: map[string]*under{}, lately: map[string]string{}, yet: map[string]string{}, kept: map[string]bool{}}
	e.box = &letters.Box{Key: e.Key, Trusted: e.Rows.Trusted, Kept: e.Group.Letters(replica.Standbys), Of: "standby", Sealed: bundle, Log: e.Log}
	if e.Looks == 0 {
		e.Looks = looksEach
	}
	if e.Silent == 0 {
		e.Silent = replica.SilentFor
	}
	if e.Answers == 0 {
		e.Answers = answersWithin
	}
	if e.Now == nil {
		e.Now = time.Now
	}
	e.ctx, e.end = context.WithCancel(context.Background())
	return e
}

// own is whether this node is one of the two, by the state that the row is in too.
// hostd.db may be a copy of another node's: what that has to say is not this one's.
func (e *Standbys) own(row store.Stand) bool {
	switch row.State {
	case store.StandbyStanding, store.StandbyTaking, store.StandbyLeaving:
		return row.Node == e.self
	}
	return row.Primary == e.self
}

// Stop has nothing be done any more, and answers once nothing is. Each standby is
// where its row has it.
func (e *Standbys) Stop() {
	e.mu.Lock()
	e.end()
	e.mu.Unlock()
	e.work.Wait()
}

func of(row store.Stand) *under {
	return &under{Stand: row, at: make(chan struct{}, 1), stirred: make(chan struct{}, 1), unsure: make(chan struct{}, 1), over: make(chan struct{}), told: map[string]said{}}
}

// goes has the standby go on until it is over, or the node stops. On a node that
// has begun to stop it goes on once the next one starts.
func (e *Standbys) goes(row store.Stand) {
	t := of(row)
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.ctx.Err() != nil {
		return
	}
	e.under[row.ID] = t
	e.work.Go(func() { e.drives(t) })
	if row.Primary == e.self {
		e.work.Go(func() { e.follows(t, row.ID, row.Home) })
		e.work.Go(func() { e.watches(t, row.Home) })
	}
}

func (e *Standbys) drives(t *under) {
	first := min(again, e.Looks)
	failed := first
	for {
		before := e.row(t)
		err := e.once(t)
		wait := e.Looks
		switch {
		case err != nil:
			wait, failed = failed, min(2*failed, longest)
		case e.row(t) != before:
			wait, failed = 0, first
		default:
			failed = first
		}
		select {
		case <-t.stirred:
		case <-time.After(wait):
		case <-t.over:
			return
		case <-e.ctx.Done():
			return
		}
	}
}

// takes has nobody else at the standby until done is called.
func (e *Standbys) takes(ctx context.Context, t *under) (done func(), err error) {
	select {
	case t.at <- struct{}{}:
		return func() { <-t.at }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// once does what there is to do of the standby, and writes down why that failed
// where it is another reason than the last.
func (e *Standbys) once(t *under) error {
	done, err := e.takes(e.ctx, t)
	if err != nil {
		return err
	}
	defer done()
	row := e.row(t)
	switch {
	case row.State.Finished():
		return nil // Somebody ended it meanwhile.
	case row.Restored == store.Before:
		err = e.settles(e.ctx, t, row, false)
	case row.Primary == e.self:
		err = e.has(e.ctx, t, row)
	default:
		if err = e.stands(e.ctx, t, row); errors.Is(err, homes.ErrAwake) {
			err = nil // It is being taken over, which is not disturbed.
		}
	}
	if e.ctx.Err() != nil {
		return e.ctx.Err() // It was ended, and says nothing of the standby.
	}
	why := ""
	if err != nil {
		why = letters.Printed(err.Error())
	}
	e.mu.Lock()
	news := why != "" && why != t.why
	t.why = why
	e.mu.Unlock()
	if news {
		e.Log.Warn("a standby waits", "standby", row.ID, "home", row.Home, "state", row.State, "why", why)
	}
	return err
}

func (e *Standbys) row(t *under) store.Stand {
	e.mu.Lock()
	defer e.mu.Unlock()
	return t.Stand
}

// is has the standby be as next, once that is on the disk.
func (e *Standbys) is(t *under, next store.Stand) error {
	return e.writes(t, next, e.Rows.MoveStand)
}

func (e *Standbys) writes(t *under, next store.Stand, written func(store.Stand) error) error {
	if e.row(t) == next {
		return nil
	}
	if err := written(next); err != nil {
		return fmt.Errorf("that the standby is %s was not written: %w", next.State, err)
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if t.State != next.State {
		e.Log.Info("standby", "standby", next.ID, "home", next.Home, "primary", next.Primary, "node", next.Node, "state", next.State)
	}
	t.Stand, t.why = next, ""
	if next.State.Finished() {
		delete(e.under, next.ID)
		close(t.over)
	}
	return nil
}

// ends is is of one that is over, and since why, which whoever reads the one reads
// beside it.
func (e *Standbys) ends(t *under, next store.Stand, why string) error {
	return e.moves(t, next, why, e.Rows.MoveStand)
}

func (e *Standbys) moves(t *under, next store.Stand, why string, written func(store.Stand) error) error {
	e.mu.Lock()
	e.lately[next.ID] = why
	e.mu.Unlock()
	err := e.writes(t, next, written)
	if err != nil {
		e.mu.Lock()
		delete(e.lately, next.ID)
		e.mu.Unlock()
	}
	return err
}

func (e *Standbys) stir(t *under) {
	select {
	case t.stirred <- struct{}{}:
	default: // It is to look already.
	}
}

// tells has the other node be told, unless this process has told it the very same.
func (e *Standbys) tells(ctx context.Context, t *under, kind string, body said) error {
	if was, told := t.told[kind]; told && letters.Same(was, body) {
		return nil
	}
	if err := e.says(ctx, t, kind, body); err != nil {
		return err
	}
	t.told[kind] = body
	return nil
}

// went is whether the home is the other node's by its claim, since an opening after
// the last one that is known of here. A claim that says so from before that is of
// an earlier stay of the home there.
func went(claim *replica.Claim, to string, last int64) (bool, error) {
	if claim == nil || claim.Owner != to {
		return false, nil
	}
	if claim.Generation <= last {
		return false, replica.ErrPutBack
	}
	return true, nil
}

// has is what there is to do on the node that has the home.
func (e *Standbys) has(ctx context.Context, t *under, row store.Stand) error {
	kept, err := e.Witness.Kept(row.Home)
	if err != nil {
		return err
	}
	last := kept.Generation
	claim, _, err := e.Group.Claim(ctx, row.Home)
	if err != nil {
		return err
	}
	next := row
	gone, err := went(claim, row.Node, max(last, row.Covers))
	if err != nil {
		return err
	}
	if !gone && row.State != store.StandbyNaming && claim != nil && claim.Owner != e.self {
		// Nobody but the node that stands by can have taken it over, whomever that one has
		// handed it on to since.
		gone = claim.Generation > max(last, row.Covers)
	}
	if gone {
		// Whoever keeps something of the home takes the other node's word for it by this,
		// and it is told only here: until it is there this is not over.
		last = max(last, row.Covers)
		if err := e.Book.Passes(ctx, row.Home, row.Node, last); err != nil {
			return fmt.Errorf("the home was taken over, and is not signed over: %w", err)
		}
		if err := e.Rows.Follows(row.Home, e.self, row.Node, last, false); err != nil {
			return err
		}
		next.State = store.StandbyTaken
		if err := e.ends(t, next, "the node took the home over. "+restored.Removes); err != nil {
			return err
		}
		e.Log.Warn("a home was taken over by the node that stood by for it, and does not open here any more", "standby", row.ID, "home", row.Home, "node", row.Node)
		_, err := e.clear(ctx, row)
		return err
	}
	if _, err := e.Rows.Trusted(row.Node); errors.Is(err, store.ErrUntrusted) && row.State != store.StandbyClearing {
		// It was, or it would not stand by. Its operator said otherwise while a restore was under
		// way: the claim names it no more, by which it could take the home over.
		next.State = store.StandbyClearing
		return e.ends(t, next, "the node is trusted no more")
	} else if err != nil && !errors.Is(err, store.ErrUntrusted) {
		return err
	}
	own := claim != nil && claim.Owner == e.self && !claim.Retired
	names := func(node string) error {
		return e.Homes.Appoints(ctx, row.Home, node, func(ctx context.Context) error {
			if node == "" && !own {
				return nil // It names whom it does, and is not this node's to change.
			}
			return e.Group.Stand(ctx, row.Home, node, last)
		})
	}
	switch row.State {
	case store.StandbyNaming:
		if own {
			// Before the other node may take the home over.
			if err := e.Book.Adds(ctx, row.Home); err != nil {
				return err
			}
		}
		if err := names(row.Node); err != nil {
			return err
		}
		next.State = store.StandbyNamed
		return e.is(t, next)
	case store.StandbyClearing:
		if err := names(""); err != nil {
			return err
		}
		// That one may have heard already that it is dismissed, and say why its copy is there still.
		var no *said
		told, err := e.box.Kept.Read(ctx, row.ID, dismiss)
		if err == nil && told == nil {
			no, err = e.hears(ctx, row, refused)
		}
		if err == nil && no != nil {
			// One that was sent what opens the home has to hear who has that before its own key goes (had).
			var sent []byte
			if sent, err = e.box.Kept.Read(ctx, row.ID, bundle); sent != nil {
				no = nil
			}
		}
		if err != nil {
			return err
		}
		if no == nil {
			// The storage keeps it for the other node, however long that is away.
			opening := int64(0)
			if own {
				opening, err = e.keyed(ctx, row)
			}
			if errors.Is(err, homes.ErrAwake) || ctx.Err() != nil {
				return err
			}
			if err != nil {
				// It holds up nothing here. It is asked again, and that node told then (clears).
				e.Log.Warn("the other node is told later that it stands by no more", "standby", row.ID, "why", err)
			} else if err := e.says(ctx, t, dismiss, said{Generation: opening}); err != nil {
				return err
			}
		}
		next.State = store.StandbyCleared
		if err := e.is(t, next); err != nil || no == nil {
			return err
		}
		_, err = e.clear(ctx, next)
		return err
	}
	if !own {
		return replica.ErrElsewhere
	}
	if claim.Standby != row.Node {
		next.State = store.StandbyNaming
		return e.is(t, next)
	}
	if no, err := e.hears(ctx, row, refused); err != nil {
		return err
	} else if no != nil {
		next.State = store.StandbyClearing
		return e.ends(t, next, "the node does not stand by: "+letters.Printed(no.Why))
	}
	// What is written down here of where the home keeps something may be another by now.
	return errors.Join(e.Book.Adds(ctx, row.Home), e.sends(ctx, t, row))
}

// sends has the other node have what the home's teller keeps now.
func (e *Standbys) sends(ctx context.Context, t *under, row store.Stand) error {
	key, err := e.hears(ctx, row, importKey)
	if err != nil {
		return err
	}
	if row, err = e.attests(ctx, t, row, key); err != nil {
		return err
	}
	if key == nil {
		if _, told := t.told[appoint]; !told {
			is, err := e.Homes.Shares(row.Home)
			if err != nil {
				return err
			}
			if err := e.tells(ctx, t, appoint, said{Bytes: is.Bytes}); err != nil {
				return err
			}
		}
	}
	row, told, err := e.announces(ctx, t, row, key)
	if err != nil || !told || key == nil || row.Current() {
		return err
	}
	if was := t.told[bundle]; was.KID == key.Key.KID && was.custody() == row.Now {
		return nil // It is there, and the other node has yet to say that it has it.
	}
	sealed, err := e.Homes.Seal(ctx, row.Home, row.ID, *key.Key)
	if errors.Is(err, homes.ErrAwake) {
		return nil // It is asked again.
	}
	if err != nil {
		return err
	}
	if sealed.Custody != row.Now {
		// It was another by the time that it was sealed. Whoever follows the teller says
		// so, in the order in which it was: that is said to the other node first, and is
		// sealed then. By nothing else is it known here, or what is older might be said
		// after what is newer.
		select {
		case t.unsure <- struct{}{}:
		default: // It is to ask already.
		}
		return nil
	}
	body := said{KID: key.Key.KID, Bundle: sealed.Bundle, Generation: sealed.Generation, Revision: sealed.Revision}
	if err := e.says(ctx, t, bundle, body); err != nil {
		return err
	}
	body.Bundle = nil
	t.told[bundle] = body
	return nil
}

// announces has the other node know what the home's teller keeps, as far as that is
// known here, and is the row by then. It is said before it is there, so that the
// other node knows what it lacks should this one end here. Each time that it is
// another it is counted on, which is on the disk before it is said: from what the
// other node heard last too, since the row here may have been put back.
func (e *Standbys) announces(ctx context.Context, t *under, row store.Stand, key *said) (_ store.Stand, told bool, err error) {
	e.mu.Lock()
	now, covers := t.now, max(t.covers, row.Covers)
	e.mu.Unlock()
	if now.Revision == "" {
		return row, false, nil // Nobody has said yet what it is.
	}
	next, heard := row, int64(0)
	next.Now, next.Covers = now, covers
	if key != nil {
		next.Holds, heard = key.custody(), key.Seq
	}
	if !t.counted || next.Now != row.Now || next.Covers != row.Covers || heard > row.Seq {
		next.Seq = max(row.Seq, heard) + 1
	}
	if err := e.is(t, next); err != nil {
		return row, false, err
	}
	t.counted = true
	return next, true, e.tells(ctx, t, current, said{Generation: now.Generation, Revision: now.Revision, Covers: covers, Seq: next.Seq})
}

// attests has the other node know how far the home has come, as this node's witness
// has it on the disk: each time that it comes further, and at once, whatever of it
// the storage has by then. What was taken away in the home stays so by that where the
// other node has it next. It is counted as what the teller keeps is (announces).
func (e *Standbys) attests(ctx context.Context, t *under, row store.Stand, key *said) (store.Stand, error) {
	mark, err := e.Witness.Kept(row.Home)
	if err != nil {
		return row, err
	}
	if mark.Generation == 0 {
		return row, nil // It has never been open.
	}
	heard := int64(0)
	if key != nil {
		heard = key.WitnessSeq
	}
	if was, told := t.told[witness]; told && was.mark() == mark && heard <= row.WitnessSeq {
		return row, nil
	}
	next := row
	next.WitnessSeq = max(row.WitnessSeq, heard) + 1
	if err := e.is(t, next); err != nil {
		return row, err
	}
	body := said{Generation: mark.Generation, AuthorityRev: &mark.AuthorityRev, Seq: next.WitnessSeq}
	if err := e.says(ctx, t, witness, body); err != nil {
		return next, err
	}
	t.told[witness] = body
	return next, nil
}

// watches has the standby be looked at as soon as the home comes further.
func (e *Standbys) watches(t *under, home string) {
	for {
		rises := e.Witness.Rises(home)
		e.stir(t) // It may have come further before this.
		select {
		case <-rises:
		case <-t.over:
			return
		case <-e.ctx.Done():
			return
		}
	}
}

// follows knows what the teller of a home keeps that another node stands by for,
// for as long as one does: each change while the home is open, and once it is not,
// what that came to.
func (e *Standbys) follows(t *under, id, home string) {
	// Nothing follows it any more from the moment that it is over.
	ctx, end := context.WithCancel(e.ctx)
	defer end()
	e.work.Go(func() {
		defer end()
		select {
		case <-t.over:
		case <-ctx.Done():
		}
	})
	last := ""
	for {
		// Whatever becomes of the home from here on is looked at.
		stirs, err := e.Homes.Stirs(home)
		if err == nil {
			err = e.Homes.Follow(ctx, home, func(is store.Custody) { e.keeps(t, is, is.Generation) })
		}
		wait := min(again, e.Looks) // Its teller has ended, and another is there at once.
		if errors.Is(err, homes.ErrAsleep) {
			if err = e.rests(ctx, t, home); err == nil {
				wait = 0
			}
		}
		why := ""
		if err != nil && ctx.Err() == nil {
			why = letters.Printed(err.Error())
		}
		if why != "" && why != last {
			e.Log.Warn("what a home's teller keeps is not known for now, and is not sent to the node that stands by", "standby", id, "home", home, "why", why)
		}
		last = why
		var later <-chan time.Time
		if wait > 0 {
			later = time.After(wait)
		}
		select {
		case <-stirs:
		case <-t.unsure:
		case <-later:
		case <-ctx.Done():
			return
		}
	}
}

// rests is what the teller of a home keeps that is closed. The claim is read first:
// what is so after an opening is so of that one, though its teller may have heard
// nothing of it, as of one that made a setup link.
func (e *Standbys) rests(ctx context.Context, t *under, home string) error {
	claim, _, err := e.Group.Claim(ctx, home)
	if err != nil {
		return err
	}
	if claim == nil || claim.Owner != e.self {
		return replica.ErrElsewhere // Which may be put right, and is looked at again.
	}
	is, err := e.Homes.Custody(ctx, home)
	if errors.Is(err, homes.ErrAwake) {
		return nil // Which is told of.
	}
	if err == nil {
		e.keeps(t, is, claim.Generation)
	}
	return err
}

// keeps has it be known what the home's teller keeps, and after which opening that
// is so.
func (e *Standbys) keeps(t *under, is store.Custody, covers int64) {
	e.mu.Lock()
	covers = max(covers, is.Generation, t.covers)
	news := is != t.now || covers != t.covers
	t.now, t.covers = is, covers
	e.mu.Unlock()
	if news {
		e.stir(t)
	}
}

// errUnnamed is of a home whose claim does not have this node stand by.
var errUnnamed = errors.New("the home's claim does not name this node as the one that stands by for the node that has it")

// named fails unless this node stands by for the home by its claim.
func (e *Standbys) named(row store.Stand, claim *replica.Claim) error {
	if claim == nil || claim.Retired || claim.OfferedTo != "" || claim.Owner != row.Primary || claim.Standby != e.self {
		return errUnnamed
	}
	return nil
}

// looksAt is the home's claim and its version, on the node that stands by, which
// sees by that how long it has stood.
func (e *Standbys) looksAt(ctx context.Context, t *under, home string) (*replica.Claim, string, error) {
	began := e.Now()
	claim, version, err := e.Group.Claim(ctx, home)
	if err != nil {
		return nil, "", err
	}
	answered := e.Now()
	e.mu.Lock()
	defer e.mu.Unlock()
	t.watch.Sees(version, began, answered)
	return claim, version, nil
}

// errForged is of a home that is this node's by its claim, and that this node was
// not told to take over. Whoever has the storage's key can write that, and nobody
// opens the home by it.
var errForged = errors.New("the home's claim names this node as the one that has it, and it was not taken over here: the object storage was changed by somebody, or hostd.db was put back. The home is not opened")

// heeds is the row once the last that the home's own node said of its teller is
// known, and whether that is what this said is: the same as what is known, or later
// in every way there is.
func heeds(row store.Stand, now *said) (store.Stand, bool) {
	if now.Seq == row.Seq {
		return row, now.custody() == row.Now && now.Covers == row.Covers
	}
	if now.Seq < row.Seq || now.Covers < row.Covers || now.Generation < row.Now.Generation {
		return row, false
	}
	row.Now, row.Covers, row.Seq = now.custody(), now.Covers, now.Seq
	return row, true
}

// stands is what there is to do on the node that stands by.
func (e *Standbys) stands(ctx context.Context, t *under, row store.Stand) error {
	if row.State == store.StandbyLeaving {
		// It was begun, and this node ended, or not all of it went.
		return e.leaves(ctx, t, row, "")
	}
	claim, version, err := e.looksAt(ctx, t, row.Home)
	if err != nil {
		return err
	}
	own := claim != nil && claim.Owner == e.self
	switch {
	case own && row.State != store.StandbyTaking:
		return errForged
	case own:
		if _, err := went(claim, e.self, row.Covers); err != nil {
			return err
		}
		// It was claimed, and this node ended before it was open.
		return e.opens(ctx, t, row, "")
	case row.State == store.StandbyTaking && version != row.Pinned:
		// Whatever was written to take the home over is in the place of a version that
		// is there no more, and is not done any more.
		row.State, row.Pinned = store.StandbyStanding, ""
		if err := e.is(t, row); err != nil {
			return err
		}
		e.shuts(t, "")
	}
	// Until then the home may be this node's at any time, whoever says otherwise.
	if row.State == store.StandbyStanding {
		if over, err := e.hears(ctx, row, dismiss); err != nil {
			return err
		} else if over != nil {
			if err := e.leaves(ctx, t, row, ""); err != nil {
				return err
			}
			_, err = e.clear(ctx, row)
			return err
		}
	}
	if err := e.named(row, claim); err != nil {
		return err
	}
	// Not once this node may have the home: what the home knows of itself is further
	// than what is said of it then, and one that was held to more than it has would not
	// open again.
	var behind error
	if row.State == store.StandbyStanding {
		row, err = e.heedsWitness(ctx, t, row)
		switch {
		case errors.Is(err, errBehind):
			behind = err // What else is said of the home is heard all the same.
		case err != nil && !errors.Is(err, errUnsaid):
			return err
		}
	}
	now, err := e.hears(ctx, row, current)
	if err != nil {
		return err
	}
	if now != nil {
		// What is old was put there again, by whoever kept it, and changes nothing.
		row, _ = heeds(row, now)
		if err := e.is(t, row); err != nil {
			return err
		}
	}
	if row.KID != "" && !row.Current() {
		if row, err = e.receives(ctx, t, row); err != nil {
			return err
		}
	}
	if err := e.awaits(ctx, t, row); err != nil {
		return err
	}
	row = e.row(t)
	key := t.key // What was told is of this one, whichever is next.
	return errors.Join(e.tells(ctx, t, importKey, said{Key: &key, Generation: row.Holds.Generation, Revision: row.Holds.Revision, Seq: row.Seq, WitnessSeq: row.WitnessSeq}), behind)
}

// errBehind is of a home whose own node says that it has come less far than it said
// before, or whose word for how far it has come was put back.
var errBehind = errors.New("what the object storage has of how far the home had come is less than this node knows: it was put back, or the node that has the home was, and `cyfr-hostd standby clear` and `standby set` there begin anew")

// errUnsaid is of a home whose own node has not said how far it has come, or of whose
// word nothing is there any more that is that node's.
var errUnsaid = errors.New("what the home's own node said last of how far the home has come is not in the object storage")

// heedsWitness has this node's witness know how far the home has come, by the last
// that the home's own node said of it, and is the row by then. That is on the disk
// here once this answers, and nothing said later takes it down: what is older, or
// less, is errBehind, and where nothing is said it is errUnsaid: neither changes
// anything.
func (e *Standbys) heedsWitness(ctx context.Context, t *under, row store.Stand) (store.Stand, error) {
	now, err := e.hears(ctx, row, witness)
	if err != nil {
		return row, err
	}
	if now == nil {
		return row, errUnsaid
	}
	known, err := e.Witness.Kept(row.Home)
	if err != nil {
		return row, err
	}
	switch mark := now.mark(); {
	case now.Seq < row.WitnessSeq, !mark.Covers(known), now.Seq == row.WitnessSeq && mark != known:
		return row, errBehind
	case now.Seq == row.WitnessSeq:
		return row, nil
	}
	if _, err := e.Witness.Keep(row.Home, now.mark()); err != nil {
		return row, fmt.Errorf("how far the home has come is not written down here: %w", err)
	}
	next := row
	next.WitnessSeq = now.Seq
	if err := e.is(t, next); err != nil {
		return row, err
	}
	return next, nil
}

// shuts has it be known why the home did not open as it was last taken over, or
// nothing where that is of no matter any more.
func (e *Standbys) shuts(t *under, why string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	t.shut = why
}

// errOlder is of what came from a teller that served less than this node has of it.
var errOlder = errors.New("what the home's teller keeps came from an earlier opening than what this node has of it: it was put back where the home is, and is not taken")

// receives has the home's teller here have what came for it, if anything did by the
// key that this node waits by. That key is of no use after.
func (e *Standbys) receives(ctx context.Context, t *under, row store.Stand) (store.Stand, error) {
	came, err := e.hears(ctx, row, bundle)
	if err != nil || came == nil || came.KID != row.KID {
		return row, err
	}
	next := row
	next.KID = ""
	if came.Generation < row.Holds.Generation {
		// Its teller was put back. That key is not waited by any more.
		return next, errors.Join(errOlder, e.is(t, next))
	}
	if came.custody() != row.Now {
		return row, nil // What is said to be there last is waited for, and nothing else.
	}
	switch err = e.Homes.Receive(ctx, row.Home, row.ID, came.Bundle, came.custody()); {
	case err == nil:
		next.Holds = came.custody()
	case !errors.Is(err, homes.ErrBundle):
		return row, err
	default:
		// It is sent again, to another key.
		e.Log.Warn("what the teller of a home keeps came, and is not what it is said to be", "standby", row.ID, "home", row.Home, "why", err)
	}
	return next, e.is(t, next)
}

// awaits has there be a key that what the home's teller keeps next comes sealed to.
func (e *Standbys) awaits(ctx context.Context, t *under, row store.Stand) (err error) {
	if row.KID != "" && t.key.KID == row.KID {
		return nil
	}
	var first *homes.Had
	if row.Holds.Revision == "" {
		had, err := e.had(ctx, row)
		if err != nil {
			return err
		}
		first = &had
	}
	if row.KID != "" {
		// One from before this process began. Where it is not to be had any more there
		// is another.
		t.key, err = e.Homes.Await(ctx, row.Home, row.ID, nil, false)
		if err == nil && t.key.KID == row.KID || ctx.Err() != nil {
			return ctx.Err()
		}
	}
	if t.key, err = e.Homes.Await(ctx, row.Home, row.ID, first, true); err != nil {
		return err
	}
	row.KID = t.key.KID
	return e.is(t, row)
}

// had is who has a home that this node stands by for, by which opening at the least, and whether anything was
// sent that is not taken in yet: that opens by the key that is here alone, and is of the opening that the
// other node signed. A row that does not know which key was made here is no word that it was another.
func (e *Standbys) had(ctx context.Context, row store.Stand) (homes.Had, error) {
	had := homes.Had{Node: row.Primary, Opening: max(row.Covers, 1)}
	sent, err := e.box.Kept.Read(ctx, row.ID, bundle)
	if err != nil {
		return had, err
	}
	if sent == nil {
		had.Unsent = true
		return had, nil
	}
	came, err := e.hears(ctx, row, bundle)
	if err != nil || came == nil {
		return had, err
	}
	if row.KID != "" && came.KID != row.KID {
		had.Unsent = true
		return had, nil
	}
	had.Opening = max(had.Opening, came.Generation)
	return had, nil
}

// keyed is by which opening this node has the home, if what opens it is here, and else none. It is
// said with a dismissal: the node that stood by has nothing more to ask then. Where that is not known,
// as of a home that opens or closes at this moment, it fails, and is asked again.
func (e *Standbys) keyed(ctx context.Context, row store.Stand) (int64, error) {
	kept, err := e.Witness.Kept(row.Home)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil // Nothing of it is here.
	} else if err != nil {
		return 0, err
	}
	err = e.Homes.Keys(ctx, row.Home)
	if errors.Is(err, homes.ErrKeyless) || errors.Is(err, homes.ErrNoID) {
		return 0, nil
	}
	return kept.Generation, err
}

// leaves takes away what is here of a home that this node is not to stand by for
// any more, whoever says so, and nothing where the home may be this node's (leavable). That it
// does is on the disk first, and then the other node is told: nobody takes the home over from
// then on, and where this ends in the middle it goes on by itself, with a home that may be gone
// by then. Asked again of one that is leaving it is over since why it was at first.
//
// What opens the home goes only once the home's own node has said that it has that, with its
// dismissal or as it is asked (homes.Node.mayGo). Until then it is *homes.Unanswered, and all stays.
func (e *Standbys) leaves(ctx context.Context, t *under, row store.Stand, why string) error {
	if err := e.leavable(ctx, row); err != nil {
		return err
	}
	if row.State != store.StandbyLeaving {
		row.State, row.Pinned = store.StandbyLeaving, ""
		if err := e.is(t, row); err != nil {
			return err
		}
		e.mu.Lock()
		t.left = why
		e.mu.Unlock()
	}
	over, told := e.parts(ctx, t, row)
	had, err := e.had(ctx, row)
	if err != nil {
		return errors.Join(err, told)
	}
	if over != nil && row.Restored == 0 {
		had.Said = over.Generation
	}
	err = e.Homes.Withdraw(ctx, row.Home, had)
	if err != nil && over != nil {
		// Its operator reads there what is here still, and what ends that.
		why := "not all of it is gone yet, and the rest goes by itself: " + letters.Printed(err.Error())
		if no := new(homes.Unanswered); errors.As(err, &no) {
			why = fmt.Sprintf("nothing of it is deleted, since it may be the last that opens the home: %s. `cyfr-hostd standby clear %s`, typed there, ends that", no.Why, row.Home)
		}
		told = errors.Join(told, e.tells(ctx, t, refused, said{Why: why}))
	}
	if errors.As(err, new(*homes.Unanswered)) {
		err = fmt.Errorf("this node stands by no more, and %w. `cyfr-hostd standby clear %s`, typed here, has the home be barred here, and what is here of it stays", err, row.Home)
		return errors.Join(err, told)
	} else if err != nil {
		err = fmt.Errorf("this node stands by no more, and not all that it made for the home is gone. What is left goes by itself, or as `cyfr-hostd standby clear` is typed again while a restore is under way: %w", err)
		return errors.Join(err, told)
	}
	if told != nil {
		e.Log.Warn("the other node is told later that this one does not stand by", "standby", row.ID, "why", told)
	}
	row.State = store.StandbyCleared
	e.mu.Lock()
	why = t.left
	e.mu.Unlock()
	return e.ends(t, row, why)
}

// stays has the standby be over, and what is here of the home stay, which is barred: nobody else has
// just said that it has the home, so what opens it here may be the last. It is what the operator is
// told, whose word has this one stand by no more.
func (e *Standbys) stays(ctx context.Context, t *under, row store.Stand, unanswered *homes.Unanswered) (told string, err error) {
	over, err := e.box.Kept.Read(ctx, row.ID, dismiss)
	if err != nil {
		return "", err
	}
	why := unanswered.Error() + ". The home is barred here. " + restored.Removes
	row.State, row.Pinned = store.StandbyCleared, ""
	err = e.Homes.Reclaim(ctx, row.Home, homes.Barred, func(from, to store.State) error {
		return e.moves(t, row, why, func(next store.Stand) error { return e.Rows.ShiftStand(next, from, to) })
	})
	if err == nil && over != nil {
		if err := e.retains(ctx, row); err != nil {
			e.Log.Warn("the other node is told later that what is here of the home stays", "standby", row.ID, "why", err)
		}
	}
	return why, err
}

// parts has the home's own node be told that this one stands by no more, and why, unless that one
// said so itself, which is over. It holds up nothing: where it fails it is done with the next try,
// or once the standby is over here (clears).
func (e *Standbys) parts(ctx context.Context, t *under, row store.Stand) (over *said, err error) {
	if over, err := e.hears(ctx, row, dismiss); err != nil || over != nil {
		return over, err
	}
	e.mu.Lock()
	why := t.left
	e.mu.Unlock()
	return nil, e.tells(ctx, t, refused, said{Why: cmp.Or(why, before)})
}

// opens opens a home that this node takes over in the place of that version of its
// claim, or that is this node's by its claim where there is none, and has it be a
// home as any once it is open.
func (e *Standbys) opens(ctx context.Context, t *under, row store.Stand, version string) error {
	if err := e.Homes.Claim(ctx, row.Home, version); err != nil {
		return err
	}
	// It is this node's by its claim, and nothing of it is placed anywhere before this. It was
	// taken over after the opening that the row has (needs), which changes no more by then.
	err := e.Book.Takes(ctx, row.Home, row.Primary, row.Covers, false)
	if row.Restored != 0 && errors.Is(err, replica.ErrPutBack) {
		// It was this node's own word already, as it took the home over before.
		err = e.Book.Adds(ctx, row.Home)
	}
	if err != nil {
		return fmt.Errorf("the home is open here, and where it keeps something on other nodes is not known yet: %w", err)
	}
	if err := e.Homes.Settle(row.Home); err != nil {
		return err
	}
	row.State, row.Pinned, row.Restored = store.StandbyTaken, "", 0
	if err := e.ends(t, row, "this node took the home over"); err != nil {
		return err
	}
	if _, err := e.clear(ctx, row); err != nil {
		e.Log.Warn("what two nodes said of a home is taken away later", "standby", row.ID, "why", err)
	}
	return nil
}

// needs is all that has to be so for this node to take the home over, each of which
// fails where it is not. It is the version of the claim that it is so of, and the row
// by then. It is the one place that decides it, whoever asks, and it asks of each
// thing as it is now: what was known a moment ago is nothing to go by where the
// storage has not answered since.
func (e *Standbys) needs(ctx context.Context, t *under, row store.Stand) (_ store.Stand, version string, err error) {
	no := func(why error) (store.Stand, string, error) { return row, "", why }
	claim, version, err := e.looksAt(ctx, t, row.Home)
	if err != nil {
		return no(fmt.Errorf("whose the home is by now is not known: %w", err))
	}
	if err := e.named(row, claim); err != nil {
		return no(err)
	}
	if claim.Base == nil {
		return no(errors.New("no whole copy of the home is in the object storage yet, and no other node can have it"))
	}
	e.mu.Lock()
	stood := t.watch.Stood()
	e.mu.Unlock()
	if left := e.Silent - stood; left > 0 {
		return no(fmt.Errorf("the node %s may be at work on the home still: its claim has stood unchanged for %s since this node began to watch, and has to for %s. Ask again in %s", row.Primary, stood.Truncate(time.Second), e.Silent, (left + time.Second - 1).Truncate(time.Second)))
	}
	if row.Holds.Revision == "" {
		return no(errors.New("this node has nothing yet of what the home's teller keeps, without which nobody opens the home's vault"))
	}
	now, err := e.hears(ctx, row, current)
	if err != nil {
		return no(fmt.Errorf("what the home's teller kept last is not known: %w", err))
	}
	if now == nil {
		return no(errors.New("what the home's own node said last of what its teller keeps is not in the object storage any more"))
	}
	next, is := heeds(row, now)
	if !is {
		return no(errors.New("what the object storage has of what the home's teller keeps is older than what this node knows: it was put back"))
	}
	if err := e.is(t, next); err != nil {
		return no(err)
	}
	row = next
	switch {
	case !row.Current():
		return no(fmt.Errorf("the home's teller kept something else since what this node has of it, which is of opening %d: that has not come here", row.Holds.Generation))
	case row.Covers < claim.Generation:
		return no(fmt.Errorf("the home was opened by %d since, and this node has what its teller kept after opening %d: whether that is another by now is not known", claim.Generation, row.Covers))
	case row.Covers > claim.Generation:
		return no(fmt.Errorf("the home was opened by %d, and its claim is of opening %d: %w", row.Covers, claim.Generation, replica.ErrPutBack))
	}
	if has, err := e.Homes.Holds(ctx, row.Home); err != nil {
		return no(fmt.Errorf("what the teller here has of the home is not known: %w", err))
	} else if has != row.Holds {
		return no(errors.New("the teller here has something else of the home than what came: its files were changed on this machine"))
	}
	// Last, and at once before the home is opened: what its own node's witness knew is
	// this one's from here on, which the home is asked to come up to before it writes
	// anything.
	if row, err = e.heedsWitness(ctx, t, row); err != nil {
		return no(fmt.Errorf("how far the home had come is not known: %w", err))
	}
	known, err := e.Witness.Kept(row.Home)
	switch {
	case err != nil:
		return no(fmt.Errorf("how far the home had come is not known: %w", err))
	case known.Generation > claim.Generation:
		return no(fmt.Errorf("the home was open by %d, and its claim is of opening %d: %w", known.Generation, claim.Generation, replica.ErrPutBack))
	case known.Generation < row.Holds.Generation:
		// Its teller served that opening, so what was said of the home since is not here:
		// it was kept back, or its node was lost before it said so. What was taken away
		// since is not known then. A setup link has the claim alone be of a later one.
		return no(fmt.Errorf("the home was open by %d, as what its teller keeps shows, and what its own node said last of how far it has come is of opening %d: what was taken away in it since is not known", row.Holds.Generation, known.Generation))
	}
	return row, version, nil
}
