// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/packview"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// A Go role's client of the keeper (package keeperclient), held against the
// keeper's own server: its channel read by serveChannel as serve reads a
// role's, its spawns made in their spaces, their relays the keeper's own,
// attaching to the client's socket. The cases a real keeper and relay
// cannot produce are keeperclient's own tests.

// clientLog keeps every line a client logs.
type clientLog struct {
	mu    sync.Mutex
	lines []string
}

func (l *clientLog) Warn(format string, args ...any) {
	l.add("warning: " + fmt.Sprintf(format, args...))
}
func (l *clientLog) Error(format string, args ...any) {
	l.add("error: " + fmt.Sprintf(format, args...))
}

func (l *clientLog) add(line string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lines = append(l.lines, line)
}

func (l *clientLog) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Join(l.lines, "\n")
}

// clientKeeper is a keeper under test serving a Go role's client.
type clientKeeper struct {
	*keeper
	client *keeperclient.Client
	log    *clientLog
	// served closes once serveChannel has returned.
	served chan struct{}
}

// newClientKeeper is boundedKeeper, or routedKeeper, whose client's channel is
// a keeperclient's: the role's attach directory is a private folder of the
// role's uid, as its run folder is, and its attach socket is the uid's, as
// the role's own process makes it, so the spawns' relays, which run as
// that uid, attach there.
func newClientKeeper(t *testing.T, routed bool) *clientKeeper {
	t.Helper()
	if routed {
		return clientKeeperOf(t, routedKeeper(t))
	}
	return clientKeeperOf(t, boundedKeeper(t))
}

// clientKeeperOf is k serving a Go role's client, as newClientKeeper's.
func clientKeeperOf(t *testing.T, k *keeper) *clientKeeper {
	t.Helper()
	boundAt(t, 64<<20)
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := unix.SetNonblock(fds[0], true); err != nil {
		t.Fatal(err)
	}
	_ = k.c.channel.Close()
	k.c.channel = os.NewFile(uintptr(fds[0]), "channel")
	theirs := os.NewFile(uintptr(fds[1]), "role-channel")
	channel, err := net.FileConn(theirs)
	theirs.Close()
	if err != nil {
		t.Fatal(err)
	}
	acct := k.c.role.account
	dir := filepath.Join(filepath.Dir(k.homes), "client")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chown(dir, acct.UID, acct.GID); err != nil {
		t.Fatal(err)
	}
	log := &clientLog{}
	client, err := keeperclient.New(channel, dir, log)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chown(filepath.Join(dir, keeperclient.AttachSocket), acct.UID, acct.GID); err != nil {
		t.Fatal(err)
	}
	ck := &clientKeeper{keeper: k, client: client, log: log, served: make(chan struct{})}
	go func() {
		k.s.serveChannel(k.c)
		close(ck.served)
	}()
	t.Cleanup(func() {
		client.Close()
		<-ck.served
	})
	return ck
}

// place places id for the client, of the kind its role may name.
func (ck *clientKeeper) place(t *testing.T, id string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if _, err := ck.client.Place(ctx, protocol.Request{ID: id, Kind: ck.kind()}); err != nil {
		t.Fatalf("place %s: %v", id, err)
	}
}

// spawn places id and asks for a spawn of `/bin/sh -c script` there in the
// runner pool, with env and, where control, a control channel.
func (ck *clientKeeper) spawn(t *testing.T, id, script string, env map[string]string, control bool) *keeperclient.Spawn {
	t.Helper()
	ck.place(t, id)
	sp, err := ck.client.Spawn(protocol.Request{Place: id, Pool: "runner", Argv: []string{"/bin/sh", "-c", script}, Env: env, Control: control})
	if err != nil {
		t.Fatalf("spawn %s: %v", id, err)
	}
	return sp
}

// hear is the spawn's next event within a bound sized for a loaded runner.
func hear(t *testing.T, sp *keeperclient.Spawn) keeperclient.Event {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	e, err := sp.Next(ctx)
	if err != nil {
		t.Fatalf("the spawn's next event: %v", err)
	}
	return e
}

// silent is whether the spawn says nothing more for a while: the client
// holds what the relay writes until its owner takes what it was told.
func silent(sp *keeperclient.Spawn, d time.Duration) (keeperclient.Event, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	defer cancel()
	e, err := sp.Next(ctx)
	return e, err != nil
}

// heard is every event of the spawn up to its last, each data event taken
// as its owner takes it, its data joined by stream.
type heard struct {
	kinds []keeperclient.EventKind
	data  map[byte][]byte
	first map[keeperclient.EventKind]keeperclient.Event
	// late are the streams whose data was heard out of the connection's
	// order: the control channel's after its end, the relay stream's after
	// its end, any stream's after the exit. The relay pumps each stream on
	// its own, so one stream's data may follow another's end.
	late []byte
}

func untilDone(t *testing.T, sp *keeperclient.Spawn) heard {
	t.Helper()
	h := heard{data: map[byte][]byte{}, first: map[keeperclient.EventKind]keeperclient.Event{}}
	for {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		e, err := sp.Next(ctx)
		cancel()
		if errors.Is(err, keeperclient.ErrSpawnDone) {
			return h
		}
		if err != nil {
			t.Fatalf("after %v: %v", h.kinds, err)
		}
		if e.Kind == keeperclient.EventData {
			_, exited := h.first[evExited]
			_, controlEnded := h.first[evControl]
			_, relayEnded := h.first[evRelay]
			if exited || e.Stream == frame.StreamControl && controlEnded || e.Stream == frame.StreamRelay && relayEnded {
				h.late = append(h.late, e.Stream)
			}
			h.data[e.Stream] = append(h.data[e.Stream], e.Data...)
			sp.Taken()
			if len(h.kinds) > 0 && h.kinds[len(h.kinds)-1] == keeperclient.EventData {
				continue
			}
		}
		h.kinds = append(h.kinds, e.Kind)
		if _, ok := h.first[e.Kind]; !ok {
			h.first[e.Kind] = e
		}
	}
}

// before is whether a was heard, and b, and every a before the first b.
func (h heard) before(a, b keeperclient.EventKind) bool {
	last := slices.Index(h.kinds, b)
	for i, k := range h.kinds {
		if k == a && (last < 0 || i > last) {
			return false
		}
	}
	return slices.Contains(h.kinds, a) && last >= 0
}

// madeAnd is the spawn's first event of kind, answered once both it and
// the keeper's spawned event have been heard, in either order: the
// keeper's events and the relay's come each in its own order, joined as
// they arrive (keeperclient.EventKind). It answers too every other event
// heard up to and with that one, in order. Nothing is taken, so an owner
// that hears a data event still owes its word for it; any other event
// heard past the first of kind fails the test.
func madeAnd(t *testing.T, sp *keeperclient.Spawn, kind keeperclient.EventKind) (keeperclient.Event, []keeperclient.EventKind) {
	t.Helper()
	var got keeperclient.Event
	var others []keeperclient.EventKind
	made := false
	for !made || got.Kind != kind {
		e := hear(t, sp)
		switch {
		case e.Kind == evSpawned && !made:
			made = true
		case got.Kind == kind:
			t.Fatalf("heard %v after the first %v, before the spawn was made", e.Kind, kind)
		case e.Kind == kind:
			got = e
			others = append(others, e.Kind)
		default:
			others = append(others, e.Kind)
		}
	}
	return got, others
}

// closedThenGone is whether kinds are the control channel's and the relay
// stream's ends, in either order, as the relay's pumps send them, then the
// exit and the release.
func closedThenGone(kinds []keeperclient.EventKind) bool {
	return len(kinds) == 4 && slices.Contains(kinds[:2], evControl) && slices.Contains(kinds[:2], evRelay) &&
		kinds[2] == evExited && kinds[3] == evReleased
}

const (
	evSpawned  = keeperclient.EventSpawned
	evRefused  = keeperclient.EventRefused
	evAttached = keeperclient.EventAttached
	evData     = keeperclient.EventData
	evControl  = keeperclient.EventControlClosed
	evRelay    = keeperclient.EventRelayClosed
	evExited   = keeperclient.EventExited
	evReleased = keeperclient.EventReleased
	evLost     = keeperclient.EventChannelLost
)

// A runner's spawn asks for its control channel and its explicit
// environment in the runner pool: its owner hears it made, under a pooled
// uid, and its relay attached; control bytes written before the attach
// reach its fd 3 once it attaches; the relay stream, opened after them by
// the client, carries what the runner writes first on its fd 4, unasked,
// and then both ways; what it writes reaches the owner; then the ends of
// both streams, its exit and its release, last, each after what the
// connection carried.
func TestAGoRolesRunnerSpawnCarriesItsControlChannelAndRelay(t *testing.T) {
	ck := newClientKeeper(t, false)
	script := `IFS= read -r a <&3; printf 'control:%s:%s\n' "$a" "$RUNNER_SETTING" >&3; printf 'relay:first\n' >&4; ` +
		`IFS= read -r b <&4; printf 'relay:%s\n' "$b" >&4; printf out; exit 7`
	sp := ck.spawn(t, "s1", script, map[string]string{"RUNNER_SETTING": "given"}, true)
	wrote := make(chan error, 1)
	go func() { wrote <- sp.Write(context.Background(), frame.StreamControl, []byte("one\n")) }()
	// The runner's control line and its first relay line come in either
	// order: the relay's pumps race.
	var made keeperclient.Event
	attached := false
	got := map[byte]string{}
	for made.Kind == 0 || !attached || got[frame.StreamControl] != "control:one:given\n" || got[frame.StreamRelay] != "relay:first\n" {
		e := hear(t, sp)
		switch e.Kind {
		case evSpawned:
			made = e
		case evAttached:
			attached = true
		case evData:
			if e.Stream != frame.StreamControl && e.Stream != frame.StreamRelay {
				t.Fatalf("the runner's first bytes: %d %q", e.Stream, e.Data)
			}
			got[e.Stream] += string(e.Data)
			sp.Taken()
		default:
			t.Fatalf("heard %+v before the runner's first lines, after %q", e, got)
		}
	}
	if made.UID < testPoolFirst || made.UID > testPoolLast || made.PID <= 0 || made.SpawnID == "" || sp.SpawnID() != made.SpawnID {
		t.Fatalf("made %+v", made)
	}
	if err := <-wrote; err != nil {
		t.Fatalf("the control write held for the attach: %v", err)
	}
	if err := sp.Write(context.Background(), frame.StreamRelay, []byte("two\n")); err != nil {
		t.Fatal(err)
	}
	h := untilDone(t, sp)
	if got := string(h.data[frame.StreamRelay]); got != "relay:two\n" {
		t.Fatalf("the relay carried %q", got)
	}
	if got := string(h.data[frame.StreamStdout]); got != "out" {
		t.Fatalf("stdout carried %q", got)
	}
	if len(h.late) > 0 || !h.before(evControl, evExited) ||
		!h.before(evRelay, evExited) || !h.before(evExited, evReleased) || h.kinds[len(h.kinds)-1] != evReleased {
		t.Fatalf("heard %v, late on streams %v", h.kinds, h.late)
	}
	if exit := h.first[evExited].Exit; exit.Code == nil || *exit.Code != 7 || exit.Signal != nil {
		t.Fatalf("the exit %+v", exit)
	}
	if err := sp.Write(context.Background(), frame.StreamControl, []byte("late")); !errors.Is(err, keeperclient.ErrControlClosed) {
		t.Fatalf("a write to a released spawn: %v", err)
	}
}

// A spawn the keeper refuses before making anything of it is refused alone
// and gone; one refused once made is followed until the keeper's release;
// one the keeper would refuse as malformed is refused before it is sent,
// its refusal quoting no value.
func TestASpawnTheKeeperRefusesIsItsRefusal(t *testing.T) {
	ck := newClientKeeper(t, false)
	ck.place(t, "p1")
	sp, err := ck.client.Spawn(protocol.Request{Place: "p1", Pool: "absent", Argv: []string{"/bin/true"}, Control: true})
	if err != nil {
		t.Fatal(err)
	}
	if e := hear(t, sp); e.Kind != evRefused || e.Code != protocol.CodeUnknownPool || e.SpawnID != "" {
		t.Fatalf("heard %+v", e)
	}
	if h := untilDone(t, sp); len(h.kinds) != 0 {
		t.Fatalf("after its refusal, heard %v", h.kinds)
	}

	made := ck.spawn(t, "p2", "", nil, true)
	ck.place(t, "p3")
	sp, err = ck.client.Spawn(protocol.Request{Place: "p3", Pool: "runner", Argv: []string{"/nonexistent/command"}, Control: true})
	if err != nil {
		t.Fatal(err)
	}
	h := untilDone(t, sp)
	if h.kinds[len(h.kinds)-1] != evReleased || !slices.Contains(h.kinds, evRefused) || h.first[evRefused].Code != protocol.CodeExecFailed || h.first[evRefused].SpawnID == "" {
		t.Fatalf("a spawn refused once made: %v %+v", h.kinds, h.first[evRefused])
	}
	made.Release(0)
	untilDone(t, made)

	secret := "planted-" + randomHex(8)
	if _, err := ck.client.Spawn(protocol.Request{Place: "p4", Pool: "runner", Argv: []string{"/bin/true"}, Env: map[string]string{"PATH": secret}}); err == nil {
		t.Fatal("a spawn naming a reserved variable was sent")
	} else if !errors.As(err, new(*keeperclient.Unsendable)) || strings.Contains(err.Error(), secret) {
		t.Fatalf("its refusal: %v", err)
	}
}

// A release asked before the keeper made the spawn is sent once the keeper
// says it made it: the spawn, held at its route's admission, is released
// with no grace and retired.
func TestAReleaseAskedBeforeTheSpawnWasMadeFollowsItsSpawned(t *testing.T) {
	ck := newClientKeeper(t, true)
	sp, release := ck.heldSpawn(t, "s1", "exec sleep 600")
	sp.Release(0)
	for deadline := time.Now().Add(20 * time.Second); !admitted(ck.guard); {
		if time.Now().After(deadline) {
			t.Fatal("the spawn's admit did not arrive")
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll for the spawn's admit
	}
	if e, quiet := silent(sp, 200*time.Millisecond); !quiet {
		t.Fatalf("heard %+v while the spawn was held", e)
	}
	release()
	h := untilDone(t, sp)
	if h.kinds[0] != evSpawned && h.kinds[0] != evAttached || h.kinds[len(h.kinds)-1] != evReleased {
		t.Fatalf("heard %v", h.kinds)
	}
	if exit := h.first[evExited].Exit; exit.Signal == nil || *exit.Signal != "SIGKILL" {
		t.Fatalf("released with no grace, it ended %+v", exit)
	}
}

// admitted is whether the guard was asked to admit a spawn's route.
func admitted(g *fakeRouteGuard) bool {
	return slices.ContainsFunc(g.taken(), func(c routeCall) bool { return c.op == guard.TypeAdmit && c.reach == guard.ReachIsland })
}

// A relay's connection is read one frame ahead of what its owner took, and
// that one is handed on its word: what the runner writes past it waits in
// the socket and the relay until then, and reaches the owner whole and in
// order.
func TestARelaysConnectionIsReadOnlyOnItsOwnersWord(t *testing.T) {
	ck := newClientKeeper(t, false)
	const total = 4 << 20
	sp := ck.spawn(t, "s1", fmt.Sprintf("head -c %d /dev/zero >&3", total), nil, true)
	first, _ := madeAnd(t, sp, evData)
	if len(first.Data) > frame.HeaderSize+frame.MaxPayload {
		t.Fatalf("one read carried %d bytes", len(first.Data))
	}
	if e, quiet := silent(sp, time.Second); !quiet {
		t.Fatalf("heard %d %d bytes before the owner took the first read", e.Kind, len(e.Data))
	}
	sp.Taken()
	h := untilDone(t, sp)
	got := append(first.Data, h.data[frame.StreamControl]...)
	if len(got) != total || bytes.IndexFunc(got, func(r rune) bool { return r != 0 }) >= 0 {
		t.Fatalf("the owner took %d bytes of %d", len(got), total)
	}
	if h.kinds[len(h.kinds)-1] != evReleased || !h.before(evControl, evExited) {
		t.Fatalf("heard %v", h.kinds)
	}
}

// A runner that stops reading its control channel holds its relay, whose
// connection a write then waits on for the write bound: past it the
// connection is closed, the owner hears its control channel and relay
// stream end, and later writes are refused at once.
func TestARelayThatStopsReadingIsClosedAtTheWriteBound(t *testing.T) {
	ck := newClientKeeper(t, false)
	sp := ck.spawn(t, "s1", "exec sleep 600", nil, true)
	madeAnd(t, sp, evAttached)
	chunk := bytes.Repeat([]byte("x"), frame.MaxPayload)
	var err error
	var took time.Duration
	for deadline := time.Now().Add(60 * time.Second); err == nil; {
		if time.Now().After(deadline) {
			t.Fatal("every write was taken")
		}
		began := time.Now()
		err = sp.Write(context.Background(), frame.StreamControl, chunk)
		took = time.Since(began)
	}
	if !errors.Is(err, os.ErrDeadlineExceeded) || took < keeperclient.WriteBound {
		t.Fatalf("the write failed after %v: %v", took, err)
	}
	if a, b := hear(t, sp), hear(t, sp); a.Kind != evControl || b.Kind != evRelay {
		t.Fatalf("heard %d and %d", a.Kind, b.Kind)
	}
	if err := sp.Write(context.Background(), frame.StreamControl, []byte("more")); !errors.Is(err, keeperclient.ErrControlClosed) {
		t.Fatalf("a control write after the close: %v", err)
	}
	if err := sp.Write(context.Background(), frame.StreamRelay, []byte("more")); !errors.Is(err, keeperclient.ErrRelayClosed) {
		t.Fatalf("a relay write after the close: %v", err)
	}
	sp.Release(0)
	if h := untilDone(t, sp); !slices.Equal(h.kinds, []keeperclient.EventKind{evExited, evReleased}) {
		t.Fatalf("after the close, heard %v", h.kinds)
	}
}

// heldSpawn spawns script in the routed pool with the guard's admits held,
// so its relay cannot attach until release is called.
func (ck *clientKeeper) heldSpawn(t *testing.T, id, script string) (*keeperclient.Spawn, func()) {
	t.Helper()
	hold := make(chan struct{})
	ck.guard.mu.Lock()
	ck.guard.hold = hold
	ck.guard.mu.Unlock()
	var once sync.Once
	release := func() { once.Do(func() { close(hold) }) }
	t.Cleanup(release)
	return ck.spawn(t, id, script, nil, false), release
}

// At most four callers' writes wait for one connection, held before its
// relay attaches or handed to its writer: a fifth is refused at once. A
// write whose caller stopped waiting before its writer began it is never
// written.
func TestAFifthWriteWaitingForAConnectionIsRefusedAtOnce(t *testing.T) {
	ck := newClientKeeper(t, true)
	sp, release := ck.heldSpawn(t, "s1", `IFS= read -r line; printf '%s' "$line"`)
	gone, cancel := context.WithCancel(context.Background())
	cancel()
	for i := range keeperclient.MaxWaitingWrites {
		if err := sp.Write(gone, frame.StreamStdin, []byte(fmt.Sprintf("gone %d\n", i))); !errors.Is(err, context.Canceled) {
			t.Fatalf("a write whose caller had stopped waiting: %v", err)
		}
	}
	began := time.Now()
	if err := sp.Write(context.Background(), frame.StreamStdin, []byte("fifth\n")); !errors.Is(err, keeperclient.ErrBusy) {
		t.Fatalf("a fifth write: %v", err)
	}
	if waited := time.Since(began); waited > time.Second {
		t.Fatalf("the fifth write waited %v for its refusal", waited)
	}
	release()
	var err error
	for deadline := time.Now().Add(20 * time.Second); ; {
		if time.Now().After(deadline) {
			t.Fatalf("a write once the four were answered: %v", err)
		}
		if err = sp.Write(context.Background(), frame.StreamStdin, []byte("after\n")); !errors.Is(err, keeperclient.ErrBusy) {
			break
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll for the writer to answer the four gone callers
	}
	if err != nil {
		t.Fatal(err)
	}
	if got := string(untilDone(t, sp).data[frame.StreamStdout]); got != "after" {
		t.Fatalf("the spawn read %q", got)
	}
}

// A write made before the relay attaches is answered once the attached
// connection wrote it.
func TestAWriteBeforeTheAttachIsWrittenOnceItAttaches(t *testing.T) {
	ck := newClientKeeper(t, true)
	sp, release := ck.heldSpawn(t, "s1", `IFS= read -r line; printf '%s' "$line"`)
	wrote := make(chan error, 1)
	go func() { wrote <- sp.Write(context.Background(), frame.StreamStdin, []byte("held\n")) }()
	select {
	case err := <-wrote:
		t.Fatalf("a write before the attach was answered %v", err)
	case <-time.After(200 * time.Millisecond): // sleep-ok: the write is made within this, and its relay cannot attach before release
	}
	release()
	if err := <-wrote; err != nil {
		t.Fatalf("the write held for the attach: %v", err)
	}
	if got := string(untilDone(t, sp).data[frame.StreamStdout]); got != "held" {
		t.Fatalf("the spawn read %q", got)
	}
}

// When the keeper's channel is lost every caller still waiting is answered
// so, a place the keeper has not answered among them, and every spawn's
// owner hears it last: nothing more reaches anyone, and every later
// request is refused.
func TestTheKeepersChannelLostAnswersEveryCallerAndOwner(t *testing.T) {
	ck := newClientKeeper(t, false)
	sp := ck.spawn(t, "s1", "exec sleep 600", nil, true)
	madeAnd(t, sp, evAttached)
	// The keeper applies a place under its lock: held here, the place
	// sent is read and left unanswered.
	ck.s.mu.Lock()
	locked := true
	defer func() {
		if locked {
			ck.s.mu.Unlock()
		}
	}()
	waiting := make(chan error, 1)
	go func() {
		_, err := ck.client.Place(context.Background(), protocol.Request{ID: "p2", Kind: ck.kind()})
		waiting <- err
	}()
	select {
	case err := <-waiting:
		t.Fatalf("a place the keeper holds unread was answered %v", err)
	case <-time.After(200 * time.Millisecond): // sleep-ok: the place is sent within this; were it not, its send would find the channel lost, answered the same
	}
	_ = ck.c.channel.Close()
	select {
	case <-ck.client.Lost():
	case <-time.After(10 * time.Second):
		t.Fatal("the client is not lost")
	}
	select {
	case err := <-waiting:
		if !errors.Is(err, keeperclient.ErrChannelLost) {
			t.Fatalf("the waiting place was answered %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the waiting place was not answered")
	}
	if e := hear(t, sp); e.Kind != evLost {
		t.Fatalf("heard %+v", e)
	}
	if h := untilDone(t, sp); len(h.kinds) != 0 {
		t.Fatalf("after the loss, heard %v", h.kinds)
	}
	if _, err := ck.client.Ask(context.Background(), protocol.Request{Type: protocol.TypePool, Pool: "runner"}); !errors.Is(err, keeperclient.ErrChannelLost) {
		t.Fatalf("a request after the loss: %v", err)
	}
	ck.s.mu.Unlock()
	locked = false
	<-ck.served
}

// A line a runner wrote that the client had already read reaches its owner
// before the close a failed write finds: the runner writes its line and
// reads no more; the owner, having taken nothing, writes until a write
// fails at its bound, the line read by the client long before; and it
// hears everything it was told before the failure, the line among it,
// then the streams' end (21f6766e2's first case).
func TestARunnersLastLineReadBeforeAFailedWriteReachesItsOwnerFirst(t *testing.T) {
	ck := newClientKeeper(t, false)
	sp := ck.spawn(t, "s1", `printf 'complete\n' >&3; exec sleep 600`, nil, true)
	failed(t, sp)
	// The relay's attach and then the runner's line, the spawn made
	// anywhere beside them.
	line, relay := madeAnd(t, sp, evData)
	if !slices.Equal(relay, []keeperclient.EventKind{evAttached, evData}) || string(line.Data) != "complete\n" {
		t.Fatalf("before the close, heard %v and %q", relay, line.Data)
	}
	sp.Taken()
	sp.Release(0)
	if h := untilDone(t, sp); !closedThenGone(h.kinds) || len(h.data) != 0 {
		t.Fatalf("after the line, heard %v and %q", h.kinds, h.data)
	}
}

// What a runner wrote that was still unread in the socket when a write
// failed is lost with the connection, as when the runner dies before
// writing it: its owner owing its word for a first line, the runner writes
// one, which the client reads, and one behind it, which it does not, and
// reads no more; the owner's writes then fail at their bound, and it hears
// the line that was read and the close.
func TestARunnersLineUnreadWhenAWriteFailsIsLostWithTheConnection(t *testing.T) {
	ck := newClientKeeper(t, false)
	sp := ck.spawn(t, "s1", `printf first >&3; IFS= read -r go <&3; printf 'complete\n' >&3; sleep 1; printf 'behind\n' >&3; exec sleep 600`, nil, true)
	first, _ := madeAnd(t, sp, evData)
	if string(first.Data) != "first" {
		t.Fatalf("the runner's first bytes %q", first.Data)
	}
	if err := sp.Write(context.Background(), frame.StreamControl, []byte("go\n")); err != nil {
		t.Fatal(err)
	}
	failed(t, sp)
	sp.Taken()
	sp.Release(0)
	if h := untilDone(t, sp); h.kinds[0] != evData || !closedThenGone(h.kinds[1:]) || string(h.data[frame.StreamControl]) != "complete\n" {
		t.Fatalf("after the first line, heard %v and %q", h.kinds, h.data)
	}
}

// failed writes to the spawn's control channel, which its runner no longer
// reads, until a write fails at its bound.
func failed(t *testing.T, sp *keeperclient.Spawn) {
	t.Helper()
	chunk := bytes.Repeat([]byte("c"), frame.MaxPayload)
	for deadline := time.Now().Add(60 * time.Second); ; {
		if time.Now().After(deadline) {
			t.Fatal("every write was taken")
		}
		if err := sp.Write(context.Background(), frame.StreamControl, chunk); err != nil {
			if !errors.Is(err, os.ErrDeadlineExceeded) {
				t.Fatalf("the write failed otherwise than at its bound: %v", err)
			}
			return
		}
	}
}

// The keeper reports a spawn released once its relay has ended, so what
// the relay wrote is all on the connection: it reaches the owner in the
// wire's order without its word, before the release.
func TestARunnersLastFramesReachItsOwnerBeforeItsRelease(t *testing.T) {
	ck := newClientKeeper(t, false)
	sp := ck.spawn(t, "s1", `printf first >&3; IFS= read -r go <&3; printf last >&3; exit 0`, nil, true)
	first, _ := madeAnd(t, sp, evData)
	if err := sp.Write(context.Background(), frame.StreamControl, []byte("go\n")); err != nil {
		t.Fatal(err)
	}
	var kinds []keeperclient.EventKind
	var last []byte
	for len(kinds) == 0 || kinds[len(kinds)-1] != evReleased {
		e := hear(t, sp)
		kinds = append(kinds, e.Kind)
		last = append(last, e.Data...)
	}
	h := heard{kinds: kinds}
	if string(first.Data) != "first" || string(last) != "last" || !h.before(evData, evControl) || !closedThenGone(slices.DeleteFunc(kinds, func(k keeperclient.EventKind) bool { return k == evData })) {
		t.Fatalf("heard %q, then %v and %q", first.Data, kinds, last)
	}
}

// From a spawn's release asked, an owner that owes its word and takes
// nothing for the drain's bound loses what its connection had not read:
// the connection is closed, which the log says, so the relay can end and
// the keeper retire the spawn. It hears the one frame that was read behind
// what it owes for, and none of the rest.
func TestAnOwnerThatTakesNothingOnceTheEndBeganLosesWhatWasUnread(t *testing.T) {
	ck := newClientKeeper(t, false)
	sp := ck.spawn(t, "s1", "head -c 8388608 /dev/zero >&3; exec sleep 600", nil, true)
	owing := time.Now()
	madeAnd(t, sp, evData)
	sp.Release(0)
	var kinds []keeperclient.EventKind
	for len(kinds) == 0 || kinds[len(kinds)-1] != evReleased {
		kinds = append(kinds, hear(t, sp).Kind)
	}
	if kinds[0] != evData || !closedThenGone(kinds[1:]) {
		t.Fatalf("heard %v", kinds)
	}
	if took := time.Since(owing); took < keeperclient.DrainBound {
		t.Fatalf("released %v after the owner began to owe, within the drain's bound", took)
	}
	if !strings.Contains(ck.log.String(), "took nothing of what it was told") {
		t.Fatalf("the log: %s", ck.log)
	}
}

// No key or environment value leaves the client on an exit path: an
// attempt's keys planted in a held control write, a secret in a spawn's
// environment and in what it writes, through a refusal once made, a drain
// bound, a write's failure and the channel's loss, appear in no log line,
// error or formatted spawn.
func TestNoCredentialOnAGoRolesExitPaths(t *testing.T) {
	ck := newClientKeeper(t, false)
	key := randomHex(32)
	secret := "planted-" + randomHex(12)
	env := map[string]string{"RUNNER_PLANT": secret}
	var shown []string
	note := func(err error) {
		if err != nil {
			shown = append(shown, err.Error())
		}
	}

	ck.place(t, "p1")
	refused, err := ck.client.Spawn(protocol.Request{Place: "p1", Pool: "runner", Argv: []string{"/nonexistent/" + secret}, Env: env, Control: true})
	note(err)
	note(refused.Write(context.Background(), frame.StreamControl, []byte(`{"type":"assign","keys":{"call":"`+key+`"}}`+"\n")))
	for _, kind := range untilDone(t, refused).kinds {
		shown = append(shown, fmt.Sprint(kind))
	}

	held := ck.spawn(t, "p2", `printf '%s\n' "$RUNNER_PLANT" >&3; head -c 8388608 /dev/zero >&3; exec sleep 600`, env, true)
	note(held.Write(context.Background(), frame.StreamControl, []byte(`{"type":"assign","keys":{"call":"`+key+`"}}`+"\n")))
	for e := hear(t, held); e.Kind != evData; e = hear(t, held) {
	}
	held.Release(0)
	untilDone(t, held)

	stuck := ck.spawn(t, "p3", "exec sleep 600", env, true)
	for deadline := time.Now().Add(60 * time.Second); ; {
		if time.Now().After(deadline) {
			t.Fatal("every write was taken")
		}
		if err := stuck.Write(context.Background(), frame.StreamControl, []byte(key+secret)); err != nil {
			note(err)
			break
		}
	}
	_ = ck.c.channel.Close()
	<-ck.served
	untilDone(t, stuck)
	note(stuck.Write(context.Background(), frame.StreamControl, []byte(key)))
	_, err = ck.client.Ask(context.Background(), protocol.Request{Type: protocol.TypePool, Pool: "runner"})
	note(err)

	shown = append(shown, ck.log.String(), fmt.Sprintf("%v %+v %#v %v %+v %#v %v", refused, held, stuck, ck.client, ck.client, ck.client, ck.client.Cause()))
	for _, text := range shown {
		if strings.Contains(text, key) || strings.Contains(text, secret) {
			t.Fatalf("a key or a secret left the client: %s", text)
		}
	}
	if !strings.Contains(ck.log.String(), "took nothing") {
		t.Fatalf("the drain's bound was not reached: %s", ck.log)
	}
}

// lastLinesToAPromptOwner (Opus3's): a runner speaks, waits when old, then
// speaks twice more and exits; its owner takes each read at once but the
// second, which it holds 1.5 s. Every line reaches the owner, however long
// ago its first read was taken: the drain's clock counts from what is owed
// now.
func lastLinesToAPromptOwner(t *testing.T, old bool) {
	ck := newClientKeeper(t, false)
	wait := ""
	if old {
		wait = "sleep 6; "
	}
	sp := ck.spawn(t, "p1", `printf a >&3; `+wait+`printf b >&3; sleep 0.5; printf c >&3; exit 0`, nil, true)
	var data strings.Builder
	held := false
	for {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		e, err := sp.Next(ctx)
		cancel()
		if err != nil {
			break
		}
		if e.Kind == keeperclient.EventData {
			data.Write(e.Data)
			if strings.Contains(string(e.Data), "b") && !held {
				held = true
				time.Sleep(1500 * time.Millisecond) // sleep-ok: an owner that takes within 1.5 s
			}
			sp.Taken()
		}
	}
	if data.String() != "abc" || strings.Contains(ck.log.String(), "took nothing") {
		t.Fatalf("old=%t: the owner was told %q; the client's log: %s", old, data.String(), ck.log)
	}
}

func TestARunnersLastLinesReachAPromptOwnerAfterAFreshRead(t *testing.T) {
	lastLinesToAPromptOwner(t, false)
}

func TestARunnersLastLinesReachAPromptOwnerLongAfterItsFirstRead(t *testing.T) {
	lastLinesToAPromptOwner(t, true)
}

// A spawn whose environment is markup, which encoding/json would have
// written past the keeper's line bound, is written as it is, and the keeper
// answers it (Opus3's): no request waits on a reply that will not come.
func TestASpawnOfMuchMarkupIsAnsweredByTheKeeper(t *testing.T) {
	ck := newClientKeeper(t, false)
	ck.place(t, "p1")
	env := map[string]string{}
	for i := range 6 {
		env["V"+string(rune('A'+i))] = strings.Repeat("<", protocol.MaxValueBytes)
	}
	sp, err := ck.client.Spawn(protocol.Request{Place: "p1", Pool: "runner", Argv: []string{"/bin/true"}, Env: env, Control: true})
	if err != nil {
		t.Fatalf("a spawn of markup: %v", err)
	}
	if e := hear(t, sp); e.Kind != evSpawned && e.Kind != evAttached {
		t.Fatalf("heard %+v", e)
	}
	untilDone(t, sp)
}

// keptClientKeeper is keptKeeper serving a Go role's client, the role the
// image's backends role is: given homes, a person's packs and disks.
func keptClientKeeper(t *testing.T) *clientKeeper {
	t.Helper()
	ck := clientKeeperOf(t, keptKeeper(t))
	ck.s.packs = packview.New(*ck.s.cfg.Kept)
	return ck
}

// ask is the client's ask of req, answered within a bound sized for a
// loaded runner.
func (ck *clientKeeper) ask(t *testing.T, req protocol.Request) any {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	reply, err := ck.client.Ask(ctx, req)
	if err != nil {
		t.Fatalf("%s: %v", req.Type, err)
	}
	return reply
}

// A terminal spawn's process sees the size the client's Resize sets: the
// keeper sets the pseudo-terminal's size, the kernel signals the process
// group, and the process reads the size from its terminal.
func TestAResizeReachesATerminalsProcess(t *testing.T) {
	ck := newClientKeeper(t, true)
	ck.place(t, "t1")
	rows, cols := uint64(24), uint64(80)
	script := `trap 'stty size' WINCH; echo ready; while :; do sleep 0.1; done`
	sp, err := ck.client.Spawn(protocol.Request{Place: "t1", Pool: "runner", Argv: []string{"/bin/sh", "-c", script}, Pty: &protocol.PtySize{Rows: &rows, Cols: &cols}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { sp.Release(0) })
	// The keeper's word that it made the spawn may come after what the process
	// wrote, which has a connection of its own: nothing is asked of a spawn
	// before that word.
	made := false
	read := func(want string) {
		t.Helper()
		var got []byte
		for !made || !bytes.Contains(got, []byte(want)) {
			switch e := hear(t, sp); e.Kind {
			case keeperclient.EventSpawned:
				made = true
			case keeperclient.EventAttached:
			case keeperclient.EventData:
				got = append(got, e.Data...)
				sp.Taken()
			default:
				t.Fatalf("waiting for %q after %q, heard %+v", want, got, e)
			}
		}
	}
	read("ready")
	if err := sp.Resize(40, 100); err != nil {
		t.Fatal(err)
	}
	read("40 100")
}

// The home requests of the client's Ask reach the kept role's disks: a home
// made on its person's disk under the disk's uid, measured, listed, reset
// and retired.
func TestAHomeIsMadeMeasuredListedResetAndRetiredByAsk(t *testing.T) {
	ck := keptClientKeeper(t)
	id := "vlt_asked"
	made := ck.ask(t, protocol.Request{Type: protocol.TypeHomeMake, Home: id, Athanor: ck.athanorOf(id)})
	if m, ok := made.(protocol.HomeMade); !ok || m.UID != testKeptFirst {
		t.Fatalf("home_make answered %+v", made)
	}
	if err := os.WriteFile(filepath.Join(ck.keptPath(id), "kept"), bytes.Repeat([]byte("k"), 1<<16), 0o600); err != nil {
		t.Fatal(err)
	}
	if m, ok := ck.ask(t, protocol.Request{Type: protocol.TypeHomeMeasure, Home: id, Athanor: ck.athanorOf(id)}).(protocol.HomeMeasured); !ok || m.Bytes < 1<<16 {
		t.Fatalf("home_measure answered %+v", m)
	}
	if l, ok := ck.ask(t, protocol.Request{Type: protocol.TypeHomeList}).(protocol.Homes); !ok || !slices.Equal(l.Homes, []protocol.KeptHome{{Home: id, Athanor: ck.athanorOf(id)}}) || l.Next != "" {
		t.Fatalf("home_list answered %+v", l)
	}
	if r, ok := ck.ask(t, protocol.Request{Type: protocol.TypeHomeReset, Home: id, Athanor: ck.athanorOf(id)}).(protocol.HomeMade); !ok || r.UID != testKeptFirst {
		t.Fatalf("home_reset answered %+v", r)
	}
	if m, ok := ck.ask(t, protocol.Request{Type: protocol.TypeHomeMeasure, Home: id, Athanor: ck.athanorOf(id)}).(protocol.HomeMeasured); !ok || m.Bytes >= 1<<16 {
		t.Fatalf("after its reset the home measured %+v", m)
	}
	if _, ok := ck.ask(t, protocol.Request{Type: protocol.TypeHomeRetire, Home: id, Athanor: ck.athanorOf(id)}).(protocol.HomeRetired); !ok {
		t.Fatal("home_retire was not answered home_retired")
	}
	if l, ok := ck.ask(t, protocol.Request{Type: protocol.TypeHomeList}).(protocol.Homes); !ok || len(l.Homes) != 0 {
		t.Fatalf("after its retirement home_list answered %+v", l)
	}
}

// A person's packs are held and put through the client's Ask: a hold of a
// generation not written is missing, a put's parts taken and its last
// held, and a hold then held.
func TestPacksAreHeldAndPutByAsk(t *testing.T) {
	ck := keptClientKeeper(t)
	digest := setDigest("asked")
	hold := protocol.Request{Type: protocol.TypePacksHold, Athanor: testAthanor, Lifetime: "lt_1", Digest: digest}
	if r, ok := ck.ask(t, hold).(protocol.PacksReply); !ok || r.State != protocol.PacksMissing {
		t.Fatalf("a hold of a generation not written answered %+v", r)
	}
	stream := packStream(t, map[string]string{"p/a": strings.Repeat("x", protocol.MaxPackPartBytes+1)})
	var states []string
	for seq := 0; len(stream) > 0; seq++ {
		n := min(len(stream), protocol.MaxPackPartBytes)
		sq, last, data := uint64(seq), n == len(stream), base64.StdEncoding.EncodeToString(stream[:n])
		part := protocol.Request{Type: protocol.TypePacksPut, Athanor: testAthanor, Lifetime: "lt_1", Digest: digest, Seq: &sq, Last: &last, Data: &data}
		r, ok := ck.ask(t, part).(protocol.PacksReply)
		if !ok {
			t.Fatalf("part %d was not answered packs", seq)
		}
		states = append(states, r.State)
		stream = stream[n:]
	}
	if len(states) < 2 || states[0] != protocol.PacksTaken || states[len(states)-1] != protocol.PacksHeld {
		t.Fatalf("the put's parts answered %v", states)
	}
	hold.Lifetime = "lt_2"
	if r, ok := ck.ask(t, hold).(protocol.PacksReply); !ok || r.State != protocol.PacksHeld {
		t.Fatalf("a hold of the written generation answered %+v", r)
	}
}

// A person's disk is removed through the client's Ask, answered removed,
// and answers the same when asked again; its home is listed no more.
func TestADiskIsRemovedByAskAndAnswersTheSameAgain(t *testing.T) {
	ck := keptClientKeeper(t)
	id := "vlt_removed"
	athanor := ck.athanorOf(id)
	if _, ok := ck.ask(t, protocol.Request{Type: protocol.TypeHomeMake, Home: id, Athanor: athanor}).(protocol.HomeMade); !ok {
		t.Fatal("home_make was not answered home_made")
	}
	for _, ask := range []string{"d1", "d2"} {
		if r, ok := ck.ask(t, protocol.Request{Type: protocol.TypeDiskRemove, Athanor: athanor}).(protocol.DiskReply); !ok || r.State != protocol.DiskRemoved {
			t.Fatalf("the removal %s answered %+v", ask, r)
		}
	}
	if !gone(ck.s.cfg.Kept.DiskPath(athanor)) {
		t.Fatal("the removed disk's folder is still there")
	}
	if l, ok := ck.ask(t, protocol.Request{Type: protocol.TypeHomeList}).(protocol.Homes); !ok || len(l.Homes) != 0 {
		t.Fatalf("after the removal home_list answered %+v", l)
	}
}
