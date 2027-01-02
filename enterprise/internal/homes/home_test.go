// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// These tests are of a node whose rows and whose machine are in memory, on
// time that passes at once. What each did is written down in one order.

const host = "home.example"

// deeds are what the rows and the machine did.
type deeds struct {
	mu  sync.Mutex
	all []string
}

func (d *deeds) did(what string, args ...any) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.all = append(d.all, fmt.Sprintf(what, args...))
}

func (d *deeds) take() []string {
	d.mu.Lock()
	defer d.mu.Unlock()
	all := d.all
	d.all = nil
	return all
}

type rows struct {
	*deeds
	homes []store.Home
	// fails is what cannot be written, by how it begins, and during what is
	// done, once, while it is.
	fails  []string
	during map[string]func()
	// last is the first of the two users that were given last, and leased what
	// the home that closed last has of a lease.
	last   int
	leased int64
	// restoring is whether some of them are held of rows that were put back.
	restoring bool
}

func (r *rows) Restoring() (bool, error) { return r.restoring, nil }

// breaks has nothing be written that begins as one of these does.
func (r *rows) breaks(what ...string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.fails = what
}

func (r *rows) Homes() ([]store.Home, error) { return r.homes, nil }
func (r *rows) LastUser() (int, error)       { return r.last, nil }

func (r *rows) lease() int64 {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.leased
}

func (r *rows) Due(_ string, at sql.Null[int64]) error {
	if !at.Valid {
		return r.write("row not due")
	}
	return r.write(fmt.Sprintf("row due %d", at.V))
}

func (r *rows) write(what string) error {
	r.did("%s", what)
	r.mu.Lock()
	during := r.during[what]
	delete(r.during, what)
	broken := slices.ContainsFunc(r.fails, func(one string) bool { return strings.HasPrefix(what, one) })
	r.mu.Unlock()
	if during != nil {
		during()
	}
	if broken {
		return errors.New("the disk is full")
	}
	return nil
}

func (r *rows) Release(string) error { return r.write("row released") }
func (r *rows) Remove(string) error  { return r.write("row gone") }
func (r *rows) Delete(string) error  { return r.write("row removed") }
func (r *rows) Replicate(_ string, is bool) error {
	return r.write(fmt.Sprintf("row replicated %v", is))
}
func (r *rows) Add(home store.Home) error           { return r.write("add " + home.Host) }
func (r *rows) Move(_ string, to store.State) error { return r.write("row " + string(to)) }
func (r *rows) Declared(string) error               { return r.write("row declared") }
func (r *rows) LetsGo(string) error                 { return r.write("row let go") }
func (r *rows) Opened(_, activation string) error   { return r.write("row open " + activation) }
func (r *rows) Closed(_ string, to store.State, said store.Said) error {
	what := fmt.Sprintf("row %s %d", to, said.Generation)
	if said.NextWake != nil && said.NextWake.Valid {
		what += fmt.Sprintf(", due %d", said.NextWake.V)
	} else if said.NextWake != nil {
		what += ", not due"
	}
	if said.Reported {
		what += ", reported"
	}
	r.mu.Lock()
	r.leased = said.Leased
	r.mu.Unlock()
	return r.write(what)
}

type machine struct {
	*deeds
	// started is every process there was, and starts what each does by
	// itself, the last for all after it.
	started chan *fake
	starts  []func(*fake)
	fails   error
	// damaged is the home whose folders cannot be read.
	damaged string
	// slow is how long it takes to start one.
	slow time.Duration
	// here is who is at the home's socket.
	here atomic.Pointer[fake]
	// tells is what each teller does by itself, the last for all after it,
	// and nil where a test has no eye on them: they do as they are told.
	tells []func(*fake)
	// clears, asks and unmakes are what an operator's work comes to, or nil.
	clears  func(context.Context, store.Home) error
	asks    func(context.Context, store.Home) (string, error)
	unmakes func(context.Context) error
	// recalls has what the home keeps on other nodes be deleted, or is nil where that is
	// nothing.
	recalls func(store.Home) error
	// others is a home that is another node's by its claim.
	others bool
	// unmakesOf is told of each home that is taken away.
	unmakesOf func(store.Home)
	// stored is what object storage has of the home each time that is asked, or
	// nil where there is none.
	stored func() (Stored, error)
	// whose is what the home is by its claim, or nil where it is this node's.
	whose func(store.Home) (restored.Is, error)
	// lacks is a home that has no file here, and keeps one whose programs keep
	// something. free is how much room there is.
	lacks bool
	// aside is whether its file is out of the way, and not deleted yet.
	aside bool
	keeps func(closed bool) (bool, error)
	free  int64
	// custody is what the teller does as a home moves, or nil where it does it all.
	custody func(ctx context.Context, what string) error
}

func (m *machine) Free(string) (int64, error) { return m.free, nil }

func (m *machine) Programs(_ context.Context, _ store.Home, closed bool) (bool, error) {
	if m.keeps == nil {
		return false, nil
	}
	return m.keeps(closed)
}

func (m *machine) moves(ctx context.Context, what string) error {
	m.did("%s", what)
	if m.custody == nil {
		return nil
	}
	return m.custody(ctx, what)
}

func (m *machine) ImportKey(ctx context.Context, _ store.Home, transfer string) (Recipient, error) {
	return Recipient{"kid", "key"}, m.moves(ctx, "import-key "+transfer)
}

func (m *machine) Export(ctx context.Context, _ store.Home, transfer string, to Recipient) (Sealed, error) {
	return Sealed{store.Custody{Generation: 7, Revision: "first"}, []byte("sealed to " + to.KID)}, m.moves(ctx, "export "+transfer)
}

func (m *machine) Import(ctx context.Context, _ store.Home, transfer string, bundle []byte) (int64, error) {
	return 7, m.moves(ctx, "import "+transfer+" "+string(bundle))
}

func (m *machine) Custody(ctx context.Context, _ store.Home) (store.Custody, error) {
	return store.Custody{Generation: 7, Revision: "first"}, m.moves(ctx, "custody")
}

func (m *machine) Finishes(ctx context.Context, _ store.Home) (store.Custody, error) {
	return store.Custody{Generation: 9, Revision: "last"}, m.moves(ctx, "finishes")
}

func (m *machine) Follow(ctx context.Context, _ store.Home, heard func(store.Custody)) error {
	heard(store.Custody{Generation: 7, Revision: "first"})
	return m.moves(ctx, "follow")
}

func (m *machine) Awaits(ctx context.Context, _ store.Home, standby string, anew bool) (Recipient, error) {
	return Recipient{"kid", "key"}, m.moves(ctx, fmt.Sprintf("awaits %s %v", standby, anew))
}

func (m *machine) Receives(ctx context.Context, _ store.Home, standby string, bundle []byte, is store.Custody) error {
	return m.moves(ctx, fmt.Sprintf("receives %s %s %s", standby, bundle, is.Revision))
}

func (m *machine) Settles(store.Home) error { return m.moves(context.Background(), "settles") }

func (m *machine) Lacks(store.Home) bool { return m.lacks }

func (m *machine) Stored(context.Context, store.Home) (Stored, error) {
	if m.stored == nil {
		return Stored{}, errNoGroup
	}
	return m.stored()
}

// Whose is that the home is this node's, unless whose says otherwise.
func (m *machine) Whose(_ context.Context, home store.Home) (restored.Is, bool, error) {
	if m.whose == nil {
		return restored.Is{What: restored.Ours}, m.stored == nil, nil
	}
	is, err := m.whose(home)
	return is, false, err
}

func (m *machine) Empties(store.Home) error { m.did("empties"); return nil }

func (m *machine) SetsAside(store.Home) (bool, error) {
	if m.lacks {
		return false, nil
	}
	m.did("sets aside")
	m.lacks, m.aside = true, true
	return true, nil
}

func (m *machine) Returns(store.Home) error {
	if m.aside {
		m.did("returns")
		m.lacks, m.aside = false, false
	}
	return nil
}

func (m *machine) Drops(store.Home) error {
	if m.aside {
		m.did("drops")
		m.aside = false
	}
	return nil
}

func (m *machine) Make(_ context.Context, home store.Home) error {
	m.did("make %s %d %d", home.Folder[:len("/srv/homes/")], home.UIDCyfrd, home.UIDTeller)
	time.Sleep(m.slow)
	return m.fails
}

func (m *machine) Mends(store.Home) error { return nil }

func (m *machine) Unmake(ctx context.Context, home store.Home, disks bool) error {
	if disks {
		m.did("unmake, disks too")
	} else {
		m.did("unmake")
	}
	if m.unmakesOf != nil {
		m.unmakesOf(home)
	}
	if m.unmakes == nil {
		return nil
	}
	return m.unmakes(ctx)
}

func (m *machine) Recall(_ context.Context, home store.Home) (bool, error) {
	if m.recalls == nil {
		return !m.others, nil
	}
	m.did("recall")
	return !m.others, m.recalls(home)
}

func (m *machine) Clear(ctx context.Context, home store.Home) error {
	if m.clears == nil {
		return nil
	}
	return m.clears(ctx, home)
}

func (m *machine) ask(ctx context.Context, what string, home store.Home) (string, error) {
	m.did("%s", what)
	if m.asks == nil {
		return "", nil
	}
	return m.asks(ctx, home)
}

func (m *machine) SetupLink(ctx context.Context, home store.Home) (string, error) {
	return m.ask(ctx, "setup-link", home)
}

func (m *machine) Declare(ctx context.Context, home store.Home) (string, error) {
	return m.ask(ctx, "declare", home)
}

func (m *machine) Usage(home store.Home) (int64, error) {
	if home.ID == m.damaged {
		return 0, errors.New("the disk does not read")
	}
	return int64(len(home.ID)), nil
}
func (m *machine) Part(_ context.Context, home store.Home) (Part, error) {
	return Part{ID: home.ID, Host: home.Host}, nil
}

func (m *machine) Teller(store.Home) (Program, error) {
	p := &fake{deeds: new(deeds), ended: make(chan struct{}), told: make(chan struct{}, 16), killed: make(chan struct{})}
	if m.tells == nil {
		go func() {
			<-p.told
			p.ends(0)
		}()
		return p, nil
	}
	p.deeds, p.as = m.deeds, "teller "
	m.did("teller")
	does := m.tells[0]
	if len(m.tells) > 1 {
		m.tells = m.tells[1:]
	}
	if does == nil {
		return nil, errors.New("no such program")
	}
	go does(p)
	return p, nil
}

func (m *machine) Start(home store.Home, takeover string) (Process, error) {
	what := "start"
	if home.Replicated {
		what += " replicated"
	}
	if home.Standby != "" {
		what += ", " + home.Standby + " stands by"
	}
	if takeover != "" {
		what += ", in the place of " + takeover
	}
	m.did("%s", what)
	time.Sleep(m.slow)
	if m.fails != nil {
		return nil, m.fails
	}
	p := &fake{
		deeds: m.deeds, lines: make(chan control.Line, 16), ended: make(chan struct{}),
		answers: make(chan struct{}), told: make(chan struct{}, 16), killed: make(chan struct{}), machine: m,
	}
	m.here.Store(p)
	m.started <- p
	go m.starts[0](p)
	if len(m.starts) > 1 {
		m.starts = m.starts[1:]
	}
	return p, nil
}

// fake is a process that does what a test has it do.
type fake struct {
	*deeds
	// as is what it is, before what it did, if it is no cyfrd.
	as      string
	machine *machine
	lines   chan control.Line
	unheard error
	answers chan struct{}
	told    chan struct{}
	killed  chan struct{}
	ended   chan struct{}
	exit    control.Exit
	said    string
	left    error
	// away is a home that takes no connection.
	away atomic.Bool
	// dawdles has the node be long in looking, once.
	dawdles atomic.Bool
	// peer is the home's end of its last connection.
	peer atomic.Pointer[net.Conn]
	// dialed is what happens, once, to whoever is about to connect.
	dialed atomic.Pointer[func()]
}

func (p *fake) Lines() <-chan control.Line { return p.lines }
func (p *fake) Unheard() error             { return p.unheard }

// Ended is asked for each time the node looks at all there is of the home.
func (p *fake) Ended() <-chan struct{} {
	if p.dawdles.CompareAndSwap(true, false) {
		time.Sleep(2 * WakeWithin)
	}
	return p.ended
}
func (p *fake) Exit() control.Exit { return p.exit }
func (p *fake) Said() string       { return p.said }
func (p *fake) Left() error        { return p.left }

func (p *fake) Answers(ctx context.Context) error {
	select {
	case <-p.answers:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Dial connects by the home's socket, at which there may be another by now.
func (p *fake) Dial(context.Context) (net.Conn, error) {
	if dialed := p.dialed.Swap(nil); dialed != nil {
		(*dialed)()
	}
	there := p.machine.here.Load()
	select {
	case <-there.ended:
		return nil, errors.New("nobody is there")
	default:
	}
	if there.away.Load() {
		return nil, errors.New("nobody lets it in")
	}
	ours, theirs := net.Pipe()
	there.peer.Store(&theirs)
	return ours, nil
}

func (p *fake) Terminate() {
	p.did("%sterminate", p.as)
	p.told <- struct{}{}
}

func (p *fake) Kill() {
	p.did("%skill", p.as)
	close(p.killed)
}

func (p *fake) says(kind control.Kind) { p.lines <- control.Line{Kind: kind} }

func (p *fake) ends(code int) {
	p.exit = control.Exit{Code: code}
	close(p.ended)
	if p.lines != nil {
		close(p.lines)
	}
}

// opens is ready, and answers.
func (p *fake) opens() {
	p.lines <- control.Line{Kind: control.Ready, Activation: "act"}
	close(p.answers)
}

// The lives a home may have.

// lives opens, rests and ends as it is told to.
func lives(p *fake) {
	p.opens()
	p.says(control.Idle)
	<-p.told
	p.lines <- control.Line{Kind: control.Exited, Generation: 7}
	p.ends(0)
}

// ends is over before it is ready.
func ends(code int) func(*fake) { return func(p *fake) { p.ends(code) } }

// deaf opens, and has to be killed.
func deaf(p *fake) {
	p.opens()
	p.says(control.Idle)
	p.dies()
}

func (p *fake) dies() {
	<-p.killed
	p.exit = control.Exit{Signal: syscall.SIGKILL}
	close(p.ended)
	close(p.lines)
}

// silent is never ready, and ends when it is told to.
func silent(p *fake) {
	<-p.told
	p.ends(0)
}

type bench struct {
	*testing.T
	*deeds
	node    *Node
	rows    *rows
	machine *machine
	home    *Home
	// log is what the node wrote down, to be read once it is still.
	log *strings.Builder
}

// on runs a test of a node with one home, whose process begins as starts
// has it, on time of its own. Nothing of it is left in the end.
func on(t *testing.T, test func(bench), starts ...func(*fake)) {
	t.Helper()
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed}}, starts...)
		test(b)
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
		if state := b.home.now(); state != store.Closed {
			t.Errorf("it is %s once the node has stopped", state)
		}
		if len(b.node.places) != 0 {
			t.Error("a home that is closed has a place")
		}
	})
}

func with(t *testing.T, homes []store.Home, starts ...func(*fake)) bench {
	t.Helper()
	return changed(t, homes, func(*Config, bench) {}, starts...)
}

// changed is with, of a node that change has be another.
func changed(t *testing.T, homes []store.Home, change func(*Config, bench), starts ...func(*fake)) bench {
	t.Helper()
	did := new(deeds)
	b := bench{
		T: t, deeds: did, rows: &rows{deeds: did, homes: homes, during: map[string]func(){}},
		machine: &machine{deeds: did, starts: starts, started: make(chan *fake, 100)}, log: new(strings.Builder),
	}
	config := Config{
		Root: "/srv", Rows: b.rows, Machine: b.machine, Users: Users{50000, 50003}, Known: func(int) bool { return false },
		MostOpen: 2, WakeWithin: WakeWithin, DrainWithin: DrainWithin, Quiet: Quiet, Log: slog.New(slog.NewTextHandler(b.log, nil)),
		Has: func(context.Context, store.Home, Had) error { return nil },
	}
	change(&config, b)
	var err error
	if b.node, err = New(t.Context(), config); err != nil {
		t.Fatal(err)
	}
	b.home = b.node.all["one"]
	return b
}

func (h *Home) now() store.State {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.state
}

// someone is the client that whoever comes to a home is.
var someone = netip.MustParseAddr("192.0.2.1")

func (b bench) enter() Visit {
	b.Helper()
	return b.enterAs(someone)
}

func (b bench) enterAs(client netip.Addr) Visit {
	b.Helper()
	visit, err := b.node.Enter(b.Context(), host, client)
	if err != nil {
		b.Error(err)
		return Visit{Leave: func() {}}
	}
	return visit
}

// refused is a request that is refused, and when it may come again.
func (b bench) refused() time.Duration {
	b.Helper()
	return b.refusedAs(someone)
}

func (b bench) refusedAs(client netip.Addr) time.Duration {
	b.Helper()
	_, err := b.node.Enter(b.Context(), host, client)
	var refused *Refused
	if !errors.As(err, &refused) {
		b.Errorf("it is not refused: %v", err)
		return 0
	}
	return refused.After
}

func (b bench) is(state store.State) {
	b.Helper()
	synctest.Wait()
	if is := b.home.now(); is != state {
		b.Fatalf("it is %s, and not %s", is, state)
	}
}

func (b bench) did(want ...string) {
	b.Helper()
	synctest.Wait()
	if did := b.take(); !slices.Equal(did, want) {
		b.Errorf("it did\n\t%s\nand not\n\t%s", strings.Join(did, "\n\t"), strings.Join(want, "\n\t"))
	}
}

// opened is did, of a home that opens and says when it is due: which of the
// two is written down first is anybody's guess.
func (b bench) opened(before []string, due string) {
	b.Helper()
	synctest.Wait()
	did := b.take()
	slices.Sort(did[min(len(did), len(before)):])
	want := append(slices.Clone(before), due, "row open act")
	slices.Sort(want[len(before):])
	if !slices.Equal(did, want) {
		b.Errorf("it did\n\t%s\nand not\n\t%s", strings.Join(did, "\n\t"), strings.Join(want, "\n\t"))
	}
}

func TestEachStateIsWrittenDownBeforeItIsActedOn(t *testing.T) {
	on(t, func(b bench) {
		visit := b.enter()
		b.is(store.Open)
		b.did("row waking", "start", "row open act")
		visit.Leave()
		if _, err := (*(<-b.machine.started).peer.Load()).Read(make([]byte, 1)); err != io.EOF {
			b.Errorf("who has left is connected still: %v", err)
		}
		time.Sleep(Quiet)
		b.is(store.Closed)
		b.did("row draining", "terminate", "row closed 7, not due")
	}, lives)
}

func TestAllWhoAskAtOnceWakeAHomeOnce(t *testing.T) {
	on(t, func(b bench) {
		visits := make(chan Visit)
		for range 100 {
			go func() { visits <- b.enter() }()
		}
		b.is(store.Waking)
		p := <-b.machine.started
		p.opens()
		for range 100 {
			(<-visits).Leave()
		}
		b.did("row waking", "start", "row open act")
	}, silent)
}

func TestAHomeIsOpenOnceItIsReadyAndAnswers(t *testing.T) {
	on(t, func(b bench) {
		go b.enter()
		b.is(store.Waking)
		p := <-b.machine.started
		time.Sleep(time.Second)
		p.lines <- control.Line{Kind: control.Ready, Activation: "act"}
		time.Sleep(time.Second)
		b.is(store.Waking)
		close(p.answers)
		b.is(store.Open)
	}, silent)
}

func TestAHomeThatIsNotOpenInTimeIsKilled(t *testing.T) {
	for what, start := range map[string]func(*fake){
		"it is never ready": (*fake).dies,
		"it never answers": func(p *fake) {
			p.lines <- control.Line{Kind: control.Ready, Activation: "act"}
			p.dies()
		},
	} {
		t.Run(what, func(t *testing.T) {
			on(t, func(b bench) {
				began := time.Now()
				// Everybody who waited is told, and to come back after the back-off.
				if after := b.refused(); after != time.Second || time.Since(began) != WakeWithin {
					b.Errorf("told to come back after %s, in %s", after, time.Since(began))
				}
				b.is(store.Closed)
				b.did("row waking", "start", "kill", "row closed 0")
			}, start)
		})
	}
}

func TestAHomeIsDrainedOnceItWasQuietForLongEnough(t *testing.T) {
	on(t, func(b bench) {
		visit := b.enter()
		p := <-b.machine.started
		// Whoever is connected keeps it open, idle or not.
		time.Sleep(3 * Quiet)
		b.is(store.Open)
		other := b.enter()
		visit.Leave()
		time.Sleep(3 * Quiet)
		b.is(store.Open)
		// Its own work does, with nobody there.
		p.says(control.Busy)
		synctest.Wait()
		other.Leave()
		time.Sleep(3 * Quiet)
		b.is(store.Open)
		// The quiet is counted from the last of both.
		p.says(control.Idle)
		time.Sleep(Quiet - time.Second)
		b.is(store.Open)
		b.enter().Leave()
		time.Sleep(Quiet - time.Second)
		b.is(store.Open)
		// A leave that comes twice is one.
		visit.Leave()
		visit.Leave()
		time.Sleep(time.Second)
		b.is(store.Closed)
	}, lives)
}

func TestAHomeThatNeverSaidItRestsIsNotDrainedForBeingQuiet(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		time.Sleep(24 * time.Hour)
		b.is(store.Open)
	}, func(p *fake) {
		p.opens()
		<-p.told
		p.ends(0)
	})
}

func TestWhoComesWhileAHomeDrainsHasItOpenedAgain(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		<-b.machine.started
		time.Sleep(Quiet)
		b.is(store.Draining)
		visits := make(chan Visit)
		for range 10 {
			go func() { visits <- b.enter() }()
		}
		time.Sleep(3 * time.Second)
		b.is(store.Draining)
		b.take()
		time.Sleep(2 * time.Second)
		for range 10 {
			(<-visits).Leave()
		}
		b.did("row closed 0, not due", "row waking", "start", "row open act")
	}, func(p *fake) {
		p.opens()
		p.says(control.Idle)
		<-p.told
		time.Sleep(5 * time.Second)
		p.ends(0)
	}, lives)
}

func TestAHomeThatDoesNotDrainInTimeIsKilledAndBacksOff(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		b.take()
		time.Sleep(Quiet)
		b.is(store.Draining)
		began := time.Now()
		// Who waits for it is told once it is gone.
		if after := b.refused(); after != time.Second || time.Since(began) != DrainWithin {
			b.Errorf("told to come back after %s, in %s", after, time.Since(began))
		}
		b.did("row draining", "terminate", "kill", "row closed 0, not due")
	}, deaf, lives)
}

// Each request is refused until the back-off is over, starts no process, and
// is told how long that is.
func TestAHomeThatFaultsIsStartedWhenAskedForAndLaterEachTime(t *testing.T) {
	for what, start := range map[string]func(*fake){
		"with 70": ends(70), "with a code nobody lists": ends(101), "by a signal": func(p *fake) {
			p.exit = control.Exit{Signal: syscall.SIGKILL}
			close(p.ended)
			close(p.lines)
		},
	} {
		t.Run(what, func(t *testing.T) {
			on(t, func(b bench) {
				for _, wait := range []time.Duration{1, 2, 4, 8, 16, 32, 60, 60} {
					wait *= time.Second
					if after := b.refused(); after != wait {
						b.Errorf("told to come back after %s, and not %s", after, wait)
					}
					b.did("row waking", "start", "row closed 0")
					time.Sleep(wait - time.Millisecond)
					if after := b.refused(); after != time.Millisecond {
						b.Errorf("told to come back after %s", after)
					}
					b.did()
					time.Sleep(time.Millisecond)
				}
				// Nobody asks, and nobody starts it.
				time.Sleep(24 * time.Hour)
				b.did()
			}, start)
		})
	}
}

func TestTheBackOffBeginsAnewAfterAHomeThatWasWell(t *testing.T) {
	stands := func(wait time.Duration, code int) func(*fake) {
		return func(p *fake) {
			p.opens()
			select {
			case <-time.After(wait):
				p.ends(code)
			case <-p.told:
				p.ends(0)
			}
		}
	}
	for what, well := range map[string]func(*fake){"it stood a minute": stands(time.Minute, 70), "it closed cleanly": stands(time.Second, 0)} {
		t.Run(what, func(t *testing.T) {
			on(t, func(b bench) {
				for _, wait := range []time.Duration{1, 2, 4} {
					if after := b.refused(); after != wait*time.Second {
						b.Errorf("told to come back after %s", after)
					}
					time.Sleep(wait * time.Second)
				}
				b.enter().Leave()
				time.Sleep(2 * time.Minute)
				if after := b.refused(); after > 2*time.Second {
					b.Errorf("told to come back after %s", after)
				}
			}, ends(70), ends(70), ends(70), well, ends(70))
		})
	}
}

func TestAHomeThatWasNotLetInIsTriedAgainByItself(t *testing.T) {
	on(t, func(b bench) {
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
		b.did("row waking", "start", "row closed 0")
		// Who asks meanwhile is told when, and starts nothing.
		time.Sleep(time.Second / 2)
		if after := b.refused(); after != time.Second/2 {
			b.Errorf("told to come back after %s", after)
		}
		b.did()
		// Nobody asks any more.
		time.Sleep(time.Second / 2)
		b.did("row waking", "start", "row closed 0")
		if after := b.refused(); after != 2*time.Second {
			b.Errorf("told to come back after %s", after)
		}
		time.Sleep(2 * time.Second)
		b.is(store.Open)
		b.did("row waking", "start", "row open act")
	}, ends(75), ends(75), lives)
	// An operator need not wait for that.
	on(t, func(b bench) {
		b.refused()
		if err := b.node.Open(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		time.Sleep(5 * time.Second)
		b.did("row waking", "start", "row closed 0", "row waking", "start", "row open act")
	}, ends(75), lives)
	// One who closes it is done with it.
	on(t, func(b bench) {
		b.refused()
		b.take()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		time.Sleep(time.Hour)
		b.did()
	}, ends(75))
	on(t, func(b bench) {
		go b.refused()
		b.is(store.Waking)
		if err := b.node.Close(b.Context(), "one"); err == nil {
			b.Error("it closed cleanly")
		}
		b.take()
		time.Sleep(time.Hour)
		b.did()
	}, func(p *fake) {
		<-p.told
		p.ends(75)
	})
}

// However often it is asked for, a home that cannot open is started as often
// as its back-off has it.
func TestRequestsForAHomeThatCannotOpenDoNotStartItEachTime(t *testing.T) {
	// Nor does one that ends with 0, where nobody told it to.
	for _, code := range []int{70, 75, 0} {
		on(t, func(b bench) {
			for range 6_000 {
				b.refused()
				time.Sleep(10 * time.Millisecond)
			}
			// At 0, 1, 3, 7, 15 and 31 s of the minute.
			if starts := len(b.machine.started); starts != 6 {
				b.Errorf("%d: it was started %d times in a minute", code, starts)
			}
		}, ends(code))
	}
}

// meanwhile has something begin while what is written, and not be over before
// it is.
func (b bench) meanwhile(what string, do func()) {
	b.rows.during[what] = func() {
		begun := make(chan struct{})
		go func() {
			close(begun)
			do()
		}()
		<-begun
		for range 1_000 {
			runtime.Gosched()
		}
	}
}

// Whoever closes the home, or stops the node, just as it is written down that
// it is to be tried again is heeded.
func TestAHomeThatIsClosedAsItEndsIsNotTriedAgain(t *testing.T) {
	for what, does := range map[string]func(bench) error{
		"it is closed":   func(b bench) error { return b.node.Close(b.Context(), "one") },
		"the node stops": func(b bench) error { return b.node.Stop(b.Context()) },
	} {
		t.Run(what, func(t *testing.T) {
			on(t, func(b bench) {
				done := make(chan struct{})
				b.meanwhile("row closed 0", func() {
					defer close(done)
					_ = does(b)
				})
				b.refused()
				<-done
				b.did("row waking", "start", "row closed 0")
				if b.home.again != nil {
					b.Error("it is to be tried again")
				}
				time.Sleep(time.Hour)
				b.did()
			}, ends(75))
		})
	}
	// Nor is one whose end could not be written at first.
	on(t, func(b bench) {
		b.rows.breaks("row closed")
		b.refused()
		if err := b.node.Close(b.Context(), "one"); !errors.Is(err, errUnwritten) {
			b.Errorf("it closed with %v", err)
		}
		b.rows.breaks()
		time.Sleep(time.Second)
		b.is(store.Closed)
		b.take()
		time.Sleep(time.Hour)
		b.did()
	}, ends(75))
}

func TestAHomeThatTriesAgainWaitsForAPlace(t *testing.T) {
	on(t, func(b bench) {
		b.refused()
		b.node.places <- struct{}{}
		b.node.places <- struct{}{}
		time.Sleep(10 * time.Second)
		b.is(store.Closed)
		<-b.node.places
		<-b.node.places
		time.Sleep(time.Second)
		b.is(store.Open)
	}, ends(75), lives)
}

func TestAHomeThatRefusesIsStartedByItsOperatorAlone(t *testing.T) {
	for _, code := range []int{76, 78} {
		on(t, func(b bench) {
			if after := b.refused(); after != time.Minute {
				b.Errorf("told to come back after %s", after)
			}
			b.did("row waking", "start", "row closed 0, reported")
			time.Sleep(24 * time.Hour)
			b.refused()
			b.did()
			// Not before it is written that it may.
			b.rows.breaks("row released")
			if err := b.node.Open(b.Context(), "one"); err == nil {
				b.Error("it was opened")
			}
			b.refused()
			b.did("row released")
			b.rows.breaks()
			if err := b.node.Open(b.Context(), "one"); err != nil {
				b.Error(err)
			}
			b.did("row released", "row waking", "start", "row open act")
			b.enter().Leave()
		}, ends(code), lives)
	}
	// Another node, of the same rows, knows it still.
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, Reported: true}}, lives)
		if after := b.refused(); after != time.Minute {
			t.Errorf("told to come back after %s", after)
		}
		b.did()
		if err := b.node.Open(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.did("row released", "row waking", "start", "row open act")
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

func TestAnOperatorNeedNotWaitForTheBackOff(t *testing.T) {
	on(t, func(b bench) {
		b.refused()
		if err := b.node.Open(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		b.is(store.Open)
	}, ends(70), lives)
}

// What a home says that is no line, and a pipe it closes and goes on, leave
// nobody to hear it: it is drained, and that is a fault of its.
func TestAHomeThatIsNotHeardAnyMoreIsDrained(t *testing.T) {
	garbled := errors.New("a status line that does not read")
	for what, one := range map[string]struct {
		unheard error
		within  time.Duration
	}{"it says what is no line": {garbled, 0}, "it closes its pipe": {nil, silentFor}} {
		t.Run(what, func(t *testing.T) {
			on(t, func(b bench) {
				b.enter().Leave()
				p := <-b.machine.started
				p.unheard = one.unheard
				p.says(control.Idle)
				synctest.Wait()
				b.take()
				close(p.lines)
				time.Sleep(one.within)
				b.did("row draining", "terminate")
				p.exit = control.Exit{Code: 0}
				close(p.ended)
				b.is(store.Closed)
				if after := b.refused(); after != time.Second {
					b.Errorf("told to come back after %s", after)
				}
			}, (*fake).opens, lives)
		})
	}
}

// Its pipe ends a moment before it does, and nothing is wrong with that.
func TestAHomeWhosePipeEndsWithItIsNotToldToEnd(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		p := <-b.machine.started
		b.take()
		close(p.lines)
		time.Sleep(silentFor / 2)
		p.exit = control.Exit{Code: 70}
		close(p.ended)
		b.is(store.Closed)
		b.did("row closed 0")
	}, (*fake).opens, lives)
}

// inHours is so many hours from now, as a home says when it is due.
func inHours(hours int) *int64 {
	at := time.Now().Add(time.Duration(hours) * time.Hour).UnixMilli()
	return &at
}

func TestWhatAHomeSaidLastIsHeardAfterItsEnd(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		p := <-b.machine.started
		b.take()
		due := inHours(5)
		p.exit = control.Exit{Code: 0}
		close(p.ended)
		p.lines <- control.Line{Kind: control.Idle, NextWake: due}
		p.lines <- control.Line{Kind: control.Exited, NextWake: due, Generation: 9}
		close(p.lines)
		b.is(store.Closed)
		// As it was heard, too, where that was before its end was seen.
		synctest.Wait()
		if did := b.take(); did[len(did)-1] != fmt.Sprintf("row closed 9, due %d", *due) || len(did) == 2 && did[0] != fmt.Sprintf("row due %d", *due) || len(did) > 2 {
			b.Errorf("it did %v", did)
		}
	}, (*fake).opens, lives)
}

// It may say so as often as it likes, and is written down as it says so, but
// for one that does so all the time.
func TestWhenAHomeIsDueIsWrittenDown(t *testing.T) {
	const never = -1
	due := func(hours int) *int64 {
		if hours == never {
			return nil
		}
		return inHours(hours)
	}
	for _, one := range []struct {
		why  string
		says []int
		exit int
		// open is what is written down while it is open, once.
		open int
	}{
		{"nothing is", []int{never}, never, 0},
		{"it is", []int{5, never, 6}, 6, 6},
		{"what it says last is what is so", []int{5}, 6, 5},
	} {
		t.Run(one.why, func(t *testing.T) {
			on(t, func(b bench) {
				exit := due(one.exit)
				want := "row closed 7, not due"
				if exit != nil {
					want = fmt.Sprintf("row closed 7, due %d", *exit)
				}
				b.enter().Leave()
				p := <-b.machine.started
				b.take()
				for range 100 {
					for _, hours := range one.says {
						p.says(control.Busy)
						p.lines <- control.Line{Kind: control.Idle, NextWake: due(hours)}
					}
				}
				// The first few times at once, and what it said last after a while.
				synctest.Wait()
				did := b.take()
				if one.open == 0 && len(did) != 0 || len(did) > savesAhead {
					b.Errorf("it did %v", did)
				}
				if one.open != 0 {
					at := *inHours(one.open)
					if len(did) == 0 || did[0] != fmt.Sprintf("row due %d", *inHours(one.says[0])) {
						b.Errorf("it did %v as it was said", did)
					}
					time.Sleep(saveEach)
					synctest.Wait()
					if did = append(did, b.take()...); did[len(did)-1] != fmt.Sprintf("row due %d", at) || len(did) > savesAhead+1 {
						b.Errorf("it did %v in all", did)
					}
					// Its operator is told while it is open.
					if listed := b.node.List(); listed[0].State != store.Open || listed[0].NextWake == nil || *listed[0].NextWake != at {
						b.Errorf("it is listed as %+v", listed)
					}
				}
				time.Sleep(Quiet)
				b.did("row draining", "terminate")
				p.lines <- control.Line{Kind: control.Exited, NextWake: exit, Generation: 7}
				// Hear the last line while the process is still there.
				if one.exit != one.open && one.open != 0 {
					b.did(fmt.Sprintf("row due %d", *exit))
				} else {
					b.did()
				}
				p.ends(0)
				b.did(want)
			}, (*fake).opens)
		})
	}
	// One that faults has said it all the same, if it did, and nothing where
	// it did not.
	on(t, func(b bench) {
		b.enter().Leave()
		at := *inHours(5)
		time.Sleep(time.Second)
		if did := b.take(); len(did) != 5 || !slices.Contains(did, fmt.Sprintf("row due %d", at)) || did[4] != fmt.Sprintf("row closed 0, due %d", at) {
			b.Errorf("it did %v", did)
		}
		b.refused()
		time.Sleep(time.Second)
		b.refused()
		b.did("row waking", "start", "row closed 0")
	}, func(p *fake) {
		p.opens()
		p.lines <- control.Line{Kind: control.Idle, NextWake: inHours(5)}
		time.Sleep(time.Second / 2)
		p.ends(70)
	}, ends(70))
}

// That a home is ready says nothing of when it is due, though it ends at that
// moment.
func TestAHomeThatEndsAsItIsReadyIsDueAsItWas(t *testing.T) {
	for range 40 { // Which is seen first then is anybody's guess.
		synctest.Test(t, func(t *testing.T) {
			b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, NextWake: due(time.Now().Add(time.Hour))}}, func(p *fake) {
				p.exit = control.Exit{Code: 70}
				close(p.ended)
				p.lines <- control.Line{Kind: control.Ready, Activation: "act"}
				close(p.lines)
			})
			b.refused()
			b.did("row waking", "start", "row closed 0")
			if listed := b.home.listed(); listed.NextWake == nil {
				t.Error("it is not due any more")
			}
			if err := b.node.Stop(t.Context()); err != nil {
				t.Error(err)
			}
		})
	}
}

func TestANodeOpensSoManyHomesAtOnceAndNoMore(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var all []store.Home
		for _, id := range []string{"one", "two", "six"} {
			all = append(all, store.Home{ID: id, Host: id + ".example", State: store.Closed})
		}
		b := with(t, all, lives)
		enter := func(id string) error {
			visit, err := b.node.Enter(t.Context(), id+".example", someone)
			if err == nil {
				visit.Leave()
			}
			return err
		}
		if err := errors.Join(enter("one"), enter("two"), enter("one")); err != nil {
			t.Fatal(err)
		}
		if err := enter("six"); !errors.As(err, new(*Refused)) {
			t.Errorf("a third home: %v", err)
		}
		// One that is closed has made room, once it is gone.
		if err := b.node.Close(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		if err := enter("six"); err != nil {
			t.Error(err)
		}
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
		if err := enter("one"); !errors.As(err, new(*Refused)) {
			t.Errorf("a home of a node that has stopped: %v", err)
		}
	})
}

// far is one of many clients, each at an address of its own.
func far(i int) netip.Addr { return netip.AddrFrom4([4]byte{198, 51, 100, byte(i)}) }

func TestAHomeIsGivenNoMoreConnectionsThanItTakes(t *testing.T) {
	on(t, func(b bench) {
		first := b.enterAs(far(0))
		for i := range mostVisits - 1 {
			defer b.enterAs(far(i % 100)).Leave()
		}
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
		first.Leave()
		b.enter().Leave()
	}, lives)
}

// Whoever asks for all that one client may at once leaves the home to others.
func TestOneClientHasAPartOfWhatAHomeIsAsked(t *testing.T) {
	for _, one := range []struct{ why, client, same, other string }{
		{"by IPv4", "192.0.2.1", "::ffff:192.0.2.1", "192.0.2.2"},
		{"by IPv6, whose network is its own", "2001:db8:0:1::1", "2001:db8:0:1:ffff::2", "2001:db8:0:2::1"},
	} {
		t.Run(one.why, func(t *testing.T) {
			on(t, func(b bench) {
				first := b.enterAs(netip.MustParseAddr(one.client))
				for range mostRequestsOfAClient - 1 {
					defer b.enterAs(netip.MustParseAddr(one.client)).Leave()
				}
				if after := b.refusedAs(netip.MustParseAddr(one.same)); after != time.Second {
					b.Errorf("told to come back after %s", after)
				}
				b.enterAs(netip.MustParseAddr(one.other)).Leave()
				first.Leave()
				b.enterAs(netip.MustParseAddr(one.same)).Leave()
			}, lives)
		})
	}
}

// Everybody of an office has the home open before them, and all of them are at
// one address: they may ask it for things still, and so may anybody else, even
// while the office asks for all that it may.
func TestAHomesWebSocketsLeaveRoomForWhatItIsAsked(t *testing.T) {
	on(t, func(b bench) {
		upgraded := func() (Visit, error) {
			visit := b.enter()
			return visit, visit.Upgrade()
		}
		first, err := upgraded()
		if err != nil {
			b.Fatal(err)
		}
		for range mostSockets - 1 {
			visit, err := upgraded()
			if err != nil {
				b.Fatal(err)
			}
			defer visit.Leave()
		}
		over, err := upgraded()
		var refused *Refused
		if !errors.As(err, &refused) || refused.After != time.Second {
			b.Errorf("one WebSocket more: %v", err)
		}
		over.Leave()
		for range mostRequestsOfAClient {
			defer b.enter().Leave()
		}
		for i := range mostVisits - mostSockets - mostRequestsOfAClient {
			defer b.enterAs(far(i)).Leave()
		}
		first.Leave()
		visit := b.enterAs(far(0))
		if err := visit.Upgrade(); err != nil {
			b.Error(err)
		}
		visit.Leave()
	}, lives)
}

func TestAHomeThatIsHeldIsNotOpened(t *testing.T) {
	for _, state := range []store.State{store.Barred, store.Moving, store.Standby} {
		synctest.Test(t, func(t *testing.T) {
			b := with(t, []store.Home{{ID: "one", Host: host, State: state}}, lives)
			if after := b.refused(); after <= 0 {
				t.Errorf("%s: told to come back after %s", state, after)
			}
			if err := b.node.Open(t.Context(), "one"); !errors.As(err, new(*Refused)) {
				t.Errorf("%s: an operator opened it: %v", state, err)
			}
			if err := errors.Join(b.node.Close(t.Context(), "one"), b.node.Stop(t.Context())); err != nil {
				t.Error(err)
			}
			b.is(state)
			b.did()
		})
	}
}

func TestANameThatLeadsNowhereIsUnknown(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Removed}}, lives)
		for _, name := range []string{host, "other.example", ""} {
			if _, err := b.node.Enter(t.Context(), name, someone); !errors.Is(err, ErrUnknown) {
				t.Errorf("%q: %v", name, err)
			}
		}
		if err := errors.Join(b.node.Open(t.Context(), "one"), b.node.Open(t.Context(), "two")); !errors.Is(err, ErrUnknown) {
			t.Errorf("it opened: %v", err)
		}
		b.did()
	})
}

func TestWhoGivesUpWaitingIsLetGo(t *testing.T) {
	on(t, func(b bench) {
		finish := make(chan struct{})
		b.machine.starts[0] = func(p *fake) {
			<-p.told
			<-finish
			p.ends(0)
		}
		enter, cancelEnter := context.WithTimeout(b.Context(), time.Second)
		defer cancelEnter()
		if _, err := b.node.Enter(enter, host, someone); !errors.Is(err, context.DeadlineExceeded) {
			b.Error(err)
		}
		// The home wakes all the same.
		b.is(store.Waking)
		within, cancelClose := context.WithTimeout(b.Context(), time.Second)
		defer cancelClose()
		if err := b.node.Close(within, "one"); !errors.Is(err, context.DeadlineExceeded) {
			b.Error(err)
		}
		b.did("row waking", "start", "terminate")
		close(finish)
		b.is(store.Closed)
	}, nil)
}

func TestAHomeThatIsClosedWhileItWakesIsToldAtOnce(t *testing.T) {
	on(t, func(b bench) {
		waits := make(chan time.Duration)
		go func() { waits <- b.refused() }()
		b.is(store.Waking)
		began := time.Now()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		if after := <-waits; after != time.Second || time.Since(began) != 0 {
			b.Errorf("told to come back after %s, in %s", after, time.Since(began))
		}
		b.did("row waking", "start", "terminate", "row closed 0")
	}, silent)
	// The signal may end one that does not listen for it yet.
	on(t, func(b bench) {
		go b.refused()
		b.is(store.Waking)
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		b.enter().Leave()
	}, func(p *fake) {
		<-p.told
		p.exit = control.Exit{Signal: syscall.SIGTERM}
		close(p.ended)
		close(p.lines)
	}, lives)
	// One that was open has listened, and has not done what it was told.
	on(t, func(b bench) {
		b.enter().Leave()
		if err := b.node.Close(b.Context(), "one"); err == nil {
			b.Error("it closed cleanly")
		}
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
	}, func(p *fake) {
		p.opens()
		<-p.told
		p.exit = control.Exit{Signal: syscall.SIGTERM}
		close(p.ended)
		close(p.lines)
	})
	// It has as long as any home that drains, and not what is left to wake.
	on(t, func(b bench) {
		go b.refused()
		b.is(store.Waking)
		time.Sleep(WakeWithin - time.Second)
		began := time.Now()
		if err := b.node.Close(b.Context(), "one"); err == nil || time.Since(began) != DrainWithin {
			b.Errorf("it closed with %v, in %s", err, time.Since(began))
		}
	}, (*fake).dies)
	// One that is ready a moment too late is not opened.
	on(t, func(b bench) {
		go b.refused()
		b.is(store.Waking)
		p := <-b.machine.started
		closed := make(chan error)
		go func() { closed <- b.node.Close(b.Context(), "one") }()
		synctest.Wait()
		p.opens()
		b.is(store.Waking)
		p.ends(0)
		if err := <-closed; err != nil {
			b.Error(err)
		}
	}, func(p *fake) {})
}

// The last one to leave is what begins the quiet of a home that rests.
func TestTheQuietBeginsAsTheLastOneLeaves(t *testing.T) {
	on(t, func(b bench) {
		visit := b.enter()
		time.Sleep(3 * Quiet)
		visit.Leave()
		time.Sleep(Quiet - time.Second)
		b.is(store.Open)
		time.Sleep(time.Second)
		b.is(store.Closed)
	}, lives)
}

// Whoever finds the door shut that was open a moment ago has asked nothing
// yet, and is not refused for it.
func TestWhoComesTooLateToAHomeThatEndsHasItOpenedAgain(t *testing.T) {
	shuts := func(p *fake) {
		p.opens()
		p.says(control.Idle)
		<-p.told
		p.away.Store(true)
		time.Sleep(5 * time.Second)
		p.ends(0)
	}
	on(t, func(b bench) {
		b.enter().Leave()
		p := <-b.machine.started
		closed := make(chan error)
		p.away.Store(true)
		visits := make(chan Visit)
		go func() { visits <- b.enter() }()
		synctest.Wait() // It has found the door shut, and nobody has said why.
		go func() { closed <- b.node.Close(b.Context(), "one") }()
		if err := <-closed; err != nil {
			b.Error(err)
		}
		(<-visits).Leave()
		if starts := len(b.machine.started); starts != 1 {
			b.Errorf("it was started %d times more", starts)
		}
	}, shuts, lives)
	// It ended by itself, and is started again later, as after any fault.
	on(t, func(b bench) {
		b.enter().Leave()
		p := <-b.machine.started
		p.away.Store(true)
		go func() {
			time.Sleep(time.Millisecond)
			p.ends(70)
		}()
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
	}, (*fake).opens)
	// It goes on, and takes nobody: nothing is won by waiting.
	on(t, func(b bench) {
		b.enter().Leave()
		(<-b.machine.started).away.Store(true)
		began := time.Now()
		if after := b.refused(); after != time.Second || time.Since(began) != time.Second || b.home.life.visits != 0 {
			b.Errorf("told to come back after %s, in %s, with %d visits", after, time.Since(began), b.home.life.visits)
		}
		within, done := context.WithTimeout(b.Context(), time.Millisecond)
		defer done()
		if _, err := b.node.Enter(within, host, someone); !errors.Is(err, context.DeadlineExceeded) {
			b.Error(err)
		}
	}, lives)
}

// late is the context of a request that is always a while in looking.
type late struct{ context.Context }

func (l late) Done() <-chan struct{} {
	time.Sleep(10 * time.Second)
	return l.Context.Done()
}

// A home that opens and is gone before whoever woke it is in does not have
// one request start it for ever.
func TestOneRequestStartsAHomeTwiceAtTheMost(t *testing.T) {
	flash := func(p *fake) {
		p.opens()
		time.Sleep(time.Second)
		p.ends(0)
	}
	on(t, func(b bench) {
		_, err := b.node.Enter(late{b.Context()}, host, someone)
		if starts := len(b.machine.started); !errors.As(err, new(*Refused)) || starts != 2 {
			b.Errorf("%v, after %d starts", err, starts)
		}
	}, flash, flash, lives)
	// Once is nothing: it is opened again for whoever missed it.
	on(t, func(b bench) {
		visit, err := b.node.Enter(late{b.Context()}, host, someone)
		if starts := len(b.machine.started); err != nil || starts != 2 {
			b.Fatalf("%v, after %d starts", err, starts)
		}
		visit.Leave()
	}, flash, lives)
}

func TestWhatCannotBeWrittenIsNotActedOn(t *testing.T) {
	// It is not started, and asking again and again is no way round that.
	on(t, func(b bench) {
		b.rows.breaks("row waking")
		for range 3 {
			if after := b.refused(); after != time.Second {
				b.Errorf("told to come back after %s", after)
			}
		}
		b.did("row waking")
		b.rows.breaks()
		time.Sleep(time.Second)
		b.enter().Leave()
	}, lives)
	// Nor is anybody let in.
	on(t, func(b bench) {
		b.rows.breaks("row open")
		b.refused()
		b.did("row waking", "start", "row open act", "terminate", "row closed 0")
		b.rows.breaks()
		time.Sleep(time.Second)
	}, func(p *fake) {
		p.opens()
		<-p.told
		p.ends(0)
	})
}

// An open home that cannot be written down as draining is not ended: neither
// by its operator, who is told, nor for being quiet.
func TestAHomeThatCannotBeWrittenAsDrainingGoesOn(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		b.take()
		b.rows.breaks("row draining")
		if err := b.node.Close(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), "disk is full") {
			b.Errorf("it closed with %v", err)
		}
		b.did("row draining")
		b.is(store.Open)
		b.enter().Leave()
		// Once in each quiet window, and not all the time.
		time.Sleep(3 * Quiet)
		b.did("row draining", "row draining", "row draining")
		b.is(store.Open)
		b.enter().Leave()
		b.rows.breaks()
		time.Sleep(Quiet)
		b.did("row draining", "terminate", "row closed 7, not due")
	}, lives)
}

// One that has ended is not started while hostd.db has it as it was.
func TestAHomeWhoseEndIsNotWrittenStaysShut(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		b.take()
		b.rows.breaks("row closed")
		if err := b.node.Close(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), "disk is full") {
			b.Errorf("it closed with %v", err)
		}
		if len(b.node.places) != 0 {
			b.Error("it has a place still")
		}
		for range 5 {
			if after := b.refused(); after != time.Second {
				b.Errorf("told to come back after %s", after)
			}
			if err := b.node.Open(b.Context(), "one"); !errors.Is(err, errUnwritten) {
				b.Errorf("its operator opened it: %v", err)
			}
			time.Sleep(time.Second)
		}
		if did := b.take(); slices.Contains(did, "start") || len(did) < 6 {
			b.Errorf("it did %v", did)
		}
		b.rows.breaks()
		time.Sleep(time.Second)
		b.is(store.Closed)
		b.take()
		b.enter().Leave()
		b.did("row waking", "start", "row open act")
	}, lives)
	// Who waits for it is told, whether it was open or not.
	on(t, func(b bench) {
		b.rows.breaks("row closed")
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
		b.rows.breaks()
		time.Sleep(time.Second)
		b.is(store.Closed)
	}, ends(0), lives)
}

// A node that stops leaves no home behind, whatever cannot be written of it.
func TestANodeThatStopsEndsWhatItCannotWriteOf(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed}}, lives)
		b.enter().Leave()
		b.take()
		b.rows.breaks("row draining", "row closed")
		if err := b.node.Stop(t.Context()); err == nil || !strings.Contains(err.Error(), "disk is full") {
			t.Errorf("it stopped with %v", err)
		}
		// Its end once as it came, and once more as the node stops.
		b.did("row draining", "terminate", "row closed 7, not due", "row closed 7, not due")
		time.Sleep(time.Hour)
		b.did()
	})
}

// A home may have ended a moment before the node stops, and not be written
// down as it did. Then that is made up for, or the node says that it was not.
func TestANodeThatStopsWritesDownWhatWasNotYet(t *testing.T) {
	for code, closed := range map[int]string{70: "row closed 0", 75: "row closed 0", 76: "row closed 0, reported", 78: "row closed 0, reported"} {
		for _, mended := range []bool{true, false} {
			synctest.Test(t, func(t *testing.T) {
				b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed}}, ends(code))
				b.rows.breaks("row closed")
				b.refused()
				b.did("row waking", "start", closed)
				if mended {
					b.rows.breaks()
				}
				err := b.node.Stop(t.Context())
				b.did(closed)
				if mended && err != nil || !mended && !errors.Is(err, errUnwritten) {
					t.Errorf("%d: it stopped with %v", code, err)
				}
				if mended {
					b.is(store.Closed)
				}
				time.Sleep(time.Hour)
				b.did()
			})
		}
	}
	// So does an operator who closes it, who need not wait for the next try.
	on(t, func(b bench) {
		b.rows.breaks("row closed")
		b.refused()
		b.rows.breaks()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Errorf("it closed with %v", err)
		}
		b.is(store.Closed)
		b.take()
		time.Sleep(time.Hour)
		b.did()
	}, ends(75))
}

// What a home says of being ready may come too late: when its time is up, or
// when it is told to end. It is not so much as written down then.
func TestAHomeThatIsReadyTooLateIsNeverOpen(t *testing.T) {
	ready := func(p *fake) { p.lines <- control.Line{Kind: control.Ready, Activation: "late"} }
	on(t, func(b bench) {
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
		b.did("row waking", "start", "kill", "row closed 0")
	}, func(p *fake) {
		ready(p)
		<-p.killed
		close(p.answers)
		time.Sleep(time.Second)
		p.exit = control.Exit{Signal: syscall.SIGKILL}
		close(p.ended)
		close(p.lines)
	}, lives)
	on(t, func(b bench) {
		waits := make(chan time.Duration)
		go func() { waits <- b.refused() }()
		b.is(store.Waking)
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		if after := <-waits; after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
		b.did("row waking", "start", "terminate", "row closed 0")
	}, func(p *fake) {
		ready(p)
		<-p.told
		close(p.answers)
		time.Sleep(time.Second)
		p.ends(0)
	})
	// Closed just as it is written down as open, it is open, and drains.
	on(t, func(b bench) {
		closed := make(chan error, 1)
		b.meanwhile("row open act", func() { closed <- b.node.Close(b.Context(), "one") })
		if visit, err := b.node.Enter(b.Context(), host, someone); err == nil {
			visit.Leave()
		}
		if err := <-closed; err != nil {
			b.Error(err)
		}
		if did := b.take(); !slices.Equal(did[:6], []string{"row waking", "start", "row open act", "row draining", "terminate", "row closed 7, not due"}) {
			b.Errorf("it did %v", did)
		}
	}, lives)
}

// The time a home has is counted from before it is started, and is up by the
// clock: neither a start that takes long nor a node that is late to look
// gives it more.
func TestAHomeHasNoMoreTimeThanItIsGiven(t *testing.T) {
	kept := func(b bench) {
		b.Helper()
		began := time.Now()
		b.refused()
		if did := b.take(); slices.ContainsFunc(did, func(one string) bool { return strings.HasPrefix(one, "row open") }) || !slices.Contains(did, "kill") {
			b.Errorf("it did %v, in %s", did, time.Since(began))
		}
		b.is(store.Closed)
	}
	ready := func(after time.Duration) func(*fake) {
		return func(p *fake) {
			p.lines <- control.Line{Kind: control.Ready, Activation: "act"}
			time.Sleep(after)
			close(p.answers)
			p.dies()
		}
	}
	// Its start took all of it, or more, and it is ready at once.
	for _, slow := range []time.Duration{WakeWithin, WakeWithin + time.Second, 10 * WakeWithin} {
		on(t, func(b bench) {
			b.machine.slow = slow
			kept(b)
			b.machine.slow = 0
		}, ready(0))
	}
	// It took most of it, and the home would be in time by itself.
	on(t, func(b bench) {
		b.machine.slow = WakeWithin - time.Second
		kept(b)
		b.machine.slow = 0
	}, ready(2*time.Second))
	// It says nothing: what its start took is not given back to it.
	on(t, func(b bench) {
		b.machine.slow = WakeWithin - time.Second
		began := time.Now()
		kept(b)
		if took := time.Since(began); took != WakeWithin {
			b.Errorf("it had %s", took)
		}
		b.machine.slow = 0
	}, (*fake).dies)
	// It answered in time, and the node looks when that is up. Which it sees
	// first then is anybody's guess, and makes no difference.
	for range 20 {
		on(t, kept, func(p *fake) {
			p.lines <- control.Line{Kind: control.Ready, Activation: "act"}
			// The node has heard that by now, and waits for what is next. That is
			// any line, after which it is long in looking again.
			time.Sleep(time.Millisecond)
			p.dawdles.Store(true)
			p.says(control.Busy)
			// It is at that by now, and the answer is there when it is through.
			time.Sleep(time.Millisecond)
			close(p.answers)
			p.dies()
		})
	}
	// A moment before, it is open.
	on(t, func(b bench) {
		b.machine.slow = WakeWithin - time.Second
		b.enter().Leave()
	}, func(p *fake) {
		time.Sleep(time.Second - time.Millisecond)
		lives(p)
	})
}

// The home's next opening is at the socket of the last. A request that found
// the last one open, and is held up before it connects, is not that one's.
func TestARequestThatIsHeldUpDoesNotReachTheHomeBeforeItIsOpen(t *testing.T) {
	for what, opens := range map[string]bool{"it opens": true, "it does not": false} {
		t.Run(what, func(t *testing.T) {
			on(t, func(b bench) {
				b.enter().Leave()
				first := <-b.machine.started
				held, goOn := make(chan struct{}), make(chan struct{})
				holds := func() {
					close(held)
					<-goOn
				}
				first.dialed.Store(&holds)
				type entered struct {
					visit Visit
					err   error
				}
				request := make(chan entered, 1)
				go func() {
					visit, err := b.node.Enter(b.Context(), host, someone)
					request <- entered{visit, err}
				}()
				<-held
				if err := b.node.Close(b.Context(), "one"); err != nil {
					b.Error(err)
				}
				go func() { _ = b.node.Open(b.Context(), "one") }()
				b.is(store.Waking)
				second := <-b.machine.started
				close(goOn)
				synctest.Wait()
				// It did get to the one that wakes, and has let go of it unasked.
				if peer := second.peer.Load(); peer == nil {
					b.Fatal("it did not get so far, and nothing was tested")
				} else if _, err := (*peer).Read(make([]byte, 1)); err != io.EOF {
					b.Errorf("the home that wakes is connected to: %v", err)
				}
				select {
				case got := <-request:
					b.Fatalf("it was let in while the home wakes: %+v", got)
				default:
				}
				if !opens {
					second.ends(0)
					if got := <-request; !errors.As(got.err, new(*Refused)) {
						b.Errorf("it was let in to a home that did not open: %v", got.err)
					}
					return
				}
				second.opens()
				got := <-request
				if got.err != nil {
					b.Fatal(got.err)
				}
				got.visit.Leave()
			}, lives, func(p *fake) {
				if opens {
					<-p.told
					p.ends(0)
				}
			})
		})
	}
}

// Held up for so long that the next opening is open too, it is a visit of
// that one, and keeps it open.
func TestARequestThatIsHeldUpIsAVisitOfTheHomeItReaches(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		held, goOn := make(chan struct{}), make(chan struct{})
		holds := func() {
			close(held)
			<-goOn
		}
		(<-b.machine.started).dialed.Store(&holds)
		request := make(chan Visit)
		go func() { request <- b.enter() }()
		<-held
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		b.enter().Leave()
		close(goOn)
		visit := <-request
		time.Sleep(3 * Quiet)
		b.is(store.Open)
		select {
		case <-visit.Over:
			b.Error("it is told that the home is gone")
		default:
		}
		visit.Leave()
		time.Sleep(Quiet)
		b.is(store.Closed)
	}, lives)
}

// Who was connected to the home before it was closed is nobody's visit when
// it opens again, however long they stay.
func TestAConnectionThatOutlivesItsHomeDoesNotKeepTheNextOpen(t *testing.T) {
	on(t, func(b bench) {
		stays := b.enter()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		select {
		case <-stays.Over:
		default:
			b.Error("it is not told that the home is gone")
		}
		b.enter().Leave()
		time.Sleep(Quiet)
		b.is(store.Closed)
		// Nor does it let the home be closed under somebody else by leaving.
		next := b.enter()
		stays.Leave()
		time.Sleep(3 * Quiet)
		b.is(store.Open)
		next.Leave()
		time.Sleep(Quiet)
		b.is(store.Closed)
	}, lives)
}

func TestAHomeThatDoesNotStartBacksOff(t *testing.T) {
	on(t, func(b bench) {
		b.machine.fails = errors.New("no such program")
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
		b.did("row waking", "start", "row closed 0")
		b.machine.fails = nil
		time.Sleep(time.Second)
		b.enter().Leave()
	}, lives)
}

func TestANewHomeHasItsRowBeforeItsFolders(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, nil, lives)
		id, err := b.node.Create(b.Context(), host)
		if err != nil {
			t.Fatal(err)
		}
		b.did("add "+host, "make /srv/homes/ 50000 50001", "row closed")
		if home := b.node.all[id]; home.row.Folder != "/srv/homes/"+id || home.now() != store.Closed {
			t.Errorf("it is %+v", home.row)
		}
		visit := b.enter()
		if visit.Home != id {
			t.Errorf("its name leads to %s", visit.Home)
		}
		visit.Leave()
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
		b.take()

		b = with(t, nil, lives)
		for _, name := range []string{"", "Home.example", "home.example:80"} {
			if _, err := b.node.Create(b.Context(), name); err == nil {
				t.Errorf("a home was made at %q", name)
			}
		}
		b.did()
		b.rows.breaks("add")
		if _, err := b.node.Create(b.Context(), host); err == nil {
			t.Error("a home was made that was not written down")
		}
		b.did("add " + host)
		b.rows.breaks()
		if _, err := b.node.Create(b.Context(), host); err != nil {
			t.Error(err)
		}
		if _, err := b.node.Create(b.Context(), host); !errors.Is(err, ErrNameTaken) || !strings.Contains(err.Error(), "another home has this name") {
			t.Errorf("two homes were made at one name: %v", err)
		}
		if _, err := b.node.Create(b.Context(), "other.example"); err != nil {
			t.Error(err)
		}
		b.did("add "+host, "make /srv/homes/ 50000 50001", "row closed", "add other.example", "make /srv/homes/ 50002 50003", "row closed")
		if _, err := b.node.Create(b.Context(), "third.example"); !errors.Is(err, errNoUsers) {
			t.Errorf("a home was made with no users left: %v", err)
		}
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
		if _, err := b.node.Create(b.Context(), "late.example"); err == nil {
			t.Error("a node that has stopped made a home")
		}
	})
}
