// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"context"
	"encoding/base64"
	"fmt"
	"io"
	stdlog "log"
	"net"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/backends"
	"github.com/cyfr/locus/keeper/internal/backends/backendstest"
	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/packview"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
)

// The backends service on the keeper's own server: a session's place,
// spawn and release; one spawn for an open asked again; a close whose
// place is not back in its wait; a home's change beside its make; the
// homes list past a page; a disk's removal; packs; each read from the
// keeper's own account, where whoever asks is one of aHome's people.

// aPerson is who testAthanor of aHome's is to the keeper.
const aPerson = aHome + "/" + testAthanor

// backendsKeeper is a keeper keeping homes, whose role's pool is backends.
func backendsKeeper(t *testing.T) *clientKeeper {
	t.Helper()
	k := newKeeperOfPool(t, lb.Pool, pool.ReachRouted).withMemory(t)
	k = k.keepHomesAt(t, filepath.Join(filepath.Dir(k.homes), "kept"))
	ck := clientKeeperOf(t, k)
	ck.s.packs = packview.New(*ck.s.cfg.Kept)
	return ck
}

// askingKeeper is the role's keeper, its spawns counted and a home's make
// held back from the role while hold is set.
type askingKeeper struct {
	backends.Keeper
	mu     sync.Mutex
	spawns int
	hold   chan struct{}
	making chan struct{} // has a value once a home's make is asked while hold is set
}

func (k *askingKeeper) Spawn(req protocol.Request) (backends.Spawn, error) {
	k.mu.Lock()
	k.spawns++
	k.mu.Unlock()
	return k.Keeper.Spawn(req)
}

func (k *askingKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	reply, err := k.Keeper.Ask(ctx, req)
	k.mu.Lock()
	hold, making := k.hold, k.making
	k.mu.Unlock()
	if req.Type == protocol.TypeHomeMake && hold != nil {
		making <- struct{}{}
		<-hold
	}
	return reply, err
}

func (k *askingKeeper) spawned() int {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.spawns
}

// quickClock is the machine's clock whose waits pass factor times sooner:
// a close's wait ends before the keeper's own grace does.
type quickClock struct {
	backends.SystemClock
	factor time.Duration
}

func (c quickClock) AfterFunc(d time.Duration, f func()) backends.Timer {
	return time.AfterFunc(d/c.factor, f)
}

// backendsLog is the service's log, its lines the test's.
type backendsLog struct{ t *testing.T }

func (l backendsLog) Info(format string, args ...any)  { l.t.Logf("info: "+format, args...) }
func (l backendsLog) Warn(format string, args ...any)  { l.t.Logf("warn: "+format, args...) }
func (l backendsLog) Error(format string, args ...any) { l.t.Logf("error: "+format, args...) }

// backendsOn is the backends service on ck, on clock, served on loopback,
// and a client of it that said hello.
func backendsOn(t *testing.T, ck *clientKeeper, clock backends.Clock) (*backendstest.Client, *askingKeeper) {
	t.Helper()
	root := aHomesRole(t, ck, locusroles.Backends.Name)
	k := &askingKeeper{Keeper: backends.Keepers(ck.client)}
	ctx, cancel := context.WithCancel(context.Background())
	boot := backends.NewBoot()
	reads, err := backends.Reads(ctx, k, boot)
	if err != nil {
		t.Fatal(err)
	}
	svc := backends.New(ctx, backends.Options{Keys: homekeys.New(k, ""), Boot: boot, Reads: reads, Keeper: k, Clock: clock,
		Count: count.New(int64(*locusroles.Backends.Memory.Answering)), Unread: *locusroles.Backends.Memory.Unread,
		Log: backendsLog{t}})
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := listener.NewServer(svc, stdlog.New(io.Discard, "", 0))
	go func() { _ = srv.Serve(listener.Accepting(ln)) }()
	t.Cleanup(func() { _ = srv.Close(); cancel() })
	c := &backendstest.Client{Home: aHome, Root: root, Base: "http://" + ln.Addr().String(), G: 1, CyfrBoot: "boot_root"}
	if a := c.Hello(t); a.Status != 200 {
		t.Fatalf("hello: %s", a.Raw)
	}
	return c, k
}

var shellProgram = []map[string]any{{"name": "sh", "command": "/bin/sh", "env_names": []string{"TOKEN"}, "home": "scratch"}}
var shellEnv = map[string]map[string]string{"sh": {"TOKEN": "sk-root-test-0123456789"}}

func synced(t *testing.T, c *backendstest.Client, o lb.Owner, programs []map[string]any, env map[string]map[string]string) {
	t.Helper()
	if a := c.Sync(t, o, 60_000, 600_000, programs, env); a.Status != 200 {
		t.Fatalf("sync: %s", a.Raw)
	}
}

func opened(t *testing.T, c *backendstest.Client, o lb.Owner, members map[string]any) string {
	t.Helper()
	a := c.Session(t, o, "open", members)
	id, _ := a.Body["session"].(string)
	if a.Status != 200 || id == "" {
		t.Fatalf("open: %d %s", a.Status, a.Raw)
	}
	return id
}

// placesHeld is how many places the keeper holds of the role.
func (ck *clientKeeper) placesHeld() int {
	ck.s.mu.Lock()
	defer ck.s.mu.Unlock()
	return len(ck.c.places)
}

// recvUntil reads the session's lines until one holds want.
func recvUntil(t *testing.T, c *backendstest.Client, o lb.Owner, id, want string) {
	t.Helper()
	after := 0.0
	for deadline := time.Now().Add(30 * time.Second); time.Now().Before(deadline); {
		a := c.Session(t, o, "recv", map[string]any{"session": id, "after": uint64(after), "max_wait_ms": 1000})
		lines, _ := a.Body["lines"].([]any)
		for _, l := range lines {
			line := l.(map[string]any)
			after = line["seq"].(float64)
			if strings.Contains(line["text"].(string), want) {
				return
			}
		}
	}
	t.Fatalf("session %s never wrote %q", id, want)
}

// A session's place, spawn and release on the keeper: an open is answered
// once the keeper made its spawn, in its place; what it writes is read
// back masked; a close is closed only once the keeper holds its place no
// more. An open of the same lifetime asked again starts nothing.
func TestABackendsSessionIsPlacedSpawnedAndReleasedOnTheKeeper(t *testing.T) {
	ck := backendsKeeper(t)
	c, k := backendsOn(t, ck, backends.SystemClock{})
	o := c.Owner(testAthanor, "mcp_root", 1)
	synced(t, c, o, shellProgram, shellEnv)
	open := map[string]any{"program": "sh", "key": "k", "mode": "run", "lifetime": c.Lifetime(1),
		"argv": []string{"-c", `echo "token $TOKEN"; cat`}}
	id := opened(t, c, o, open)
	if again := opened(t, c, o, map[string]any{"program": "sh", "key": "k", "mode": "run", "lifetime": c.Lifetime(1),
		"argv": []string{"-c", "cat"}}); again != id || k.spawned() != 1 {
		t.Fatalf("an open asked again answered %s and the keeper was asked %d spawns", again, k.spawned())
	}
	if ck.placesHeld() != 1 {
		t.Fatalf("the keeper holds %d places of a running session", ck.placesHeld())
	}
	recvUntil(t, c, o, id, "token [REDACTED]")
	if a := c.Session(t, o, "send", map[string]any{"session": id, "lines": []string{"hello"}}); a.Body["status"] != "running" {
		t.Fatalf("send: %s", a.Raw)
	}
	recvUntil(t, c, o, id, "hello")
	close := map[string]any{"program": "sh", "key": "k", "mode": "run", "lifetime": c.Lifetime(1)}
	if a := c.Close(t, o, close); a.Status != 200 || a.Body["status"] != "closed" {
		t.Fatalf("close: %s", a.Raw)
	}
	if ck.placesHeld() != 0 {
		t.Fatal("a close answered closed while the keeper held its place")
	}
}

// A close whose place is not back within its wait is unavailable, the
// place still in the keeper's account; asked again once the keeper
// released it, closed.
func TestAClosePastItsWaitLeavesThePlaceInTheKeepersAccount(t *testing.T) {
	ck := backendsKeeper(t)
	c, _ := backendsOn(t, ck, quickClock{factor: 20})
	o := c.Owner(testAthanor, "mcp_slow", 1)
	// exec: the shell that ignores SIGTERM is the spawn's leader, not a child
	// of the sh -c the program's command runs under.
	slow := []map[string]any{{"name": "sh", "command": "exec /bin/sh", "env_names": []string{"TOKEN"}, "home": "scratch"}}
	synced(t, c, o, slow, shellEnv)
	id := opened(t, c, o, map[string]any{"program": "sh", "key": "k", "mode": "run", "lifetime": c.Lifetime(1),
		"argv": []string{"-c", `trap '' TERM; echo up; while :; do sleep 1; done`}}) // sleep-ok: the process outlives its grace
	recvUntil(t, c, o, id, "up")
	close := map[string]any{"program": "sh", "key": "k", "mode": "run", "lifetime": c.Lifetime(1)}
	if a := c.Close(t, o, close); a.Code() != "unavailable" || ck.placesHeld() != 1 {
		t.Fatalf("a close within the keeper's grace answered %s with %d places held", a.Raw, ck.placesHeld())
	}
	ck.emptied(t)
	if a := c.Close(t, o, close); a.Body["status"] != "closed" {
		t.Fatalf("the close asked again: %s", a.Raw)
	}
}

var keptProgram = []map[string]any{{"name": "kept", "command": "/bin/sh", "env_names": []string{}, "home": "kept"}}
var keptEnv = map[string]map[string]string{"kept": {}}

// A home's reset while an open's make of it is in flight is conflict;
// once the make is answered, the reset ends the session in it and the
// home is empty on its disk.
func TestAHomeResetBesideAMakeInFlightIsConflict(t *testing.T) {
	ck := backendsKeeper(t)
	c, k := backendsOn(t, ck, backends.SystemClock{})
	o := c.Owner(testAthanor, "mcp_kept", 1)
	synced(t, c, o, keptProgram, keptEnv)
	hold, making := make(chan struct{}), make(chan struct{}, 1)
	k.mu.Lock()
	k.hold, k.making = hold, making
	k.mu.Unlock()
	opening := make(chan string, 1)
	go func() {
		a := c.Session(t, o, "open", map[string]any{"program": "kept", "home_id": "vlt_root", "key": "k", "mode": "run",
			"lifetime": c.Lifetime(1), "argv": []string{"-c", "echo kept > $HOME/f; echo up; cat"}})
		id, _ := a.Body["session"].(string)
		opening <- id
	}()
	select {
	case <-making:
	case <-time.After(60 * time.Second):
		t.Fatal("the open never asked for its home's make")
	}
	reset := map[string]any{"op": "reset", "athanor": testAthanor, "home_id": "vlt_root"}
	if a := c.Control(t, "home", reset); a.Code() != "conflict" {
		t.Fatalf("a reset beside the make answered %s", a.Raw)
	}
	close(hold)
	id := <-opening
	recvUntil(t, c, o, id, "up")
	made := ck.s.cfg.Kept.HomePath(aPerson, "vlt_root")
	if gone(filepath.Join(made, "f")) {
		t.Fatal("what the session wrote is not in its home")
	}
	if a := c.Control(t, "home", reset); a.Body["state"] != "empty" {
		t.Fatalf("the reset: %s", a.Raw)
	}
	if gone(made) || !gone(filepath.Join(made, "f")) {
		t.Fatal("the reset left the home's file, or no home")
	}
}

// A home message makes no disk and touches no other athanor's home: a
// reset of a home no disk holds answers empty and a retirement absent, and
// a reset of a home another athanor's disk holds is conflict, and through
// each the keeper's disks and kept uids are what they were (the role once
// had the keeper make the home, and its athanor's disk, to answer).
func TestAHomeMessageMakesNoDiskAndTouchesNoOtherAthanorsHome(t *testing.T) {
	ck := backendsKeeper(t)
	c, _ := backendsOn(t, ck, backends.SystemClock{})
	if _, ok := ck.ask(t, protocol.Request{Type: protocol.TypeHomeMake, Home: "vlt_other", Athanor: aHome + "/ath_other"}).(protocol.HomeMade); !ok {
		t.Fatal("another person's home was not made")
	}
	before := ck.keptState(t)
	if len(before.Index) != 1 || len(before.Records) != 1 {
		t.Fatalf("before the messages the keeper holds %+v", before)
	}
	for _, m := range []struct{ op, home, state, code string }{
		{"reset", "vlt_none", "empty", ""}, {"retire", "vlt_none", "absent", ""}, {"reset", "vlt_other", "", "conflict"},
	} {
		a := c.Control(t, "home", map[string]any{"op": m.op, "athanor": testAthanor, "home_id": m.home})
		if m.code != "" && a.Code() != m.code || m.code == "" && (a.Status != 200 || a.Body["state"] != m.state) {
			t.Fatalf("a %s of %s answered %s", m.op, m.home, a.Raw)
		}
		if after := ck.keptState(t); !reflect.DeepEqual(after, before) {
			t.Fatalf("a %s of %s changed the keeper's disks or kept uids:\n%+v\nwas\n%+v", m.op, m.home, after, before)
		}
	}
}

// The homes list gathers every page of the keeper's: past one page of
// 512, every home is answered.
func TestTheHomesListGathersEveryPage(t *testing.T) {
	ck := backendsKeeper(t)
	c, _ := backendsOn(t, ck, backends.SystemClock{})
	for i := 0; i < 513; i++ {
		id := fmt.Sprintf("vlt_%03d", i)
		ck.ask(t, protocol.Request{Type: protocol.TypeHomeMake, Home: id, Athanor: aPerson})
	}
	a := c.Control(t, "homes", map[string]any{})
	if homes, _ := a.Body["homes"].([]any); len(homes) != 513 {
		t.Fatalf("homes answered %d", len(homes))
	}
}

// A disk's removal ends its athanor's session first, then removes the
// disk, answered removed, and the same asked again.
func TestADisksRemovalEndsItsSessionsFirstAndAnswersTheSameAgain(t *testing.T) {
	ck := backendsKeeper(t)
	c, _ := backendsOn(t, ck, backends.SystemClock{})
	o := c.Owner(testAthanor, "mcp_kept", 1)
	synced(t, c, o, keptProgram, keptEnv)
	id := opened(t, c, o, map[string]any{"program": "kept", "home_id": "vlt_gone", "key": "k", "mode": "run",
		"lifetime": c.Lifetime(1), "argv": []string{"-c", "echo up; cat"}})
	recvUntil(t, c, o, id, "up")
	for i := 0; i < 2; i++ {
		if a := c.Control(t, "remove_disk", map[string]any{"athanor": testAthanor}); a.Body["state"] != "removed" {
			t.Fatalf("removal %d: %s", i, a.Raw)
		}
	}
	ck.emptied(t)
	if !gone(ck.s.cfg.Kept.DiskPath(aPerson)) {
		t.Fatal("the removed disk is still there")
	}
	if a := c.Session(t, o, "recv", map[string]any{"session": id, "after": 0, "max_wait_ms": 0}); a.Code() != "unknown_owner" {
		t.Fatalf("a removal's owner answered %s", a.Raw)
	}
}

// A person's packs held and put, and an open naming them sees them.
func TestPacksAreHeldPutAndSeenByAnOpen(t *testing.T) {
	ck := backendsKeeper(t)
	c, _ := backendsOn(t, ck, backends.SystemClock{})
	o := c.Owner(testAthanor, "mcp_packs", 1)
	programs := []map[string]any{{"name": "sh", "command": "/bin/sh", "env_names": []string{}, "home": "scratch", "packs": true}}
	synced(t, c, o, programs, map[string]map[string]string{"sh": {}})
	digest := setDigest("root")
	life := c.Lifetime(1)
	ident := map[string]any{"program": "sh", "key": "k", "mode": "run", "lifetime": life, "digest": digest}
	with := func(m map[string]any) map[string]any {
		out := map[string]any{}
		for k, v := range ident {
			out[k] = v
		}
		for k, v := range m {
			out[k] = v
		}
		return out
	}
	if a := c.Session(t, o, "packs_hold", with(nil)); a.Body["state"] != "missing" {
		t.Fatalf("hold: %s", a.Raw)
	}
	stream := packStream(t, map[string]string{"p/hello": "a pack"})
	a := c.Session(t, o, "packs_put", with(map[string]any{"seq": 0, "last": true, "part": base64.StdEncoding.EncodeToString(stream)}))
	if a.Body["state"] != "held" {
		t.Fatalf("put: %s", a.Raw)
	}
	id := opened(t, c, o, map[string]any{"program": "sh", "key": "k", "mode": "run", "lifetime": life, "packs": digest,
		"argv": []string{"-c", "ls -R /run/cyfr/scrolls; cat"}})
	recvUntil(t, c, o, id, "hello")
}

// The backends role under the keeper ends at its channel's loss, the
// keeper retiring every spawn it held, and starts again alone, a new boot.
func TestTheBackendsRoleUnderTheKeeperEndsAtItsChannelsLossAndStartsAgainAlone(t *testing.T) {
	// The keeper vouches for the key of the role that keeps homes alone, and without that the role does not stand.
	br := newGoRole(t, RoleSpec{Name: "backends", UID: testRoleUID, Port: 4101, Self: true, Kept: true},
		pool.Spec{Name: lb.Pool, First: 39011, Last: 39012, Reach: pool.ReachRouted},
		map[string]string{"LOCUS_BACKENDS_PORT": "0", "LOCUS_BACKENDS_BIND": "127.0.0.1"})
	var first *client
	for deadline := time.Now().Add(30 * time.Second); first == nil; first = br.standing() {
		if time.Now().After(deadline) {
			t.Fatalf("the backends role did not stand; the keeper's log:\n%s", br.log)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded poll for the role's channel
	}
	shutKeepersSide(t, first)
	ended(t, first)
	for deadline := time.Now().Add(30 * time.Second); ; {
		if again := br.standing(); again != nil && again != first && !again.proc.reaped() {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the role did not start again; the keeper's log:\n%s", br.log)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded poll for the role's start again
	}
	if !strings.Contains(br.log.String(), "role backends: ") || !strings.Contains(br.log.String(), "every spawn it held is retired, and it starts again alone") {
		t.Fatalf("the keeper's log:\n%s", br.log)
	}
}
