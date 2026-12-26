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
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Rows are the homes as they are written down: hostd.db.
type Rows interface {
	Homes() ([]store.Home, error)
	Add(store.Home) error
	Move(id string, to store.State) error
	Opened(id, activation string) error
	Closed(id string, said store.Said) error
	Release(id string) error
	Remove(id string) error
}

// Machine is where the homes' folders and processes are.
type Machine interface {
	// Make makes all there is of a new home but its row, and Unmake takes it
	// away with what is in it.
	Make(context.Context, store.Home) error
	Unmake(context.Context, store.Home) error
	// Clear ends what an earlier node left running of the home, which has as
	// long as any home that drains to end by itself.
	Clear(context.Context, store.Home) error
	// Teller starts the home's teller, and Start its cyfrd.
	Teller(store.Home) (Program, error)
	Start(store.Home) (Process, error)
	// SetupLink and Declare have the home's cyfrd, while it is closed, make a
	// link that sets it up, and declare its restore, whose id is answered.
	SetupLink(context.Context, store.Home) (string, error)
	Declare(context.Context, store.Home) (string, error)
	// Usage is how many bytes the home's folders have on the disk, and Part
	// where they are.
	Usage(store.Home) (int64, error)
	Part(context.Context, store.Home) (Part, error)
}

// Program is a process of a home's, from its start until it is gone.
type Program interface {
	// Terminate asks it to end by itself, and Kill does not ask.
	Terminate()
	Kill()
	// Ended is closed once it is gone. From then on Exit is how, and Said the
	// last it wrote of itself, which is for its operator to read.
	Ended() <-chan struct{}
	Exit() control.Exit
	Said() string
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
	// Barred is a machine on which a restore is under way: every home is held
	// for its own to be declared, whatever its row says.
	Barred bool
	// Alone is a node that serves nobody, of an operator's command while no
	// other runs: no home opens by itself, or for a request.
	Alone bool
	Log   *slog.Logger
}

// The deadlines and the quiet a node has where nobody says otherwise.
const (
	WakeWithin  = 15 * time.Second
	DrainWithin = 40 * time.Second
	Quiet       = 10 * time.Minute
)

// ErrUnknown is of a hostname that no home of this node has.
var ErrUnknown = errors.New("no home has this name")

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

	// stopped is closed as the node stops.
	stopped chan struct{}
	// making is whoever makes a home, one at a time, which may take a while
	// that nobody else waits for.
	making chan struct{}

	mu     sync.RWMutex
	all    map[string]*Home // by id
	byHost map[string]*Home
	given  map[int]bool // the users that are some home's
}

// New is the node its rows tell of. Whatever an earlier one left running of a
// home is ended first, whatever its row says, and what was running then is
// closed: nobody has heard when it is next due, so it is due now. A home that
// is held stays so.
func New(ctx context.Context, config Config) (*Node, error) {
	if err := config.Users.Check(); err != nil {
		return nil, err
	}
	n := &Node{
		Config: config, places: make(chan struct{}, config.MostOpen), stopped: make(chan struct{}), making: make(chan struct{}, 1),
		all: map[string]*Home{}, byHost: map[string]*Home{}, given: map[int]bool{},
	}
	rows, err := n.Rows.Homes()
	if err != nil {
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
		h.due = sql.Null[int64]{V: now(), Valid: true}
		if err := h.node.Rows.Closed(h.row.ID, store.Said{NextWake: &h.due, Reported: h.reported}); err != nil {
			return err
		}
		h.state = state
	}
	if h.node.Barred && h.state == store.Closed {
		return h.to(RestoreBegun, h.written)
	}
	return nil
}

func (n *Node) add(row store.Home) {
	home := &Home{node: n, row: row, state: row.State, reported: row.Reported, due: row.NextWake}
	n.all[row.ID] = home
	n.given[row.UIDCyfrd], n.given[row.UIDTeller] = true, true
	// A home that was removed keeps its users for as long as it has a row, and
	// its name leads nowhere.
	if row.State != store.Removed {
		n.byHost[row.Host] = home
	}
}

// Create makes a new home at host, closed, and answers its id.
func (n *Node) Create(ctx context.Context, host string) (string, error) {
	if !IsName(host) {
		return "", fmt.Errorf("%q is not the name of a host, in lower case and with no port", host)
	}
	select {
	case n.making <- struct{}{}:
	case <-ctx.Done():
		return "", ctx.Err()
	}
	defer func() { <-n.making }()
	row, err := n.next(host)
	if err != nil {
		return "", err
	}
	// A home there is a row of has its folders.
	if err := n.Machine.Make(ctx, row); err != nil {
		return "", err
	}
	if err := n.Rows.Add(row); err != nil {
		return "", errors.Join(err, n.Machine.Unmake(context.WithoutCancel(ctx), row))
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	n.add(row)
	return row.ID, nil
}

// next is the row of a new home at host, which it is as long as no other is
// made.
func (n *Node) next(host string) (store.Home, error) {
	n.mu.RLock()
	defer n.mu.RUnlock()
	if n.stops() {
		return store.Home{}, errors.New("the node is stopping")
	}
	for _, home := range n.all {
		if home.row.Host == host {
			return store.Home{}, fmt.Errorf("%s: %w", host, store.ErrTaken)
		}
	}
	cyfrd, teller, err := n.Users.next(n.given, n.Known)
	if err != nil {
		return store.Home{}, err
	}
	id := newID()
	return store.Home{
		ID: id, Host: host, State: store.Closed, UIDCyfrd: cyfrd, UIDTeller: teller,
		Folder: filepath.Join(n.Root, "homes", id),
	}, nil
}

// Enter is a connection to the home at host. A home that is closed is woken
// for it, and one that drains is waited for and woken again.
// It is ErrUnknown where there is none, and a *Refused where it is not to be
// reached now, which has the home's id beside it.
func (n *Node) Enter(ctx context.Context, host string) (Visit, error) {
	n.mu.RLock()
	home := n.byHost[host]
	n.mu.RUnlock()
	if home == nil {
		return Visit{}, ErrUnknown
	}
	visit, err := home.enter(ctx)
	if err != nil {
		return Visit{Home: home.row.ID}, err
	}
	return visit, nil
}

// Has is whether the name leads to a home of this node, whatever has become
// of it.
func (n *Node) Has(host string) bool {
	n.mu.RLock()
	defer n.mu.RUnlock()
	return n.byHost[host] != nil
}

func (n *Node) home(id string) (*Home, error) {
	n.mu.RLock()
	defer n.mu.RUnlock()
	if home := n.all[id]; home != nil {
		return home, nil
	}
	return nil, ErrUnknown
}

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
func (n *Node) stops() bool {
	select {
	case <-n.stopped:
		return true
	default:
		return false
	}
}

// Stop closes every home at once, and opens none any more. No home is left
// for what cannot be written down of it: the next node reads whatever was
// running as closed.
func (n *Node) Stop(ctx context.Context) error {
	n.mu.Lock()
	if !n.stops() {
		close(n.stopped)
	}
	n.mu.Unlock()
	// One that is being made is made, or taken away again.
	n.making <- struct{}{}
	defer func() { <-n.making }()
	n.mu.RLock()
	homes := make([]*Home, 0, len(n.all))
	for _, home := range n.all {
		homes = append(homes, home)
	}
	n.mu.RUnlock()
	return each(homes, func(home *Home) error { return home.close(ctx, true) })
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
