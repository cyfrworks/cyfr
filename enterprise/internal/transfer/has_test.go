// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"context"
	"errors"
	"fmt"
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
	// It says so by itself as well, which this node would ask it anew by, if it heard that later.
	eventually(t, "that it lacks the home is said, and heard", func() bool {
		yet, err := b.rows.Misses()
		return err == nil && !yet && !slices.ContainsFunc(lettersIn(bucket), func(key string) bool { return strings.HasSuffix(key, "/"+missing) })
	}, a, b)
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
				if unmeant := new(Unmeant); !errors.As(err, &unmeant) || a.state(home) != store.Moving {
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

// offered has the home be offered to b, by all that opens it, which b does not hear of before free. back
// has a be as it was before the home was made.
func offered(t *testing.T) (bucket *replicatest.Bucket, a, b *side, home, id string, was fakehome.Answer, back, free func()) {
	t.Helper()
	bucket, a, b = none(t)
	back = a.backup()
	home = a.makes(host)
	was = a.is(host)
	holds(bucket, points["draining"].refuses)
	id = begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
	free = holds(bucket, func(method, key string, _ []byte) bool {
		return method == http.MethodGet && strings.HasSuffix(key, "/"+handedOff)
	})
	a.comes(id, store.TransferHandedOff)
	eventually(t, "it is said", func() bool { return bucket.Get("group/transfers/"+id+"/"+handedOff) != nil }, a)
	return bucket, a, b, home, id, was, back, free
}

// The home was offered to this node, whose operator has it not come. The node that sent it has it still,
// and says so: it has it back, and nothing is left here.
func TestAHomeOnItsWayIsGivenBackToANodeThatHasItStill(t *testing.T) {
	t.Parallel()
	bucket, a, b, home, id, was, _, free := offered(t)
	b.waitsLong()
	if told, err := b.Abandon(t.Context(), id, false); err != nil || told != NotHere {
		t.Errorf("it is told %q, %v", told, err)
	}
	free()
	a.comes(id, store.TransferAbandoned)
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it is another home: %+v", is.Teller)
	}
	b.gone(home)
	quiet(t, bucket, a, b)
}

// The node that sent the home was put back to before it was made. What was sent, and the key to it that
// is here, are the last that opens it. That node is asked before the home is given back, and says that it
// has nothing: nothing is done, whether its operator means it or not, and the home comes.
func TestAHomeOnItsWayIsNotGivenBackToANodeThatHasNothing(t *testing.T) {
	t.Parallel()
	for name, meant := range map[string]bool{"asked": false, "meant": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home, id, was, back, free := offered(t)
			back()
			b.waitsLong()
			told, err := b.Abandon(t.Context(), id, meant)
			if err == nil || !strings.Contains(err.Error(), "nothing was done, and it stays here") || !strings.Contains(err.Error(), a.key.ID()) {
				t.Errorf("it is told %q, %v", told, err)
			}
			if is := claimOf(t, bucket, home); is.OfferedTo != b.key.ID() || b.state(home) != store.Moving {
				t.Errorf("its claim is %+v, and it is %s here", is, b.state(home))
			}
			free()
			b.comes(id, store.TransferDone)
			if is := b.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it is another home: %+v", is.Teller)
			}
		})
	}
}

// The node that sent the home was put back to before it was made, and has not said yet that it was
// handed over. Its operator has it be done with the home, of which nothing is there. The claim offers
// the home here, and what was sent opens by the key that is here: it comes all the same.
//
// This node is put back to when it had made its key, once the home was open here. By its claim the home is
// this node's, whose own page says that it came by what was sent, and it comes by that once more: after
// any later restore too, and however often the home was open here since.
func TestAHomeComesFromANodeThatIsDoneWithItBeforeItSaidSo(t *testing.T) {
	t.Parallel()
	for name, later := range map[string]bool{"it was open once": false, "it was open again since": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			comesUnsaid(t, later)
		})
	}
}

func comesUnsaid(t *testing.T, later bool) {
	t.Helper()
	bucket, a, b := none(t)
	back := a.backup()
	home := a.makes(host)
	was := a.is(host)
	holds(bucket, points["draining"].refuses)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
	made := b.backup()
	free := holds(bucket, puts(handedOff))
	a.comes(id, store.TransferHandedOff)
	eventually(t, "it is signed over", func() bool { return a.signed(home).To == b.key.ID() }, a)
	back()
	a.says(id, "Nothing of the home is here", "transfer abandon "+id)
	if told, err := a.Abandon(t.Context(), id, true); err != nil || told != Nowhere {
		t.Errorf("it is told %q, %v", told, err)
	}
	if bucket.Get("group/transfers/"+id+"/"+handedOff) != nil {
		t.Fatal("it is said")
	}
	free()
	b.comes(id, store.TransferDone)
	if is := b.is(host); is.Home != home || is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it is another home: %+v", is.Teller)
	}
	if later {
		b.again()
		b.is(host)
	}
	for range 2 {
		made()
		b.comes(id, store.TransferDone)
		if is := b.is(host); is.Home != home || is.Teller.Keyring != was.Teller.Keyring {
			t.Errorf("it is another home: %+v", is.Teller)
		}
	}
}

// What an earlier transfer sent is there still, since the object storage did not delete it, and opens by the
// key that this node was put back to. The home was open where it was once more, whose teller keeps another
// secret since, and is offered here by a second transfer. The sender says that the first does not come, and
// the claim that the home does: it is not taken by what was sent first. This node knows nothing of the
// second any more, and declines it: once the sender has heard that, the home is that one's again. Where the
// second had come before this node was put back, the home is this node's, and nothing here opens it: it is
// barred, and may be removed.
func TestAHomeDoesNotComeByWhatAnEarlierTransferSent(t *testing.T) {
	t.Parallel()
	for name, came := range map[string]bool{"the second is on its way": false, "the second had come": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			earlier(t, came)
		})
	}
}

func earlier(t *testing.T, came bool) {
	t.Helper()
	bucket, a, b, home := two(t)
	a.is(host)
	holds(bucket, func(method, key string, text []byte) bool {
		return puts(bundle)(method, key, text) || offers(method, key, text)
	})
	first := begins(t, a, b, home, false)
	eventually(t, "it has made its key", func() bool { return b.transfer(first).KID != "" }, b)
	back := b.backup()
	stays := func(method, key string) bool { return method == http.MethodDelete && strings.Contains(key, first) }
	holds(bucket, func(method, key string, text []byte) bool { return offers(method, key, text) || stays(method, key) })
	a.comes(first, store.TransferShipped)
	if _, err := a.Abandon(t.Context(), first, false); err != nil {
		t.Fatal(err)
	}
	b.comes(first, store.TransferAbandoned)
	holds(bucket, func(method, key string, _ []byte) bool { return stays(method, key) })
	was := a.is(host)
	if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
		t.Fatal(err)
	}
	a.again()
	last := a.is(host)
	if last.Teller.Keyring == was.Teller.Keyring {
		t.Fatal("it is not as this test needs it")
	}
	// The claim offers the home for as long as the sender has not heard that the second is declined.
	lost := func(method, key string) bool { return stays(method, key) || !came && puts(handedOff)(method, key, nil) }
	holds(bucket, func(method, key string, _ []byte) bool {
		return lost(method, key) || !came && puts(refused)(method, key, nil)
	})
	second := begins(t, a, b, home, false)
	if came {
		b.comes(second, store.TransferDone)
		b.is(host)
		back()
		eventually(t, "it is barred", func() bool { return b.state(home) == store.Barred }, b)
		if is := b.keyring(home); is != "" || !b.transfer(first).State.Finished() {
			t.Errorf("it has what opens the home by %q, by %+v", is, b.transfer(first))
		}
		if _, err := b.Unbar(t.Context(), home); !errors.Is(err, homes.ErrKeyless) {
			t.Errorf("it is told %v", err)
		}
		if err := b.Node.Remove(t.Context(), home); err != nil {
			t.Error(err)
		}
		return
	}
	a.comes(second, store.TransferHandedOff)
	back()
	b.says(first, "What was sent is of opening", "is of an earlier transfer")
	if is := b.keyring(home); is != "" {
		t.Errorf("it has what opens the home by %q, and the last is %q", is, last.Teller.Keyring)
	}
	holds(bucket, func(method, key string, _ []byte) bool { return lost(method, key) })
	a.comes(second, store.TransferAbandoned)
	if why := a.why(second); !strings.Contains(why, "offers it to the node "+b.key.ID()+" already") || !strings.Contains(why, "put back since") {
		t.Errorf("it is told that the home is back since %q", why)
	}
	b.comes(first, store.TransferAbandoned)
	b.gone(home)
	if is := a.is(host); is.Teller.Keyring != last.Teller.Keyring {
		t.Errorf("it is %+v, and was %+v", is.Teller, last.Teller)
	}
}

// A restore is under way on the node that a home is offered to, and no other node is heard. Its operator
// has the home not come: they are told what is given up, and it is done once they mean it.
func TestAHomeOnItsWayIsGivenBackDuringARestoreByWhoMeansIt(t *testing.T) {
	t.Parallel()
	_, a, b, home, id, _, _, _ := offered(t)
	// While it runs it takes away what was said once the home is refused, and this node goes by that too.
	a.stops()
	b.stops()
	kept := t.TempDir()
	isAs(t, b.root, kept)
	b.starts()
	b.stops()
	isAs(t, kept, b.root)
	b.waits = true
	b.starts()
	_, err := Abandons(t.Context(), b.Transfers.Config, id, false)
	if unmeant := new(Unmeant); !errors.As(err, &unmeant) || !unmeant.Sent {
		t.Errorf("it is told %v", err)
	}
	if told, err := Abandons(t.Context(), b.Transfers.Config, id, true); err != nil || !strings.Contains(told, "nothing of it is deleted") {
		t.Errorf("it is told %q, %v", told, err)
	}
	if is := b.state(home); is != store.Barred || !b.transfer(id).State.Finished() {
		t.Errorf("it is %s, by %+v", is, b.transfer(id))
	}
}

// The node that sent the home says nothing. Its operator is told what is given up, and nothing is done
// before they mean it: the home comes if they do not. If they do it is barred here, and the key and what
// was sent stay.
func TestAHomeOnItsWayIsGivenBackToANodeThatSaysNothingByWhoMeansIt(t *testing.T) {
	t.Parallel()
	for name, meant := range map[string]bool{"they do not": false, "they do": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home, id, was, _, free := offered(t)
			a.stops()
			_, err := b.Abandon(t.Context(), id, false)
			if unmeant := new(Unmeant); !errors.As(err, &unmeant) || !unmeant.Sent || unmeant.Node != a.key.ID() || !strings.Contains(err.Error(), "opens nowhere then") {
				t.Errorf("it is told %v", err)
			}
			if is := claimOf(t, bucket, home); is.OfferedTo != b.key.ID() || b.state(home) != store.Moving {
				t.Errorf("its claim is %+v, and it is %s here", is, b.state(home))
			}
			if !meant {
				free()
				b.comes(id, store.TransferDone)
				if is := b.is(host); is.Teller.Keyring != was.Teller.Keyring {
					t.Errorf("it is another home: %+v", is.Teller)
				}
				return
			}
			kept := func() (all []string) {
				files, err := os.ReadDir(filepath.Join(b.root, "homes", home, "teller"))
				if err != nil {
					t.Fatal(err)
				}
				for _, one := range files {
					all = append(all, one.Name())
				}
				return all
			}
			has := kept()
			if told, err := b.Abandon(t.Context(), id, true); err != nil || !strings.Contains(told, "nothing of it is deleted") {
				t.Errorf("it is told %q, %v", told, err)
			}
			if is := kept(); len(has) == 0 || !slices.Equal(is, has) || b.state(home) != store.Barred {
				t.Errorf("there is %v, and was %v; the home is %q", is, has, b.state(home))
			}
			if bucket.Get("group/transfers/"+id+"/"+bundle) == nil {
				t.Error("what was sent is deleted")
			}
		})
	}
}

// busy has what the home's teller keeps on the node not be asked for as long as it is to: its program
// ends with a fault before it says anything, as on a machine that has too much to do. That is no word
// that it keeps nothing.
func (s *side) busy(t *testing.T) (sets func(is bool)) {
	t.Helper()
	// Where whoever the home is run as reads it too, and no backup puts back what is there.
	at := hosttest.Root(t, "")
	flag, program := filepath.Join(at, "busy"), filepath.Join(at, "teller.sh")
	s.change = func(_ *homes.Config, h *homes.Host) {
		if h.CyfrTeller == program {
			return
		}
		text := fmt.Sprintf("#!/bin/sh\nif [ \"$1\" = custody ] && [ -e %s ]; then echo 'cyfr-teller: it cannot start now' >&2; exit 75; fi\nexec /usr/bin/env -i %s \"$@\"\n", flag, h.CyfrTeller)
		if err := os.WriteFile(program, []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
		h.CyfrTeller = program
	}
	return func(is bool) {
		err := os.Remove(flag)
		if is {
			err = os.WriteFile(flag, nil, 0o644)
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			t.Fatal(err)
		}
	}
}

// This node was put back to while it handed the home over, and has all that opens it. Its teller could
// not be asked at first. That is not told as if nothing here opened the home, nothing has the home be
// removed for it, and it is asked again. Where it cannot be asked at all the home is kept from the other
// node by who means it alone, and is barred here with all that there is of it.
func TestATellerThatCouldNotBeAskedIsAskedAgain(t *testing.T) {
	t.Parallel()
	for name, again := range map[string]bool{"it answers later": true, "it answers no more": false} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			free := holds(bucket, points["draining"].refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferDraining)
			eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
			busy := a.busy(t)
			back := a.backup()
			b.stops()
			free()
			a.comes(id, store.TransferHandedOff)
			eventually(t, "it is said", func() bool { return bucket.Get("group/transfers/"+id+"/"+handedOff) != nil }, a)
			busy(true)
			back()
			a.says(id, "offered to the node", "is not known, and is asked again")
			if why := a.why(id); strings.Contains(why, "Nothing is here") || strings.Contains(why, "home remove") {
				t.Errorf("it says %q", why)
			}
			if again {
				busy(false)
				a.says(id, "has it stay here")
				if told, err := a.Abandon(t.Context(), id, false); err != nil || told != Stays {
					t.Errorf("it is told %q, %v", told, err)
				}
				if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
					t.Errorf("it is another home: %+v", is.Teller)
				}
				return
			}
			_, err := a.Abandon(t.Context(), id, false)
			if unmeant := new(Unmeant); !errors.As(err, &unmeant) || unmeant.Unknown == "" || !strings.Contains(err.Error(), "is not known") {
				t.Errorf("it is told %v", err)
			}
			if told, err := a.Abandon(t.Context(), id, true); err != nil || told != Unread || a.state(home) != store.Barred {
				t.Errorf("it is told %q, %v; the home is %s", told, err, a.state(home))
			}
			if is := a.keyring(home); is != was.Teller.Keyring {
				t.Errorf("there is %q, and was %q", is, was.Teller.Keyring)
			}
		})
	}
}

// Another node asks this one whether it has the home. As long as this one's teller cannot be asked it
// says nothing: a no would have the other open the home in this one's place.
func TestANodeThatCannotAskItsTellerSaysNothing(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	busy := b.busy(t)
	b.again()
	back := a.backup()
	arrives(t, bucket, a, b, home, begins(t, a, b, home, false), was)
	b.reduces()
	busy(true)
	back()
	id := a.asked(home).ID
	a.says(id, "it waits for the node "+b.key.ID())
	time.Sleep(300 * time.Millisecond)
	if why := a.why(id); !strings.Contains(why, "it waits for the node") {
		t.Errorf("it says %q", why)
	}
	busy(false)
	eventually(t, "nothing of it is here", func() bool { return a.state(home) == "" }, a)
}

// The home went to another node, which has it and said so while this one was off. Its operator saw
// that it was done, and trusts this node no more: what this one asks is not heard there. It says what
// may be so, and deletes nothing, whatever is typed here: nobody but that node knows whether it has the
// home. Once it is trusted there again it is told, and what is here goes.
func TestWhatIsHereOfAHomeThatWentStaysUntilTheOtherSaysThatItHasIt(t *testing.T) {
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
			a.says(id, "it waits for the node "+b.key.ID(), "may not trust this one", "node trust", "gone for good")
			began := time.Now()
			if at, err := a.Removes(t.Context(), home); err == nil || at != "" || !strings.Contains(err.Error(), "nothing is deleted: the node "+b.key.ID()) || !strings.Contains(err.Error(), "node trust") {
				t.Errorf("it is on %q, %v", at, err)
			}
			if took := time.Since(began); took < a.Answers {
				t.Errorf("it was waited for %s", took)
			}
			if asleep {
				// To end the transfer would take the home from the node that has it.
				_, err := a.Abandon(t.Context(), id, false)
				if unmeant := new(Unmeant); !errors.As(err, &unmeant) || unmeant.Node != b.key.ID() || !strings.Contains(err.Error(), "node trust") {
					t.Errorf("it is told %v", err)
				}
				if is := claimOf(t, bucket, home); is.Owner != b.key.ID() || is.OfferedTo != "" {
					t.Errorf("its claim is %+v", is)
				}
			}
			if a.state(home) != store.Moving || a.keyring(home) != was.Teller.Keyring {
				t.Fatalf("it is %s, and what opens it is %q", a.state(home), a.keyring(home))
			}
			if err := b.rows.Trust(a.key.ID(), a.key.Public()); err != nil {
				t.Fatal(err)
			}
			a.lets(home)
			a.comes(id, store.TransferDone)
			if err := errors.Join(a.rows.Untrust(b.key.ID()), b.rows.Untrust(a.key.ID())); err != nil {
				t.Error(err)
			}
			if is := b.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it is another home: %+v", is.Teller)
			}
			quiet(t, bucket, a, b)
		})
	}
}

// A home is to be removed here a moment after this node was started, and the other has yet to say
// whether it has the home. That is waited for: what is here is deleted by that alone, and the node that
// has the home is named.
func TestAHomeThatWentIsRemovedOnceTheOtherSaysThatItHasIt(t *testing.T) {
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
	a.waitsLong()
	a.starts()
	if at, err := a.Removes(t.Context(), home); err != nil || at != b.key.ID() {
		t.Errorf("it is on %q, %v", at, err)
	}
	a.gone(home)
	a.comes(id, store.TransferDone)
	if is := b.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it is another home: %+v", is.Teller)
	}
	quiet(t, bucket, a, b)
}

// A home that is on its way is not removed where the other node has not had it open: it was handed over,
// and not taken yet, or this node signed it over to nobody. Nor is it where that one lacks it, which it
// has yet to say as the command is typed.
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
		b.stops()
		a.waitsLong()
		a.starts()
		// It is typed while that node is off, which was put back and is there a moment later.
		type told struct {
			at  string
			err error
		}
		removed := make(chan told, 1)
		go func() {
			at, err := a.Removes(t.Context(), home)
			removed <- told{at, err}
		}()
		time.Sleep(50 * time.Millisecond)
		back()
		is := <-removed
		if at, err := is.at, is.err; err == nil || at != "" || !strings.Contains(err.Error(), "says that it does not have the home") || !strings.Contains(err.Error(), "transfer abandon "+id) {
			t.Errorf("it is on %q, %v", at, err)
		}
		if told, err := a.hadBack(id); err != nil || told != Stays {
			t.Errorf("it is told %q, %v", told, err)
		}
		if now := a.is(host); now.Teller.Keyring != was.Teller.Keyring {
			t.Errorf("it is another home: %+v", now.Teller)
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

// The node that the home went to said that it has it, and this one did not read that: it was cut off. It
// is lost meanwhile. What it said is of when it was asked, however late it is read: nothing goes by that,
// and it is asked anew. One that is there answers that, and what is here goes.
func TestAnAnswerThatLayThereForLongIsNone(t *testing.T) {
	t.Parallel()
	for name, lost := range map[string]bool{"it is lost": true, "it is there": false} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			var id atomic.Value
			free := holds(bucket, func(method, key string, _ []byte) bool {
				its, _ := id.Load().(string)
				return method == http.MethodGet && strings.HasSuffix(key, "/"+routed) && (its == "" || !strings.Contains(key, its))
			})
			id.Store(begins(t, a, b, home, false))
			b.comes(id.Load().(string), store.TransferDone)
			asks := func() (is question) {
				a.Transfers.mu.Lock()
				defer a.Transfers.mu.Unlock()
				if t := a.under[id.Load().(string)]; t != nil {
					is = t.asked
				}
				return is
			}
			var first question
			eventually(t, "it has said that it has the home", func() bool {
				first = asks()
				return first.said && bucket.Get("group/transfers/"+first.id+"/"+routed) != nil
			}, a, b)
			if lost {
				b.stops()
			}
			a.Transfers.mu.Lock()
			a.under[id.Load().(string)].asked.at = time.Now().Add(-justNow - time.Second)
			a.Transfers.mu.Unlock()
			free()
			if !lost {
				eventually(t, "nothing of it is here", func() bool { return a.state(home) == "" }, a, b)
				return
			}
			eventually(t, "it is asked anew", func() bool { is := asks(); return is.said && is.id != first.id }, a)
			time.Sleep(200 * time.Millisecond)
			if is := a.keyring(home); is != was.Teller.Keyring {
				t.Errorf("there is %q, and was %q", is, was.Teller.Keyring)
			}
		})
	}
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

// This node was put back to while the home was coming, with a key and nothing that opens the home, and
// has handed it on since to the other node, which is off. It cannot open the home, and the other can, by
// what was sent. So it does not say that the home may stay here, and takes the offer back by its
// operator's word alone: the home goes on once the other node is there. Where that machine is gone for
// good, the operator says so, and the home is barred here, and may be removed.
func TestAHomeIsNotKeptByANodeThatCannotOpenIt(t *testing.T) {
	t.Parallel()
	for name, gone := range map[string]bool{"the other is there again": false, "the other is gone for good": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			free := holds(bucket, points["draining"].refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferDraining)
			eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
			back := b.backup()
			free()
			a.comes(id, store.TransferDone)
			b.comes(id, store.TransferDone)
			quiet(t, bucket, a, b)
			free = holds(bucket, points["draining"].refuses)
			next := begins(t, b, a, home, false)
			b.comes(next, store.TransferDraining)
			eventually(t, "it has made its key", func() bool { return a.transfer(next).KID != "" }, a)
			a.stops()
			free()
			eventually(t, "it is said", func() bool { return bucket.Get("group/transfers/"+next+"/"+handedOff) != nil }, b)
			back()
			b.says(next, "offered to the node "+a.key.ID(), "Nothing is here that opens it, and it goes on to that node", "If that machine is gone for good", "transfer abandon "+next, "home remove")
			if why := b.why(next); strings.Contains(why, "stay here") {
				t.Errorf("it says %q", why)
			}
			_, err := b.Abandon(t.Context(), next, false)
			if unmeant := new(Unmeant); !errors.As(err, &unmeant) || !unmeant.Keyless || unmeant.Node != a.key.ID() {
				t.Errorf("it is told %v", err)
			}
			if is := claimOf(t, bucket, home); is.OfferedTo != a.key.ID() || b.state(home) != store.Moving {
				t.Errorf("its claim is %+v, and it is %s here", is, b.state(home))
			}
			if gone {
				if told, err := b.Abandon(t.Context(), next, true); err != nil || told != Keyless {
					t.Errorf("it is told %q, %v", told, err)
				}
				if is := b.state(home); is != store.Barred {
					t.Errorf("it is %s", is)
				}
				if err := b.Node.Remove(t.Context(), home); err != nil {
					t.Error(err)
				}
				return
			}
			a.starts()
			a.comes(next, store.TransferDone)
			if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
				t.Errorf("it is another home: %+v", is.Teller)
			}
			b.comes(next, store.TransferDone)
			quiet(t, bucket, a, b)
		})
	}
}

// A node that a home left, and whose keyring may be the last that opens it by an import that was cut off, tells
// its operator so wherever it tells of a home that nothing there opens: that nothing does is nowhere said, nor
// that the home may be removed.
func TestAKeyringThatWasCutOffIsNeverToldAsNone(t *testing.T) {
	row := store.Transfer{ID: "t1"}
	for _, cutOff := range []bool{true, false} {
		keys := keyed{none: true, cutOff: cutOff}
		e := &Transfers{}
		var none error = homes.ErrKeyless
		if cutOff {
			none = &homes.CutOff{Why: "it is lost"}
		}
		for where, said := range map[string]string{
			"it waits for the other node":     e.gone(row, "x", store.Moving, keys),
			"the other node has it not":       e.lacking(row, "x", "why", store.Moving, keys).Error(),
			"it is kept from the other":       (&Unmeant{Node: "x", Keyless: true, CutOff: cutOff}).Error(),
			"it is barred by its own node":    owned(none),
			"nothing more is to be done with": keys.lacks() + keys.bars(row),
		} {
			said = strings.ToLower(said)
			if is := strings.Contains(said, "keyring"); is != cutOff {
				t.Errorf("%s: it tells of a keyring: %t, by %q", where, is, said)
			}
			if cutOff && (strings.Contains(said, "nothing is here that opens") || strings.Contains(said, "nothing opens the home") || strings.Contains(said, "takes away what is here")) {
				t.Errorf("%s: %q", where, said)
			}
		}
	}
}
