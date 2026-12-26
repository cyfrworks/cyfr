// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locus

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/locus/locustest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

type log struct {
	mu sync.Mutex
	bytes.Buffer
}

func (l *log) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.Buffer.Write(p)
}

func (l *log) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.Buffer.String()
}

const id = "abcdefghijklmnop"

// loci are the Loci of a node with one home, by an engine that runs nothing.
func loci(t *testing.T) (*Loci, *locustest.Engine, store.Home, *log) {
	t.Helper()
	engine, wrote := locustest.New(t), new(log)
	l, err := New(Config{
		Engine: Engine{engine.Socket}, Image: "locus", Net: netip.MustParsePrefix("10.212.0.0/16"), AppArmor: "cyfr-locus-1",
		Guard: json.RawMessage(`{"of":"the guard"}`), Keeper: json.RawMessage(`{"of":"the keeper"}`),
		Memory: 4 << 30, Processors: 4, Log: slog.New(slog.NewTextHandler(wrote, nil)),
	})
	if err != nil {
		t.Fatal(err)
	}
	l.has = func(netip.Addr) bool { return true }
	home := store.Home{ID: id, Folder: t.TempDir(), UIDCyfrd: 50_002}
	return l, engine, home, wrote
}

func within(t *testing.T, d time.Duration) context.Context {
	ctx, done := context.WithTimeout(t.Context(), d)
	t.Cleanup(done)
	return ctx
}

// settles waits until every Locus is as it is to be, and goes on after.
func (l *Loci) settles(t *testing.T) {
	t.Helper()
	settled := make(chan struct{})
	go func() {
		l.turning.Wait()
		close(settled)
	}()
	select {
	case <-settled:
	case <-time.After(10 * time.Second):
		t.Fatal("a Locus is not as it is to be")
	}
}

func did(t *testing.T, engine *locustest.Engine, want ...string) {
	t.Helper()
	if did := engine.Did(); !slices.Equal(did, want) {
		t.Errorf("the engine did\n\t%s\nand not\n\t%s", strings.Join(did, "\n\t"), strings.Join(want, "\n\t"))
	}
}

func TestAHomesLocusIsItsOwn(t *testing.T) {
	l, engine, home, _ := loci(t)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	did(t, engine, "make cyfr-"+id+"-locus", "make cyfr-"+id+"-homes", "make cyfr-"+id+"-guard-control", "make cyfr-"+id+"-guest")
	about, err := os.Stat(filepath.Join(home.Folder, "locus.keys"))
	if err != nil || about.Mode() != 0o400 {
		t.Errorf("its key has mode %v, %v", about.Mode(), err)
	}
	other := home
	other.ID, other.Folder = "qrstuvwxyz234567", t.TempDir()
	mine, err := l.secret(home)
	if err != nil {
		t.Fatal(err)
	}
	if again, err := l.secret(home); err != nil || again != mine {
		t.Errorf("its key is another when it is asked for again: %v", err)
	}
	if theirs, err := l.secret(other); err != nil || theirs == mine {
		t.Errorf("two homes have one key: %v", err)
	}
	if err := l.Unmake(t.Context(), home); err != nil {
		t.Error(err)
	}
	if networks, volumes := engine.Kept(); networks != 0 || volumes != 0 {
		t.Errorf("%d networks and %d volumes are left", networks, volumes)
	}
	// What is gone already is as it is to be.
	if err := l.Unmake(t.Context(), home); err != nil {
		t.Error(err)
	}
	engine.Fail("DELETE /volumes/", 1)
	if err := errorsOf(l.Make(t.Context(), home), l.Unmake(t.Context(), home)); err == nil {
		t.Error("what is left of it is not said")
	}
}

func errorsOf(all ...error) error {
	for _, err := range all {
		if err != nil {
			return err
		}
	}
	return nil
}

func TestNoTwoHomesAreOnOneIsland(t *testing.T) {
	l, _, _, _ := loci(t)
	seen := map[netip.Prefix]bool{}
	for uid := 50_000; uid < 60_000; uid += 2 {
		at, machine, guard := l.addresses(store.Home{UIDCyfrd: uid})
		if seen[at] || at != at.Masked() || !l.Net.Overlaps(at) || !at.Contains(machine) || !at.Contains(guard) || machine == guard || machine == at.Addr() {
			t.Fatalf("user %d is at %s, with %s and %s", uid, at, machine, guard)
		}
		seen[at] = true
	}
	for _, net := range []string{"10.212.0.1/16", "10.212.0.0/25", "8.8.0.0/16", "fd00::/16"} {
		if _, err := New(Config{Net: netip.MustParsePrefix(net)}); err == nil {
			t.Errorf("they may be in %s", net)
		}
	}
}

// The key of the service is what the home takes it for, by the fixture that
// both are held to.
func TestTheKeyIsWhatTheHomeDerives(t *testing.T) {
	text, err := os.ReadFile("../../../tests/fixtures/worker_auth.json")
	if err != nil {
		t.Fatal(err)
	}
	var pinned struct {
		Root    string `json:"root_hex"`
		Service string
		Keys    struct {
			Worker string `json:"worker_hex"`
		}
	}
	if err := json.Unmarshal(text, &pinned); err != nil || pinned.Keys.Worker == "" {
		t.Fatalf("there is nothing to be held to: %v", err)
	}
	if got := derived(pinned.Root, pinned.Service); got != pinned.Keys.Worker {
		t.Errorf("it is %s, and not %s", got, pinned.Keys.Worker)
	}
}

func TestAHomeIsToldOfItsLocusWhereItHasOne(t *testing.T) {
	l, engine, home, wrote := loci(t)
	// The engine is not asked for what is there.
	engine.Hang(true)
	at, err := l.Endpoint(home)
	if err != nil || at == nil {
		t.Fatalf("%v, %v", at, err)
	}
	engine.Hang(false)
	secret, _ := l.secret(home)
	if at.HostBind != "10.212.13.73:4300" || at.HostAPI != "http://"+at.HostBind || at.Worker != "http://10.212.13.74:4200" || string(at.Secret) != secret || at.Service != "wrk_locus" {
		t.Errorf("it is told %+v", at)
	}
	did(t, engine)
	// Its network went, and is made again.
	l.has = func(netip.Addr) bool { return len(engine.Did()) > 0 }
	if at, err := l.Endpoint(home); err != nil || at == nil {
		t.Errorf("%v, %v", at, err)
	}
	// It is not to be had, or the engine does not answer: the home opens
	// without, and does not wait for it.
	l.has = func(netip.Addr) bool { return false }
	for _, hangs := range []bool{false, true} {
		engine.Hang(hangs)
		began := time.Now()
		if at, err := l.Endpoint(home); at != nil || err != nil {
			t.Errorf("it is told of %v, %v", at, err)
		}
		if took := time.Since(began); took > 2*findWithin {
			t.Errorf("it waited %s", took)
		}
	}
	engine.Hang(false)
	// A network that is made and leads nowhere is none, and nor is a key that
	// is none.
	other := home
	other.ID, other.Folder = "qrstuvwxyz234567", t.TempDir()
	if at, err := l.Endpoint(other); at != nil || err != nil {
		t.Errorf("it is told of %v, %v", at, err)
	}
	did(t, engine, "make cyfr-"+other.ID+"-locus")
	l.has = func(netip.Addr) bool { return true }
	third := home
	third.ID, third.Folder = "234567abcdefghij", t.TempDir()
	if err := os.WriteFile(filepath.Join(third.Folder, "locus.keys"), []byte("half"), 0o400); err != nil {
		t.Fatal(err)
	}
	if at, err := l.Endpoint(third); at != nil || err != nil {
		t.Errorf("it is told of %v, %v", at, err)
	}
	if text := wrote.String(); strings.Count(text, "a home opens without a Locus") != 4 || strings.Contains(text, secret) || strings.Contains(text, "half") {
		t.Errorf("it wrote down\n%s", text)
	}
}

func TestALocusIsStartedInOrderAndEndedInTheOther(t *testing.T) {
	l, engine, home, wrote := loci(t)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	engine.Did()
	engine.Unwell(3)
	l.Begin(home)
	l.settles(t)
	did(t, engine, "make cyfr-"+id+"-guard", "start cyfr-"+id+"-guard", "make cyfr-"+id+"-keeper", "start cyfr-"+id+"-keeper")
	all := engine.Containers()
	guard, keeper := all["cyfr-"+id+"-guard"], all["cyfr-"+id+"-keeper"]
	host := keeper.As["HostConfig"].(map[string]any)
	if host["NetworkMode"] != "container:"+guard.As["ID"].(string) {
		t.Errorf("the keeper is on %v, and not on its guard's", host["NetworkMode"])
	}
	secret, _ := l.secret(home)
	key := derived(secret, "wrk_locus")
	if !slices.Contains(keeper.As["Env"].([]any), any("LOCUS_RUNTIME_KEY="+key)) {
		t.Error("the keeper has no key")
	}
	if text, _ := json.Marshal(all); strings.Contains(string(text), secret) || strings.Count(string(text), key) != 1 {
		t.Error("the home's secret is in a container, or its key in both")
	}
	// Where it is as it is to be, nothing is done.
	l.Begin(home)
	l.settles(t)
	did(t, engine)
	l.End(home)
	l.settles(t)
	did(t, engine, "stop cyfr-"+id+"-keeper 40", "remove cyfr-"+id+"-keeper", "stop cyfr-"+id+"-guard 5", "remove cyfr-"+id+"-guard")
	if networks, volumes := engine.Kept(); networks != 1 || volumes != 3 {
		t.Errorf("%d networks and %d volumes are left", networks, volumes)
	}
	if wrote.String() != "" {
		t.Errorf("it wrote down\n%s", wrote)
	}
}

// What an earlier node left is ended by a home that ended, and by one that
// opens is made room of: half of it is no Locus, and nor is another image's.
func TestWhatWasLeftOfALocusIsNotInTheWay(t *testing.T) {
	l, engine, home, _ := loci(t)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if _, err := l.run(t.Context(), home, "guard", l.guard(home)); err != nil {
		t.Fatal(err)
	}
	engine.Did()
	l.Begin(home)
	l.settles(t)
	did(t, engine, "stop cyfr-"+id+"-guard 5", "remove cyfr-"+id+"-guard",
		"make cyfr-"+id+"-guard", "start cyfr-"+id+"-guard", "make cyfr-"+id+"-keeper", "start cyfr-"+id+"-keeper")
	// Nor is one whose two containers have ended.
	engine.Exit()
	l.Begin(home)
	l.settles(t)
	for name, one := range engine.Containers() {
		if one.State != "running" {
			t.Errorf("%s is %s", name, one.State)
		}
	}
	next, err := New(l.Config)
	if err != nil {
		t.Fatal(err)
	}
	next.Image = "another"
	next.Begin(home)
	next.settles(t)
	if all := engine.Containers(); len(all) != 2 || all["cyfr-"+id+"-keeper"].As["Image"] != "another" {
		t.Errorf("there is %v", all)
	}
	next, err = New(l.Config)
	if err != nil {
		t.Fatal(err)
	}
	next.End(home)
	if err := next.Settle(within(t, 10*time.Second)); err != nil {
		t.Error(err)
	}
	if all := engine.Containers(); len(all) != 0 {
		t.Errorf("there is %v", all)
	}
}

func TestAHomeWaitsForNoLocus(t *testing.T) {
	l, engine, home, wrote := loci(t)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	engine.Hang(true)
	began := time.Now()
	for range 100 {
		l.Begin(home)
		l.End(home)
	}
	if took := time.Since(began); took > 100*time.Millisecond {
		t.Errorf("it waited %s", took)
	}
	l.Begin(home)
	// What is said last is what comes of it, whatever was under way.
	engine.Hang(false)
	l.settles(t)
	if all := engine.Containers(); len(all) != 2 {
		t.Errorf("there is %v", all)
	}
	engine.Hang(true)
	l.End(home)
	l.Begin(home)
	time.Sleep(20 * time.Millisecond)
	l.End(home)
	engine.Hang(false)
	l.settles(t)
	if all := engine.Containers(); len(all) != 0 {
		t.Errorf("there is %v", all)
	}
	l.Begin(home)
	l.settles(t)
	// It is tried again until it is there.
	l.End(home)
	l.settles(t)
	engine.Fail("POST /containers/create", 1)
	l.Begin(home)
	l.settles(t)
	if all := engine.Containers(); len(all) != 2 {
		t.Errorf("there is %v", all)
	}
	// What is said meanwhile is not waited for as what failed is.
	engine.Fail("GET /containers/json", 1)
	l.Begin(home)
	time.Sleep(50 * time.Millisecond)
	began = time.Now()
	l.End(home)
	l.settles(t)
	if took := time.Since(began); took > tryAgain/2 || len(engine.Containers()) != 0 {
		t.Errorf("it took %s", took)
	}
	l.Begin(home)
	l.settles(t)
	secret, _ := l.secret(home)
	if text := wrote.String(); !strings.Contains(text, "it does not work") || strings.Contains(text, secret) || strings.Contains(text, derived(secret, "wrk_locus")) {
		t.Errorf("it wrote down\n%s", text)
	}
	// A node that ends waits for them, and no longer than it has.
	engine.Hang(true)
	l.End(home)
	if err := l.Settle(within(t, 100*time.Millisecond)); err == nil {
		t.Error("it has ended them")
	}
	engine.Hang(false)
	// Nor does it wait for an engine that is not there: each is tried once.
	next, err := New(l.Config)
	if err != nil {
		t.Fatal(err)
	}
	engine.Fail("GET /containers/json", 1_000)
	next.End(home)
	began = time.Now()
	if err := next.Settle(within(t, 10*time.Second)); err == nil || time.Since(began) > time.Second {
		t.Errorf("it ended with %v, after %s", err, time.Since(began))
	}
	// One more try is one that may do.
	if next, err = New(l.Config); err != nil {
		t.Fatal(err)
	}
	engine.Fail("GET /containers/json", 1)
	next.End(home)
	time.Sleep(50 * time.Millisecond)
	began = time.Now()
	if err := next.Settle(within(t, 10*time.Second)); err != nil || len(engine.Containers()) != 0 || time.Since(began) > tryAgain/2 {
		t.Errorf("it ended with %v, after %s", err, time.Since(began))
	}
}

func TestWhatAHomesProgramsKeepIsStillOnceItIsAskedFor(t *testing.T) {
	l, engine, home, _ := loci(t)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	l.Begin(home)
	l.settles(t)
	if at, err := l.Kept(t.Context(), home); err != nil || at != "/var/lib/volumes/cyfr-"+id+"-homes" {
		t.Errorf("it is at %s, %v", at, err)
	}
	if all := engine.Containers(); len(all) != 0 {
		t.Errorf("there is %v", all)
	}
	engine.Fail("GET /containers/json", 1)
	if at, err := l.Kept(t.Context(), home); err == nil {
		t.Errorf("it is at %s, whatever may change it", at)
	}
}

func TestTheProfilesAreTheReleases(t *testing.T) {
	folder := t.TempDir()
	write := func(name, text string) {
		if err := os.WriteFile(filepath.Join(folder, name), []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	var c Config
	if err := c.Read(folder); err == nil {
		t.Error("there are none, and they were read")
	}
	write("guard.json", "{}")
	write("keeper.json", "{")
	if err := c.Read(folder); err == nil {
		t.Error("half of one was read")
	}
	write("keeper.json", "{}")
	if err := c.Read(folder); err != nil || c.AppArmor != "" {
		t.Errorf("%q, %v", c.AppArmor, err)
	}
	write("apparmor-profile", "cyfr-locus-1748f8a78d80\n")
	if err := c.Read(folder); err != nil || c.AppArmor != "cyfr-locus-1748f8a78d80" {
		t.Errorf("%q, %v", c.AppArmor, err)
	}
}
