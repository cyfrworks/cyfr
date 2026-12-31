// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"context"
	"errors"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// These are of what opens a home on the node that stood by for it: when it goes, and what leads out
// where it does not.

// dismissed has the home's own node say that nobody stands by any more, while the other one is off.
func dismissed(t *testing.T, s *sides) {
	t.Helper()
	s.b.stops()
	if err := s.a.clear(s.home); err != nil {
		t.Fatal(err)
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
// goes, though it was off then and nobody answers it any more.
func TestTheKeysLeaveAMachineThatIsTrustedNoMore(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	dismissed(t, &sides{bucket, a, b, home})
	if err := a.rows.Untrust(b.key.ID()); err != nil {
		t.Fatal(err)
	}
	b.starts()
	b.over(home, store.StandbyCleared, "")
	b.gone(home)
	a.is()
}

// The home was removed where it is right after nobody stood by for it any more. Its claim names nobody
// by then, and that node says as it is asked that its operator had it removed.
func TestTheKeysGoOnceTheHomeWasRemovedWhereItIs(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	dismissed(t, &sides{bucket, a, b, home})
	if err := a.Node.Remove(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	b.starts()
	b.over(home, store.StandbyCleared, "")
	b.gone(home)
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
