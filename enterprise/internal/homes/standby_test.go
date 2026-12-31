// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// A home that this node stands by for is opened by nobody, and by nothing but its
// being taken over, in the place of the version of its claim that is named. Where
// that comes to nothing it is on standby as it was, and its operator's to see to by
// no end of it.
func TestAHomeOnStandbyOpensByItsTakeoverAlone(t *testing.T) {
	goes(t, store.Standby, settled, func(b bench) {
		if after := b.refused(); after != later {
			t.Errorf("a request is to come again after %s", after)
		}
		for what, err := range map[string]error{
			"open": b.node.Open(b.Context(), "one"), "remove": b.node.Remove(b.Context(), "one"), "arrive": b.node.HandOver(b.Context(), "one", true, func() error { return nil }),
		} {
			if err == nil || !strings.Contains(err.Error(), errStandby.Error()) {
				t.Errorf("%s: %v", what, err)
			}
		}
		if err := b.node.Arrive(b.Context(), "one"); err != nil {
			t.Error(err)
		}
		time.Sleep(24 * time.Hour)
		b.did()
		for _, says := range []string{"ended with 76", "ended with 78"} {
			if err := b.node.Claim(b.Context(), "one", "v1"); err == nil || !strings.Contains(err.Error(), says) {
				t.Errorf("it is taken over: %v", err)
			}
			b.is(store.Standby)
			b.did("start replicated, in the place of v1", "row standby 0")
		}
		// It is not kept waiting for how it went before: the version is another.
		began := time.Now()
		if err := b.node.Claim(b.Context(), "one", "v2"); err != nil {
			t.Error(err)
		}
		if took := time.Since(began); took != 0 {
			t.Errorf("it took %s", took)
		}
		b.is(store.Open)
		b.enter().Leave()
		b.did("start replicated, in the place of v2", "row open act")
		// It is this node's from then on.
		if err := b.node.Claim(b.Context(), "one", ""); err != nil {
			t.Error(err)
		}
		if err := b.node.Settle("one"); err != nil {
			t.Error(err)
		}
		if err := b.node.Close(b.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.enter().Leave()
		b.did("settles", "row draining", "terminate", "row closed 7, not due", "row waking", "start replicated", "row open act")
	}, ends(76), ends(78), lives)
}

// Whoever asked for it may be gone: the home opens all the same.
func TestATakeoverGoesOnWithoutWhoeverAskedForIt(t *testing.T) {
	goes(t, store.Standby, settled, func(b bench) {
		gone, leave := context.WithTimeout(b.Context(), time.Second)
		defer leave()
		if err := b.node.Claim(gone, "one", "v1"); !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("it is over: %v", err)
		}
		b.is(store.Standby)
		if err := b.node.Claim(b.Context(), "one", ""); err != nil {
			t.Error(err)
		}
		b.is(store.Open)
		b.did("start replicated, in the place of v1", "row open act")
	}, func(p *fake) {
		time.Sleep(10 * time.Second)
		lives(p)
	})
}

// The home is told who stands by for it from its next opening on, which it is
// closed for, whether or not what is done meanwhile fails.
func TestAHomeIsToldWhoStandsByForIt(t *testing.T) {
	goes(t, store.Closed, settled, func(b bench) {
		b.enter().Leave()
		b.take()
		written := func(err error) func(context.Context) error {
			return func(context.Context) error {
				b.is(store.Closed)
				b.rows.did("its claim")
				return err
			}
		}
		if err := b.node.Appoints(b.Context(), "one", "two", written(nil)); err != nil {
			t.Error(err)
		}
		b.enter().Leave()
		b.did("row draining", "terminate", "row closed 7, not due", "its claim", "row waking", "start replicated, two stands by", "row open act")
		silent := errors.New("the storage is silent")
		if err := b.node.Appoints(b.Context(), "one", "", written(silent)); !errors.Is(err, silent) {
			t.Errorf("it is written: %v", err)
		}
		b.enter().Leave()
		b.did("row draining", "terminate", "row closed 7, not due", "its claim", "row waking", "start replicated", "row open act")
	}, lives)
}

// The teller is asked beside a home that is open, and of one that is closed while
// nobody opens it. No home is closed or opened for that.
func TestAHomesTellerIsAskedWithoutTheHomeBeingInTheWay(t *testing.T) {
	goes(t, store.Closed, settled, func(b bench) {
		var heard []store.Custody
		follow := func() error {
			return b.node.Follow(b.Context(), "one", func(is store.Custody) { heard = append(heard, is) })
		}
		if err := follow(); !errors.Is(err, ErrAsleep) {
			t.Errorf("a home that is closed is followed: %v", err)
		}
		if is, err := b.node.Custody(b.Context(), "one"); err != nil || is.Generation != 7 {
			t.Errorf("it keeps %+v, %v", is, err)
		}
		b.did("custody")
		// Whoever comes meanwhile waits for it.
		b.machine.custody = func(context.Context, string) error { time.Sleep(time.Second); return nil }
		stirs, err := b.node.Stirs("one")
		if err != nil {
			t.Fatal(err)
		}
		asked := make(chan error, 1)
		go func() {
			_, err := b.node.Seal(b.Context(), "one", "standby", Recipient{"kid", "key"})
			asked <- err
		}()
		time.Sleep(time.Millisecond)
		select {
		case <-stirs:
			t.Error("a home that is as it was is said not to be")
		default:
		}
		began := time.Now()
		b.enter().Leave()
		if took := time.Since(began); took != time.Second-time.Millisecond {
			t.Errorf("it opened after %s", took)
		}
		if err := <-asked; err != nil {
			t.Error(err)
		}
		select {
		case <-stirs:
		default:
			t.Error("a home that is open is as it was")
		}
		b.did("export standby", "row waking", "start replicated", "row open act")
		if err := follow(); err != nil || len(heard) != 1 {
			t.Errorf("it is told %+v, %v", heard, err)
		}
		if _, err := b.node.Custody(b.Context(), "one"); !errors.Is(err, ErrAwake) {
			t.Errorf("a home that is open is taken for one that is not: %v", err)
		}
		if _, err := b.node.Seal(b.Context(), "one", "standby", Recipient{"kid", "key"}); err != nil {
			t.Error(err)
		}
		b.is(store.Open)
		b.did("follow", "export standby")
	}, lives)
}

// Whether what opens a home is here is asked while a restore of it has yet to be run, or it is on its way
// here. Whoever opens it at that moment has it open: it is not closed for the question.
func TestNoHomeIsClosedToAskForItsKeys(t *testing.T) {
	slowly := func(p *fake) {
		time.Sleep(time.Second)
		lives(p)
	}
	goes(t, store.Barred, settled, func(b bench) {
		b.machine.asks = func(context.Context, store.Home) (string, error) { return "rst", nil }
		if _, err := b.node.Unbar(b.Context(), "one"); err != nil {
			t.Fatal(err)
		}
		b.take()
		if err := b.node.Keys(b.Context(), "one"); err != nil {
			t.Errorf("one that nobody opens: %v", err)
		}
		b.did("custody")
		// It is at rest as the question comes, which waits for somebody else, and somebody opens it before
		// that is its turn.
		b.home.mu.Lock()
		b.home.aside = make(chan struct{})
		b.home.mu.Unlock()
		asked := make(chan error, 1)
		go func() { asked <- b.node.Keys(b.Context(), "one") }()
		synctest.Wait()
		b.home.mu.Lock()
		b.home.frees()
		refused := b.home.wake()
		b.home.mu.Unlock()
		if refused != nil {
			t.Fatal(refused)
		}
		b.enter().Leave()
		if err := <-asked; !errors.Is(err, ErrAwake) {
			t.Errorf("it is asked with %v", err)
		}
		b.did("row waking", "start replicated", "row open act")
	}, slowly)
	goes(t, store.Moving, settled, func(b bench) {
		arrived := make(chan error, 1)
		go func() { arrived <- b.node.Arrive(b.Context(), "one") }()
		synctest.Wait()
		if err := b.node.Keys(b.Context(), "one"); !errors.Is(err, ErrAwake) {
			t.Errorf("one that opens here for the first time is asked with %v", err)
		}
		if err := <-arrived; err != nil {
			t.Error(err)
		}
		b.did("start replicated", "row open act")
	}, slowly)
}

// A home that is asked for its keys while a restore of it has yet to be run opens by itself as if nobody had
// asked: as it is tried again, or once the question is over where it is due meanwhile.
func TestAHomeThatIsAskedForItsKeysOpensByItselfAllTheSame(t *testing.T) {
	declared := func(b bench) {
		b.Helper()
		if _, err := b.node.Unbar(b.Context(), "one"); err != nil {
			b.Fatal(err)
		}
		b.take()
	}
	for _, asked := range []bool{false, true} {
		goes(t, store.Barred, settled, func(b bench) {
			declared(b)
			b.refused()
			if asked {
				if err := b.node.Keys(b.Context(), "one"); err != nil {
					t.Error(err)
				}
			}
			time.Sleep(time.Minute)
			b.is(store.Open)
		}, ends(75), lives)
	}
	for _, restored := range []bool{true, false} {
		goes(t, map[bool]store.State{true: store.Barred, false: store.Closed}[restored], settled, func(b bench) {
			if restored {
				declared(b)
			}
			b.machine.custody = func(context.Context, string) error {
				time.Sleep(time.Second)
				if is := b.home.now(); is != store.Closed {
					t.Errorf("it is %s as its teller is asked", is)
				}
				return nil
			}
			b.home.mu.Lock()
			b.home.due = sql.Null[int64]{V: time.Now().Add(500 * time.Millisecond).UnixMilli(), Valid: true}
			b.home.arrange()
			b.home.mu.Unlock()
			if err := b.node.Keys(b.Context(), "one"); err != nil {
				t.Error(err)
			}
			b.is(store.Open)
			b.opened([]string{"custody", "row waking", "start replicated"}, "row not due")
		}, lives)
	}
}

// What comes of the teller of a home on standby is only while it is one.
func TestWhatComesOfAHomeOnStandbyIsForNoOther(t *testing.T) {
	goes(t, store.Standby, settled, func(b bench) {
		if _, err := b.node.Await(b.Context(), "one", "s1", nil, true); err != nil {
			t.Error(err)
		}
		if _, err := b.node.Await(b.Context(), "one", "s1", nil, false); err != nil {
			t.Error(err)
		}
		if err := b.node.Receive(b.Context(), "one", "s1", []byte("sealed"), store.Custody{Revision: "first"}); err != nil {
			t.Error(err)
		}
		b.did("awaits s1 true", "awaits s1 false", "receives s1 sealed first")
	}, lives)
	goes(t, store.Closed, settled, func(b bench) {
		if _, err := b.node.Await(b.Context(), "one", "s1", &Had{}, true); err == nil {
			t.Error("a home of this node's waits for another's keyring")
		}
		if err := b.node.Receive(b.Context(), "one", "s1", nil, store.Custody{}); err == nil {
			t.Error("a home of this node's has another's keyring")
		}
		b.did()
	}, lives)
}

// A home that is held for a restore, or whose restore has yet to be run, has files
// that are not of one moment: its teller is asked for none of them, and nothing is
// sealed. That nobody stands by for it any more may be said all the same.
func TestATellerIsNotAskedInTheMiddleOfARestore(t *testing.T) {
	goes(t, store.Barred, settled, func(b bench) {
		asks := func(when string) {
			t.Helper()
			_, custody := b.node.Custody(b.Context(), "one")
			_, sealed := b.node.Seal(b.Context(), "one", "standby", Recipient{"kid", "key"})
			if !errors.Is(custody, ErrAwake) || !errors.Is(sealed, ErrAwake) {
				t.Errorf("%s: it is asked with %v, and sealed with %v", when, custody, sealed)
			}
		}
		asks("barred")
		if err := b.node.Appoints(b.Context(), "one", "", func(context.Context) error { return nil }); err != nil {
			t.Error(err)
		}
		b.is(store.Barred)
		b.did()
		b.machine.asks = func(context.Context, store.Home) (string, error) { return "rst", nil }
		if _, err := b.node.Unbar(b.Context(), "one"); err != nil {
			t.Fatal(err)
		}
		b.is(store.Closed)
		b.take()
		asks("declared")
		b.did()
		b.enter().Leave()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.take()
		if _, err := b.node.Custody(b.Context(), "one"); err != nil {
			t.Errorf("once it has run: %v", err)
		}
		b.did("custody")
	}, lives)
}
