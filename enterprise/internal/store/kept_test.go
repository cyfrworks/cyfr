// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
)

// other is a home that is known here by another node's word, or was.
const other = "ponmlkjihgfedcba"

// For as long as there is any row of a home here nobody else's word counts for it, also
// where it is removed and something is left: it is not known here, signed over or bound.
func TestNobodysWordCountsForAHomeThatHasARowHere(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one", "two")
	key := signers(t, s, 1)[0]
	must(t, s.Heed(Credential{Home: other, Node: "here", By: key.ID(), Epoch: 1}, key.Public(), false, nil))
	row := home(1)
	row.ID = other
	must(t, s.Add(row))
	shown := [][]byte{signed(t, key, other, node("two").ID, 9)}
	before := boundAt(t, s, other)
	for _, state := range []State{Closed, Open, Moving, Standby, Removed} {
		must(t, s.Move(other, state))
		_, unbound := s.Unbind(other, "here", node("two").ID)
		for what, err := range map[string]error{
			"it is known":              s.Heed(Credential{Home: other, Node: "here", By: key.ID(), Epoch: 1, Live: true}, key.Public(), true, nil),
			"it is known by a third's": s.Heed(Credential{Home: other, Node: "here", By: node("two").ID, Epoch: 9, Live: true}, public("two"), true, shown),
			"it is ended by a third's": s.Heed(Credential{Home: other, Node: "here", By: node("two").ID, Epoch: 9}, public("two"), true, shown),
			"it is unbound":            unbound, "it is rebound": s.Rebind(other, "here", node("two").ID), "it is bound": s.Bind(other, "here", node("two").ID),
		} {
			if !errors.Is(err, ErrOwn) {
				t.Errorf("%s: %s: %v", state, what, err)
			}
		}
		if is := boundAt(t, s, other); is != before {
			t.Errorf("%s: it is %+v, and was %+v", state, is, before)
		}
		// It is had known elsewhere only while it is this node's to have.
		if _, _, err := s.Draw(other, node("two").ID, "here", nil); (err == nil) != (state == Closed || state == Open) {
			t.Errorf("%s: it is had known elsewhere: %v", state, err)
		}
		must(t, s.Forgot(other, node("two").ID, "here"))
	}
	must(t, s.Remove(other))
	must(t, s.Heed(Credential{Home: other, Node: "here", By: key.ID(), Epoch: 9, Live: true}, key.Public(), true, nil))
}

// signers are nodes that are trusted here and whose keys the test has.
func signers(t *testing.T, s *Store, many int) (keys []*identity.Key) {
	t.Helper()
	for range many {
		key, err := identity.Load(t.TempDir())
		must(t, errors.Join(err, s.Trust(key.ID(), key.Public())))
		keys = append(keys, key)
	}
	return keys
}

func signed(t *testing.T, by *identity.Key, home, to string, opening int64) []byte {
	t.Helper()
	text, err := by.HandsOver(home, to, opening)
	must(t, err)
	return text
}

// Whose word counts here is another's once the one whose it is has signed the home over, to
// that one or by way of others: each handover is for one home, one node and one opening.
func TestAHomeIsKnownByTheWordOfWhomItWasSignedOverTo(t *testing.T) {
	type nodes struct{ a, b, c, d *identity.Key }
	const last = 5
	for what, one := range map[string]struct {
		shown func(n nodes) [][]byte
		// live is whether it is known here still, by an opening that is not over.
		live bool
		// after is an opening of the home at a that was heard of since.
		after int64
		is    bool
	}{
		"nothing is shown":          {func(nodes) [][]byte { return nil }, false, 0, false},
		"to the one that asks":      {func(n nodes) [][]byte { return [][]byte{signed(t, n.a, other, n.c.ID(), last)} }, false, 0, true},
		"while it is known here":    {func(n nodes) [][]byte { return [][]byte{signed(t, n.a, other, n.c.ID(), last)} }, true, 0, true},
		"of another home":           {func(n nodes) [][]byte { return [][]byte{signed(t, n.a, "abcdefghijklmnop", n.c.ID(), last)} }, false, 0, false},
		"to another node than asks": {func(n nodes) [][]byte { return [][]byte{signed(t, n.a, other, n.b.ID(), last)} }, false, 0, false},
		"by one whose it is not":    {func(n nodes) [][]byte { return [][]byte{signed(t, n.b, other, n.c.ID(), last)} }, false, 0, false},
		"by the one that asks":      {func(n nodes) [][]byte { return [][]byte{signed(t, n.c, other, n.c.ID()[:31]+"0", last)} }, false, 0, false},
		"by way of another": {func(n nodes) [][]byte {
			return [][]byte{signed(t, n.a, other, n.b.ID(), last), signed(t, n.b, other, n.c.ID(), 8)}
		}, false, 0, true},
		"by way of another, in any order": {func(n nodes) [][]byte {
			return [][]byte{signed(t, n.b, other, n.c.ID(), 8), signed(t, n.a, other, n.b.ID(), last)}
		}, false, 0, true},
		"by way of another that is before": {func(n nodes) [][]byte {
			return [][]byte{signed(t, n.a, other, n.b.ID(), last), signed(t, n.b, other, n.c.ID(), 3)}
		}, false, 0, false},
		"by way of one not trusted": {func(n nodes) [][]byte {
			return [][]byte{signed(t, n.a, other, n.d.ID(), last), signed(t, n.d, other, n.c.ID(), 8)}
		}, false, 0, false},
		"after it came back":          {func(n nodes) [][]byte { return [][]byte{signed(t, n.a, other, n.c.ID(), last)} }, false, 9, false},
		"after it came back and went": {func(n nodes) [][]byte { return [][]byte{signed(t, n.a, other, n.c.ID(), 9)} }, false, 9, true},
		"of two by one, the last": {func(n nodes) [][]byte {
			return [][]byte{signed(t, n.a, other, n.b.ID(), 9), signed(t, n.a, other, n.c.ID(), last)}
		}, false, 0, false},
		"in a ring": {func(n nodes) [][]byte {
			return [][]byte{signed(t, n.a, other, n.b.ID(), last), signed(t, n.b, other, n.a.ID(), last)}
		}, false, 0, false},
		"with what is none beside it": {func(n nodes) [][]byte { return [][]byte{nil, []byte("{}"), signed(t, n.a, other, n.c.ID(), last)} }, false, 0, true},
	} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		keys := signers(t, s, 4)
		n := nodes{keys[0], keys[1], keys[2], keys[3]}
		must(t, s.Heed(Credential{Home: other, Node: "here", By: n.a.ID(), Epoch: 3, Live: true, Opening: max(last, one.after)}, n.a.Public(), false, nil))
		if !one.live {
			must(t, s.Heed(Credential{Home: other, Node: "here", By: n.a.ID(), Epoch: 4}, n.a.Public(), true, nil))
		}
		must(t, s.Untrust(n.d.ID()))
		before, shown := boundAt(t, s, other), one.shown(n)
		says := Credential{Home: other, Node: "here", By: n.c.ID(), Term: 1, Epoch: 20, Live: true, Opening: 30}
		whose, err := s.Whose(other, "here", n.c.ID(), true, shown), s.Heed(says, n.c.Public(), true, shown)
		if (whose == nil) != one.is || (err == nil) != one.is {
			t.Errorf("%s: %v, and %v", what, whose, err)
		}
		if is := boundAt(t, s, other); one.is && is != says || !one.is && (is != before || !errors.As(err, new(*Elses)) || !strings.Contains(err.Error(), "node rebind "+other)) {
			t.Errorf("%s: it is %+v, by %v", what, is, err)
		}
		if one.is {
			// The one before says nothing of it any more, whatever it shows again.
			if err := s.Heed(Credential{Home: other, Node: "here", By: n.a.ID(), Epoch: 99}, n.a.Public(), true, shown); !errors.As(err, new(*Elses)) {
				t.Errorf("%s: the one before is heeded: %v", what, err)
			}
		}
	}
}

// Of more handovers than a home has at the most none counts.
func TestNoMoreHandoversAreReadThanAHomeHas(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	keys := signers(t, s, 2)
	must(t, s.Heed(Credential{Home: other, Node: "here", By: keys[0].ID(), Epoch: 3}, keys[0].Public(), false, nil))
	shown := make([][]byte, identity.MostHandovers-1)
	shown = append(shown, signed(t, keys[0], other, keys[1].ID(), 1))
	must(t, s.Whose(other, "here", keys[1].ID(), true, shown))
	if err := s.Whose(other, "here", keys[1].ID(), true, append(shown, nil)); !errors.As(err, new(*Elses)) {
		t.Errorf("one more than that: %v", err)
	}
}

// A word that is nobody's any more, since its node is not trusted, holds nothing back where
// nothing is here by it. Where something is kept it does, before the operator says whose.
func TestTheWordOfANodeThatIsTrustedNoMoreHoldsBackWhatIsKeptAlone(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	keys := signers(t, s, 2)
	a, b := keys[0], keys[1]
	must(t, s.Heed(Credential{Home: other, Node: "here", By: a.ID(), Epoch: 3, Live: true}, a.Public(), false, nil))
	shown := [][]byte{signed(t, a, other, b.ID(), 1)}
	if err := s.Whose(other, "here", b.ID(), false, nil); !errors.As(err, new(*Elses)) {
		t.Errorf("while it is trusted, and nothing is kept: %v", err)
	}
	must(t, s.Untrust(a.ID()))
	for _, shown := range [][][]byte{nil, shown} {
		if err := s.Whose(other, "here", b.ID(), true, shown); !errors.As(err, new(*Elses)) {
			t.Errorf("with something kept: %v", err)
		}
	}
	must(t, s.Heed(Credential{Home: other, Node: "here", By: b.ID(), Term: 1, Epoch: 4, Live: true}, b.Public(), false, nil))
	if err := s.Heed(Credential{Home: other, Node: "here", By: b.ID(), Term: 1, Epoch: 4}, b.Public(), false, nil); !errors.As(err, new(*Behind)) {
		t.Errorf("no later epoch than before: %v", err)
	}
}

// A home that comes has what is here under its id where that is by the word of the node it
// comes from, or was signed over to that one. Where it is by another's, or by nobody's that
// is known, the home does not come. Nothing is written but that it was signed over: a home
// that does not come after all leaves whose word counts here as it was.
func TestAHomeComesToWhatIsHereByItsOwnNodesWordAlone(t *testing.T) {
	coming := home(1)
	coming.ID, coming.Replicated = other, true
	for what, one := range map[string]struct {
		by         string
		live, kept bool
		signs      bool
		comes      bool
		// passes is whether it is written down once it is here that its word is what counts.
		passes bool
	}{
		"nothing is here":                     {"", false, false, false, true, false},
		"nobody says whose it is":             {"", false, true, false, false, false},
		"its own node's":                      {"from", false, true, false, true, false},
		"its own node's, and it is known":     {"from", true, true, false, true, false},
		"another's":                           {"third", false, true, false, false, false},
		"another's that has signed it over":   {"third", false, true, true, true, true},
		"another has it known, with no disk":  {"third", true, false, false, false, false},
		"another had it known, with no disk":  {"third", false, false, false, false, false},
		"another had it, and signed it over":  {"third", false, false, true, true, true},
		"one that nobody trusts had it known": {"lost", false, false, false, true, false},
		"one that nobody trusts keeps it":     {"lost", false, true, true, false, false},
	} {
		for _, way := range []string{"transfer", "standby"} {
			s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
			keys := signers(t, s, 3)
			of := map[string]*identity.Key{"from": keys[0], "third": keys[1], "lost": keys[2]}
			from := of["from"]
			var shown [][]byte
			if by := of[one.by]; by != nil {
				must(t, s.Heed(Credential{Home: other, Node: "here", By: by.ID(), Epoch: 5, Live: one.live}, by.Public(), false, nil))
				if one.signs {
					shown = [][]byte{signed(t, by, other, from.ID(), 4)}
				}
			}
			must(t, s.Untrust(of["lost"].ID()))
			before := credentials(t, s)
			took := 0
			s.Unknown = func(home string) error {
				if took++; home != other {
					t.Errorf("%s is known no more", home)
				}
				return nil
			}
			comes := func() error {
				row := coming
				if way == "standby" {
					by := stand("s1", other)
					row.State, by.State, by.Primary, by.Node = Standby, StandbyStanding, from.ID(), "here"
					return s.StandBy(row, one.kept, shown, by, from.Public())
				}
				by := transfer("t1", other)
				row.State, by.From, by.To = Moving, from.ID(), "here"
				return s.Expect(row, one.kept, shown, by, from.Public())
			}
			// What the Locus knew it by goes with whoever's word that was, and before the home is
			// here: where it does not, the home does not come.
			if one.comes && one.by != "from" {
				goes := s.Unknown
				s.Unknown = func(string) error { return errors.New("the disk says no") }
				if err := comes(); err == nil || !strings.Contains(err.Error(), "the disk says no") || !reflect.DeepEqual(credentials(t, s), before) || len(rows(t, s)) != 0 {
					t.Errorf("%s, by a %s: what it was known by does not go: %v, and it holds %+v", what, way, err, credentials(t, s))
				}
				s.Unknown = goes
			}
			err := comes()
			if want := one.comes && one.by != "from"; want != (took == 1) || took > 1 {
				t.Errorf("%s, by a %s: what it was known by was taken away %d times", what, way, took)
			}
			got := credentials(t, s)
			if !one.comes {
				is := new(Elses)
				if !errors.As(err, &is) || (is.By == "") != (one.by == "") || !strings.Contains(err.Error(), "node rebind "+other) {
					t.Errorf("%s, by a %s: %v", what, way, err)
				}
				if !reflect.DeepEqual(got, before) || len(rows(t, s))+len(transfers(t, s))+len(stands(t, s)) != 0 {
					t.Errorf("%s, by a %s: something is written: %+v", what, way, got)
				}
				continue
			}
			must(t, err)
			if one.passes {
				if len(got) != 1 || got[0] != (Credential{Home: other, Node: "here", By: from.ID(), Term: 1, Silent: true}) {
					t.Errorf("%s, by a %s: it holds %+v", what, way, got)
				}
			} else if !reflect.DeepEqual(got, before) {
				t.Errorf("%s, by a %s: something is written: %+v", what, way, got)
			}
		}
	}
}

// A home that has gone from here is known here by the next node's word from then on, where it
// was by another's before it came. That is said while its row is here, and never after: whoever
// has it since may have said something.
func TestAHomeThatWentIsKnownHereByTheNextNodesWord(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	keys := signers(t, s, 2)
	from, to := keys[0], keys[1]
	row := home(1)
	row.ID = other
	must(t, errors.Join(s.Add(row), s.Follows(other, "here", to.ID(), 7, false)))
	if got := credentials(t, s); len(got) != 0 {
		t.Errorf("one that was never known here by another's word: %+v", got)
	}
	must(t, errors.Join(s.Move(other, Removed), s.Remove(other), s.Heed(Credential{Home: other, Node: "here", By: from.ID(), Epoch: 3, Live: true}, from.Public(), false, nil), s.Add(row)))
	for range 2 {
		must(t, s.Follows(other, "here", to.ID(), 7, false))
		if is := boundAt(t, s, other); is != (Credential{Home: other, Node: "here", By: to.ID(), Term: 1, Opening: 7}) {
			t.Errorf("it is %+v", is)
		}
	}
	must(t, errors.Join(s.Move(other, Removed), s.Remove(other)))
	was := boundAt(t, s, other)
	must(t, s.Follows(other, "here", from.ID(), 9, false))
	if is := boundAt(t, s, other); is != was {
		t.Errorf("once its row is gone it is %+v", is)
	}
}

// What was heeded of a home is done for as long as it is what counts, and not once the home is
// this node's own, nor by an earlier word than the last, nor by another's. A home that was here
// in between, and went back to the node that it came from, is another matter by then.
func TestWhatWasHeededIsDoneWhileItCounts(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one", "two")
	one, two := node("one").ID, node("two").ID
	was := Credential{Home: other, Node: "here", By: one, Epoch: 3, Live: true}
	withdrawn := was
	withdrawn.Live = false
	fails := errors.New("the disk says no")
	while := func(what string, c Credential, want any) {
		t.Helper()
		did := false
		err := s.While(c, func() error { did = true; return fails })
		is := false
		switch want := want.(type) {
		case nil:
			is = errors.Is(err, fails)
		case error:
			is = errors.Is(err, want)
		default:
			is = errors.As(err, want)
		}
		if !is || did != (want == nil) {
			t.Errorf("%s: it is done: %v, %v", what, did, err)
		}
	}
	while("of a home that was never known", was, new(*Elses))
	must(t, heeds(s, other, "one", 3, true))
	while("as it was heeded", was, nil)
	while("its end, before that is written down", withdrawn, nil)
	by := was
	by.By = two
	while("by another's word", by, new(*Elses))
	for _, epoch := range []int64{2, 4} {
		of := was
		of.Epoch = epoch
		while("of another epoch", of, new(*Behind))
	}
	of := was
	of.Term = 1
	while("of another term", of, new(*Behind))
	must(t, s.Ended(other, "here"))
	while("once it has ended", was, new(*Behind))
	while("its end", withdrawn, nil)
	row := home(1)
	row.ID = other
	must(t, s.Add(row))
	while("once the home is here", withdrawn, ErrOwn)
	must(t, s.Move(other, Removed))
	while("before all of it is gone", withdrawn, ErrOwn)
	must(t, errors.Join(s.Follows(other, "here", one, 7, false), s.Remove(other)))
	while("once it went back", withdrawn, new(*Behind))
	if is := boundAt(t, s, other); is != (Credential{Home: other, Node: "here", By: one, Term: 1, Opening: 7}) {
		t.Errorf("it is %+v", is)
	}
}

// A home that this node stood by for, or that was to come here, is found to be this node's once
// hostd.db was put back: in the step that writes that down, what its Locus knew the home by from
// the other node goes. Where it does not go nothing is written.
func TestAHomeThatIsFoundToBeThisNodesIsKnownByNoOthersWord(t *testing.T) {
	coming := transfer("t1", other)
	coming.From, coming.To, coming.State = node("one").ID, "here", TransferPreparing
	came, went := coming, coming
	came.State = TransferDone
	went.ID, went.From, went.To, went.State = "t2", "here", node("two").ID, TransferHandedOff
	stood := stand("s1", other)
	stood.Primary, stood.Node, stood.State = node("one").ID, "here", StandbyStanding
	took := stood
	took.State = StandbyTaken
	for what, one := range map[string]struct {
		is  State
		add func(s *Store) error
		own func(s *Store) error
	}{
		"stood by for":              {Standby, func(s *Store) error { return s.AddStand(stood) }, func(s *Store) error { return s.ShiftStand(took, Standby, Barred) }},
		"to come":                   {Moving, func(s *Store) error { return s.AddTransfer(coming) }, func(s *Store) error { return s.Shift(came, Moving, Barred) }},
		"to come, and gone further": {Moving, func(s *Store) error { return s.AddTransfer(coming) }, func(s *Store) error { return s.Succeed(came, went, Moving, Moving) }},
	} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		trusts(t, s, "one", "two")
		row := home(1)
		row.ID, row.State = other, one.is
		must(t, errors.Join(s.Add(row), one.add(s), heeds(s, other, "one", 1, true)))
		s.Unknown = func(string) error { return errors.New("the disk says no") }
		before := []any{rows(t, s), transfers(t, s), stands(t, s), credentials(t, s)}
		if err := one.own(s); err == nil || !reflect.DeepEqual([]any{rows(t, s), transfers(t, s), stands(t, s), credentials(t, s)}, before) {
			t.Errorf("%s: what it was known by does not go: %v, and it holds %+v", what, err, rows(t, s))
		}
		gone := ""
		s.Unknown = func(home string) error { gone = home; return nil }
		must(t, one.own(s))
		if is := credentials(t, s); gone != other || len(is) != 1 || is[0].Live || rows(t, s)[0].Theirs {
			t.Errorf("%s: %q is known no more, by %+v, and it is %+v", what, gone, is, rows(t, s)[0])
		}
	}
}
