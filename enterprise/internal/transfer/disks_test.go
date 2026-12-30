// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"errors"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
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
	if all, err := a.rows.Handed(a.key.ID()); err != nil || len(all) != 2 || all[0].To != b.key.ID() {
		t.Errorf("it owes %+v, %v", all, err)
	}
	was = b.is(host)
	arrives(t, bucket, b, c, home, begins(t, b, c, home, false), was)
	if got := c.credentials(home); len(got) != 1 || got[0] != (store.Credential{Home: home, Node: k.key.ID(), By: c.key.ID(), Epoch: 1}) {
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
	if got := b.credentials(home); len(got) != 1 || got[0].Node != k {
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

// secret is what the node's Locus knows a home by that another node has it know.
var secret = strings.Repeat("0a", 32)

// placed fails unless the node's Locus knows the home by the other node's word, or by it
// no more.
func (s *side) placed(when, home string, is bool) {
	s.Helper()
	text, err := os.ReadFile(filepath.Join(s.root, "locus", "homes", home+".json"))
	if err != nil && !errors.Is(err, fs.ErrNotExist) || strings.Contains(string(text), secret) != is {
		s.Errorf("%s: its Locus knows it by %q, %v", when, text, err)
	}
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
	if err := errors.Join(b.rows.Heed(store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 1, Live: true}, a.key.Public()), b.host.Locus.(*locusdir.Locus).Give(home, secret)); err != nil {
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
	b.again()
	b.comes(id, store.TransferPreparing)
	b.placed("while it is open where it was", home, true)
	free()
	free = holds(bucket, puts(routed))
	a.comes(id, store.TransferClaimed)
	b.comes(id, store.TransferRouted)
	a.has("before it is known to be open there", home, true)
	b.has("once it is open", home, true)
	b.placed("once it is open", home, false)
	free()
	arrives(t, bucket, a, b, home, id, was)
	a.has("once it has gone", home, false)
	b.has("once it has come", home, true)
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
	b.placed("once it does not come", home, true)
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it is %+v, and was %+v", is, was)
	}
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
