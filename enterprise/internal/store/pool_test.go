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
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{of, "here", node("one").ID, 0, 6, false, 0, false}}) {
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
	if is, there, err := s.Known(of, "here"); err != nil || !there || is != (Credential{of, "here", node("one").ID, 0, 7, true, 0, false}) {
		t.Errorf("it is %+v, %v, %v", is, there, err)
	}
	if _, there, err := s.Known("ponmlkjihgfedcba", "here"); err != nil || there {
		t.Errorf("another is known: %v", err)
	}
	if err := heeds(s, of, "three", 100, true); !errors.Is(err, ErrUntrusted) {
		t.Errorf("a node that nobody trusts is heeded: %v", err)
	}
	if err := s.Heed(Credential{of, "here", node("one").ID, 0, 100, true, 0, false}, public("two"), true, nil); !errors.Is(err, ErrUntrusted) {
		t.Errorf("a node by another's key is heeded: %v", err)
	}
	// A node that is trusted no more has nothing live, and whose the home was stays.
	must(t, s.Untrust(node("one").ID))
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{of, "here", node("one").ID, 0, 7, false, 0, false}}) {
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
	if _, _, err := s.Draw(own.ID, at, "here", nil); !errors.Is(err, ErrRemoved) {
		t.Errorf("of a home that is not here: %v", err)
	}
	must(t, s.Add(own))
	if _, _, err := s.Draw(own.ID, node("two").ID, "here", nil); !errors.Is(err, ErrUntrusted) {
		t.Errorf("for a node that nobody trusts: %v", err)
	}
	draws := func(heard *Behind, want Behind) {
		t.Helper()
		if term, epoch, err := s.Draw(own.ID, at, "here", heard); err != nil || (Behind{term, epoch}) != want {
			t.Errorf("after %v it is %d of term %d, %v, and not %v", heard, epoch, term, err, want)
		}
	}
	draws(nil, Behind{0, 1})
	draws(nil, Behind{0, 2})
	draws(&Behind{0, 40}, Behind{0, 41})
	draws(&Behind{0, 7}, Behind{0, 42})
	// The node counts in another term by now, or does again since its hostd.db was put back.
	draws(&Behind{3, 0}, Behind{3, 1})
	draws(nil, Behind{3, 2})
	draws(&Behind{2, 9}, Behind{2, 10})
	// There is no later one: it is told how far the node counts, or in which term.
	draws(&Behind{2, MostEpoch - 2}, Behind{2, MostEpoch - 1})
	draws(nil, Behind{2, 1})
	draws(&Behind{0, 42}, Behind{0, 43})
	if term, epoch, err := s.Withdraw(own.ID, at, nil); err != nil || (Behind{term, epoch}) != (Behind{0, 44}) {
		t.Errorf("its end is of %d of term %d, %v", epoch, term, err)
	}
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{own.ID, at, "here", 0, 44, true, 0, false}}) {
		t.Errorf("before it is known to have ended it holds %+v", got)
	}
	must(t, s.Ended(own.ID, at))
	must(t, s.Close())
	s = open(t, path)
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{own.ID, at, "here", 0, 44, false, 0, false}}) {
		t.Errorf("it holds %+v", got)
	}
	draws(nil, Behind{0, 45})
	if _, _, err := s.Withdraw(own.ID, node("two").ID, nil); err == nil {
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
		if is := boundAt(t, s, of); is != (Credential{of, "here", node("one").ID, 0, 5, false, 0, false}) {
			t.Errorf("it is %+v", is)
		}
	}
	must(t, s.Rebind(of, "here", two))
	if is := boundAt(t, s, of); is != (Credential{of, "here", two, 1, 0, false, 0, true}) {
		t.Errorf("it is counted on from what the node before said: %+v", is)
	}
	behind := new(Behind)
	if err := heeds(s, of, "two", 7, true); !errors.As(err, &behind) || *behind != (Behind{Term: 1}) {
		t.Errorf("it is heeded in the term before: %v", err)
	}
	must(t, s.Heed(Credential{Home: of, Node: "here", By: two, Term: 1, Epoch: 7, Live: true, Opening: 3}, public("two"), true, nil))
	// It is that one's by now, and neither changes anything.
	_, err := s.Unbind(of, "here", two)
	must(t, errors.Join(err, s.Rebind(of, "here", two)))
	if is := boundAt(t, s, of); is != (Credential{of, "here", two, 1, 7, true, 3, false}) {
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

// Whatever a node says while its word counts, by whichever epoch and opening, is no more than its
// own matter: whoever's the home is after it, by what was signed, by coming here or by the
// operator, begins the next term, counts from the start, and may say as much as it likes. What
// was said before is not heeded again by that, not even of the same node once the home is its
// own again. So the operator helps that very node too.
func TestWhatANodeSaysIsNoMatterOfTheNextOnes(t *testing.T) {
	const of = "abcdefghijklmnop"
	for what, next := range map[string]func(t *testing.T, s *Store, one, two *identity.Key) (by *identity.Key, shown [][]byte){
		"it is signed over": func(t *testing.T, _ *Store, one, two *identity.Key) (*identity.Key, [][]byte) {
			return two, [][]byte{signed(t, one, of, two.ID(), 1<<50)}
		},
		"nothing is kept, and it is trusted no more": func(t *testing.T, s *Store, one, two *identity.Key) (*identity.Key, [][]byte) {
			must(t, s.Untrust(one.ID()))
			return two, nil
		},
		"it comes here from the next": func(t *testing.T, s *Store, one, two *identity.Key) (*identity.Key, [][]byte) {
			row, by := home(1), transfer("t1", of)
			row.ID, row.State, row.Replicated, by.From, by.To = of, Moving, true, two.ID(), "here"
			must(t, s.Expect(row, true, [][]byte{signed(t, one, of, two.ID(), 1<<50)}, by, two.Public()))
			return two, nil
		},
		"it was here, and went": func(t *testing.T, s *Store, _, two *identity.Key) (*identity.Key, [][]byte) {
			row := home(1)
			row.ID, row.State = of, Removed
			must(t, errors.Join(s.Add(row), s.Follows(of, "here", two.ID(), 6, false), s.Remove(of)))
			return two, nil
		},
		"the operator says so": func(t *testing.T, s *Store, _, two *identity.Key) (*identity.Key, [][]byte) {
			_, err := s.Unbind(of, "here", two.ID())
			must(t, errors.Join(err, s.Rebind(of, "here", two.ID())))
			return two, nil
		},
	} {
		for _, short := range []int64{1, 2, 3, 4} {
			path := filepath.Join(t.TempDir(), "hostd.db")
			s := open(t, path)
			keys := signers(t, s, 3)
			one, two, three := keys[0], keys[1], keys[2]
			kept := what != "nothing is kept, and it is trusted no more"
			says := func(by *identity.Key, term, epoch int64, live bool, shown [][]byte) error {
				return s.Heed(Credential{Home: of, Node: "here", By: by.ID(), Term: term, Epoch: epoch, Live: live, Opening: 11}, by.Public(), kept, shown)
			}
			must(t, s.Heed(Credential{Home: of, Node: "here", By: one.ID(), Epoch: 1, Live: true, Opening: 1 << 50}, one.Public(), false, nil))
			must(t, says(one, 0, MostEpoch-short, false, nil))
			by, shown := next(t, s, one, two)
			// It begins as any does that has yet to hear which term it is.
			behind := new(Behind)
			if err := says(by, 0, 1, true, shown); !errors.As(err, &behind) || *behind != (Behind{Term: 1}) {
				t.Errorf("%s, %d before the end: it is not told where to begin: %v", what, short, err)
			}
			must(t, s.Close())
			s = open(t, path)
			for epoch := int64(1); epoch < 9; epoch++ {
				if err := says(by, 1, epoch, epoch%2 > 0, shown); err != nil {
					t.Errorf("%s, %d before the end: epoch %d of whoever has it is not heeded: %v, where it is %+v", what, short, epoch, err, boundAt(t, s, of))
				}
			}
			// What it said in another term is not heeded, and nor is the one before.
			for _, epoch := range []int64{1, 99, MostEpoch - 1} {
				for _, term := range []int64{0, 2} {
					if err := says(by, term, epoch, true, shown); !errors.As(err, new(*Behind)) {
						t.Errorf("%s: epoch %d of term %d is heeded: %v", what, epoch, term, err)
					}
				}
				if err := says(one, 0, epoch, true, shown); err == nil {
					t.Errorf("%s: the one before is heeded", what)
				}
			}
			if is := boundAt(t, s, of); is != (Credential{of, "here", by.ID(), 1, 8, false, 11, false}) {
				t.Errorf("%s: it is %+v", what, is)
			}
			// A home that was to come here does not after all.
			for _, row := range transfers(t, s) {
				row.State = TransferAbandoned
				must(t, errors.Join(s.MoveTransfer(row), s.Move(of, Removed), s.Remove(of)))
			}
			// It signs the home over after its own opening, and the next begins the next term.
			on := [][]byte{signed(t, by, of, three.ID(), 11)}
			if err := says(three, 0, 1, true, on); !errors.As(err, &behind) || *behind != (Behind{Term: 2}) {
				t.Errorf("%s: whom the next one signed it over to: %v", what, err)
			}
			must(t, says(three, 2, 1, true, on))
		}
	}
}

// A node has no later epoch left for its own home. Its operator is not helped by saying whose
// the home is before that, and is then: the node begins the next term, and what it said is of
// the one before. It is known by the same as it was meanwhile.
func TestTheOperatorHasANodeCountAnew(t *testing.T) {
	const of = "abcdefghijklmnop"
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	one := signers(t, s, 1)[0]
	says := func(term, epoch int64) error {
		return s.Heed(Credential{Home: of, Node: "here", By: one.ID(), Term: term, Epoch: epoch, Live: true, Opening: 7}, one.Public(), true, nil)
	}
	rebinds := func(want Credential) {
		t.Helper()
		_, err := s.Unbind(of, "here", one.ID())
		must(t, errors.Join(err, s.Rebind(of, "here", one.ID())))
		if is := boundAt(t, s, of); is != want {
			t.Errorf("it is %+v", is)
		}
	}
	must(t, s.Heed(Credential{Home: of, Node: "here", By: one.ID(), Epoch: 1}, one.Public(), false, nil))
	must(t, says(0, MostEpoch-2))
	rebinds(Credential{of, "here", one.ID(), 0, MostEpoch - 2, true, 7, false})
	must(t, says(0, MostEpoch-1))
	rebinds(Credential{of, "here", one.ID(), 1, 0, true, 7, false})
	if err := says(0, MostEpoch-1); !errors.As(err, new(*Behind)) {
		t.Errorf("it is heeded in the term before: %v", err)
	}
	must(t, says(1, 1))
}

// The operator says whose a home is that is known here, or of which something is kept here and
// nothing says whose. Until that node says itself of which opening the home is there, no handover
// that it signed counts, whatever opening the node before had said, and whatever is shown: a
// node that it had handed the home to once has no say here. After it did, one that is from
// before does not count, and what it signs since does.
func TestWhomTheOperatorNamesIsHeardBeforeWhatItSigned(t *testing.T) {
	const of, own = "abcdefghijklmnop", 8
	for before, opening := range map[string]int64{"nothing": -1, "none": 0, "an earlier one": 3, "the same": 7, "a later one": 20, "one that there never was": 1 << 50} {
		path := filepath.Join(t.TempDir(), "hostd.db")
		s := open(t, path)
		keys := signers(t, s, 3)
		one, two, three := keys[0], keys[1], keys[2]
		term := int64(0)
		if opening < 0 {
			must(t, s.Bind(of, "here", two.ID()))
		} else {
			must(t, s.Heed(Credential{Home: of, Node: "here", By: one.ID(), Epoch: 1, Opening: opening}, one.Public(), false, nil))
			must(t, s.Rebind(of, "here", two.ID()))
			term = 1
		}
		third := func(when string, after int64, counts bool) {
			t.Helper()
			shown := [][]byte{signed(t, two, of, three.ID(), after)}
			whose := s.Whose(of, "here", three.ID(), true, shown)
			err := s.Heed(Credential{Home: of, Node: "here", By: three.ID(), Term: term + 1, Epoch: 1, Live: true, Opening: after + 1}, three.Public(), true, shown)
			if counts && errors.Join(whose, err) != nil || !counts && (!errors.As(whose, new(*Elses)) || !errors.As(err, new(*Elses))) {
				t.Errorf("after %s, %s: what the named one signed after opening %d: %v, and %v", before, when, after, whose, err)
			}
		}
		for range 2 {
			if is := boundAt(t, s, of); is != (Credential{of, "here", two.ID(), term, 0, false, 0, true}) {
				t.Errorf("after %s it is %+v", before, is)
			}
			for _, after := range []int64{1, 3, 7, own, 21, 1<<50 + 1} {
				third("before it is heard", after, false)
			}
			// It is so on the disk, and said again the operator's word changes nothing in it.
			must(t, s.Close())
			s = open(t, path)
			must(t, s.Rebind(of, "here", two.ID()))
		}
		// It says something, and no opening: that is none.
		must(t, s.Heed(Credential{Home: of, Node: "here", By: two.ID(), Term: term, Epoch: 1}, two.Public(), true, nil))
		if is := boundAt(t, s, of); is != (Credential{of, "here", two.ID(), term, 1, false, 0, true}) {
			t.Errorf("after %s, once it has said no opening, it is %+v", before, is)
		}
		third("once it has said no opening", own, false)
		must(t, s.Heed(Credential{Home: of, Node: "here", By: two.ID(), Term: term, Epoch: 2, Opening: own}, two.Public(), true, nil))
		if is := boundAt(t, s, of); is != (Credential{of, "here", two.ID(), term, 2, false, own, false}) {
			t.Errorf("after %s, once it is heard, it is %+v", before, is)
		}
		third("once it is heard", own-1, false)
		third("once it is heard", own, true)
	}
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
	_, epoch, err := s.Draw(h.ID, ids["three"], "here", &Behind{Epoch: 40})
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
		for _, c := range []Credential{{h.ID, ids["one"], "here", 0, 0, true, 0, false}, {h.ID, ids["two"], "here", 0, 0, true, 0, false}, {h.ID, ids["three"], "here", 0, epoch, true, 0, false}, {h.ID, ids["nobody"], "here", 0, 0, false, 0, false}} {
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
		if _, _, err := s.Draw(other, node("two").ID, "here", nil); (err == nil) != (one.state != Removed && one.state != Moving && one.state != Standby) {
			t.Errorf("%s: this node has it be known elsewhere: %v", what, err)
		}
	}
}
