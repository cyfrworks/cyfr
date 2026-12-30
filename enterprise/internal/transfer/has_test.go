// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"context"
	"errors"
	"net/http"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// These hold a node to the one rule of has.go, against whoever says, signs or writes what is not
// so any more, or never was.

// keyring is what the secret of the home's teller on this node is known by, or nothing.
func (s *side) keyring(home string) string {
	return fakehome.Keyring(filepath.Join(s.root, "homes", home, "teller"))
}

// voice is how somebody who has the node's key speaks by the bucket, whatever the node does.
func (s *side) voice() *letters.Box {
	return &letters.Box{Key: s.key, Trusted: s.rows.Trusted, Kept: s.host.Group.(*replica.Group).Letters(replica.Transfers), Of: "transfer", Log: s.Transfers.Log}
}

// names has the home be the node's by its claim, as a takeover leaves it, or somebody who has the
// key of the bucket.
func names(t *testing.T, bucket *replicatest.Bucket, home string, node *side) {
	t.Helper()
	claim := claimOf(t, bucket, home)
	claim.Owner, claim.OfferedTo, claim.Generation, claim.Write = node.key.ID(), "", claim.Generation+1, "x"+claim.Write[1:]
	restores(t, bucket, claim)
}

// The home went to another node and came back, and somebody who has the bucket's key alone kept
// what was said and signed then. This node is put back to before all of it, and they put it there
// again, with a claim that names the other. That one is honest, and has nothing of the home.
func TestWhoeverHasTheBucketAloneHasNothingDeleted(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	back := a.backup()
	var mu sync.Mutex
	kept := map[string][]byte{}
	bucket.Sees(func(key string, text []byte) {
		mu.Lock()
		defer mu.Unlock()
		if strings.HasPrefix(key, "group/transfers/") {
			kept[key] = slices.Clone(text)
		}
	})
	id := begins(t, a, b, home, false)
	arrives(t, bucket, a, b, home, id, was)
	page := bucket.Get("group/places/" + home)
	bucket.Sees(nil)
	sends(t, bucket, b, a, home)
	quiet(t, bucket, a, b)
	a.is(host)
	a.stops()
	bucket.Put("group/places/"+home, page)
	names(t, bucket, home, b)
	mu.Lock()
	for key, text := range kept {
		if strings.HasPrefix(key, "group/transfers/"+id+"/") {
			bucket.Put(key, text)
		}
	}
	mu.Unlock()
	back()
	next := a.asked(home)
	a.says(next.ID, "says that it does not have the home", "transfer abandon "+next.ID)
	if a.keyring(home) != was.Teller.Keyring {
		t.Fatal("what opens the home is deleted")
	}
	if told, err := a.Abandon(t.Context(), next.ID, false); err != nil || told != Stays {
		t.Errorf("it is told %q, %v", told, err)
	}
	a.is(host)
}

// A home went to a third node and came back. A trusted node that never had it writes the claim as
// its own, puts back what this one signed for the third, says that it lacks the home, and then
// that it has it. Nothing was put back on any node.
func TestWhatWasSignedInAnEarlierStayDeletesNothing(t *testing.T) {
	t.Parallel()
	for name, old := range map[string]bool{"what is signed is as it is": false, "it is as it was then": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			c := third(t, bucket, a, b)
			was := a.is(host)
			sends(t, bucket, a, c, home)
			page := bucket.Get("group/places/" + home)
			sends(t, bucket, c, a, home)
			quiet(t, bucket, a, b, c)
			a.is(host)
			a.again()
			b.Transfers.Stop() // What it says from here on is a liar's.
			if old {
				bucket.Put("group/places/"+home, page)
			}
			names(t, bucket, home, b)
			if err := b.voice().Say(t.Context(), a.key.ID(), newID(), missing, said{Home: home}); err != nil {
				t.Fatal(err)
			}
			row := a.asked(home)
			id := ""
			eventually(t, "it is asked", func() bool {
				a.Transfers.mu.Lock()
				defer a.Transfers.mu.Unlock()
				if one := a.under[row.ID]; one != nil && one.asked.said {
					id = one.asked.id
				}
				return id != ""
			}, a)
			if err := b.voice().Say(t.Context(), a.key.ID(), id, routed, said{Home: home, Host: host, Generation: 99}); err != nil {
				t.Fatal(err)
			}
			eventually(t, "it is over", func() bool { return a.transfer(row.ID).State.Finished() }, a)
			if is := a.state(home); is != store.Barred || a.keyring(home) != was.Teller.Keyring {
				t.Errorf("it is %s, and what opens it is %q", is, a.keyring(home))
			}
		})
	}
}

// The other node said that it has nothing of the home, and has it again since, by a later backup,
// and open. What it said stands yet, since nobody has started that cyfr-hostd again. This one's
// operator types what they were told to: the home is not taken from a node that is at work on it.
func TestAHomeIsNotTakenFromANodeThatHasItOpen(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	backA, earlier := a.backup(), b.backup()
	arrives(t, bucket, a, b, home, begins(t, a, b, home, false), was)
	b.stops()
	later := t.TempDir()
	isAs(t, b.root, later)
	b.starts()
	earlier()
	backA()
	next := a.asked(home)
	a.says(next.ID, "says that it does not have the home")
	b.stops()
	isAs(t, later, b.root)
	b.waits = true
	b.starts()
	b.unbars()
	b.is(host)
	if told, err := a.Abandon(t.Context(), next.ID, true); err != nil || told != NotOurs {
		t.Errorf("it is told %q, %v", told, err)
	}
	b.is(host)
	if is, err := a.asks(host, "/"); err == nil {
		t.Errorf("it is open here too, as %+v", is)
	}
	if is := a.state(home); is != store.Barred || a.keyring(home) != was.Teller.Keyring {
		t.Errorf("it is %s, and what opens it is %q", is, a.keyring(home))
	}
	if claim := claimOf(t, bucket, home); claim.Owner != b.key.ID() || claim.OfferedTo != "" {
		t.Errorf("its claim is %+v", claim)
	}
	// Once it is closed there for good, it is asked for again, and is had.
	b.stops()
	if err := a.Ask(home); err != nil {
		t.Fatal(err)
	}
	next = a.asked(home)
	if told, err := a.Abandon(t.Context(), next.ID, true); err != nil || told != Taken {
		t.Errorf("it is told %q, %v", told, err)
	}
	a.is(host)
	b.starts()
	b.refuses("the other has it by its claim")
}

// A node says that it has nothing of a home which is closed here, and nothing more after that: it
// is gone, or does not trust this one. The question that it does not answer can be ended, and what
// is here be removed, and that node be trusted no more: whether the home is taken by that, or
// somebody is at work on it.
func TestAQuestionThatNobodyAnswersCanBeEnded(t *testing.T) {
	t.Parallel()
	for name, works := range map[string]bool{"its claim stands still": false, "somebody is at work on the home": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			a.is(host)
			a.again()
			names(t, bucket, home, b)
			b.Transfers.Stop()
			if err := b.voice().Say(t.Context(), a.key.ID(), newID(), missing, said{Home: home}); err != nil {
				t.Fatal(err)
			}
			row := a.asked(home)
			a.says(row.ID, "it waits for the node "+b.key.ID(), "transfer abandon "+row.ID, "gone for good", "must not come back")
			if works {
				ctx, done := context.WithCancel(t.Context())
				defer done()
				go func() {
					for ctx.Err() == nil {
						claim := claimOf(t, bucket, home)
						claim.Write = newID()
						restores(t, bucket, claim)
						time.Sleep(renewsEach)
					}
				}()
			}
			if !works {
				_, err := a.Abandon(t.Context(), row.ID, false)
				if takes := new(Takes); !errors.As(err, &takes) || strings.Contains(err.Error(), "home remove") || a.state(home) != store.Moving {
					t.Errorf("it is told %v, and the home is %s", err, a.state(home))
				}
			}
			// Of a home that somebody is at work on nothing is taken, whatever is meant.
			told, err := a.Abandon(t.Context(), row.ID, !works)
			if want := map[bool]string{false: Taken, true: NotOurs}[works]; err != nil || told != want {
				t.Errorf("it is told %q, %v", told, err)
			}
			if !works {
				a.is(host)
			} else if is := a.state(home); is != store.Barred {
				t.Errorf("it is %s", is)
			}
			if err := a.Remove(t.Context(), home); err != nil {
				t.Error(err)
			}
			if err := a.rows.Untrust(b.key.ID()); err != nil {
				t.Error(err)
			}
		})
	}
}

// This node takes a home from one that does not answer, and it does not open here. That one is there
// again, and has all that it had. The home is this node's to open by then, and nothing of it is
// deleted here for what the other has. It opens as soon as it can.
func TestAHomeThatWasTakenAndDidNotOpenIsThisNodesStill(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	back := a.backup()
	arrives(t, bucket, a, b, home, begins(t, a, b, home, false), was)
	b.stops()
	back()
	next := a.asked(home)
	free := holds(bucket, func(method, key string, _ []byte) bool {
		return method == "GET" && strings.HasPrefix(key, "homes/"+home+"/") && !strings.HasSuffix(key, "/claim")
	})
	if told, err := a.Abandon(t.Context(), next.ID, true); err == nil || !strings.Contains(err.Error(), "It is barred here") {
		t.Fatalf("it is told %q, %v", told, err)
	}
	if claim := claimOf(t, bucket, home); a.state(home) != store.Barred || claim.OfferedTo != a.key.ID() {
		t.Fatalf("it is %s, by %+v", a.state(home), claim)
	}
	free()
	b.starts()
	b.refuses("it is offered to the other")
	if err := a.Ask(home); err != nil {
		t.Fatal(err)
	}
	next = a.asked(home)
	a.says(next.ID, "this node's to open by its claim", "transfer abandon "+next.ID)
	if a.keyring(home) != was.Teller.Keyring {
		t.Fatal("what opens it is deleted")
	}
	if told, err := a.Abandon(t.Context(), next.ID, true); err != nil {
		t.Errorf("it is told %q, %v", told, err)
	}
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it answers %+v", is)
	}
	b.refuses("it is the other's")
}

// Another node took a home from this one, which did not answer, and is gone for good before the home
// was open there. It is offered to that one by its claim, and this node has all that opens it: its
// operator has it be asked for, and has it stay.
func TestAHomeThatWasTakenByANodeThatIsGoneStays(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	a.stops()
	claim := claimOf(t, bucket, home)
	claim.OfferedTo, claim.Write = b.key.ID(), newID()
	restores(t, bucket, claim)
	b.stops()
	a.starts()
	a.refuses("it is offered to the other")
	if is, err := a.Unbar(t.Context(), home); err != nil || len(is.Elsewhere) != 1 {
		t.Fatalf("%+v, %v", is, err)
	}
	if err := a.Ask(home); err != nil {
		t.Fatal(err)
	}
	all, err := a.rows.Transfers()
	if err != nil || len(all) != 1 || all[0].To != b.key.ID() {
		t.Fatalf("%+v, %v", all, err)
	}
	a.says(all[0].ID, "transfer abandon "+all[0].ID)
	if told, err := a.Abandon(t.Context(), all[0].ID, true); err != nil || told != Stays {
		t.Errorf("it is told %q, %v", told, err)
	}
	if a.state(home) == store.Barred {
		a.unbars()
	}
	// Nobody has it open by itself that was refused before.
	if err := a.Open(t.Context(), home); err != nil {
		t.Error(err)
	}
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it answers %+v", is)
	}
}

// Nothing here opens the home of which another node says that it lacks it: nothing is taken, or
// the home would open nowhere any more, also where a third has all that opens it.
func TestAHomeIsNotTakenByWhoCannotOpenIt(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(bundle))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
	back := b.backup()
	free()
	arrives(t, bucket, a, b, home, id, was)
	quiet(t, bucket, a, b)
	c := third(t, bucket, a, b)
	c.Transfers.Stop()
	b.stops()
	names(t, bucket, home, c)
	back()
	b.says(id, "transfer abandon "+id)
	if told, err := b.Abandon(t.Context(), id, true); err != nil || told != NotHere {
		t.Errorf("it is told %q, %v", told, err)
	}
	if claim := claimOf(t, bucket, home); claim.Owner != c.key.ID() || claim.OfferedTo != "" {
		t.Errorf("its claim is %+v", claim)
	}
}

// Of two homes that are on the wrong one of the two nodes, the claim of the one does not read. The
// other is told of, and the first is once it reads.
func TestOneClaimThatDoesNotReadHoldsUpNoOther(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	other := a.makes("other.example")
	if _, err := a.asks("other.example", "/"); err != nil {
		t.Fatal(err)
	}
	back := b.backup()
	for _, id := range []string{home, other} {
		one := begins(t, a, b, id, false)
		a.comes(one, store.TransferDone)
		b.comes(one, store.TransferDone)
	}
	a.stops() // It would take away what it is told.
	b.stops()
	first := min(home, other)
	text := bucket.Get("group/homes/" + first + "/claim")
	bucket.Put("group/homes/"+first+"/claim", []byte("{}"))
	told := func() (homes []string) {
		for _, key := range lettersIn(bucket) {
			if strings.HasSuffix(key, "/"+missing) {
				homes = append(homes, heard(t, bucket.Get(key)).Home)
			}
		}
		slices.Sort(homes)
		return homes
	}
	back()
	eventually(t, "the other is told of", func() bool { return slices.Equal(told(), []string{max(home, other)}) }, b)
	time.Sleep(5 * b.Listens)
	if is, err := b.rows.Misses(); err != nil || !is || len(told()) != 1 {
		t.Errorf("it is looked for still: %t, %v, and told of %v", is, err, told())
	}
	bucket.Put("group/homes/"+first+"/claim", text)
	eventually(t, "both are told of", func() bool { return slices.Equal(told(), []string{first, max(home, other)}) }, b)
	eventually(t, "it has looked", func() bool { is, err := b.rows.Misses(); return err == nil && !is }, b)
}

// This node made the home and handed it over since its backup, while the other was off for a moment.
// It is put back, and has nothing of the home: what it sent is all that opens it, with the key that
// the other made. That stays until that one has the home, also where this node's operator ends the
// transfer here.
func TestWhatWasSentStaysUntilTheOtherHasTheHome(t *testing.T) {
	t.Parallel()
	for name, ends := range map[string]bool{"by itself": false, "its operator ends the transfer": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b := none(t)
			back := a.backup()
			home := a.makes(host)
			was := a.is(host)
			free := holds(bucket, points["draining"].refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferDraining)
			eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
			b.stops()
			free()
			a.comes(id, store.TransferHandedOff)
			eventually(t, "it is said", func() bool { return bucket.Get("group/transfers/"+id+"/"+handedOff) != nil }, a)
			back()
			a.says(id, "offered to the node "+b.key.ID(), "Nothing of the home is here", "transfer abandon "+id)
			if ends {
				if told, err := a.Abandon(t.Context(), id, true); err != nil || told != Nowhere {
					t.Errorf("it is told %q, %v", told, err)
				}
				if err := a.rows.Untrust(b.key.ID()); err != nil {
					t.Error(err)
				}
			}
			if bucket.Get("group/transfers/"+id+"/"+bundle) == nil {
				t.Fatal("what was sent is deleted")
			}
			b.starts()
			b.comes(id, store.TransferDone)
			if is := b.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it is another home: %+v", is.Teller)
			}
			if !ends {
				a.comes(id, store.TransferDone)
				quiet(t, bucket, a, b)
			}
		})
	}
}

// The home went to another node, which has it and said so while this one was off. Its operator saw
// that it was done, and trusts this node no more: what this one asks is not heard there. It says what
// may be so. Its operator has what is here be deleted, and the home stays where it is, open or not.
func TestWhatIsHereOfAHomeThatWentGoesByItsOperatorsWord(t *testing.T) {
	t.Parallel()
	for name, asleep := range map[string]bool{"it is open there": false, "it is closed there": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			free := holds(bucket, puts(claimed))
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferHandedOff)
			b.comes(id, store.TransferClaimed)
			a.stops()
			free()
			b.comes(id, store.TransferDone)
			if err := b.rows.Untrust(a.key.ID()); err != nil {
				t.Fatal(err)
			}
			if asleep {
				if err := b.Node.Close(t.Context(), home); err != nil {
					t.Fatal(err)
				}
			}
			a.starts()
			a.says(id, "it waits for the node "+b.key.ID(), "may not trust this one", "node trust", "home remove "+home, "gone for good")
			if a.keyring(home) != was.Teller.Keyring {
				t.Fatal("what opens the home is deleted, and nobody said that it is there")
			}
			if asleep {
				// To end the transfer would take the home from the node that has it.
				_, err := a.Abandon(t.Context(), id, false)
				if takes := new(Takes); !errors.As(err, &takes) || takes.Node != b.key.ID() || !strings.Contains(err.Error(), "home remove "+home) {
					t.Errorf("it is told %v", err)
				}
				if is := claimOf(t, bucket, home); is.Owner != b.key.ID() || is.OfferedTo != "" || a.state(home) != store.Moving {
					t.Errorf("its claim is %+v, and it is %s here", is, a.state(home))
				}
			}
			if at, err := a.Removes(t.Context(), home); err != nil || at != b.key.ID() {
				t.Errorf("it is on %q, %v", at, err)
			}
			a.gone(home)
			a.comes(id, store.TransferDone)
			if err := a.rows.Untrust(b.key.ID()); err != nil {
				t.Error(err)
			}
			if is := b.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it is another home: %+v", is.Teller)
			}
			quiet(t, bucket, a, b)
		})
	}
}

// A home is not deleted here by its operator's word in the place of another node's where that one has
// not had it open: it was handed over, and not taken yet, or this node signed it over to nobody.
func TestAHomeThatHasNotBeenOpenElsewhereIsNotRemovedOnItsWay(t *testing.T) {
	t.Parallel()
	refuses := func(t *testing.T, a *side, home string, was fakehome.Answer) {
		t.Helper()
		if at, err := a.Removes(t.Context(), home); err != nil || at != "" {
			t.Errorf("it is on %q, %v", at, err)
		}
		if err := a.Node.Remove(t.Context(), home); err == nil || !strings.Contains(err.Error(), "transfer list") {
			t.Errorf("it is removed: %v", err)
		}
		if a.state(home) != store.Moving || a.keyring(home) != was.Teller.Keyring {
			t.Errorf("it is %s, and what opens it is %q", a.state(home), a.keyring(home))
		}
	}
	t.Run("it was not taken yet", func(t *testing.T) {
		t.Parallel()
		bucket, a, b, home := two(t)
		was := a.is(host)
		free := holds(bucket, points["handed over"].refuses)
		id := begins(t, a, b, home, false)
		a.comes(id, store.TransferHandedOff)
		refuses(t, a, home, was)
		free()
		arrives(t, bucket, a, b, home, id, was)
	})
	t.Run("its claim is from before it went", func(t *testing.T) {
		t.Parallel()
		bucket, a, b, home := two(t)
		was, old := a.is(host), claimOf(t, bucket, home)
		free := holds(bucket, puts(claimed))
		id := begins(t, a, b, home, false)
		a.comes(id, store.TransferHandedOff)
		b.comes(id, store.TransferClaimed)
		b.stops()
		now := claimOf(t, bucket, home)
		old.Owner, old.Write = b.key.ID(), "x"+now.Write[1:]
		restores(t, bucket, old)
		refuses(t, a, home, was)
		restores(t, bucket, now)
		free()
		b.starts()
		arrives(t, bucket, a, b, home, id, was)
	})
	t.Run("the other says that it lacks it", func(t *testing.T) {
		t.Parallel()
		bucket, a, b, home := two(t)
		was := a.is(host)
		back := b.backup()
		free := holds(bucket, puts(claimed))
		id := begins(t, a, b, home, false)
		a.comes(id, store.TransferHandedOff)
		b.comes(id, store.TransferClaimed)
		a.stops()
		free()
		b.comes(id, store.TransferDone)
		back()
		a.starts()
		a.says(id, "says that it does not have the home")
		if at, err := a.Removes(t.Context(), home); err == nil || at != "" || !strings.Contains(err.Error(), "says that it does not have the home") || !strings.Contains(err.Error(), "transfer abandon "+id) {
			t.Errorf("it is on %q, %v", at, err)
		}
		if told, err := a.Abandon(t.Context(), id, false); err != nil || told != Stays {
			t.Errorf("it is told %q, %v", told, err)
		}
		if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
			t.Errorf("it is another home: %+v", is.Teller)
		}
	})
	t.Run("it was signed over to nobody", func(t *testing.T) {
		t.Parallel()
		bucket, a, b, home := two(t)
		was := a.is(host)
		a.again()
		names(t, bucket, home, b)
		b.Transfers.Stop()
		if err := b.voice().Say(t.Context(), a.key.ID(), newID(), missing, said{Home: home}); err != nil {
			t.Fatal(err)
		}
		row := a.asked(home)
		a.says(row.ID, "it waits for the node "+b.key.ID())
		if why := a.why(row.ID); strings.Contains(why, "home remove") {
			t.Errorf("it says %q", why)
		}
		refuses(t, a, home, was)
	})
}

// An answer is on its way as the question is taken away, and comes after that. It is no answer to
// anything by then, and does not stay for good.
func TestAnAnswerThatComesLateIsTakenAway(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	arrives(t, bucket, a, b, home, begins(t, a, b, home, false), was)
	for kind, body := range map[string]said{routed: {Home: home, Host: host, Generation: 9}, refused: {Home: home, Host: host, Why: "nothing of the home is there"}} {
		if err := b.voice().Say(t.Context(), a.key.ID(), newID(), kind, body); err != nil {
			t.Fatal(err)
		}
	}
	quiet(t, bucket, a, b)
}

// This node asked another whether it has the home, and was ended before it heard anything. Once it is
// there again it takes that question away, and tries again where the storage does not do it at once.
func TestAQuestionFromBeforeIsTakenAwayInTheEnd(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	a.again()
	names(t, bucket, home, b)
	b.stops()
	if err := b.voice().Say(t.Context(), a.key.ID(), newID(), missing, said{Home: home}); err != nil {
		t.Fatal(err)
	}
	row := a.asked(home)
	questions := func() []string {
		return slices.DeleteFunc(lettersIn(bucket), func(key string) bool { return !strings.HasSuffix(key, "/"+confirm) })
	}
	a.says(row.ID, "it waits for the node "+b.key.ID())
	was := questions()
	a.stops()
	var tries atomic.Int32
	free := holds(bucket, func(method, key string, _ []byte) bool {
		if method != http.MethodDelete || !strings.HasPrefix(key, replica.Transfers) {
			return false
		}
		tries.Add(1)
		return true
	})
	a.starts()
	eventually(t, "it tries to take it away", func() bool { return tries.Load() > 0 }, a)
	free()
	eventually(t, "what it asked before is taken away", func() bool {
		return len(was) == 1 && !slices.Contains(questions(), was[0])
	}, a)
}
