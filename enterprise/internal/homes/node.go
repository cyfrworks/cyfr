// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package homes is the homes of one node and the life of each: a request
// wakes one that is closed, one that is quiet for long enough is drained, and
// one that faults is started again later each time. Of a home it knows its
// name, its users and its folders, and of what is in it nothing.
package homes

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"path/filepath"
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
}

// Machine is where the homes' folders and processes are.
type Machine interface {
	// Make makes the folders of a new home, and Unmake takes them away.
	Make(store.Home) error
	Unmake(store.Home) error
	// Start starts the home's process.
	Start(store.Home) (Process, error)
}

// Process is the one process of a home, from its start until it is gone.
type Process interface {
	// Lines are what the home says. It is closed once the home says nothing
	// any more, which is a moment after it ended at the latest.
	Lines() <-chan control.Line
	// Unheard is why Lines was closed, and nil when the home just stopped. It
	// is to be asked once Lines is closed.
	Unheard() error
	// Answers returns nil once the home answers at its socket.
	Answers(context.Context) error
	Dial(context.Context) (net.Conn, error)
	// Terminate asks it to drain and end, and Kill does not ask.
	Terminate()
	Kill()
	// Ended is closed once it is gone, and Exit is how from then on.
	Ended() <-chan struct{}
	Exit() control.Exit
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

	mu     sync.RWMutex
	all    map[string]*Home // by id
	byHost map[string]*Home
	given  map[int]bool // the users that are some home's
}

// New is the node its rows tell of. A home that was running when they were
// written is closed.
func New(config Config) (*Node, error) {
	if err := config.Users.Check(); err != nil {
		return nil, err
	}
	n := &Node{
		Config: config, places: make(chan struct{}, config.MostOpen), stopped: make(chan struct{}),
		all: map[string]*Home{}, byHost: map[string]*Home{}, given: map[int]bool{},
	}
	rows, err := n.Rows.Homes()
	if err != nil {
		return nil, err
	}
	for _, row := range rows {
		if state := Restarted(row.State); state != row.State {
			if err := n.Rows.Move(row.ID, state); err != nil {
				return nil, err
			}
			row.State = state
		}
		n.add(row)
	}
	return n, nil
}

func (n *Node) add(row store.Home) {
	home := &Home{node: n, row: row, state: row.State, reported: row.Reported}
	n.all[row.ID] = home
	n.given[row.UIDCyfrd], n.given[row.UIDTeller] = true, true
	// A home that was removed keeps its users for as long as it has a row, and
	// its name leads nowhere.
	if row.State != store.Removed {
		n.byHost[row.Host] = home
	}
}

// Create makes a new home at host, closed, and answers its id.
func (n *Node) Create(host string) (string, error) {
	if !isName(host) {
		return "", fmt.Errorf("%q is not the name of a host, in lower case and with no port", host)
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.stops() {
		return "", errors.New("the node is stopping")
	}
	cyfrd, teller, err := n.Users.next(n.given, n.Known)
	if err != nil {
		return "", err
	}
	id := newID()
	row := store.Home{
		ID: id, Host: host, State: store.Closed, UIDCyfrd: cyfrd, UIDTeller: teller,
		Folder: filepath.Join(n.Root, "homes", id),
	}
	for _, home := range n.all {
		if home.row.Host == host {
			return "", fmt.Errorf("%s: %w", host, store.ErrTaken)
		}
	}
	// A home there is a row of has its folders.
	if err := n.Machine.Make(row); err != nil {
		return "", err
	}
	if err := n.Rows.Add(row); err != nil {
		return "", errors.Join(err, n.Machine.Unmake(row))
	}
	n.add(row)
	return id, nil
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
	homes := make([]*Home, 0, len(n.all))
	for _, home := range n.all {
		homes = append(homes, home)
	}
	n.mu.Unlock()
	failed := make([]error, len(homes))
	var all sync.WaitGroup
	for i, home := range homes {
		all.Go(func() {
			if err := home.close(ctx, true); err != nil {
				failed[i] = fmt.Errorf("%s: %w", home.row.ID, err)
			}
		})
	}
	all.Wait()
	return errors.Join(failed...)
}

// place takes a place for one more home that has a process, if the node
// opens homes and has one left. The home gives it back.
func (n *Node) place() *Refused {
	if n.stops() {
		return &Refused{"the node is stopping", soon}
	}
	select {
	case n.places <- struct{}{}:
		return nil
	default:
		return &Refused{"as many homes are open as this node has room for", 5 * soon}
	}
}
