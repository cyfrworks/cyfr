// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package places

import (
	"bytes"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	home = "abcdefghijklmnop"
	at   = "group/places/" + home
)

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// group is a bucket and what is kept in it, and side a node that has a part in it.
type group struct {
	*testing.T
	*replicatest.Bucket
}

type side struct {
	*Book
	in   *group
	rows *store.Store
	log  *hosttest.Log
}

func nodes(t *testing.T, many int) (in *group, all []*side) {
	t.Helper()
	in = &group{t, replicatest.New(t)}
	for range many {
		root := t.TempDir()
		path := filepath.Join(root, "bucket.env")
		must(t, os.WriteFile(path, []byte(replicatest.KeyFile()), 0o600))
		key, err := replica.ReadKey(path)
		must(t, err)
		own, err := identity.Load(root)
		must(t, err)
		rows, err := store.New(filepath.Join(root, "hostd.db"))
		must(t, err)
		t.Cleanup(func() { _ = rows.Close() })
		log := new(hosttest.Log)
		says := slog.New(slog.NewTextHandler(log, nil))
		all = append(all, &side{in: in, rows: rows, log: log, Book: &Book{Key: own, Rows: rows, Log: says, Group: &replica.Group{
			Storage: &replica.S3{Bucket: replicatest.Name, Region: replicatest.Region, Endpoint: in.URL, Key: key, Client: replica.NewClient(), Now: time.Now},
			Node:    own.ID(), Prefix: "group/", Log: says,
		}}})
	}
	for _, one := range all {
		for _, other := range all {
			if one != other {
				must(t, one.rows.Trust(other.self(), other.Key.Public()))
			}
		}
	}
	return in, all
}

// has is the home's claim, since that opening.
func (s *side) has(opening int64, change func(*replica.Claim)) {
	s.in.Helper()
	claim := replica.Claim{Home: home, Owner: s.self(), Generation: opening, Runs: []replica.Run{}, Write: "a-write"}
	if change != nil {
		change(&claim)
	}
	text, err := json.Marshal(claim)
	must(s.in.T, err)
	s.in.Put("group/homes/"+home+"/claim", text)
}

func offers(to *side) func(*replica.Claim) {
	return func(c *replica.Claim) { c.OfferedTo = to.self() }
}

// at are the nodes at which the home keeps something, as the node has it written down.
func (s *side) at() []string {
	s.in.Helper()
	is, err := s.kept(home)
	must(s.in.T, err)
	return is
}

// signed is by whom, to whom and after which opening the home was signed over.
func (s *side) signed() (all []identity.Handover) {
	s.in.Helper()
	shown, err := s.Handovers(s.in.Context(), home)
	must(s.in.T, err)
	for _, text := range shown {
		is, err := identity.Says(text)
		must(s.in.T, err)
		all = append(all, is)
	}
	return all
}

// goes has the home go to the other after that opening.
func (s *side) goes(to *side, last int64) {
	s.in.Helper()
	s.has(last, offers(to))
	must(s.in.T, s.Passes(s.in.Context(), home, to.self(), last))
	must(s.in.T, to.Takes(s.in.Context(), home, s.self(), last, true))
	to.has(last+1, nil)
}

func (s *side) over(to *side, opening int64) identity.Handover {
	return identity.Handover{From: s.self(), To: to.self(), Home: home, Opening: opening}
}

var one, two, three = strings.Repeat("1", 32), strings.Repeat("2", 32), strings.Repeat("3", 32)

// Whichever of the two writes first as a home was taken over, what the first signs comes to
// be there, and what the other knows by then stays.
func TestAHomeIsSignedOverWhicheverOfTheTwoWritesFirst(t *testing.T) {
	t.Parallel()
	for what, first := range map[string]bool{"the node that had it": true, "the node that has it": false} {
		in, all := nodes(t, 2)
		a, b := all[0], all[1]
		a.has(4, nil)
		must(t, a.Adds(t.Context(), home, one, two))
		b.has(5, nil)
		signs := func() { must(t, a.Passes(t.Context(), home, b.self(), 4)) }
		if first {
			signs()
		}
		must(t, b.Takes(t.Context(), home, a.self(), 4, false))
		must(t, b.Adds(t.Context(), home, three))
		if !first {
			signs()
		}
		// Each does so again, as after it was ended in the middle.
		was := bytes.Clone(in.Get(at))
		signs()
		must(t, b.Takes(t.Context(), home, a.self(), 4, false))
		if !bytes.Equal(in.Get(at), was) {
			t.Errorf("%s first: it is another once it is done again", what)
		}
		if got := b.signed(); !slices.Equal(got, []identity.Handover{a.over(b, 4)}) {
			t.Errorf("%s first: it is signed over by %+v", what, got)
		}
		if got := b.at(); !slices.Equal(got, []string{one, two}) {
			t.Errorf("%s first: it knows of %v", what, got)
		}
		must(t, b.Adds(t.Context(), home))
		if got := b.at(); !slices.Equal(got, []string{one, two, three}) {
			t.Errorf("%s first: what stands there is not written down: %v", what, got)
		}
	}
}

// What a node was still to add that has the home no more is not written: neither once the
// other has taken it, nor where that comes between what it read and what it writes.
func TestANodeAddsNothingToAHomeThatHasLeftIt(t *testing.T) {
	t.Parallel()
	in, all := nodes(t, 2)
	a, b := all[0], all[1]
	a.has(4, nil)
	must(t, a.Adds(t.Context(), home, one))
	refused := func(what string) {
		t.Helper()
		was := bytes.Clone(in.Get(at))
		if err := a.Adds(t.Context(), home, two); !errors.Is(err, replica.ErrElsewhere) || !bytes.Equal(in.Get(at), was) {
			t.Errorf("%s: %v", what, err)
		}
	}
	a.has(4, offers(b))
	refused("it is offered")
	a.has(4, func(c *replica.Claim) { c.Retired = true })
	refused("it is removed")
	b.has(5, nil)
	refused("it is the other's by its claim")
	// It read that the home is its own, and writes once that is so no more.
	a.has(4, nil)
	var taken atomic.Bool
	in.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, at) && taken.CompareAndSwap(false, true) {
			b.has(5, nil)
			if err := b.Takes(t.Context(), home, a.self(), 4, false); err != nil {
				t.Error(err)
			}
		}
		return 0
	})
	err := a.Adds(t.Context(), home, two)
	in.Breaks(nil)
	if !errors.Is(err, replica.ErrElsewhere) || !taken.Load() {
		t.Errorf("as the other takes it: %v", err)
	}
	if got := b.at(); !slices.Equal(got, []string{one}) {
		t.Errorf("it knows of %v", got)
	}
}

// A home that goes from node to node is signed over once by each, the last time that it was:
// what one signed before the home came back to it is there no more.
func TestEachNodeSignsAHomeOverOnce(t *testing.T) {
	t.Parallel()
	_, all := nodes(t, 3)
	a, b, c := all[0], all[1], all[2]
	a.has(1, nil)
	must(t, a.Adds(t.Context(), home, one))
	a.goes(b, 1)
	b.goes(a, 2)
	if got := a.signed(); !slices.Equal(got, []identity.Handover{b.over(a, 2)}) {
		t.Errorf("once it is back it is signed over by %+v", got)
	}
	a.goes(c, 3)
	if got := c.signed(); !slices.Equal(got, []identity.Handover{b.over(a, 2), a.over(c, 3)}) {
		t.Errorf("once it went on it is signed over by %+v", got)
	}
	for _, side := range all {
		if got := side.at(); !slices.Equal(got, []string{one}) {
			t.Errorf("it knows of %v", got)
		}
	}
}

// Of as many handovers as there may be the one from longest ago goes, and it is written down
// what comes of that.
func TestOfTooManyHandoversTheFirstGoes(t *testing.T) {
	t.Parallel()
	_, all := nodes(t, 2)
	a, b := all[0], all[1]
	p := &page{Home: home}
	for i := range identity.MostHandovers {
		key, err := identity.Load(t.TempDir())
		must(t, err)
		// Those that are later stand first.
		text, err := key.HandsOver(home, a.self(), int64(identity.MostHandovers-i))
		must(t, err)
		p.Handovers = append(p.Handovers, text)
	}
	first, err := identity.Says(p.Handovers[identity.MostHandovers-1])
	must(t, err)
	must(t, a.signs(p, listed{}))
	text, err := json.Marshal(p)
	must(t, err)
	a.in.Put(at, text)
	last := int64(identity.MostHandovers + 1)
	a.has(last, offers(b))
	must(t, a.Passes(t.Context(), home, b.self(), last))
	got := a.signed()
	if len(got) != identity.MostHandovers || slices.Contains(got, first) || !slices.Contains(got, a.over(b, last)) || got[0].Opening != identity.MostHandovers {
		t.Errorf("there are %d: %+v", len(got), got)
	}
	if text := a.log.String(); !strings.Contains(text, first.From) || !strings.Contains(text, "node rebind") {
		t.Errorf("nobody is told\n%s", text)
	}
	must(t, b.Takes(t.Context(), home, a.self(), last, true))
}

// A home is taken from the node that it comes from, and by the last word of that one: not
// where the claim does not say so, nor by what another wrote or what is from before.
func TestAHomeIsTakenByTheLastWordOfTheNodeThatHadIt(t *testing.T) {
	t.Parallel()
	in, all := nodes(t, 3)
	a, b, c := all[0], all[1], all[2]
	refused := func(what string, want error) {
		t.Helper()
		if err := b.Takes(t.Context(), home, a.self(), 4, true); err == nil || want != nil && !errors.Is(err, want) {
			t.Errorf("%s: %v", what, err)
		}
		if got := b.at(); len(got) != 0 {
			t.Errorf("%s: it knows of %v", what, got)
		}
	}
	a.has(4, nil)
	must(t, a.rows.Inherit(home, a.self(), []string{one}))
	must(t, a.Adds(t.Context(), home))
	refused("it is the other's", replica.ErrElsewhere)
	a.has(4, offers(c))
	refused("it is offered to a third", replica.ErrElsewhere)
	a.has(4, offers(b))
	refused("it is not handed over yet", replica.ErrPutBack)
	before := bytes.Clone(in.Get(at))
	must(t, a.Passes(t.Context(), home, b.self(), 4))
	after := bytes.Clone(in.Get(at))
	in.Put(at, before)
	refused("what was there before was put back", replica.ErrPutBack)
	for what, change := range map[string]func(*page){
		"a third's word":       func(p *page) { must(t, c.signs(p, listed{Nodes: []string{two}, Opening: 4})) },
		"no word":              func(p *page) { p.Listed = []byte("{}") },
		"another home's":       func(p *page) { p.Home = "ponmlkjihgfedcba" },
		"too many signed that": func(p *page) { p.Handovers = make([][]byte, identity.MostHandovers+1) },
	} {
		p := new(page)
		must(t, json.Unmarshal(after, p))
		change(p)
		text, err := json.Marshal(p)
		must(t, err)
		in.Put(at, text)
		refused(what, ErrNoPage)
	}
	in.Put(at, []byte("nothing of the kind"))
	refused("something else", ErrNoPage)
	// The one that hands it over writes it whatever is there.
	must(t, a.Passes(t.Context(), home, b.self(), 4))
	must(t, b.Takes(t.Context(), home, a.self(), 4, true))
	if got := b.at(); !slices.Equal(got, []string{one}) {
		t.Errorf("it knows of %v", got)
	}
}

// A home comes back to where it was, and what that node wrote itself in an earlier stay of the
// home is put back: it is nobody's word of what the home keeps by now. What the node wrote as
// the home came this time is, however often it is asked.
func TestAPageFromAnEarlierStayOfTheHomeIsNoWordOfThisOne(t *testing.T) {
	t.Parallel()
	for what, handed := range map[string]bool{"it is handed over": true, "it is taken over": false} {
		in, all := nodes(t, 2)
		a, b := all[0], all[1]
		page := func() []byte { return bytes.Clone(in.Get(at)) }
		a.has(1, nil)
		must(t, a.Adds(t.Context(), home, one))
		made := page()
		a.goes(b, 1)
		b.goes(a, 2)
		came := page()
		must(t, a.Adds(t.Context(), home, two))
		added := page()
		a.goes(b, 3)
		must(t, b.Adds(t.Context(), home, three))
		if handed {
			b.has(4, offers(a))
			must(t, b.Passes(t.Context(), home, a.self(), 4))
		} else {
			a.has(5, nil)
		}
		last, was := page(), a.at()
		for when, old := range map[string][]byte{"as the home was made there": made, "as it came the first time": came, "after that": added} {
			in.Put(at, old)
			if err := a.Takes(t.Context(), home, b.self(), 4, handed); !errors.Is(err, replica.ErrPutBack) || !bytes.Equal(in.Get(at), old) {
				t.Errorf("%s, by what was written %s: %v", what, when, err)
			}
			if got := a.at(); !slices.Equal(got, was) || slices.Contains(got, three) {
				t.Errorf("%s, by what was written %s: it knows of %v", what, when, got)
			}
		}
		in.Put(at, last)
		must(t, a.Takes(t.Context(), home, b.self(), 4, handed))
		taken := page()
		if got := a.at(); !slices.Equal(got, []string{one, two, three}) {
			t.Errorf("%s: it knows of %v", what, got)
		}
		// Whoever took it was ended before that was written down here: it is done by then, also
		// where something was added since.
		for range 2 {
			must(t, a.Takes(t.Context(), home, b.self(), 4, handed))
			if !bytes.Equal(in.Get(at), taken) {
				t.Errorf("%s: it is another once it is done again", what)
			}
			a.has(5, nil)
			must(t, a.Adds(t.Context(), home, one, strings.Repeat("4", 32)))
			taken = page()
		}
	}
}

// The node that hands a home over is ended once the other has taken where the home keeps
// something, and before that one has claimed the home. It signs the home over again, and the
// list stays the other's to change. What the other wrote of an earlier stay is not taken for
// that.
func TestTheNodeThatHandsAHomeOverLeavesTheListToTheOneThatTookIt(t *testing.T) {
	t.Parallel()
	in, all := nodes(t, 2)
	a, b := all[0], all[1]
	b.has(1, nil)
	must(t, b.Adds(t.Context(), home, one))
	b.goes(a, 1)
	a.goes(b, 2)
	old := bytes.Clone(in.Get(at))
	b.goes(a, 3)
	must(t, a.rows.Inherit(home, a.self(), []string{one, two}))
	must(t, a.Adds(t.Context(), home))
	a.has(4, offers(b))
	in.Put(at, old)
	must(t, a.Passes(t.Context(), home, b.self(), 4))
	must(t, b.Takes(t.Context(), home, a.self(), 4, true))
	if got := b.at(); !slices.Equal(got, []string{one, two}) {
		t.Errorf("it knows of %v", got)
	}
	taken := bytes.Clone(in.Get(at))
	must(t, a.Passes(t.Context(), home, b.self(), 4))
	if !bytes.Equal(in.Get(at), taken) {
		t.Error("it is another once it is signed over again")
	}
	b.has(5, nil)
	must(t, b.Adds(t.Context(), home, three))
	must(t, b.Drops(t.Context(), home, one))
	if got := b.signed(); !slices.Equal(got, []identity.Handover{a.over(b, 4)}) {
		t.Errorf("it is signed over by %+v", got)
	}
}

// The hostd.db of the node that lost a home was put back since, and knows of fewer openings of
// it than there were. What the node signed after the last of them stands: whoever heard of that
// one takes nothing less.
func TestNothingLessIsSignedInThePlaceOfTheLastHandover(t *testing.T) {
	t.Parallel()
	in, all := nodes(t, 2)
	a, b := all[0], all[1]
	a.has(7, nil)
	must(t, a.Adds(t.Context(), home, one))
	b.has(8, nil)
	must(t, b.Takes(t.Context(), home, a.self(), 7, false))
	must(t, a.Passes(t.Context(), home, b.self(), 7))
	was := bytes.Clone(in.Get(at))
	must(t, a.Passes(t.Context(), home, b.self(), 5))
	if got := b.signed(); !bytes.Equal(in.Get(at), was) || !slices.Equal(got, []identity.Handover{a.over(b, 7)}) {
		t.Errorf("it is signed over by %+v", got)
	}
}

// A home is handed over once after one opening of it. Asked again to another node than the one
// that has it, as by one whose hostd.db was put back, nothing is signed: who has it stays. What somebody else put there
// in this node's name is no such thing.
func TestAHomeIsSignedOverOnceAfterAnOpening(t *testing.T) {
	t.Parallel()
	in, all := nodes(t, 3)
	a, b, c := all[0], all[1], all[2]
	a.has(7, nil)
	must(t, a.Adds(t.Context(), home, one))
	a.has(7, offers(c))
	must(t, a.Passes(t.Context(), home, c.self(), 7))
	c.has(8, nil)
	was := bytes.Clone(in.Get(at))
	must(t, a.Passes(t.Context(), home, b.self(), 7))
	if is, err := a.Signed(t.Context(), home); err != nil || is != a.over(c, 7) || !bytes.Equal(in.Get(at), was) {
		t.Errorf("it is signed over as %+v, %v", is, err)
	}
	forged, err := b.Key.HandsOver(home, c.self(), 99)
	must(t, err)
	p := new(page)
	must(t, json.Unmarshal(was, p))
	p.Handovers = append(p.Handovers, bytes.Replace(forged, []byte(b.self()), []byte(a.self()), 1))
	text, err := json.Marshal(p)
	must(t, err)
	in.Put(at, text)
	if is, err := a.Signed(t.Context(), home); err != nil || is != a.over(c, 7) {
		t.Errorf("with what is not its own there it is signed over as %+v, %v", is, err)
	}
}

// Of a home that is no more nothing is written, whoever had it.
func TestNothingIsSignedOfAHomeThatIsNoMore(t *testing.T) {
	t.Parallel()
	in, all := nodes(t, 2)
	a, b := all[0], all[1]
	a.has(4, nil)
	must(t, a.Adds(t.Context(), home, one))
	b.has(5, nil)
	must(t, b.Takes(t.Context(), home, a.self(), 4, false))
	must(t, b.Group.Forget(t.Context(), home))
	must(t, a.Passes(t.Context(), home, b.self(), 4))
	if keys := in.Keys(); len(keys) != 0 {
		t.Errorf("there is %q", keys)
	}
	// Nor of one that nobody but this node has.
	a.has(4, nil)
	if err := a.Passes(t.Context(), home, b.self(), 4); err == nil || in.Get(at) != nil {
		t.Errorf("it is signed over: %v", err)
	}
}

// What stands there is written once for as long as it is so, and has a node no more that said
// that nothing of the home is there.
func TestWhatStandsThereIsWhatIsWrittenDown(t *testing.T) {
	t.Parallel()
	in, all := nodes(t, 1)
	a := all[0]
	a.has(1, nil)
	var asked atomic.Int64
	in.Breaks(func(*http.Request) int { asked.Add(1); return 0 })
	must(t, a.rows.Inherit(home, a.self(), []string{one, two}))
	must(t, a.Adds(t.Context(), home))
	was := asked.Load()
	for range 3 {
		must(t, a.Adds(t.Context(), home))
	}
	if is := asked.Load(); is != was {
		t.Errorf("the storage is asked %d times for what is known", is-was)
	}
	stands := func() []string {
		t.Helper()
		p, _, err := a.read(t.Context(), home)
		must(t, err)
		is, err := a.lists(p, a.self())
		must(t, err)
		return is.Nodes
	}
	must(t, a.Drops(t.Context(), home, one))
	if got := stands(); !slices.Equal(got, []string{two}) {
		t.Errorf("it has %v", got)
	}
	// It is written down here still, and stands there again by that.
	must(t, a.Adds(t.Context(), home))
	if got := stands(); !slices.Equal(got, []string{one, two}) {
		t.Errorf("it has %v", got)
	}
}

// A node that a home was signed over to does not take it. As the home stays that is undone. And
// where it is offered to another before that, or that one has it by then, the last is signed, in
// the place of the first: nobody is heeded who never had it.
func TestNobodyIsSignedForWhoDidNotTakeTheHome(t *testing.T) {
	t.Parallel()
	in, all := nodes(t, 3)
	a, b, c := all[0], all[1], all[2]
	a.has(7, nil)
	must(t, a.Adds(t.Context(), home, one))
	a.has(7, offers(b))
	must(t, a.Passes(t.Context(), home, b.self(), 7))
	// Not while it is offered.
	was := bytes.Clone(in.Get(at))
	must(t, a.Stays(t.Context(), home))
	if !bytes.Equal(in.Get(at), was) {
		t.Error("it is undone while the home is offered")
	}
	a.has(7, nil)
	must(t, a.Stays(t.Context(), home))
	if got := a.signed(); len(got) != 0 {
		t.Errorf("it stays, and is signed over by %+v", got)
	}
	for name, now := range map[string]func(){"it is offered to": func() { a.has(7, offers(c)) }, "it is had by": func() { c.has(8, nil) }} {
		a.has(7, offers(b))
		must(t, a.Passes(t.Context(), home, b.self(), 7))
		now()
		must(t, a.Passes(t.Context(), home, c.self(), 7))
		if got := a.signed(); !slices.Equal(got, []identity.Handover{a.over(c, 7)}) {
			t.Errorf("%s the third, and is signed over by %+v", name, got)
		}
		a.has(7, nil)
		must(t, a.Stays(t.Context(), home))
	}
}

// Whom a node tells that a home of its own is missing there: the one that it came from, and those
// that signed it over, and the one that says where it keeps something. No page is nobody.
func TestWhoHadAHomeBefore(t *testing.T) {
	t.Parallel()
	in, all := nodes(t, 3)
	a, b, c := all[0], all[1], all[2]
	had := func(what string, by *side, want ...string) {
		t.Helper()
		slices.Sort(want)
		if got, err := by.Had(t.Context(), home); err != nil || !slices.Equal(got, want) {
			t.Errorf("%s: %v, %v, and not %v", what, got, err, want)
		}
	}
	had("without a page", b)
	a.has(4, nil)
	must(t, a.Adds(t.Context(), home, one))
	had("of the first, which says where it keeps something", b, a.self())
	had("by the first itself", a)
	// Taken over, and the first has signed nothing yet.
	b.has(5, nil)
	must(t, b.Takes(t.Context(), home, a.self(), 4, false))
	had("once it was taken over", b, a.self())
	must(t, a.Passes(t.Context(), home, b.self(), 4))
	b.goes(c, 5)
	c.has(6, nil)
	must(t, c.Takes(t.Context(), home, b.self(), 5, true))
	had("by the third", c, a.self(), b.self())
	in.Put(at, []byte("what is no page"))
	had("of what is no page", c)
}
