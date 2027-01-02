// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package transfer has a home go from one node of a hosting group to another.
// The two nodes speak by the object storage they share, each message signed by
// the node it is from, and neither ever connects to the other. Which of them may
// open the home is said at every moment by the home's claim and by nothing here:
//
//	preparing   the node it leaves     nothing has moved
//	draining    neither                it is closed, and all of it is in the storage
//	shipped     neither                its teller's files are sealed and sent as well
//	handed_off  the node it comes to   the claim names that one: there is no way back
//	claimed     the node it comes to   it has claimed the home
//	routed      the node it comes to   it is open there; what was here is deleted
//
// Each node has a row of the transfer, which is on its disk before anything is
// done that comes of it. A step may be done again, and is after a restart: a
// transfer goes on from where it was, whenever either node ended.
package transfer

import (
	"cmp"
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/places"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// listensEach is how often a node looks for a home that is to come to it, and
	// looksEach how often at a transfer that is under way.
	listensEach = 5 * time.Second
	looksEach   = time.Second
	// longest is how long after a step failed it is tried again at the most: twice
	// as long each time.
	longest = time.Minute
	// keepsWithin is how long an operator waits for the storage to say whose the
	// home is that is not to go after all.
	keepsWithin = 15 * time.Second
	// answersWithin is how long they wait for another node to say that it has a home: three times
	// as long as a node takes to look.
	answersWithin = 3 * listensEach
)

// Homes are the homes of this node, each step of which internal/homes has.
type Homes interface {
	Leaves(ctx context.Context, id string, without bool) (homes.Leaving, error)
	HandOver(ctx context.Context, id string, without bool, written func() error) error
	Expect(ctx context.Context, is homes.Leaving, as store.State, written func(home store.Home, kept bool) error) error
	Prepare(ctx context.Context, id, transfer string, anew *homes.Had) (homes.Recipient, error)
	Export(ctx context.Context, id, transfer string, to homes.Recipient) (homes.Sealed, error)
	Import(ctx context.Context, id, transfer string, bundle []byte) (int64, error)
	Reclaim(ctx context.Context, id string, as homes.Stays, written func(from, to store.State) error) error
	// Gone has a home be on its way that may be another node's by now, whatever it was here,
	// and Rests has something be done while nobody opens it.
	Gone(ctx context.Context, id string, written func(from store.State) error) error
	Rests(ctx context.Context, id string, do func(context.Context) error) error
	Arrive(ctx context.Context, id string) error
	// Renews has nothing be left of the files of a home that comes back, whose restore was
	// declared here. Keys fails unless its teller has here what opens it.
	Renews(ctx context.Context, id string) error
	Keys(ctx context.Context, id string) error
	// Spent is whether what was sealed for the home to a key of this node is of no use any more.
	Spent(ctx context.Context, id string, had homes.Had) (bool, error)
	// Withdraw is of a home that does not come here after all, and Depart of one that has
	// gone from here, with what its programs kept where disks says so.
	// Either is *homes.Unanswered where no other node has just said that it has the home (Has).
	Withdraw(ctx context.Context, id string, had homes.Had) error
	Depart(ctx context.Context, id string, disks bool, had homes.Had) error
}

// Rows are the transfers as they are written down, and the nodes that are
// trusted: hostd.db.
type Rows interface {
	Transfers() ([]store.Transfer, error)
	Homes() ([]store.Home, error)
	Standbys() ([]store.Stand, error)
	// Send and Expect are of a node that is trusted by the key as they are written.
	Send(t store.Transfer, to ed25519.PublicKey) error
	Expect(home store.Home, kept bool, shown [][]byte, t store.Transfer, from ed25519.PublicKey) error
	// Alone fails while this node stands by for the home, or is not done with that yet.
	Alone(home string) error
	// AddTransfer is of one that is over before anything was made by it.
	AddTransfer(store.Transfer) error
	MoveTransfer(store.Transfer) error
	Shift(t store.Transfer, from, to store.State) error
	// Succeed has another be in the place of one that says what was so before hostd.db was put
	// back, and Resume one that is not there any more since.
	Succeed(over, next store.Transfer, from, to store.State) error
	Resume(t store.Transfer, from, to store.State) error
	Trusted(node string) (ed25519.PublicKey, error)
	// Follows says whose a home is by now that has gone from here, of one that was known
	// here by another node's word before it came, or, with kept, that may keep something here.
	Follows(home, node, to string, last int64, kept bool) error
	// Misses is whether hostd.db was put back, and nobody has looked yet for the homes that are
	// here and are another node's by their claims, or the other way round. Missed is that it
	// was done.
	Misses() (bool, error)
	Missed() error
}

// Book is where the homes keep something on other nodes, and whose each is by the word of
// those that had it: internal/places.
type Book interface {
	// Takes has it be known here of a home that came, and Regains of one that this node has
	// again in the place of another. Passes signs one over that went, and Stays has that be
	// undone of one that did not.
	Takes(ctx context.Context, home, from string, opening int64, handed bool) error
	Regains(ctx context.Context, home string) error
	Passes(ctx context.Context, home, to string, opening int64) error
	Stays(ctx context.Context, home string) error
	// Came is by which move a home came to this node, and Had are the nodes that had it before this
	// one, each by this one's own word.
	Came(ctx context.Context, home string) (from string, opening int64, err error)
	Had(ctx context.Context, home string) ([]string, error)
	// Signed is what this node signed as it handed a home over last, or nothing.
	Signed(ctx context.Context, home string) (identity.Handover, error)
	Handovers(ctx context.Context, home string) ([][]byte, error)
}

// Witness is this node's rollback witness: how far each home has come, and that
// one has come so far.
type Witness interface {
	Kept(home string) (store.Mark, error)
	Keep(home string, told store.Mark) (store.Mark, error)
}

// Config is what a node's transfers are of.
type Config struct {
	Key     *identity.Key
	Homes   Homes
	Rows    Rows
	Book    Book
	Witness Witness
	Group   *replica.Group
	Log     *slog.Logger
	// Listens and Looks are how often it looks for a new transfer and at one that
	// is under way, Silent how long a claim has to stand before a home is taken by it, and
	// Now what the time is, or nothing for the usual.
	Listens, Looks, Silent time.Duration
	// Answers is how long another node's word is waited for that it has a home.
	Answers time.Duration
	Now     func() time.Time
}

// Transfers are those of one node: of the homes that leave it and of those that
// come to it.
type Transfers struct {
	Config
	self string
	box  *letters.Box

	ctx  context.Context
	end  context.CancelFunc
	work sync.WaitGroup
	// rests is of a node on which nothing goes on by itself.
	rests bool

	mu sync.Mutex
	// under are those that are not over, by their ids, and lately why those that
	// were given up since this process began were.
	under  map[string]*under
	lately map[string]string
	// kept is why what was said of one that is over stays, by its id.
	kept map[string]string
	// wondered is what this node asks of a home that no transfer of its asks (Has), by its id.
	wondered map[string]*question

	// looked are the homes that misses has done with, and paged whether it has all that are
	// not here. Both are listens' alone.
	looked map[string]bool
	paged  bool
}

// under is a transfer that is under way.
type under struct {
	// at has room for one at a time: whoever does a step of it.
	at chan struct{}
	// stirred has it be looked at at once.
	stirred chan struct{}

	// These are the Transfers' mu's: the transfer as its row has it, why its last
	// step failed, and what ends the step that is being done.
	// waits is what it waits for where nothing failed, and next that of the step that is
	// being done. watch is since when the home's claim stands, and asked what this process
	// asked of the node that has it.
	store.Transfer
	why, waits, next string
	watch            replica.Watch
	asked            question
	ends             context.CancelFunc

	// These are whoever's who is at it. told is whether the other node was told
	// what it is to be in this state, by this process, fenced whether it can offer the home by no
	// earlier key any more (fences), and keys whether what opens the home is here, once this process
	// has looked.
	told   bool
	fenced bool
	keys   *keyed
}

// Start has every transfer that is not over go on, and those that come to this
// node begin, until Stop.
func Start(config Config) (*Transfers, error) {
	e := still(config)
	rows, err := e.Rows.Transfers()
	if err != nil {
		return nil, err
	}
	for _, row := range rows {
		switch {
		case row.State.Finished():
		case e.own(row):
			e.goes(row)
		default:
			e.Log.Error("a transfer is of two other nodes, and stays as it is: hostd.db is another node's", "transfer", row.ID, "home", row.Home, "from", row.From, "to", row.To, "state", row.State)
		}
	}
	e.work.Go(e.listens)
	return e, nil
}

// still is a node of which no transfer goes on yet.
func still(config Config) *Transfers {
	e := &Transfers{Config: config, self: config.Key.ID(), under: map[string]*under{}, lately: map[string]string{}, kept: map[string]string{}, wondered: map[string]*question{}, looked: map[string]bool{}}
	e.box = &letters.Box{Key: e.Key, Trusted: e.Rows.Trusted, Kept: e.Group.Letters(replica.Transfers), Of: "transfer", Sealed: bundle, Log: e.Log}
	if e.Listens == 0 {
		e.Listens = listensEach
	}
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

// own is whether this node is one of the transfer's two. hostd.db may be a copy of
// another node's, whose key is not in it: what that node has to say is not this
// one's to say, and nothing is done of such a transfer or taken away.
func (e *Transfers) own(row store.Transfer) bool { return row.From == e.self || row.To == e.self }

// Stop has nothing be done any more, and answers once nothing is. Each transfer
// is where its row has it.
func (e *Transfers) Stop() {
	e.mu.Lock()
	e.end()
	e.mu.Unlock()
	e.work.Wait()
}

// goes has the transfer go on until it is over, or the node stops. On a node that
// has begun to stop it goes on once the next one starts.
func (e *Transfers) goes(row store.Transfer) {
	t := &under{Transfer: row, at: make(chan struct{}, 1), stirred: make(chan struct{}, 1)}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.rests || e.ctx.Err() != nil {
		return
	}
	e.under[row.ID] = t
	e.work.Go(func() { e.drives(t) })
}

func (e *Transfers) drives(t *under) {
	failed := e.Looks
	for {
		before := e.row(t)
		err := e.once(t)
		now := e.row(t)
		if now.State.Finished() || e.ctx.Err() != nil {
			return
		}
		wait := e.Looks
		switch {
		case err != nil:
			wait, failed = failed, min(2*failed, longest)
		case now != before:
			wait, failed = 0, e.Looks
		default:
			failed = e.Looks
		}
		select {
		case <-t.stirred:
		case <-time.After(wait):
		case <-e.ctx.Done():
			return
		}
	}
}

// takes has nobody else at the transfer until done is called.
func (e *Transfers) takes(ctx context.Context, t *under) (done func(), err error) {
	select {
	case t.at <- struct{}{}:
		return func() { <-t.at }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// once does the next step of the transfer, if there is one yet, and writes down
// why it failed where that is another reason than the last.
func (e *Transfers) once(t *under) error {
	done, err := e.takes(e.ctx, t)
	if err != nil {
		return err
	}
	defer done()
	ctx, ends := context.WithCancel(e.ctx)
	defer ends()
	e.mu.Lock()
	t.ends = ends
	row := t.Transfer
	e.mu.Unlock()
	if row.State.Finished() {
		return nil // Somebody abandoned it meanwhile.
	}
	switch {
	case row.Restored == store.Before:
		_, err = e.settles(ctx, t, row, false)
	case row.From == e.self:
		err = e.sends(ctx, t, row)
	default:
		err = e.takesIn(ctx, t, row)
	}
	if ctx.Err() != nil {
		return ctx.Err() // It was ended, and says nothing of the transfer.
	}
	why := ""
	if err != nil {
		why = letters.Printed(err.Error())
	}
	e.mu.Lock()
	news := why != "" && why != t.why
	t.why, t.waits, t.next = why, t.next, ""
	e.mu.Unlock()
	if news {
		e.Log.Warn("a transfer waits", "transfer", row.ID, "home", row.Home, "state", row.State, "why", why)
	}
	return err
}

func (e *Transfers) row(t *under) store.Transfer {
	e.mu.Lock()
	defer e.mu.Unlock()
	return t.Transfer
}

// is has the transfer be as next, once written has that on the disk.
func (e *Transfers) is(t *under, next store.Transfer, written func(store.Transfer) error) error {
	if err := written(next); err != nil {
		return fmt.Errorf("that the transfer is %s was not written: %w", next.State, err)
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if t.State != next.State {
		t.told = false
		e.Log.Info("transfer", "transfer", next.ID, "home", next.Home, "from", next.From, "to", next.To, "state", next.State)
	}
	t.Transfer, t.why = next, ""
	if next.State.Finished() {
		delete(e.under, next.ID)
	}
	return nil
}

// tells has the other node be told what it is to be told in this state: once in
// each process, since the storage keeps it.
func (e *Transfers) tells(ctx context.Context, t *under, kind string, body said) error {
	if t.told {
		return nil
	}
	if err := e.says(ctx, t, kind, body); err != nil {
		return err
	}
	t.told = true
	return nil
}

// errOther is of a key that is not the one that is written down of a transfer.
var errOther = errors.New("the other node names another key than it did before, as one that was put back since does: `cyfr-hostd transfer abandon` has the home stay, and it may be sent anew")

// errTwo is of a home that the node it leaves says two things of.
var errTwo = errors.New("the other node says two things of how far the home had come")

// errRefused is of a home that the node it is to go to does not take.
var errRefused = errors.New("the other node does not take the home")

// sends is the next step of a transfer on the node that the home leaves.
func (e *Transfers) sends(ctx context.Context, t *under, row store.Transfer) error {
	next := row
	if handed(row.State) {
		if row.Restored != 0 {
			return e.known(ctx, t, row)
		}
		here, err := e.here(row.Home)
		if err != nil {
			return err
		}
		if here != "" && here != store.Moving {
			return e.opened(ctx, t, row) // It is open here again, and that was not written down.
		}
		// The other may say so once the home was handed over too, and once it had the home: it
		// was put back since, and has nothing of it.
		if no, err := e.hears(ctx, row, refused); err != nil {
			return err
		} else if no != nil && here != "" {
			return e.declined(ctx, t, row, letters.Printed(no.Why))
		}
	}
	switch row.State {
	case store.TransferPreparing:
		if !t.told {
			is, err := e.Homes.Leaves(ctx, row.Home, true)
			if err != nil {
				return err
			}
			if err := e.tells(ctx, t, prepare, said{Bytes: is.Bytes}); err != nil {
				return err
			}
		}
		if no, err := e.hears(ctx, row, refused); err != nil {
			return err
		} else if no != nil {
			return e.gives(ctx, t, "the other node does not take the home: "+letters.Printed(no.Why), true)
		}
		key, err := e.hears(ctx, row, importKey)
		if err != nil {
			return err
		}
		if key == nil {
			e.waits(t, "it waits for the node %s to make room for the home. The home is open here meanwhile, and `cyfr-hostd transfer abandon %s` has it stay", row.To, row.ID)
			return nil
		}
		if next.KID = key.Key.KID; row.KID == "" {
			if err := e.is(t, next, e.Rows.MoveTransfer); err != nil {
				return err
			}
		} else if row.KID != next.KID {
			return errOther
		}
		next.State = store.TransferDraining
		err = e.Homes.HandOver(ctx, row.Home, row.Without, func() error {
			return e.is(t, next, func(next store.Transfer) error { return e.Rows.Shift(next, store.Closed, store.Moving) })
		})
		if errors.Is(err, homes.ErrPrograms) {
			// Nobody was asked whether what came since may be left behind.
			return e.gives(ctx, t, err.Error(), false)
		}
		return err
	case store.TransferDraining:
		if no, err := e.hears(ctx, row, refused); err != nil {
			return err
		} else if no != nil {
			return e.declined(ctx, t, row, letters.Printed(no.Why))
		}
		key, err := e.hears(ctx, row, importKey)
		if err != nil {
			return err
		}
		if key == nil {
			return errors.New("the key that the other node made is not there any more")
		}
		if key.Key.KID != row.KID {
			return errOther
		}
		sealed, err := e.Homes.Export(ctx, row.Home, row.ID, *key.Key)
		if err != nil {
			return err
		}
		held, err := e.Witness.Kept(row.Home)
		if err != nil {
			return err
		}
		if sealed.Generation < held.Generation {
			// The other node would find that out once there is no way back.
			return fmt.Errorf("what the home's teller keeps is of opening %d, and the home was open by %d since: it was put back", sealed.Generation, held.Generation)
		}
		next.Predecessor = sealed.Generation
		if err := e.says(ctx, t, bundle, said{KID: row.KID, Bundle: sealed.Bundle, Generation: next.Predecessor, AuthorityRev: &held.AuthorityRev}); err != nil {
			return err
		}
		next.State = store.TransferShipped
		return e.is(t, next, e.Rows.MoveTransfer)
	case store.TransferShipped:
		// The last that this node does with the home, unless the other one does not take it.
		var no *said
		err := e.Group.Offer(ctx, row.Home, row.To, row.Predecessor, func(ctx context.Context) (err error) {
			if no, err = e.hears(ctx, row, refused); err != nil {
				return err
			} else if no != nil {
				return errRefused
			}
			// It was put back, and made another, where that is not the key that it has now.
			if key, err := e.hears(ctx, row, importKey); err != nil {
				return err
			} else if key == nil || key.Key.KID != row.KID {
				return errOther
			}
			return nil
		})
		if errors.Is(err, errRefused) {
			return e.declined(ctx, t, row, letters.Printed(no.Why))
		}
		if err != nil {
			return err
		}
		next.State = store.TransferHandedOff
		return e.is(t, next, e.Rows.MoveTransfer)
	case store.TransferHandedOff:
		if err := e.hands(ctx, t, row); err != nil {
			return err
		}
		is, err := e.hears(ctx, row, claimed)
		if err != nil {
			return err
		}
		if is == nil {
			// One that is done with it says that alone.
			if is, err = e.hears(ctx, row, routed); err != nil {
				return err
			}
		}
		if is == nil {
			e.waits(t, "the home was handed over to the node %s, and is not open there yet. %s", row.To, e.gone(row, row.To, store.Moving, keyed{}))
			return nil
		}
		if is.Generation <= row.Predecessor {
			return fmt.Errorf("the other node says that it has the home by opening %d, and the last one here was %d", is.Generation, row.Predecessor)
		}
		next.State, next.Claimed = store.TransferClaimed, is.Generation
		return e.is(t, next, e.Rows.MoveTransfer)
	case store.TransferClaimed:
		if is, err := e.hears(ctx, row, routed); err != nil {
			return err
		} else if is == nil {
			e.waits(t, "the node %s has the home, and it is not open there yet. %s", row.To, e.gone(row, row.To, store.Moving, keyed{}))
			return nil
		}
		next.State = store.TransferRouted
		return e.is(t, next, e.Rows.MoveTransfer)
	case store.TransferRouted:
		return e.lets(ctx, t, row)
	}
	return nil
}

// hands signs a home over that was offered to the other node, and tells it so, with what was sent.
func (e *Transfers) hands(ctx context.Context, t *under, row store.Transfer) error {
	if t.told {
		return nil
	}
	if _, err := e.Rows.Trusted(row.To); err != nil {
		return err
	}
	// Whoever keeps something of the home takes the other node's word for it by this,
	// and that one asks for the home by nothing that comes before it.
	if err := e.Book.Passes(ctx, row.Home, row.To, row.Predecessor); err != nil {
		return fmt.Errorf("the home is not signed over: %w", err)
	}
	// How far the home had come is said as it was sent, which this node may have less of by
	// now where hostd.db was put back.
	sent := new(said)
	if to, err := e.box.Said(ctx, row.ID, bundle, sent); err != nil {
		return err
	} else if to != row.To || sent.KID != row.KID || sent.Generation != row.Predecessor {
		return errors.New("the home was handed over, and what its teller keeps is not there as it was sent")
	}
	return e.tells(ctx, t, handedOff, said{KID: row.KID, Generation: row.Predecessor, AuthorityRev: sent.AuthorityRev})
}

// declined has the home stay, which the other node says that it does not take, also after it was
// handed over. One that is that node's by its claim stays by this one's operator's word alone
// (regains).
func (e *Transfers) declined(ctx context.Context, t *under, row store.Transfer, why string) error {
	if err := e.back(ctx, row, row.To); errors.Is(err, replica.ErrElsewhere) && handed(row.State) {
		return e.lacking(row, row.To, why, store.Moving, keyed{})
	} else if err != nil {
		return err
	}
	e.since(row, "the other node does not take the home: "+why)
	return e.stays(ctx, t, row, homes.Closed)
}

// back has the home be this node's alone by its claim, which it offered to the node to, or to
// whomever where that is empty: and by what this node signed.
func (e *Transfers) back(ctx context.Context, row store.Transfer, to string) error {
	if err := e.Group.Back(ctx, row.Home, to); err != nil {
		return err
	}
	return e.Book.Stays(ctx, row.Home)
}

// since has it be known why a transfer is given up that is about to be.
func (e *Transfers) since(row store.Transfer, why string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.lately[row.ID] = why
}

// gives has nothing come of a transfer that is preparing: the home is this
// node's as it was. heard is whether the other node knows.
func (e *Transfers) gives(ctx context.Context, t *under, why string, heard bool) error {
	next := e.row(t)
	next.State = store.TransferAbandoned
	// Whoever reads that it is over reads why: this is there first, and is of no
	// transfer that is not.
	e.since(next, why)
	if err := e.is(t, next, e.Rows.MoveTransfer); err != nil {
		e.mu.Lock()
		delete(e.lately, next.ID)
		e.mu.Unlock()
		return err
	}
	e.Log.Warn("a home does not go to another node", "transfer", next.ID, "home", next.Home, "why", why)
	if heard {
		if gone, err := e.clear(ctx, next); err != nil || gone {
			return err
		}
	}
	return e.says(ctx, t, abandon, e.has(ctx, next))
}

// takesIn is the next step of a transfer on the node that the home comes to.
func (e *Transfers) takesIn(ctx context.Context, t *under, row store.Transfer) error {
	next := row
	if row.Restored == 0 && (row.State == store.TransferPreparing || row.State == store.TransferHandedOff) {
		if left, err := e.isLeft(row.Home); err != nil {
			return err
		} else if left {
			// It was not to come any more, and not all that was here of it could go then. Nothing that the
			// other node says is waited for: that may be gone by now.
			e.mu.Lock()
			why := cmp.Or(e.lately[row.ID], "it was not to come any more before this node was started last")
			e.mu.Unlock()
			return e.stops(ctx, t, row, true, why)
		}
	}
	switch row.State {
	case store.TransferPreparing:
		if t.told {
			if err := e.fences(ctx, t, row); err != nil || !t.fenced {
				return err
			}
		}
		if handed, err := e.hears(ctx, row, handedOff); err != nil {
			return err
		} else if handed != nil {
			return e.unless(ctx, t, row, e.imports(ctx, t, row, handed))
		}
		if over, err := e.hears(ctx, row, abandon); err != nil {
			return err
		} else if over != nil {
			return e.leaves(ctx, t, row, over)
		}
		e.waits(t, "it waits for the node %s to hand the home over. `cyfr-hostd transfer abandon %s` has it not come here", row.From, row.ID)
		if t.told {
			return nil
		}
		var anew *homes.Had
		if row.KID == "" {
			had, err := e.had(ctx, row)
			if err != nil {
				return err
			}
			anew = &had
		}
		key, err := e.Homes.Prepare(ctx, row.Home, row.ID, anew)
		if err != nil {
			return err
		}
		if next.KID = key.KID; row.KID == "" {
			// It is this one from here on, and no other is made in its place.
			if err := e.is(t, next, e.Rows.MoveTransfer); err != nil {
				return err
			}
		} else if row.KID != next.KID {
			return errors.New("the teller of the home made another key than it did before")
		}
		if err := e.tells(ctx, t, importKey, said{Key: &key}); err != nil {
			return err
		}
		return e.fences(ctx, t, next)
	case store.TransferHandedOff:
		claim, err := e.claim(ctx, row, row.Predecessor)
		if err != nil {
			return e.unless(ctx, t, row, err)
		}
		if claim.Owner != e.self {
			// It claims the home before it opens.
			return e.Homes.Arrive(ctx, row.Home)
		}
		next.State, next.Claimed = store.TransferClaimed, claim.Generation
		return e.is(t, next, e.Rows.MoveTransfer)
	case store.TransferClaimed:
		if err := e.tells(ctx, t, claimed, said{Generation: row.Claimed}); err != nil {
			return err
		}
		if err := e.Homes.Arrive(ctx, row.Home); err != nil {
			return err
		}
		next.State = store.TransferRouted
		return e.is(t, next, e.Rows.MoveTransfer)
	case store.TransferRouted:
		// The storage keeps it for the other node, however long that is away: there
		// is nothing here that waits for it.
		if err := e.tells(ctx, t, routed, said{Generation: row.Claimed}); err != nil {
			return err
		}
		next.State = store.TransferDone
		return e.is(t, next, e.Rows.MoveTransfer)
	}
	return nil
}

// otherKey is why a home does not come that was sent to a key of this node's which is lost.
const otherKey = "that node was put back since it made the key to what it was sent"

// fences has the home not be handed over by what the other node sealed to an earlier key of this
// one, which was put back since and has another. That node hears of the other before it offers the
// home, but may have heard the earlier one at this moment, with the offer on its way. So the home's
// claim is moved once the other key is told, by which no offer from before is done any more. One that
// was done by then is given back: nothing here opens what was sent. What is not sent by now is
// offered only after the other key was heard.
func (e *Transfers) fences(ctx context.Context, t *under, row store.Transfer) error {
	if t.fenced {
		return nil
	}
	sent, err := e.hears(ctx, row, bundle)
	if err != nil {
		return err
	}
	if sent != nil && sent.KID != row.KID {
		err := e.Group.Decline(ctx, row.Home, row.From, false)
		if errors.Is(err, replica.ErrComes) {
			return e.stops(ctx, t, row, true, otherKey)
		}
		if err != nil {
			return err
		}
	}
	t.fenced = true
	return nil
}

// unless is err, unless the other node has had the home stay since it handed that over: this one said
// that it does not take it, and was ended as it did, or could not take away what it had of it yet.
func (e *Transfers) unless(ctx context.Context, t *under, row store.Transfer, err error) error {
	if err == nil {
		return nil
	}
	over, failed := e.hears(ctx, row, abandon)
	if failed != nil || over == nil {
		return errors.Join(err, failed)
	}
	return e.leaves(ctx, t, row, over)
}

// claim is the claim of a home that was handed to this node, and that is this
// node's or is to be. least is the last opening of the home on the other node: a
// claim from before is replica.ErrPutBack, though the home was this node's by it.
func (e *Transfers) claim(ctx context.Context, row store.Transfer, least int64) (*replica.Claim, error) {
	claim, _, err := e.Group.Claim(ctx, row.Home)
	if err != nil {
		return nil, err
	}
	if claim == nil || claim.Retired || claim.Owner != e.self && (claim.Owner != row.From || claim.OfferedTo != e.self) {
		return nil, errors.New("the claim of the home does not hand it to this node")
	}
	if claim.Generation < least || claim.Owner == e.self && claim.Generation == least {
		return nil, replica.ErrPutBack
	}
	return claim, nil
}

// shows is whether the home is offered, or came to this node, after the very opening that something was
// sent of, without a word of the other node's that it was that: the claim offers it by that opening, or
// is this node's, which says beside it by which move the home came. No two moves are of one opening.
func (e *Transfers) shows(ctx context.Context, claim *replica.Claim, row store.Transfer, opening int64) (bool, error) {
	if claim.Owner == row.From {
		return claim.Generation == opening, nil
	}
	from, after, err := e.Book.Came(ctx, row.Home)
	return claim.OfferedTo == "" && from == row.From && after == opening, err
}

// imports has the teller of the home have what came sealed, once the home's
// claim says too that it was handed over, and this node's witness how far the home
// had come by the other's. Both are here before the home may be opened: one that
// comes with older files than the other node had is not.
//
// handed is what the other node said as it handed the home over. It is nil where that one gave up
// before it said so (leaves): what it sent says the same.
func (e *Transfers) imports(ctx context.Context, t *under, row store.Transfer, handed *said) error {
	sealed, err := e.hears(ctx, row, bundle)
	if err != nil {
		return err
	}
	if sealed == nil {
		return errors.New("the home was handed over, and what its teller keeps is not there")
	}
	said := handed != nil
	if !said {
		handed = sealed
	}
	if sealed.KID != row.KID || handed.KID != row.KID {
		// It was handed over before this node had told its other key, or as it was ended (fences).
		return e.stops(ctx, t, row, true, otherKey)
	}
	if sealed.mark() != handed.mark() {
		return errTwo
	}
	claim, err := e.claim(ctx, row, handed.Generation)
	if err != nil {
		return err
	}
	is := said
	if !said {
		if is, err = e.shows(ctx, claim, row, sealed.Generation); err != nil {
			return err
		}
	}
	if !is && claim.Owner == e.self {
		// It is not to be had by this, and nothing else of it is to come.
		e.since(row, "hostd.db was put back since, and the home is this node's by its claim, which came by another move than what was sent here. A later backup of this node may have what opens it")
		if err := e.lacks(ctx, row.Home, row.From); err != nil {
			return err
		}
		next := row
		next.State = store.TransferDone
		return e.barred(ctx, t, next)
	}
	if !is {
		return fmt.Errorf("the other node says that the home does not come, and the home's claim, by opening %d, that it does. What was sent is of opening %d, and is not what the claim offers: it is of an earlier transfer", claim.Generation, sealed.Generation)
	}
	if err := e.takesKeys(ctx, row, sealed); err != nil {
		return err
	}
	// What the home keeps at other nodes is this one's to have deleted from here on.
	if err := e.Book.Takes(ctx, row.Home, row.From, handed.Generation, said); err != nil {
		return err
	}
	next := row
	next.State, next.Predecessor = store.TransferHandedOff, handed.Generation
	return e.is(t, next, e.Rows.MoveTransfer)
}

// takesKeys has the teller here have what came sealed, and this node's witness before that how far the home
// had come by then: hostd.db knows it wherever the teller has the one, also in a backup of that moment.
func (e *Transfers) takesKeys(ctx context.Context, row store.Transfer, sealed *said) error {
	if _, err := e.Witness.Keep(row.Home, sealed.mark()); err != nil {
		return fmt.Errorf("how far the home had come is not written down here: %w", err)
	}
	generation, err := e.Homes.Import(ctx, row.Home, row.ID, sealed.Bundle)
	if err != nil {
		return err
	}
	if generation < sealed.Generation {
		return fmt.Errorf("the teller's files are of opening %d, and the last one of the other node was %d", generation, sealed.Generation)
	}
	return nil
}

// leaves takes away what was made here of a home that does not come after all, as the other
// node says, which has seen to it that none of its offers can be done any more. Nothing is
// where the home's claim says that it was handed over: the teller's key is here alone then. Where
// that one has nothing of the home any more, as one that was put back, its operator had it be done
// with the home without that: the home comes by what was sent.
func (e *Transfers) leaves(ctx context.Context, t *under, row store.Transfer, over *said) error {
	claim, _, err := e.Group.Claim(ctx, row.Home)
	if err != nil {
		return err
	}
	if claim != nil && (claim.Owner == e.self || claim.OfferedTo == e.self) {
		sealed, err := e.hears(ctx, row, bundle)
		if err != nil {
			return err
		}
		if row.State == store.TransferPreparing && sealed != nil && sealed.KID == row.KID {
			return e.imports(ctx, t, row, nil)
		}
		return errors.New("the other node says that the home does not come, and the home's claim that it does")
	}
	if err := e.withdraws(ctx, t, row, over); err != nil {
		return err
	}
	_, err = e.clear(ctx, row)
	return err
}

// withdraws takes away what was made here of a home that does not come. over is what the other node
// said as it had the home stay, if that is known: it has the home by that, if it says by which
// opening, and else it is asked (Has).
func (e *Transfers) withdraws(ctx context.Context, t *under, row store.Transfer, over *said) error {
	had, err := e.had(ctx, row)
	if err != nil {
		return err
	}
	if over != nil && row.Restored == 0 {
		had.Said = over.Generation
	}
	if err := e.Homes.Withdraw(ctx, row.Home, had); err != nil {
		return err
	}
	if err := e.unasks(ctx, t); err != nil {
		return err
	}
	next := row
	next.State = store.TransferAbandoned
	return e.is(t, next, e.Rows.MoveTransfer)
}

// had is who has a home that was to come here, by which opening at the least, and whether anything was sent
// that the key opens which was made here: that is there for as long as nobody has the home stay, and opens by
// that key alone. It is of the opening that the other node signed as it sent it. What another key is named for
// is no reason to keep this one. Whoever is not heard here may have sealed it to this one, and a row that
// does not know which key was made here is no word that it was another.
func (e *Transfers) had(ctx context.Context, row store.Transfer) (homes.Had, error) {
	had := homes.Had{Node: row.From, Opening: max(row.Predecessor, 1)}
	sent, err := e.box.Kept.Read(ctx, row.ID, bundle)
	if err != nil {
		return had, err
	}
	if sent == nil {
		had.Unsent = true
		return had, nil
	}
	sealed, err := e.hears(ctx, row, bundle)
	if err != nil || sealed == nil {
		return had, err
	}
	if row.KID != "" && sealed.KID != row.KID {
		had.Unsent = true
		return had, nil
	}
	had.Opening = max(had.Opening, sealed.Generation)
	return had, nil
}

// stops has a home not come to this node, whatever the other one does. That one may be handing
// it over at this moment. So it is told no, and then the home's claim is moved, by which
// whatever it began before is not done any more: it asks what it was told before it begins
// again. Only once that is there is the key deleted that was made here, which is the only one
// to what was sent. back is whether a home that is offered here already is given back by that.
// What the other node was told stays, for that one to take away.
//
// One that has claimed the home by then has it, and is told nothing.
func (e *Transfers) stops(ctx context.Context, t *under, row store.Transfer, back bool, why string) error {
	if claim, _, err := e.Group.Claim(ctx, row.Home); err != nil {
		return err
	} else if claim != nil && claim.Owner == e.self && !claim.Retired {
		return replica.ErrHere
	}
	e.since(row, why)
	if err := e.says(ctx, t, refused, e.no(row.ID)); err != nil {
		return err
	}
	within, done := context.WithTimeout(ctx, keepsWithin)
	defer done()
	err := e.asks(within, func() error { return e.Group.Decline(within, row.Home, row.From, back) })
	if errors.Is(err, replica.ErrHere) || errors.Is(err, replica.ErrComes) {
		// It was claimed, or offered, as this was said.
		return errors.Join(err, e.box.Delete(ctx, row.ID, refused))
	}
	if err != nil {
		return err
	}
	return e.withdraws(ctx, t, row, nil)
}

// listens looks for homes that are to come to this node, now and then.
func (e *Transfers) listens() {
	last := ""
	for {
		why := ""
		if err := e.looks(); err != nil && e.ctx.Err() == nil {
			why = letters.Printed(err.Error())
		}
		if why != "" && why != last {
			e.Log.Warn("other nodes are not heard of", "why", why)
		}
		last = why
		select {
		case <-time.After(e.Listens):
		case <-e.ctx.Done():
			return
		}
	}
}

// looks looks at all that the nodes of the group say. What is of a transfer that
// is under way here is for whoever is at that.
func (e *Transfers) looks() error {
	there, err := e.box.List(e.ctx)
	if err != nil {
		return err
	}
	rows, err := e.Rows.Transfers()
	if err != nil {
		return err
	}
	known := map[string]store.Transfer{}
	for _, row := range rows {
		known[row.ID] = row
	}
	e.mu.Lock()
	maps.DeleteFunc(e.kept, func(id, _ string) bool { return there[id] == nil })
	e.mu.Unlock()
	var failed error
	ids := slices.Collect(maps.Keys(there))
	// What this node has said itself of a home comes before another's word that it lacks it: that
	// one may go on by what was sent.
	slices.SortFunc(ids, func(a, b string) int {
		last := func(id string) int {
			if slices.Contains(there[id], missing) {
				return 1
			}
			return 0
		}
		return cmp.Or(cmp.Compare(last(a), last(b)), cmp.Compare(a, b))
	})
	for _, id := range ids {
		said := there[id]
		row, is := known[id]
		switch {
		case !is:
			err = e.begins(id, said)
		case !e.own(row):
			err = nil
		case row.State.Finished():
			err = e.clears(row, said)
		default:
			err = nil
		}
		failed = errors.Join(failed, err)
	}
	return errors.Join(failed, e.misses(), e.settled())
}

// clears is of a transfer that is over here, and of which something is there still, or again:
// this node ended before it was taken away, or the other one has yet to hear that it is over,
// however long that is by now, as where it was put back. It is told so. No transfer begins by
// it.
func (e *Transfers) clears(row store.Transfer, there []string) error {
	has := func(kind string) bool { return slices.Contains(there, kind) }
	sent, over := row.From == e.self, row.State == store.TransferDone
	switch {
	case sent && over:
	case over:
		if has(refused) {
			return e.box.Delete(e.ctx, row.ID, refused) // It was put back once, and has the home again.
		}
		if has(handedOff) && !has(routed) && row.Claimed > 0 {
			return e.answers(row, routed, said{Generation: row.Claimed}, routed, handedOff)
		}
		return nil // The node the home left takes it away once it has heard.
	case sent && has(refused):
		// The other node said no itself, and has nothing more to hear. One that was sent what opens the home
		// has to hear who has that before its own key goes (had).
		if gone, err := e.clear(e.ctx, row); err != nil || gone {
			return err
		}
		return e.answers(row, abandon, e.has(e.ctx, row), abandon, prepare, importKey, bundle)
	case has(abandon):
		if sent {
			return nil // The other node does once it has heard.
		}
	case sent && (has(prepare) || has(importKey) || has(bundle)):
		return e.answers(row, abandon, e.has(e.ctx, row), abandon, prepare, importKey, bundle)
	case !sent && has(refused):
		return nil // That node does once it has heard why.
	case !sent && (has(prepare) || has(bundle) || has(handedOff)):
		// It was not told, or that did not arrive, or it asks late.
		return e.refuses(row)
	}
	_, err := e.clear(e.ctx, row)
	return err
}

// begins is of a transfer that this node knows nothing of: a home is to come to
// it, or to another node of the group.
func (e *Transfers) begins(id string, there []string) error {
	if e.box.Elsewhere(id) {
		return nil
	}
	if slices.Contains(there, prepare) && !slices.Contains(there, abandon) {
		own := new(said)
		if to, err := e.box.Said(e.ctx, id, prepare, own); err != nil || to != "" {
			return errors.Join(err, e.lost(id, to, own))
		}
	}
	if slices.Contains(there, abandon) {
		// Nothing was made here by it, and nothing will be: that it is over is written
		// down before it is taken away, since what asks for a place may come later.
		from, over, err := e.reads(e.ctx, id, abandon)
		if err != nil || over == nil {
			return err
		}
		row := store.Transfer{ID: id, Home: over.Home, Host: over.Host, From: from, To: e.self}
		if err := e.ended(row); err != nil {
			return err
		}
		_, err = e.clear(e.ctx, row)
		return err
	}
	if !slices.Contains(there, prepare) && !slices.Contains(there, confirm) {
		if err := e.late(id, there); err != nil {
			return err
		}
	}
	switch {
	case slices.Contains(there, missing):
		return e.isMissed(id)
	case slices.Contains(there, confirm):
		// Its own come first: what is read as another's is not looked at again, and one that this
		// node asked before may have to be taken away more than once.
		if own, err := e.asked(id); err != nil || own {
			return err
		}
		from, asked, err := e.reads(e.ctx, id, confirm)
		if err != nil || asked == nil {
			return err
		}
		return e.confirms(id, from, asked, there)
	case !slices.Contains(there, prepare) || slices.Contains(there, refused):
		return nil
	}
	from, asked, err := e.reads(e.ctx, id, prepare)
	if err != nil || asked == nil {
		return err
	}
	key, err := e.Rows.Trusted(from)
	if errors.Is(err, store.ErrUntrusted) {
		return nil // Not any more, since it was read: it is heard no more either.
	}
	if err != nil {
		return err
	}
	row := store.Transfer{ID: id, Home: asked.Home, Host: asked.Host, From: from, To: e.self, State: store.TransferPreparing, Started: time.Now().UnixMilli()}
	// The node that sends a home is the one that has it.
	claim, _, err := e.Group.Claim(e.ctx, row.Home)
	if err != nil {
		return err
	}
	switch {
	case claim == nil || claim.Owner != from || claim.Retired:
		return e.declines(row, errors.New("the home's claim does not name the node that sends it"))
	case claim.OfferedTo == e.self:
		return e.declines(row, fmt.Errorf("the home's claim offers it to the node %s already, and that node knows nothing of this transfer: it may have been put back since", e.self))
	case claim.OfferedTo != "":
		return e.declines(row, fmt.Errorf("the home's claim offers it to the node %s already", claim.OfferedTo))
	}
	// The home's own node may be done with a standby before this one is. That ends, and it is
	// asked again then.
	if err := e.Rows.Alone(row.Home); err != nil {
		return err
	}
	// What is kept here of the home may be by the word of one that had it before.
	shown, err := e.Book.Handovers(e.ctx, row.Home)
	if err != nil && !errors.Is(err, places.ErrNoPage) {
		return err
	}
	err = e.Homes.Expect(e.ctx, homes.Leaving{ID: row.Home, Host: row.Host, Bytes: asked.Bytes}, store.Moving, func(home store.Home, kept bool) error {
		return e.Rows.Expect(home, kept, shown, row, key)
	})
	if no := new(homes.Declined); errors.As(err, &no) {
		return e.declines(row, no)
	}
	if errors.Is(err, store.ErrUntrusted) {
		return nil
	}
	if err != nil {
		return err
	}
	e.Log.Info("a home is to come from another node", "transfer", id, "home", row.Home, "from", from)
	e.goes(row)
	return nil
}

// late takes away what another node answered this one, of something that is asked no more: it was
// on its way as the question was taken away.
func (e *Transfers) late(id string, there []string) error {
	for _, kind := range []string{refused, routed} {
		if !slices.Contains(there, kind) {
			continue
		}
		if _, is, err := e.reads(e.ctx, id, kind); err != nil || is == nil {
			return err
		}
		if err := e.box.Delete(e.ctx, id, kind); err != nil {
			return err
		}
	}
	return nil
}

// asked is whether the question is one of this node's own. One that it asked before it was started
// last is taken away: nothing that is said to that is an answer any more.
func (e *Transfers) asked(id string) (own bool, err error) {
	e.mu.Lock()
	for _, t := range e.under {
		own = own || t.asked.id == id
	}
	for _, q := range e.wondered {
		own = own || q.id == id
	}
	e.mu.Unlock()
	if own {
		return true, nil
	}
	to, err := e.box.Said(e.ctx, id, confirm, new(said))
	if err != nil || to == "" {
		return false, err
	}
	return true, e.box.Delete(e.ctx, id, answers...)
}

func (e *Transfers) declines(row store.Transfer, why error) error {
	e.Log.Warn("a home of another node is not taken", "transfer", row.ID, "home", row.Home, "from", row.From, "why", why)
	// It is written down first, and by that for good: the other node may hear of it
	// whenever, and no place is given after. What it is told is told again (clears)
	// until it has heard.
	e.since(row, letters.Printed(why.Error()))
	if err := e.ended(row); err != nil {
		e.mu.Lock()
		delete(e.lately, row.ID)
		e.mu.Unlock()
		return err
	}
	return e.refuses(row)
}

// before is why a home is not taken where that is not known any more.
const before = "it was refused before that node was started last, or its transfer is over there: why is in its log"

// refuses tells the other node, which asks that the home be taken, that it is not, and why.
func (e *Transfers) refuses(row store.Transfer) error {
	return e.answers(row, refused, e.no(row.ID), abandon, prepare, bundle, handedOff)
}

// no is what the other node is told of why this one says no.
func (e *Transfers) no(id string) said {
	e.mu.Lock()
	defer e.mu.Unlock()
	return said{Why: cmp.Or(e.lately[id], before)}
}

// ended writes down that a transfer is over by which no home came, so that none
// comes by it later, whatever is said again.
func (e *Transfers) ended(row store.Transfer) error {
	row.State, row.Started = store.TransferAbandoned, time.Now().UnixMilli()
	return e.Rows.AddTransfer(row)
}

// Begin has a home of this node go to another, and is the transfer's id once
// that is written down. It goes on by itself from there.
func (e *Transfers) Begin(ctx context.Context, home, to string, without bool) (id string, err error) {
	if to == e.self {
		return "", errors.New("the home is on that node: it is this one")
	}
	key, err := e.Rows.Trusted(to)
	if err != nil {
		return "", fmt.Errorf("the node %s: %w", to, err)
	}
	if err := e.Group.Ready(ctx); err != nil {
		return "", err
	}
	is, err := e.Homes.Leaves(ctx, home, without)
	if err != nil {
		return "", err
	}
	claim, _, err := e.Group.Claim(ctx, home)
	if err != nil {
		return "", err
	}
	if claim == nil || claim.Owner != e.self || claim.Retired || claim.OfferedTo != "" {
		return "", replica.ErrElsewhere
	}
	if e.ctx.Err() != nil {
		return "", errStopping
	}
	row := store.Transfer{
		ID: newID(), Home: is.ID, Host: is.Host, From: e.self, To: to,
		State: store.TransferPreparing, Without: without, Started: time.Now().UnixMilli(),
	}
	if err := e.Rows.Send(row, key); err != nil {
		return "", err
	}
	e.goes(row)
	return row.ID, nil
}

var (
	errStopping = errors.New("the node is stopping")
	// ErrNone is of an id that no transfer of this node has.
	ErrNone = errors.New("no transfer has this id")
	// errOthers is of one that this node is neither end of.
	errOthers = errors.New("the transfer is of two other nodes, and stays as it is here: hostd.db is another node's")
)

// What an operator is told of the home of a transfer that they abandoned.
const (
	Stays    = "stays here"
	NotHere  = "does not come here"
	IsBarred = "is this node's, and is barred until `cyfr-hostd node unbar` declares its restore"
	Keyless  = "is this node's, and is barred: nothing is here that opens it. A node that had it before may have that still, or a later backup of this machine, and `cyfr-hostd home remove` takes away what is here of it"
	Unread   = "is barred here: whether what is here of it opens it is not known, and nothing of it is taken away. `cyfr-hostd node unbar` has it be tried again"
	Nowhere  = "does not open here, since nothing of it is here. What this node sent of it to another stays for that one"
	NotOurs  = "is not this node's by its claim, and does not open here. " + restored.Removes
	Taken    = "is open here again, in the place of the node that has it by its claim, which was not heard. That machine must not come back with this home: where it does, the home stays shut there"
)

// owned is what an operator is told of a home that is this node's and barred. none is why its teller has
// nothing here to serve by, or nil.
func owned(none error) string {
	cut := new(homes.CutOff)
	switch {
	case none == nil:
		return IsBarred
	case errors.As(none, &cut):
		return "is this node's, and is barred. " + upper(cut.Error())
	case errors.Is(none, homes.ErrKeyless):
		return Keyless
	}
	return Unread
}

// upper is the text with a first letter that begins a sentence.
func upper(text string) string { return strings.ToUpper(text[:1]) + text[1:] }

// Abandon has nothing come of a transfer, by either node's operator, and is what becomes of the
// home. On the node that it was to leave the home is that one's as it was, closed. Once it was
// handed over it is had back only from a node that is gone, or that has nothing of it (regains).
// On the node that it was to come to it does not come (stops), until that node has claimed it.
// meant is their word that the home may be taken from a node that says nothing of it, be kept from
// one that opens it where this one cannot, or be given back to one that may not have it (Unmeant).
func (e *Transfers) Abandon(ctx context.Context, id string, meant bool) (is string, err error) {
	e.mu.Lock()
	t := e.under[id]
	// What is being done of it is done again if it comes to that.
	if t != nil && t.ends != nil && (t.From != e.self || !handed(t.State)) {
		t.ends()
	}
	e.mu.Unlock()
	if t == nil {
		return "", e.over(id)
	}
	defer func() {
		select {
		case t.stirred <- struct{}{}:
		default:
		}
	}()
	home := e.row(t).Home
	is, handed, err := e.abandons(ctx, t, id, meant)
	if !handed {
		return is, err
	}
	if e.rests {
		return "", replica.ErrHanded // Nobody is heard, and nobody's home is taken, before a restore is over.
	}
	// What was so before a restore may be another transfer by now.
	e.mu.Lock()
	for _, one := range e.under {
		if one.Home == home && one.From == e.self {
			t = one
		}
	}
	e.mu.Unlock()
	return e.regains(ctx, t, meant)
}

// abandons is Abandon of a home that was not handed over yet, and is whether it was.
func (e *Transfers) abandons(ctx context.Context, t *under, id string, meant bool) (is string, gone bool, err error) {
	done, err := e.takes(ctx, t)
	if err != nil {
		return "", false, err
	}
	defer done()
	row := e.row(t)
	if row.To == e.self && !row.State.Finished() {
		if err := e.givesBack(ctx, t, row, meant); err != nil {
			return "", false, err
		}
	}
	switch {
	case row.State.Finished():
		return "", false, e.over(id)
	case row.Restored == store.Before:
		is, err = e.settles(ctx, t, row, true)
		if errors.Is(err, replica.ErrHanded) {
			return "", true, nil
		}
		is, err = e.answered(ctx, t, is, err)
		return is, false, err
	case row.From != e.self:
		is, err = e.answered(ctx, t, NotHere, e.stops(ctx, t, row, true, "its operator has it not come"))
		return is, false, err
	case row.State == store.TransferPreparing:
		return Stays, false, e.stays(ctx, t, row, homes.Closed)
	case handed(row.State):
		return "", true, nil
	}
	// Whether it was handed over is the claim's to say: this process may have
	// ended before it wrote down that it was.
	as := homes.Closed
	switch err := e.keeps(ctx, row); {
	case err == nil:
	case errors.Is(err, replica.ErrHanded) && row.State == store.TransferShipped:
		row.State = store.TransferHandedOff
		return "", true, e.is(t, row, e.Rows.MoveTransfer)
	default:
		if errors.Is(err, replica.ErrHanded) {
			// This transfer has handed nothing over before it has shipped: what says
			// so is of an earlier one, however little is known here of the last opening.
			err = replica.ErrPutBack
		}
		if errors.Is(err, replica.ErrElsewhere) {
			// Of a home that was removed since there is no claim, or one that says so. It is
			// nobody's, and opens here by its operator's word alone.
			claim, _, failed := e.Group.Claim(ctx, row.Home)
			if failed != nil {
				err = failed
			} else if claim == nil || claim.Retired {
				as, err = homes.Barred, nil
			}
		}
		if err != nil {
			return "", false, fmt.Errorf("whose the home is by now is not known, and the transfer goes on: %w", err)
		}
	}
	if as == homes.Barred {
		return NotOurs, false, e.stays(ctx, t, row, as)
	}
	return Stays, false, e.stays(ctx, t, row, as)
}

// answered is what an operator is told who has a home not come here, once what is here of it has
// gone. err is why it has not: where the other node has yet to say that it has the home, that is
// waited for. Without its word what is here may be the last that opens the home. It stays then, and
// is barred.
func (e *Transfers) answered(ctx context.Context, t *under, told string, err error) (string, error) {
	for until := time.Now().Add(e.Answers); ; {
		why := new(homes.Unanswered)
		if !errors.As(err, &why) {
			return told, err
		}
		row := e.row(t)
		if why.Final || time.Now().After(until) {
			// The other node was told that the home does not come, and takes that away once it has heard.
			e.since(row, "by its operator's word. "+why.Error())
			if row.State = store.TransferAbandoned; row.Restored != 0 {
				row.Restored = store.Known
			}
			if err := e.barred(ctx, t, row); err != nil {
				return "", err
			}
			if err := e.unasks(ctx, t); err != nil {
				e.Log.Warn("what another node was asked of a home is taken away later", "transfer", row.ID, "why", err)
			}
			return "does not come, and is barred here: " + why.Error() + ". " + restored.Removes, nil
		}
		select {
		case <-time.After(min(e.Looks, e.Listens)):
		case <-ctx.Done():
			return "", context.Cause(ctx)
		case <-e.ctx.Done():
			return "", errStops
		}
		over, failed := e.hears(ctx, row, abandon)
		if failed != nil {
			return "", failed
		}
		err = e.withdraws(ctx, t, row, over)
	}
}

// stays has nothing come of the transfer, and the home be this node's again if it was on its
// way. The other node is told, which has something of the home deleted by that: the caller has
// seen to it that nothing that this node wrote to hand the home over is done any more.
func (e *Transfers) stays(ctx context.Context, t *under, next store.Transfer, as homes.Stays) (err error) {
	was := next.State
	next.State = store.TransferAbandoned
	if next.Restored != 0 && as == homes.Closed {
		as = homes.PutBack // What is here of it is from before.
	}
	if was == store.TransferPreparing && next.From == e.self {
		err = e.is(t, next, e.Rows.MoveTransfer) // Nothing had moved yet.
	} else {
		err = e.Homes.Reclaim(ctx, next.Home, as, func(from, to store.State) error {
			return e.is(t, next, func(next store.Transfer) error { return e.Rows.Shift(next, from, to) })
		})
	}
	if err != nil {
		return err
	}
	if err := errors.Join(e.unasks(ctx, t), e.says(ctx, t, abandon, e.has(ctx, next))); err != nil {
		e.Log.Warn("the other node is told later that a home does not come", "transfer", next.ID, "why", err)
	}
	return nil
}

// handed is whether the home was handed over in the state.
func handed(state store.TransferState) bool {
	return state == store.TransferHandedOff || state == store.TransferClaimed || state == store.TransferRouted
}

// over is why a transfer is not abandoned that is not under way.
func (e *Transfers) over(id string) error {
	rows, err := e.Rows.Transfers()
	if err != nil {
		return err
	}
	for _, row := range rows {
		if row.ID == id && !row.State.Finished() {
			if e.own(row) {
				return errors.New("the transfer begins at this moment, or the node is stopping: ask again")
			}
			return errOthers
		}
		if row.ID == id {
			return fmt.Errorf("the transfer is %s by now", row.State)
		}
	}
	return ErrNone
}

// keeps has the home stay this node's by its claim, and asks again for a while
// where the storage does not say.
func (e *Transfers) keeps(ctx context.Context, row store.Transfer) error {
	// Before anything was sent the row has no predecessor yet, and the home's own
	// says how far it was.
	held, err := e.Witness.Kept(row.Home)
	if err != nil {
		return err
	}
	ctx, done := context.WithTimeout(ctx, keepsWithin)
	defer done()
	return e.asks(ctx, func() error {
		return e.Group.Keep(ctx, row.Home, row.To, max(held.Generation, row.Predecessor))
	})
}

// asks has the storage say whose a home is, or that it is as it is to be, and asks again until
// ctx ends where it does not say.
func (e *Transfers) asks(ctx context.Context, does func() error) error {
	for {
		err := does()
		if err == nil || !errors.Is(err, replica.ErrSilent) {
			return err
		}
		select {
		case <-time.After(e.Looks):
		case <-ctx.Done():
			return err
		}
	}
}

// Listed is a transfer as its operator is told of it, and why it waits or was
// given up, if it does or was.
type Listed struct {
	store.Transfer
	Why string
}

// List is every transfer there is and was, the oldest first. One that is done says why where it left the
// home barred here, for as long as that is so.
func (e *Transfers) List() ([]Listed, error) {
	all, err := List(e.Rows)
	if err != nil {
		return nil, err
	}
	rows, err := e.Rows.Homes()
	if err != nil {
		return nil, err
	}
	barred := map[string]bool{}
	for _, row := range rows {
		barred[row.ID] = row.State == store.Barred
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	for i, one := range all {
		// By the state that was read, which may be another by now.
		if one.State == store.TransferAbandoned || one.State == store.TransferDone && barred[one.Home] {
			all[i].Why = e.lately[one.ID]
			if kept := e.kept[one.ID]; kept != "" && all[i].Why != "" {
				all[i].Why += ". " + kept
			} else if kept != "" {
				all[i].Why = kept
			}
		} else if one.State == store.TransferDone {
			continue
		} else if t := e.under[one.ID]; t != nil {
			all[i].Why = cmp.Or(t.why, t.waits)
		} else if !e.own(one.Transfer) {
			all[i].Why = errOthers.Error()
		}
	}
	return all, nil
}

// List is the same where no cyfr-hostd serves, and nobody knows why.
func List(rows interface {
	Transfers() ([]store.Transfer, error)
}) ([]Listed, error) {
	all, err := rows.Transfers()
	listed := make([]Listed, len(all))
	for i, row := range all {
		listed[i].Transfer = row
	}
	return listed, err
}
