// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"errors"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// A home that is kept in object storage from now on is closed for that, is
// told of it as it opens, and stays open until a copy of it is there.
func TestAHomeIsReplicatedOnceACopyOfItIsThere(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		b.take()
		began := time.Now()
		b.machine.stored = func() (Stored, error) {
			// It takes longer than a home stays open that nobody is in, and now
			// and then the storage does not answer.
			since := time.Since(began)
			if since > time.Minute && since < 2*time.Minute {
				return Stored{}, errors.New("no answer")
			}
			return Stored{Claimed: since > 0, Copied: since > 3*Quiet}, nil
		}
		if err := b.node.Replicate(b.Context(), "one"); err != nil {
			t.Error(err)
		}
		if took := time.Since(began); took < 3*Quiet || took > 3*Quiet+time.Second {
			t.Errorf("it took %s", took)
		}
		b.did("row draining", "terminate", "row closed 7, not due", "row replicated true", "row waking", "start replicated", "row open act")
		// Asked again there is nothing to do.
		if err := b.node.Replicate(b.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.is(store.Open)
		b.did()
	}, lives)
}

// Where no home can be kept, or this one does not open and nobody claimed it,
// it is as it was: it opens by itself as before.
func TestAHomeThatIsNotReplicatedIsAsItWas(t *testing.T) {
	on(t, func(b bench) {
		if err := b.node.Replicate(b.Context(), "one"); !errors.Is(err, errNoGroup) {
			t.Errorf("with no storage: %v", err)
		}
		b.machine.stored = func() (Stored, error) { return Stored{Claimed: true}, nil }
		if err := b.node.Replicate(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), "another history") {
			t.Errorf("with a claim that is not its own: %v", err)
		}
		b.did()
		b.machine.stored = func() (Stored, error) { return Stored{}, nil }
		if err := b.node.Replicate(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), "did not open") {
			t.Errorf("it does not open: %v", err)
		}
		b.did("row replicated true", "row waking", "start replicated", "row closed 0, reported", "row replicated false")
		if err := b.node.Open(b.Context(), "one"); err != nil {
			t.Error(err)
		}
		if did := b.take(); did[2] != "start" {
			t.Errorf("it did %q", did)
		}
	}, ends(78), lives)
	// One that was claimed is kept there, whatever became of its opening.
	on(t, func(b bench) {
		var claimed atomic.Bool
		b.machine.stored = func() (Stored, error) { return Stored{Claimed: claimed.Swap(true)}, nil }
		if err := b.node.Replicate(b.Context(), "one"); err == nil {
			t.Error("it is done")
		}
		b.did("row replicated true", "row waking", "start replicated", "row closed 0")
	}, ends(70))
}

// Whoever asked is gone before the copy is there: it goes on without them.
func TestACopyGoesOnWithoutWhoeverAskedForIt(t *testing.T) {
	on(t, func(b bench) {
		b.machine.stored = func() (Stored, error) { return Stored{}, nil }
		ctx, gone := context.WithTimeout(b.Context(), time.Minute)
		defer gone()
		if err := b.node.Replicate(ctx, "one"); !errors.Is(err, context.DeadlineExceeded) || !strings.Contains(err.Error(), "from now on") {
			t.Errorf("it is over with %v", err)
		}
		b.is(store.Open)
		if !b.home.told().Replicated {
			t.Error("it is not kept there")
		}
	}, lives)
}

// Whoever asked is gone while the home opens, and it was not claimed by then:
// it is as it was all the same. One that is claimed before it has ended is kept
// there: nobody else says so of it.
func TestAHomeIsAsItWasThoughNobodyWaitsForThat(t *testing.T) {
	for _, claimed := range []bool{false, true} {
		on(t, func(b bench) {
			var ended atomic.Bool
			b.machine.stored = func() (Stored, error) { return Stored{Claimed: claimed && ended.Load()}, nil }
			b.machine.starts = []func(*fake){func(p *fake) {
				<-p.told
				ended.Store(true)
				p.ends(0)
			}}
			ctx, gone := context.WithTimeout(b.Context(), time.Second)
			defer gone()
			if err := b.node.Replicate(ctx, "one"); !errors.Is(err, context.DeadlineExceeded) {
				t.Errorf("it is over with %v", err)
			}
			b.is(store.Closed)
			if is := b.home.told().Replicated; is != claimed {
				t.Errorf("claimed %v, it is kept there: %v", claimed, is)
			}
		}, lives)
	}
}

// One that was kept there before stays so, whatever became of its claim: its
// file opens in no other way.
func TestAHomeThatIsKeptThereStaysSoWhereItsClaimIsGone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, Replicated: true}}, ends(78))
		b.machine.stored = func() (Stored, error) { return Stored{}, nil }
		if err := b.node.Replicate(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), "did not open") {
			t.Errorf("it is over with %v", err)
		}
		b.did("row waking", "start replicated", "row closed 0, reported")
		if !b.home.told().Replicated {
			t.Error("it is not kept there any more")
		}
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

// It opens by itself for its next copy when it said so last, and at no other
// time: whatever was opened in between, and by a node that was started since.
func TestAReplicatedHomeOpensWhenItsNextCopyIsDue(t *testing.T) {
	const week = 7 * 24 * time.Hour
	synctest.Test(t, func(t *testing.T) {
		made := time.Now()
		copies := func(p *fake) {
			p.opens()
			if time.Since(made) >= week {
				made = time.Now()
			}
			due := made.Add(week).UnixMilli()
			p.lines <- control.Line{Kind: control.Idle, NextWake: &due}
			<-p.told
			p.lines <- control.Line{Kind: control.Exited, NextWake: &due, Generation: 7}
			p.ends(0)
		}
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, Replicated: true}}, copies)
		b.enter().Leave()
		time.Sleep(6 * 24 * time.Hour)
		b.is(store.Closed)
		b.enter().Leave()
		time.Sleep(Quiet)
		b.is(store.Closed)
		time.Sleep(time.Until(made.Add(week)) - time.Second)
		b.is(store.Closed)
		time.Sleep(time.Minute)
		b.is(store.Open)
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

// A home whose file is gone from this node has it back from object storage as
// it opens, which takes as long as it takes. Whoever asks for it meanwhile is
// told so once they have waited as long as for any other. No other home has
// longer: not one with its file, nor one that is not kept there.
func TestAHomeThatHasToBeFetchedHasLongerToOpen(t *testing.T) {
	const takes = 20 * time.Minute
	slow := func(p *fake) {
		select {
		case <-time.After(takes):
			lives(p)
		case <-p.killed:
			p.exit = control.Exit{Signal: syscall.SIGKILL}
			close(p.ended)
			close(p.lines)
		}
	}
	for _, one := range []struct{ replicated, lacks, opens bool }{{true, true, true}, {true, false, false}, {false, true, false}} {
		synctest.Test(t, func(t *testing.T) {
			b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, Replicated: one.replicated}}, slow)
			b.machine.lacks = one.lacks
			began := time.Now()
			_, err := b.node.Enter(b.Context(), host, someone)
			if waited := time.Since(began); err == nil || waited != WakeWithin || strings.Contains(err.Error(), "on its way") != one.opens {
				t.Errorf("%+v: after %s it is %v", one, waited, err)
			}
			if !one.opens {
				b.is(store.Closed)
			} else {
				b.is(store.Waking)
				// Whoever comes later is not kept waiting again.
				began := time.Now()
				if after := b.refused(); time.Since(began) != 0 || after != placeAgain {
					t.Errorf("it is refused after %s, for %s", time.Since(began), after)
				}
				time.Sleep(takes)
				b.is(store.Open)
				b.enter().Leave()
			}
			if err := b.node.Stop(t.Context()); err != nil {
				t.Error(err)
			}
		})
	}
}
