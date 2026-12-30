// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// other is a home that is known here by another node's word, or was.
const other = "ponmlkjihgfedcba"

// For as long as there is any row of a home here nobody else's word counts for it, also
// where it is removed and something is left: it is not known here, handed on or bound.
func TestNobodysWordCountsForAHomeThatHasARowHere(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one", "two")
	must(t, heeds(s, other, "one", 1, false))
	row := home(1)
	row.ID = other
	must(t, s.Add(row))
	for _, state := range []State{Closed, Open, Moving, Standby, Removed} {
		must(t, s.Move(other, state))
		_, unbound := s.Unbind(other, "here", node("two").ID)
		for what, err := range map[string]error{
			"it is known": heeds(s, other, "one", 9, true), "it is handed on": s.Hand(Credential{Home: other, Node: "here", By: node("one").ID, Epoch: 9}, public("one"), node("two").ID),
			"it is unbound": unbound, "it is rebound": s.Rebind(other, "here", node("two").ID), "it is bound": s.Bind(other, "here", node("two").ID),
		} {
			if !errors.Is(err, ErrOwn) {
				t.Errorf("%s: %s: %v", state, what, err)
			}
		}
		if _, err := s.Draw(other, node("two").ID, "here", 0); (err == nil) != (state != Removed) {
			t.Errorf("%s: it is had known elsewhere: %v", state, err)
		}
		must(t, s.Forgot(other, node("two").ID, "here"))
	}
	must(t, s.Remove(other))
	must(t, heeds(s, other, "one", 9, true))
}

// A home that comes has what is here under its id where that is by the word of the node it
// comes from. Where it is by another's, or by nobody's that is known, the home does not
// come, and nothing is written.
func TestAHomeComesToWhatIsHereByItsOwnNodesWordAlone(t *testing.T) {
	coming := home(1)
	coming.ID, coming.Replicated = other, true
	for what, one := range map[string]struct {
		by   string
		live bool
		kept bool
		// is what is written down once the home is here, or nothing where it is not.
		is Credential
	}{
		"nothing is here":                    {"", false, false, Credential{Epoch: 1}},
		"nobody says whose it is":            {"", false, true, Credential{}},
		"its own node's":                     {"one", false, true, Credential{Epoch: 5}},
		"its own node's, and it is known":    {"one", true, true, Credential{Epoch: 5, Live: true}},
		"another's":                          {"two", false, true, Credential{}},
		"another has it known, with no disk": {"two", true, false, Credential{}},
		"another had it known, with no disk": {"two", false, false, Credential{Epoch: 6}},
	} {
		for way, comes := range map[string]func(*Store) error{
			"transfer": func(s *Store) error {
				coming, by := coming, transfer("t1", other)
				coming.State, by.From, by.To = Moving, node("one").ID, "here"
				return s.Expect(coming, one.kept, by, public("one"))
			},
			"standby": func(s *Store) error {
				coming, by := coming, stand("s1", other)
				coming.State, by.State, by.Primary, by.Node = Standby, StandbyStanding, node("one").ID, "here"
				return s.StandBy(coming, one.kept, by, public("one"))
			},
		} {
			s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
			trusts(t, s, "one", "two")
			if one.by != "" {
				must(t, heeds(s, other, one.by, 5, one.live))
			}
			before := credentials(t, s)
			err := comes(s)
			if one.is == (Credential{}) {
				is := new(Elses)
				if !errors.As(err, &is) || (is.By == "") != (one.by == "") || !strings.Contains(err.Error(), "node rebind "+other) {
					t.Errorf("%s, by a %s: %v", what, way, err)
				}
				if got := credentials(t, s); !reflect.DeepEqual(got, before) || len(rows(t, s))+len(transfers(t, s))+len(stands(t, s)) != 0 {
					t.Errorf("%s, by a %s: something is written: %+v", what, way, got)
				}
				continue
			}
			want := one.is
			want.Home, want.Node, want.By = other, "here", node("one").ID
			if got := credentials(t, s); err != nil || len(got) != 1 || got[0] != want {
				t.Errorf("%s, by a %s: %v, and it holds %+v", what, way, err, got)
			}
			// It is the home's here from then on, and nobody has to say so again.
			must(t, s.Owns(other, "here"))
		}
	}
}

// What is kept here is the home's own where the home was made here, or came from the node by
// whose word it is. What a transfer or a standby that came to nothing says is nothing.
func TestWhatIsKeptIsAHomesOwnByWhatIsWrittenDown(t *testing.T) {
	comes := func(from string, state TransferState) func(*Store) error {
		return func(s *Store) error {
			by := transfer("t1", other)
			by.From, by.To, by.State = node(from).ID, "here", state
			return s.AddTransfer(by)
		}
	}
	stands := func(primary string, state StandbyState) func(*Store) error {
		return func(s *Store) error {
			by := stand("s1", other)
			by.Primary, by.Node, by.State = node(primary).ID, "here", state
			if state == StandbyTaking {
				by.Pinned = "v1"
			}
			return s.AddStand(by)
		}
	}
	went := func(s *Store) error {
		by := transfer("t1", other)
		by.From, by.To, by.State = "here", node("one").ID, TransferAbandoned
		return s.AddTransfer(by)
	}
	for what, one := range map[string]struct {
		by   string
		came func(*Store) error
		own  bool
	}{
		"made here":                                   {"", nil, true},
		"made here, and was to go":                    {"", went, true},
		"made here, by another's word":                {"one", nil, false},
		"came, by its node's word":                    {"one", comes("one", TransferDone), true},
		"is coming, by its node's word":               {"one", comes("one", TransferHandedOff), true},
		"came, by a third's word":                     {"two", comes("one", TransferDone), false},
		"came, by nobody's word":                      {"", comes("one", TransferDone), false},
		"was to come and did not, by its node's":      {"one", comes("one", TransferAbandoned), false},
		"is stood by for, by its node's word":         {"one", stands("one", StandbyStanding), true},
		"is taken over, by its node's word":           {"one", stands("one", StandbyTaking), true},
		"was taken over, by a third's word":           {"two", stands("one", StandbyTaken), false},
		"was taken over, by nobody's word":            {"", stands("one", StandbyTaken), false},
		"was stood by for, and is not, by its node's": {"one", stands("one", StandbyCleared), false},
	} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		trusts(t, s, "one", "two")
		if one.by != "" {
			must(t, heeds(s, other, one.by, 3, false))
		}
		row := home(1)
		row.ID = other
		must(t, s.Add(row))
		if one.came != nil {
			must(t, one.came(s))
		}
		if err := s.Owns(other, "here"); (err == nil) != one.own || err != nil && !errors.As(err, new(*Elses)) {
			t.Errorf("%s: %v", what, err)
		}
	}
}

// Of a home that is here its operator says that what is kept is by the word of the node it
// came from, where that is not written down, and by no other's.
func TestAnOperatorSaysThatWhatIsKeptCameWithTheHome(t *testing.T) {
	for what, by := range map[string]string{"a third's word": "two", "nobody's word": ""} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		trusts(t, s, "one", "two")
		one, two := node("one").ID, node("two").ID
		if by != "" {
			must(t, heeds(s, other, by, 3, false))
		}
		row, came := home(1), transfer("t1", other)
		row.ID, came.From, came.To, came.State = other, one, "here", TransferDone
		must(t, errors.Join(s.Add(row), s.AddTransfer(came)))
		for _, err := range []error{s.Bind(other, "here", two), s.Rebind(other, "here", two)} {
			if !errors.Is(err, ErrOwn) {
				t.Errorf("%s: a third has it: %v", what, err)
			}
		}
		if by == "" {
			must(t, s.Bind(other, "here", one))
		} else {
			must(t, s.Rebind(other, "here", one))
		}
		must(t, s.Owns(other, "here"))
	}
}
