// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/checkpoint"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/packview"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/retire"
	"github.com/cyfr/locus/keeper/internal/vm"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"golang.org/x/sys/unix"
)

// A stand-in for a person's VM and its guest's keeper: the host's half of
// every connection is real, and the guest answers each line as a guest
// keeper does, unless a test scripts otherwise (answer).

const fakeBoot = "0f1e2d3c-4b5a-4978-8796-a5b4c3d2e1f0"

// fakeVM is one booted VM.
type fakeVM struct {
	g      *fakeGuest
	boot   vmBoot
	pid    int
	bootID string
	done   chan struct{}
	once   sync.Once
	mu     sync.Mutex
	how    vm.Ended
	cause  cgroup.Cause
	used   uint64
	// cpu is its VMM's processor time, in microseconds, as its group's
	// reading says.
	cpu uint64
	// controls are its control connections' guest ends, each one's
	// reader running.
	controls []net.Conn
	// unacked leaves an asked end unacknowledged; asked is the bound it
	// was asked within. silent is a guest that never answers an asked end,
	// whose VMM is killed at that bound as vm.Machine.End kills one; stuck
	// is an end that does not end until its VMM is killed from outside.
	// onEnd, where set, runs as an asked end begins.
	unacked bool
	asked   time.Duration
	silent  bool
	stuck   bool
	onEnd   func()
	// deaf is a guest whose relay greets no further connection.
	deaf bool
	// killGate, where set, holds a kill until it closes.
	killGate chan struct{}
	// keepControls leaves its control connections standing at its end, as
	// a connection whose end is not yet seen; group is its VMM's group.
	keepControls bool
	group        *cgroup.Group
	// left is what its end could not clear.
	left error
	// memory is the guest's end of its memory's connection, whose lines
	// are holds', closed with the VM; plugged is what it has plugged beside
	// its boot's.
	memory  net.Conn
	holds   chan int
	plugged int
	// balloon is its balloon, filled and emptied as asked at once unless
	// lazy says it is not, and says is what its guest says of its memory,
	// new at each reading unless mute, which says again what it last did
	// (said); by did, each ask of the two, in order.
	balloon    vm.Balloon
	says, said vm.GuestMemory
	lazy, mute bool
	apiErr     error
	// keeps is what its balloon holds on to of what is asked back; plugsTo,
	// where set, is the most it plugs, keepsPlugged the least it has plugged,
	// and plugErr what a reading of that fails with.
	keeps                 uint64
	plugsTo, keepsPlugged int
	plugErr               error
	// onPlugged, where set, runs before each reading of what is plugged.
	onPlugged func()
	did       []string
	// looks counts its balloon's readings, and onInflate, where set, runs
	// before each ask of it.
	looks     int
	onInflate func(mib int)
	// streams are the connections its guest carries, by their token, "" the
	// control's; rests is its first process's rest under way, and on is what
	// is done before an ask of the VMM or of the rest is answered: an error
	// refuses it. The two of a resumed VM are the saved one's.
	streams map[string]*carried
	rests   *fakeRest
	on      func(what string) error
	// reaped says its VMM was to end with its guest saved, and onReap, where
	// set, runs before it does.
	reaped bool
	onReap func()
}

// carried is a guest's end of a connection, which counts what it carries.
type carried struct {
	net.Conn
	in, out atomic.Uint64
}

func (c *carried) Read(b []byte) (int, error) {
	n, err := c.Conn.Read(b)
	c.in.Add(uint64(n))
	return n, err
}

func (c *carried) Write(b []byte) (int, error) {
	n, err := c.Conn.Write(b)
	c.out.Add(uint64(n))
	return n, err
}

// fakeRest is a guest's rest: what its first process was asked, in order, and
// what it holds to of it.
type fakeRest struct {
	mu                   sync.Mutex
	id                   string
	stands, seeded, told bool
	asks                 []string
	seeds                []vm.RestAsk
	again                map[string]bool
}

// carry has the guest carry conn as the stream of token.
func (f *fakeVM) carry(token string, conn net.Conn) *carried {
	c := &carried{Conn: conn}
	f.mu.Lock()
	if f.streams == nil {
		f.streams = map[string]*carried{}
	}
	f.streams[token] = c
	f.mu.Unlock()
	return c
}

// carriesNo has the guest carry c no more.
func (f *fakeVM) carriesNo(token string, c *carried) {
	f.mu.Lock()
	if f.streams[token] == c {
		delete(f.streams, token)
	}
	f.mu.Unlock()
}

func (f *fakeVM) does(what string) error {
	f.mu.Lock()
	f.did = append(f.did, what)
	on := f.on
	f.mu.Unlock()
	if on != nil {
		return on(what)
	}
	return nil
}

func (f *fakeVM) Pause(context.Context) error { return f.does("pause") }

// Go has the guest go on, and what its host had connected to it ended where it
// was written since.
func (f *fakeVM) Go(context.Context) error { return f.does("go") }

// Snapshot writes the guest's name into its folder's two files, as its uid, and
// ends its connections, whose guest's half the guest keeps.
func (f *fakeVM) Snapshot(context.Context) error {
	err := f.does("snapshot")
	f.cutOff()
	for _, path := range []string{checkpoint.Memory(f.boot.Save), checkpoint.State(f.boot.Save)} {
		if werr := os.WriteFile(path, []byte(f.bootID), 0o600); werr != nil {
			return werr
		}
	}
	f.g.mu.Lock()
	if f.g.saved == nil {
		f.g.saved = map[string]*fakeVM{}
	}
	f.g.saved[f.bootID] = f
	f.g.mu.Unlock()
	return err
}

// cutOff ends every connection of the host's to the guest.
func (f *fakeVM) cutOff() {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, c := range f.streams {
		_ = c.Conn.Close()
	}
	if f.memory != nil {
		_ = f.memory.Close()
	}
}

func (f *fakeVM) Reap() {
	f.mu.Lock()
	f.reaped = true
	on := f.onReap
	f.mu.Unlock()
	if on != nil {
		on()
	}
	f.end(vm.EndSaved, cgroup.NotKilled)
}

// Rest answers as the guest's first process does.
func (f *fakeVM) Rest(time.Duration) (*vm.Rest, error) {
	if err := f.does("rest"); err != nil {
		return nil, err
	}
	host, guest := net.Pipe()
	go func() {
		defer guest.Close()
		lines := vm.NewRestReader(guest)
		for {
			q, err := vm.ReadRestAsk(lines)
			if err != nil {
				return
			}
			line, _ := json.Marshal(f.restAnswer(q))
			if _, err := guest.Write(append(line, '\n')); err != nil {
				return
			}
		}
	}()
	return vm.NewRest(host), nil
}

func (f *fakeVM) restAnswer(q vm.RestAsk) vm.RestAnswer {
	a := vm.RestAnswer{Ask: q.Ask, ID: q.ID}
	said := q.Ask
	if q.Again {
		said += " again"
	}
	r := f.rests
	r.mu.Lock()
	defer r.mu.Unlock()
	r.asks = append(r.asks, said)
	if err := f.does("rest " + said); err != nil {
		a.Refused = err.Error()
		return a
	}
	if q.Ask != vm.AskHold && q.ID != r.id {
		a.Refused, a.None = "that is no rest of this machine", true
		return a
	}
	// made waits, as a guest does, until the host has made its connections of
	// tokens again, and answers one it has not; r.mu is let go meanwhile.
	made := func(tokens ...string) (missing string, ok bool) {
		for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(time.Millisecond) {
			i := slices.IndexFunc(tokens, func(token string) bool { return !r.again[token] })
			if i < 0 {
				return "", true
			}
			if time.Now().After(deadline) {
				return tokens[i], false
			}
			r.mu.Unlock()
			time.Sleep(time.Millisecond)
			r.mu.Lock()
		}
	}
	switch q.Ask {
	case vm.AskHold:
		r.id, r.stands, r.seeded, r.told = q.ID, false, false, false
	case vm.AskStreams:
		f.mu.Lock()
		for token, c := range f.streams {
			a.Streams = append(a.Streams, vm.Stream{Token: token, In: c.in.Load(), Out: c.out.Load()})
		}
		f.mu.Unlock()
	case vm.AskStand:
		r.stands = true
		r.again = map[string]bool{}
		f.mu.Lock()
		for token := range f.streams {
			r.again[token] = false
		}
		f.mu.Unlock()
	case vm.AskSeed:
		r.seeds, r.seeded = append(r.seeds, q), true
		a.Drawn = bytes.Repeat([]byte{byte(len(r.seeds))}, vm.SeedBytes)
		a.Proof = vm.SeedProof(q.Entropy, q.ID, a.Drawn)
	case vm.AskTell:
		for _, token := range q.Over {
			delete(r.again, token)
			f.mu.Lock()
			if c := f.streams[token]; c != nil {
				_ = c.Conn.Close()
			}
			f.mu.Unlock()
		}
		_, again := made("")
		if r.told = r.stands && r.seeded && again; !r.told {
			a.Refused = "it is not seeded, or its control connection was not made again"
		}
	case vm.AskGo:
		if q.Again {
			if token, ok := made(slices.Collect(maps.Keys(r.again))...); !ok {
				a.Refused = fmt.Sprintf("the connection of %q was not made again", token)
				return a
			}
			if !r.told {
				a.Refused = "a machine resumed is seeded, and its keeper told what goes on, before its programs do"
				return a
			}
		}
		r.id, r.stands, r.seeded, r.told = "", false, false, false
	}
	return a
}

// madeAgain notes that the host made token's connection again while the guest
// stood, and says whether it did.
func (f *fakeVM) madeAgain(token string) bool {
	r := f.rests
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.stands {
		return false
	}
	r.again[token] = true
	return true
}

// Inflate has the balloon hold what it is asked, from what the guest has
// available.
func (f *fakeVM) Inflate(ctx context.Context, mib int) error {
	if err := ctx.Err(); err != nil {
		return fmt.Errorf("vm: /balloon: %w", err)
	}
	if f.onInflate != nil {
		f.onInflate(mib)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.did = append(f.did, fmt.Sprintf("balloon %d", mib))
	if f.apiErr != nil {
		return f.apiErr
	}
	f.balloon.TargetMiB = mib
	if !f.lazy {
		f.holdNow()
	}
	return nil
}

// holdNow has the balloon hold what it was last asked; f.mu is held.
func (f *fakeVM) holdNow() {
	want := max(uint64(f.balloon.TargetMiB)<<20, min(f.keeps, f.balloon.HeldBytes))
	f.says.Available += f.balloon.HeldBytes - want
	f.says.Free += f.balloon.HeldBytes - want
	f.balloon.HeldBytes = want
}

func (f *fakeVM) Balloon(ctx context.Context) (vm.Balloon, error) {
	if err := ctx.Err(); err != nil {
		return vm.Balloon{}, fmt.Errorf("vm: /balloon/statistics: %w", err)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.looks++
	if !f.mute {
		f.says.MinorFaults++
		f.said = f.says
	}
	b := f.balloon
	b.Guest = f.said
	return b, f.apiErr
}

// Plug plugs what it is asked at once.
func (f *fakeVM) Plug(ctx context.Context, mib int) error {
	if err := ctx.Err(); err != nil {
		return fmt.Errorf("vm: /hotplug/memory: %w", err)
	}
	if err := f.does(fmt.Sprintf("plug %d", mib)); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if !f.g.noPlug {
		f.plugged = mib
	}
	return nil
}

func (f *fakeVM) Plugged(ctx context.Context) (int, error) {
	if err := ctx.Err(); err != nil {
		return 0, fmt.Errorf("vm: /hotplug/memory: %w", err)
	}
	if f.onPlugged != nil {
		f.onPlugged()
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.g.slowPlug > 0 {
		f.g.slowPlug--
		return 0, nil
	}
	got := max(f.plugged, f.keepsPlugged)
	if f.plugsTo > 0 {
		got = min(got, f.plugsTo)
	}
	return got, f.plugErr
}

// ask has the guest ask to hold mib, as its first process does.
func (f *fakeVM) ask(t *testing.T, mib int) {
	t.Helper()
	f.mu.Lock()
	conn := f.memory
	f.mu.Unlock()
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	if _, err := conn.Write(vm.MemoryLine(mib)); err != nil {
		t.Fatalf("the guest's ask: %v", err)
	}
}

// may is the host's next line: what the machine may hold.
func (f *fakeVM) may(t *testing.T) int {
	t.Helper()
	select {
	case mib := <-f.holds:
		return mib
	case <-time.After(5 * time.Second):
		t.Fatal("the host did not say what the machine may hold")
		return 0
	}
}

func (f *fakeVM) ConnectWithin(left time.Duration) (*vm.Control, error) {
	select {
	case <-f.done:
		return nil, errors.New("the machine ended")
	default:
	}
	f.mu.Lock()
	deaf := f.deaf
	f.mu.Unlock()
	if deaf {
		return nil, errors.New("the guest's hello: i/o timeout")
	}
	host, guest := net.Pipe()
	f.mu.Lock()
	f.controls = append(f.controls, guest)
	bootID := f.bootID
	f.mu.Unlock()
	f.madeAgain("")
	go func() {
		hello, _ := json.Marshal(vm.Hello{V: vm.HelloVersion, Type: vm.HelloType, BootID: bootID})
		if _, err := guest.Write(append(hello, '\n')); err != nil {
			return
		}
		f.g.serve(f, f.carry("", guest))
	}()
	return vm.NewControl(host, time.Now().Add(left))
}

func (f *fakeVM) Dial(port uint32, within time.Duration) (net.Conn, error) {
	if port == vm.MemoryPort {
		host, guest := net.Pipe()
		f.mu.Lock()
		f.memory = guest
		f.mu.Unlock()
		go func() {
			lines := vm.NewMemoryLines(guest)
			for {
				mib, err := lines.Next()
				if err != nil {
					return
				}
				f.holds <- mib
			}
		}()
		return host, nil
	}
	if port != vm.AttachPort {
		return nil, fmt.Errorf("port %d", port)
	}
	f.g.mu.Lock()
	onDial := f.g.onDial
	f.g.mu.Unlock()
	if onDial != nil {
		onDial()
	}
	host, guest := net.Pipe()
	go f.g.attach(f, guest)
	return host, nil
}

// end ends the VM as its VMM's exit does.
func (f *fakeVM) end(how vm.Ended, cause cgroup.Cause) {
	f.once.Do(func() {
		f.mu.Lock()
		f.how, f.cause = how, cause
		controls := append([]net.Conn{}, f.controls...)
		if f.keepControls {
			controls = nil
		}
		if f.memory != nil {
			controls = append(controls, f.memory)
		}
		for token, c := range f.streams {
			if token != "" {
				controls = append(controls, c.Conn)
			}
		}
		f.mu.Unlock()
		for _, c := range controls {
			_ = c.Close()
		}
		close(f.done)
	})
}

func (f *fakeVM) Kill() {
	f.mu.Lock()
	gate := f.killGate
	f.mu.Unlock()
	if gate != nil {
		<-gate
	}
	f.end(vm.EndKilled, cgroup.NotKilled)
}

// End is acknowledged at once, unless the guest is told to leave its end
// unacknowledged: then the VMM is killed, as vm.Machine.End kills one past
// its bound (package vm's own tests), and the bound asked is kept.
func (f *fakeVM) End(within time.Duration) vm.Ended {
	f.mu.Lock()
	unacked, silent, stuck, onEnd := f.unacked, f.silent, f.stuck, f.onEnd
	f.asked = within
	f.mu.Unlock()
	if onEnd != nil {
		onEnd()
	}
	switch {
	case stuck:
		<-f.done
		return f.HowEnded()
	case silent:
		select {
		case <-f.done:
		case <-time.After(within):
			f.Kill()
		}
		return f.HowEnded()
	}
	if unacked {
		f.end(vm.EndKilled, cgroup.NotKilled)
	} else {
		f.end(vm.EndAcknowledged, cgroup.NotKilled)
	}
	return f.HowEnded()
}
func (f *fakeVM) Done() <-chan struct{} { return f.done }
func (f *fakeVM) HowEnded() vm.Ended {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.how
}
func (f *fakeVM) Status() (unix.WaitStatus, error) { return 0, nil }
func (f *fakeVM) Left() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.left
}
func (f *fakeVM) KilledFor() (cgroup.Cause, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.cause, nil
}
func (f *fakeVM) Group() *cgroup.Group {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.group
}
func (f *fakeVM) Used() (cgroup.Use, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return cgroup.Use{Bytes: f.used, CPUUsec: f.cpu}, nil
}
func (f *fakeVM) PID() int { return f.pid }

func (f *fakeVM) ended() bool {
	select {
	case <-f.done:
		return true
	default:
		return false
	}
}

// ceilingOf is the most memory, in bytes, k gives a person's VM.
func ceilingOf(k *vmKeeper) uint64 {
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	return uint64(k.s.machineCeiling(nil)) << 20
}

// fakeGuest is every VM's guest keeper of one test.
type fakeGuest struct {
	t  *testing.T
	mu sync.Mutex
	// vms are the VMs booted, in order.
	vms []*fakeVM
	// seen is every request the guests read, by type, in order.
	seen []map[string]any
	// answer, when set, answers a request in place of the guest keeper's
	// own: what it returns is written, nothing for nil, and ok false
	// leaves the request to the keeper's own answer.
	answer func(vm *fakeVM, req map[string]any) (lines []any, ok bool)
	// refuseBoot refuses every boot; bootRoute is what the route said.
	refuseBoot error
	routes     []vm.Network
	// spawns are the spawns live in every guest, by the guest's spawn id.
	spawns map[string]bool
	next   int
	// puts are the packs streams the guests took whole, by digest.
	puts map[string][]byte
	held map[string]bool
	part map[string]*bytes.Buffer
	// onDial, where set, runs before a dial of the attach port answers.
	onDial func()
	// noPlug is guests that plug nothing they are asked to.
	noPlug bool
	// slowPlug is how often what is plugged is read before any is there.
	slowPlug int
	// input, where set, is given each read of what the role sends a session,
	// whose streams then stay open.
	input chan []byte
	// saved are the guests written to a folder, by their boot's id, and boots
	// what each VMM was started with, in order.
	saved map[string]*fakeVM
	// attached are the tokens the host presented on the attach port.
	attached []string
}

func newFakeGuest(t *testing.T) *fakeGuest {
	return &fakeGuest{t: t, spawns: map[string]bool{}, puts: map[string][]byte{}, held: map[string]bool{},
		part: map[string]*bytes.Buffer{}}
}

// boot is the server's bootVM: it makes the VM's route through b.Route,
// with no descriptors, as the guard's fake takes none, and boots.
func (g *fakeGuest) boot(b vmBoot) (guestVM, error) {
	g.mu.Lock()
	refuse := g.refuseBoot
	n := len(g.vms) + 1
	g.mu.Unlock()
	// As vm.Start: a machine whose processes the keeper's reaper would not
	// hand their ends to is never started.
	if b.Start == nil {
		return nil, errors.New("vm: a machine needs its groups, a processor, 128 MiB, a device and a start")
	}
	network, err := b.Route(b.UID, nil, nil, nil, nil)
	if err != nil {
		return nil, err
	}
	if refuse != nil {
		return nil, refuse
	}
	f := &fakeVM{g: g, boot: b, pid: 9000 + n, bootID: fmt.Sprintf("%08d-4b5a-4978-8796-a5b4c3d2e1f0", n), done: make(chan struct{}),
		holds: make(chan int, 64), rests: &fakeRest{}}
	if b.Resume != "" {
		// It is the guest its files are of, whatever the keeper meant.
		raw, err := os.ReadFile(checkpoint.Memory(b.Resume))
		if err != nil {
			return nil, err
		}
		g.mu.Lock()
		of := g.saved[string(raw)]
		g.mu.Unlock()
		if of == nil {
			return nil, errors.New("the state does not load")
		}
		f.bootID, f.rests, f.plugged, f.balloon, f.on = of.bootID, of.rests, of.plugged, of.balloon, of.on
	}
	g.mu.Lock()
	g.vms = append(g.vms, f)
	g.routes = append(g.routes, network)
	g.mu.Unlock()
	return f, nil
}

func (g *fakeGuest) booted() []*fakeVM {
	g.mu.Lock()
	defer g.mu.Unlock()
	return append([]*fakeVM{}, g.vms...)
}

// requests is the type of every request the guests read, in order.
func (g *fakeGuest) requests() []string {
	g.mu.Lock()
	defer g.mu.Unlock()
	var types []string
	for _, r := range g.seen {
		types = append(types, r["type"].(string))
	}
	return types
}

// serve answers one control connection's lines as the guest keeper would.
func (g *fakeGuest) serve(f *fakeVM, conn net.Conn) {
	lines := protocol.NewLineReader(conn)
	var wmu sync.Mutex
	write := func(v any) {
		b, _ := json.Marshal(v)
		wmu.Lock()
		defer wmu.Unlock()
		_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		_, _ = conn.Write(append(b, '\n'))
	}
	for {
		line, _, err := lines.Next()
		if err != nil {
			return
		}
		// What the guest reads is a role's line to its keeper: it parses as one.
		if _, rerr := protocol.ParseRequest(line); rerr != nil {
			g.t.Errorf("the guest read a line its keeper refuses: %s: %s", line, rerr.Detail)
			continue
		}
		var req map[string]any
		_ = json.Unmarshal(line, &req)
		g.mu.Lock()
		g.seen = append(g.seen, req)
		answer := g.answer
		g.mu.Unlock()
		if answer != nil {
			if out, ok := answer(f, req); ok {
				for _, l := range out {
					write(l)
				}
				continue
			}
		}
		for _, l := range g.own(req) {
			write(l)
		}
	}
}

// own is the guest keeper's answer to req.
func (g *fakeGuest) own(req map[string]any) []any {
	id, _ := req["id"].(string)
	v := protocol.Version
	switch req["type"] {
	case protocol.TypePlace:
		return []any{protocol.NewPlaced(id, 384<<20)}
	case protocol.TypeHomeMake:
		return []any{protocol.NewHomeMade(id, 40001)}
	case protocol.TypePacksHold:
		g.mu.Lock()
		held := g.held[req["digest"].(string)]
		g.mu.Unlock()
		state := protocol.PacksMissing
		if held {
			state = protocol.PacksHeld
		}
		return []any{protocol.NewPacksReply(id, state)}
	case protocol.TypePacksPut:
		d := req["digest"].(string)
		data, _ := base64.StdEncoding.DecodeString(req["data"].(string))
		g.mu.Lock()
		defer g.mu.Unlock()
		if g.part[d] == nil {
			g.part[d] = &bytes.Buffer{}
		}
		g.part[d].Write(data)
		if req["last"] == true {
			g.puts[d] = g.part[d].Bytes()
			g.held[d] = true
			return []any{protocol.NewPacksReply(id, protocol.PacksHeld)}
		}
		return []any{protocol.NewPacksReply(id, protocol.PacksTaken)}
	case protocol.TypeSpawn:
		g.mu.Lock()
		g.next++
		spawnID := fmt.Sprintf("%032x", g.next)
		g.spawns[spawnID] = true
		g.mu.Unlock()
		return []any{protocol.NewSpawned(id, spawnID, 40001, 77)}
	case protocol.TypeRelease:
		spawnID := req["spawn_id"].(string)
		g.mu.Lock()
		live := g.spawns[spawnID]
		delete(g.spawns, spawnID)
		g.mu.Unlock()
		if !live {
			return []any{protocol.NewError("", spawnID, protocol.CodeUnknownSpawn)}
		}
		code := 0
		return []any{protocol.NewExited(spawnID, &code, nil, nil), protocol.NewReleased(spawnID)}
	case protocol.TypeHomeMeasure:
		return []any{protocol.NewHomeMeasured(id, 12345)}
	case protocol.TypeHomeReset:
		return []any{protocol.NewHomeMade(id, 40001)}
	case protocol.TypeHomeRetire:
		return []any{protocol.NewHomeRetired(id)}
	case protocol.TypeMeasure:
		return []any{protocol.NewMeasured(id, protocol.Whose{Kind: "program"}, protocol.Reading{Bytes: 90 << 20}, 0)}
	}
	_ = v
	return nil
}

// attach is the guest's half of one attach connection: the host's token,
// then the session's output and both streams' ends.
func (g *fakeGuest) attach(f *fakeVM, raw net.Conn) {
	defer raw.Close()
	conn := raw
	buf := make([]byte, frame.MaxPayload)
	stream, token, err := frame.Read(conn, buf)
	if err != nil || stream != frame.StreamAttach {
		return
	}
	g.mu.Lock()
	g.attached = append(g.attached, string(token))
	input := g.input
	g.mu.Unlock()
	c := f.carry(string(token), raw)
	defer f.carriesNo(string(token), c)
	conn = c
	f.madeAgain(string(token))
	for input != nil {
		n, err := conn.Read(buf)
		if err != nil {
			return
		}
		input <- append([]byte{}, buf[:n]...)
	}
	_ = frame.Write(conn, frame.StreamStdout, []byte("from the guest\n"))
	_ = frame.Write(conn, frame.StreamStdout, nil)
	_ = frame.Write(conn, frame.StreamStderr, nil)
}

// vmKeeper is a keeper that gives the wall, over a stand-in VM, with one
// kept role whose channel the test reads, its attach socket listening, and
// people's disks under a kept root of the test's own uid.
type vmKeeper struct {
	s       *server
	c       *client
	replies *protocol.LineReader
	guest   *fakeGuest
	guard   *fakeRouteGuard
	kept    *home.Kept
	attach  string
	ln      net.Listener
	// roleEnds are the role's halves of each session's streams, accepted.
	roleEnds chan net.Conn
	// most, where set, is the operator's ceiling on each person's sessions.
	most uint64
}

func newVMKeeper(t *testing.T) *vmKeeper {
	t.Helper()
	me, gid := os.Getuid(), os.Getgid()
	if me != gid {
		t.Skipf("a disk's image is its uid's and its group's, and this test's uid %d is not its gid %d", me, gid)
	}
	kept := &home.Kept{Root: t.TempDir(), First: me, Last: me}
	// The packs' store leaves its folders read only: they are opened again
	// before the root's removal.
	t.Cleanup(func() {
		_ = filepath.WalkDir(kept.Root, func(p string, d os.DirEntry, err error) error {
			if err == nil && d.IsDir() {
				_ = os.Chmod(p, 0o755)
			}
			return nil
		})
	})
	if err := os.Mkdir(filepath.Join(kept.Root, home.DisksDir), 0o700); err != nil {
		t.Fatal(err)
	}
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	ours, theirs := os.NewFile(uintptr(fds[0]), "channel"), os.NewFile(uintptr(fds[1]), "client-channel")
	t.Cleanup(func() { ours.Close(); theirs.Close() })
	g := newFakeGuest(t)
	fg := &fakeRouteGuard{conn: 1}
	s := &server{cfg: Config{Kept: kept}, log: logx.NewWriter(testLog(), "cyfr-locus", false),
		ledger: admission.New(testWork, false), keptOps: map[int]*sync.Mutex{}, waiters: map[int]*child{},
		spawns: map[string]*spawn{}, unremoved: map[*spawn]*removal{}, guard: fg, wall: true, imageDisks: true,
		bootVM: g.boot, rest: testWork, packs: packview.New(*kept),
		retiring: retiringPaths,
		exit:     func(code int) { t.Errorf("the keeper ended %d", code) }}
	reaping(t, s)
	c := testClient(ours, pool.Spec{Name: "backends", Reach: pool.ReachRouted}, Account{UID: me, GID: gid})
	c.role.spec.Kept = true
	c.role.spec.Name = "backends"
	c.role.groups = folderGroups(t, "backends")
	attach := filepath.Join(t.TempDir(), "attach.sock")
	ln, err := net.Listen("unix", attach)
	if err != nil {
		t.Fatal(err)
	}
	k := &vmKeeper{s: s, c: c, replies: protocol.NewLineReader(theirs), guest: g, guard: fg, kept: kept, attach: attach,
		ln: ln, roleEnds: make(chan net.Conn, 16)}
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			k.roleEnds <- conn
		}
	}()
	go s.writer(c, make(chan struct{}))
	saved := guestWait
	t.Cleanup(func() {
		// No VM's end runs on into the next test, which sets the same clock
		// and bounds: each is let go as the keeper's sweep lets it.
		eventually(t, "the test's VMs to be released", func() bool {
			for _, f := range g.booted() {
				f.Kill()
			}
			s.mu.Lock()
			for _, m := range s.vms {
				if sl, asleep := m.vm.(*sleeper); asleep {
					sl.Kill()
				}
			}
			s.mu.Unlock()
			s.retryClears()
			s.finishMachines()
			s.mu.Lock()
			defer s.mu.Unlock()
			for _, m := range s.vms {
				for ; m != nil; m = m.prev {
					if (m.booting || m.vm != nil) && !letGo(m) {
						return false
					}
				}
			}
			return true
		})
		guestWait = saved
		ln.Close()
	})
	return k
}

// letGo says whether the keeper let m go, or holds it for what its end
// left; the keeper's lock is held.
func letGo(m *machine) bool {
	select {
	case <-m.done:
		return true
	default:
		return m.left != nil
	}
}

// testLog is where a VM keeper's log goes: standard error with
// CYFR_TEST_LOG set, nowhere otherwise.
// retiringPaths stands in for `cyfr-locus retire` where every disk is the
// test's own uid, which a real retirement would end: it removes the paths
// alone, as the uid that owns them.
func retiringPaths(_ Account, paths []string, _ time.Duration) int {
	for _, p := range paths {
		if err := os.RemoveAll(p); err != nil {
			return retire.ExitResidue
		}
	}
	return retire.ExitClean
}

func testLog() io.Writer {
	if os.Getenv("CYFR_TEST_LOG") != "" {
		return os.Stderr
	}
	return io.Discard
}

// folderGroups is a role's groups in a tree of plain folders standing in
// for a cgroup namespace's root: the VM's group a stand-in VM never makes.
func folderGroups(t *testing.T, role string) *cgroup.Manager {
	t.Helper()
	root := t.TempDir()
	files := map[string]string{"cgroup.controllers": "cpu memory pids\n", "memory.max": "max\n", "cgroup.procs": ""}
	for name, body := range files {
		if err := os.WriteFile(filepath.Join(root, name), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	leaf := filepath.Join(root, "service", "keeper")
	if err := os.MkdirAll(leaf, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"memory.max", "memory.swap.max", "memory.oom.group", "cpu.max", "cgroup.procs"} {
		if err := os.WriteFile(filepath.Join(leaf, name), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	m, err := cgroup.Delegate(root, []byte("0::/\n"))
	if err != nil {
		t.Fatal(err)
	}
	tree, err := m.NewTree()
	if err != nil {
		t.Fatal(err)
	}
	groups, _, err := tree.Role(role, 0, false)
	if err != nil {
		t.Fatal(err)
	}
	return groups
}

// disk makes athanor's disk an image, its record and its file, as a
// home_make does.
func (k *vmKeeper) disk(t *testing.T, athanor string, homes ...string) {
	t.Helper()
	d := home.Disk{Athanor: athanor, Form: home.FormImage, UID: os.Getuid(), Homes: []string{}}
	for _, h := range homes {
		d = d.With(h)
	}
	if err := k.s.putDisk(d); err != nil {
		t.Fatal(err)
	}
	image, err := os.OpenFile(k.kept.ImagePath(athanor), os.O_CREATE|os.O_WRONLY, home.ImageMode)
	if err != nil {
		t.Fatal(err)
	}
	_ = image.Close()
	if err := os.Chmod(k.kept.ImagePath(athanor), home.ImageMode); err != nil {
		t.Fatal(err)
	}
}

// folderOf is the kept home of athanor's tests' sessions, by the id their home
// knows it by, and nameOf a part of an id that is no other athanor's.
func folderOf(athanor string) string {
	_, local := locushomes.Of(athanor)
	return "vlt_" + local + "1"
}

func nameOf(athanor string) string { return strings.ReplaceAll(athanor, "/", "-") }

// next reads the keeper's next line on the role's channel, within 20 s.
func (k *vmKeeper) next(t *testing.T) map[string]any {
	t.Helper()
	type read struct {
		line []byte
		err  error
	}
	got := make(chan read, 1)
	go func() {
		line, _, err := k.replies.Next()
		got <- read{line, err}
	}()
	select {
	case r := <-got:
		if r.err != nil {
			t.Fatalf("reading the channel: %v", r.err)
		}
		var m map[string]any
		if err := json.Unmarshal(r.line, &m); err != nil {
			t.Fatalf("reply %q: %v", r.line, err)
		}
		return m
	case <-time.After(20 * time.Second):
		t.Fatal("the keeper sent nothing within 20 s")
	}
	return nil
}

// expect reads the keeper's lines until one of type typ, by 20 s, and passes
// over the others.
func (k *vmKeeper) expect(t *testing.T, typ string) map[string]any {
	t.Helper()
	return k.expectEach(t, typ)[typ]
}

// expectEach reads the keeper's lines until one of each type came, in whatever
// order: of two that the keeper says each by itself either may be the first.
func (k *vmKeeper) expectEach(t *testing.T, types ...string) map[string]map[string]any {
	t.Helper()
	came := map[string]map[string]any{}
	for i := 0; i < 32; i++ {
		m := k.next(t)
		typ, _ := m["type"].(string)
		if slices.Contains(types, typ) && came[typ] == nil {
			came[typ] = m
		} else if typ == "error" {
			t.Fatalf("the keeper refused: %v", m)
		}
		if len(came) == len(types) {
			return came
		}
	}
	t.Fatalf("no %s among the keeper's lines", strings.Join(types, " and "))
	return nil
}

// place places a session of athanor's, answered placed.
func (k *vmKeeper) place(t *testing.T, id, athanor string) {
	t.Helper()
	req := &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: id, Kind: "program", Athanor: athanor, Subject: "mcp_" + id}
	if k.most > 0 {
		req.AthanorMax = &k.most
	}
	k.s.handle(k.c, req)
	if m := k.next(t); m["type"] != "placed" || m["id"] != id {
		t.Fatalf("the place answered %v", m)
	}
}

// spawnReq is a kept spawn of home in place, reaching hosts where given.
func (k *vmKeeper) spawnReq(id, place, home string, hosts []string) *protocol.Request {
	return &protocol.Request{V: protocol.Version, Type: protocol.TypeSpawn, ID: id, Place: place, Pool: "backends",
		Argv: []string{"/bin/true"}, Attach: &protocol.Attach{Path: k.attach, Token: strings.Repeat("a", 32) + id},
		HomeMode: protocol.HomeKept, Home: home, Hosts: hosts}
}

// session places and spawns one session of athanor's in home, and answers
// its spawn id and the role's half of its streams, read past the role's
// token.
func (k *vmKeeper) session(t *testing.T, id, athanor, home string, hosts []string) (string, net.Conn) {
	t.Helper()
	k.place(t, "p-"+id, athanor)
	k.s.handleSpawn(k.c, k.spawnReq(id, "p-"+id, home, hosts))
	m := k.next(t)
	if m["type"] != "spawned" {
		t.Fatalf("spawn %s answered %v", id, m)
	}
	var conn net.Conn
	select {
	case conn = <-k.roleEnds:
	case <-time.After(20 * time.Second):
		t.Fatalf("spawn %s's streams never reached the role", id)
	}
	buf := make([]byte, frame.MaxPayload)
	if stream, token, err := frame.Read(conn, buf); err != nil || stream != frame.StreamAttach || string(token) != strings.Repeat("a", 32)+id {
		t.Fatalf("spawn %s's role half opened with %d %q %v", id, stream, token, err)
	}
	return m["spawn_id"].(string), conn
}

// routeChanges are the reaches the guard was asked of the VM's route, in
// order, each with its hosts.
func (k *vmKeeper) routeChanges() []string {
	var out []string
	for _, c := range k.guard.taken() {
		if c.op == guard.TypeChange {
			out = append(out, fmt.Sprintf("%s%v", c.reach, c.hosts))
		}
	}
	return out
}

// vmEventually waits up to 20 s for cond.
func vmEventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("%s did not come within 20 s", what)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the keeper's own state
	}
}

// machineOfAthanor is the VM the keeper holds for athanor, nil for none.
func (k *vmKeeper) machineOfAthanor(athanor string) *machine {
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	return k.s.vms[athanor]
}

var _ = syscall.Getuid
