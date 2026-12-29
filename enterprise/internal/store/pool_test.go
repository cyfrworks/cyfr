// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"errors"
	"path/filepath"
	"reflect"
	"testing"
)

func credentials(t *testing.T, s *Store) []Credential {
	t.Helper()
	all, err := s.Credentials()
	must(t, err)
	return all
}

// heeds is what the store makes of a word of a home's credential here.
func heeds(s *Store, home, by string, epoch int64, live bool) error {
	return s.Heed(Credential{Home: home, Node: "here", By: node(by).ID, Epoch: epoch, Live: live}, public(by))
}

func TestAnEpochIsHeededOnceAndNoEarlierOneAfterIt(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	trusts(t, s, "one", "two")
	const of = "abcdefghijklmnop"
	behind := func(err error, epoch int64, by string) {
		t.Helper()
		var is *Behind
		if !errors.As(err, &is) || is.Epoch != epoch || is.By != node(by).ID {
			t.Errorf("it is %v, and not behind %d of %s", err, epoch, by)
		}
	}
	must(t, heeds(s, of, "one", 5, true))
	for _, epoch := range []int64{5, 4, 1, 0, -1} {
		behind(heeds(s, of, "one", epoch, true), 5, "one")
		behind(heeds(s, of, "one", epoch, false), 5, "one")
	}
	// It has ended, and no earlier word has it live again, after the file is opened
	// again too.
	must(t, heeds(s, of, "one", 6, false))
	must(t, s.Close())
	s = open(t, path)
	behind(heeds(s, of, "one", 5, true), 6, "one")
	behind(heeds(s, of, "one", 6, true), 6, "one")
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{of, "here", node("one").ID, 6, false}}) {
		t.Errorf("it holds %+v", got)
	}
	// The home has moved. What its last node says of its end, however late and by
	// whichever epoch, ends nothing that is by the word of the next.
	must(t, heeds(s, of, "two", 7, true))
	behind(heeds(s, of, "one", 7, false), 7, "two")
	behind(heeds(s, of, "one", 99, false), 7, "two")
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{of, "here", node("two").ID, 7, true}}) {
		t.Errorf("it holds %+v", got)
	}
	if err := heeds(s, of, "three", 100, true); !errors.Is(err, ErrUntrusted) {
		t.Errorf("a node that nobody trusts is heeded: %v", err)
	}
	if err := s.Heed(Credential{of, "here", node("one").ID, 100, true}, public("two")); !errors.Is(err, ErrUntrusted) {
		t.Errorf("a node by another's key is heeded: %v", err)
	}
	// A node that is trusted no more has nothing live, and what was heeded stays.
	must(t, s.Untrust(node("two").ID))
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{of, "here", node("two").ID, 7, false}}) {
		t.Errorf("it holds %+v", got)
	}
	trusts(t, s, "two")
	behind(heeds(s, of, "two", 7, true), 7, "two")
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
	// What was live before the home came here ends, and it is said whose it is.
	if err := heeds(s, own.ID, "one", 2, false); !errors.Is(err, ErrOwn) {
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
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{own.ID, at, "here", 43, true}}) {
		t.Errorf("before it is known to have ended it holds %+v", got)
	}
	must(t, s.Ended(own.ID, at))
	must(t, s.Close())
	s = open(t, path)
	if got := credentials(t, s); !reflect.DeepEqual(got, []Credential{{own.ID, at, "here", 43, false}}) {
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
