// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"context"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
	"github.com/cyfrworks/cyfr/enterprise/internal/transfer"
)

// These are of what opens a home on the node that stood by for it: when it goes, and what leads out
// where it does not.

// dismissed has the home's own node say that nobody stands by any more, while the other one is off.
func dismissed(t *testing.T, s *sides) {
	t.Helper()
	s.b.stops()
	s.a.Standbys.Answers = 100 * time.Millisecond
	told, err := s.a.Standbys.Clear(t.Context(), s.home)
	if err != nil || !strings.Contains(told, s.b.key.ID()+" has not deleted its copy yet") {
		t.Fatalf("it is told %q, %v", told, err)
	}
	eventually(t, "it is said", func() bool {
		return slices.ContainsFunc(lettersIn(s.bucket), func(key string) bool { return strings.HasSuffix(key, "/"+dismiss) })
	}, s.a)
}

// has fails unless the home is as it is to be on the node that stood by, with the keys that it had.
func (s *side) has(home string, as store.State, keyring string) {
	s.Helper()
	if is := s.keyring(home); is == "" || is != keyring || s.state(home) != as {
		s.Errorf("it is %s, and what opens it is %q, and was %q", s.state(home), is, keyring)
	}
}

// A machine is taken out of the group: its operator has it stand by no more, and trusts it no more at
// once. The home's own node said with its dismissal that it has the home, so what is on that machine
// goes, though it was off then and nobody answers it any more. So it is where that machine was put
// back once, and has heard all that came since.
func TestTheKeysLeaveAMachineThatIsTrustedNoMore(t *testing.T) {
	t.Parallel()
	for name, once := range map[string]bool{"it was never put back": false, "it was put back once": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			if once {
				b.backup()()
				keeps(t, a, b, home)
				eventually(t, "it stands by as before", func() bool { return b.stand(home).Restored == 0 }, b)
			}
			dismissed(t, &sides{bucket, a, b, home})
			if err := a.rows.Untrust(b.key.ID()); err != nil {
				t.Fatal(err)
			}
			eventually(t, "nothing is said of it any more", func() bool { return a.listed(home).Why == "" }, a)
			b.starts()
			b.over(home, store.StandbyCleared, "")
			b.gone(home)
			a.is()
		})
	}
}

// unasked is a node whose homes' tellers are not to be asked what they keep, for as long as it is so.
type unasked struct {
	Homes
	is *atomic.Bool
}

func (u unasked) Keys(ctx context.Context, id string) error {
	if u.is.Load() {
		return errors.New("`cyfr-teller custody` was not started: no memory")
	}
	return u.Homes.Keys(ctx, id)
}

// The teller of the home cannot be asked as the standby is cleared. That is no word that nothing opens
// the home here: the other node is told nothing before it is known, the operator is told so, and it is
// done by itself after.
func TestADismissalWaitsForTheTeller(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	is := new(atomic.Bool)
	a.wraps = func(h Homes) Homes { return unasked{h, is} }
	a.again()
	keeps(t, a, b, home)
	b.stops()
	is.Store(true)
	a.Standbys.Answers = 100 * time.Millisecond
	told, err := a.Standbys.Clear(t.Context(), home)
	if err != nil || !strings.Contains(told, "is not told yet") || !strings.Contains(told, "could not be asked") {
		t.Errorf("it is told %q, %v", told, err)
	}
	if claim := claimOf(t, bucket, home); claim.Standby != "" {
		t.Errorf("its claim is %+v", claim)
	}
	is.Store(false)
	eventually(t, "it is said", func() bool {
		return slices.ContainsFunc(lettersIn(bucket), func(key string) bool { return strings.HasSuffix(key, "/"+dismiss) })
	}, a)
	if err := a.rows.Untrust(b.key.ID()); err != nil {
		t.Fatal(err)
	}
	b.starts()
	b.over(home, store.StandbyCleared, "")
	b.gone(home)
}

// The operator reads on the home's own node what the other one has yet, and what is to be typed there:
// as it waits, and once the home is barred there. It is said until that home is removed there.
func TestTheHomesOwnNodeSaysWhatIsLeftAtTheOther(t *testing.T) {
	t.Parallel()
	_, a, b, home := pair(t)
	fails := new(atomic.Bool)
	fails.Store(true)
	nobody := new(atomic.Bool)
	b.change = func(config *homes.Config, _ *Config) {
		has := config.Has
		config.Machine = cannot{config.Machine, fails}
		config.Has = func(ctx context.Context, home store.Home, had homes.Had) error {
			if nobody.Load() {
				return &homes.Unanswered{Node: had.Node, Why: "nobody says so", Final: true}
			}
			return has(ctx, home, had)
		}
	}
	b.again()
	keeps(t, a, b, home)
	says := func(what ...string) {
		t.Helper()
		eventually(t, "it is said where the home is", func() bool {
			why := a.listed(home).Why
			return !slices.ContainsFunc(what, func(what string) bool { return !strings.Contains(why, what) })
		}, a, b)
	}
	a.Standbys.Answers = 100 * time.Millisecond
	told, err := a.Standbys.Clear(t.Context(), home)
	if err != nil || !strings.Contains(told, "has not deleted its copy") || !strings.Contains(told, "standby list` says so here") {
		t.Errorf("it is told %q, %v", told, err)
	}
	says("its groups are there still")
	// Nobody says that it has the home from now on. A try that was answered before this deletes nothing
	// either: it is refused as the one before it, and the next is not answered.
	nobody.Store(true)
	says("nobody says so", "standby clear "+home+"`, typed there")
	fails.Store(false)
	if told, err := b.Standbys.Clear(t.Context(), home); err != nil || !strings.Contains(told, "is barred here") {
		t.Errorf("it is told %q, %v", told, err)
	}
	says("is barred there", "home remove "+home+"`, typed there")
	a.again()
	says("is barred there", "home remove "+home+"`, typed there")
	// It is there also while the home's own node is asked whether it has the home, and after that.
	nobody.Store(false)
	asks(t, b, home)
	time.Sleep(100 * time.Millisecond)
	says("is barred there", "home remove "+home+"`, typed there")
	if err := b.Node.Remove(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "nothing is said of it any more", func() bool { return a.listed(home).Why == "" }, a, b)
}

// asks has the operator of a node on which the home is barred, and another's by its claim, type `node
// unbar`. The other one is asked, and says that it has the home: it is barred here again.
func asks(t *testing.T, s *side, home string) {
	t.Helper()
	if is, err := s.Unbar(t.Context(), home); err != nil || len(is.Elsewhere) != 1 {
		t.Fatalf("%+v, %v", is, err)
	}
	if err := s.transfers.Ask(home); err != nil {
		t.Fatal(err)
	}
	s.answered(home)
}

// answered waits until the node that has the home by its claim has said that it has it, to this one, on
// which the home is barred. It is moving while that one is asked, and barred again by the answer.
func (s *side) answered(home string) {
	s.Helper()
	eventually(s.T, "that one has said that it has the home", func() bool {
		all, err := s.transfers.List()
		return err == nil && len(all) > 0 && !slices.ContainsFunc(all, func(one transfer.Listed) bool { return !one.State.Finished() })
	}, s)
	if is := s.state(home); is != store.Barred {
		s.Errorf("it is %s", is)
	}
}

// looked waits until a node that was put back has looked for the homes that are barred here and another's
// by their claims, which it does once. One that is barred after that stays so until somebody asks.
func (s *side) looked() {
	s.Helper()
	eventually(s.T, "it has looked at what is here", func() bool {
		is, err := s.rows.Misses()
		return err == nil && !is
	}, s)
}

// The home's own node is away for a moment as the other one is cleared, where the home is barred for
// that. It is there again, well, and nobody has had the home open since: both know of the same opening.
// It is asked by that one, and says that it has the home. Nothing leads to its being taken.
func TestAHomeStaysWithANodeThatWasAwayForAMoment(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	was := a.is().Teller.Keyring
	keeps(t, a, b, home)
	a.stops()
	b.Standbys.Answers = 100 * time.Millisecond
	if err := b.clear(home); err != nil {
		t.Fatal(err)
	}
	b.has(home, store.Barred, was)
	a.starts()
	asks(t, b, home)
	if claim := claimOf(t, bucket, home); claim.Owner != a.key.ID() {
		t.Errorf("its claim is %+v", claim)
	}
	if is := a.is(); is.Home != home || is.Teller.Keyring != was {
		t.Errorf("it answers %+v, and its teller had %q", is, was)
	}
}

// The home's own node dismissed the other one, which could not delete its copy yet, and has it stand by
// again since. It is lost then. What it said first is taken back by that: the copy may be the last.
func TestADismissalIsTakenBackByTheNextStandby(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	fails := new(atomic.Bool)
	fails.Store(true)
	b.change = func(config *homes.Config, _ *Config) { config.Machine = cannot{config.Machine, fails} }
	b.again()
	keeps(t, a, b, home)
	a.Standbys.Answers = 100 * time.Millisecond
	if err := a.clear(home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is leaving", func() bool { return b.stand(home).State == store.StandbyLeaving }, b)
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	has := b.keyring(home)
	a.stops()
	if claim := claimOf(t, bucket, home); claim.Standby != b.key.ID() {
		t.Errorf("its claim is %+v", claim)
	}
	// A try that was answered before that node was lost deletes nothing either: it is refused as the one
	// before it. A deletion is let through once this one has said that nobody answers, and none comes.
	b.says(home, "nothing of it is deleted", a.key.ID())
	fails.Store(false)
	b.Standbys.Answers = 100 * time.Millisecond
	if err := b.clear(home); err != nil {
		t.Fatal(err)
	}
	b.has(home, store.Barred, has)
}

// untaken is a node whose teller does not take what was sent to it.
type untaken struct{ Homes }

func (untaken) Receive(context.Context, string, string, []byte, store.Custody) error {
	return errors.New("`cyfr-teller import` was not started: no memory")
}

// What the home's teller keeps was sent, and is not taken in yet: it opens by the key that this node
// made, and by nothing else. The home's own node is lost, and the operator has this one stand by no
// more. That key may be the last, and stays.
func TestTheKeyToWhatWasSentStaysWithoutAnAnswer(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	b.wraps = func(h Homes) Homes { return untaken{h} }
	b.again()
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is sent", func() bool {
		return slices.ContainsFunc(lettersIn(bucket), func(key string) bool { return strings.HasSuffix(key, "/"+bundle) })
	}, a, b)
	a.stops()
	key := filepath.Join(b.root, "homes", home, "incoming", "import.json")
	if _, err := os.Lstat(key); err != nil {
		t.Fatal(err)
	}
	b.Standbys.Answers = 100 * time.Millisecond
	if told, err := b.Standbys.Clear(t.Context(), home); err != nil || !strings.Contains(told, "nothing of it is deleted") {
		t.Errorf("it is told %q, %v", told, err)
	}
	if _, err := os.Lstat(key); err != nil || b.state(home) != store.Barred {
		t.Errorf("its key: %v; the home is %q", err, b.state(home))
	}
}

// The home was removed where it is right after nobody stood by for it any more. Its claim names nobody
// by then. That node said that it had the home, and a claim goes by its operator's word alone: whether
// it is trusted there still or not, what is here goes.
func TestTheKeysGoOnceTheHomeWasRemovedWhereItIs(t *testing.T) {
	t.Parallel()
	for name, trusted := range map[string]bool{"it is trusted there": true, "it is trusted there no more": false} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			dismissed(t, &sides{bucket, a, b, home})
			if err := a.Node.Remove(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			if !trusted {
				if err := a.rows.Untrust(b.key.ID()); err != nil {
					t.Fatal(err)
				}
			}
			b.starts()
			b.over(home, store.StandbyCleared, "")
			b.gone(home)
		})
	}
}

// What the home's own node said with its dismissal is no word of now for a node that was put back
// since, though it stands by still by the claim. It asks, and nobody answers: all stays. Its operator
// has it stand by no more, and the home is had here by what leads out of that.
func TestTheKeysStayWhereNobodySaysThatItHasTheHome(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	b.answers, b.silent = 300*time.Millisecond, 500*time.Millisecond
	back := b.backup()
	dismissed(t, &sides{bucket, a, b, home})
	a.stops()
	changes(t, bucket, home, func(c *replica.Claim) { c.Standby = b.key.ID() })
	back()
	has := b.keyring(home)
	b.says(home, "nothing of it is deleted", a.key.ID(), "standby clear "+home)
	b.again()
	b.says(home, "nothing of it is deleted", "standby clear "+home)
	b.has(home, store.Standby, has)
	b.looked()
	told, err := b.Standbys.Clear(t.Context(), home)
	if err != nil || !strings.Contains(told, "nothing of it is deleted") || !strings.Contains(told, "node unbar") {
		t.Fatalf("it is told %q, %v", told, err)
	}
	b.over(home, store.StandbyCleared, "nothing of it is deleted")
	b.has(home, store.Barred, has)
	if is, err := b.Unbar(t.Context(), home); err != nil || len(is.Elsewhere) != 1 {
		t.Fatalf("%+v, %v", is, err)
	}
	if err := b.transfers.Ask(home); err != nil {
		t.Fatal(err)
	}
	all, err := b.transfers.List()
	if err != nil || len(all) != 1 {
		t.Fatalf("%+v, %v", all, err)
	}
	if told, err := b.transfers.Abandon(t.Context(), all[0].ID, true); err != nil {
		t.Fatalf("it is told %q, %v", told, err)
	}
	if is := b.is(); is.Home != home || is.Teller.Keyring != has {
		t.Errorf("it answers %+v, and its teller had %q", is, has)
	}
}

// The dismissal was there already as this node was put back: it may be from before what is here, and
// does not count. The home's own node is asked. It is off, and all stays. Or it is there, and had the
// home removed since: it says so, and what is here goes.
func TestADismissalFromBeforeARestoreDoesNotCount(t *testing.T) {
	t.Parallel()
	for name, removed := range map[string]bool{"nobody answers": false, "the home was removed": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			back := b.backup()
			dismissed(t, &sides{bucket, a, b, home})
			if removed {
				if err := a.Node.Remove(t.Context(), home); err != nil {
					t.Fatal(err)
				}
			} else {
				a.stops()
			}
			back()
			has := b.keyring(home)
			b.says(home, "hostd.db was put back", "standby clear "+home)
			if !removed {
				b.looked()
				b.Standbys.Answers = 100 * time.Millisecond
			}
			told, err := b.Standbys.Clear(t.Context(), home)
			if err != nil || strings.Contains(told, "nothing of it is deleted") == removed {
				t.Errorf("it is told %q, %v", told, err)
			}
			if removed {
				b.gone(home)
				return
			}
			b.has(home, store.Barred, has)
		})
	}
}

// cannot has nothing of a home be taken away for as long as it is to: that ends before the first
// file goes.
type cannot struct {
	homes.Machine
	fails *atomic.Bool
}

func (c cannot) Unmake(ctx context.Context, row store.Home, disks bool) error {
	if c.fails.Load() {
		return errors.New("its groups are there still")
	}
	return c.Machine.Unmake(ctx, row, disks)
}

// The backup is from when what was here of the home was to go, and the first of it had not gone yet.
// The node stood by for the home again since, and took it over. What opens the home is here by the
// backup, and may be the last: a clear leaves it, and the home opens here again by it.
func TestTheKeysStayOfAHomeThatWasBeingTakenAway(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	fails := new(atomic.Bool)
	fails.Store(true)
	b.change = func(config *homes.Config, _ *Config) { config.Machine = cannot{config.Machine, fails} }
	b.again()
	if err := b.clear(home); err == nil || !strings.Contains(err.Error(), "its groups are there") {
		t.Fatalf("it is answered %v", err)
	}
	back := b.backup()
	fails.Store(false)
	clears(t, &sides{bucket, a, b, home})
	trusts(t, a, b)
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	keeps(t, a, b, home)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	was := b.is().Teller.Keyring
	back()
	b.says(home, "had begun to take away", "standby clear "+home)
	if err := b.clear(home); err != nil {
		t.Fatal(err)
	}
	b.over(home, store.StandbyTaken, "operator's word")
	b.has(home, store.Barred, was)
	if _, err := b.Unbar(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if is := b.is(); is.Home != home || is.Teller.Keyring != was {
		t.Errorf("it answers %+v, and its teller had %q", is, was)
	}
}

// The same, and the operator makes another home at the name of the one of which something is left. It is
// not removed for that: nobody has typed that it is to be, and nobody else has it.
func TestNoHomeIsMadeInThePlaceOfOneWhoseKeysAreLeft(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	fails := new(atomic.Bool)
	fails.Store(true)
	b.change = func(config *homes.Config, _ *Config) { config.Machine = cannot{config.Machine, fails} }
	b.again()
	if err := b.clear(home); err == nil {
		t.Fatal("it is cleared")
	}
	back := b.backup()
	fails.Store(false)
	clears(t, &sides{bucket, a, b, home})
	trusts(t, a, b)
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	keeps(t, a, b, home)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	was := b.is().Teller.Keyring
	back()
	claim := string(bucket.Get(claimKey(home)))
	if _, err := b.Create(t.Context(), host); err == nil || !strings.Contains(err.Error(), "home remove "+home) || !strings.Contains(err.Error(), "`cyfr-hostd standby list` or `transfer list` says what has it open here again") {
		t.Errorf("it is told %v", err)
	}
	b.has(home, store.Removed, was)
	if now := string(bucket.Get(claimKey(home))); now != claim {
		t.Errorf("its claim is %s, and was %s", now, claim)
	}
	if err := b.clear(home); err != nil {
		t.Fatal(err)
	}
	if _, err := b.Unbar(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if is := b.is(); is.Home != home || is.Teller.Keyring != was {
		t.Errorf("it answers %+v, and its teller had %q", is, was)
	}
}

// halfway is a machine on which what a teller keeps goes, and the rest of the home does not, for as long
// as it is so.
type halfway struct {
	homes.Machine
	is *atomic.Bool
}

func (h halfway) Unmake(ctx context.Context, row store.Home, disks bool) error {
	if h.is.Load() {
		return errors.Join(os.RemoveAll(filepath.Join(row.Folder, "teller")), errors.New("its folder home is not to be deleted"))
	}
	return h.Machine.Unmake(ctx, row, disks)
}

// What this node had made for a home that did not come was half gone as it was backed up, its keys first.
// The home came since, and the other node stands by for it, with all that opens it. This one is put back.
// By its claim the home is this node's, and nothing here opens it. It goes for no other home at its name,
// made here or coming here, and nor does what object storage has of it: the other node is named, and has
// the home open there.
func TestAHomeWhoseKeysAreElsewhereGoesForNoName(t *testing.T) {
	t.Parallel()
	for name, comes := range map[string]bool{"home create": false, "another home comes at the name": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			keyring := a.is().Teller.Keyring
			half := new(atomic.Bool)
			b.change = func(config *homes.Config, _ *Config) { config.Machine = halfway{config.Machine, half} }
			b.again()
			free := holds(bucket, func(method, key string, _ []byte) bool {
				return method == http.MethodPut && strings.HasPrefix(key, "transfers/") && strings.HasSuffix(key, "/bundle")
			})
			first, err := a.transfers.Begin(t.Context(), home, b.key.ID(), false)
			if err != nil {
				t.Fatal(err)
			}
			eventually(t, "it has made its key", func() bool { rows, err := b.rows.Transfers(); return err == nil && len(rows) == 1 && rows[0].KID != "" }, b)
			half.Store(true)
			if _, err := b.transfers.Abandon(t.Context(), first, false); err == nil {
				t.Fatal("it is all gone")
			}
			back := b.backup()
			half.Store(false)
			free()
			b.again()
			eventually(t, "it is over", func() bool {
				rows, err := a.rows.Transfers()
				return err == nil && b.state(home) == "" && rows[0].State.Finished() && a.state(home) != store.Moving
			}, a, b)
			a.is()
			if _, err := a.transfers.Begin(t.Context(), home, b.key.ID(), false); err != nil {
				t.Fatal(err)
			}
			eventually(t, "it came", func() bool { return b.state(home) == store.Open && a.state(home) == "" }, a, b)
			if err := b.Appoint(t.Context(), home, a.key.ID()); err != nil {
				t.Fatal(err)
			}
			hearsOf(t, b, a, home, b.is().Generation)
			keeps(t, b, a, home)
			back()
			claim := string(bucket.Get(claimKey(home)))
			says := func(why string) {
				t.Helper()
				for _, what := range []string{"is this node's by its claim", "standby takeover` at the node " + a.key.ID(), "Else a later backup", "node unbar " + home + "` at the node that had it before", "home remove " + home, "a removal that is not over"} {
					if !strings.Contains(why, what) {
						t.Errorf("it says %q, and nothing of %q", why, what)
					}
				}
			}
			if comes {
				c := at(t, bucket)
				trusts(t, b, c)
				other := c.makes(host)
				if _, err := c.transfers.Begin(t.Context(), other, b.key.ID(), false); err != nil {
					t.Fatal(err)
				}
				why := ""
				eventually(t, "it is not taken", func() bool {
					all, err := c.transfers.List()
					if err != nil || len(all) != 1 || !all[0].State.Finished() {
						return false
					}
					why = all[0].Why
					return true
				}, b, c)
				says(why)
			} else if _, err := b.Create(t.Context(), host); err == nil {
				t.Error("another home is made at its name")
			} else {
				says(err.Error())
			}
			if now := string(bucket.Get(claimKey(home))); now != claim {
				t.Errorf("its claim is %s, and was %s", now, claim)
			}
			b.stops()
			a.stands(bucket, home, replica.SilentFor)
			if err := a.Standbys.TakeOver(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			if is := a.is(); is.Home != home || is.Teller.Keyring != keyring {
				t.Errorf("it answers %+v, and its teller had %q", is, keyring)
			}
		})
	}
}

// The home's operator had it removed, and that could not go on. Another home at its name is not made before
// it has, and the answer says so: not that nobody had it removed.
func TestNoHomeIsMadeWhileARemovalIsNotOver(t *testing.T) {
	t.Parallel()
	_, a, _, home := two(t)
	fails := new(atomic.Bool)
	a.change = func(config *homes.Config, _ *Config) { config.Machine = cannot{config.Machine, fails} }
	a.again()
	a.is()
	fails.Store(true)
	if err := a.Node.Remove(t.Context(), home); err == nil {
		t.Fatal("it is removed")
	}
	if _, err := a.Create(t.Context(), host); err == nil || strings.Contains(err.Error(), "nobody had it removed") || !strings.Contains(err.Error(), "goes on with a removal that is not over") {
		t.Errorf("it is told %v", err)
	}
	fails.Store(false)
	if err := a.Node.Remove(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if _, err := a.Create(t.Context(), host); err != nil {
		t.Error(err)
	}
}
