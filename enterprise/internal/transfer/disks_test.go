// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"errors"
	"io/fs"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/place"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

func (s *side) credentials(home string) (all []store.Credential) {
	s.Helper()
	rows, err := s.rows.Credentials()
	if err != nil {
		s.Fatal(err)
	}
	for _, one := range rows {
		if one.Home == home {
			all = append(all, one)
		}
	}
	return all
}

// Where a home keeps something is known on the node it came to as soon as it is that
// one's, and on each it goes on to. A node that it was placed on by another, and that had
// it since, leaves it to the next.
func TestTheNodeThatAHomeGoesToKnowsWhereItKeepsSomething(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	c := at(t, bucket, hosttest.Root(t, ""), nil)
	trusts(t, b, c)
	// It keeps something at a fourth, and at the one that it goes to.
	keeper, err := os.MkdirTemp(t.TempDir(), "k")
	if err != nil {
		t.Fatal(err)
	}
	k := at(t, bucket, keeper, nil)
	trusts(t, a, k)
	for _, one := range []*side{k, b} {
		if _, err := a.rows.Draw(home, one.key.ID(), a.key.ID(), 0); err != nil {
			t.Fatal(err)
		}
	}
	mine := store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 3, Live: true}
	if err := b.rows.Heed(mine, a.key.Public()); err != nil {
		t.Fatal(err)
	}
	was := a.is(host)
	arrives(t, bucket, a, b, home, begins(t, a, b, home, false), was)
	want := []store.Credential{mine, {Home: home, Node: k.key.ID(), By: b.key.ID(), Epoch: 1}}
	if got := b.credentials(home); len(got) != 2 || got[0] != want[0] && got[1] != want[0] || got[0] != want[1] && got[1] != want[1] {
		t.Errorf("it holds %+v, and not %+v", got, want)
	}
	// What is owed to those is for whoever speaks with them: no transfer waits for it.
	if all, err := a.rows.Handed(a.key.ID()); err != nil || len(all) != 2 {
		t.Errorf("it owes %+v, %v", all, err)
	}
	was = b.is(host)
	arrives(t, bucket, b, c, home, begins(t, b, c, home, false), was)
	// And that what it has here is by the word of the node it came from.
	last := []store.Credential{{Home: home, Node: k.key.ID(), By: c.key.ID(), Epoch: 1}, {Home: home, Node: c.key.ID(), By: b.key.ID(), Epoch: 1}}
	if got := c.credentials(home); len(got) != 2 || !slices.Contains(got, last[0]) || !slices.Contains(got, last[1]) {
		t.Errorf("the last holds %+v", got)
	}
	for _, got := range b.credentials(home) {
		if got.Node == b.key.ID() && got != (store.Credential{Home: home, Node: b.key.ID(), By: c.key.ID(), Epoch: 4}) {
			t.Errorf("the one before holds %+v", got)
		}
	}
}

// The nodes are said with the hand-over alone, and each once.
func TestWhatIsSaidOfWhereAHomeKeepsSomethingIsHeldToItsForm(t *testing.T) {
	one, two, rev := strings.Repeat("0", 32), strings.Repeat("1", 32), int64(0)
	is := said{Home: "abcdefghijklmnop", Host: host, KID: "kid", Generation: 1, AuthorityRev: &rev}
	for what, of := range map[string]struct {
		nodes []string
		is    bool
	}{
		"none": {nil, true}, "one": {[]string{one}, true}, "two": {[]string{one, two}, true},
		"one twice": {[]string{one, one}, false}, "in no order": {[]string{two, one}, false}, "what is none": {[]string{"../k"}, false}, "nothing": {[]string{""}, false},
	} {
		is.Nodes = of.nodes
		if is.Has(handedOff) != of.is {
			t.Errorf("%s: %v", what, !of.is)
		}
		is.Bundle = []byte("sealed")
		if is.Has(bundle) != (of.nodes == nil) {
			t.Errorf("%s, with what is sealed", what)
		}
		is.Bundle = nil
	}
}

// Where it cannot be written down there, the home does not come before it can.
func TestAHomeDoesNotComeBeforeItIsKnownWhereItKeepsSomething(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	k := strings.Repeat("a", 32)
	if err := a.rows.Inherit(home, a.key.ID(), []string{k}); err != nil {
		t.Fatal(err)
	}
	fails := make(chan struct{})
	b.wraps = func(rows Rows) Rows { return forgetful{rows, fails} }
	b.again()
	was := a.is(host)
	id := begins(t, a, b, home, false)
	eventually(t, "it says why", func() bool { return strings.Contains(b.why(id), "the disk says no") }, a, b)
	if row := b.transfer(id); row.State != store.TransferPreparing {
		t.Errorf("it is %s", row.State)
	}
	close(fails)
	arrives(t, bucket, a, b, home, id, was)
	if got := b.credentials(home); len(got) != 2 || !slices.ContainsFunc(got, func(c store.Credential) bool { return c.Node == k && c.By == b.key.ID() }) {
		t.Errorf("it holds %+v", got)
	}
}

// forgetful writes nowhere down that a home keeps something, before it is told to.
type forgetful struct {
	Rows
	until chan struct{}
}

func (f forgetful) Inherit(home, by string, nodes []string) error {
	select {
	case <-f.until:
		return f.Rows.Inherit(home, by, nodes)
	default:
		return errors.New("the disk says no")
	}
}

// disk is where a person's disk of the home is on the node.
func (s *side) disk(home string) string {
	return filepath.Join(s.root, "locus", "private", "kept", home, strings.Repeat("0a", 32), "note")
}

// has fails unless the disk of the home on the node is as it was, or is gone.
func (s *side) has(when, home string, is bool) {
	s.Helper()
	text, err := os.ReadFile(s.disk(home))
	if is && (err != nil || string(text) != s.root) || !is && !errors.Is(err, fs.ErrNotExist) {
		s.Errorf("%s: the disk on %s is %q, %v", when, s.root, text, err)
	}
}

// disks are two nodes that each have a Locus with a disk of the home: the one that has
// the home, and the one that it goes to, on which that one had it be placed.
func disks(t *testing.T) (bucket *replicatest.Bucket, a, b *side, home string) {
	t.Helper()
	bucket, a, b, home = two(t)
	for _, one := range []*side{a, b} {
		one.stops()
		locus := &locusdir.Locus{At: "locus.example", Folder: filepath.Join(one.root, "locus"), Log: slog.New(slog.NewJSONHandler(one.log, nil))}
		if err := errors.Join(locus.Make(), os.MkdirAll(filepath.Dir(one.disk(home)), 0o700), os.WriteFile(one.disk(home), []byte(one.root), 0o600)); err != nil {
			t.Fatal(err)
		}
		one.host.Locus = locus
		one.starts()
	}
	if err := b.rows.Heed(store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 1}, a.key.Public()); err != nil {
		t.Fatal(err)
	}
	return bucket, a, b, home
}

// The disks that a home's people have on the node it goes to are theirs all the way, and
// go with the home where that is removed. Those on the node it leaves are deleted once the
// home is open on the other, and no sooner.
func TestTheDisksOnTheNodeThatAHomeGoesToGoOnWithIt(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := disks(t)
	was := a.is(host)
	if _, err := a.Begin(t.Context(), home, b.key.ID(), false); !errors.Is(err, homes.ErrPrograms) {
		t.Errorf("it goes without what it keeps, and nobody said so: %v", err)
	}
	free := holds(bucket, puts(importKey))
	id := begins(t, a, b, home, true)
	b.comes(id, store.TransferPreparing)
	eventually(t, "it is made there", func() bool { return b.transfer(id).KID != "" }, b)
	b.has("once it is made there", home, true)
	free()
	free = holds(bucket, puts(routed))
	a.comes(id, store.TransferClaimed)
	b.comes(id, store.TransferRouted)
	a.has("before it is known to be open there", home, true)
	b.has("once it is open", home, true)
	free()
	arrives(t, bucket, a, b, home, id, was)
	a.has("once it has gone", home, false)
	b.has("once it has come", home, true)
	if b.is(host).Locus == "" {
		t.Error("it has come, and has no Locus where its people's disks are")
	}
	if err := b.Node.Remove(t.Context(), home); err != nil {
		t.Error(err)
	}
	b.has("once it is removed", home, false)
}

// A home that does not come after all leaves its people's disks as they were, on both
// nodes. Where it was not taken away whole there, what is left of it is the transfer's to
// take away: no operator's word, and no home that is to have its name, deletes them.
func TestTheDisksOfAHomeThatDoesNotComeStayWhereTheyAre(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := disks(t)
	free := make(chan struct{})
	b.change = func(config *homes.Config, _ *homes.Host) { config.Rows = stuck{config.Rows, free} }
	b.again()
	was := a.is(host)
	holds(bucket, puts(bundle))
	id := begins(t, a, b, home, true)
	a.comes(id, store.TransferDraining)
	if err := a.Abandon(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is all gone there but its row", func() bool { return strings.Contains(b.why(id), "the disk says no") }, a, b)
	if err := b.Node.Remove(t.Context(), home); !errors.Is(err, store.ErrTransferring) {
		t.Errorf("its operator removes what is left of it: %v", err)
	}
	if _, err := b.Create(t.Context(), host); !errors.Is(err, store.ErrTransferring) {
		t.Errorf("another has its name: %v", err)
	}
	b.has("while its row is there", home, true)
	close(free)
	b.comes(id, store.TransferAbandoned)
	b.gone(home)
	a.has("once it stays", home, true)
	b.has("once it does not come", home, true)
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it is %+v, and was %+v", is, was)
	}
}

// The node that a home left has yet to take the last of it away. Until that is done, however
// long it takes and however often it is begun, nobody has the home be placed there: what is
// deleted then is what the home had before, and no disk that was made since.
func TestNoHomeIsPlacedWhereTheLastOfItIsStillToGo(t *testing.T) {
	t.Parallel()
	_, a, b, home := disks(t)
	free := make(chan struct{})
	a.change = func(config *homes.Config, _ *homes.Host) { config.Rows = stuck{config.Rows, free} }
	a.again()
	id := begins(t, a, b, home, true)
	b.comes(id, store.TransferDone)
	places := func(epoch int64) error {
		return a.rows.Heed(store.Credential{Home: home, Node: a.key.ID(), By: b.key.ID(), Epoch: epoch, Live: true}, b.key.Public())
	}
	for _, when := range []string{"as it is", "started again"} {
		eventually(t, "all is gone but its row", func() bool { return strings.Contains(a.why(id), "the disk says no") }, a, b)
		a.has(when, home, false)
		if err := places(1); !errors.Is(err, store.ErrOwn) {
			t.Errorf("%s: it is placed there: %v", when, err)
		}
		a.again()
	}
	close(free)
	a.comes(id, store.TransferDone)
	a.gone(home)
	if err := errors.Join(places(1), os.MkdirAll(filepath.Dir(a.disk(home)), 0o700), os.WriteFile(a.disk(home), []byte(a.root), 0o600)); err != nil {
		t.Fatal(err)
	}
	a.again()
	a.has("made since", home, true)
}

// What is kept where a home goes to is not the home's by its id: another node had it be there,
// or nobody knows whose it is. The home does not come, and whoever sends it is told. It does
// once the operator there says that it is by the word of the node that the home comes from.
func TestAHomeDoesNotGetTheDisksOfAnother(t *testing.T) {
	t.Parallel()
	for what, by := range map[string]bool{"a third node's": true, "nobody's": false} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := disks(t)
			whose := "nothing says whose it is"
			if err := b.rows.Forgot(home, b.key.ID(), a.key.ID()); err != nil {
				t.Fatal(err)
			}
			if by {
				c := at(t, bucket, hosttest.Root(t, ""), nil)
				trusts(t, b, c)
				whose = "by the word of the node " + c.key.ID()
				if err := b.rows.Heed(store.Credential{Home: home, Node: b.key.ID(), By: c.key.ID(), Epoch: 1}, c.key.Public()); err != nil {
					t.Fatal(err)
				}
			}
			was := a.is(host)
			id := begins(t, a, b, home, true)
			a.comes(id, store.TransferAbandoned)
			if why := a.why(id); !strings.Contains(why, whose) || !strings.Contains(why, "node rebind "+home) {
				t.Errorf("it does not come since %q", why)
			}
			b.gone(home)
			a.has("once it stays", home, true)
			b.has("once it does not come", home, true)
			if err := place.Rebind(t.Context(), b.rows, b.host.Locus.(*locusdir.Locus), b.key.ID(), home, a.key.ID()); err != nil {
				t.Fatal(err)
			}
			arrives(t, bucket, a, b, home, begins(t, a, b, home, true), was)
			b.has("once it has come", home, true)
			if b.is(host).Locus == "" {
				t.Error("it has come, and has no Locus where its people's disks are")
			}
		})
	}
}

// What is kept under a home's id where it is, by a third node's word, is neither deleted as the
// home leaves nor the next node's by that.
func TestWhatIsAnothersStaysWhereAHomeLeaves(t *testing.T) {
	t.Parallel()
	_, a, b, home := disks(t)
	third := store.Credential{Home: home, Node: a.key.ID(), By: strings.Repeat("c", 32), Epoch: 1}
	if err := a.rows.Inherit(home, third.By, []string{third.Node}); err != nil {
		t.Fatal(err)
	}
	a.again()
	if a.is(host).Locus != "" {
		t.Error("the home has a Locus where another's disks are kept under its id")
	}
	id := begins(t, a, b, home, true)
	a.comes(id, store.TransferDone)
	a.gone(home)
	a.has("once it has gone", home, true)
	if got := a.credentials(home); !slices.Contains(got, third) {
		t.Errorf("it holds %+v", got)
	}
	if text := a.log.String(); !strings.Contains(text, "node rebind "+home) || !strings.Contains(text, third.By) {
		t.Errorf("nobody is told whose it is\n%s", text)
	}
}

// Where the home's claim is not to be written as one that is removed, its disks are there
// still, and go once it is.
func TestAHomeThatIsNotKnownToBeRemovedKeepsItsDisks(t *testing.T) {
	t.Parallel()
	bucket, a, _, home := disks(t)
	free := holds(bucket, func(method, key string, _ []byte) bool {
		return method == http.MethodPut && strings.HasSuffix(key, "/claim")
	})
	if err := a.Node.Remove(t.Context(), home); err == nil || claimOf(t, bucket, home).Retired {
		t.Fatalf("it is removed: %v", err)
	}
	a.has("while its claim stands", home, true)
	free()
	if err := a.Node.Remove(t.Context(), home); err != nil {
		t.Error(err)
	}
	a.has("once it is removed", home, false)
}

// stuck does not have the row of a home be gone, before it is told to.
type stuck struct {
	homes.Rows
	until chan struct{}
}

func (s stuck) Remove(id string) error {
	select {
	case <-s.until:
		return s.Rows.Remove(id)
	default:
		return errors.New("the disk says no")
	}
}
