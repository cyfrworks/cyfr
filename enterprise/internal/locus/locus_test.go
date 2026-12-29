// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locus

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"io/fs"
	"log/slog"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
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
	home := store.Home{ID: id, Folder: t.TempDir(), Island: on(425)}
	return l, engine, home, wrote
}

// on is the island of that number.
func on(island int64) sql.Null[int64] { return sql.Null[int64]{V: island, Valid: true} }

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
	for name, mode := range map[string]fs.FileMode{"": fs.ModeDir | 0o711, "homes": fs.ModeDir | 0o700, "public": fs.ModeDir | 0o755, "homes/" + id + ".json": 0o400} {
		about, err := os.Stat(filepath.Join(home.Folder, "locus", name))
		if err != nil {
			t.Fatal(err)
		}
		if about.Mode() != mode {
			t.Errorf("%q has mode %v, and not %v", name, about.Mode(), mode)
		}
	}
	if held, err := os.ReadDir(filepath.Join(home.Folder, "locus", "homes")); err != nil || len(held) != 1 {
		t.Errorf("its Locus knows %v, %v", held, err)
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

func TestNoTwoIslandsHaveAnAddressInCommon(t *testing.T) {
	l, _, _, _ := loci(t)
	for net, islands := range map[string]int{"10.212.0.0/16": 8_192, "10.212.7.0/24": 32} {
		if l.Net = netip.MustParsePrefix(net); l.Islands() != islands {
			t.Errorf("%s has %d islands", net, l.Islands())
		}
		seen := map[netip.Prefix]bool{}
		for island := range int64(islands) {
			home := store.Home{Island: on(island)}
			at, machine, guard := l.addresses(home)
			if seen[at] || at != at.Masked() || at.Bits() != islandSize || !l.Net.Contains(at.Addr()) || !at.Contains(machine) || !at.Contains(guard) || machine == guard || machine == at.Addr() || l.fits(home) != nil {
				t.Fatalf("island %d of %s is %s, with %s and %s", island, net, at, machine, guard)
			}
			seen[at] = true
		}
		for _, none := range []sql.Null[int64]{on(int64(islands)), {}} {
			if l.fits(store.Home{Island: none}) == nil {
				t.Errorf("%s has an island %v", net, none)
			}
		}
	}
	for _, net := range []string{"10.212.0.1/16", "10.212.0.0/25", "8.8.0.0/16", "fd00::/16"} {
		if _, err := New(Config{Net: netip.MustParsePrefix(net)}); err == nil {
			t.Errorf("they may be in %s", net)
		}
	}
}

// One whose island is of another network than there is now has no Locus, and
// opens. What it had is found by its id all the same.
func TestAHomeWhoseIslandIsNotThereOpensWithout(t *testing.T) {
	l, engine, home, wrote := loci(t)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	engine.Did()
	l.Net = netip.MustParsePrefix("10.212.7.0/24")
	if at := l.Endpoint(home); at != nil || !strings.Contains(wrote.String(), "number 425") {
		t.Errorf("it is told of %v, and it wrote down\n%s", at, wrote)
	}
	l.End(home)
	l.settles(t)
	did(t, engine)
	other := home
	other.ID = "qrstuvwxyz234567"
	if err := l.Make(t.Context(), other); err == nil {
		t.Error("another was made where there is no island for it")
	}
	if at, err := l.Kept(t.Context(), home); err != nil || at == "" {
		t.Errorf("%q, %v", at, err)
	}
	if err := l.Unmake(t.Context(), home); err != nil {
		t.Error(err)
	}
	if networks, volumes := engine.Kept(); networks != 0 || volumes != 0 {
		t.Errorf("%d networks and %d volumes are left", networks, volumes)
	}
}

// What a Locus knows a home by is written as the contract has it, and a file
// that says anything else says no home: its home opens without a Locus, and is
// not given another secret for it.
func TestAHomeIsKnownAsTheContractHasIt(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/locus_homes.json")
	if err != nil {
		t.Fatal(err)
	}
	var pinned struct {
		Homes []struct {
			Text   string
			Secret string `json:"secret_hex"`
		}
		Refused []struct{ Why, Text string } `json:"homes_refused"`
	}
	if err := json.Unmarshal(text, &pinned); err != nil || len(pinned.Homes) == 0 || len(pinned.Refused) == 0 {
		t.Fatalf("there is nothing to be held to: %v", err)
	}
	l, _, home, _ := loci(t)
	if _, err := l.secret(home); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(home.Folder, "locus", "homes", id+".json")
	says := func(text string) {
		t.Helper()
		if err := errors.Join(os.Remove(path), os.WriteFile(path, []byte(text), 0o400)); err != nil {
			t.Fatal(err)
		}
	}
	for _, one := range pinned.Homes {
		if got := (known{Secret: one.Secret, Version: 1}).text(); string(got) != one.Text {
			t.Errorf("it is written as %s, and not %s", got, one.Text)
		}
		says(one.Text)
		if secret, err := l.secret(home); err != nil || secret != one.Secret {
			t.Errorf("%s is read as %q, %v", one.Text, secret, err)
		}
	}
	for _, one := range pinned.Refused {
		says(one.Text)
		if secret, err := l.secret(home); err == nil {
			t.Errorf("%s: it is read as %q", one.Why, secret)
		}
		if left, _ := os.ReadFile(path); string(left) != one.Text {
			t.Errorf("%s: it is written over", one.Why)
		}
	}
}

// A home's secret is read from a file of this process's user's alone, as its
// Locus reads it, and nothing else that is there is read, waited for or written
// over: the home opens without a Locus.
func TestAHomesSecretIsReadFromNoFileButItsOwn(t *testing.T) {
	l, _, home, wrote := loci(t)
	secret, err := l.secret(home)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(home.Folder, "locus", "homes", id+".json")
	text, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	elsewhere := filepath.Join(home.Folder, "elsewhere.json")
	if err := os.WriteFile(elsewhere, text, 0o400); err != nil {
		t.Fatal(err)
	}
	writes := func(text []byte, mode fs.FileMode) func() error {
		return func() error { return errors.Join(os.WriteFile(path, text, 0o600), os.Chmod(path, mode)) }
	}
	cases := map[string]func() error{
		"its group may read it":    writes(text, 0o440),
		"anybody may read it":      writes(text, 0o644),
		"anybody may write it":     writes(text, 0o602),
		"a link":                   func() error { return os.Symlink(elsewhere, path) },
		"a pipe":                   func() error { return syscall.Mkfifo(path, 0o400) },
		"a folder":                 func() error { return os.Mkdir(path, 0o700) },
		"longer than any is":       writes(append(bytes.Repeat([]byte(" "), 4096), text...), 0o400),
		"as long as it has no end": func() error { return os.Symlink("/dev/zero", path) },
	}
	if os.Geteuid() == 0 {
		cases["another user's"] = func() error { return errors.Join(writes(text, 0o400)(), os.Chown(path, 1, 1)) }
	}
	for name, makes := range cases {
		if err := errors.Join(os.RemoveAll(path), makes()); err != nil {
			t.Fatal(err)
		}
		before, err := os.Lstat(path)
		if err != nil {
			t.Fatal(err)
		}
		told := make(chan *control.Locus, 1)
		go func() { told <- l.Endpoint(home) }()
		select {
		case at := <-told:
			if at != nil {
				t.Errorf("%s: the home is told of its Locus", name)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("%s: it is waited for", name)
		}
		if after, err := os.Lstat(path); err != nil || !os.SameFile(before, after) || after.Mode() != before.Mode() {
			t.Errorf("%s: another is in its place", name)
		}
	}
	if strings.Contains(wrote.String(), secret) {
		t.Error("the secret is written down")
	}
	if err := errors.Join(os.RemoveAll(path), writes(text, 0o400)()); err != nil {
		t.Fatal(err)
	}
	if at := l.Endpoint(home); at == nil || at.Secret != control.Secret(secret) {
		t.Errorf("by its own file as it was the home is told of %v", at)
	}
}

func TestAHomeIsToldOfItsLocusWhereItHasOne(t *testing.T) {
	l, engine, home, wrote := loci(t)
	// The engine is not asked for what is there.
	engine.Hang(true)
	at := l.Endpoint(home)
	if at == nil {
		t.Fatal("it is told of none")
	}
	engine.Hang(false)
	secret, _ := l.secret(home)
	if want := (control.Locus{
		Address: "10.212.13.74:4200", Service: "wrk_locus", Secret: control.Secret(secret), Identities: filepath.Join(home.Folder, "locus/public/locus.json"),
	}); *at != want {
		t.Errorf("it is told %+v", at)
	}
	did(t, engine)
	// A secret that is none is no Locus.
	other := home
	other.ID, other.Folder = "234567abcdefghij", t.TempDir()
	if err := errors.Join(os.MkdirAll(filepath.Join(other.Folder, "locus/homes"), 0o700), os.WriteFile(filepath.Join(other.Folder, "locus/homes/234567abcdefghij.json"), []byte("half"), 0o400)); err != nil {
		t.Fatal(err)
	}
	if at := l.Endpoint(other); at != nil {
		t.Errorf("it is told of %v", at)
	}
	if text := wrote.String(); strings.Count(text, "a home opens without a Locus") != 1 || strings.Contains(text, secret) || strings.Contains(text, "half") {
		t.Errorf("it wrote down\n%s", text)
	}
}

// An engine that has not the network any more is given it again before a
// Locus is on it.
func TestALocusWhoseNetworkWentHasItAgain(t *testing.T) {
	l, engine, home, wrote := loci(t)
	l.Begin(home)
	l.settles(t)
	did(t, engine, "make cyfr-"+id+"-locus", "make cyfr-"+id+"-guard", "start cyfr-"+id+"-guard", "make cyfr-"+id+"-keeper", "start cyfr-"+id+"-keeper")
	if wrote.String() != "" {
		t.Errorf("it wrote down\n%s", wrote)
	}
}

// A node that gives its homes no Locus has nothing to do with an engine, but
// for what is there of those that had one.
func TestWhatAHomeHadOfALocusIsFoundWithoutAnImage(t *testing.T) {
	l, engine, home, _ := loci(t)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	l.Begin(home)
	l.settles(t)
	engine.Did()
	// By its row, which a snapshot has, and not by its key, which that has not.
	if err := os.RemoveAll(filepath.Join(home.Folder, "locus")); err != nil {
		t.Fatal(err)
	}
	config := l.Config
	config.Image = ""
	without, err := New(config)
	if err != nil {
		t.Fatal(err)
	}
	if islands := without.Islands(); islands != 0 {
		t.Errorf("there is room for %d homes", islands)
	}
	if at := without.Endpoint(home); at != nil {
		t.Errorf("it is told of %v", at)
	}
	without.End(home)
	without.settles(t)
	if all := engine.Containers(); len(all) != 0 {
		t.Errorf("there is %v", all)
	}
	if at, err := without.Kept(t.Context(), home); err != nil || at != "/var/lib/volumes/cyfr-"+id+"-homes" {
		t.Errorf("what its programs keep is at %q, %v", at, err)
	}
	if err := without.Unmake(t.Context(), home); err != nil {
		t.Error(err)
	}
	if networks, volumes := engine.Kept(); networks != 0 || volumes != 0 {
		t.Errorf("%d networks and %d volumes are left", networks, volumes)
	}
	// One that never had any is in nobody's way, whether the engine answers.
	engine.Hang(true)
	never := home
	never.ID, never.Folder, never.Island = "qrstuvwxyz234567", t.TempDir(), sql.Null[int64]{}
	at, err := without.Kept(t.Context(), never)
	if err := errorsOf(err, without.Make(t.Context(), never), without.Unmake(t.Context(), never)); err != nil || at != "" {
		t.Errorf("%q, %v", at, err)
	}
	without.End(never)
	if err := without.Settle(within(t, time.Second)); err != nil {
		t.Error(err)
	}
	// One that has an island and no volume keeps nothing, and that is no error.
	engine.Hang(false)
	never.Island = on(7)
	if at, err := l.Kept(t.Context(), never); err != nil || at != "" {
		t.Errorf("what its programs keep is at %q, %v", at, err)
	}
}

// Whoever takes a home away waits no longer than they have for what is under
// way with its Locus, which leaves nothing behind it.
func TestALocusThatIsTakenAwayIsNotThereAgain(t *testing.T) {
	l, engine, home, _ := loci(t)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	engine.Hang(true)
	l.Begin(home)
	time.Sleep(20 * time.Millisecond)
	began := time.Now()
	if err := l.Unmake(within(t, 50*time.Millisecond), home); err == nil || time.Since(began) > time.Second {
		t.Errorf("it was taken away, after %s: %v", time.Since(began), err)
	}
	engine.Hang(false)
	l.settles(t)
	one := l.of(home)
	if err := l.Unmake(t.Context(), home); err != nil {
		t.Error(err)
	}
	engine.Did()
	for _, there := range []bool{false, true} { // As whoever was late does.
		l.mu.Lock()
		one.there = there
		l.mu.Unlock()
		if err := l.be(one); err != nil {
			t.Error(err)
		}
	}
	did(t, engine)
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
	found := map[string]any{"Type": "bind", "Source": filepath.Join(home.Folder, "locus"), "Target": "/srv/locus"}
	of := func(one locustest.Container) []any { return one.As["HostConfig"].(map[string]any)["Mounts"].([]any) }
	has := func(all []any) bool {
		return slices.ContainsFunc(all, func(mount any) bool { return reflect.DeepEqual(mount, any(found)) })
	}
	if !has(of(keeper)) || has(of(guard)) {
		t.Errorf("the keeper has %v, and the guard %v", of(keeper), of(guard))
	}
	if text, _ := json.Marshal(all); strings.Contains(string(text), secret) {
		t.Error("the home's secret is in what a container is made of")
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
	if took := time.Since(began); took > time.Second {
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
	if text := wrote.String(); !strings.Contains(text, "it does not work") || strings.Contains(text, secret) {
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

// What a keeper makes before there is any program is nothing of a program's, and
// whatever else is there is. Nothing is ended to find that out.
func TestAHomeWhoseProgramsKeepSomethingIsKnown(t *testing.T) {
	l, engine, home, _ := loci(t)
	engine.Volumes = t.TempDir()
	keeps := func(what string, want, fails bool) {
		t.Helper()
		if is, err := l.Keeps(t.Context(), home, false); is != want || (err != nil) != fails {
			t.Errorf("%s: %v, %v", what, is, err)
		}
	}
	keeps("before there is a volume", false, false)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	engine.Did()
	// A volume that is not where the engine says is nobody's word that it is empty.
	keeps("one that is not to be looked at", false, true)
	folder := filepath.Join(engine.Volumes, "cyfr-"+id+"-homes")
	if err := os.MkdirAll(folder, 0o700); err != nil {
		t.Fatal(err)
	}
	keeps("one with nothing in it", false, false)
	if err := os.Mkdir(filepath.Join(folder, ".disks"), 0o700); err != nil {
		t.Fatal(err)
	}
	keeps("one with no record", false, false)
	for _, path := range []string{".disks/person.json", "person.img"} {
		path = filepath.Join(folder, path)
		if err := os.WriteFile(path, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		keeps("one with "+path, true, false)
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Remove(filepath.Join(folder, ".disks")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(folder, "person"), 0o700); err != nil {
		t.Fatal(err)
	}
	keeps("one with a person's folder and no record", true, false)
	engine.Fail("GET /volumes/", 1)
	keeps("an engine that does not say", false, true)
	home.Island.Valid = false
	keeps("a home that never had a Locus", false, false)
	if did := engine.Did(); len(did) != 0 {
		t.Errorf("it did %q", did)
	}
}

// A keeper has something to write until it has ended: of a home that is closed it
// is ended first, and what it wrote as it ended is known.
func TestWhatAKeeperWritesAsItEndsIsKnown(t *testing.T) {
	l, engine, home, _ := loci(t)
	engine.Volumes = t.TempDir()
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	folder := filepath.Join(engine.Volumes, "cyfr-"+id+"-homes")
	if err := os.Mkdir(folder, 0o700); err != nil {
		t.Fatal(err)
	}
	l.Begin(home)
	l.settles(t)
	engine.Ends(func(name string) {
		if name == "cyfr-"+id+"-keeper" {
			if err := os.WriteFile(filepath.Join(folder, "person.img"), nil, 0o600); err != nil {
				t.Error(err)
			}
		}
	})
	if is, err := l.Keeps(t.Context(), home, false); err != nil || is || len(engine.Containers()) != 2 {
		t.Errorf("while it runs: %v, %v, beside %v", is, err, engine.Containers())
	}
	// It is not taken for ended where the engine does not end it.
	engine.Fail("POST /containers/", 1)
	if is, err := l.Keeps(t.Context(), home, true); err == nil {
		t.Errorf("it runs still, and what it keeps is known: %v", is)
	}
	if is, err := l.Keeps(t.Context(), home, true); err != nil || !is || len(engine.Containers()) != 0 {
		t.Errorf("once it is closed: %v, %v, beside %v", is, err, engine.Containers())
	}
	l.End(home)
	l.settles(t)
}

// The home is closed for good, and what its programs keep is looked at the last
// time, while whoever was to start its Locus waits for the island: nothing is
// started after that.
func TestALocusThatIsEndedMeanwhileIsNotStarted(t *testing.T) {
	l, engine, home, _ := loci(t)
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	engine.Did()
	done, err := l.of(home).takes(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	l.Begin(home)
	// It is at the island's door by then. Where it is not yet, it finds what was
	// said last all the same.
	time.Sleep(50 * time.Millisecond)
	l.End(home)
	done()
	l.settles(t)
	if did := engine.Did(); len(did) != 0 || len(engine.Containers()) != 0 {
		t.Errorf("it did %q, and there is %v", did, engine.Containers())
	}
	// The control: it is started where that is what was said last.
	l.Begin(home)
	l.settles(t)
	if len(engine.Containers()) != 2 {
		t.Errorf("there is %v", engine.Containers())
	}
	l.End(home)
	l.settles(t)
}
