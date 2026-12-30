// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"errors"
	"fmt"
	"path/filepath"
	"reflect"
	"sync"
	"testing"
)

var standing = []StandbyState{StandbyNaming, StandbyNamed, StandbyClearing, StandbyStanding, StandbyTaking, StandbyLeaving}

func stand(id, home string) Stand {
	return Stand{ID: id, Home: home, Host: home + ".example", Primary: node("one").ID, Node: node("two").ID, State: StandbyNaming, Started: 1789305249602}
}

func stands(t *testing.T, s *Store) []Stand {
	t.Helper()
	all, err := s.Standbys()
	must(t, err)
	return all
}

// A node that ends goes on from where it was, and one that is over stays so.
func TestAStandbyIsWhereItWasAfterTheFileIsOpenedAgain(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	for i, over := range []StandbyState{StandbyTaken, StandbyCleared} {
		one := stand(fmt.Sprint("s", i), "one")
		must(t, s.AddStand(one))
		for _, state := range append(standing, over) {
			one.State, one.KID, one.Covers, one.Seq, one.WitnessSeq = state, "key-"+string(state), one.Covers+1, one.Seq+3, one.WitnessSeq+2
			one.Pinned = map[StandbyState]string{StandbyTaking: `"a version"`}[state]
			one.Now = Custody{one.Covers, "revision of " + string(state)}
			moved := one
			// What it is of does not change on the way.
			moved.Home, moved.Host, moved.Primary, moved.Node, moved.Started = "x", "x", "x", "x", 1
			must(t, s.MoveStand(moved))
			must(t, s.Close())
			s = open(t, path)
			if got := stands(t, s); len(got) != i+1 || !reflect.DeepEqual(got[i], one) {
				t.Fatalf("%s: it holds %+v", state, got)
			}
			if one.Holds = one.Now; !one.Current() || state.Finished() != (state == over) {
				t.Errorf("%s: %+v", state, one)
			}
		}
		again := one
		again.State = StandbyStanding
		if s.MoveStand(again) == nil {
			t.Errorf("one that is %s goes on", over)
		}
		if err := s.AddStand(stand(one.ID, "one")); err == nil || errors.Is(err, ErrStandby) {
			t.Errorf("one that is %s began anew: %v", over, err)
		}
	}
	for what, change := range map[string]func(*Stand){
		"no id": func(b *Stand) { b.ID = "" }, "no home": func(b *Stand) { b.Home = "" }, "no name": func(b *Stand) { b.Host = "" },
		"of nobody's": func(b *Stand) { b.Primary = "" }, "by nobody": func(b *Stand) { b.Node = "" }, "by the node that has it": func(b *Stand) { b.Node = b.Primary }, "lost": func(b *Stand) { b.State = "lost" },
	} {
		none := stand("s9", "one")
		change(&none)
		if err := s.AddStand(none); err == nil || errors.Is(err, ErrStandby) {
			t.Errorf("%s: %v", what, err)
		}
	}
	if (Stand{}).Current() {
		t.Error("one that has nothing has all there is")
	}
}

// One node stands by for a home, and while it does the home goes nowhere, is not
// removed, and has the two nodes trust each other. The home is told of it for as
// long as it is to be.
func TestWhatAStandbyIsOfStaysUntilItIsOver(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one", "two")
	one := home(1)
	one.Replicated = true
	must(t, s.Add(one))
	by := stand("s1", one.ID)
	must(t, s.Appoint(by, public("two")))
	second := stand("s2", one.ID)
	for _, state := range standing {
		by.State, by.Pinned = state, map[StandbyState]string{StandbyTaking: "v1"}[state]
		must(t, s.MoveStand(by))
		told := map[StandbyState]string{StandbyNaming: by.Node, StandbyNamed: by.Node}[state]
		if got := rows(t, s)[0]; got.Standby != told {
			t.Errorf("%s: the home is told of %q", state, got.Standby)
		}
		for what, err := range map[string]error{
			"another stands by": s.Appoint(second, public("two")), "it goes to another node": s.Send(transfer("t1", one.ID), public("two")), "it is removed": s.Delete(one.ID),
		} {
			if !errors.Is(err, ErrStandby) {
				t.Errorf("%s: %s: %v", state, what, err)
			}
		}
		for _, name := range []string{"one", "two"} {
			if err := s.Untrust(node(name).ID); !errors.Is(err, ErrStands) {
				t.Errorf("%s: the node %s is trusted no more: %v", state, name, err)
			}
		}
	}
	// What it takes the home over in the place of is there while it does, and only then.
	for state, pinned := range map[StandbyState]string{StandbyTaking: "", StandbyStanding: "v1"} {
		if by.State, by.Pinned = state, pinned; s.MoveStand(by) == nil {
			t.Errorf("one that is %s has %q pinned", state, pinned)
		}
	}
	by.State, by.Pinned = StandbyCleared, ""
	must(t, s.MoveStand(by))
	if got := rows(t, s)[0]; got.Standby != "" || len(stands(t, s)) != 1 || len(transfers(t, s)) != 0 {
		t.Errorf("it holds %+v, %+v and %+v", got, stands(t, s), transfers(t, s))
	}
	// Nor does one begin for a home that is on its way.
	goes := transfer("t1", one.ID)
	must(t, s.Send(goes, public("two")))
	if err := s.Appoint(second, public("two")); !errors.Is(err, ErrTransferring) {
		t.Errorf("one begins for a home that moves: %v", err)
	}
	goes.State = TransferAbandoned
	must(t, s.MoveTransfer(goes))
	must(t, s.Appoint(second, public("two")))
	second.State = StandbyTaken
	must(t, s.MoveStand(second))
	must(t, s.Untrust(node("two").ID))
	must(t, s.Delete(one.ID))
}

// Only of a home that is this node's to give, and in one step with a home that is
// another's.
func TestAStandbyBeginsWithItsHomeOrNotAtAll(t *testing.T) {
	for what, change := range map[string]func(*Home){
		"not kept in object storage": func(h *Home) { h.Replicated = false }, "reported": func(h *Home) { h.Reported = true },
		"barred": func(h *Home) { h.State = Barred }, "moving": func(h *Home) { h.State = Moving }, "another's": func(h *Home) { h.State = Standby },
		"removed": func(h *Home) { h.State = Removed }, "nowhere": func(h *Home) { h.ID = home(2).ID },
	} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		trusts(t, s, "two")
		one := home(1)
		one.Replicated = true
		change(&one)
		must(t, s.Add(one))
		if s.Appoint(stand("s1", home(1).ID), public("two")) == nil || len(stands(t, s)) != 0 {
			t.Errorf("a node stands by for one that is %s", what)
		}
	}
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	coming, by := home(1), stand("s1", home(1).ID)
	coming.State, coming.Replicated, by.State = Standby, true, StandbyStanding
	nothing := func(what string, err, is error) {
		t.Helper()
		if !errors.Is(err, is) || len(rows(t, s)) != 0 || len(stands(t, s)) != 0 {
			t.Errorf("%s: %v, and it holds %+v and %+v", what, err, rows(t, s), stands(t, s))
		}
	}
	nothing("nobody is trusted", s.StandBy(coming, false, nil, by, public("one")), ErrUntrusted)
	trusts(t, s, "one")
	nothing("by another key", s.StandBy(coming, false, nil, by, public("two")), ErrUntrusted)
	must(t, s.StandBy(coming, false, nil, by, public("one")))
	coming.Theirs = true
	if got := rows(t, s); len(got) != 1 || !reflect.DeepEqual(got[0], coming) {
		t.Errorf("it holds %+v", got)
	}
	taken := home(2)
	taken.Host, taken.State = coming.Host, Standby
	if err := s.StandBy(taken, false, nil, stand("s2", taken.ID), public("one")); !errors.Is(err, ErrTaken) || len(stands(t, s)) != 1 {
		t.Errorf("one of a name that is another's: %v", err)
	}

	// The trust ends at once with it: one of the two is done, and not both.
	s = open(t, filepath.Join(t.TempDir(), "hostd.db"))
	one := home(1)
	one.Replicated = true
	must(t, s.Add(one))
	for i := range 20 {
		trusts(t, s, "two")
		by := stand(fmt.Sprint("both", i), one.ID)
		var began, ended error
		var all sync.WaitGroup
		all.Go(func() { began = s.Appoint(by, public("two")) })
		all.Go(func() { ended = s.Untrust(node("two").ID) })
		all.Wait()
		if (began == nil) == (ended == nil) || began != nil && !errors.Is(began, ErrUntrusted) || ended != nil && !errors.Is(ended, ErrStands) {
			t.Fatalf("it begins with %v, and is trusted no more with %v", began, ended)
		}
		if began == nil {
			by.State = StandbyCleared
			must(t, s.MoveStand(by))
		}
	}
}

// A home comes to a node that stood by for it only once that is over there: what is left of the
// one would take the other away.
func TestAHomeComesOnlyOnceItsStandbyIsOver(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one", "two")
	one := home(1)
	one.Replicated, one.State = true, Moving
	by := stand("s1", one.ID)
	must(t, s.AddStand(by))
	comes := transfer("t1", one.ID)
	for _, state := range standing {
		by.State, by.Pinned = state, map[StandbyState]string{StandbyTaking: "v1"}[state]
		must(t, s.MoveStand(by))
		if err := s.Alone(one.ID); !errors.Is(err, ErrStandby) {
			t.Errorf("%s: it is alone: %v", state, err)
		}
		if err := s.Expect(one, false, nil, comes, public("one")); !errors.Is(err, ErrStandby) || len(rows(t, s)) != 0 || len(transfers(t, s)) != 0 {
			t.Errorf("%s: it comes: %v, and there are %+v", state, err, rows(t, s))
		}
	}
	by.State, by.Pinned = StandbyCleared, ""
	must(t, s.MoveStand(by))
	must(t, errors.Join(s.Alone(one.ID), s.Expect(one, false, nil, comes, public("one"))))
}

// The other way round it is the same: a node stands by for a home only once a transfer of that
// to it is over there.
func TestAStandbyBeginsOnlyOnceATransferOfItsHomeIsOver(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one", "two")
	one, by := home(1), stand("s1", home(1).ID)
	one.Replicated, one.State, by.State = true, Standby, StandbyStanding
	came := transfer("t1", one.ID)
	must(t, s.AddTransfer(came))
	for _, state := range unfinished {
		came.State = state
		must(t, s.MoveTransfer(came))
		if err := s.Stays(one.ID); !errors.Is(err, ErrTransferring) {
			t.Errorf("%s: it stays: %v", state, err)
		}
		if err := s.StandBy(one, false, nil, by, public("one")); !errors.Is(err, ErrTransferring) || len(rows(t, s)) != 0 || len(stands(t, s)) != 0 {
			t.Errorf("%s: a node stands by for it: %v, and there are %+v", state, err, rows(t, s))
		}
	}
	came.State = TransferAbandoned
	must(t, s.MoveTransfer(came))
	must(t, errors.Join(s.Stays(one.ID), s.StandBy(one, false, nil, by, public("one"))))
}
