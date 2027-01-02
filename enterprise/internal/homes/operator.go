// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"slices"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What an operator does with a home that nobody may be in meanwhile.

// Listed is what an operator is told of a home, and all there is to tell.
type Listed struct {
	ID, Host string
	State    store.State
	// Reported is a home that stays shut until its operator opens it.
	Reported bool
	// NextWake is when it is due next, in Unix milliseconds, if it is.
	NextWake *int64
	// Bytes are what its folders have on the disk, or nothing where that is Unmeasured.
	Bytes int64
	// Unmeasured is why that cannot be said.
	Unmeasured error
}

// List is every home there is, by its name.
func (n *Node) List() []Listed {
	n.mu.RLock()
	all := make([]*Home, 0, len(n.all))
	for _, home := range n.all {
		all = append(all, home)
	}
	n.mu.RUnlock()
	listed := make([]Listed, len(all))
	for i, home := range all {
		listed[i] = home.listed()
		listed[i].Bytes, listed[i].Unmeasured = n.Machine.Usage(home.row)
	}
	slices.SortFunc(listed, func(a, b Listed) int { return cmp.Compare(a.Host, b.Host) })
	return listed
}

func (h *Home) listed() Listed {
	h.mu.Lock()
	defer h.mu.Unlock()
	one := Listed{ID: h.row.ID, Host: h.row.Host, State: h.state, Reported: h.reported}
	if h.due.Valid {
		due := h.due.V
		one.NextWake = &due
	}
	return one
}

// put has nobody open the home, and does something with it then. from are
// the states it may be in, and in another it is left as it is. Where that may
// be closed, one that is awake is drained for it, as close does.
func (h *Home) put(ctx context.Context, from []store.State, do func(context.Context) error) error {
	return h.takes(ctx, from, true, do)
}

// atRest is put, but of a home that is at rest alone. Whoever has one opened that is awake, or is in it,
// is left with it: it is ErrAwake.
func (h *Home) atRest(ctx context.Context, from []store.State, do func(context.Context) error) error {
	return h.takes(ctx, from, false, do)
}

// takes is both. drains is whether one that is awake is closed for it.
func (h *Home) takes(ctx context.Context, from []store.State, drains bool, do func(context.Context) error) error {
	ctx, done, err := h.node.works(ctx)
	if err != nil {
		return err
	}
	defer done()
	h.mu.Lock()
	for h.aside != nil {
		aside := h.aside
		h.mu.Unlock()
		select {
		case <-aside:
		case <-ctx.Done():
			return context.Cause(ctx)
		}
		h.mu.Lock()
	}
	if h.life != nil && !drains {
		h.mu.Unlock()
		return ErrAwake
	}
	state := h.state
	if h.life != nil && state != store.Moving && state != store.Standby {
		state = store.Closed
	}
	if !slices.Contains(from, state) {
		defer h.mu.Unlock()
		switch h.state {
		case store.Barred:
			return errBarred
		case store.Moving:
			return errMoving
		case store.Standby:
			return errStandby
		}
		return fmt.Errorf("the home is %s", h.state)
	}
	h.apart()
	h.mu.Unlock()
	defer h.back()
	if drains {
		// How it ended is no matter here, but that it did, and is written down.
		if err := h.close(ctx, false); err != nil {
			h.mu.Lock()
			closed := h.life == nil
			h.mu.Unlock()
			if !closed {
				return err
			}
		}
	}
	return do(ctx)
}

// apart has nobody open the home until frees, itself among them: what it is to open for is due then.
// It is called with mu.
func (h *Home) apart() {
	h.aside = make(chan struct{})
	h.arrange()
}

// back has the home be anybody's again that somebody had aside, and may have
// changed.
func (h *Home) back() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.frees()
	h.stir()
}

// frees is back of a home that is as it was. It is called with mu.
func (h *Home) frees() {
	close(h.aside)
	h.aside = nil
	h.arrange()
}

// move moves the home, which somebody has aside, for the event, once written
// has that on the disk.
func (h *Home) move(event Event, written func(store.State) error) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.to(event, written)
}

// declare has the home be closed again, whose restore is declared, or of which no file is here, or be
// on its way as it was, and known as one that is to open once before anything is made in it.
func (h *Home) declare() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := h.to(RestoreDeclared, func(store.State) error { return h.node.Rows.Declared(h.row.ID) }); err != nil {
		return err
	}
	h.declared, h.held = true, false
	return nil
}

// errDeclared is of a home that is to open once before a link is made for it,
// where no node serves it that could open it.
var errDeclared = errors.New("a restore of the home is declared, and takes away what is made before the home has opened once: start cyfr-hostd first, and ask again")

// SetupLink is a new link that sets the home up, and with it the one before
// is none any more. It is a credential: whoever has it is given it once, and
// nothing here keeps it or writes it down. The home is closed for that, and
// opens again as it is asked for. One whose restore is declared is opened
// first, which runs the restore: a link made before that it would take away.
func (n *Node) SetupLink(ctx context.Context, id string) (link string, err error) {
	home, err := n.home(id)
	if err != nil {
		return "", err
	}
	for range 2 {
		var declared bool
		err = home.put(ctx, []store.State{store.Closed}, func(ctx context.Context) error {
			home.mu.Lock()
			declared = home.declared
			home.mu.Unlock()
			if declared {
				return nil
			}
			link, err = n.Machine.SetupLink(ctx, home.told())
			return err
		})
		if err != nil || !declared {
			return link, err
		}
		if n.Alone {
			return "", errDeclared
		}
		if err := home.open(ctx); err != nil {
			return "", fmt.Errorf("a restore of the home is declared, and the home did not open to run it: %w", err)
		}
	}
	return "", errors.New("a restore of the home is declared again, and no link is made before it has opened once more")
}

// errNotCopied is of a home that is opened by nobody here, and is not kept in
// object storage before it is.
var errNotCopied = errors.New("no cyfr-hostd serves the homes, and a home is copied while it is open: start cyfr-hostd first, and ask again")

// Replicate has the home be kept in the group's object storage as well, and
// answers once a whole copy of it is there: from then on another node could
// have it. It is closed for that, claimed there as it opens, and is copied while
// it is at work, however long that takes.
//
// Where it does not open and was not claimed either, it is as it was. Asked
// again it waits for the copy.
func (n *Node) Replicate(ctx context.Context, id string) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	if n.Alone {
		return errNotCopied
	}
	// It is asked first whether any home can be kept there, while nothing of
	// this one is changed.
	stored, err := n.Machine.Stored(ctx, home.row)
	if err != nil {
		return err
	}
	is := home.told().Replicated
	if !is {
		if stored.Claimed {
			return errors.New("the object storage has a claim of this home, and this node's home is not kept there: it is of another history")
		}
		if err := home.replicate(ctx, true); err != nil {
			return err
		}
	}
	// It is not closed for being quiet while it is waited for.
	visit, err := home.reopen(ctx)
	if err != nil {
		// One that was kept there before is, whatever became of its claim. And
		// whoever asked may be gone, which leaves this to be seen to all the same.
		if !is {
			undoing, done := context.WithTimeout(context.WithoutCancel(ctx), undoneWithin)
			defer done()
			err = errors.Join(err, home.replicate(undoing, false))
		}
		return fmt.Errorf("the home did not open: %w", err)
	}
	defer visit.Leave()
	return home.copied(ctx, visit)
}

// copied answers once a whole copy of the home is in object storage, which it
// makes while visit has it be open.
func (h *Home) copied(ctx context.Context, visit Visit) error {
	for {
		// What fails once may not the next time.
		if stored, err := h.node.Machine.Stored(ctx, h.row); err == nil && stored.Copied {
			return nil
		}
		select {
		case <-time.After(copiedAgain):
		case <-visit.Over:
			return errors.New("the home is kept in object storage from now on, and closed before all of it was there: it goes on as it opens next")
		case <-ctx.Done():
			return fmt.Errorf("the home is kept in object storage from now on, and not all of it is there yet: %w", context.Cause(ctx))
		}
	}
}

// copiedAgain is how long after the home's copy was not there it is asked for
// again.
const copiedAgain = 200 * time.Millisecond

// undoneWithin is how long a home that is not to be kept there after all has to
// be as it was: it may have to end first, which it began to open for.
const undoneWithin = time.Minute

// replicate has the home be kept in object storage as well from its next
// opening on, or not be, unless it is claimed there by now. That is asked while
// nobody can claim it.
func (h *Home) replicate(ctx context.Context, is bool) error {
	return h.put(ctx, []store.State{store.Closed}, func(ctx context.Context) error {
		if !is {
			if stored, err := h.node.Machine.Stored(ctx, h.row); err != nil || stored.Claimed {
				return err
			}
		}
		if err := h.node.Rows.Replicate(h.row.ID, is); err != nil {
			return err
		}
		h.mu.Lock()
		defer h.mu.Unlock()
		h.replicated = is
		return nil
	})
}

// Remove takes a home away with all there is of it, and closes one that is
// awake for that. One that is barred goes too: its files may be lost, and it would hold the
// restore of every other up for good. That it is removed is written down first, and its row goes
// last: one that was not taken away whole is removed by asking again. One that is
// in a transfer is not removed, nor is what a transfer or a standby left of one: what
// there is of it is on its way, or is another node's.
//
// It is ErrLast of one whose keyring may be the last that opens it, though it is told as one that does not
// open (CutOff): RemoveLast has it go all the same.
func (n *Node) Remove(ctx context.Context, id string) error { return n.removes(ctx, id, false) }

// ErrLast is of a home that is removed by its operator's second word alone.
var ErrLast = errors.New("this deletes a keyring that is whole, and may be the last that opens the home: its import was cut off, so no teller serves by it. `cyfr-hostd node unbar` with this home does that import again and has the home open, or says what is missing, or in its way")

// RemoveLast is Remove by that word, or once another node has said that it has the home.
func (n *Node) RemoveLast(ctx context.Context, id string) error { return n.removes(ctx, id, true) }

func (n *Node) removes(ctx context.Context, id string, last bool) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	return home.put(ctx, []store.State{store.Closed, store.Barred, store.Removed}, func(ctx context.Context) error {
		home.mu.Lock()
		leased, restored := time.Until(home.leased.over), home.held || home.declared || home.state == store.Barred
		opens := home.state == store.Closed
		home.mu.Unlock()
		if leased > 0 {
			return fmt.Errorf("the home did not end well, and its lease may stand for another %s", leased.Round(time.Second)+time.Second)
		}
		if !opens && !last {
			// As it is, and not once that import is done: whoever has it removed was told of that.
			if _, err := n.Machine.Custody(ctx, home.here()); isCutOff(err) {
				return ErrLast
			}
		}
		if home.isHeld() {
			// What it has elsewhere is deleted only if it is this node's.
			if _, _, err := home.asked(ctx); err != nil {
				return err
			}
		}
		if err := home.move(Deleted, func(store.State) error { return n.Rows.Delete(id) }); err != nil {
			return err
		}
		home.mu.Lock()
		home.held = restored
		home.mu.Unlock()
		n.unnames(home)
		// While all of the home is here still: what another node keeps of it is found by
		// that, and whoever has it be removed is told which does not let go of it.
		own, err := n.Machine.Recall(ctx, home.told())
		if err != nil {
			return partly(err)
		}
		// Of one that was put back, and is another node's by its claim, what is kept here may
		// be what that one has had it keep here since.
		return n.takesAway(ctx, home, home.told(), own || !restored)
	})
}

// unnames has the name of the home lead nowhere.
func (n *Node) unnames(home *Home) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.byHost[home.row.Host] == home {
		delete(n.byHost, home.row.Host)
	}
}

// names has the name of the home lead to it again.
func (n *Node) names(home *Home) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.byHost[home.row.Host] = home
}

// partly is of a home that is removed, and of which something is left.
func partly(why error) error {
	return fmt.Errorf("the home is removed, and not all of it is gone yet: %w", why)
}

// takesAway has the name of a home that is removed lead nowhere, and takes away
// all there is of the home as row has it, and with disks what its programs keep on this
// machine.
func (n *Node) takesAway(ctx context.Context, home *Home, row store.Home, disks bool) error {
	n.unnames(home)
	if err := n.discard(ctx, home, row, disks); err != nil {
		return partly(err)
	}
	return nil
}

// Bar has these homes be closed and nobody open them before a restore of each is declared,
// and answers once they are. One that is barred is as it was. held are those of them that
// are barred then, by their ids: each is by itself, so some may be where another failed.
func (n *Node) Bar(ctx context.Context, ids ...string) (held []string, err error) {
	if len(ids) == 0 {
		return nil, nil
	}
	all, err := n.chosen(ids)
	if err != nil {
		return nil, err
	}
	err = each(all, func(home *Home) error {
		return home.put(ctx, []store.State{store.Closed, store.Barred}, func(context.Context) error {
			home.mu.Lock()
			barred := home.state == store.Barred
			home.mu.Unlock()
			if barred {
				return nil
			}
			return home.move(RestoreBegun, home.written)
		})
	})
	for _, home := range all {
		if home.listed().State == store.Barred {
			held = append(held, home.row.ID)
		}
	}
	return held, err
}

// Declared is a home whose restore was declared, and the restore's id.
type Declared struct{ Home, Restore string }

// Unbarred is what came of the homes that were to be declared.
type Unbarred struct {
	Declared []Declared
	// Skipped are the ids of the homes that were not held, where all were asked for.
	Skipped []string
	// Elsewhere are those that are another node's by their claims, or nobody's. No restore of
	// them is declared, and none waits for them: they open here for nobody.
	Elsewhere []Another
	// Fetched are those of which no file is here that a restore could be declared of. Each opens by what
	// the object storage has of it, as a home does that comes here: that is later than any backup, and has
	// all that was taken away in the home since, so there is nothing for a restore to end.
	Fetched []string
	// Keyless are those that nothing here opens, where all were asked for. They stay barred, and hold
	// up no other and no restore: their operator has them be had back elsewhere, or removed. CutOff are
	// those of them whose keyring is here all the same, and why no teller serves by it.
	Keyless []string
	CutOff  []Another
	// Unasked is whether nobody could be asked for a claim, since this node has no object
	// storage.
	Unasked bool
}

// Another is a home that is not this node's by its claim, or that does not open, and why.
type Another struct{ Home, Why string }

// ErrNoneHeld is of a restore that no home waits for.
var ErrNoneHeld = errors.New("no home is held for a restore, and none was declared")

// Unbar declares the restore of each home that is barred, by its own word, and has it be
// opened again; and of each that is held and on its way to another node, which is on it
// still, and opens here by its restore if it stays. Without an id it is every one there is,
// and where there are homes and none is held that is an error: whoever restored them would
// take it that all is declared. One that fails, for whatever is its own, holds up no other: the others
// are declared all the same, and what is answered with that is which failed, and why. Only where the
// object storage does not answer, as it would not for the next one either, is that the end.
//
// One that nothing here opens is not declared. Named, it is refused. Else it stays barred and no
// restore waits for it (Unbarred.Keyless, CutOff).
//
// The home's claim is asked for first, whatever is written down of the home here: it may have
// been put in the object storage since, and be open on another node. Where that does not answer
// the home stays as it is. One that is named and closed is asked about too, and is none to be
// declared, but it may be another node's by its claim.
func (n *Node) Unbar(ctx context.Context, ids ...string) (is Unbarred, err error) {
	all, err := n.chosen(ids, store.Removed)
	if err != nil {
		return is, err
	}
	if len(ids) == 0 {
		there := len(all)
		all = slices.DeleteFunc(all, func(home *Home) bool {
			held := home.listed().State == store.Barred || home.isHeld()
			if !held {
				is.Skipped = append(is.Skipped, home.row.ID)
			}
			return !held
		})
		if there > 0 && len(all) == 0 {
			return is, ErrNoneHeld
		}
	}
	var failed []error
	for _, home := range all {
		from := []store.State{store.Barred}
		if home.isHeld() {
			from = append(from, store.Moving)
		}
		closed := home.listed().State == store.Closed
		if closed {
			from = append(from, store.Closed)
		}
		err := home.put(ctx, from, func(ctx context.Context) error {
			whose, unasked, err := home.asked(ctx)
			if err != nil {
				return err
			}
			if closed && whose.What == restored.Ours {
				return errors.New("the home is closed")
			}
			is.Unasked = is.Unasked || unasked
			if whose.What == restored.Elsewhere || closed {
				if err := home.letsGo(); err != nil {
					return err
				}
				is.Elsewhere = append(is.Elsewhere, Another{home.row.ID, whose.Why})
				return nil
			}
			if whose.Claimed {
				// It was open somewhere, by what its teller kept there. One that is started without that
				// makes keys of its own, and another node that has the real ones would let go of them.
				_, none := n.opens(ctx, home.told())
				if errors.Is(none, ErrKeyless) && len(ids) == 0 {
					if err := home.letsGo(); err != nil {
						return err
					}
					if isCutOff(none) {
						is.CutOff = append(is.CutOff, Another{home.row.ID, none.Error()})
					} else {
						is.Keyless = append(is.Keyless, home.row.ID)
					}
					return nil
				}
				if errors.Is(none, ErrKeyless) {
					if !isCutOff(none) {
						none = ErrKeyless
					}
					return fmt.Errorf("%w. The node that had the home before may have it still: `cyfr-hostd node unbar` there has it be had back, or says what does. Else a later backup of this one may have it", none)
				}
				if errors.Is(none, errUnfinished) || none != nil && n.Machine.Lacks(home.told()) {
					// It does not open for that. That it has no file here, for which none is declared, is so of
					// every home that has yet to open, and is no reason to remove it.
					return none
				}
				if none == nil && whose.What == restored.Ours && n.Machine.Lacks(home.told()) {
					// A folder of its own may be lost with what was in it.
					if err := errors.Join(n.Machine.Mends(home.told()), home.declare()); err != nil {
						return err
					}
					is.Fetched = append(is.Fetched, home.row.ID)
					return nil
				}
			}
			restore, err := n.Machine.Declare(ctx, home.told())
			if err != nil {
				return err
			}
			if err := home.declare(); err != nil {
				return err
			}
			is.Declared = append(is.Declared, Declared{home.row.ID, restore})
			return nil
		})
		if err != nil {
			failed = append(failed, fmt.Errorf("%s: %w", home.row.ID, err))
		}
		if errors.Is(err, replica.ErrSilent) || ctx.Err() != nil {
			break
		}
	}
	return is, errors.Join(failed...)
}

// asked is what a home that was put back is by its claim, and has it be known as one that is
// kept in object storage where it has one. Whoever does something by the home's row asks that
// first, and has the home aside.
func (h *Home) asked(ctx context.Context) (is restored.Is, unasked bool, err error) {
	if is, unasked, err = h.node.Machine.Whose(ctx, h.told()); err != nil {
		return is, unasked, fmt.Errorf("whose the home is by now is not known, and it is held as before: %w", err)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if is.Claimed && !h.replicated {
		if err := h.node.Rows.Replicate(h.row.ID, true); err != nil {
			return is, unasked, err
		}
		h.replicated = true
	}
	return is, unasked, nil
}

// letsGo has no restore wait for the home any more.
func (h *Home) letsGo() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := h.node.Rows.LetsGo(h.row.ID); err != nil {
		return err
	}
	h.held = false
	return nil
}

func (h *Home) isHeld() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.held
}

// chosen are the homes of these ids, or without any all but those in one of
// the states, by their id.
func (n *Node) chosen(ids []string, but ...store.State) (all []*Home, err error) {
	for _, id := range ids {
		home, err := n.home(id)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", id, err)
		}
		all = append(all, home)
	}
	if len(ids) == 0 {
		n.mu.RLock()
		for _, home := range n.all {
			if !slices.Contains(but, home.listed().State) {
				all = append(all, home)
			}
		}
		n.mu.RUnlock()
	}
	slices.SortFunc(all, func(a, b *Home) int { return cmp.Compare(a.row.ID, b.row.ID) })
	return slices.Compact(all), nil
}

// Part is where on the machine there is something of a home's that a
// snapshot has to have whole.
type Part struct {
	ID, Host string
	// Home and Teller are its folders. Kept is the folder of what its
	// programs keep, or empty where they keep nothing, and Bundle the file by which
	// an import into the teller's goes on that is not over, or empty where there is none.
	Home, Teller, Kept, Bundle string
	// Rest is what else there is beside its folders, of what is on the disk alone (OnDisk): a
	// snapshot has no use for it.
	Rest []string
}

// Parts is what a snapshot of the node is made of. There is an answer only
// while nothing of it can change, the rows among it: of a node that serves
// nobody.
func (n *Node) Parts(ctx context.Context) ([]Part, error) {
	if !n.Alone {
		return nil, errors.New("a cyfr-hostd serves the homes, and what a snapshot is made of may change: `cyfr-hostd node stop` ends it")
	}
	ctx, done, err := n.works(ctx)
	if err != nil {
		return nil, err
	}
	defer done()
	all, err := n.chosen(nil, store.Removed)
	if err != nil {
		return nil, err
	}
	var parts []Part
	for _, home := range all {
		part, err := n.Machine.Part(ctx, home.row)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", home.row.ID, err)
		}
		parts = append(parts, part)
	}
	return parts, nil
}
