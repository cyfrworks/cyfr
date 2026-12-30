// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"bytes"
	"errors"
	"io/fs"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/place"
	"github.com/cyfrworks/cyfr/enterprise/internal/places"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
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
	if err := b.rows.Heed(mine, a.key.Public(), false, nil); err != nil {
		t.Fatal(err)
	}
	was := a.is(host)
	arrives(t, bucket, a, b, home, begins(t, a, b, home, false), was)
	mine.Live = false // It is the home's own node by now.
	want := []store.Credential{mine, {Home: home, Node: k.key.ID(), By: b.key.ID(), Epoch: 1}}
	if got := b.credentials(home); len(got) != 2 || got[0] != want[0] && got[1] != want[0] || got[0] != want[1] && got[1] != want[1] {
		t.Errorf("it holds %+v, and not %+v", got, want)
	}
	was = b.is(host)
	arrives(t, bucket, b, c, home, begins(t, b, c, home, false), was)
	last := store.Credential{Home: home, Node: k.key.ID(), By: c.key.ID(), Epoch: 1}
	if got := c.credentials(home); len(got) != 1 || got[0] != last {
		t.Errorf("the last holds %+v", got)
	}
	// The one between knew the home by the first's word before it came, and knows it by the
	// last one's since it went.
	left := store.Credential{Home: home, Node: b.key.ID(), By: c.key.ID(), Epoch: 4, Opening: b.lastOf(home)}
	if got := b.credentials(home); !slices.Contains(got, left) {
		t.Errorf("the one before holds %+v, and not %+v", got, left)
	}
	if got, err := c.book.Handovers(t.Context(), home); err != nil || len(got) != 2 {
		t.Errorf("%d nodes signed it over, %v", len(got), err)
	}
}

// lastOf is the last opening of the home on the node, by the transfer that it went by.
func (s *side) lastOf(home string) (last int64) {
	s.Helper()
	all, err := s.rows.Transfers()
	if err != nil {
		s.Fatal(err)
	}
	for _, one := range all {
		if one.Home == home && one.From == s.key.ID() {
			last = one.Predecessor
		}
	}
	return last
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
	b.knows = func(rows places.Rows) places.Rows { return forgetful{rows, fails} }
	b.again()
	was := a.is(host)
	id := begins(t, a, b, home, false)
	eventually(t, "it says why", func() bool { return strings.Contains(b.why(id), "the disk says no") }, a, b)
	if row := b.transfer(id); row.State != store.TransferPreparing {
		t.Errorf("it is %s", row.State)
	}
	close(fails)
	arrives(t, bucket, a, b, home, id, was)
	if got := b.credentials(home); len(got) != 1 || got[0].Node != k || got[0].By != b.key.ID() {
		t.Errorf("it holds %+v", got)
	}
}

// forgetful writes nowhere down that a home keeps something, before it is told to.
type forgetful struct {
	places.Rows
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
	if err := errors.Join(b.rows.Heed(store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 1, Live: true}, a.key.Public(), false, nil), b.host.Locus.(*locusdir.Locus).Give(home, secret)); err != nil {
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
	b.placed("once it does not come", home, true)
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
		return a.rows.Heed(store.Credential{Home: home, Node: a.key.ID(), By: b.key.ID(), Epoch: epoch, Live: true}, b.key.Public(), false, nil)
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
				if err := b.rows.Heed(store.Credential{Home: home, Node: b.key.ID(), By: c.key.ID(), Epoch: 1}, c.key.Public(), false, nil); err != nil {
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

// What a home keeps on a node that it comes to may be there by the word of one that had it
// long before, which was not asked for since. It is the home's by what that one signed.
func TestAHomeGetsWhatItKeepsByTheWordOfOneThatHadItBefore(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := disks(t)
	c := at(t, bucket, hosttest.Root(t, ""), nil)
	trusts(t, a, c)
	trusts(t, b, c)
	was := a.is(host)
	arrives(t, bucket, a, c, home, begins(t, a, c, home, true), was)
	was = c.is(host)
	// The first had it known there still, which ends as it comes from the other.
	free := holds(bucket, puts(importKey))
	id := begins(t, c, b, home, false)
	eventually(t, "it is made there", func() bool { return b.transfer(id).KID != "" }, b)
	b.placed("as it comes from another", home, false)
	free()
	arrives(t, bucket, c, b, home, id, was)
	b.has("once it has come", home, true)
	if b.is(host).Locus == "" {
		t.Error("it has come, and has no Locus where its people's disks are")
	}
}

// pages is what holds refuses where it is to stand where a home keeps something.
func pages(method, key string, _ []byte) bool {
	return method == http.MethodPut && strings.HasPrefix(key, "places/")
}

// The node that a home leaves may end between the offer in its claim and what it signs. The
// other has the home only once that is there, also where the first was started again: whoever
// keeps something of the home is never without one whose word counts.
func TestAHomeIsSignedOverBeforeItIsHadElsewhere(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, pages)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferHandedOff)
	for range 2 {
		eventually(t, "it says why", func() bool { return strings.Contains(a.why(id), "not signed over") }, a)
		if claim := claimOf(t, bucket, home); claim.OfferedTo != b.key.ID() || b.transfer(id).State != store.TransferPreparing {
			t.Errorf("its claim is %+v, and the transfer is %s there", claim, b.transfer(id).State)
		}
		a.again()
	}
	free()
	arrives(t, bucket, a, b, home, id, was)
	if got, err := b.book.Handovers(t.Context(), home); err != nil || len(got) != 1 {
		t.Errorf("%d nodes signed it over, %v", len(got), err)
	}
}

// Whoever has the storage's key put back what stood there before the home was handed over, once
// the node that hands it over has said so: the home does not come by that, since it may keep
// something that is not in it.
func TestAHomeDoesNotComeByAnOlderWordOfWhereItKeepsSomething(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	k := strings.Repeat("a", 32)
	page := "group/places/" + home
	if err := a.book.Adds(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	old := bytes.Clone(bucket.Get(page))
	if err := a.rows.Inherit(home, a.key.ID(), []string{k}); err != nil {
		t.Fatal(err)
	}
	was := a.is(host)
	free := holds(bucket, func(method, key string, _ []byte) bool {
		return method == http.MethodGet && strings.HasSuffix(key, "/"+handedOff) && bucket.Get("group/"+key) != nil
	})
	id := begins(t, a, b, home, false)
	eventually(t, "it is handed over", func() bool { return bucket.Get("group/transfers/"+id+"/"+handedOff) != nil }, a)
	now := bytes.Clone(bucket.Get(page))
	if bytes.Equal(now, old) {
		t.Fatal("nothing is signed as it is")
	}
	bucket.Put(page, old)
	free()
	eventually(t, "it says why", func() bool { return strings.Contains(b.why(id), replica.ErrPutBack.Error()) }, a, b)
	if row := b.transfer(id); row.State != store.TransferPreparing || len(b.credentials(home)) != 0 {
		t.Errorf("it is %s, and holds %+v", row.State, b.credentials(home))
	}
	bucket.Put(page, now)
	arrives(t, bucket, a, b, home, id, was)
	if got := b.credentials(home); len(got) != 1 || got[0].Node != k {
		t.Errorf("it holds %+v", got)
	}
}

// The node that a home leaves is started again as the other has all of it and has yet to claim
// it, as where the home does not open there at once. It signs the home over once more, and the
// home is placed on new nodes and removed as any other.
func TestAHomeThatCameIsPlacedWhateverWasStartedAgain(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	one, two := strings.Repeat("1", 32), strings.Repeat("2", 32)
	if err := a.rows.Inherit(home, a.key.ID(), []string{one}); err != nil {
		t.Fatal(err)
	}
	was := a.is(host)
	var says atomic.Int64
	free := holds(bucket, func(method, key string, text []byte) bool {
		if puts(handedOff)(method, key, text) {
			says.Add(1) // Which comes after the home is signed over.
		}
		return method == http.MethodPut && strings.HasSuffix(key, "/claim") && bytes.Contains(text, []byte(`"owner":"`+b.key.ID()))
	})
	id := begins(t, a, b, home, false)
	b.comes(id, store.TransferHandedOff)
	taken := bytes.Clone(bucket.Get("group/places/" + home))
	a.stops()
	before := says.Load()
	a.starts()
	eventually(t, "it is signed over again", func() bool { return says.Load() > before }, a)
	if !bytes.Equal(bucket.Get("group/places/"+home), taken) {
		t.Error("the first wrote what the other had taken")
	}
	free()
	arrives(t, bucket, a, b, home, id, was)
	if err := errors.Join(b.book.Adds(t.Context(), home, two), b.book.Drops(t.Context(), home, one)); err != nil {
		t.Errorf("where it keeps something is not to be changed: %v", err)
	}
}

// A home comes back to where it was, and whoever has the storage's key puts back what that node
// wrote there itself in the home's first stay. That is no more taken for the last word than
// anybody else's is, and what the node wrote for this move is, also where it ended before it
// had written down here that it did.
func TestAHomeThatComesBackKnowsWhereItKeptSomethingMeanwhile(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	k := strings.Repeat("a", 32)
	page := "group/places/" + home
	if err := a.book.Adds(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	old := bytes.Clone(bucket.Get(page))
	was := a.is(host)
	arrives(t, bucket, a, b, home, begins(t, a, b, home, false), was)
	if err := b.rows.Inherit(home, b.key.ID(), []string{k}); err != nil {
		t.Fatal(err)
	}
	was = b.is(host)
	var writes atomic.Bool
	a.wraps = func(rows Rows) Rows {
		return between{Rows: rows, begins: func() {}, moves: func(row store.Transfer) error {
			if row.State == store.TransferHandedOff && !writes.Load() {
				return errors.New("the disk says no")
			}
			return nil
		}}
	}
	a.again()
	free := holds(bucket, func(method, key string, _ []byte) bool {
		return method == http.MethodGet && strings.HasSuffix(key, "/"+handedOff) && bucket.Get("group/"+key) != nil
	})
	id := begins(t, b, a, home, false)
	eventually(t, "it is handed over", func() bool { return bucket.Get("group/transfers/"+id+"/"+handedOff) != nil }, b)
	now := bytes.Clone(bucket.Get(page))
	bucket.Put(page, old)
	free()
	eventually(t, "it says why", func() bool { return strings.Contains(a.why(id), replica.ErrPutBack.Error()) }, a, b)
	if row := a.transfer(id); row.State != store.TransferPreparing || len(a.credentials(home)) != 0 || !bytes.Equal(bucket.Get(page), old) {
		t.Errorf("it is %s, and holds %+v", row.State, a.credentials(home))
	}
	bucket.Put(page, now)
	eventually(t, "it is not written down", func() bool { return strings.Contains(a.why(id), "the disk says no") }, a, b)
	taken := bytes.Clone(bucket.Get(page))
	if bytes.Equal(taken, now) || a.transfer(id).State != store.TransferPreparing {
		t.Errorf("it is %s, before it is this node's word", a.transfer(id).State)
	}
	a.again()
	eventually(t, "it is not written down again", func() bool { return strings.Contains(a.why(id), "the disk says no") }, a, b)
	if !bytes.Equal(bucket.Get(page), taken) {
		t.Error("it is written twice")
	}
	writes.Store(true)
	arrives(t, bucket, b, a, home, id, was)
	if got := a.credentials(home); len(got) != 1 || got[0].Node != k || got[0].By != a.key.ID() {
		t.Errorf("it holds %+v", got)
	}
}

// The last of a home goes from the node that it left after it went on, twice: whose it is
// there is then that of the node that has it, by what the one between signed.
func TestAHomeThatWentOnIsPlacedWhereItWasLong(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := disks(t)
	c, d := at(t, bucket, hosttest.Root(t, ""), nil), at(t, bucket, hosttest.Root(t, ""), nil)
	for _, one := range [][2]*side{{b, c}, {b, d}, {c, d}} {
		trusts(t, one[0], one[1])
	}
	was := a.is(host)
	arrives(t, bucket, a, b, home, begins(t, a, b, home, true), was)
	free := make(chan struct{})
	b.change = func(config *homes.Config, _ *homes.Host) { config.Rows = stuck{config.Rows, free} }
	b.again()
	id := begins(t, b, c, home, true)
	c.comes(id, store.TransferDone)
	eventually(t, "all is gone but its row", func() bool { return strings.Contains(b.why(id), "the disk says no") }, b)
	next := begins(t, c, d, home, false)
	c.comes(next, store.TransferDone)
	d.comes(next, store.TransferDone)
	shown, err := d.book.Handovers(t.Context(), home)
	if err != nil {
		t.Fatal(err)
	}
	places := func(shown [][]byte) error {
		return b.rows.Heed(store.Credential{Home: home, Node: b.key.ID(), By: d.key.ID(), Epoch: 99, Live: true}, d.key.Public(), false, shown)
	}
	if err := places(shown); !errors.Is(err, store.ErrOwn) {
		t.Errorf("before the last of it is gone: %v", err)
	}
	close(free)
	b.comes(id, store.TransferDone)
	b.gone(home)
	if err := places(nil); !errors.As(err, new(*store.Elses)) {
		t.Errorf("with nothing shown: %v", err)
	}
	if err := places(shown); err != nil {
		t.Errorf("the node that has it: %v, where it is %+v", err, b.credentials(home))
	}
}

// A home was to go to a node, and did not. It went to another, which has it be placed at the
// first, where nothing of it ever was.
func TestAHomeIsPlacedWhereItOnceWasToGo(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	c := at(t, bucket, hosttest.Root(t, ""), nil)
	trusts(t, a, c)
	trusts(t, b, c)
	was := a.is(host)
	free := holds(bucket, puts(importKey))
	id := begins(t, a, b, home, false)
	b.comes(id, store.TransferPreparing)
	if err := a.Abandon(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	free()
	b.comes(id, store.TransferAbandoned)
	b.gone(home)
	if got := b.credentials(home); len(got) != 0 {
		t.Errorf("it holds %+v", got)
	}
	arrives(t, bucket, a, c, home, begins(t, a, c, home, false), was)
	if err := b.rows.Heed(store.Credential{Home: home, Node: b.key.ID(), By: c.key.ID(), Epoch: 1, Live: true}, c.key.Public(), false, nil); err != nil {
		t.Errorf("the node that has the home gets no place for it: %v", err)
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
	if keys := bucket.Keys(); len(keys) != 0 {
		t.Errorf("there is still %q", keys)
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
