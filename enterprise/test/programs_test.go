// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package test

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/locus"
	"github.com/cyfrworks/cyfr/enterprise/internal/locus/locustest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

func (n node) teller(home hosttest.Home) fakehome.Teller {
	n.T.Helper()
	if is := n.ask(home.Host, "/teller").Teller; is != nil {
		return *is
	}
	n.T.Fatalf("%s has no teller", home.Host)
	return fakehome.Teller{}
}

func TestEveryOpenHomeHasATellerOfItsOwn(t *testing.T) {
	t.Parallel()
	n := start(t, 2, nil)
	home, other := n.Homes[0], n.Homes[1]
	is, others := n.teller(home), n.teller(other)
	if is.PID == others.PID || is.Starts != 1 || others.Starts != 1 {
		t.Errorf("they are %+v and %+v", is, others)
	}
	if is.Status["NoNewPrivs"] != "1" {
		t.Error("it may gain a privilege")
	}
	was := n.ask(home.Host, "/")
	if os.Geteuid() == 0 {
		if row := n.Rows()[home.ID]; is.UID != row.UIDTeller || is.GID != row.UIDCyfrd || strings.Trim(is.Status["CapPrm"], "0") != "" {
			t.Errorf("it is user %d of group %d, with %s", is.UID, is.GID, is.Status["CapPrm"])
		}
	}
	if n.Grouped {
		for pid, one := range map[int]struct{ name, memory string }{was.PID: {"cyfrd", "2147483648"}, is.PID: {"teller", "268435456"}} {
			group, err := os.ReadFile(fmt.Sprintf("/proc/%d/cgroup", pid))
			path := strings.TrimPrefix(strings.TrimSpace(string(group)), "0::")
			if err != nil || !strings.HasSuffix(path, "/homes/"+home.ID+"/"+one.name) {
				t.Errorf("process %d is in %s, %v", pid, group, err)
			}
			if most, err := os.ReadFile("/sys/fs/cgroup" + path + "/memory.max"); err != nil || strings.TrimSpace(string(most)) != one.memory {
				t.Errorf("%s may have %s bytes, %v", one.name, most, err)
			}
		}
	}
	if err := n.close(home); err != nil {
		t.Error(err)
	}
	if !hosttest.Gone(is.PID) || !hosttest.Gone(was.PID) || hosttest.Gone(others.PID) {
		t.Error("what is there is not what is to be")
	}
	if again := n.teller(home); again.Starts != 2 {
		t.Errorf("it is there again as %+v", again)
	}
}

func TestATellerThatEndsIsThereAgainBesideTheSameHome(t *testing.T) {
	t.Parallel()
	n := start(t, 2, nil)
	for i, fault := range []string{"once stays 1500 0", "once stays 100 1"} { // idle, and faulty
		home := n.Homes[i]
		n.plantIn(home, "teller", fault, n.Rows()[home.ID].UIDTeller)
		was := n.ask(home.Host, "/")
		// The first may be gone by the time that anybody looks.
		n.Eventually("there is another", func() bool { return n.teller(home).Starts == 2 })
		if is := n.ask(home.Host, "/teller"); is.PID != was.PID || is.Teller.Starts != 2 {
			t.Errorf("the home is %+v beside %+v", is, is.Teller)
		}
	}
	if warned := strings.Count(n.Log.String(), "a teller is started again"); warned != 1 {
		t.Errorf("%d of them are faults in\n%s", warned, n.Log)
	}
}

func TestATellerThatRefusesIsItsOperatorsToSeeTo(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	home := n.Homes[0]
	n.plantIn(home, "teller", "once end 78 the keyring is of another home", n.Rows()[home.ID].UIDTeller)
	if after := n.refused(home); after != 60 {
		t.Errorf("told to come back after %d s", after)
	}
	if row := n.Rows()[home.ID]; row.State != store.Closed || !row.Reported {
		t.Errorf("it is written down as %+v", row)
	}
	if log := n.Log.String(); !strings.Contains(log, `its teller ended with 78, and said \"faketeller: the keyring is of another home\"`) {
		t.Errorf("its operator is told\n%s", log)
	}
	if err := n.Open(t.Context(), home.ID); err != nil {
		t.Error(err)
	}
}

// The link is the home's own to make, and in nobody's hands but whose it was
// asked by.
func TestASetupLinkIsMadeByTheHomeAndToldOnce(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	home := n.Homes[0]
	first := n.ask(home.Host, "/")
	links := map[string]bool{}
	for range 2 {
		link, err := n.SetupLink(t.Context(), home.ID)
		if err != nil || !strings.HasPrefix(link, "https://"+home.Host+"/") || links[link] {
			t.Errorf("%q, %v", link, err)
		}
		links[link] = true
	}
	if !hosttest.Gone(first.PID) {
		t.Error("the home was open meanwhile")
	}
	if again := n.ask(home.Host, "/"); again.Generation != 2 {
		t.Errorf("it opened again as %+v", again)
	}
	for _, one := range []struct{ fault, says string }{
		{"says something-else", "no link of its own"}, {"says http://" + home.Host + "/something-else", "no link of its own"},
		{"says https://other.example/something-else", "no link of its own"}, {"says", "no link of its own"},
		{"says https://" + home.Host + "/setup\nCYFR_HOME_ID=something-else", "no link of its own"},
		{"says https://" + home.Host + "/setup something-else", "no link of its own"},
		{"denies it has a person already", "it has a person already"},
	} {
		n.plant(home, one.fault)
		if link, err := n.SetupLink(t.Context(), home.ID); err == nil || !strings.Contains(err.Error(), one.says) || strings.Contains(err.Error(), "something-else") {
			t.Errorf("%s: %q, %v", one.fault, link, err)
		}
	}
	// One that does not end is ended with whoever asked.
	n.plant(home, "stuck")
	within, done := context.WithTimeout(t.Context(), 500*time.Millisecond)
	defer done()
	if _, err := n.SetupLink(within, home.ID); err == nil {
		t.Error("it answered")
	}
	n.unplant(home)
	n.ask(home.Host, "/")
	for _, secret := range append(slices.Collect(func(yield func(string) bool) {
		for link := range links {
			if !yield(link) {
				return
			}
		}
	}), "/setup", "a person already", "something-else") {
		if strings.Contains(n.Log.String(), secret) {
			t.Errorf("%q is in\n%s", secret, n.Log)
		}
	}
	err := filepath.WalkDir(n.Root, func(path string, entry os.DirEntry, err error) error {
		if err != nil || !entry.Type().IsRegular() || filepath.Base(path) == "fakehome" {
			return err
		}
		text, err := os.ReadFile(path)
		if strings.Contains(string(text), "/setup") {
			t.Errorf("a link is in %s", path)
		}
		return err
	})
	if err != nil {
		t.Error(err)
	}
}

func TestEveryHomeIsBarredAndDeclaredByItsOwnWord(t *testing.T) {
	t.Parallel()
	n := start(t, 3, nil)
	n.ask(n.Homes[0].Host, "/")
	if held, err := n.Bar(t.Context()); err != nil || len(held) != 3 {
		t.Fatalf("%v are held, %v", held, err)
	}
	for _, home := range n.Homes {
		n.refused(home)
	}
	if parts, err := n.Parts(t.Context()); err == nil {
		t.Errorf("a snapshot of a node that serves is of %v", parts)
	}
	n.plant(n.Homes[2], "denies it is damaged")
	declared, _, err := n.Unbar(t.Context(), n.Homes[0].ID, n.Homes[1].ID)
	if err != nil || len(declared) != 2 || declared[0].Restore != "rst_1" {
		t.Errorf("%v, %v", declared, err)
	}
	if _, _, err := n.Unbar(t.Context()); err == nil || !strings.Contains(err.Error(), "it is damaged") {
		t.Errorf("the last was declared: %v", err)
	}
	// Nor by its saying that another was, or two.
	third := n.Homes[2]
	for _, says := range []string{
		"CYFR_RESTORE_ID=" + n.Homes[0].ID + ":rst_1\nCYFR_RESTORE_DECLARED=1", "CYFR_RESTORE_DECLARED=0", "done",
		// What it says after more than it may is not left out.
		"CYFR_RESTORE_ID=" + third.ID + ":rst_1\nCYFR_RESTORE_DECLARED=1\n" + strings.Repeat("more\n", 13_200) + "CYFR_RESTORE_DECLARED=1",
		"CYFR_RESTORE_ID=" + third.ID + ":rst_1\nCYFR_RESTORE_DECLARED=1\n" + strings.Repeat("more\n", 100_000),
		"CYFR_RESTORE_ID=" + third.ID + ":rst_1\nCYFR_RESTORE_ID=" + n.Homes[0].ID + ":rst_1\nCYFR_RESTORE_DECLARED=2",
	} {
		n.plant(third, "says "+says)
		if declared, _, err := n.Unbar(t.Context(), third.ID); err == nil {
			t.Errorf("by %.200q it was declared: %v", says, declared)
		}
	}
	n.refused(third)
	// A link made before the restore has run would be taken away by it: the
	// home opens once first, and has not been asked for by anybody yet.
	if rows := n.Rows(); !rows[n.Homes[0].ID].Declared || !rows[n.Homes[1].ID].Declared || rows[third.ID].Declared {
		t.Errorf("of which a restore is declared is written down as %+v", rows)
	}
	if link, err := n.SetupLink(t.Context(), n.Homes[1].ID); err != nil || !strings.HasPrefix(link, "https://"+n.Homes[1].Host+"/") {
		t.Errorf("%q, %v", link, err)
	}
	n.ask(n.Homes[0].Host, "/")
	if rows := n.Rows(); rows[n.Homes[0].ID].Declared || rows[n.Homes[1].ID].Declared {
		t.Errorf("homes that have opened since are written down as %+v", rows)
	}
	n.Halt()
	parts, err := n.Again(func(c *homes.Config) { c.Alone = true }).Parts(t.Context())
	if err != nil || len(parts) != 3 {
		t.Fatalf("%v, %v", parts, err)
	}
	for _, home := range n.Homes {
		part := homes.Part{ID: home.ID, Host: home.Host, Home: home.Folder + "/home", Teller: home.Folder + "/teller"}
		if !slices.Contains(parts, part) {
			t.Errorf("a snapshot is of %+v, and not of %+v", parts, part)
		}
	}
}

func TestAHomeThatIsRemovedLeavesNothing(t *testing.T) {
	t.Parallel()
	n := start(t, 2, nil)
	home := n.Homes[0]
	n.ask(home.Host, "/")
	if err := n.close(home); err != nil {
		t.Error(err)
	}
	listed, err := n.List()
	if err != nil || len(listed) != 2 || listed[0].Host != home.Host || listed[0].Bytes <= listed[1].Bytes {
		t.Errorf("%+v, %v", listed, err)
	}
	// One that is open is closed for it, and its processes are gone with it.
	open := n.ask(home.Host, "/")
	if err := n.Remove(t.Context(), home.ID); err != nil {
		t.Error(err)
	}
	if !hosttest.Gone(open.PID) {
		t.Error("it was removed, and its process is there still")
	}
	if _, there := n.Rows()[home.ID]; there {
		t.Error("it has a row")
	}
	if left, err := os.ReadDir(filepath.Join(n.Root, "homes")); err != nil || len(left) != 1 {
		t.Errorf("there is %v, %v", left, err)
	}
	if got, _, err := n.Ask("GET", home.Host, "/", nil); err != nil || got.StatusCode != 421 {
		t.Errorf("its name is answered with %v, %v", got, err)
	}
}

// islands are Loci that are written down and not there.
type islands struct {
	mu   sync.Mutex
	did  []string
	none bool
	// fails is a Locus that cannot be made, and late how long it takes to say
	// that one is to end.
	fails error
	late  time.Duration
}

const islandSecret = "0f0e0d0c0b0a09080706050403020100000102030405060708090a0b0c0d0e0f"

func (i *islands) does(what string) error {
	i.mu.Lock()
	defer i.mu.Unlock()
	i.did = append(i.did, what)
	return nil
}

// take is what they did since it was asked last.
func (i *islands) take() []string {
	i.mu.Lock()
	defer i.mu.Unlock()
	did := i.did
	i.did = nil
	return did
}

func (i *islands) are(change func()) {
	i.mu.Lock()
	defer i.mu.Unlock()
	change()
}

func (i *islands) Make(context.Context, store.Home) error {
	i.mu.Lock()
	fails := i.fails
	i.mu.Unlock()
	return errors.Join(i.does("make"), fails)
}
func (i *islands) Unmake(context.Context, store.Home) error { return i.does("unmake") }
func (i *islands) Begin(store.Home)                         { _ = i.does("begin") }
func (i *islands) End(store.Home) {
	i.mu.Lock()
	late := i.late
	i.mu.Unlock()
	time.Sleep(late)
	_ = i.does("end")
}
func (i *islands) Keeps(context.Context, store.Home, bool) (bool, error) { return false, nil }
func (i *islands) Kept(_ context.Context, home store.Home) (string, error) {
	return "/volumes/" + home.ID, nil
}
func (i *islands) Endpoint(store.Home) *control.Locus {
	i.mu.Lock()
	defer i.mu.Unlock()
	if i.none {
		return nil
	}
	return &control.Locus{
		Worker: "http://10.212.0.2:4200", Service: "wrk_locus", HostAPI: "http://10.212.0.1:4300", HostBind: "10.212.0.1:4300", Secret: islandSecret,
	}
}

func TestAHomesLocusIsThereWhileItIsOpen(t *testing.T) {
	t.Parallel()
	is := new(islands)
	n := start(t, 1, func(_ *homes.Config, h *homes.Host) { h.Islands = is })
	home := n.Homes[0]
	did := func(want ...string) {
		t.Helper()
		if did := is.take(); !slices.Equal(did, want) {
			t.Errorf("it did %v, and not %v", did, want)
		}
	}
	if got := n.ask(home.Host, "/"); got.Locus != "http://10.212.0.2:4200" {
		t.Errorf("it is told that its Locus is at %q", got.Locus)
	}
	if err := n.close(home); err != nil {
		t.Error(err)
	}
	did("make", "begin", "end")
	// Without one it opens too.
	is.are(func() { is.none = true })
	if got := n.ask(home.Host, "/"); got.Locus != "" {
		t.Errorf("it is told that its Locus is at %q", got.Locus)
	}
	// Its operator asks it for a link, and nothing of it is started for that.
	if _, err := n.SetupLink(t.Context(), home.ID); err != nil {
		t.Error(err)
	}
	did()
	if strings.Contains(n.Log.String(), islandSecret) {
		t.Error("its secret is written down")
	}
	// One whose Locus cannot be made is not, and leaves nothing.
	is.are(func() { is.fails = errors.New("there is no room") })
	if _, err := n.Create(t.Context(), "other.example"); err == nil {
		t.Error("it was made without its Locus")
	}
	did("make", "unmake")
	if left, err := os.ReadDir(filepath.Join(n.Root, "homes")); err != nil || len(left) != 1 {
		t.Errorf("there is %v, %v", left, err)
	}
	for _, name := range []string{"hostd.db", "hostd.db-wal"} {
		if text, err := os.ReadFile(filepath.Join(n.Root, name)); err != nil || strings.Contains(string(text), islandSecret) {
			t.Errorf("its secret is in %s, %v", name, err)
		}
	}
	// The next node ends what this one may have left, and one that is removed
	// has none.
	n.Halt()
	next := n.Again(func(c *homes.Config) { c.Alone = true })
	if parts, err := next.Parts(t.Context()); err != nil || parts[0].Kept != "/volumes/"+home.ID {
		t.Errorf("a snapshot is of %+v, %v", parts, err)
	}
	if err := next.Remove(t.Context(), home.ID); err != nil {
		t.Error(err)
	}
	did("end", "unmake")
}

// However long it takes to say that a Locus is to end, that is said before
// the home has ended: before the next one of it begins, and before the node
// has stopped.
func TestALocusEndsBeforeItsHomeHas(t *testing.T) {
	t.Parallel()
	is := &islands{late: 150 * time.Millisecond}
	n := start(t, 1, func(_ *homes.Config, h *homes.Host) { h.Islands = is })
	home := n.Homes[0]
	for range 2 {
		n.ask(home.Host, "/")
		if err := n.close(home); err != nil {
			t.Error(err)
		}
		if got := n.ask(home.Host, "/"); got.Locus == "" {
			t.Error("it has none")
		}
	}
	if err := n.Stop(t.Context()); err != nil {
		t.Error(err)
	}
	if did, want := is.take(), []string{"make", "begin", "end", "begin", "end", "begin", "end"}; !slices.Equal(did, want) {
		t.Errorf("it did %v, and not %v", did, want)
	}
	// One whose process does not start is as over.
	is = new(islands)
	n = start(t, 1, func(_ *homes.Config, h *homes.Host) { h.Islands, h.Cyfrd = is, "/none" })
	n.refused(n.Homes[0])
	if did, want := is.take(), []string{"make", "begin", "end"}; !slices.Equal(did, want) {
		t.Errorf("it did %v, and not %v", did, want)
	}
}

// A home is woken by the clock whatever the container engine does.
func TestAHomeWakesWhileTheEngineAnswersNobody(t *testing.T) {
	engine := locustest.New(t)
	loci, err := locus.New(locus.Config{
		Engine: locus.Engine{Socket: engine.Socket}, Image: "locus", Net: netip.MustParsePrefix("10.212.0.0/16"), Log: slog.New(slog.DiscardHandler),
	})
	if err != nil {
		t.Fatal(err)
	}
	n := start(t, 1, func(c *homes.Config, h *homes.Host) { h.Islands, c.Islands = loci, loci.Islands() })
	home := n.Homes[0]
	n.ask(home.Host, "/")
	if err := n.close(home); err != nil {
		t.Error(err)
	}
	engine.Hang(true)
	// Whoever waited for it would for as long as it is asked, which is many
	// times that.
	const within = time.Second
	took, got, _, err := n.Times(home.Host, "/")
	if err != nil || got.StatusCode != http.StatusOK || took > within {
		t.Errorf("%v, %v, after %s", got, err, took)
	}
	began := time.Now()
	if err := n.close(home); err != nil || time.Since(began) > within {
		t.Errorf("it closed with %v, after %s", err, time.Since(began))
	}
}

// Whatever an operator has a home's own program do is ended with the node,
// and is gone before that has stopped.
func TestANodeThatStopsEndsWhatAnOperatorHasUnderWay(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	home := n.Homes[0]
	n.plant(home, "stuck")
	asked := make(chan error, 1)
	go func() {
		_, err := n.SetupLink(t.Context(), home.ID)
		asked <- err
	}()
	pid := 0
	n.Eventually("its program is at it", func() bool {
		text, _ := os.ReadFile(filepath.Join(home.Folder, "home", "stuck"))
		pid, _ = strconv.Atoi(string(text))
		return pid > 0
	})
	if err := n.Stop(t.Context()); err != nil {
		t.Error(err)
	}
	if !hosttest.Gone(pid) {
		t.Error("it has stopped, and the program is there still")
	}
	if err := <-asked; err == nil || !strings.Contains(err.Error(), "stopping") {
		t.Errorf("whoever asked is told %v", err)
	}
}

// group is where the kernel puts the home's process.
func (n node) group(home hosttest.Home) string {
	n.T.Helper()
	text, err := os.ReadFile(fmt.Sprintf("/proc/%d/cgroup", n.ask(home.Host, "/").PID))
	if err != nil {
		n.T.Fatal(err)
	}
	group := filepath.Join("/sys/fs/cgroup", strings.TrimPrefix(strings.TrimSpace(string(text)), "0::"))
	if filepath.Base(group) != "cyfrd" || filepath.Base(filepath.Dir(group)) != home.ID {
		n.T.Fatalf("the home's process is in %s", group)
	}
	return group
}

// What cannot be taken away of a home's groups is no clean end, and is not in
// the next one's way once it is gone.
func TestAGroupThatDoesNotGoIsSaid(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	if !n.Grouped {
		t.Skip("no process has a group here")
	}
	home := n.Homes[0]
	group := n.group(home)
	// Hold the old cgroup's inode so it cannot be reused for the new group.
	old, err := os.Open(group)
	if err != nil {
		t.Fatal(err)
	}
	defer old.Close()
	before, err := old.Stat()
	if err != nil {
		t.Fatal(err)
	}
	inside := filepath.Join(group, "inside")
	if err := os.Mkdir(inside, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := n.Close(t.Context(), home.ID); err == nil || !strings.Contains(err.Error(), "/cyfrd") {
		t.Errorf("it closed with %v", err)
	}
	if err := os.Remove(inside); err != nil {
		t.Error(err)
	}
	if err := n.Open(t.Context(), home.ID); err != nil {
		t.Fatal(err)
	}
	after, err := os.Stat(group)
	if err != nil {
		t.Fatal(err)
	}
	if os.SameFile(before, after) {
		t.Error("it opened in the old group")
	}
	// One that does not start leaves no group.
	other := start(t, 1, func(_ *homes.Config, h *homes.Host) { h.Cyfrd = "/none" })
	other.refused(other.Homes[0])
	left := filepath.Join(filepath.Dir(filepath.Dir(group)), other.Homes[0].ID)
	if _, err := os.Stat(left); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("its group %s: got %v, want it gone", left, err)
	}
}

func TestAHomeKeepsItsRowUntilItsGroupIsGone(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	if !n.Grouped {
		t.Skip("no process has a group here")
	}
	home := n.Homes[0]
	group := n.group(home)
	parent := filepath.Dir(group)
	inside := filepath.Join(group, "inside")
	beside := filepath.Join(parent, "inside")
	t.Cleanup(func() {
		for _, path := range []string{inside, beside, group, parent} {
			_ = os.Remove(path)
		}
	})
	if err := os.Mkdir(inside, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := n.Close(t.Context(), home.ID); err == nil || !strings.Contains(err.Error(), group) {
		t.Fatalf("it closed with %v", err)
	}
	blocked := func(path string) {
		t.Helper()
		if err := n.Remove(t.Context(), home.ID); err == nil || !strings.Contains(err.Error(), path) {
			t.Fatalf("it was removed with %v", err)
		}
		if row := n.Rows()[home.ID]; row.State != store.Removed {
			t.Errorf("its row is %+v", row)
		}
		if _, err := os.Stat(home.Folder); err != nil {
			t.Errorf("its folder: %v", err)
		}
	}
	blocked(group)
	if err := os.Remove(inside); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(beside, 0o755); err != nil {
		t.Fatal(err)
	}
	blocked(parent)
	if err := os.Remove(beside); err != nil {
		t.Fatal(err)
	}
	if err := n.Remove(t.Context(), home.ID); err != nil {
		t.Fatal(err)
	}
	if _, present := n.Rows()[home.ID]; present {
		t.Error("its row is there still")
	}
	if _, err := os.Stat(parent); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("its group: got %v, want it gone", err)
	}
}

// What an earlier node left has as long as it is given to end by itself, and
// is killed then. That is before the next node opens anything.
func TestANodeThatStartsEndsWhatIsLeftOfAHome(t *testing.T) {
	t.Parallel()
	const within = 700 * time.Millisecond
	n := start(t, 2, func(_ *homes.Config, h *homes.Host) { h.DrainWithin = within })
	if !n.Grouped {
		t.Skip("no process has a group here to be found by")
	}
	home := n.Homes[0]
	n.Halt()
	groups := hosttest.Groups(t)
	folder, err := groups.Group(home.ID, "cyfrd").Make(homes.HomeLimits)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	left := exec.Command("/bin/sleep", "60")
	left.SysProcAttr = &syscall.SysProcAttr{Setsid: true, UseCgroupFD: true, CgroupFD: int(folder.Fd())}
	if err := left.Start(); err != nil {
		t.Fatal(err)
	}
	ended := make(chan time.Time, 1)
	began := time.Now()
	go func() {
		_ = left.Wait()
		ended <- time.Now()
	}()
	n.Again(nil)
	if took := time.Since(began); took < within {
		t.Errorf("it began after %s", took)
	}
	if after := (<-ended).Sub(began); after < within {
		t.Errorf("it was killed after %s", after)
	}
}
