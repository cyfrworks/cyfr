// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"errors"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
)

func credentials(t *testing.T, s *Store) []Credential {
	t.Helper()
	all, err := s.Credentials()
	must(t, err)
	return all
}

// heeds is what the store makes of a word of a home's credential here.
func heeds(s *Store, home, by string, epoch int64, live bool) error {
	_, kept, err := s.Known(home, "here") // Something is, once it was known here.
	if err != nil {
		return err
	}
	return s.Heed(Credential{Home: home, Node: "here", By: node(by).ID, Epoch: epoch, Live: live}, public(by), kept, nil)
}

func TestAnEpochIsHeededOnceAndNoEarlierOneAfterIt(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	trusts(t, s, "one", "two")
	const of = "abcdefghijklmnop"
	behind := func(err error, epoch int64) {
		t.Helper()
		var is *Behind
		if !errors.As(err, &is) || is.Epoch != epoch {
			t.Errorf("it is %v, and not behind %d", err, epoch)
		}
	}
	must(t, heeds(s, of, "one", 5, true))
	for _, epoch := range []int64{5, 4, 1, 0, -1} {
		behind(heeds(s, of, "one", epoch, true), 5)
		behind(heeds(s, of, "one", epoch, false), 5)
	}
	// It has ended, and no earlier word has it live again, after the file is opened
	// again too.
	must(t, heeds(s, of, "one", 6, false))
	must(t, s.Close())
	s = open(t, path)
	behind(heeds(s, of, "one", 5, true), 6)
	behind(heeds(s, of, "one", 6, true), 6)
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{of, "here", node("one").ID, 6, false, 0}}) {
		t.Errorf("it holds %+v", got)
	}
	// No other node that is trusted here says anything of it, by whichever epoch: not
	// while it is live, nor once it has ended, nor that it has.
	other := func(when string) {
		t.Helper()
		before := credentials(t, s)
		for _, epoch := range []int64{1, 7, 99} {
			for _, live := range []bool{true, false} {
				if err := heeds(s, of, "two", epoch, live); !errors.As(err, new(*Elses)) {
					t.Errorf("%s, another of %d, %v: %v", when, epoch, live, err)
				}
			}
		}
		if got := credentials(t, s); !reflect.DeepEqual(got, before) {
			t.Errorf("%s it holds %+v", when, got)
		}
	}
	other("once it has ended")
	must(t, heeds(s, of, "one", 7, true))
	other("while it is live")
	if is, there, err := s.Known(of, "here"); err != nil || !there || is != (Credential{of, "here", node("one").ID, 7, true, 0}) {
		t.Errorf("it is %+v, %v, %v", is, there, err)
	}
	if _, there, err := s.Known("ponmlkjihgfedcba", "here"); err != nil || there {
		t.Errorf("another is known: %v", err)
	}
	if err := heeds(s, of, "three", 100, true); !errors.Is(err, ErrUntrusted) {
		t.Errorf("a node that nobody trusts is heeded: %v", err)
	}
	if err := s.Heed(Credential{of, "here", node("one").ID, 100, true, 0}, public("two"), true, nil); !errors.Is(err, ErrUntrusted) {
		t.Errorf("a node by another's key is heeded: %v", err)
	}
	// A node that is trusted no more has nothing live, and whose the home was stays.
	must(t, s.Untrust(node("one").ID))
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{of, "here", node("one").ID, 7, false, 0}}) {
		t.Errorf("it holds %+v", got)
	}
	other("once its node is trusted no more")
	trusts(t, s, "one")
	behind(heeds(s, of, "one", 7, true), 7)
	must(t, heeds(s, of, "one", 8, true))
}

func TestAHomeOfThisNodesOwnIsKnownHereByNoOthersWord(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one")
	own := home(1)
	must(t, s.Add(own))
	if err := heeds(s, own.ID, "one", 1, true); !errors.Is(err, ErrOwn) {
		t.Errorf("it is %v", err)
	}
	if got := credentials(t, s); len(got) != 0 {
		t.Errorf("it holds %+v", got)
	}
	// What was live before the home came here ends, by the node whose word it was.
	const next = "ponmlkjihgfedcba"
	must(t, heeds(s, next, "one", 1, true))
	came := home(2)
	came.ID = next
	must(t, s.Add(came))
	if is, _, err := s.Known(next, "here"); err != nil || is.Live {
		t.Errorf("it is live by another's word: %v", err)
	}
	if err := heeds(s, next, "one", 2, false); !errors.Is(err, ErrOwn) {
		t.Errorf("it is %v", err)
	}
	if got := credentials(t, s); len(got) != 1 || got[0].Live || got[0].Epoch != 2 {
		t.Errorf("it holds %+v", got)
	}
}

func TestWhatIsSaidOfACredentialHasALaterEpochEachTime(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	trusts(t, s, "one")
	own, at := home(1), node("one").ID
	if _, err := s.Draw(own.ID, at, "here", 0); !errors.Is(err, ErrRemoved) {
		t.Errorf("of a home that is not here: %v", err)
	}
	must(t, s.Add(own))
	if _, err := s.Draw(own.ID, node("two").ID, "here", 0); !errors.Is(err, ErrUntrusted) {
		t.Errorf("for a node that nobody trusts: %v", err)
	}
	draws := func(after, want int64) {
		t.Helper()
		if epoch, err := s.Draw(own.ID, at, "here", after); err != nil || epoch != want {
			t.Errorf("after %d it is %d, %v, and not %d", after, epoch, err, want)
		}
	}
	draws(0, 1)
	draws(0, 2)
	draws(40, 41)
	draws(7, 42)
	if epoch, err := s.Withdraw(own.ID, at, 0); err != nil || epoch != 43 {
		t.Errorf("its end is of %d, %v", epoch, err)
	}
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{own.ID, at, "here", 43, true, 0}}) {
		t.Errorf("before it is known to have ended it holds %+v", got)
	}
	must(t, s.Ended(own.ID, at))
	must(t, s.Close())
	s = open(t, path)
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{own.ID, at, "here", 43, false, 0}}) {
		t.Errorf("it holds %+v", got)
	}
	draws(0, 44)
	if _, err := s.Withdraw(own.ID, node("two").ID, 0); err == nil {
		t.Error("one that never was is withdrawn")
	}
}

func TestHowThisNodeStandsIsThereAfterTheFileIsOpenedAgain(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	for _, is := range []Drain{DrainReady, DrainDraining, Drained, DrainReady} {
		must(t, s.SetDrain(is))
		must(t, s.Close())
		s = open(t, path)
		if got, err := s.Drain(); err != nil || got != is {
			t.Errorf("it is %s, %v, and not %s", got, err, is)
		}
	}
	if s.SetDrain("gone") == nil {
		t.Error("it stands as no node does")
	}
	for _, one := range []struct{ least, want int64 }{{0, 1}, {0, 2}, {100, 100}, {50, 101}} {
		if epoch, err := s.NextEpoch(one.least); err != nil || epoch != one.want {
			t.Errorf("its reports are of %d, %v, and not of %d", epoch, err, one.want)
		}
	}
}

// Where a node is asked is its operator's word, which nothing it says changes.
func TestWhereANodeIsAskedIsNotWhatItSays(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one")
	must(t, s.Dial(node("one").ID, "10.0.0.2:7443"))
	reports(t, s, node("one"), true)
	trusts(t, s, "one")
	if got := nodes(t, s); len(got) != 1 || got[0].Dials != "10.0.0.2:7443" || got[0].Address != node("one").Address {
		t.Errorf("it holds %+v", got)
	}
	if s.Dial(node("two").ID, "10.0.0.3:7443") == nil {
		t.Error("one that is not trusted is asked somewhere")
	}
}

// boundAt is the credential of the home here, as the store has it.
func boundAt(t *testing.T, s *Store, home string) Credential {
	t.Helper()
	is, _, err := s.Known(home, "here")
	must(t, err)
	return is
}

func TestAnOperatorSaysWhoseAHomeIsHere(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one", "two")
	const of = "abcdefghijklmnop"
	two := node("two").ID
	must(t, heeds(s, of, "one", 5, true))
	if s.Rebind(of, "here", two) == nil {
		t.Error("it is another's while it may be known by the one before")
	}
	for range 2 {
		if was, err := s.Unbind(of, "here", two); err != nil || was.By != node("one").ID {
			t.Errorf("it was %+v, %v", was, err)
		}
		if is := boundAt(t, s, of); is != (Credential{of, "here", node("one").ID, 5, false, 0}) {
			t.Errorf("it is %+v", is)
		}
	}
	must(t, s.Rebind(of, "here", two))
	if is := boundAt(t, s, of); is != (Credential{of, "here", two, 1, false, 0}) {
		t.Errorf("it is counted on from what the node before said: %+v", is)
	}
	must(t, heeds(s, of, "two", 7, true))
	// It is that one's by now, and neither changes anything.
	_, err := s.Unbind(of, "here", two)
	must(t, errors.Join(err, s.Rebind(of, "here", two)))
	if is := boundAt(t, s, of); is != (Credential{of, "here", two, 7, true, 0}) {
		t.Errorf("it is %+v", is)
	}
	own := home(1)
	must(t, s.Add(own))
	for home, want := range map[string]error{own.ID: ErrOwn, "ponmlkjihgfedcba": ErrUnknown} {
		if _, err := s.Unbind(home, "here", two); !errors.Is(err, want) || !errors.Is(s.Rebind(home, "here", two), want) {
			t.Errorf("%s: %v", home, err)
		}
	}
	if err := s.Rebind(of, "here", node("three").ID); !errors.Is(err, ErrUntrusted) {
		t.Errorf("to one that is not trusted: %v", err)
	}
}

// A node says of its own home the greatest epoch there is. That is no more than its own matter:
// whoever's the home is after it, by what was signed, by coming here or by the operator, is
// counted anew, and heeded. So is that very node, once the operator says so.
func TestAnEpochThatLeavesNoLaterOneIsNobodyElsesMatter(t *testing.T) {
	const of, most = "abcdefghijklmnop", MostEpoch - 1
	for what, next := range map[string]func(t *testing.T, s *Store, one, two *identity.Key) (by *identity.Key, shown [][]byte){
		"it is signed over": func(t *testing.T, _ *Store, one, two *identity.Key) (*identity.Key, [][]byte) {
			return two, [][]byte{signed(t, one, of, two.ID(), 4)}
		},
		"it comes here from the next": func(t *testing.T, s *Store, one, two *identity.Key) (*identity.Key, [][]byte) {
			row, by := home(1), transfer("t1", of)
			row.ID, row.State, row.Replicated, by.From, by.To = of, Moving, true, two.ID(), "here"
			must(t, s.Expect(row, true, [][]byte{signed(t, one, of, two.ID(), 4)}, by, two.Public()))
			return two, nil
		},
		"it was here, and went": func(t *testing.T, s *Store, _, two *identity.Key) (*identity.Key, [][]byte) {
			row := home(1)
			row.ID, row.State = of, Removed
			must(t, errors.Join(s.Add(row), s.Follows(of, "here", two.ID(), 6), s.Remove(of)))
			return two, nil
		},
		"the operator says so": func(t *testing.T, s *Store, _, two *identity.Key) (*identity.Key, [][]byte) {
			_, err := s.Unbind(of, "here", two.ID())
			must(t, errors.Join(err, s.Rebind(of, "here", two.ID())))
			return two, nil
		},
		"the operator says that it is that node's still": func(t *testing.T, s *Store, one, _ *identity.Key) (*identity.Key, [][]byte) {
			_, err := s.Unbind(of, "here", one.ID())
			must(t, errors.Join(err, s.Rebind(of, "here", one.ID())))
			return one, nil
		},
	} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		keys := signers(t, s, 2)
		one, two := keys[0], keys[1]
		says := func(by *identity.Key, epoch int64, live bool, shown [][]byte) error {
			return s.Heed(Credential{Home: of, Node: "here", By: by.ID(), Epoch: epoch, Live: live, Opening: 3}, by.Public(), true, shown)
		}
		must(t, s.Heed(Credential{Home: of, Node: "here", By: one.ID(), Epoch: 1, Live: true}, one.Public(), false, nil))
		must(t, says(one, most, false, nil))
		if err := says(one, most, true, nil); !errors.As(err, new(*Behind)) {
			t.Errorf("%s: its own node says so again: %v", what, err)
		}
		by, shown := next(t, s, one, two)
		if err := says(by, 5, true, shown); err != nil {
			t.Errorf("%s: whoever has it is not heeded: %v, where it is %+v", what, err, boundAt(t, s, of))
		}
		if is := boundAt(t, s, of); is.By != by.ID() || is.Epoch != 5 {
			t.Errorf("%s: it is %+v", what, is)
		}
	}
}

// A node said that its home was open by an opening that there never was, and is lost. The next
// is the operator's to name, and is counted by its own openings once it has said one: what it
// signs then counts. What it signed before it said any does not.
func TestAnOpeningThatNeverWasIsTheNextNodesNoMore(t *testing.T) {
	const of = "abcdefghijklmnop"
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	keys := signers(t, s, 3)
	one, two, three := keys[0], keys[1], keys[2]
	must(t, s.Heed(Credential{Home: of, Node: "here", By: one.ID(), Epoch: 1, Live: false, Opening: 1 << 50}, one.Public(), false, nil))
	must(t, s.Rebind(of, "here", two.ID()))
	third := func(opening int64) error {
		return s.Heed(Credential{Home: of, Node: "here", By: three.ID(), Epoch: 9, Live: true, Opening: opening}, three.Public(), true, [][]byte{signed(t, two, of, three.ID(), opening)})
	}
	if err := third(7); !errors.As(err, new(*Elses)) {
		t.Errorf("what the second signed long ago counts: %v", err)
	}
	must(t, s.Heed(Credential{Home: of, Node: "here", By: two.ID(), Epoch: 2, Live: false, Opening: 8}, two.Public(), true, nil))
	if is := boundAt(t, s, of); is.Opening != 8 {
		t.Errorf("it is of opening %d", is.Opening)
	}
	if err := third(7); !errors.As(err, new(*Elses)) {
		t.Errorf("what the second signed before counts: %v", err)
	}
	must(t, third(8))
}

// A home that came here may keep something where it did, and may be known there still by what
// the node before had it be. What is left of an earlier stay is gone, but where the home may
// be known by that.
func TestWhereAHomeKeepsSomethingComesWithIt(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one", "two", "three", "four")
	h := home(1)
	must(t, s.Add(h))
	ids := map[string]string{}
	for _, name := range []string{"one", "two", "three", "four", "nobody"} {
		ids[name] = node(name).ID
	}
	// It is at the third still, and has let go of the fourth, since it was here before.
	must(t, s.Inherit(h.ID, "here", []string{ids["three"], ids["four"]}))
	epoch, err := s.Draw(h.ID, ids["three"], "here", 40)
	must(t, errors.Join(err, s.Ended(h.ID, ids["four"])))
	must(t, heeds(s, "ponmlkjihgfedcba", "one", 2, false))
	for range 2 {
		must(t, s.Inherit(h.ID, "here", []string{ids["two"], ids["one"], "here", ids["nobody"]}))
		got := map[string]Credential{}
		for _, c := range credentials(t, s) {
			if c.Home == h.ID {
				got[c.Node] = c
			}
		}
		want := map[string]Credential{}
		for _, c := range []Credential{{h.ID, ids["one"], "here", 1, true, 0}, {h.ID, ids["two"], "here", 1, true, 0}, {h.ID, ids["three"], "here", epoch, true, 0}, {h.ID, ids["nobody"], "here", 1, false, 0}} {
			want[c.Node] = c
		}
		if !reflect.DeepEqual(got, want) {
			t.Errorf("it holds %+v", got)
		}
	}
	if is := boundAt(t, s, "ponmlkjihgfedcba"); is.By != ids["one"] {
		t.Errorf("another home is %+v", is)
	}
	must(t, s.Forgot(h.ID, ids["one"], "another"))
	must(t, s.Forgot(h.ID, ids["two"], "here"))
	if got := credentials(t, s); len(got) != 4 {
		t.Errorf("it holds %+v", got)
	}
}

// A node that has nothing by its last word has nothing of any home once it is trusted no
// more, and any other may.
func TestANodeThatHadNothingKeepsNothing(t *testing.T) {
	for what, one := range map[string]struct {
		says func(*Node)
		left int
	}{
		"it drains and is empty": {func(*Node) {}, 0}, "it is ready": {func(n *Node) { n.State = NodeReady }, 1},
		"it keeps a disk": {func(n *Node) { n.KeptDisks = 1 }, 1}, "one sleeps": {func(n *Node) { n.Hibernated = 1 }, 1},
		"one runs": {func(n *Node) { n.Active = 1 }, 1}, "room is promised": {func(n *Node) { n.Reserved = 1 }, 1},
	} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		trusts(t, s, "one", "two")
		h := home(1)
		h.Replicated = true
		must(t, s.Add(h))
		must(t, s.Inherit(h.ID, "here", []string{node("one").ID, node("two").ID}))
		n := node("one")
		n.State, n.KeptDisks, n.Hibernated, n.Active, n.Reserved = NodeDraining, 0, 0, 0, 0
		one.says(&n)
		reports(t, s, n, true)
		// Whoever has it stand elsewhere too is told of which homes that is.
		if homes, err := s.Emptied(n.ID); err != nil || len(homes) != 1-one.left {
			t.Errorf("%s: it is of %v, %v", what, homes, err)
		}
		must(t, s.Untrust(n.ID))
		if got := credentials(t, s); len(got) != 1+one.left {
			t.Errorf("%s: it holds %+v", what, got)
		}
	}
}

// A home that this node stands by for, or that is yet to be handed to it, is another's:
// that one says what it is known by here. It is this node's from then on, and until all of
// it is gone, where it is the one that the home leaves.
func TestAHomeIsAnothersUntilItIsHandedToThisNode(t *testing.T) {
	comes, leaves := transfer("t1", other), transfer("t1", other)
	comes.From, comes.To = node("one").ID, node("two").ID
	leaves.From, leaves.To = comes.To, comes.From
	at := func(t Transfer, state TransferState) *Transfer { t.State = state; return &t }
	stands := func(state StandbyState) *Stand {
		by := stand("s1", other)
		if by.State = state; state == StandbyTaking {
			by.Pinned = "v1"
		}
		return &by
	}
	for what, one := range map[string]struct {
		state  State
		by     *Transfer
		stand  *Stand
		theirs bool
	}{
		"closed":                               {Closed, nil, nil, false},
		"removed, and not all gone":            {Removed, nil, nil, false},
		"stood by for":                         {Standby, nil, stands(StandbyStanding), true},
		"stood by for no more, and not gone":   {Removed, nil, stands(StandbyStanding), true},
		"being taken over":                     {Standby, nil, stands(StandbyTaking), false},
		"taken over":                           {Open, nil, stands(StandbyTaken), false},
		"to come":                              {Moving, at(comes, TransferPreparing), nil, true},
		"not to come after all, and not gone":  {Removed, at(comes, TransferPreparing), nil, true},
		"handed to this node":                  {Moving, at(comes, TransferHandedOff), nil, false},
		"open for the first time":              {Open, at(comes, TransferClaimed), nil, false},
		"to go, and here still":                {Open, at(leaves, TransferPreparing), nil, false},
		"on its way from here":                 {Moving, at(leaves, TransferDraining), nil, false},
		"another's by now, and here still":     {Moving, at(leaves, TransferRouted), nil, false},
		"another's by now, and not all gone":   {Removed, at(leaves, TransferRouted), nil, false},
		"here again, after it was to go":       {Closed, at(leaves, TransferAbandoned), nil, false},
		"another's, by a node that stands by":  {Open, nil, stands(StandbyNamed), false},
		"moving, which nothing says more of":   {Moving, nil, nil, false},
		"on standby, which nothing says so of": {Standby, nil, nil, false},
	} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		trusts(t, s, "one", "two")
		must(t, heeds(s, other, "one", 1, true))
		row := home(1)
		row.ID, row.State = other, one.state
		must(t, s.Add(row))
		if one.by != nil {
			must(t, s.AddTransfer(*one.by))
		}
		if one.stand != nil {
			one.stand.Primary = node("one").ID
			must(t, s.AddStand(*one.stand))
		}
		if is := rows(t, s)[0].Theirs; is != one.theirs {
			t.Errorf("%s: it is another's: %v", what, is)
		}
		if is, _, err := s.Known(other, "here"); err != nil || is.Live != one.theirs {
			t.Errorf("%s: it is known by the other's word: %v, %v", what, is.Live, err)
		}
		// What was heeded before is done still, and nobody clears it away, where it counts.
		did, cleared := false, false
		is := Credential{Home: other, Node: "here", By: node("one").ID, Epoch: 1, Live: true}
		if err := s.While(is, func() error { did = true; return nil }); did != one.theirs || !one.theirs && !errors.Is(err, ErrOwn) {
			t.Errorf("%s: what was heeded is done: %v, %v", what, did, err)
		}
		is.By = node("two").ID
		if err := s.While(is, func() error { return nil }); err == nil {
			t.Errorf("%s: a third's is done", what)
		}
		if err := s.Unplaced(other, "here", func() { cleared = true }); err != nil || cleared == one.theirs {
			t.Errorf("%s: it is cleared away: %v, %v", what, cleared, err)
		}
		if err := heeds(s, other, "one", 2, true); one.theirs != (err == nil) || err != nil && !errors.Is(err, ErrOwn) {
			t.Errorf("%s: the other's word is heeded: %v", what, err)
		}
		// A third node's word counts in neither case, nor does its operator make it count.
		if err := heeds(s, other, "two", 3, true); err == nil {
			t.Errorf("%s: a third's word is heeded", what)
		}
		if one.theirs {
			if err := errors.Join(s.Ended(other, "here"), s.Rebind(other, "here", node("two").ID)); !errors.As(err, new(*Awaited)) {
				t.Errorf("%s: it is a third's by its operator's word: %v", what, err)
			}
		}
		if _, err := s.Draw(other, node("two").ID, "here", 0); (err == nil) != (one.state != Removed && one.state != Moving && one.state != Standby) {
			t.Errorf("%s: this node has it be known elsewhere: %v", what, err)
		}
	}
}
