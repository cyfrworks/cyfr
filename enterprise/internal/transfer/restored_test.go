// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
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
	isAs(s.T, s.root, kept)
	s.starts()
	return func() {
		s.Helper()
		s.stops()
		isAs(s.T, kept, s.root)
		if s.otherwise != nil {
			hostd, err := sql.Open("sqlite", filepath.Join(s.root, "hostd.db"))
			if err == nil {
				err = errors.Join(s.otherwise(hostd), hostd.Close())
			}
			if err != nil {
				s.Fatal(err)
			}
		}
		s.waits = true
		s.starts()
		s.unbars()
		s.again()
	}
}

// unbars is `node unbar`.
func (s *side) unbars() {
	s.Helper()
	if _, err := s.Unbar(s.Context()); err != nil && !errors.Is(err, homes.ErrNoneHeld) {
		s.Error(err)
	}
	if _, err := s.rows.Trusts(); err != nil {
		s.Error(err)
	}
}

// state is the state of the home on the node, or empty.
func (s *side) state(home string) store.State {
	s.Helper()
	all, err := s.rows.Homes()
	if err != nil {
		s.Fatal(err)
	}
	for _, row := range all {
		if row.ID == home {
			return row.State
		}
	}
	return ""
}

// signed is what the node signed as it handed the home over last.
func (s *side) signed(home string) identity.Handover {
	s.Helper()
	is, err := s.book.Signed(s.Context(), home)
	if err != nil {
		s.Fatal(err)
	}
	return is
}

// says waits until the node says of the transfer why it does not go on, with all of these.
func (s *side) says(id string, these ...string) {
	s.Helper()
	eventually(s.T, fmt.Sprintf("it says %q", these), func() bool {
		why := s.why(id)
		return !slices.ContainsFunc(these, func(one string) bool { return !strings.Contains(why, one) })
	}, s)
}

// lets waits until nothing of the home is left on the node: the one that has it was asked first.
func (s *side) lets(home string) {
	s.Helper()
	eventually(s.T, "it is let go of", func() bool { return s.state(home) == "" }, s)
	s.gone(home)
}

// sends has the home go from the one to the other, and answers once it is there.
func sends(t *testing.T, bucket *replicatest.Bucket, from, to *side, home string) {
	t.Helper()
	was := from.is(host)
	arrives(t, bucket, from, to, home, begins(t, from, to, home, false), was)
}

// third is another node, which these know and which knows them.
func third(t *testing.T, bucket *replicatest.Bucket, others ...*side) *side {
	t.Helper()
	c := at(t, bucket, hosttest.Root(t, ""), nil)
	for _, one := range others {
		trusts(t, one, c)
	}
	return c
}

// quiet waits until nothing is there that any node said.
func quiet(t *testing.T, bucket *replicatest.Bucket, sides ...*side) {
	t.Helper()
	eventually(t, "nothing that they said is left", func() bool { return len(lettersIn(bucket)) == 0 }, sides...)
}

// early are the points at which nothing was handed over yet.
var early = map[string]store.TransferState{"preparing": store.TransferPreparing, "draining": store.TransferDraining, "shipped": store.TransferShipped}

// Nothing came of the transfer since: the home is this node's, and the other one is told, which
// may have gone on with it, or have ended it long ago.
func TestLine1AHomeThatStayedIsItsNodesAgain(t *testing.T) {
	t.Parallel()
	for name, state := range early {
		for what, ended := range map[string]bool{"it is under way there": false, "it was given up since": true} {
			t.Run(name+", "+what, func(t *testing.T) {
				t.Parallel()
				bucket, a, b, home := two(t)
				was := a.is(host)
				free := holds(bucket, points[name].refuses)
				id := begins(t, a, b, home, false)
				a.comes(id, state)
				b.comes(id, store.TransferPreparing)
				back := a.backup()
				if ended {
					if err := a.givesUp(t.Context(), id); err != nil {
						t.Fatal(err)
					}
					free()
					b.comes(id, store.TransferAbandoned)
					quiet(t, bucket, a, b)
					a.is(host)
				}
				back()
				free()
				a.comes(id, store.TransferAbandoned)
				b.comes(id, store.TransferAbandoned)
				b.gone(home)
				quiet(t, bucket, a, b)
				if is := a.is(host); is.Home != home || is.Teller.Keyring != was.Teller.Keyring {
					t.Errorf("it answers %+v", is)
				}
				// It goes all the same, once it is sent anew.
				sends(t, bucket, a, b, home)
			})
		}
	}
}

// The home was handed over as the backup was made, and came back since. What is here is from
// before all that: it is this node's, and nobody opens it before a restore of it is declared.
func TestLine1AHomeThatCameBackIsBarred(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(handedOff))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferHandedOff)
	back := a.backup()
	free()
	arrives(t, bucket, a, b, home, id, was)
	sends(t, bucket, b, a, home)
	back()
	a.comes(id, store.TransferAbandoned)
	if is := a.state(home); is != store.Barred {
		t.Errorf("it is %s", is)
	}
	a.refuses("what is here is from before")
	a.unbars()
	if is := a.is(host); is.Home != home {
		t.Errorf("it answers %+v", is)
	}
	b.gone(home)
}

// What this node wrote to hand the home over is still on its way as it is put back. The home is
// this node's by its claim, and is not handed over by that any more.
func TestLine1AnOfferFromBeforeIsNotDoneAfter(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	holds(bucket, puts(bundle))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	back := a.backup()
	writing, release := late(bucket)
	<-writing
	back()
	a.comes(id, store.TransferAbandoned)
	close(release)
	b.comes(id, store.TransferAbandoned)
	b.gone(home)
	a.is(host)
	if claim := claimOf(t, bucket, home); claim.Owner != a.key.ID() || claim.OfferedTo != "" {
		t.Errorf("its claim is %+v", claim)
	}
}

// late has the first offer of a home that is written be done only once release is closed, though
// whoever wrote it hears nothing of it, as of a storage that is slow. writing is closed as it is
// there. Whatever it is in the place of is asked as it is done.
func late(bucket *replicatest.Bucket) (writing, release chan struct{}) {
	writing, release = make(chan struct{}), make(chan struct{})
	var once sync.Once
	holds(bucket, func(method, key string, text []byte) bool {
		if !offers(method, key, text) {
			return false
		}
		first := false
		once.Do(func() { first = true })
		if first {
			close(writing)
			<-release
			return false
		}
		return true
	})
	return writing, release
}

// The home went to the other node since, at whichever step the backup had it. This node lets it
// go by what it signed: nothing of it opens here, its name is free, and nothing is under way.
func TestLine2AHomeThatWentIsLetGoOf(t *testing.T) {
	t.Parallel()
	for name, point := range points {
		if name == "routed" {
			continue // It has nothing left to do but to say so.
		}
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			free := holds(bucket, point.refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, point.from)
			back := a.backup()
			free()
			arrives(t, bucket, a, b, home, id, was)
			signed, claim := a.signed(home), claimOf(t, bucket, home)
			back()
			a.comes(id, store.TransferDone)
			a.lets(home)
			quiet(t, bucket, a, b)
			if is := claimOf(t, bucket, home); is.Owner != b.key.ID() || is.Generation < claim.Generation || a.signed(home) != signed {
				t.Errorf("its claim is %+v, after %+v, and it is signed over as %+v, after %+v", is, claim, a.signed(home), signed)
			}
			b.is(host)
			if err := a.rows.Untrust(b.key.ID()); err != nil {
				t.Error(err)
			}
		})
	}
}

// The backup is from before the transfer was over here, and from before the key was known that
// the other node made. That one has the home by now, and has yet to say so, or did.
func TestLine2AHomeThatWentHasNoStepLeftHere(t *testing.T) {
	t.Parallel()
	for _, from := range []string{"preparing", "draining"} {
		t.Run(from, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			a.is(host)
			free := holds(bucket, points[from].refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, points[from].from)
			back := a.backup()
			holds(bucket, puts(claimed))
			a.comes(id, store.TransferHandedOff)
			b.comes(id, store.TransferClaimed)
			back()
			free()
			a.comes(id, store.TransferDone)
			b.comes(id, store.TransferDone)
			a.lets(home)
			quiet(t, bucket, a, b)
			b.is(host)
		})
	}
}

// The backup is of a home on its way to one node. That was given up, and the home went to a
// third. It stays that one's, by the very signature that says so: nothing is signed for the
// first, whoever keeps something of the home takes the third's word, and what is kept here is
// that one's too.
func TestLine2AHomeThatWentToAnotherIsSignedOverToNoOther(t *testing.T) {
	t.Parallel()
	for _, trusted := range []bool{true, false} {
		t.Run(fmt.Sprintf("the first is trusted: %v", trusted), func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			c := third(t, bucket, a)
			keeper := third(t, bucket, a, b, c)
			if err := keeper.rows.Heed(store.Credential{Home: home, Node: keeper.key.ID(), By: a.key.ID(), Epoch: 1, Live: true, Opening: 1}, a.key.Public(), false, nil); err != nil {
				t.Fatal(err)
			}
			was := a.is(host)
			free := holds(bucket, puts(bundle))
			first := begins(t, a, b, home, false)
			a.comes(first, store.TransferDraining)
			back := a.backup()
			if err := a.givesUp(t.Context(), first); err != nil {
				t.Fatal(err)
			}
			free()
			b.comes(first, store.TransferAbandoned)
			quiet(t, bucket, a, b)
			arrives(t, bucket, a, c, home, begins(t, a, c, home, false), was)
			signed := a.signed(home)
			if signed.To != c.key.ID() {
				t.Fatalf("it is signed over as %+v", signed)
			}
			if !trusted {
				if err := a.rows.Untrust(b.key.ID()); err != nil {
					t.Fatal(err)
				}
			}
			back()
			a.comes(first, store.TransferAbandoned)
			eventually(t, "the transfer to the third is over here", func() bool {
				all, err := a.rows.Transfers()
				return err == nil && len(all) == 2 && all[1].To == c.key.ID() && all[1].State == store.TransferDone
			}, a)
			a.lets(home)
			if is := a.signed(home); is != signed {
				t.Errorf("it is signed over as %+v, and was as %+v", is, signed)
			}
			shown, err := c.book.Handovers(t.Context(), home)
			if err != nil {
				t.Fatal(err)
			}
			if err := keeper.rows.Whose(home, keeper.key.ID(), c.key.ID(), true, shown); err != nil {
				t.Errorf("who has the home is not taken for it: %v", err)
			}
			if keeper.rows.Whose(home, keeper.key.ID(), b.key.ID(), true, shown) == nil {
				t.Error("the first is")
			}
			if got := a.credentials(home); len(got) != 1 || got[0].By != c.key.ID() || got[0].Live {
				t.Errorf("what is kept here is by %+v", got)
			}
			if is := c.is(host); is.Home != home {
				t.Errorf("it answers %+v", is)
			}
			quiet(t, bucket, a, b, c)
		})
	}
}

// The home went on from the node that it was handed to. The one that has it by now is asked, and
// no other. What is kept here is by the word of the one that this node signed it over to, which
// says itself whose it is after that.
func TestLine2AHomeThatWentOnIsTheNodesThatItWasSignedTo(t *testing.T) {
	t.Parallel()
	for name, known := range map[string]bool{"to a node that is known here": true, "to a stranger": false} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			c := third(t, bucket, b)
			if known {
				trusts(t, a, c)
			}
			was := a.is(host)
			free := holds(bucket, puts(importKey))
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferPreparing)
			back := a.backup()
			free()
			arrives(t, bucket, a, b, home, id, was)
			sends(t, bucket, b, c, home)
			back()
			if !known {
				next := a.asked(home)
				a.says(next.ID, c.key.ID()+"'s by its claim, which is not trusted here", "node trust", "transfer abandon "+next.ID)
				if is := a.state(home); is != store.Moving || a.signed(home).To != b.key.ID() {
					t.Errorf("it is %s, and signed over as %+v", is, a.signed(home))
				}
				trusts(t, a, c)
			}
			a.lets(home)
			if got := a.credentials(home); len(got) != 1 || got[0].By != b.key.ID() {
				t.Errorf("what is kept here is by %+v", got)
			}
			c.is(host)
		})
	}
}

// The home came here since, and went on to a third.
func TestLine2AHomeThatCameAndWentIsGone(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	c := third(t, bucket, b)
	was := a.is(host)
	free := holds(bucket, puts(bundle))
	id := begins(t, a, b, home, false)
	b.comes(id, store.TransferPreparing)
	back := b.backup()
	free()
	arrives(t, bucket, a, b, home, id, was)
	sends(t, bucket, b, c, home)
	signed := b.signed(home)
	back()
	b.comes(id, store.TransferDone)
	eventually(t, "it is gone", func() bool { return b.state(home) == "" }, b)
	b.gone(home)
	if is := b.signed(home); is != signed {
		t.Errorf("it is signed over as %+v, and was as %+v", is, signed)
	}
	c.is(host)
}

// The home was handed over, and this node ended before it had told the other one. By a backup
// from any moment before that it tells it, with what it sent to that one, and the home comes:
// also where the backup knows nothing of the transfer, or of another one alone.
func TestLine3AHomeThatWasOfferedIsToldOf(t *testing.T) {
	t.Parallel()
	for _, from := range []string{"none", "another", "preparing", "draining", "shipped", "handed over"} {
		t.Run(from, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			a.is(host)
			a.reduces()
			was := a.is(host)
			var back func()
			id, to := "", b
			switch from {
			case "none":
				back = a.backup()
				// What its witness knows by the backup is less than what it sent.
				a.reduces()
				was = a.is(host)
				holds(bucket, puts(handedOff))
				id = begins(t, a, b, home, false)
			case "another":
				to = third(t, bucket, a)
				free := holds(bucket, puts(bundle))
				first := begins(t, a, b, home, false)
				a.comes(first, store.TransferDraining)
				back = a.backup()
				if err := a.givesUp(t.Context(), first); err != nil {
					t.Fatal(err)
				}
				free()
				b.comes(first, store.TransferAbandoned)
				a.reduces()
				was = a.is(host)
				holds(bucket, puts(handedOff))
				id = begins(t, a, to, home, false)
			default:
				holds(bucket, points[from].refuses)
				id = begins(t, a, b, home, false)
				a.comes(id, points[from].from)
				back = a.backup()
				holds(bucket, puts(handedOff))
			}
			a.comes(id, store.TransferHandedOff)
			eventually(t, "it is signed over", func() bool { return a.signed(home).To == to.key.ID() }, a)
			signed := a.signed(home)
			to.comes(id, store.TransferPreparing)
			back()
			a.refuses("it was offered")
			bucket.Breaks(nil)
			a.comes(id, store.TransferDone)
			to.comes(id, store.TransferDone)
			a.lets(home)
			if is := to.is(host); is.Teller.Keyring != was.Teller.Keyring || is.Generation <= signed.Opening {
				t.Errorf("it answers %+v, and was %+v", is, was)
			}
			if a.signed(home) != signed {
				t.Errorf("it is signed over as %+v, and was as %+v", a.signed(home), signed)
			}
			quiet(t, bucket, a, b)
		})
	}
}

// The same where the other node is trusted no more: it is not told, and the operator has the
// home back, or has it go there after all.
func TestLine3AHomeThatWasOfferedToANodeThatIsTrustedNoMore(t *testing.T) {
	t.Parallel()
	for _, stays := range []bool{true, false} {
		t.Run(fmt.Sprintf("it stays: %v", stays), func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			holds(bucket, points["draining"].refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferDraining)
			a.stops()
			kept := t.TempDir()
			isAs(t, a.root, kept)
			a.starts()
			free := holds(bucket, puts(handedOff))
			a.comes(id, store.TransferHandedOff)
			eventually(t, "it is signed over", func() bool { return a.signed(home).To != "" }, a)
			a.stops()
			isAs(t, kept, a.root)
			a.waits = true
			a.starts()
			if err := a.rows.Untrust(b.key.ID()); err != nil {
				t.Fatal(err)
			}
			a.unbars()
			a.again()
			free()
			a.says(id, "is not trusted here", "transfer abandon "+id, "node trust")
			if len(lettersIn(bucket)) == 0 || bucket.Get("group/transfers/"+id+"/"+handedOff) != nil {
				t.Errorf("the other is told: %v", lettersIn(bucket))
			}
			if !stays {
				trusts(t, a, b)
				arrives(t, bucket, a, b, home, id, was)
				return
			}
			if err := a.givesUp(t.Context(), id); err != nil {
				t.Fatal(err)
			}
			b.comes(id, store.TransferAbandoned)
			b.gone(home)
			if a.state(home) == store.Barred {
				a.unbars()
			}
			if is := a.is(host); is.Home != home {
				t.Errorf("it answers %+v", is)
			}
		})
	}
}

// What a home's claim says that this node signed nothing of is not believed by it, and nothing
// is given away or deleted. It is said, with the command that ends it, which has the home be
// this node's where the claim names it, and else leaves what is here to be removed.
func TestLines4To7AHomeThatNothingSaysWhoseItIs(t *testing.T) {
	t.Parallel()
	for name, one := range map[string]struct {
		change func(t *testing.T, bucket *replicatest.Bucket, a, b *side, home string)
		says   string
		stays  bool
	}{
		"4, by the claim alone that of one that does not have it": {func(t *testing.T, bucket *replicatest.Bucket, a, b *side, home string) {
			rows, err := a.rows.Transfers()
			if err != nil || len(rows) != 1 {
				t.Fatalf("%+v, %v", rows, err)
			}
			if _, err := b.Abandon(t.Context(), rows[0].ID, true); err != nil {
				t.Fatal(err)
			}
			a.comes(rows[0].ID, store.TransferAbandoned)
			claim := claimOf(t, bucket, home)
			claim.Owner, claim.Generation = b.key.ID(), claim.Generation+90
			restores(t, bucket, claim)
		}, "says that it does not have the home", true},
		"4, by the claim alone that of one that is not heard": {func(t *testing.T, bucket *replicatest.Bucket, _, _ *side, home string) {
			claim := claimOf(t, bucket, home)
			claim.Owner, claim.Generation = strings.Repeat("0c", 16), claim.Generation+90
			restores(t, bucket, claim)
		}, "whether it has the home is not heard", true},
		"5, offered, and not signed": {func(t *testing.T, bucket *replicatest.Bucket, _, b *side, home string) {
			claim := claimOf(t, bucket, home)
			claim.OfferedTo = b.key.ID()
			restores(t, bucket, claim)
		}, "offers the home to the node", true},
		"6, removed": {func(t *testing.T, _ *replicatest.Bucket, a, _ *side, home string) {
			if err := a.host.Group.(*replica.Group).Forget(t.Context(), home); err != nil {
				t.Fatal(err)
			}
		}, "there is no claim of the home", false},
		"7, by an opening from before": {func(t *testing.T, bucket *replicatest.Bucket, a, _ *side, home string) {
			claim := claimOf(t, bucket, home)
			if _, err := a.witness.Keep(home, store.Mark{Generation: claim.Generation + 5}); err != nil {
				t.Fatal(err)
			}
		}, "names this node, by opening", true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			a.is(host)
			holds(bucket, puts(bundle))
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferDraining)
			if strings.HasPrefix(name, "7") {
				one.change(t, bucket, a, b, home)
			}
			back := a.backup()
			if !strings.HasPrefix(name, "7") {
				one.change(t, bucket, a, b, home)
			}
			signed := a.signed(home)
			back()
			if first := id; strings.HasPrefix(name, "4") {
				if id = a.asked(home).ID; id != first {
					a.comes(first, store.TransferAbandoned) // It was to another node.
				}
			}
			a.says(id, one.says, "transfer abandon "+id)
			a.refuses("while it is not known")
			if is := a.state(home); is != store.Moving || a.signed(home) != signed {
				t.Errorf("it is %s, and is signed over as %+v", is, a.signed(home))
			}
			// It says so again after a restart.
			a.again()
			a.says(id, one.says, "transfer abandon "+id)
			told, err := a.Abandon(t.Context(), id, true)
			if err != nil || one.stays == (told == NotOurs) {
				t.Errorf("it is told %q, %v", told, err)
			}
			a.comes(id, store.TransferAbandoned)
			if one.stays {
				if a.state(home) == store.Barred {
					a.unbars()
				}
				if strings.HasPrefix(name, "7") {
					return // Its own witness has the home not open by less than it knows.
				}
				if is := a.is(host); is.Home != home {
					t.Errorf("it answers %+v", is)
				}
				if !strings.HasPrefix(name, "4") { // It was asked alone then, and had nothing to end.
					b.comes(id, store.TransferAbandoned)
				}
				b.gone(home)
				return
			}
			if is := a.state(home); is != store.Barred {
				t.Errorf("it is %s", is)
			}
			a.refuses("it is not this node's")
			before := bucket.Get("group/homes/" + home + "/claim")
			if err := a.Remove(t.Context(), home); err != nil {
				t.Error(err)
			}
			a.gone(home)
			if string(bucket.Get("group/homes/"+home+"/claim")) != string(before) {
				t.Error("its claim is another")
			}
		})
	}
}

// This node was to have the home, and is put back to before that. It has the home by what its
// teller keeps, or by what was sent to it, and else it says that it does not.
func TestLine8AHomeThatWasToComeHereDoes(t *testing.T) {
	t.Parallel()
	for name, one := range map[string]struct {
		// at is what is refused as the backup is made, and since what is by the time that it is
		// put back.
		at, since func(method, key string, text []byte) bool
		state     store.TransferState
	}{
		"it was offered since":                 {puts(bundle), puts(handedOff), store.TransferPreparing},
		"it is there, and was not told since":  {puts(bundle), puts(claimed), store.TransferPreparing},
		"it had been told, and had not opened": {puts(claimed), puts(routed), store.TransferClaimed},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			holds(bucket, one.at)
			id := begins(t, a, b, home, false)
			b.comes(id, one.state)
			if one.state == store.TransferPreparing {
				a.comes(id, store.TransferDraining) // It has made its key.
			}
			back := b.backup()
			holds(bucket, one.since)
			a.comes(id, store.TransferHandedOff)
			if claimOf(t, bucket, home).Owner != b.key.ID() {
				eventually(t, "it is offered", func() bool {
					return claimOf(t, bucket, home).OfferedTo != "" || claimOf(t, bucket, home).Owner == b.key.ID()
				}, a)
			}
			back()
			bucket.Breaks(nil)
			a.comes(id, store.TransferDone)
			b.comes(id, store.TransferDone)
			a.lets(home)
			if is := b.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it answers %+v", is)
			}
			quiet(t, bucket, a, b)
		})
	}
}

// The home came, and was open here, and another node stands by for it since, which has what its teller
// kept last. Put back to before it had opened here it does not open by itself: that would have the
// other one stand by no more. It is had there, or this node's operator ends the transfer.
func TestLine8AHomeThatAnotherNodeStandsByForSinceDoesNotOpen(t *testing.T) {
	t.Parallel()
	// Either its keys had come, or it had told the key that they came by since, and what the other
	// node sent is there still: that one is off since it handed the home over.
	for name, has := range map[string]bool{"its keys had come": true, "it waited for them": false} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			fault := filepath.Join(b.root, "homes", home, "home", "fault")
			free := holds(bucket, points["draining"].refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferDraining)
			eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
			var back func()
			if has {
				if err := os.WriteFile(fault, []byte("end-opened"), 0o644); err != nil {
					t.Fatal(err)
				}
				free()
				b.comes(id, store.TransferClaimed)
				b.stops()
				if err := os.Remove(fault); err != nil {
					t.Fatal(err)
				}
				back = b.backup()
				arrives(t, bucket, a, b, home, id, was)
			} else {
				back = b.backup()
				free()
				holds(bucket, puts(claimed))
				b.comes(id, store.TransferClaimed)
				a.stops()
				bucket.Breaks(nil)
				b.comes(id, store.TransferDone)
				b.is(host)
			}
			b.stops()
			at, other := "group/homes/"+home+"/claim", strings.Repeat("0c", 16)
			claim := claimOf(t, bucket, home)
			claim.Standby = other
			text, err := json.Marshal(claim)
			if err != nil {
				t.Fatal(err)
			}
			bucket.Put(at, text)
			back()
			b.says(id, "The node "+other+" stands by", "standby takeover "+home+"`, typed there", "If that is refused there", "transfer abandon "+id)
			b.again()
			b.says(id, "transfer abandon "+id)
			if now := bucket.Get(at); !bytes.Equal(now, text) || b.state(home) != store.Moving {
				t.Errorf("its claim is %s, and was %s; the home is %s", now, text, b.state(home))
			}
			// What was sent opens the home by the key that is here, and is taken in where it was not yet.
			if told, err := b.Transfers.Abandon(t.Context(), id, false); err != nil || told != IsBarred || b.keyring(home) != was.Teller.Keyring {
				t.Fatalf("it is told %q, %v, and what is here opens %q", told, err, b.keyring(home))
			}
			if now := bucket.Get(at); !bytes.Equal(now, text) || b.state(home) != store.Barred {
				t.Errorf("abandoned, its claim is %s, and was %s; the home is %q", now, text, b.state(home))
			}
		})
	}
}

// The backup is of the moment at which this node had claimed the home, and was ended before the home
// had answered here once, with a file of its own there. The home has answered since, and gone on. That
// file is behind by then, and is not what it opens with: it opens by what the object storage has.
func TestLine8AHomeThatWasCutOffAsItFirstOpened(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	own := filepath.Join(b.root, "homes", home, "home")
	free := holds(bucket, points["draining"].refuses)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
	if err := os.WriteFile(filepath.Join(own, "fault"), []byte("end-opened"), 0o644); err != nil {
		t.Fatal(err)
	}
	free()
	b.comes(id, store.TransferClaimed)
	eventually(t, "its own file is there", func() bool { _, err := os.Stat(filepath.Join(own, "home.db")); return err == nil }, b)
	if _, err := os.Stat(filepath.Join(own, "home.db")); err != nil || b.state(home) != store.Moving {
		t.Fatalf("it is %s, with a file of its own: %v", b.state(home), err)
	}
	b.stops()
	if err := os.Remove(filepath.Join(own, "fault")); err != nil {
		t.Fatal(err)
	}
	back := b.backup()
	arrives(t, bucket, a, b, home, id, was)
	b.again()
	b.is(host)
	b.reduces()
	is := b.is(host)
	back()
	b.comes(id, store.TransferDone)
	if now := b.is(host); now.Teller.Keyring != was.Teller.Keyring || now.Generation <= is.Generation || now.Authority != is.Authority {
		t.Errorf("it answers %+v, and did %+v", now, is)
	}
	quiet(t, bucket, a, b)
}

// A home came to this node and was open here, and the backup is from before that transfer was over in its
// row. It has gone back since, and is offered to this node again, by another transfer. This node has
// what was put back of it, which was open here: it does not come by the old row, whose transfer ends.
// The other node had it stay, or has it back by itself, since this one takes no home of which something
// is here; or it is gone for good, and the home is this node's to open.
func TestAHomeThatWasOpenHereDoesNotComeByAnOldRow(t *testing.T) {
	t.Parallel()
	const stayed, returns, gone = "it stayed", "it goes back by itself", "the other is gone for good"
	for _, how := range []string{stayed, returns, gone} {
		t.Run(how, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			free := holds(bucket, puts(claimed))
			id := begins(t, a, b, home, false)
			b.comes(id, store.TransferClaimed)
			b.is(host)
			back := b.backup()
			b.is(host)
			free()
			a.comes(id, store.TransferDone)
			b.comes(id, store.TransferDone)
			quiet(t, bucket, a, b)
			sends(t, bucket, b, a, home)
			quiet(t, bucket, a, b)
			free = holds(bucket, points["handed over"].refuses)
			next := begins(t, a, b, home, false)
			a.comes(next, store.TransferHandedOff)
			b.stops()
			free()
			switch how {
			case stayed:
				if told, err := a.Abandon(t.Context(), next, true); err != nil || told != Stays {
					t.Errorf("it is told %q, %v", told, err)
				}
			case gone:
				a.stops()
				back()
				under := b.asked(home)
				b.says(under.ID, "this node's to open by its claim", "transfer abandon "+under.ID)
				if told, err := b.Abandon(t.Context(), under.ID, false); err != nil || told != Taken {
					t.Errorf("it is told %q, %v", told, err)
				}
				if is := b.is(host); is.Teller.Keyring != was.Teller.Keyring {
					t.Errorf("it answers %+v", is)
				}
				a.starts()
				a.refuses("it is the other's")
				return
			}
			back()
			b.lets(home)
			eventually(t, "nothing is under way with it", func() bool { return b.rows.Untrust(a.key.ID()) == nil }, b)
			if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it answers %+v", is)
			}
		})
	}
}

// The key that what the other node sent is sealed to was made after the backup. It is lost, and
// the home does not open here. Its operator gives it back, and it is where it was.
func TestLine8AHomeWhoseKeyIsLostIsGivenBack(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	broken := make(chan struct{})
	b.wraps = func(rows Rows) Rows {
		return between{Rows: rows, begins: func() {}, moves: func(row store.Transfer) error {
			select {
			case <-broken:
				return nil
			default:
				return errors.New("the disk says no") // The key is made, and is not written down.
			}
		}}
	}
	b.again()
	id := begins(t, a, b, home, false)
	b.comes(id, store.TransferPreparing)
	b.says(id, "the disk says no")
	back := b.backup()
	close(broken)
	holds(bucket, puts(handedOff))
	a.comes(id, store.TransferHandedOff)
	back()
	bucket.Breaks(nil)
	b.says(id, "made after the backup", "transfer abandon "+id)
	if told, err := b.Abandon(t.Context(), id, true); err != nil || told != NotHere {
		t.Errorf("it is told %q, %v", told, err)
	}
	b.gone(home)
	a.comes(id, store.TransferAbandoned)
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it answers %+v", is)
	}
	quiet(t, bucket, a, b)
}

// The home came and has been open here since, and all that was sent is gone. A backup from
// before it came has nothing that opens it: it is this node's by its claim, and nobody opens it.
func TestLine8AHomeThatCameSinceIsBarredWithoutItsKeys(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(bundle))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	back := b.backup()
	free()
	arrives(t, bucket, a, b, home, id, was)
	quiet(t, bucket, a, b)
	back()
	b.comes(id, store.TransferDone)
	if is := b.state(home); is != store.Barred {
		t.Errorf("it is %s", is)
	}
	if why := b.why(id); !strings.Contains(why, "hostd.db was put back since") || !strings.Contains(why, "nothing is here that opens it") {
		t.Errorf("it is over since %q", why)
	}
	if claim := claimOf(t, bucket, home); claim.Owner != b.key.ID() || claim.Retired {
		t.Errorf("its claim is %+v", claim)
	}
	a.gone(home)
}

// The home was to come, and does not: the transfer was given up since and all that was said of
// it is gone, or it goes on at the other node, or the home went elsewhere. What was made here goes
// once the node that has the home by its claim says that it has it, to what it is asked by now, or
// by this node's operator's word. The home is where it was.
func TestLine9AHomeThatWasToComeIsGivenUp(t *testing.T) {
	t.Parallel()
	for _, what := range []string{"given up", "under way", "gone to a third", "removed"} {
		for _, trusted := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s, the other is trusted: %v", what, trusted), func(t *testing.T) {
				t.Parallel()
				bucket, a, b, home := two(t)
				was := a.is(host)
				free := holds(bucket, puts(bundle))
				id := begins(t, a, b, home, false)
				a.comes(id, store.TransferDraining)
				b.comes(id, store.TransferPreparing)
				b.stops()
				kept := t.TempDir()
				isAs(t, b.root, kept)
				b.starts()
				serves := a
				if what != "under way" {
					if err := a.givesUp(t.Context(), id); err != nil {
						t.Fatal(err)
					}
					free()
					b.comes(id, store.TransferAbandoned)
					quiet(t, bucket, a, b)
				}
				switch what {
				case "gone to a third":
					serves = third(t, bucket, a)
					arrives(t, bucket, a, serves, home, begins(t, a, serves, home, false), was)
				case "removed":
					serves = nil
					if err := a.Remove(t.Context(), home); err != nil {
						t.Fatal(err)
					}
				}
				b.stops()
				isAs(t, kept, b.root)
				b.waits = true
				b.starts()
				if !trusted {
					if err := b.rows.Untrust(a.key.ID()); err != nil {
						t.Fatal(err)
					}
				}
				b.unbars()
				b.again()
				// What was made here for the home goes by itself only where the node that has the
				// home by its claim says so. Else it is this node's operator's to end.
				if !trusted || what != "given up" && what != "under way" {
					b.says(id, "transfer abandon "+id)
					if is := b.state(home); is != store.Moving {
						t.Errorf("it is %q before anybody says so", is)
					}
					if told, err := b.Abandon(t.Context(), id, true); err != nil || told != NotHere {
						t.Errorf("it is told %q, %v", told, err)
					}
				}
				b.comes(id, store.TransferAbandoned)
				b.gone(home)
				free()
				a.comes(id, store.TransferAbandoned)
				if serves != nil {
					if is := serves.is(host); is.Home != home {
						t.Errorf("it answers %+v", is)
					}
				}
				quiet(t, bucket, a, b)
				if trusted {
					if err := b.rows.Untrust(a.key.ID()); err != nil {
						t.Errorf("something is under way with it: %v", err)
					}
				}
			})
		}
	}
}

// The operator of the node that a home is to come to has it not come, whichever step it is at
// and whether or not the other node is trusted. It stays where it is. Once this node has
// claimed it, it is this node's.
func TestAHomeDoesNotComeByEitherOperatorsWord(t *testing.T) {
	t.Parallel()
	for name, point := range points {
		if point.to == store.TransferDone {
			continue
		}
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			free := holds(bucket, point.refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, point.from)
			b.comes(id, point.to)
			eventually(t, "it goes on there", func() bool {
				b.Transfers.mu.Lock()
				defer b.Transfers.mu.Unlock()
				return b.under[id] != nil
			}, b)
			told, err := b.Abandon(t.Context(), id, true)
			if point.there {
				if !errors.Is(err, replica.ErrHere) {
					t.Errorf("it is told %q, %v", told, err)
				}
				free()
				arrives(t, bucket, a, b, home, id, was)
				return
			}
			if err != nil || told != NotHere {
				t.Fatalf("it is told %q, %v", told, err)
			}
			b.gone(home)
			free()
			a.comes(id, store.TransferAbandoned)
			if why := a.why(id); !strings.Contains(why, "its operator has it not come") {
				t.Errorf("it is over since %q", why)
			}
			if is := a.is(host); is.Home != home {
				t.Errorf("it answers %+v", is)
			}
			quiet(t, bucket, a, b)
			sends(t, bucket, a, b, home)
		})
	}
}

// The other node has written that it hands the home over, and is lost before anybody knows
// whether that is done. The home is given up here, and the write is done after: it is in the
// place of a claim that is there no more, and the only key was not deleted for nothing.
func TestAnOfferThatIsLateMeetsAKeyOrIsNotDone(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	holds(bucket, puts(bundle))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	b.comes(id, store.TransferPreparing)
	writing, release := late(bucket)
	<-writing
	a.stops()
	// Nobody says that it has the home, and what was sent opens by the key here alone.
	if told, err := b.Abandon(t.Context(), id, false); err != nil || !strings.Contains(told, "nothing of it is deleted") {
		t.Fatalf("it is told %q, %v", told, err)
	}
	if _, err := os.Lstat(filepath.Join(b.root, "homes", home, "teller", "import.json")); err != nil || b.state(home) != store.Barred {
		t.Errorf("its key: %v; it is %s", err, b.state(home))
	}
	close(release)
	bucket.Breaks(nil)
	time.Sleep(200 * time.Millisecond)
	if claim := claimOf(t, bucket, home); claim.OfferedTo != "" || claim.Owner != a.key.ID() {
		t.Errorf("it is offered to a node that has nothing of it: %+v", claim)
	}
	a.starts()
	a.comes(id, store.TransferAbandoned)
	a.is(host)
}

// The node that a home goes to is put back to before it had heard of the transfer. It says that
// it does not have the home, whatever its claim says, and the one that sent it has all that opens
// it: the home stays there. Where the other had claimed it that is by its operator's word.
func TestAHomeIsHadBackFromANodeThatHasNothingOfIt(t *testing.T) {
	t.Parallel()
	for name, claimedThere := range map[string]bool{"handed over": false, "claimed there": true, "claimed, and known": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			back := b.backup()
			holds(bucket, points[name].refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, points[name].from)
			b.comes(id, points[name].to)
			if claimedThere {
				eventually(t, "it is open there", func() bool { _, err := b.asks(host, "/"); return err == nil }, b)
				b.reduces()
			}
			back()
			bucket.Breaks(nil)
			if !claimedThere {
				a.comes(id, store.TransferAbandoned)
			} else {
				a.says(id, "does not have the home", "transfer abandon "+id)
				a.refuses("before its operator says so")
				if told, err := a.hadBack(id); err != nil || told != Stays {
					t.Fatalf("it is told %q, %v", told, err)
				}
			}
			if is := a.is(host); is.Home != home || is.Teller.Keyring != was.Teller.Keyring || is.Generation < was.Generation {
				t.Errorf("it answers %+v, and was %+v", is, was)
			}
			if claim := claimOf(t, bucket, home); claim.Owner != a.key.ID() || claim.OfferedTo != "" {
				t.Errorf("its claim is %+v", claim)
			}
			b.gone(home)
			quiet(t, bucket, a, b)
			// It is a home as any, on either node.
			a.again()
			sends(t, bucket, a, b, home)
		})
	}
}

// The same where the home was removed there since, before that node was put back: it is nobody's,
// and what is here of it is its operator's to remove.
func TestAHomeThatWasRemovedThereIsBarredHere(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	back := b.backup()
	holds(bucket, puts(claimed))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferHandedOff)
	eventually(t, "it is open there", func() bool { _, err := b.asks(host, "/"); return err == nil }, b)
	if err := errors.Join(b.Node.Close(t.Context(), home), b.host.Group.(*replica.Group).Forget(t.Context(), home)); err != nil {
		t.Fatal(err)
	}
	back()
	bucket.Breaks(nil)
	a.says(id, "does not have the home", "transfer abandon "+id)
	if told, err := a.Abandon(t.Context(), id, true); err != nil || told != NotOurs {
		t.Errorf("it is told %q, %v", told, err)
	}
	if is := a.state(home); is != store.Barred {
		t.Errorf("it is %s", is)
	}
	if err := a.Remove(t.Context(), home); err != nil {
		t.Error(err)
	}
	a.gone(home)
	quiet(t, bucket, a, b)
}

// The other node was put back before the home was offered to it, and made another key. The home
// is not handed over by the one that is lost.
func TestAHomeIsNotHandedOverToAKeyThatIsLost(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	back := b.backup()
	free := holds(bucket, offers)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferShipped)
	first, claim := a.transfer(id).KID, claimOf(t, bucket, home)
	back()
	eventually(t, "it has made another, and told it", func() bool {
		text := bucket.Get("group/transfers/" + id + "/" + importKey)
		return text != nil && heard(t, text).Key.KID != first
	}, b)
	eventually(t, "no offer from before that is done any more", func() bool { return claimOf(t, bucket, home).Write != claim.Write }, b)
	free()
	a.says(id, "another key", "transfer abandon")
	if claim := claimOf(t, bucket, home); claim.OfferedTo != "" {
		t.Errorf("its claim is %+v", claim)
	}
	if err := a.givesUp(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	b.comes(id, store.TransferAbandoned)
	sends(t, bucket, a, b, home)
}

// The same at the very moment of the offer: the node that hands the home over has heard the first key
// and its offer is on its way as the other one tells another. Whichever of the two the storage takes
// first, the home is not handed over to the key that is lost: the offer is not done, or it is given
// back.
func TestAHomeIsNotHandedOverToAKeyThatIsLostMeanwhile(t *testing.T) {
	t.Parallel()
	for name, offered := range map[string]bool{"before the offer is done": false, "after it": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was, back := a.is(host), b.backup()
			holds(bucket, offers)
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferShipped)
			first, claim := a.transfer(id).KID, claimOf(t, bucket, home)
			onItsWay, lets, moves := make(chan struct{}), make(chan struct{}), make(chan struct{})
			var once sync.Once
			bucket.Breaks(func(r *http.Request) int {
				text, _ := io.ReadAll(r.Body)
				r.Body = io.NopCloser(bytes.NewReader(text))
				switch {
				case offers(r.Method, r.URL.Path, text):
					once.Do(func() { close(onItsWay) })
					<-lets
				case r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/claim"):
					<-moves
				}
				return 0
			})
			<-onItsWay
			back()
			eventually(t, "it has made another, and told it", func() bool {
				text := bucket.Get("group/transfers/" + id + "/" + importKey)
				return text != nil && heard(t, text).Key.KID != first
			}, b)
			if offered {
				close(lets)
				eventually(t, "the home is offered", func() bool { return claimOf(t, bucket, home).OfferedTo != "" }, a)
				close(moves)
				a.comes(id, store.TransferAbandoned)
				b.comes(id, store.TransferAbandoned)
			} else {
				close(moves)
				for until := time.Now().Add(2 * time.Second); claimOf(t, bucket, home).Write == claim.Write && time.Now().Before(until); {
					time.Sleep(5 * time.Millisecond)
				}
				close(lets)
				a.says(id, "another key", "transfer abandon")
				if err := a.givesUp(t.Context(), id); err != nil {
					t.Fatal(err)
				}
				b.comes(id, store.TransferAbandoned)
			}
			if now := claimOf(t, bucket, home); now.OfferedTo != "" || now.Owner != a.key.ID() {
				t.Errorf("its claim is %+v", now)
			}
			if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it answers %+v", is)
			}
			sends(t, bucket, a, b, home)
		})
	}
}

// The offer is done, and the node that was put back is ended before it has moved the claim, or does
// not hear that what it told of its other key was kept. The home is handed over meanwhile, to the key
// that is lost. It is given back all the same, with nothing typed. The key that it made since opens
// nothing that was sent: nobody is asked for that, and where the other node is off by then it goes too.
func TestAHomeIsGivenBackByANodeThatWasCutOffAsItToldItsKey(t *testing.T) {
	t.Parallel()
	for name, is := range map[string][2]bool{"it is ended in between": {true, false}, "an answer is lost": {false, false}, "it is ended, and the other is off": {true, true}} {
		ends, off := is[0], is[1]
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was, back := a.is(host), b.backup()
			holds(bucket, offers)
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferShipped)
			first := a.transfer(id).KID
			onItsWay, lets, moves := make(chan struct{}), make(chan struct{}), make(chan struct{})
			var once, lost sync.Once
			told := func() bool {
				text := bucket.Get("group/transfers/" + id + "/" + importKey)
				return text != nil && heard(t, text).Key.KID != first
			}
			said := func() bool { return bucket.Get("group/transfers/"+id+"/"+handedOff) != nil }
			bucket.Breaks(func(r *http.Request) int {
				text, _ := io.ReadAll(r.Body)
				r.Body = io.NopCloser(bytes.NewReader(text))
				switch {
				case offers(r.Method, r.URL.Path, text):
					once.Do(func() { close(onItsWay) })
					<-lets
				case r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/claim"):
					<-moves
				case !ends && r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/"+handedOff) && told():
					// It looks again once the other one has said it.
					for until := time.Now().Add(5 * time.Second); !said() && time.Now().Before(until); {
						time.Sleep(time.Millisecond)
					}
				}
				return 0
			})
			if !ends {
				bucket.Loses(func(key string, text []byte) (is bool) {
					if strings.HasSuffix(key, "/"+importKey) && heard(t, text).Key.KID != first {
						lost.Do(func() { is = true })
					}
					return is
				})
			}
			<-onItsWay
			back()
			eventually(t, "it has made another, and told it", told, b)
			if ends {
				b.stops()
			}
			close(lets)
			eventually(t, "the home is handed over", said, a)
			if off {
				a.stops()
			}
			close(moves)
			if ends {
				b.starts()
			}
			if off {
				b.comes(id, store.TransferAbandoned)
				b.gone(home)
				a.starts()
			}
			a.comes(id, store.TransferAbandoned)
			b.comes(id, store.TransferAbandoned)
			if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it answers %+v", is)
			}
			sends(t, bucket, a, b, home)
		})
	}
}

// Where it is not known whether the claim is moved the key stays, and the same is asked again.
func TestTheKeyStaysWhereTheClaimIsNotKnownToBeMoved(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	holds(bucket, offers)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferShipped)
	free := holds(bucket, func(method, key string, _ []byte) bool {
		return method == http.MethodPut && strings.HasSuffix(key, "/claim")
	})
	ctx, done := context.WithTimeout(t.Context(), 300*time.Millisecond)
	defer done()
	if err := b.givesUp(ctx, id); !errors.Is(err, replica.ErrSilent) {
		t.Errorf("it is given up: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(b.root, "homes", home, "teller")); err != nil || b.transfer(id).State != store.TransferPreparing {
		t.Errorf("the key is gone: %v, and it is %+v", err, b.transfer(id))
	}
	free()
	if err := b.givesUp(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	a.comes(id, store.TransferAbandoned)
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it answers %+v", is)
	}
}

// A node is asked of a transfer that it has ended, long after all that was said of it is gone. It
// answers with its end, whichever of the two it was.
func TestWhoeverAsksOfATransferThatIsOverHearsSo(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	id := begins(t, a, b, home, false)
	arrives(t, bucket, a, b, home, id, was)
	quiet(t, bucket, a, b)
	over := store.Transfer{ID: newID(), Home: home, Host: host, From: a.key.ID(), To: b.key.ID(), State: store.TransferAbandoned, Started: 1}
	came := over
	came.ID, came.From, came.To = newID(), b.key.ID(), a.key.ID()
	if err := errors.Join(a.rows.AddTransfer(over), a.rows.AddTransfer(came)); err != nil {
		t.Fatal(err)
	}
	b.stops() // It would take what it hears away.
	bucket.Put("group/transfers/"+over.ID+"/"+importKey, []byte("whatever it asks"))
	bucket.Put("group/transfers/"+came.ID+"/"+prepare, []byte("whatever it asks"))
	eventually(t, "the node that the home was to go to hears that it does not", func() bool { return bucket.Get("group/transfers/"+over.ID+"/"+abandon) != nil }, a)
	eventually(t, "the node that it was to come from hears that it is not taken", func() bool { return bucket.Get("group/transfers/"+came.ID+"/"+refused) != nil }, a)
}

// Nothing of a transfer goes on while a restore is under way, and one is ended then by the same
// word: the home is what it is by now.
func TestALostHomeIsWhatItIsByNowDuringTheRestoreToo(t *testing.T) {
	t.Parallel()
	for name, one := range map[string]struct {
		since func(t *testing.T, bucket *replicatest.Bucket, a, b *side, home, id string)
		told  string
		is    store.State
		ends  store.TransferState
	}{
		"it stayed": {func(*testing.T, *replicatest.Bucket, *side, *side, string, string) {}, IsBarred, store.Barred, store.TransferAbandoned},
		"it went": {func(t *testing.T, bucket *replicatest.Bucket, a, b *side, home, id string) {
			bucket.Breaks(nil)
			a.comes(id, store.TransferDone)
		}, "", store.Moving, store.TransferClaimed},
		"it was offered": {func(t *testing.T, bucket *replicatest.Bucket, a, b *side, home, id string) {
			holds(bucket, puts(handedOff))
			a.comes(id, store.TransferHandedOff)
			eventually(t, "it is signed over", func() bool { return a.signed(home).To != "" }, a)
		}, "", store.Moving, store.TransferHandedOff},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			a.is(host)
			holds(bucket, puts(bundle))
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferDraining)
			a.stops()
			kept := t.TempDir()
			isAs(t, a.root, kept)
			a.starts()
			one.since(t, bucket, a, b, home, id)
			a.stops()
			isAs(t, kept, a.root)
			a.waits = true
			a.starts()
			if found, err := a.rows.Held(); err != nil || found.Homes != 1 {
				t.Fatalf("a restore waits for %+v, %v", found, err)
			}
			told, err := Abandons(t.Context(), a.Transfers.Config, id, false)
			if handed := one.told == ""; told != one.told || handed != errors.Is(err, replica.ErrHanded) || handed != (err != nil) {
				t.Errorf("it is told %q, %v", told, err)
			}
			if row := a.transfer(id); a.state(home) != one.is || row.State != one.ends {
				t.Errorf("it is %s, by %+v", a.state(home), row)
			}
			if found, err := a.rows.Held(); err != nil || (found.Homes == 1) != (one.told != "") {
				t.Errorf("a restore waits for %+v, %v", found, err)
			}
			a.unbars()
			a.again()
			bucket.Breaks(nil)
			if one.told != "" {
				a.is(host)
				return
			}
			a.comes(id, store.TransferDone)
			b.comes(id, store.TransferDone)
			a.lets(home)
			b.is(host)
		})
	}
}

// The home came here, went on being offered to another, and this node ended before it signed that:
// line 5, on a node whose backup has the home still to come. The operator's word has it be this
// node's, and be barred, as any that was put back. What opened it is not in that backup, and a teller
// that is started here would make keys of its own: `node unbar` does not open it by those.
func TestLine5AHomeThatCameSinceOpensByNoKeysMadeNew(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(bundle))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	b.comes(id, store.TransferPreparing)
	back := b.backup()
	free()
	arrives(t, bucket, a, b, home, id, was)
	b.stops()
	claim := claimOf(t, bucket, home)
	claim.OfferedTo = strings.Repeat("0c", 16)
	restores(t, bucket, claim)
	back()
	b.says(id, "offers the home to the node", "transfer abandon "+id)
	if told, err := b.Abandon(t.Context(), id, true); err != nil || told != Keyless {
		t.Errorf("it is told %q, %v", told, err)
	}
	if is := b.state(home); is != store.Barred || b.transfer(id).State != store.TransferAbandoned {
		t.Errorf("it is %s, by %+v", is, b.transfer(id))
	}
	b.again()
	if is, err := b.Unbar(t.Context(), home); !errors.Is(err, homes.ErrKeyless) || !strings.Contains(err.Error(), "node unbar") || len(is.Declared) != 0 {
		t.Errorf("%+v, %v", is, err)
	}
	if is := b.state(home); is != store.Barred {
		t.Errorf("it is %s", is)
	}
}

// Both nodes were put back: the home is one's by its claim and by nothing else, and the other has
// what opens it. The first does not open it by keys made new, and says who may have it. So it is had
// back there, as it was.
func TestAHomeThatIsNotUnbarredByKeysMadeNewIsHadBackWhereItWas(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	earlier := a.backup()
	was := a.is(host)
	free := holds(bucket, func(method, key string, _ []byte) bool {
		return method == http.MethodPut && points["draining"].refuses(method, key, nil)
	})
	id := begins(t, a, b, home, false)
	eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
	back := b.backup()
	free()
	arrives(t, bucket, a, b, home, id, was)
	back()
	eventually(t, "it is barred there", func() bool { return b.state(home) == store.Barred }, b)
	if is, err := b.Unbar(t.Context(), home); !errors.Is(err, homes.ErrKeyless) || len(is.Declared) != 0 {
		t.Errorf("%+v, %v", is, err)
	}
	earlier()
	id = a.asked(home).ID
	a.says(id, "does not have the home", "transfer abandon "+id)
	eventually(t, "the claim has stood still", func() bool { return a.givesUp(t.Context(), id) == nil }, a)
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it answers %+v, and its teller had %q", is, was.Teller.Keyring)
	}
}

// The two moments at which an import is cut off and has left something: before the keyring is in its place, which
// comes last, and once it is and nobody was told so. No teller serves by either.
const (
	beforeTheKeyring = "floor"
	afterTheKeyring  = "half"
)

// cutOff has a home be on its way to a node whose teller has been cut off in the middle of its import, then.
func cutOff(t *testing.T, bucket *replicatest.Bucket, a, b *side, home, then string) (id, teller string) {
	t.Helper()
	free := holds(bucket, puts(importKey))
	id = begins(t, a, b, home, false)
	eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
	teller = filepath.Join(b.root, "homes", home, "teller")
	if err := os.WriteFile(filepath.Join(teller, "custody-fault"), []byte(then), 0o644); err != nil {
		t.Fatal(err)
	}
	free()
	b.says(id, "`cyfr-teller import` ended with 1")
	return id, teller
}

// waits is whether the teller's folder waits for an import yet, and whether what that is of is beside it.
func waits(teller string) (is, bundled bool) {
	_, pending := os.Lstat(filepath.Join(teller, "import.json"))
	_, beside := os.Lstat(filepath.Join(filepath.Dir(teller), "import.bundle"))
	return pending == nil, beside == nil
}

// mends has nothing cut an import off any more on the node, which is stopped then.
func (s *side) mends(teller string) {
	s.Helper()
	s.stops()
	if err := os.Remove(filepath.Join(teller, "custody-fault")); err != nil {
		s.Fatal(err)
	}
}

// lastIsCutOff is a node that is put back to when the import of what opens a home was cut off, then: as the home was
// on its way, or as it was being taken away by its operator's word. The home came since and is this node's by
// its claim, and the node that sent it has nothing of it any more: so the keyring that is here is the last.
// bundled is whether the backup has what that import was of, which is kept beside the test in any case, and
// fails whether the import is cut off there each time that it is done again, until mends.
//
// Something was taken away in the home since. was is what it was before that.
func lastIsCutOff(t *testing.T, then string, left, bundled, fails bool) (b *side, id, home, teller string, was fakehome.Answer, bundle []byte) {
	t.Helper()
	bucket, a, b, home := two(t)
	is := b.sticks()
	was = a.is(host)
	id, teller = cutOff(t, bucket, a, b, home, then)
	if left {
		is.Store(true)
		b.waitsLong()
		if _, err := b.Abandon(t.Context(), id, false); err == nil || !strings.Contains(err.Error(), "its groups are there still") {
			t.Fatalf("it is told %v", err)
		}
	}
	b.stops()
	beside := filepath.Join(filepath.Dir(teller), "import.bundle")
	bundle, err := os.ReadFile(beside)
	if err == nil && !bundled {
		err = os.Remove(beside)
	}
	if err != nil {
		t.Fatal(err)
	}
	if !fails {
		b.mends(teller)
	}
	if is, there := waits(teller); !is || there != bundled || (b.keyring(home) == "") != (then == beforeTheKeyring) {
		t.Fatalf("the backup is not of an import that was cut off: it waits: %t, for what is here: %t, and has %q", is, there, b.keyring(home))
	}
	back := b.backup()
	if fails {
		b.mends(teller)
		b.starts()
	}
	if left {
		is.Store(false)
		b.again() // It would try again later and later.
		b.comes(id, store.TransferAbandoned)
		quiet(t, bucket, a, b)
		sends(t, bucket, a, b, home)
	} else {
		arrives(t, bucket, a, b, home, id, was)
	}
	a.gone(home)
	b.reduces()
	back()
	return b, id, home, teller, was, bundle
}

// The backup is from when what the home's teller keeps was coming, and that was cut off. The home came since,
// and what the backup has is the last that opens it. It has what that import was of too, so the import is done
// again by itself: a home that was on its way opens by what the object storage has of it, and one that was
// being taken away is barred, as with whole keys, and opens as its operator declares its restore.
func TestAnImportThatWasCutOffAsTheBackupWasMadeIsDoneAgain(t *testing.T) {
	t.Parallel()
	for name, one := range map[string]struct {
		then string
		left bool
	}{
		"it was on its way":                               {afterTheKeyring, false},
		"it was being taken away":                         {afterTheKeyring, true},
		"it was on its way, and had no keyring yet":       {beforeTheKeyring, false},
		"it was being taken away, and had no keyring yet": {beforeTheKeyring, true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			left := one.left
			b, id, home, teller, was, _ := lastIsCutOff(t, one.then, left, true, false)
			keyring := was.Teller.Keyring
			b.comes(id, store.TransferDone)
			if is, bundled := waits(teller); is || bundled || b.keyring(home) != keyring {
				t.Errorf("it waits: %t, for what is here: %t, and has %q", is, bundled, b.keyring(home))
			}
			if left {
				if is := b.state(home); is != store.Barred || !strings.Contains(b.why(id), "is barred until `cyfr-hostd node unbar`") {
					t.Errorf("it is %q since %q", is, b.why(id))
				}
				// It has no file of the home's here that a restore could be declared of.
				if is, err := b.Unbar(t.Context(), home); err != nil || !slices.Equal(is.Fetched, []string{home}) {
					t.Errorf("%+v, %v", is, err)
				}
			}
			// It is no restore, which would take away more: what was taken away since is, by what the object
			// storage has of the home.
			if is := b.is(host); is.Teller.Keyring != keyring || is.Authority != was.Authority+1 || b.why(id) != "" {
				t.Errorf("it answers %+v, and was %+v with %q; the transfer is over since %q", is, was, keyring, b.why(id))
			}
		})
	}
}

// The same, and what the import was of is not in the backup. The home is barred, and wherever its operator is
// told of it they read that its keyring is here and may be the last, and what has it be open: nowhere that
// nothing opens it, nor that it may be removed without that being deleted. It is not removed by one word.
// Once what it came by is here again, `node unbar` does the import, and the home opens.
func TestAKeyringThatMayBeTheLastIsToldAsThat(t *testing.T) {
	t.Parallel()
	for name, left := range map[string]bool{"it was on its way": false, "it was being taken away": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			b, id, home, teller, was, bundle := lastIsCutOff(t, afterTheKeyring, left, false, false)
			keyring := was.Teller.Keyring
			b.comes(id, store.TransferDone)
			says := func(where, said string) {
				t.Helper()
				for _, what := range []string{"the keyring of the home is here, and may be the last", "import.bundle", "`cyfr-hostd node unbar`", "`cyfr-hostd home remove` would delete that keyring"} {
					if !strings.Contains(strings.ToLower(said), strings.ToLower(what)) {
						t.Errorf("%s says %q, and nothing of %q", where, said, what)
					}
				}
				if strings.Contains(said, "nothing is here that opens") || strings.Contains(said, "nothing that opens") {
					t.Errorf("%s says %q", where, said)
				}
			}
			if is := b.state(home); is != store.Barred {
				t.Errorf("it is %q", is)
			}
			says("transfer list", b.why(id))
			_, err := b.Unbar(t.Context(), home)
			if !errors.Is(err, homes.ErrKeyless) {
				t.Fatalf("it is declared: %v", err)
			}
			says("node unbar, with its name", err.Error())
			if err := b.rows.Declared(home); err != nil { // It is held once more, as after another restore.
				t.Fatal(err)
			}
			if err := b.Node.Remove(t.Context(), home); !errors.Is(err, homes.ErrLast) {
				t.Errorf("it is removed by one word: %v", err)
			}
			if is, bundled := waits(teller); !is || bundled || b.keyring(home) != keyring {
				t.Errorf("it waits: %t, for what is here: %t, and has %q", is, bundled, b.keyring(home))
			}
			if err := os.WriteFile(filepath.Join(filepath.Dir(teller), "import.bundle"), bundle, 0o600); err != nil {
				t.Fatal(err)
			}
			if is, err := b.Unbar(t.Context(), home); err != nil || !slices.Equal(is.Fetched, []string{home}) {
				t.Errorf("%+v, %v", is, err)
			}
			if is := b.is(host); is.Teller.Keyring != keyring {
				t.Errorf("it answers %+v, and its teller had %q", is, keyring)
			}
		})
	}
}

// The same, and the import is cut off each time that it is done again, as where the disk is full. That is no
// word that nothing opens the home, and it is not settled by it: it is said that the keyring is here and may be
// the last, and it is done again until it is over.
func TestAnImportThatIsCutOffAgainIsNoWordThatNothingIsHere(t *testing.T) {
	t.Parallel()
	for name, one := range map[string]struct {
		then       string
		left, word bool
	}{
		"it was on its way":                         {then: afterTheKeyring},
		"it was being taken away":                   {then: afterTheKeyring, left: true},
		"it is not to come":                         {then: afterTheKeyring, word: true},
		"it was on its way, with no keyring yet":    {then: beforeTheKeyring},
		"it was taken away, with no keyring yet":    {then: beforeTheKeyring, left: true},
		"it is not to come, and has no keyring yet": {then: beforeTheKeyring, word: true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			left := one.left
			b, id, home, teller, was, _ := lastIsCutOff(t, one.then, left, true, true)
			keyring := was.Teller.Keyring
			const here = "the keyring of the home is here, and may be the last that opens it"
			b.says(id, here, "has not come to its end yet")
			if left {
				if _, err := b.Create(t.Context(), host); err == nil || !strings.Contains(err.Error(), here) || strings.Contains(err.Error(), "home remove") {
					t.Errorf("who makes another at its name is told %v", err)
				}
			}
			if is, bundled := waits(teller); !is || !bundled || (b.keyring(home) == "") != (one.then == beforeTheKeyring) || b.transfer(id).State.Finished() {
				t.Errorf("it waits: %t, for what is here: %t, and has %q, by %+v", is, bundled, b.keyring(home), b.transfer(id))
			}
			if one.word { // It is barred by that, and its operator is sent to `node unbar`.
				if told, err := b.Abandon(t.Context(), id, false); err != nil || told != Unread || b.state(home) != store.Barred {
					t.Errorf("it is told %q, %v, and is %q", told, err, b.state(home))
				}
				if is, err := b.Unbar(t.Context(), home); err == nil || !strings.Contains(err.Error(), here) || is.Declared != nil || is.Fetched != nil {
					t.Errorf("%+v, %v", is, err)
				}
				if err := b.Node.Remove(t.Context(), home); !errors.Is(err, homes.ErrLast) {
					t.Errorf("it is removed by one word: %v", err)
				}
			}
			b.mends(teller)
			b.starts()
			b.comes(id, store.TransferDone)
			if left || one.word {
				if is, err := b.Unbar(t.Context(), home); err != nil || !slices.Equal(is.Fetched, []string{home}) {
					t.Errorf("%+v, %v", is, err)
				}
			}
			if is := b.is(host); is.Teller.Keyring != keyring {
				t.Errorf("it answers %+v, and its teller had %q", is, keyring)
			}
		})
	}
}

// What an import is of is beside the teller's folder from before the teller is handed it until that has said
// that all is there. A backup that has the one has the other, and nobody but the machine's own user reads it.
func TestWhatAnImportIsOfIsBesideItUntilItIsOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	id, teller := cutOff(t, bucket, a, b, home, afterTheKeyring)
	if is, bundled := waits(teller); !is || !bundled {
		t.Errorf("it waits: %t, for what is here: %t", is, bundled)
	}
	rows, err := b.rows.Homes()
	if err != nil {
		t.Fatal(err)
	}
	part, err := b.host.Part(t.Context(), rows[0])
	if about, unread := os.Lstat(part.Bundle); err != nil || unread != nil || about.Mode() != 0o600 || filepath.Dir(part.Bundle) != filepath.Dir(teller) {
		t.Errorf("a snapshot is made of %+v, %v: %v, %v", part, err, about, unread)
	}
	if err := os.Remove(filepath.Join(teller, "custody-fault")); err != nil {
		t.Fatal(err)
	}
	arrives(t, bucket, a, b, home, id, was)
	if part, err := b.host.Part(t.Context(), rows[0]); err != nil || part.Bundle != "" {
		t.Errorf("once it is over a snapshot is made of %+v, %v", part, err)
	}
}

// The node that sent the home let it go, and ended before it took back what it had sent: that and the key to it
// are the last that opens the home. The one that it came to is put back to when it had made that key, whether
// its row knew the key by then or not. The home opens there again by the two. While the node that sent it is
// not heard there it waits for that, and nothing that is there goes. If its operator has it not come, it is
// barred with the two taken in, and opens by `node unbar`.
func TestTheLastIsTheKeyAndWhatWasSentToIt(t *testing.T) {
	t.Parallel()
	for name, one := range map[string]struct{ forgets, word, unheard bool }{
		"the row knows the key":              {},
		"the row does not know the key":      {forgets: true},
		"the other is not heard":             {unheard: true},
		"it is not to come":                  {word: true},
		"it is not to come, by a key it had": {forgets: true, word: true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			free := holds(bucket, puts(importKey))
			id := begins(t, a, b, home, false)
			eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
			back := b.backup()
			free()
			holds(bucket, func(method, key string, _ []byte) bool {
				return method == http.MethodDelete && strings.HasSuffix(key, "/"+bundle)
			})
			b.comes(id, store.TransferDone)
			b.is(host)
			eventually(t, "the other has let it go", func() bool { return a.state(home) == "" }, a, b)
			a.stops()
			if one.word { // It would go on by itself, but for a node that stands by for it.
				b.stops()
				claim := claimOf(t, bucket, home)
				claim.Standby = strings.Repeat("0c", 16)
				restores(t, bucket, claim)
			}
			if one.forgets { // The backup has the folder from a moment after hostd.db.
				b.otherwise = func(hostd *sql.DB) error {
					_, err := hostd.Exec("UPDATE transfers SET kid = '' WHERE id = ?", id)
					return err
				}
			}
			if one.unheard {
				b.wraps = func(rows Rows) Rows { return deaf{rows} }
			}
			back()
			switch {
			case one.unheard:
				b.says(id, "What was sent of it is there still", "is not heard here", "node trust")
				if _, err := b.Abandon(t.Context(), id, true); err == nil || !strings.Contains(err.Error(), "may be the last that opens it") {
					t.Errorf("it is told %v", err)
				}
				if is, _ := waits(filepath.Join(b.root, "homes", home, "teller")); !is || b.state(home) != store.Moving {
					t.Errorf("the key is there: %t, and it is %q", is, b.state(home))
				}
				b.wraps = nil
				b.again()
			case one.word:
				b.says(id, "stands by")
				if told, err := b.Abandon(t.Context(), id, false); err != nil || told != IsBarred {
					t.Fatalf("it is told %q, %v", told, err)
				}
				if is, err := b.Unbar(t.Context(), home); err != nil || !slices.Equal(is.Fetched, []string{home}) {
					t.Errorf("%+v, %v", is, err)
				}
			}
			b.comes(id, store.TransferDone)
			if is := b.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it answers %+v, and its teller had %q", is, was.Teller.Keyring)
			}
		})
	}
}

// deaf are the rows of a node that hears no other.
type deaf struct{ Rows }

func (deaf) Trusted(string) (ed25519.PublicKey, error) { return nil, store.ErrUntrusted }

// The node that sends a home is put back while the claim does not offer it yet, and has the home stay: by its
// last opening then, which is an earlier one than what it had sent is of. That is no word that it has what was
// sent. The key to that stays, at the node that it was sent to, until the other has had the home open by a
// later opening.
func TestAnEarlierOpeningIsNoWordThatWhatWasSentIsThere(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	back := a.backup()
	for range 2 {
		a.is(host)
		a.again()
	}
	free := holds(bucket, offers)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferShipped)
	eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
	back()
	free()
	b.says(id, "nothing of it is deleted", "what is there of the home is of opening")
	if is, _ := waits(filepath.Join(b.root, "homes", home, "teller")); !is || b.state(home) != store.Moving {
		t.Errorf("the key is there: %t, and it is %q", is, b.state(home))
	}
	a.is(host)
	b.again() // It asks anew.
	b.comes(id, store.TransferAbandoned)
	b.gone(home)
}

// jammed is a machine on which nothing of a home goes for as long as it is so: that ends before the first
// file does.
type jammed struct {
	homes.Machine
	is *atomic.Bool
}

func (s jammed) Unmake(ctx context.Context, row store.Home, disks bool) error {
	if s.is.Load() {
		return errors.New("its groups are there still")
	}
	return s.Machine.Unmake(ctx, row, disks)
}

func (s *side) sticks() (is *atomic.Bool) {
	is = new(atomic.Bool)
	s.change = func(config *homes.Config, h *homes.Host) { config.Machine = jammed{h, is} }
	s.again()
	return is
}

// A home is not to come to the node, by its operator's word, and nothing of what is there of it can go
// yet. It goes once it can, by a node that was started anew too, and also where nothing is left of what was
// said. What the other node had sent stays until this one has heard that it has the home, however long that
// cannot be written.
func TestAHomeThatIsNotToComeGoesOnceItCan(t *testing.T) {
	t.Parallel()
	owns := func(b *side) func(method, key string, text []byte) bool {
		return func(method, key string, text []byte) bool {
			return method == http.MethodPut && strings.HasSuffix(key, "/claim") && bytes.Contains(text, []byte(`"owner":"`+b.key.ID()))
		}
	}
	for state, held := range map[store.TransferState]func(b *side) func(method, key string, text []byte) bool{
		store.TransferPreparing: func(*side) func(method, key string, text []byte) bool { return puts(bundle) },
		store.TransferHandedOff: owns,
	} {
		t.Run(string(state), func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			is, was := b.sticks(), a.is(host)
			held := held(b)
			free := holds(bucket, func(method, key string, text []byte) bool {
				return held(method, key, text) || puts(abandon)(method, key, text)
			})
			id := begins(t, a, b, home, false)
			eventually(t, "it is "+string(state), func() bool { row := b.transfer(id); return row.State == state && row.KID != "" }, a, b)
			is.Store(true)
			b.waitsLong()
			if _, err := b.Abandon(t.Context(), id, false); err == nil || !strings.Contains(err.Error(), "its groups are there still") {
				t.Fatalf("it is told %v", err)
			}
			a.comes(id, store.TransferAbandoned)
			if state == store.TransferHandedOff {
				looked := a.looked.Load()
				eventually(t, "the other node has looked, and looked again", func() bool { return a.looked.Load() >= looked+3 }, a, b)
				if bucket.Get("group/transfers/"+id+"/"+bundle) == nil {
					t.Errorf("what was sent is gone: there is %v", lettersIn(bucket))
				}
			} else {
				eventually(t, "nothing that was said of it is left", func() bool {
					return !slices.ContainsFunc(lettersIn(bucket), func(key string) bool { return strings.Contains(key, "/"+id+"/") })
				}, a, b)
			}
			free()
			is.Store(false)
			b.again() // It would try again later and later.
			b.comes(id, store.TransferAbandoned)
			b.gone(home)
			quiet(t, bucket, a, b)
			if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it answers %+v, and its teller had %q", is, was.Teller.Keyring)
			}
			sends(t, bucket, a, b, home)
		})
	}
}

// The backup is from when what was here of the home was being taken away, and nothing of it had gone
// yet: it had gone to another node, or did not come here. The home came since, and is this node's by its
// claim. What opens it is here by the backup, and is the last. It is barred, and opens by a restore. No
// home is made at its name in its place.
func TestAHomeThatCameBackSinceItWasBeingTakenAwayIsBarred(t *testing.T) {
	t.Parallel()
	// One that did not come had begun to open by then, and its file was fetched for that or was not yet.
	for name, one := range map[string]struct{ went, file bool }{"it had gone": {true, true}, "it had not come": {false, false}, "it had not come, and its file had": {false, true}} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			went := one.went
			bucket, a, b, home := two(t)
			it := map[bool]*side{true: a, false: b}[went]
			is := it.sticks()
			was := a.is(host)
			if went {
				is.Store(true)
				begins(t, a, b, home, false)
			} else {
				free := holds(bucket, func(method, key string, text []byte) bool {
					return method == http.MethodPut && strings.HasSuffix(key, "/claim") && bytes.Contains(text, []byte(`"owner":"`+b.key.ID()))
				})
				id := begins(t, a, b, home, false)
				b.comes(id, store.TransferHandedOff) // Its teller has all that it was sent by then.
				if one.file {
					eventually(t, "its file is fetched", func() bool { return !b.host.Lacks(store.Home{Folder: filepath.Join(b.root, "homes", home)}) }, b)
				}
				is.Store(true)
				b.waitsLong()
				if _, err := b.Abandon(t.Context(), id, false); err == nil || !strings.Contains(err.Error(), "its groups are there still") {
					t.Fatalf("it is told %v", err)
				}
				free()
			}
			left := func() bool {
				rows, err := it.rows.Homes()
				return err != nil || slices.ContainsFunc(rows, func(row store.Home) bool { return row.ID == home && row.State == store.Removed })
			}
			eventually(t, "it is being taken away", left, a, b)
			it.stops()
			if file := filepath.Join(it.root, "homes", home, "home", "home.db"); !one.file {
				if err := os.Remove(file); err != nil && !errors.Is(err, fs.ErrNotExist) {
					t.Fatal(err)
				}
			}
			back := it.backup()
			is.Store(false)
			it.again() // It would try again later and later.
			eventually(t, "it is all gone", func() bool { return !left() }, a, b)
			quiet(t, bucket, a, b)
			if went {
				b.is(host)
				sends(t, bucket, b, a, home)
			} else {
				sends(t, bucket, a, b, home)
			}
			back()
			eventually(t, "it is barred", func() bool { return it.state(home) == store.Barred }, it)
			if _, err := it.Create(t.Context(), host); err == nil {
				t.Error("another home is made at its name")
			}
			// Without a file here there is nothing that a restore could be declared of.
			if is, err := it.Unbar(t.Context(), home); err != nil || len(is.Declared) != map[bool]int{true: 1}[one.file] || len(is.Fetched) != map[bool]int{false: 1}[one.file] {
				t.Errorf("%+v, %v", is, err)
			}
			if is := it.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it answers %+v, and its teller had %q", is, was.Teller.Keyring)
			}
		})
	}
}

// asked is the transfer of the home that has the other node be asked whether it has it.
func (s *side) asked(home string) (is store.Transfer) {
	s.Helper()
	eventually(s.T, "the node that has the home by its claim is asked", func() bool {
		all, err := s.rows.Transfers()
		if err != nil {
			s.Fatal(err)
		}
		i := slices.IndexFunc(all, func(row store.Transfer) bool {
			return row.Home == home && row.State == store.TransferClaimed && row.Claimed == 0
		})
		if i < 0 {
			return false
		}
		// It is in hostd.db a moment before this node goes on with it.
		is = all[i]
		s.Transfers.mu.Lock()
		defer s.Transfers.mu.Unlock()
		return s.under[is.ID] != nil
	}, s)
	return is
}

// The backup is from before the home was kept in the object storage at all. It was since, and went
// to another node: its row here says neither. So the claim says whose it is before anything is
// declared, and the home is let go of, or is had back where the other node was put back too.
func TestLine16AHomeThatIsInTheStorageSinceTheBackup(t *testing.T) {
	t.Parallel()
	for name, both := range map[string]bool{"the other node has it": false, "that one was put back too": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			const name = "other.example"
			_, a, b, _ := two(t)
			home, err := a.Create(t.Context(), name)
			if err != nil {
				t.Fatal(err)
			}
			was := a.is(name)
			backB, back := b.backup(), a.backup()
			if err := a.Replicate(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferDone)
			b.comes(id, store.TransferDone)
			if both {
				backB()
			}
			back()
			if is, err := a.asks(name, "/"); err == nil {
				t.Errorf("it is open here too, as %+v", is)
			}
			if !both {
				eventually(t, "it is let go of", func() bool { return a.state(home) == "" }, a)
				if is := b.is(name); is.Teller.Keyring != was.Teller.Keyring {
					t.Errorf("it answers %+v where it is", is)
				}
				return
			}
			next := a.asked(home)
			a.says(next.ID, "says that it does not have the home", "transfer abandon "+next.ID)
			if told, err := a.Abandon(t.Context(), next.ID, false); err != nil || told != Stays {
				t.Errorf("it is told %q, %v", told, err)
			}
			if is := a.is(name); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it answers %+v", is)
			}
			if is, err := b.asks(name, "/"); err == nil {
				t.Errorf("it is open there too, as %+v", is)
			}
		})
	}
}

// The transfer that the backup has came to nothing since, and the home went by a later one. What
// the other node said of the first is no answer to whether it has the home.
func TestWhatWasRefusedBeforeIsNoAnswer(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(bundle))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	b.comes(id, store.TransferPreparing)
	back := a.backup()
	if told, err := b.Abandon(t.Context(), id, true); err != nil || told != NotHere {
		t.Fatalf("it is told %q, %v", told, err)
	}
	no := bucket.Get("group/transfers/" + id + "/" + refused)
	free()
	a.comes(id, store.TransferAbandoned)
	quiet(t, bucket, a, b)
	arrives(t, bucket, a, b, home, begins(t, a, b, home, false), was)
	bucket.Put("group/transfers/"+id+"/"+refused, no)
	claim := claimOf(t, bucket, home)
	back()
	a.lets(home)
	if is := claimOf(t, bucket, home); is.Owner != b.key.ID() || is.OfferedTo != "" || is.Generation < claim.Generation {
		t.Errorf("its claim is %+v, after %+v", is, claim)
	}
	b.is(host)
}

// A node says that it has nothing of a home, and has it again before anybody acts on that, as
// where a later backup is put back. What it says is another then.
func TestWhatANodeSaysOfAHomeIsWhatIsSoNow(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	backA, before := a.backup(), b.backup()
	id := begins(t, a, b, home, false)
	arrives(t, bucket, a, b, home, id, was)
	later := b.backup()
	before()
	backA()
	next := a.asked(home)
	a.says(next.ID, "says that it does not have the home")
	later()
	a.lets(home)
	b.is(host)
}

// The home was handed over as this node was put back, so its restore was declared. The other node
// took it then, and was put back to before that. What was declared is not in the way of the home
// that comes back, which opens by what the object storage has.
func TestARestoreThatWasDeclaredIsNotInTheWay(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	before := b.backup()
	free := holds(bucket, points["shipped"].refuses)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferShipped)
	back := a.backup()
	free()
	free = holds(bucket, puts(handedOff))
	a.comes(id, store.TransferHandedOff)
	eventually(t, "it is signed over", func() bool { return a.signed(home).To != "" }, a)
	back()
	declared := filepath.Join(a.root, "homes", home, "home", "declared")
	if _, err := os.Stat(declared); err != nil {
		t.Fatalf("no restore of it is declared: %v", err)
	}
	free()
	// It has yet to say so, to what it is asked.
	free = holds(bucket, func(method, key string, text []byte) bool {
		return puts(claimed)(method, key, text) || puts(routed)(method, key, text)
	})
	b.comes(id, store.TransferClaimed)
	b.stops()
	free()
	before()
	a.says(id, "says that it does not have the home", "transfer abandon "+id)
	if told, err := a.Abandon(t.Context(), id, false); err != nil || told != Stays {
		t.Errorf("it is told %q, %v", told, err)
	}
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring || is.Generation <= was.Generation {
		t.Errorf("it answers %+v, after %+v", is, was)
	}
}

// The first node that the home is offered to does not take it, and it goes to another before it was
// open again. Whoever keeps something of it heeds the one that has it, and nobody who never had.
func TestAHomeThatWasDeclinedIsSignedOverToTheNext(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	c := third(t, bucket, a, b)
	was := a.is(host)
	free := holds(bucket, points["handed over"].refuses)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferHandedOff)
	eventually(t, "it is signed over", func() bool { return a.signed(home).To == b.key.ID() }, a)
	if told, err := b.Abandon(t.Context(), id, true); err != nil || told != NotHere {
		t.Fatalf("it is told %q, %v", told, err)
	}
	free()
	a.comes(id, store.TransferAbandoned)
	if is := a.signed(home); is.To != "" {
		t.Errorf("it stays, and is signed over as %+v", is)
	}
	next := begins(t, a, c, home, false)
	a.comes(next, store.TransferDone)
	if is := c.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it answers %+v", is)
	}
	shown, err := a.book.Handovers(t.Context(), home)
	if err != nil {
		t.Fatal(err)
	}
	k := third(t, bucket, a, b, c)
	if err := k.rows.Heed(store.Credential{Home: home, Node: k.key.ID(), By: a.key.ID(), Epoch: 1, Live: true, Opening: 1}, a.key.Public(), false, nil); err != nil {
		t.Fatal(err)
	}
	if err := k.rows.Whose(home, k.key.ID(), c.key.ID(), true, shown); err != nil {
		t.Errorf("the one that has it: %v", err)
	}
	if err := k.rows.Whose(home, k.key.ID(), b.key.ID(), true, shown); !errors.As(err, new(*store.Elses)) {
		t.Errorf("the one that never had it: %v", err)
	}
}

// A node finds a transfer that it is to have begun, of a home of which it has nothing, and that is
// another's by its claim. It has nobody to ask: that is over, and the node that it was to go to
// hears so.
func TestATransferOfAHomeThatIsNotHereIsOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	c := third(t, bucket, a, b)
	id := drawn()
	speaks(t, bucket, c, b.key.ID(), id, prepare, said{Home: home, Host: host})
	c.comes(id, store.TransferAbandoned)
	if is := c.why(id); !strings.Contains(is, "nothing of the home is here") {
		t.Errorf("it is over since %q", is)
	}
	eventually(t, "it is over there", func() bool { return b.transfer(id).State == store.TransferAbandoned }, b)
	if all, err := c.rows.Transfers(); err != nil || len(all) != 1 {
		t.Errorf("there is %+v, %v", all, err)
	}
	a.is(host)
}
