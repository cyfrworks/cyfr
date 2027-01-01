// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package homes is the homes of one node and the life of each: a request
// wakes one that is closed, one that is quiet for long enough is drained, and
// one that faults is started again later each time. Of a home it knows its
// name, its users and its folders, and of what is in it nothing.
package homes

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"net"
	"net/netip"
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Rows are the homes as they are written down: hostd.db.
type Rows interface {
	Homes() ([]store.Home, error)
	// LastUser is the first of the two users that were given last.
	LastUser() (int, error)
	Add(store.Home) error
	Due(id string, at sql.Null[int64]) error
	Move(id string, to store.State) error
	// Declared is of a home whose restore is declared, which is closed by
	// that, and Opened of one that is open, and has run it if there was one.
	Declared(id string) error
	Opened(id, activation string) error
	// LetsGo is of one that no restore waits for, and of which none is declared.
	LetsGo(id string) error
	// Closed is of one of which nothing runs any more, and that is in the state
	// to by that: closed, or moving where it was to arrive.
	Closed(id string, to store.State, said store.Said) error
	// Replicate is of a home that is kept in object storage as well, or not.
	Replicate(id string, is bool) error
	Release(id string) error
	// Restoring is whether anything is held yet of rows that were put back.
	Restoring() (bool, error)
	// Delete is of a home that is removed, which none is that is in a transfer or
	// that a node stands by for, and may be asked again. Remove takes the row of one
	// away of which nothing else is left.
	Delete(id string) error
	Remove(id string) error
}

// Machine is where the homes' folders and processes are.
type Machine interface {
	// Make makes all there is of a new home but its row, and Unmake takes it
	// away with what is in it. What the home's programs keep on this machine is a part
	// of that where disks says so, and stays else.
	Make(context.Context, store.Home) error
	// Mends makes the folders of a home that are not there any more, but for its teller's.
	Mends(store.Home) error
	Unmake(ctx context.Context, home store.Home, disks bool) error
	// Clear ends what an earlier node left running of the home, which has as
	// long as any home that drains to end by itself.
	Clear(context.Context, store.Home) error
	// Recall has what the programs of a home that is removed keep on other nodes be
	// deleted there, if the home is this node's. It may be asked again.
	Recall(context.Context, store.Home) (own bool, err error)
	// Teller starts the home's teller, and Start its cyfrd: of a home that this node
	// stands by for, to take it over in the place of that version of its claim.
	Teller(store.Home) (Program, error)
	Start(home store.Home, takeover string) (Process, error)
	// SetupLink and Declare have the home's cyfrd, while it is closed, make a
	// link that sets it up, and declare its restore, whose id is answered.
	SetupLink(context.Context, store.Home) (string, error)
	Declare(context.Context, store.Home) (string, error)
	// Stored is what object storage has of the home. It fails where there is
	// none that a home may be kept in.
	Stored(context.Context, store.Home) (Stored, error)
	// Whose is what a home that was put back is by its claim in the object storage, whatever
	// its row says of that, and unasked where this node has none to ask. It fails where that
	// does not answer, or where there is none and the row says that the home is kept there.
	Whose(context.Context, store.Home) (is restored.Is, unasked bool, err error)
	// Empties takes the home's own files away, and leaves its teller's.
	Empties(store.Home) error
	// SetsAside has the home's file be out of the way, if one is here, and is whether one was.
	// Returns has it be in its place again unless another is there, and Drops deletes it. Each
	// does nothing where none is aside.
	SetsAside(store.Home) (bool, error)
	Returns(store.Home) error
	Drops(store.Home) error
	// Lacks is whether there is no file of the home's here.
	Lacks(store.Home) bool
	// Usage is how many bytes the home's folders have on the disk, and Part
	// where they are.
	Usage(store.Home) (int64, error)
	Part(context.Context, store.Home) (Part, error)
	// Free is how many bytes there is room for at the hosting root, and Programs
	// whether the home's programs keep something on this machine: for now, or of a
	// home that is closed for good, once none of them can keep anything more.
	Free(root string) (int64, error)
	Programs(ctx context.Context, home store.Home, closed bool) (bool, error)
	// These have the home's teller, while nobody else has it, move what it keeps
	// from one machine to another: ImportKey makes the key there that it comes
	// sealed to, Export seals it here, and Import has it there, and is the last
	// generation that it served. The same may be asked again.
	ImportKey(ctx context.Context, home store.Home, transfer string) (Recipient, error)
	Export(ctx context.Context, home store.Home, transfer string, to Recipient) (Sealed, error)
	Import(ctx context.Context, home store.Home, transfer string, bundle []byte) (int64, error)
	// Finishes does an import again that was cut off, by what is here of it, and is what the teller
	// keeps then.
	Finishes(ctx context.Context, home store.Home) (store.Custody, error)
	// Custody is what the home's teller keeps, and Follow says it each time that is
	// another, for as long as the teller serves. Export does what it does beside
	// that one too.
	Custody(ctx context.Context, home store.Home) (store.Custody, error)
	Follow(ctx context.Context, home store.Home, heard func(store.Custody)) error
	// These are of a home that this node stands by for, whose teller has what it was
	// sent last: Awaits is the key that the next is to come sealed to, a new one or
	// the last again, and Receives has that take the place of what is there, whole.
	// Settles takes away what is left of both once the home is this node's.
	Awaits(ctx context.Context, home store.Home, standby string, anew bool) (Recipient, error)
	Receives(ctx context.Context, home store.Home, standby string, bundle []byte, is store.Custody) error
	Settles(home store.Home) error
}

// Stored is what object storage has of a home: whether it is claimed there,
// whether a whole copy of it is there, by which another node could have it, and
// whether that is all there is of the home, whose last opening ended with it.
type Stored struct{ Claimed, Copied, Settled bool }

// Program is a process of a home's, from its start until it is gone.
type Program interface {
	// Terminate asks it to end by itself, and Kill does not ask.
	Terminate()
	Kill()
	// Ended is closed once it is gone. From then on Exit is how, and Said the
	// last it wrote of itself, which is for its operator to read.
	// Left is why something it started may be there still, or nil.
	Ended() <-chan struct{}
	Exit() control.Exit
	Said() string
	Left() error
}

// Process is a home's cyfrd.
type Process interface {
	Program
	// Lines are what the home says. It is closed once the home says nothing
	// any more, which is a moment after it ended at the latest.
	Lines() <-chan control.Line
	// Unheard is why Lines was closed, and nil when the home just stopped. It
	// is to be asked once Lines is closed.
	Unheard() error
	// Answers returns nil once the home answers at its socket.
	Answers(context.Context) error
	Dial(context.Context) (net.Conn, error)
}

// Config is what a node is.
type Config struct {
	// Root is the hosting root, which every home's folder is under.
	Root    string
	Rows    Rows
	Machine Machine
	// Users are the numbers there are for the homes' users, and Known is
	// whether the machine has another use for one.
	Users Users
	Known func(id int) bool
	// MostOpen is how many homes may have a process at once.
	MostOpen int
	// WakeWithin is how long a home has from its start until it is open, and
	// DrainWithin from being told to end until it has. Longer, and it is
	// killed.
	WakeWithin, DrainWithin time.Duration
	// Quiet is how long an open home rests, with nobody connected to it,
	// before it is drained.
	Quiet time.Duration
	// Alone is a node that serves nobody, of an operator's command while no
	// other runs: no home opens by itself, or for a request.
	Alone bool
	// Has is nil where another node has just said that it has the home and what opens it, as had
	// says who that may be, and else *Unanswered. It is asked before what opens a home goes from
	// here (mayGo), and nothing goes where there is nobody to ask.
	Has func(ctx context.Context, home store.Home, had Had) error
	Log *slog.Logger
}

// The deadlines and the quiet a node has where nobody says otherwise.
const (
	WakeWithin  = 15 * time.Second
	DrainWithin = 40 * time.Second
	Quiet       = 10 * time.Minute
)

// ErrUnknown is of a hostname that no home of this node has, and ErrNoID of
// an id that none has. ErrNameTaken is of a hostname that one has already.
var (
	ErrUnknown   = errors.New("no home has this name")
	ErrNoID      = errors.New("no home has this id")
	ErrNameTaken = errors.New("another home has this name")
)

// Refused is why a home of this node cannot be reached now, and when it is
// worth asking again.
type Refused struct {
	Why   string
	After time.Duration
}

func (r *Refused) Error() string { return r.Why }

// Node is the homes of this machine.
type Node struct {
	Config
	// A place for each home that has a process.
	places chan struct{}

	// ending is over as the node stops, and with it all that an operator has
	// it do: work is that, which the node has ended with.
	ending context.Context
	end    context.CancelFunc
	work   sync.WaitGroup
	// making is whoever makes a home, one at a time, which may take a while
	// that nobody else waits for.
	making chan struct{}

	mu     sync.RWMutex
	all    map[string]*Home // by id
	byHost map[string]*Home
	given  map[int]bool // the users that are some home's
	last   int          // the first of the two that were given last
}

// New is the node its rows tell of. Whatever an earlier one left running of a
// home is ended first, whatever its row says, and what was running then is
// closed, and due when it said last that it is. A home that is held stays so.
func New(ctx context.Context, config Config) (*Node, error) {
	if err := config.Users.Check(); err != nil {
		return nil, err
	}
	n := &Node{
		Config: config, places: make(chan struct{}, config.MostOpen), making: make(chan struct{}, 1),
		all: map[string]*Home{}, byHost: map[string]*Home{}, given: map[int]bool{},
	}
	n.ending, n.end = context.WithCancel(context.Background())
	rows, err := n.Rows.Homes()
	if err != nil {
		return nil, err
	}
	if n.last, err = n.Rows.LastUser(); err != nil {
		return nil, err
	}
	for _, row := range rows {
		n.add(row)
	}
	err = each(slices.Collect(maps.Values(n.all)), func(home *Home) error { return home.recover(ctx) })
	if err != nil {
		return nil, err
	}
	for _, home := range n.all {
		home.mu.Lock()
		home.arrange()
		home.mu.Unlock()
	}
	return n, nil
}

// recover has the home be what a node may begin with.
func (h *Home) recover(ctx context.Context) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := h.node.Machine.Clear(ctx, h.row); err != nil {
		return err
	}
	if state := Restarted(h.state); state != h.state {
		// Whatever ended it may have left its lease.
		leased := h.leased.longer(time.Now())
		if err := h.node.Rows.Closed(h.row.ID, state, store.Said{Reported: h.reported, Leased: leased.until}); err != nil {
			return err
		}
		h.state, h.leased = state, leased
	}
	return nil
}

func (n *Node) add(row store.Home) *Home {
	home := &Home{
		node: n, row: row, state: row.State, reported: row.Reported, declared: row.Declared, held: row.Held, replicated: row.Replicated, due: row.NextWake,
		leased: leaseOf(row.Leased, time.Now()), standby: row.Standby, stirs: make(chan struct{}), asking: make(chan struct{}, 1),
	}
	n.all[row.ID] = home
	n.given[row.UIDCyfrd], n.given[row.UIDTeller] = true, true
	// A home that was removed keeps its users for as long as it has a row, and
	// its name leads nowhere.
	if row.State != store.Removed {
		n.byHost[row.Host] = home
	}
	return home
}

// errStopping is of what is asked of a node that ends.
var errStopping = errors.New("the node is stopping")

// works has the node not end before done is called, for something an operator
// has it do, which is over by the context it is answered: that ends with ctx,
// and as the node stops.
func (n *Node) works(ctx context.Context) (_ context.Context, done func(), err error) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.stops() {
		return nil, nil, errStopping
	}
	n.work.Add(1)
	ctx, end := context.WithCancelCause(ctx)
	unhook := context.AfterFunc(n.ending, func() { end(errStopping) })
	return ctx, func() {
		unhook()
		end(nil)
		n.work.Done()
	}, nil
}

// cleanWithin is how long what was made of a home that is none after all has
// to be taken away again.
const cleanWithin = 10 * time.Second

// errRestoring is of a machine whose homes were put back and are held yet.
var errRestoring = errors.New("a restore is under way on this machine, and no home is made before `cyfr-hostd node unbar` ends it")

// restoring is that, where it is so.
func (n *Node) restoring() error {
	is, err := n.Rows.Restoring()
	if err == nil && is {
		err = errRestoring
	}
	return err
}

// Create makes a new home at host, closed, and answers its id. Its row is
// there before anything else of it, as that of a home that was removed:
// whatever becomes of this process, all there is of the home is found by that
// and is nobody else's, its users among it. What is not made whole is taken
// away again, now or by Remove.
func (n *Node) Create(ctx context.Context, host string) (string, error) {
	if err := NewName(host); err != nil {
		return "", err
	}
	ctx, done, err := n.works(ctx)
	if err != nil {
		return "", err
	}
	defer done()
	select {
	case n.making <- struct{}{}:
	case <-ctx.Done():
		return "", context.Cause(ctx)
	}
	defer func() { <-n.making }()
	if err := n.restoring(); err != nil {
		return "", err
	}
	if err := n.clears(ctx, host); err != nil {
		return "", err
	}
	home, err := n.begins(newID(), host, store.Removed, n.Rows.Add)
	if err != nil {
		return "", err
	}
	defer home.back()
	err = n.Machine.Make(ctx, home.row)
	if err == nil {
		err = n.Rows.Move(home.row.ID, store.Closed)
	}
	if err != nil {
		within, done := context.WithTimeout(context.WithoutCancel(ctx), cleanWithin)
		defer done()
		if left := n.discard(within, home, home.told(), false); left != nil {
			err = fmt.Errorf("%w; not all that was made of it is gone, and `cyfr-hostd home remove %s` takes it away: %w", err, home.row.ID, left)
		}
		return "", err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	home.mu.Lock()
	defer home.mu.Unlock()
	home.state = store.Closed
	n.byHost[host] = home
	return home.row.ID, nil
}

// clears takes away what is left of the last home at host, whose name another is to have. Nobody has
// typed that this one is to be removed. A home that was put back to when it was being taken away may have
// come back since. If it is this node's by its claim it goes for no name, whatever is here of it: what
// object storage has of it would go too, and another node or a backup may have what opens that. And of
// any other, what opens it may be here, and be the last: it goes by the one rule for that (mayGo).
func (n *Node) clears(ctx context.Context, host string) error {
	left := n.leftAt(host)
	if left == "" {
		return nil
	}
	home, err := n.home(left)
	if err != nil {
		return err
	}
	err = home.put(ctx, []store.State{store.Removed}, func(ctx context.Context) error {
		is, _, err := home.asked(ctx)
		if err != nil {
			return err
		}
		if is.Claimed && is.What != restored.Elsewhere {
			_, none := n.opens(ctx, home.here())
			return stands(host, left, is.Standby, none)
		}
		if !is.Claimed && !home.told().Replicated {
			return nil // It was here alone.
		}
		return n.mayGo(ctx, home, Had{Opening: max(home.told().Generation, 1)})
	})
	if errors.Is(err, errStands) {
		return err
	}
	if errors.As(err, new(*Unanswered)) {
		return fmt.Errorf("the last home at %s, %s, is not all gone here: %w. `cyfr-hostd home remove %s` takes it away for good, with what object storage has of it, if this node has it", host, left, err, left)
	}
	if err == nil {
		err = n.RemoveLast(ctx, left) // Which mayGo has let go.
	}
	if err != nil {
		return fmt.Errorf("what is left of the last home at %s: %w", host, err)
	}
	return nil
}

// errStands is of a home at whose name no other is made. Whether its operator had it removed, which could
// not go on, is not known: of what is being taken away it is not written down by whose word.
var errStands = errors.New("the last home at that name is this node's by its claim, though not all of it is here")

// stands is what leads out where the last home at host is this node's by its claim still, for which that
// has the node standby stand by, or none. none is why nothing here opens it, or nil. It is short, since the
// node that sends a home here is told so too.
func stands(host, home, standby string, none error) error {
	before := fmt.Sprintf("later backup of this node, or `cyfr-hostd node unbar %s` at the node that had it before, may have it open again", home)
	leads := "A " + before
	switch {
	case isCutOff(none):
		return fmt.Errorf("%w: %s at %s: %w", errStands, home, host, none)
	case none != nil && !errors.Is(none, ErrKeyless):
		return fmt.Errorf("%w: %s at %s. Whether what is here opens it is not known: %w", errStands, home, host, none)
	case none == nil:
		leads = "`cyfr-hostd standby list` or `transfer list` says what has it open here again, if it is to be"
	case standby != "":
		leads = fmt.Sprintf("`cyfr-hostd standby takeover` at the node %s, which stands by, has it open there. Else a %s", standby, before)
	}
	return fmt.Errorf("%w: %s at %s. %s. `cyfr-hostd home remove %s` deletes it for good, and goes on with a removal that is not over", errStands, home, host, leads, home)
}

// leftAt is the home that was at host and is not all gone, or nothing.
func (n *Node) leftAt(host string) string {
	n.mu.RLock()
	defer n.mu.RUnlock()
	for id, home := range n.all {
		if home.row.Host == host && home.listed().State == store.Removed {
			return id
		}
	}
	return ""
}

// begins is a new home of that id at host that there is nothing of but its row,
// which written writes down, and that whoever makes it has aside.
func (n *Node) begins(id, host string, state store.State, written func(store.Home) error) (*Home, error) {
	row, err := n.gives(id, host)
	if err != nil {
		return nil, err
	}
	// One that is another node's is kept in the group's object storage.
	row.State, row.Replicated = state, state != store.Removed
	if err := written(row); err != nil {
		return nil, err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	n.last = row.UIDCyfrd
	home := n.add(row)
	home.aside = make(chan struct{})
	return home, nil
}

// gives is the row of a new home of that id at host, whose users no other has.
// They are its own for as long as nobody else makes one.
func (n *Node) gives(id, host string) (row store.Home, err error) {
	n.mu.RLock()
	defer n.mu.RUnlock()
	for _, home := range n.all {
		if home.row.Host == host {
			return row, fmt.Errorf("%s: %w", host, ErrNameTaken)
		}
	}
	row = store.Home{ID: id, Host: host, Folder: filepath.Join(n.Root, "homes", id)}
	row.UIDCyfrd, row.UIDTeller, err = n.Users.next(n.last, n.given, n.Known)
	return row, err
}

// discard takes away all there is of a home that is removed, as row has it, and with it
// what its programs keep on this machine where disks says so. Its row is last: nobody's
// word but this node's counts here for the home before, so whatever is kept under its id
// until then is what was to go, however often that is begun. What it had may be another's
// afterwards.
func (n *Node) discard(ctx context.Context, home *Home, row store.Home, disks bool) error {
	if err := n.Machine.Unmake(ctx, row, disks); err != nil {
		return err
	}
	if err := n.Rows.Remove(home.row.ID); err != nil {
		return err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	delete(n.all, home.row.ID)
	delete(n.given, home.row.UIDCyfrd)
	delete(n.given, home.row.UIDTeller)
	return nil
}

// Enter is a connection of the client's to the home at host. A home that is
// closed is woken for it, and one that drains is waited for and woken again.
// It is ErrUnknown where there is none, and a *Refused where it is not to be
// reached now, which has the home's id beside it.
func (n *Node) Enter(ctx context.Context, host string, client netip.Addr) (Visit, error) {
	n.mu.RLock()
	home := n.byHost[host]
	n.mu.RUnlock()
	if home == nil {
		return Visit{}, ErrUnknown
	}
	visit, err := home.enter(ctx, client)
	if err != nil {
		return Visit{Home: home.row.ID}, err
	}
	return visit, nil
}

// Named is the home of this node that the name leads to, and the state it is
// in, if it leads to one.
func (n *Node) Named(host string) (id string, state store.State, is bool) {
	n.mu.RLock()
	defer n.mu.RUnlock()
	home := n.byHost[host]
	if home == nil {
		return "", "", false
	}
	return home.row.ID, home.listed().State, true
}

func (n *Node) home(id string) (*Home, error) {
	n.mu.RLock()
	defer n.mu.RUnlock()
	if home := n.all[id]; home != nil {
		return home, nil
	}
	return nil, ErrNoID
}

// Found is a home by both it is known by: its id, and its hostname.
type Found struct{ ID, Host string }

// Find is the home that an operator names, by its id or by its hostname. A
// hostname has a dot in it or is no id, so the text is one of the two. It is
// ErrNoID or ErrUnknown where no home has it.
func (n *Node) Find(named string) (Found, error) {
	n.mu.RLock()
	defer n.mu.RUnlock()
	home, none := n.all[named], ErrNoID
	if !IsID(named) {
		home, none = n.byHost[named], ErrUnknown
	}
	if home == nil {
		return Found{}, none
	}
	return Found{home.row.ID, home.row.Host}, nil
}

// States is how many homes there are in each state, and how many of those
// that are closed stay shut until their operator opens them.
func (n *Node) States() (in map[store.State]int, reported int) {
	n.mu.RLock()
	defer n.mu.RUnlock()
	in = map[store.State]int{}
	for _, home := range n.all {
		listed := home.listed()
		in[listed.State]++
		if listed.Reported {
			reported++
		}
	}
	return in, reported
}

// Serves is whether the node opens homes for whoever asks: one that is no
// operator's command by itself, and has not begun to stop.
func (n *Node) Serves() bool { return !n.Alone && !n.stops() }

// Open opens the home for an operator, whatever it ended with before, and
// answers once it is open.
func (n *Node) Open(ctx context.Context, id string) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	return home.open(ctx)
}

// Close drains the home, and answers once no process of it is left. The next
// request opens it again. An end that was not clean is the error, and so is a
// home that cannot be written down as draining, which goes on as it was.
func (n *Node) Close(ctx context.Context, id string) error {
	home, err := n.home(id)
	if err != nil {
		return err
	}
	return home.close(ctx, false)
}

// stops is whether the node opens no home any more.
func (n *Node) stops() bool { return n.ending.Err() != nil }

// Stop closes every home at once, and opens none any more. What an operator
// has it do is over with that, and nothing of either is left. No home is left
// for what cannot be written down of it: the next node reads whatever was
// running as closed.
func (n *Node) Stop(ctx context.Context) error {
	n.mu.Lock()
	n.end()
	homes := slices.Collect(maps.Values(n.all))
	n.mu.Unlock()
	worked := make(chan struct{})
	go func() {
		n.work.Wait()
		close(worked)
	}()
	err := each(homes, func(home *Home) error { return home.close(ctx, true) })
	select {
	case <-worked:
		return err
	case <-ctx.Done():
		return errors.Join(err, fmt.Errorf("what an operator has the node do is not over: %w", ctx.Err()))
	}
}

// each does something with every home at once, and is every error of it.
func each(homes []*Home, do func(*Home) error) error {
	failed := make([]error, len(homes))
	var all sync.WaitGroup
	for i, home := range homes {
		all.Go(func() {
			if err := do(home); err != nil {
				failed[i] = fmt.Errorf("%s: %w", home.row.ID, err)
			}
		})
	}
	all.Wait()
	return errors.Join(failed...)
}

// shut is why the node opens no home, whoever asks.
func (n *Node) shut() *Refused {
	if n.Alone {
		return &Refused{"no cyfr-hostd serves the homes now", later}
	}
	if n.stops() {
		return &Refused{"the node is stopping", soon}
	}
	return nil
}

// place takes a place for one more home that has a process, if the node
// opens homes and has one left. The home gives it back.
func (n *Node) place() *Refused {
	if refused := n.shut(); refused != nil {
		return refused
	}
	select {
	case n.places <- struct{}{}:
		return nil
	default:
		return &Refused{"as many homes are open as this node has room for", 5 * soon}
	}
}
