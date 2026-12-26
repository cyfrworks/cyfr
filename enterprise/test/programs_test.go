// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package test

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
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
		first := n.teller(home)
		n.Eventually("there is another", func() bool { return n.teller(home).PID != first.PID })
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
	if err := n.Bar(t.Context()); err != nil {
		t.Fatal(err)
	}
	parts, err := n.Parts(t.Context())
	if err != nil || len(parts) != 3 {
		t.Fatalf("%v, %v", parts, err)
	}
	for _, home := range n.Homes {
		n.refused(home)
		part := homes.Part{ID: home.ID, Host: home.Host, Home: home.Folder + "/home", Teller: home.Folder + "/teller"}
		if !slices.Contains(parts, part) {
			t.Errorf("a snapshot is of %+v, and not of %+v", parts, part)
		}
	}
	n.plant(n.Homes[2], "denies it is damaged")
	declared, err := n.Unbar(t.Context(), n.Homes[0].ID, n.Homes[1].ID)
	if err != nil || len(declared) != 2 || declared[0].Restore != "rst_1" {
		t.Errorf("%v, %v", declared, err)
	}
	if _, err := n.Unbar(t.Context()); err == nil || !strings.Contains(err.Error(), "it is damaged") {
		t.Errorf("the last was declared: %v", err)
	}
	// Nor by its saying that another was, or two.
	third := n.Homes[2]
	for _, says := range []string{
		"CYFR_RESTORE_ID=" + n.Homes[0].ID + ":rst_1\nCYFR_RESTORE_DECLARED=1", "CYFR_RESTORE_DECLARED=0", "done",
		"CYFR_RESTORE_ID=" + third.ID + ":rst_1\nCYFR_RESTORE_ID=" + n.Homes[0].ID + ":rst_1\nCYFR_RESTORE_DECLARED=2",
	} {
		n.plant(third, "says "+says)
		if declared, err := n.Unbar(t.Context(), third.ID); err == nil {
			t.Errorf("by %q it was declared: %v", says, declared)
		}
	}
	n.refused(third)
	n.ask(n.Homes[0].Host, "/")
}

func TestAHomeThatIsRemovedLeavesNothing(t *testing.T) {
	t.Parallel()
	n := start(t, 2, nil)
	home := n.Homes[0]
	n.ask(home.Host, "/")
	if err := n.Remove(t.Context(), home.ID); err == nil {
		t.Error("it was removed while it was open")
	}
	if err := n.close(home); err != nil {
		t.Error(err)
	}
	listed, err := n.List()
	if err != nil || len(listed) != 2 || listed[0].Host != home.Host || listed[0].Bytes <= listed[1].Bytes {
		t.Errorf("%+v, %v", listed, err)
	}
	if err := n.Remove(t.Context(), home.ID); err != nil {
		t.Error(err)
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
	// fails is a Locus that cannot be made.
	fails error
}

const islandSecret = "0f0e0d0c0b0a09080706050403020100000102030405060708090a0b0c0d0e0f"

func (i *islands) does(what string) error {
	i.mu.Lock()
	defer i.mu.Unlock()
	i.did = append(i.did, what)
	return nil
}

func (i *islands) Make(context.Context, store.Home) error {
	return errors.Join(i.does("make"), i.fails)
}
func (i *islands) Unmake(context.Context, store.Home) error { return i.does("unmake") }
func (i *islands) Begin(store.Home)                         { _ = i.does("begin") }
func (i *islands) End(store.Home)                           { _ = i.does("end") }
func (i *islands) Kept(_ context.Context, home store.Home) (string, error) {
	return "/volumes/" + home.ID, nil
}
func (i *islands) Endpoint(store.Home) (*control.Locus, error) {
	if i.none {
		return nil, nil
	}
	return &control.Locus{
		Worker: "http://10.212.0.2:4200", Service: "wrk_locus", HostAPI: "http://10.212.0.1:4300", HostBind: "10.212.0.1:4300", Secret: islandSecret,
	}, nil
}

func TestAHomesLocusIsThereWhileItIsOpen(t *testing.T) {
	t.Parallel()
	is := new(islands)
	n := start(t, 1, func(_ *homes.Config, h *homes.Host) { h.Islands = is })
	home := n.Homes[0]
	if got := n.ask(home.Host, "/"); got.Locus != "http://10.212.0.2:4200" {
		t.Errorf("it is told that its Locus is at %q", got.Locus)
	}
	if err := n.close(home); err != nil {
		t.Error(err)
	}
	// Without one it opens too.
	is.none = true
	if got := n.ask(home.Host, "/"); got.Locus != "" {
		t.Errorf("it is told that its Locus is at %q", got.Locus)
	}
	// Its operator asks it for a link, and nothing of it is started for that.
	if _, err := n.SetupLink(t.Context(), home.ID); err != nil {
		t.Error(err)
	}
	if parts, err := n.Parts(t.Context()); err == nil {
		t.Errorf("a snapshot is of %+v", parts)
	}
	if err := n.Bar(t.Context()); err != nil {
		t.Error(err)
	}
	if parts, err := n.Parts(t.Context()); err != nil || parts[0].Kept != "/volumes/"+home.ID {
		t.Errorf("a snapshot is of %+v, %v", parts, err)
	}
	if want := []string{"make", "begin", "end", "begin", "end"}; !slices.Equal(is.did, want) {
		t.Errorf("it did %v, and not %v", is.did, want)
	}
	if strings.Contains(n.Log.String(), islandSecret) {
		t.Error("its secret is written down")
	}
	// One whose Locus cannot be made is not, and leaves nothing.
	is.did, is.fails = nil, errors.New("there is no room")
	if _, err := n.Create(t.Context(), "other.example"); err == nil {
		t.Error("it was made without its Locus")
	}
	if left, err := os.ReadDir(filepath.Join(n.Root, "homes")); err != nil || len(left) != 1 || !slices.Equal(is.did, []string{"make", "unmake"}) {
		t.Errorf("there is %v, %v, after %v", left, err, is.did)
	}
	for _, name := range []string{"hostd.db", "hostd.db-wal"} {
		if text, err := os.ReadFile(filepath.Join(n.Root, name)); err != nil || strings.Contains(string(text), islandSecret) {
			t.Errorf("its secret is in %s, %v", name, err)
		}
	}
	// The next node ends what this one may have left, and one that is removed
	// has none.
	n.Halt()
	is.did = nil
	next := n.Again(func(c *homes.Config) { c.Alone = true })
	if _, err := next.Unbar(t.Context()); err != nil {
		t.Error(err)
	}
	if err := next.Remove(t.Context(), home.ID); err != nil {
		t.Error(err)
	}
	if !slices.Equal(is.did, []string{"end", "unmake"}) {
		t.Errorf("the next one did %v", is.did)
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
