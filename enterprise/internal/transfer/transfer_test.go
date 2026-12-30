// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// begins has the home go from a to b.
func begins(t *testing.T, a, b *side, home string, without bool) string {
	t.Helper()
	id, err := a.Begin(t.Context(), home, b.key.ID(), without)
	if err != nil {
		t.Fatal(err)
	}
	return id
}

// arrives fails unless the home is b's and nothing of it is a's, with the keyring
// it had as was.
func arrives(t *testing.T, bucket *replicatest.Bucket, a, b *side, home, id string, was fakehome.Answer) {
	t.Helper()
	a.comes(id, store.TransferDone)
	b.comes(id, store.TransferDone)
	is := b.is(host)
	if is.Home != home || is.Teller.Keyring != was.Teller.Keyring || is.Generation <= was.Generation {
		t.Errorf("it is %+v with %+v, and was %+v with %+v", is, is.Teller, was, was.Teller)
	}
	// What was taken away in it stays so, and is held to there.
	if kept, err := b.witness.Kept(home); err != nil || is.Authority != was.Authority || kept != (store.Mark{Generation: is.Generation, AuthorityRev: was.Authority}) {
		t.Errorf("it is %+v, and its witness there has %+v, %v", is, kept, err)
	}
	a.gone(home)
	if claim := claimOf(t, bucket, home); claim.Owner != b.key.ID() || claim.OfferedTo != "" || !claim.Open {
		t.Errorf("its claim is %+v", claim)
	}
	eventually(t, "nothing is left of what was said", func() bool { return len(lettersIn(bucket)) == 0 })
	for _, one := range []*side{a, b} {
		if row := one.transfer(id); row.Predecessor < was.Generation || row.Claimed <= row.Predecessor || row.KID == "" {
			t.Errorf("it is written down as %+v", row)
		}
	}
}

func TestAHomeGoesToAnotherNodeWithAllItHas(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	claims := watches(bucket)
	was := a.is(host)
	id := begins(t, a, b, home, false)
	if _, err := a.Begin(t.Context(), home, b.key.ID(), false); err == nil {
		t.Error("it goes twice at once")
	}
	arrives(t, bucket, a, b, home, id, was)
	claims.one(t, a.key.ID(), b.key.ID())

	// The secret that the teller keeps was nowhere but with a teller: in no file of
	// either node's, no log and nothing that either said.
	secret, err := os.ReadFile(filepath.Join(b.root, "homes", home, "teller", "keyring.json"))
	if err != nil || !strings.HasPrefix(string(secret), fakehome.SecretBegins) {
		t.Fatalf("it keeps %q, %v", secret, err)
	}
	b.stops()
	a.stops()
	holding := 0
	for _, one := range []*side{a, b} {
		if strings.Contains(one.log.String(), fakehome.SecretBegins) || strings.Contains(one.log.String(), "ciphertext") {
			t.Errorf("it wrote down\n%s", one.log)
		}
		err := filepath.WalkDir(one.root, func(path string, entry fs.DirEntry, err error) error {
			if err != nil || !entry.Type().IsRegular() || filepath.Base(path) == "fakehome" {
				return err
			}
			text, err := os.ReadFile(path)
			if bytes.Contains(text, secret) {
				if holding++; path != filepath.Join(b.root, "homes", home, "teller", "keyring.json") {
					t.Errorf("%s has it", path)
				}
			}
			return err
		})
		if err != nil {
			t.Error(err)
		}
	}
	if holding != 1 || len(claims.said) < 6 {
		t.Errorf("%d files have it, and %d things were said", holding, len(claims.said))
	}
	for _, said := range claims.said {
		if bytes.Contains(said, secret) {
			t.Errorf("it was said: %s", said)
		}
	}
	// And back again, by a transfer of its own.
	a.starts()
	b.starts()
	was = b.is(host)
	arrives(t, bucket, b, a, home, begins(t, b, a, home, false), was)
}

// held is a point that a transfer is stopped at: what the bucket refuses, and the
// state that each node is in by then. open is whether the home is open where it
// was, and there whether it is where it goes to.
type point struct {
	refuses     func(method, key string, text []byte) bool
	from, to    store.TransferState
	open, there bool
}

var points = map[string]point{
	"preparing":          {puts(importKey), store.TransferPreparing, store.TransferPreparing, true, false},
	"draining":           {puts(bundle), store.TransferDraining, store.TransferPreparing, false, false},
	"shipped":            {offers, store.TransferShipped, store.TransferPreparing, false, false},
	"handed over":        {puts(handedOff), store.TransferHandedOff, store.TransferPreparing, false, false},
	"claimed there":      {puts(claimed), store.TransferHandedOff, store.TransferClaimed, false, true},
	"claimed, and known": {puts(routed), store.TransferClaimed, store.TransferRouted, false, true},
	"routed": {func(method, key string, _ []byte) bool {
		return method == http.MethodDelete && strings.HasPrefix(key, replica.Transfers)
	},
		store.TransferRouted, store.TransferDone, false, true},
}

// Whichever node ends at whichever step, or both do, the transfer goes on from
// there, and the home is one node's at every moment.
func TestATransferGoesOnFromWhereverEitherNodeEnded(t *testing.T) {
	t.Parallel()
	for name, point := range points {
		for _, ended := range []string{"the one it leaves", "the one it comes to", "both"} {
			t.Run(name+", "+ended, func(t *testing.T) {
				t.Parallel()
				bucket, a, b, home := two(t)
				claims := watches(bucket)
				a.is(host)
				a.reduces()
				a.reduces()
				was := a.is(host)
				free := holds(bucket, point.refuses)
				id := begins(t, a, b, home, false)
				is := func(when string) {
					t.Helper()
					a.comes(id, point.from)
					b.comes(id, point.to)
					if point.open {
						if is, err := a.asks(host, "/"); err != nil || is.Home != home {
							t.Errorf("%s: it answers %+v, %v", when, is, err)
						}
					} else {
						a.refuses(when)
					}
					if point.there {
						eventually(t, "it is open there", func() bool {
							_, err := b.asks(host, "/")
							return err == nil
						}, b)
					} else {
						b.refuses(when)
					}
				}
				is("before")
				if ended != "the one it comes to" {
					a.stops()
				}
				if ended != "the one it leaves" {
					b.again()
				}
				if !a.runs {
					a.starts()
				}
				is("after")
				free()
				arrives(t, bucket, a, b, home, id, was)
				claims.one(t, a.key.ID(), b.key.ID())
			})
		}
	}
}

// Until the home was handed over it stays after all, and nothing is left of it
// on the other node. From then on the transfer goes on, whoever asks for what.
func TestATransferIsAbandonedUntilTheHomeWasHandedOver(t *testing.T) {
	t.Parallel()
	for name, point := range points {
		for _, restarted := range []bool{false, true} {
			t.Run(name+map[bool]string{true: ", after a restart"}[restarted], func(t *testing.T) {
				t.Parallel()
				bucket, a, b, home := two(t)
				claims := watches(bucket)
				was := a.is(host)
				free := holds(bucket, point.refuses)
				id := begins(t, a, b, home, false)
				a.comes(id, point.from)
				b.comes(id, point.to)
				if restarted {
					a.again()
				}
				if err := b.Abandon(t.Context(), id); err == nil {
					t.Error("it is abandoned where the home comes to")
				}
				err := a.Abandon(t.Context(), id)
				if handed(point.from) {
					if !errors.Is(err, replica.ErrHanded) {
						t.Errorf("one that is %s: %v", point.from, err)
					}
					free()
					arrives(t, bucket, a, b, home, id, was)
					for _, one := range []*side{a, b} {
						if err := one.Abandon(t.Context(), id); err == nil || !strings.Contains(err.Error(), "done by now") {
							t.Errorf("one that is over: %v", err)
						}
					}
					claims.one(t, a.key.ID(), b.key.ID())
					return
				}
				if err != nil {
					t.Fatal(err)
				}
				free()
				a.comes(id, store.TransferAbandoned)
				b.comes(id, store.TransferAbandoned)
				b.gone(home)
				if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring || is.Generation < was.Generation {
					t.Errorf("it is %+v, and was %+v", is, was)
				}
				eventually(t, "nothing is left of what was said", func() bool { return len(lettersIn(bucket)) == 0 })
				if err := a.Abandon(t.Context(), id); err == nil || !strings.Contains(err.Error(), "abandoned by now") {
					t.Errorf("again: %v", err)
				}
				// It goes all the same, once it is sent anew.
				arrives(t, bucket, a, b, home, begins(t, a, b, home, false), was)
			})
		}
	}
}

// The claim says that the home was handed over, and hostd.db does not yet: that
// write was done, and nobody heard of it. The transfer goes on, and does not end
// with two nodes that have the home.
func TestAHomeThatWasHandedOverUnheardIsNotTakenBack(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	claims := watches(bucket)
	was := a.is(host)
	// The write is done and lost, and from then on nobody hears of the claim.
	handed := make(chan struct{})
	bucket.Loses(func(key string, text []byte) bool {
		if !offers(http.MethodPut, key, text) {
			return false
		}
		close(handed)
		return true
	})
	silent := holds(bucket, func(method, key string, _ []byte) bool {
		select {
		case <-handed:
			return strings.HasSuffix(key, "/claim")
		default:
			return false
		}
	})
	id := begins(t, a, b, home, false)
	<-handed
	a.again()
	if row := a.transfer(id); row.State != store.TransferShipped || claimOf(t, bucket, home).OfferedTo != b.key.ID() {
		t.Fatalf("it is %+v, and the claim %+v", row, claimOf(t, bucket, home))
	}
	abandoned := make(chan error)
	go func() { abandoned <- a.Abandon(context.WithoutCancel(t.Context()), id) }()
	time.Sleep(50 * time.Millisecond)
	silent()
	if err := <-abandoned; !errors.Is(err, replica.ErrHanded) {
		t.Errorf("it is abandoned: %v", err)
	}
	arrives(t, bucket, a, b, home, id, was)
	claims.one(t, a.key.ID(), b.key.ID())
}

// The storage does not say whose the home is, and nobody has it before that is
// known: the transfer is where it was.
func TestATransferIsNotAbandonedOnAGuess(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	holds(bucket, offers)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferShipped)
	free := holds(bucket, func(method, key string, _ []byte) bool {
		return method == http.MethodPut && strings.HasSuffix(key, "/claim")
	})
	ctx, done := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer done()
	if err := a.Abandon(ctx, id); err == nil || !strings.Contains(err.Error(), "is not known") {
		t.Errorf("it is abandoned: %v", err)
	}
	if state := a.transfer(id).State; state != store.TransferShipped {
		t.Errorf("it is %s", state)
	}
	a.refuses("while nobody knows")
	free()
	arrives(t, bucket, a, b, home, id, was)
}

// The storage did not hear of the last that the home sent as it closed, and the
// home ended with 75: it is opened once more, and nothing moves before all of it
// is there.
func TestAHomeThatClosedUnheardIsNotHandedOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	claims := watches(bucket)
	free := holds(bucket, func(method, key string, text []byte) bool {
		return method == http.MethodPut && strings.HasSuffix(key, "/claim") && bytes.Contains(text, []byte(`"open":false`))
	})
	id := begins(t, a, b, home, false)
	eventually(t, "it ended with 75", func() bool { return strings.Contains(a.log.String(), "ended with 75") }, a)
	if state := a.transfer(id).State; state != store.TransferPreparing || !claimOf(t, bucket, home).Open {
		t.Errorf("it is %s, by %+v", state, claimOf(t, bucket, home))
	}
	free()
	arrives(t, bucket, a, b, home, id, was)
	claims.one(t, a.key.ID(), b.key.ID())
}

// A home that ended without having sent all it has does so before it goes: it
// is opened once more for that, and closed.
func TestAHomeSendsAllItHasBeforeItGoes(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	claims := watches(bucket)
	_, _ = a.asks(host, "/end?why=panicked")
	eventually(t, "it is closed", func() bool {
		all, err := a.rows.Homes()
		return err == nil && all[0].State == store.Closed
	}, a)
	if claim := claimOf(t, bucket, home); !claim.Open {
		t.Fatalf("its claim is %+v", claim)
	}
	id := begins(t, a, b, home, false)
	arrives(t, bucket, a, b, home, id, was)
	claims.one(t, a.key.ID(), b.key.ID())
	// It was open here between: one opening more than the one that ended.
	if row := a.transfer(id); row.Predecessor <= was.Generation {
		t.Errorf("it is %+v, and was open by %d", row, was.Generation)
	}
}

// locus says that the home's programs keep something here, or not.
type locus struct {
	homes.Locus
	keeps func() (bool, error)
}

func (l locus) Admit(store.Home) *control.Locus                       { return nil }
func (l locus) Dismiss(store.Home)                                    {}
func (l locus) Forget(context.Context, store.Home) error              { return nil }
func (l locus) Keeps(context.Context, store.Home, bool) (bool, error) { return l.keeps() }

// What the home's programs keep stays behind only by its operator's word, also
// where it is there only once the transfer has begun.
func TestWhatProgramsKeepIsNotLeftBehindUnasked(t *testing.T) {
	t.Parallel()
	bucket := replicatest.New(t)
	keeps, fails := false, error(nil)
	a := at(t, bucket, hosttest.Root(t, ""), func(_ *homes.Config, h *homes.Host) {
		h.Locus = locus{keeps: func() (bool, error) { return keeps, fails }}
	})
	b := at(t, bucket, hosttest.Root(t, ""), nil)
	trusts(t, a, b)
	home := a.makes(host)
	was := a.is(host)
	keeps = true
	if _, err := a.Begin(t.Context(), home, b.key.ID(), false); !errors.Is(err, homes.ErrPrograms) {
		t.Errorf("it goes: %v", err)
	}
	keeps, fails = false, errors.New("the disk is gone")
	if _, err := a.Begin(t.Context(), home, b.key.ID(), false); err == nil || !strings.Contains(err.Error(), "--without-programs") {
		t.Errorf("where that is not known it goes: %v", err)
	}
	if all, err := a.rows.Transfers(); err != nil || len(all) != 0 {
		t.Errorf("it holds %+v, %v", all, err)
	}
	// They have something by the time that the home is closed.
	fails = nil
	free := holds(bucket, puts(importKey))
	id := begins(t, a, b, home, false)
	b.comes(id, store.TransferPreparing)
	keeps = true
	free()
	a.comes(id, store.TransferAbandoned)
	b.comes(id, store.TransferAbandoned)
	if why := a.why(id); !strings.Contains(why, "--without-programs") {
		t.Errorf("it was given up since %q", why)
	}
	b.gone(home)
	if is := a.is(host); is.Teller.Keyring != was.Teller.Keyring {
		t.Errorf("it is %+v", is)
	}
	arrives(t, bucket, a, b, home, begins(t, a, b, home, true), was)
}

// A node that has no place for the home says so, and the home stays where it is.
func TestAHomeStaysThatTheOtherNodeDoesNotTake(t *testing.T) {
	t.Parallel()
	for name, one := range map[string]struct {
		change func(*homes.Config, *homes.Host)
		before func(t *testing.T, bucket *replicatest.Bucket, a, b *side, home string)
		says   string
	}{
		"its name is another's there": {nil, func(t *testing.T, _ *replicatest.Bucket, _, b *side, _ string) {
			if _, err := b.Create(t.Context(), host); err != nil {
				t.Fatal(err)
			}
		}, "another home has this name"},
		"it is there": {nil, func(t *testing.T, _ *replicatest.Bucket, _, b *side, home string) {
			// As a copy of it that its operator restored there would be.
			b.stops()
			rows, err := store.New(filepath.Join(b.root, "hostd.db"))
			if err == nil {
				err = errors.Join(rows.Add(store.Home{ID: home, Host: "other.example", State: store.Barred, UIDCyfrd: 50_000, UIDTeller: 50_001, Folder: filepath.Join(b.root, "homes", home)}), rows.Close())
			}
			if err != nil {
				t.Fatal(err)
			}
			b.starts()
		}, "the home is on this node by now"},
		"a restore is under way there": {nil, func(t *testing.T, _ *replicatest.Bucket, a, b *side, _ string) {
			// It has a home of its own, and all that it knows was put back. Its operator has
			// said of the other node alone that it is trusted again.
			if _, err := b.Create(t.Context(), "own.example"); err != nil {
				t.Fatal(err)
			}
			b.stops()
			if err := os.Remove(filepath.Join(b.root, "hostd.run")); err != nil {
				t.Fatal(err)
			}
			b.starts()
			if err := b.rows.Trust(a.key.ID(), a.key.Public()); err != nil {
				t.Fatal(err)
			}
		}, "a restore is under way"},
		"there are no users for it": {func(c *homes.Config, _ *homes.Host) { c.Known = func(int) bool { return true } }, nil, "every user"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket := replicatest.New(t)
			a, b := at(t, bucket, hosttest.Root(t, ""), nil), at(t, bucket, hosttest.Root(t, ""), one.change)
			trusts(t, a, b)
			home := a.makes(host)
			if one.before != nil {
				one.before(t, bucket, a, b, home)
			}
			had, err := b.rows.Homes()
			if err != nil {
				t.Fatal(err)
			}
			id := begins(t, a, b, home, false)
			a.comes(id, store.TransferAbandoned)
			if why := a.why(id); !strings.Contains(why, one.says) {
				t.Errorf("it was given up since %q", why)
			}
			a.is(host)
			eventually(t, "nothing is left of what was said", func() bool { return len(lettersIn(bucket)) == 0 })
			if has, err := b.rows.Homes(); err != nil || len(has) != len(had) || b.transfer(id).State != store.TransferAbandoned {
				t.Errorf("there is %+v, %v, by %+v", has, err, b.transfer(id))
			}
		})
	}
}

// What may not go does not, and nothing is written down of it.
func TestWhatMayNotGoDoesNot(t *testing.T) {
	t.Parallel()
	_, a, b, home := two(t)
	only, err := a.Create(t.Context(), "only.example")
	if err != nil {
		t.Fatal(err)
	}
	stranger := strings.Repeat("0", 32)
	begins := func(home, to string) error {
		_, err := a.Begin(t.Context(), home, to, true)
		return err
	}
	for what, one := range map[string]struct {
		home, to, says string
	}{
		"one that is here alone": {only, b.key.ID(), "home replicate"}, "one that is not here": {"aaaaaaaaaaaaaaaa", b.key.ID(), "no home has this id"},
		"to here": {home, a.key.ID(), "it is this one"}, "to a node nobody trusts": {home, stranger, "does not trust it"},
	} {
		if err := begins(one.home, one.to); err == nil || !strings.Contains(err.Error(), one.says) {
			t.Errorf("%s: %v", what, err)
		}
	}
	if _, err := a.Bar(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if err := begins(home, b.key.ID()); err == nil || !strings.Contains(err.Error(), "barred") {
		t.Errorf("one that is barred: %v", err)
	}
	if all, err := a.rows.Transfers(); err != nil || len(all) != 0 {
		t.Errorf("it holds %+v, %v", all, err)
	}
	if err := a.Abandon(t.Context(), stranger); !errors.Is(err, ErrNone) {
		t.Errorf("one that nobody knows of: %v", err)
	}
}

// A home that is on its way is not removed, on either node.
func TestAHomeOnItsWayIsNotRemoved(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(importKey))
	id := begins(t, a, b, home, false)
	b.comes(id, store.TransferPreparing)
	for _, one := range []*side{a, b} {
		if err := one.Node.Remove(t.Context(), home); err == nil {
			t.Errorf("it is removed on %s", one.root)
		}
	}
	free()
	arrives(t, bucket, a, b, home, id, was)
	if err := b.Node.Remove(t.Context(), home); err != nil {
		t.Error(err)
	}
}

// The node that the home left comes back as it was before, by a copy of its
// disk: it opens nothing, whatever it believes.
func TestANodeThatComesBackAsItWasOpensNothing(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	copied := hosttest.Root(t, "")
	was := a.is(host)
	a.stops()
	if err := copies(filepath.Join(copied, "root"), a.root); err != nil {
		t.Fatal(err)
	}
	a.starts()
	id := begins(t, a, b, home, false)
	arrives(t, bucket, a, b, home, id, was)
	a.stops()
	// In the place of what is there, where its folders are found.
	if err := errors.Join(os.RemoveAll(a.root), copies(a.root, filepath.Join(copied, "root"))); err != nil {
		t.Fatal(err)
	}
	a.starts()
	before := claimOf(t, bucket, home)
	// Nor does it send it on.
	third := at(t, bucket, hosttest.Root(t, ""), nil)
	trusts(t, a, third)
	if _, err := a.Begin(t.Context(), home, third.key.ID(), false); !errors.Is(err, replica.ErrElsewhere) {
		t.Errorf("it is sent by who has it no more: %v", err)
	}
	if err := a.Open(t.Context(), home); err == nil || !strings.Contains(err.Error(), "ended with 76") {
		t.Errorf("it opens: %v", err)
	}
	a.refuses("back again")
	if after := claimOf(t, bucket, home); after.Write != before.Write {
		t.Errorf("its claim is %+v, and was %+v", after, before)
	}
	if is := b.is(host); is.Home != home {
		t.Errorf("it is %+v there", is)
	}
}

// The storage was put back once the home was handed over, to before something was
// taken away in it: the node that it comes to was told how far it had come, and does
// not open it with less. With all of it there it opens.
func TestAHomeThatWasPutBackOnItsWayDoesNotOpenThere(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	a.reduces()
	was, key := a.is(host), "group/homes/"+home+"/blobs/authority"
	free := holds(bucket, puts(handedOff))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferHandedOff)
	all := bucket.Get(key)
	bucket.Put(key, []byte("0"))
	before := claimOf(t, bucket, home)
	free()
	eventually(t, "it says why", func() bool { return strings.Contains(b.why(id), "rolled_back") }, b)
	if kept, err := b.witness.Kept(home); err != nil || kept != (store.Mark{Generation: a.transfer(id).Predecessor, AuthorityRev: 1}) {
		t.Errorf("its witness there has %+v, %v", kept, err)
	}
	b.refuses("with less than it had")
	if after := claimOf(t, bucket, home); after.Write != before.Write || b.transfer(id).State != store.TransferHandedOff {
		t.Errorf("its claim is %+v, and was %+v; it is %+v", after, before, b.transfer(id))
	}
	if _, err := os.Lstat(filepath.Join(b.root, "homes", home, "home", "generation")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("something is written of it: %v", err)
	}
	bucket.Put(key, all)
	arrives(t, bucket, a, b, home, id, was)
}

// What the two messages of the node that a home leaves say of how far it had come is
// one thing, or the home is not taken in by either.
func TestTwoWordsForHowFarAHomeCameAreNone(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.is(host)
	a.reduces()
	was := a.is(host)
	free := holds(bucket, puts(handedOff))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferHandedOff)
	row := a.transfer(id)
	speaks(t, bucket, a, b.key.ID(), id, handedOff, said{Home: home, Host: host, KID: row.KID, Generation: row.Predecessor, AuthorityRev: new(int64)})
	eventually(t, "it is not taken", func() bool { return strings.Contains(b.why(id), errTwo.Error()) }, b)
	if kept, err := b.witness.Kept(home); err != nil || kept != (store.Mark{}) || b.transfer(id).State != store.TransferPreparing {
		t.Errorf("its witness there has %+v, %v, by %+v", kept, err, b.transfer(id))
	}
	free()
	arrives(t, bucket, a, b, home, id, was)
}

// copies has all that is at from be at to, each as it is and whose it is.
func copies(to, from string) error {
	said, err := exec.Command("cp", "-a", from, to).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%w: %s", err, said)
	}
	return nil
}

// The import was cut off once the keyring was there and before anybody heard: it
// is not done twice, and not taken for failed.
func TestAnImportThatWasCutOffIsDone(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(handedOff))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferHandedOff)
	fault := filepath.Join(b.root, "homes", home, "teller", "custody-fault")
	if err := os.WriteFile(fault, []byte("once cut"), 0o644); err != nil {
		t.Fatal(err)
	}
	free()
	arrives(t, bucket, a, b, home, id, was)
	if _, err := os.Stat(fault); !errors.Is(err, fs.ErrNotExist) || !strings.Contains(b.log.String(), "cyfr-teller import` ended with 1") {
		t.Errorf("it was not cut off: %v\n%s", err, b.log)
	}
}

// A home that does not open where it came to is moving there still, and is tried
// again: it has nowhere else to go.
func TestAHomeThatDoesNotOpenThereIsTriedAgain(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(handedOff))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferHandedOff)
	fault := filepath.Join(b.root, "homes", home, "home", "fault")
	if err := os.WriteFile(fault, []byte("end denied"), 0o644); err != nil {
		t.Fatal(err)
	}
	free()
	eventually(t, "it says why", func() bool { return strings.Contains(b.why(id), "as it was told") }, b)
	b.refuses("it does not open")
	a.refuses("it does not open there")
	if all, err := b.rows.Homes(); err != nil || all[0].State != store.Moving || all[0].Reported {
		t.Errorf("it is %+v, %v", all, err)
	}
	if err := os.Remove(fault); err != nil {
		t.Fatal(err)
	}
	b.again()
	arrives(t, bucket, a, b, home, id, was)
}

// A home was on its way as the backup was made that is put back, and is the other node's since.
// That it is, and that no restore waits for it, is written down in one step: where that fails
// neither is, and the same is typed again. From there it goes on, wherever this node is ended.
func TestAHomeThatWentSinceTheBackupIsWaitedForNoMoreInOneStep(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(bundle))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	a.stops()
	database := filepath.Join(a.root, "hostd.db")
	backup, err := os.ReadFile(database)
	if err != nil {
		t.Fatal(err)
	}
	free()
	a.starts()
	arrives(t, bucket, a, b, home, id, was)
	a.stops()
	if err := os.WriteFile(database, backup, 0o600); err != nil {
		t.Fatal(err)
	}
	var writes atomic.Bool
	a.waits = true
	a.wraps = func(rows Rows) Rows {
		return between{Rows: rows, begins: func() {}, moves: func(row store.Transfer) error {
			if row.State == store.TransferHandedOff && !writes.Load() {
				return errors.New("the disk says no")
			}
			return nil
		}}
	}
	a.starts()
	is := func(when string, state store.TransferState, held bool) {
		t.Helper()
		all, err := a.rows.Homes()
		if err != nil || len(all) != 1 || all[0].State != store.Moving || all[0].Held != held || a.transfer(id).State != state {
			t.Errorf("%s: it holds %+v, and the transfer is %s, %v", when, all, a.transfer(id).State, err)
		}
		if is, err := a.rows.Held(); err != nil || (is.Homes == 1) != held {
			t.Errorf("%s: a restore waits for %+v, %v", when, is, err)
		}
	}
	is("put back", store.TransferDraining, true)
	if err := Abandons(t.Context(), a.Transfers.Config, id); err == nil || !strings.Contains(err.Error(), "the disk says no") {
		t.Errorf("it is not written down: %v", err)
	}
	is("not written down", store.TransferDraining, true)
	a.again()
	is("and started again", store.TransferDraining, true)
	writes.Store(true)
	if err := Abandons(t.Context(), a.Transfers.Config, id); !errors.Is(err, replica.ErrHanded) {
		t.Errorf("typed again: %v", err)
	}
	is("typed again", store.TransferHandedOff, false)
	if err := Abandons(t.Context(), a.Transfers.Config, id); !errors.Is(err, replica.ErrHanded) {
		t.Errorf("and once more: %v", err)
	}
	if _, err := a.rows.Trusts(); err != nil {
		t.Error(err)
	}
	a.again()
	a.comes(id, store.TransferDone)
	a.gone(home)
	b.is(host)
}

// All of a node is put back from a backup that was made as a home was on its way, or was about
// to be: its files, and what its hostd.db said. The home went since. Started again the node
// finds by what it signed itself that it handed the home over, at whichever step the backup had
// it, and lets go of it: the home opens here no more, and is the other's.
func TestAHomeThatWentSinceTheBackupIsLetGoOfWhereverThatHadIt(t *testing.T) {
	t.Parallel()
	for name, at := range map[string]struct {
		refuses func(method, key string, text []byte) bool
		state   store.TransferState
	}{
		"preparing": {puts(importKey), store.TransferPreparing},
		"draining":  {puts(bundle), store.TransferDraining},
		"shipped":   {offers, store.TransferShipped},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			free := holds(bucket, at.refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, at.state)
			a.stops()
			backup := t.TempDir()
			isAs(t, a.root, backup)
			a.starts()
			free()
			arrives(t, bucket, a, b, home, id, was)
			now := claimOf(t, bucket, home)
			a.stops()
			isAs(t, backup, a.root)
			a.waits = true
			a.starts()
			// Its operator says that the other is trusted again, and that the home was restored.
			if _, err := a.rows.Trusts(); err == nil {
				t.Error("the other is trusted before the home is declared")
			}
			if _, _, err := a.Unbar(t.Context()); err != nil {
				t.Error(err)
			}
			if _, err := a.rows.Trusts(); err != nil {
				t.Error(err)
			}
			a.again()
			a.comes(id, store.TransferDone)
			a.gone(home)
			if is := claimOf(t, bucket, home); is.Owner != b.key.ID() || is.Generation < now.Generation {
				t.Errorf("its claim is %+v, after %+v", is, now)
			}
			b.is(host)
			// Nothing is under way between the two any more.
			if err := a.rows.Untrust(b.key.ID()); err != nil {
				t.Error(err)
			}
		})
	}
}

// Whoever has the storage's key writes that the home is the other node's, in the middle of its
// way. This node signed no such thing, and goes on as it was.
func TestAClaimAloneDoesNotTakeAHomeFromItsNode(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, puts(bundle))
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	now := claimOf(t, bucket, home)
	forged := now
	forged.Owner, forged.Generation = b.key.ID(), now.Generation+90
	restores(t, bucket, forged)
	a.again()
	eventually(t, "it has looked", func() bool { return a.why(id) != "" }, a)
	if err := a.Abandon(t.Context(), id); err == nil || errors.Is(err, replica.ErrHanded) {
		t.Errorf("it is abandoned: %v", err)
	}
	if row := a.transfer(id); row.State != store.TransferDraining {
		t.Errorf("it is %s by the claim alone", row.State)
	}
	restores(t, bucket, now)
	free()
	arrives(t, bucket, a, b, home, id, was)
}

// A home was to go, and is removed since wherever it was: there is no claim of it. It is given
// up here, and is barred: nobody has it back but by its operator's word.
func TestAHomeThatIsNoMoreIsNotOpenedByGivingItsWayUp(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	free := holds(bucket, puts(bundle))
	defer free()
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferDraining)
	if err := a.host.Group.(*replica.Group).Forget(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if err := a.Abandon(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	all, err := a.rows.Homes()
	if err != nil || len(all) != 1 || all[0].State != store.Barred {
		t.Errorf("it holds %+v, %v", all, err)
	}
	a.refuses("it is given up")
	if err := a.Remove(t.Context(), home); err != nil {
		t.Error(err)
	}
	a.gone(home)
}

// The node that a home comes from is trusted no more by the one that it was to come to, whose
// operator has it not come. The other is told, and has the home stay wherever it was with that,
// until it has handed it over: then the only key to what it sent is kept, and once that node is
// trusted again the home comes.
func TestAHomeDoesNotComeFromANodeThatIsTrustedNoMore(t *testing.T) {
	t.Parallel()
	for name, at := range map[string]struct {
		refuses func(method, key string, text []byte) bool
		state   store.TransferState
		handed  bool
	}{
		"draining":    {puts(bundle), store.TransferDraining, false},
		"shipped":     {offers, store.TransferShipped, false},
		"handed over": {puts(handedOff), store.TransferHandedOff, true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			was := a.is(host)
			free := holds(bucket, at.refuses)
			id := begins(t, a, b, home, false)
			a.comes(id, at.state)
			b.comes(id, store.TransferPreparing)
			if err := b.Abandon(t.Context(), id); err == nil || !strings.Contains(err.Error(), "abandoned there") {
				t.Errorf("while the other is trusted: %v", err)
			}
			b.stops()
			if err := os.Remove(filepath.Join(b.root, "hostd.run")); err != nil {
				t.Fatal(err)
			}
			b.hands, b.waits = 200*time.Millisecond, true
			b.starts()
			if err := b.rows.Untrust(a.key.ID()); err != nil {
				t.Fatal(err)
			}
			b.again()
			err := b.Abandon(t.Context(), id)
			if at.handed {
				if err == nil || !strings.Contains(err.Error(), "the only key") || !strings.Contains(err.Error(), "node trust") {
					t.Errorf("it was handed over, and does not come: %v", err)
				}
				if _, err := os.Lstat(filepath.Join(b.root, "homes", home, "teller")); err != nil {
					t.Errorf("the key is gone: %v", err)
				}
				if err := b.rows.Trust(a.key.ID(), a.key.Public()); err != nil {
					t.Fatal(err)
				}
				free()
				arrives(t, bucket, a, b, home, id, was)
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if row := b.transfer(id); row.State != store.TransferAbandoned {
				t.Errorf("it is %s", row.State)
			}
			b.gone(home)
			free()
			a.comes(id, store.TransferAbandoned)
			if claim := claimOf(t, bucket, home); claim.Owner != a.key.ID() || claim.OfferedTo != "" {
				t.Errorf("its claim is %+v", claim)
			}
			if is := a.is(host); is.Home != home {
				t.Errorf("it answers %+v", is)
			}
			eventually(t, "nothing that they said is left", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
		})
	}
}

// isAs has a backup be as the hosting root is, or the root as the backup: all but what no
// backup has, and the program that a test runs.
func isAs(t *testing.T, from, to string) {
	t.Helper()
	each := func(folder string, does func(path string) error) {
		t.Helper()
		all, err := os.ReadDir(folder)
		if err != nil {
			t.Fatal(err)
		}
		for _, one := range all {
			if one.Name() == "hostd.run" || one.Name() == "node.key" || one.Name() == "fakehome" {
				continue
			}
			if err := does(filepath.Join(folder, one.Name())); err != nil {
				t.Fatal(err)
			}
		}
	}
	each(to, os.RemoveAll)
	each(from, func(path string) error {
		out, err := exec.Command("cp", "-a", path, to).CombinedOutput()
		if err != nil {
			err = fmt.Errorf("%w: %s", err, out)
		}
		return err
	})
}
