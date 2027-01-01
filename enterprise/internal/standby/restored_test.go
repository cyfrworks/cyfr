// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// These are of a node all of which is put back from a backup, its files and hostd.db, by the
// steps that README has. Each names the line of the table in enterprise.md §4.7 that it is of.

// backup is all of the node as it is at this moment. What it gives has the node be so again, its
// operator declare what is held, and it start again.
func (s *side) backup() (back func()) {
	s.Helper()
	s.stops()
	kept := s.TempDir()
	as := func(from, to string) {
		s.Helper()
		each := func(folder string, does func(path string) error) {
			s.Helper()
			all, err := os.ReadDir(folder)
			if err != nil {
				s.Fatal(err)
			}
			for _, one := range all {
				if one.Name() == "hostd.run" || one.Name() == "node.key" || one.Name() == "fakehome" {
					continue // No backup has the first two, and the last is the test's.
				}
				if err := does(filepath.Join(folder, one.Name())); err != nil {
					s.Fatal(err)
				}
			}
		}
		each(to, os.RemoveAll)
		each(from, func(path string) error { return exec.Command("cp", "-a", path, to).Run() })
	}
	as(s.root, kept)
	s.starts()
	return func() {
		s.Helper()
		s.stops()
		as(kept, s.root)
		s.rests = true
		s.starts()
		if _, err := s.Unbar(s.Context()); err != nil && !errors.Is(err, homes.ErrNoneHeld) {
			s.Error(err)
		}
		if _, err := s.rows.Trusts(); err != nil {
			s.Error(err)
		}
		s.again()
	}
}

// claims has something be done before a home is claimed.
type claims struct {
	Homes
	before func()
}

func (c claims) Claim(ctx context.Context, id, version string) error {
	c.before()
	return c.Homes.Claim(ctx, id, version)
}

// over waits until the standby of the home is over on the node, and so.
func (s *side) over(home string, state store.StandbyState, says string) {
	s.Helper()
	eventually(s.T, "it is "+string(state), func() bool { return s.stand(home).State == state }, s)
	if why := s.listed(home).Why; !strings.Contains(why, says) {
		s.Errorf("it is over since %q", why)
	}
}

// says waits until the node says why it does not go on.
func (s *side) says(home string, these ...string) {
	s.Helper()
	eventually(s.T, "it says why", func() bool {
		why := s.listed(home).Why
		for _, one := range these {
			if !strings.Contains(why, one) {
				return false
			}
		}
		return true
	}, s)
}

// Nobody has the home but this node. The other one stands by for it still, by the claim, and has
// all that it needs for that.
func TestLine1AStandbyGoesOn(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	keeps(t, a, b, home)
	back := a.backup()
	a.is()
	keeps(t, a, b, home)
	back()
	is := a.is()
	hearsOf(t, a, b, home, is.Generation)
	keeps(t, a, b, home)
	if row := a.stand(home); row.State != store.StandbyNamed || row.Restored != 0 {
		t.Errorf("it is %+v", row)
	}
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Errorf("it is not taken over: %v", err)
	}
}

// Its operator had no node stand by any more. It is not named again by what is from before.
func TestLine1AStandbyThatWasClearedIsOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	keeps(t, a, b, home)
	back := a.backup()
	if err := a.clear(home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is gone there", func() bool { return b.state(home) == "" }, b)
	back()
	a.over(home, store.StandbyCleared, "does not name the node any more")
	if claim := claimOf(t, bucket, home); claim.Standby != "" {
		t.Errorf("its claim is %+v", claim)
	}
	a.is()
	eventually(t, "nothing that they said is left", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	b.gone(home)
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Error(err)
	}
	keeps(t, a, b, home)
}

// The home was handed to a third node since, which no node stood by for any more. It is that
// one's by what this node signed, and nothing is signed for the one that stood by.
func TestLine2AHomeThatWasStoodByForWentToAnother(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	c := at(t, bucket)
	trusts(t, a, c)
	a.mute = true // What becomes of what is here is another test's.
	a.again()
	keeps(t, a, b, home)
	back := a.backup()
	if err := a.clear(home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is gone there", func() bool { return b.state(home) == "" }, b)
	group, last := a.host.Group.(*replica.Group), claimOf(t, bucket, home).Generation
	if err := errors.Join(group.Offer(t.Context(), home, c.key.ID(), last, nil), a.book.Passes(t.Context(), home, c.key.ID(), last)); err != nil {
		t.Fatal(err)
	}
	changes(t, bucket, home, func(claim *replica.Claim) {
		claim.Owner, claim.OfferedTo, claim.Generation = c.key.ID(), "", last+4
	})
	signed, err := a.book.Signed(t.Context(), home)
	if err != nil {
		t.Fatal(err)
	}
	back()
	a.over(home, store.StandbyTaken, "handed the home over to the node "+c.key.ID())
	if is, err := a.book.Signed(t.Context(), home); err != nil || is != signed || is.To != c.key.ID() {
		t.Errorf("it is signed over as %+v, and was as %+v, %v", is, signed, err)
	}
	if known, is, err := a.rows.Known(home, a.key.ID()); err != nil || !is || known.By != c.key.ID() {
		t.Errorf("what is kept here is by %+v, %v", known, err)
	}
	if err := a.Node.Remove(t.Context(), home); err != nil {
		t.Error(err)
	}
	a.gone(home)
}

// The other node took the home over since. It is over by the claim, and nothing opens here,
// but nothing is signed by the claim alone, or deleted.
func TestLine4AHomeThatWasTakenOverSinceIsNotSignedOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	keeps(t, a, b, home)
	back := a.backup()
	keeps(t, a, b, home)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	was := b.is()
	back()
	a.over(home, store.StandbyTaken, "names the node "+b.key.ID())
	if is, err := a.book.Signed(t.Context(), home); err != nil || is.To != "" {
		t.Errorf("it is signed over as %+v, %v", is, err)
	}
	if err := a.Node.Open(t.Context(), home); err == nil {
		t.Error("it opens where it was")
	}
	a.answered(home) // It is barred before that one is asked, too, and does not go while it is.
	if err := a.Node.Remove(t.Context(), home); err != nil {
		t.Error(err)
	}
	a.gone(home)
	if is := b.is(); is.Activation != was.Activation {
		t.Errorf("it is %+v, and was %+v", is, was)
	}
}

// What the claim says is matched by nothing that this node signed: it says so, and its operator
// ends the standby.
func TestLines5To7AStandbyOfAHomeThatNothingSaysWhoseItIs(t *testing.T) {
	t.Parallel()
	for name, change := range map[string]func(c *replica.Claim, a, b *side){
		"5, offered, and not signed": func(c *replica.Claim, _, b *side) { c.OfferedTo = b.key.ID() },
		"6, removed":                 func(c *replica.Claim, _, _ *side) { c.Retired = true },
		"7, by an opening from before": func(c *replica.Claim, a, _ *side) {
			if _, err := a.witness.Keep(c.Home, store.Mark{Generation: c.Generation + 5}); err != nil {
				a.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			keeps(t, a, b, home)
			claim := claimOf(t, bucket, home)
			if strings.HasPrefix(name, "7") {
				change(&claim, a, b)
			}
			back := a.backup()
			if !strings.HasPrefix(name, "7") {
				changes(t, bucket, home, func(c *replica.Claim) { change(c, a, b) })
			}
			back()
			a.says(home, "not to be told", "standby clear "+home)
			a.again()
			a.says(home, "not to be told", "standby clear "+home)
			if err := a.clear(home); err != nil {
				t.Error(err)
			}
			a.over(home, store.StandbyCleared, "operator's word")
			eventually(t, "the other hears of it", func() bool { return b.state(home) == "" }, a, b)
		})
	}
}

// The node that stands by is put back, and goes on with that by the claim: what it has of the
// home is what there is now, before it takes the home over.
func TestLine10TheNodeThatStandsByGoesOn(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	keeps(t, a, b, home)
	back := b.backup()
	is := a.is()
	hearsOf(t, a, b, home, is.Generation)
	keeps(t, a, b, home)
	back()
	hearsOf(t, a, b, home, is.Generation)
	keeps(t, a, b, home)
	if row := b.stand(home); row.State != store.StandbyStanding || row.Restored == store.Before {
		t.Errorf("it is %+v", row)
	}
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Errorf("it is not taken over: %v", err)
	}
}

// This node had taken the home over since. Its claim says so, and nothing that is here: its
// operator does. The home opens here again by that, or is not stood by for any more.
func TestLine11AHomeThatThisNodeTookOverSince(t *testing.T) {
	// It is this node's on the disk before it opens, as any that is taken over: nobody else's word
	// of it counts here from then on.
	t.Parallel()
	for name, opens := range map[string]bool{"it is taken over again": true, "it is cleared": false} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			keeps(t, a, b, home)
			back := b.backup()
			a.stops()
			b.stands(bucket, home, replica.SilentFor)
			if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			was := b.is()
			back()
			b.says(home, "names this node", "standby takeover "+home, "standby clear "+home)
			if _, err := b.asks(); err == nil || b.state(home) != store.Standby {
				t.Errorf("it opens by the claim alone: %v", err)
			}
			if opens {
				var as store.StandbyState
				b.wraps = func(is Homes) Homes { return claims{is, func() { as = b.stand(home).State }} }
				b.again()
				b.says(home, "standby takeover "+home)
				if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
					t.Fatal(err)
				}
				if as != store.StandbyTaking {
					t.Errorf("it is claimed while it is %s", as)
				}
				b.over(home, store.StandbyTaken, "took the home over")
				if is := b.is(); is.Home != home || is.Generation <= was.Generation || is.Teller.Keyring != was.Teller.Keyring {
					t.Errorf("it answers %+v, and was %+v", is, was)
				}
				b.again()
				b.is()
				return
			}
			if err := b.clear(home); err != nil {
				t.Fatal(err)
			}
			b.over(home, store.StandbyTaken, "operator's word")
			if is := b.state(home); is != store.Barred {
				t.Errorf("it is %s", is)
			}
			if err := b.Node.Remove(t.Context(), home); err != nil {
				t.Error(err)
			}
			b.gone(home)
		})
	}
}

// The same of a backup from when this node had claimed the home, and it had not answered here yet:
// the file of its own that it had by then is behind, and is not what it opens with.
func TestLine11AHomeThatWasCutOffAsItWasTakenOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	keeps(t, a, b, home)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	own := filepath.Join(b.root, "homes", home, "home")
	plants(t, filepath.Join(own, "fault"), "end-opened")
	if err := b.Standbys.TakeOver(t.Context(), home); err == nil {
		t.Fatal("it says that it is open")
	}
	if _, err := os.Stat(filepath.Join(own, "home.db")); err != nil || b.state(home) != store.Standby {
		t.Fatalf("it is %s, with a file of its own: %v", b.state(home), err)
	}
	b.stops()
	if err := os.Remove(filepath.Join(own, "fault")); err != nil {
		t.Fatal(err)
	}
	back := b.backup()
	b.over(home, store.StandbyTaken, "took the home over")
	b.is()
	b.again()
	is := b.is()
	back()
	b.says(home, "names this node", "standby takeover "+home)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if now := b.is(); now.Teller.Keyring != is.Teller.Keyring || now.Generation <= is.Generation {
		t.Errorf("it answers %+v, and did %+v", now, is)
	}
}

// This node stands by for the home no more, by its claim. What it has of it may be the last that
// opens the home all the same, so it stays until this node's operator takes it away.
func TestLine12ANodeThatStandsByNoMoreKeepsWhatItHas(t *testing.T) {
	t.Parallel()
	for _, what := range []string{"cleared", "gone elsewhere"} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			keeps(t, a, b, home)
			back, had := b.backup(), b.keyring(home)
			if err := a.clear(home); err != nil {
				t.Fatal(err)
			}
			eventually(t, "it is gone there", func() bool { return b.state(home) == "" && len(lettersIn(bucket)) == 0 }, a, b)
			if what != "cleared" {
				changes(t, bucket, home, func(c *replica.Claim) { c.Owner, c.Generation = strings.Repeat("0", 32), c.Generation+3 })
			}
			back()
			b.says(home, "stands by for the home no more", "standby clear "+home)
			b.again()
			b.says(home, "standby clear "+home)
			if is := b.keyring(home); is == "" || is != had || b.state(home) != store.Standby {
				t.Errorf("it is %s, and what opens it is %q, and was %q", b.state(home), is, had)
			}
			b.looked()
			if err := b.clear(home); err != nil {
				t.Fatal(err)
			}
			if what == "cleared" {
				b.gone(home)
				a.is()
			} else if is := b.keyring(home); is != had || b.state(home) != store.Barred {
				// Nobody says that it has the home.
				t.Errorf("it is %s, and what opens it is %q, and was %q", b.state(home), is, had)
			}
			eventually(t, "nothing that they said is left", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
		})
	}
}

// between has a node that looks at what is said wait as it reads its rows, once.
type between struct {
	Rows
	waits           atomic.Bool
	arrived, passes chan struct{}
	read            atomic.Int64
}

func (r *between) Standbys() ([]store.Stand, error) {
	if r.waits.CompareAndSwap(true, false) {
		close(r.arrived)
		<-r.passes
	}
	defer r.read.Add(1)
	return r.Rows.Standbys()
}

// A standby ends while the home's own node looks at what the two have said. What was there before is no
// word of what is over since: that node says nothing again of which all was taken away.
func TestAStandbyThatEndsWhileItIsLookedAtIsNotSpokenOfAgain(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	rows := &between{arrived: make(chan struct{}), passes: make(chan struct{})}
	passes := sync.OnceFunc(func() { close(rows.passes) })
	t.Cleanup(passes)
	a.change = func(_ *homes.Config, stands *Config) { rows.Rows, stands.Rows = stands.Rows, rows }
	a.again()
	keeps(t, a, b, home)
	rows.waits.Store(true)
	<-rows.arrived
	if err := a.clear(home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "nothing that they said is left", func() bool { return len(lettersIn(bucket)) == 0 }, b)
	b.stops() // It would take away what is said again.
	read := rows.read.Load()
	passes()
	eventually(t, "that node has looked, and looked again", func() bool { return rows.read.Load() >= read+3 })
	if left := lettersIn(bucket); len(left) > 0 {
		t.Errorf("there is %v", left)
	}
}

// A list is of no one moment: it may have some of what the other node was taking away, and lack that the
// standby is over, which goes last. Nothing is said again by that. Where something is there still and that
// is not, nobody has said it.
func TestHalfOfWhatWasTakenAwayIsNoWordThatAStandbyGoesOn(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	row := a.stand(home)
	key := saidAt + row.ID + "/"
	asks := bytes.Clone(bucket.Get(key + importKey))
	if err := a.clear(home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "nothing that they said is left", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	b.stops() // It would take away what is said again.
	row = a.stand(home)
	for _, half := range [][]string{{appoint}, {appoint, bundle, current}, {importKey, witness}} {
		if err := a.clears(row, half); err != nil {
			t.Error(err)
		}
		if left := lettersIn(bucket); len(left) > 0 {
			t.Errorf("by %v there is %v", half, left)
		}
	}
	bucket.Put(key+importKey, asks)
	eventually(t, "the node that asks still is told", func() bool { return bucket.Get(key+dismiss) != nil }, a)
}

// The node that stood by looks at what is said while it takes that away itself. Its list comes in pages:
// the first has what asked it to stand by, and by the next nothing is there, nor that the standby is over.
// Nobody asks it then, and it says to nobody that it does not stand by.
func TestAStandbyThatIsTakenAwayWhileItIsListedIsNotRefused(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	keeps(t, a, b, home)
	var mu sync.Mutex
	letters := map[string][]byte{}
	for _, key := range lettersIn(bucket) {
		letters[key] = bucket.Get(key)
	}
	bucket.Sees(func(key string, text []byte) {
		mu.Lock()
		defer mu.Unlock()
		if strings.HasPrefix(key, saidAt) {
			letters[key] = text
		}
	})
	id := a.stand(home).ID
	if err := a.clear(home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "nothing that they said is left", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	a.stops() // It would take away what is said again.
	bucket.Sees(nil)

	// All of it is there again as that node begins to list it, and is gone as it lists the rest.
	waits, there := make(chan struct{}), make(chan struct{})
	isThere, begins := sync.OnceFunc(func() { close(there) }), sync.OnceFunc(func() { close(waits) })
	t.Cleanup(isThere)
	var pages, torn atomic.Int64
	bucket.Breaks(func(r *http.Request) int {
		query := r.URL.Query()
		if r.Method != http.MethodGet || !strings.HasPrefix(query.Get("prefix"), saidAt) {
			return 0
		}
		if query.Get("start-after") == "" {
			begins()
			<-there
			pages.Add(1)
		} else if torn.CompareAndSwap(0, 1) {
			if err := b.box.Kept.Delete(t.Context(), id, kinds...); err != nil {
				t.Error(err)
			}
		}
		return 0
	})
	<-waits
	for key, text := range letters {
		bucket.Put(key, text)
	}
	for _, kind := range []string{appoint, dismiss} {
		if bucket.Get(saidAt+id+"/"+kind) == nil {
			t.Fatalf("there is no %s in %v", kind, lettersIn(bucket))
		}
	}
	isThere()
	eventually(t, "that node has listed it, and looked again", func() bool { return torn.Load() > 0 && pages.Load() >= 3 }, b)
	if left := lettersIn(bucket); len(left) > 0 {
		t.Errorf("there is %v", left)
	}
}

// barred is a node on which every home is barred.
type barred struct{ Homes }

func (barred) As(string) store.State { return store.Barred }

// A home is barred at the node that stood by for it, which says so to the one that had it stand by no more,
// for as long as that waits for it. Once nothing is there of that, it says nothing.
func TestABarredCopyIsToldOfWhileItIsAskedFor(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	// Each does here what a test has it do alone.
	a.Standbys.Stop()
	b.Standbys.Stop()
	waits := still(a.Standbys.Config)
	defer waits.Stop()
	config := b.Standbys.Config
	config.Homes = barred{config.Homes}
	stood := still(config)
	defer stood.Stop()
	id := strings.Repeat("a", 32)
	row := store.Stand{ID: id, Home: home, Host: host, Primary: a.key.ID(), Node: b.key.ID(), State: store.StandbyCleared}
	// What is not said where nobody waits is said once somebody does.
	for _, is := range []bool{false, true} {
		if is {
			if err := waits.says(t.Context(), of(row), dismiss, said{}); err != nil {
				t.Fatal(err)
			}
		}
		if err := stood.clears(row, []string{dismiss}); err != nil {
			t.Fatal(err)
		}
		if said := bucket.Get(saidAt+id+"/"+refused) != nil; said != is {
			t.Errorf("waited for: %t, and there is %v", is, lettersIn(bucket))
		}
	}
}

// busy is a node of which it is not known at the moment whether what opens a home is there.
type busy struct{ Homes }

func (busy) Keys(context.Context, string) error { return homes.ErrAwake }

// The operator is told that the other node has its copy still where that is so, and not by a list from before
// that one took it away.
func TestACopyThatIsGoneIsNotSaidToBeThere(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	if err := a.clear(home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "nothing that they said is left", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	row := a.stand(home)
	// Each does here what a test has it do alone.
	a.Standbys.Stop()
	b.Standbys.Stop()
	config := a.Standbys.Config
	config.Homes = busy{config.Homes}
	says := func(e *Standbys) string {
		all, err := e.List()
		if err != nil || len(all) != 1 {
			t.Fatalf("there is %+v, %v", all, err)
		}
		return all[0].Why
	}
	for _, listed := range []string{appoint, dismiss} {
		looks := still(config)
		defer looks.Stop()
		if err := looks.clears(row, []string{listed}); err != nil || says(looks) != "" {
			t.Errorf("by %s, which is gone: %v, and it says %q", listed, err, says(looks))
		}
		if err := looks.says(t.Context(), of(row), listed, said{}); err != nil {
			t.Fatal(err)
		}
		err := looks.clears(row, []string{listed})
		if want := listed == appoint; errors.Is(err, homes.ErrAwake) != want || !strings.Contains(says(looks), map[bool]string{true: "has its copy still", false: "has not deleted its copy yet"}[want]) {
			t.Errorf("by %s, which is there: %v, and it says %q", listed, err, says(looks))
		}
		// Whoever had it cleared waits no longer, and it goes as they are to be told how far it is.
		looks.Answers = -1
		takesAway := sync.OnceFunc(func() {
			if err := looks.box.Kept.Delete(t.Context(), row.ID, kinds...); err != nil {
				t.Error(err)
			}
		})
		bucket.Breaks(func(r *http.Request) int {
			if r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/"+dismiss) {
				takesAway()
			}
			return 0
		})
		if told := looks.gone(t.Context(), row); told != "" || len(lettersIn(bucket)) > 0 {
			t.Errorf("by %s, which goes: it is told %q, and there is %v", listed, told, lettersIn(bucket))
		}
		bucket.Breaks(nil)
	}
}

// The node that has the home is lost, and the one that stands by for it was put back, or was not.
// Somebody who has the bucket's key alone writes a claim that names a node nobody knows: what the
// one that stands by has of the home is the last there is, and stays.
func TestAClaimAloneDeletesNoStandbysCopy(t *testing.T) {
	t.Parallel()
	for name, restored := range map[string]bool{"it was not put back": false, "it was put back": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			keeps(t, a, b, home)
			back, had := b.backup(), b.keyring(home)
			a.stops()
			changes(t, bucket, home, func(c *replica.Claim) {
				c.Owner, c.Standby = strings.Repeat("0c", 16), ""
				c.Generation++
			})
			if restored {
				back()
				b.says(home, "standby clear "+home)
			}
			time.Sleep(20 * b.Looks)
			if is := b.keyring(home); had == "" || is != had || b.state(home) != store.Standby {
				t.Errorf("it is %s, and what opens it is %q, and was %q", b.state(home), is, had)
			}
		})
	}
}

// The backup is from when the node was leaving the home, which it has stood by for again since, or
// not. That it was to go was said then, and what the home is by now counts: where all of it is
// here it is as of any other, and nothing of it goes by the old word. Where some of it had gone
// nothing here opens the home, and nobody is told that something does.
func TestAStandbyThatWasLeftIsWhatTheHomeIsByNow(t *testing.T) {
	t.Parallel()
	const cleared, again, taken = "cleared", "stood by for again", "taken over"
	for what, breaks := range map[string]func(b *side, fails *atomic.Bool){
		"all of it is here": func(b *side, fails *atomic.Bool) {
			b.wraps = func(is Homes) Homes { return ends{Homes: is, fails: fails} }
		},
		"nothing of it is": func(b *side, fails *atomic.Bool) {
			b.wraps = func(is Homes) Homes { return ends{Homes: is, fails: fails, after: true} }
		},
		"its row is": func(b *side, fails *atomic.Bool) {
			b.change = func(config *homes.Config, _ *Config) { config.Rows = held{config.Rows, fails} }
		},
	} {
		for _, now := range []string{cleared, again, taken} {
			t.Run(what+", "+now, func(t *testing.T) {
				t.Parallel()
				whole := strings.HasPrefix(what, "all")
				bucket, a, b, home := pair(t)
				fails := new(atomic.Bool)
				fails.Store(true)
				breaks(b, fails)
				b.again()
				if err := b.clear(home); err == nil {
					t.Fatal("it is cleared")
				}
				back := b.backup()
				if is := b.stand(home).State; is != store.StandbyLeaving {
					t.Fatalf("it is %s", is)
				}
				fails.Store(false)
				clears(t, &sides{bucket, a, b, home})
				trusts(t, a, b)
				keyring := ""
				if now != cleared {
					if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
						t.Fatal(err)
					}
					keeps(t, a, b, home)
				}
				if now == taken {
					a.stops()
					b.stands(bucket, home, replica.SilentFor)
					if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
						t.Fatal(err)
					}
					keyring = b.is().Teller.Keyring
				}
				if whole && now == again {
					// With the home's own node away what is here may be the last there is. Once that
					// one is there it says that the old standby is over, and this node stands by anew.
					a.stops()
					back()
					eventually(t, "it goes on", func() bool { return b.stand(home).Restored != store.Before }, b)
					time.Sleep(20 * b.Looks)
					if is := b.stand(home).State; is != store.StandbyStanding || b.keyring(home) == "" {
						t.Errorf("it is %s, and what opens it is %q", is, b.keyring(home))
					}
					a.starts()
					keeps(t, a, b, home)
					return
				}
				back()
				b.says(home, "standby clear "+home)
				if whole && b.keyring(home) == "" {
					t.Error("what it had is gone")
				}
				if can := strings.Contains(b.listed(home).Why, "standby takeover"); can != (whole && now == taken) {
					t.Errorf("it is said that it can be taken over: %v", can)
				}
				if whole && now == taken {
					if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
						t.Fatal(err)
					}
					if is := b.is().Teller.Keyring; is != keyring {
						t.Errorf("its teller has %q, and had %q", is, keyring)
					}
					return
				}
				if err := b.Standbys.TakeOver(t.Context(), home); err == nil || !strings.Contains(err.Error(), "standby clear") {
					t.Errorf("it is taken over: %v", err)
				}
				if err := b.clear(home); err != nil {
					t.Fatal(err)
				}
				if now == again {
					keeps(t, a, b, home)
					return
				}
				b.over(home, store.StandbyCleared, "put back")
				if now == taken {
					if claim := claimOf(t, bucket, home); claim.Owner != b.key.ID() || claim.Retired {
						t.Errorf("its claim is %+v", claim)
					}
					// Nothing of it is left that `home remove` could take for a home of this node's.
					if is := b.state(home); is != "" {
						t.Errorf("it is %s here", is)
					}
					return
				}
				b.gone(home)
				a.is()
			})
		}
	}
}

// The home's own node had nobody stand by any more, and has handed the home to this one since. What
// it said first is there still as this node is put back to before that, and takes nothing away:
// what this node has of the home may be the last that opens it.
func TestLine12AnOldWordTakesNothingAwayOfAHomeThatIsHandedToThisNode(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	back := b.backup()
	b.stops()
	if err := a.clear(home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is said", func() bool {
		return slices.ContainsFunc(lettersIn(bucket), func(key string) bool { return strings.HasSuffix(key, "/"+dismiss) })
	}, a)
	a.stops()
	changes(t, bucket, home, func(claim *replica.Claim) { claim.OfferedTo = b.key.ID() })
	has := b.keyring(home)
	back()
	b.says(home, "offers the home to this node", "standby clear "+home)
	b.again()
	b.says(home, "standby clear "+home)
	if is := b.keyring(home); is == "" || is != has || b.state(home) != store.Standby {
		t.Errorf("it is %s, and what opens it is %q, and was %q", b.state(home), is, has)
	}
}

// This node had taken the home over since, and removed it, and the object storage did not take the
// removal of all of it: its claim is there still, names this node, and says that the home is
// removed. What was put back of it goes by `standby clear`, as the list says.
func TestLine12AHomeThatThisNodeTookOverAndRemovedIsCleared(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	back := b.backup()
	keeps(t, a, b, home)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	free := holds(bucket, func(method, _ string, _ []byte) bool { return method == http.MethodDelete })
	defer free()
	if err := b.Node.Remove(t.Context(), home); err == nil {
		t.Fatal("all of it is removed")
	}
	if claim := claimOf(t, bucket, home); !claim.Retired || claim.Owner != b.key.ID() {
		t.Fatalf("its claim is %+v", claim)
	}
	back()
	b.says(home, "removed by its claim", "standby clear "+home)
	a.starts() // It had the home, which was removed by an operator's word, and says so.
	if err := b.clear(home); err != nil {
		t.Fatal(err)
	}
	b.over(home, store.StandbyCleared, "put back")
	b.gone(home)
	if err := b.rows.Untrust(a.key.ID()); err != nil {
		t.Error(err)
	}
}

// The backup is from when this node had taken the home over and it was open here, and that was not
// written down yet as done. By whatever its operator types the standby comes to its end, and the
// home is here as any other that was: nothing of it is taken away.
func TestAStandbyOfAHomeThatWasOpenHereIsOver(t *testing.T) {
	t.Parallel()
	for name, does := range map[string]func(b *side, home string) error{
		"by a takeover": func(b *side, home string) error { return b.Standbys.TakeOver(b.Context(), home) },
		"by a clear":    func(b *side, home string) error { return b.clear(home) },
		"by a clear, and another has it by its claim": func(b *side, home string) error { return b.clear(home) },
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			keeps(t, a, b, home)
			a.stops()
			b.stands(bucket, home, replica.SilentFor)
			free := holds(bucket, func(_, key string, _ []byte) bool { return strings.HasPrefix(key, "places/") })
			if err := b.Standbys.TakeOver(t.Context(), home); err == nil || b.state(home) != store.Open {
				t.Fatalf("it is not as this test needs it: %v, and the home is %s", err, b.state(home))
			}
			has := b.keyring(home)
			back := b.backup()
			free()
			b.over(home, store.StandbyTaken, "took the home over")
			if strings.Contains(name, "another") {
				b.stops()
				changes(t, bucket, home, func(c *replica.Claim) { c.Owner, c.Generation = strings.Repeat("0c", 16), c.Generation+3 })
			}
			back()
			b.says(home, "standby clear "+home)
			if err := does(b, home); err != nil {
				t.Fatal(err)
			}
			b.over(home, store.StandbyTaken, "")
			if is := b.keyring(home); is == "" || is != has {
				t.Errorf("what opens it is %q, and was %q; it is %s", is, has, b.state(home))
			}
		})
	}
}

// This node had taken the home over since, and another one stands by for it by now, which has what
// the home's teller kept last. What was put back here is older: the home is not opened by it, which
// would have that one stand by no more, and the list says where it is to be had. Only the operator's
// word that nobody stands by has it be this node's.
func TestLine11AHomeThatAnotherNodeStandsByForByNow(t *testing.T) {
	t.Parallel()
	for _, name := range []string{"the other node takes it over", "the other node is lost", "the other node refuses"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			back := b.backup()
			keeps(t, a, b, home)
			a.stops()
			b.stands(bucket, home, replica.SilentFor)
			if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			first := b.is().Teller.Keyring
			a.starts()
			a.over(home, store.StandbyTaken, "")
			if err := a.Node.Remove(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			if err := b.Appoint(t.Context(), home, a.key.ID()); err != nil {
				t.Fatal(err)
			}
			hearsOf(t, b, a, home, b.is().Generation)
			keeps(t, b, a, home)
			if err := fakehome.Rotates(filepath.Join(b.root, "homes", home, "teller")); err != nil {
				t.Fatal(err)
			}
			eventually(t, "it has the last secret", func() bool { return a.keyring(home) != first && a.keyring(home) == b.keyring(home) }, a, b)
			keeps(t, b, a, home)
			if name == "the other node refuses" {
				// It was off as the home was opened last, and the one that could tell it is put back
				// before it did. What was told has it refuse for another reason than the claim.
				a.stops()
				b.Standbys.Stop()
				if err := b.Node.Close(t.Context(), home); err != nil {
					t.Fatal(err)
				}
				b.is()
			}
			b.stops()
			last, claim := a.keyring(home), string(bucket.Get(claimKey(home)))
			back()
			b.says(home, "The node "+a.key.ID()+" stands by", "standby takeover "+home+"`, typed there", "If that is refused there", "standby clear "+home)
			if err := b.Standbys.TakeOver(t.Context(), home); err == nil || !strings.Contains(err.Error(), "typed there") {
				t.Errorf("it is taken over: %v", err)
			}
			if now := string(bucket.Get(claimKey(home))); now != claim || b.state(home) != store.Standby {
				t.Errorf("its claim is %s, and was %s; the home is %s", now, claim, b.state(home))
			}
			if name == "the other node refuses" {
				a.starts()
				a.stands(bucket, home, replica.SilentFor)
				if err := a.Standbys.TakeOver(t.Context(), home); err == nil || !strings.Contains(err.Error(), "opened by") {
					t.Fatalf("it is not as this test needs it: %v", err)
				}
			}
			if name == "the other node takes it over" {
				a.stands(bucket, home, replica.SilentFor)
				if err := a.Standbys.TakeOver(t.Context(), home); err != nil {
					t.Fatal(err)
				}
				if is := a.is(); is.Teller.Keyring != last {
					t.Errorf("it answers %+v, and its teller had %q", is, last)
				}
				return
			}
			a.stops()
			if err := b.clear(home); err != nil {
				t.Fatal(err)
			}
			b.over(home, store.StandbyTaken, "operator's word")
			if _, err := b.Unbar(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			if is := b.is(); is.Teller.Keyring != first {
				t.Errorf("it answers %+v, and its teller had %q", is, first)
			}
		})
	}
}

// The backup is from when this node stood by for the home and what its teller keeps had not come yet.
// It came, and the home was taken over. A teller that is started here now would make keys of its own,
// which open nothing. So nothing here opens the home by any command, the list says so, and a clear
// leaves nothing here that could be taken for the home.
func TestLine11AHomeWhoseKeysHadNotCome(t *testing.T) {
	t.Parallel()
	for name, made := range map[string]bool{"its folders were made": true, "nothing of it was": false} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			keyless(t, made)
		})
	}
}

// A file that the home's teller keeps is not in the backup, or does not read. Whether what is here
// opens the home is not known then: it is not opened, and nothing of it goes, and the list names what
// ends the standby all the same.
func TestLine11AHomeWhoseTellerDoesNotRead(t *testing.T) {
	t.Parallel()
	_, b, home, _ := putBackSince(t)
	b.stops()
	at := filepath.Join(b.root, "homes", home, "teller")
	if err := os.Remove(filepath.Join(at, "keyring.json")); err != nil {
		t.Fatal(err)
	}
	b.starts()
	b.says(home, "is not known", "custody_unreadable", "standby clear "+home)
	if err := b.Standbys.TakeOver(t.Context(), home); err == nil || !strings.Contains(err.Error(), "standby clear "+home) || b.state(home) != store.Standby {
		t.Errorf("it is taken over: %v; the home is %s", err, b.state(home))
	}
	if err := b.clear(home); err != nil {
		t.Fatal(err)
	}
	b.over(home, store.StandbyTaken, "operator's word")
	if left, err := os.ReadDir(at); err != nil || len(left) == 0 || b.state(home) != store.Barred {
		t.Errorf("there is %v, %v; the home is %s", left, err, b.state(home))
	}
	if err := b.Node.Remove(t.Context(), home); err != nil {
		t.Errorf("it is not removed: %v", err)
	}
}

func keyless(t *testing.T, made bool) {
	t.Helper()
	bucket, a, b, home := two(t)
	keyring := a.is().Teller.Keyring
	free := holds(bucket, puts(bundle))
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it stands by, with nothing yet", func() bool { return b.stand(home).KID != "" && b.state(home) == store.Standby }, b)
	back := b.backup()
	free()
	keeps(t, a, b, home)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	b.is()
	b.stops()
	claim := string(bucket.Get(claimKey(home)))
	back()
	if !made {
		b.stops()
		if err := os.RemoveAll(filepath.Join(b.root, "homes", home)); err != nil {
			t.Fatal(err)
		}
		b.starts()
	}
	b.says(home, "before this node had what opens the home", a.key.ID(), "standby clear "+home)
	if why := b.listed(home).Why; strings.Contains(why, "takeover") {
		t.Errorf("it says %q", why)
	}
	if err := b.Standbys.TakeOver(t.Context(), home); err == nil || !strings.Contains(err.Error(), "what opens the home") {
		t.Errorf("it is taken over: %v", err)
	}
	if err := b.clear(home); err != nil {
		t.Fatal(err)
	}
	b.over(home, store.StandbyCleared, "Nothing was here that opens the home")
	if is := b.state(home); is != "" {
		t.Errorf("it is %s", is)
	}
	if now := string(bucket.Get(claimKey(home))); now != claim {
		t.Errorf("its claim is %s, and was %s", now, claim)
	}
	if is := a.keyring(home); is != keyring {
		t.Errorf("the first node has %q, and had %q", is, keyring)
	}
}
