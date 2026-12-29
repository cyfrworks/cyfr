// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"errors"
	"os"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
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
