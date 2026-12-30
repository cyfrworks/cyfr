// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"encoding/json"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

func TestAHomeIsClosedForItsSetupLinkAndOpensForWhoAsksMeanwhile(t *testing.T) {
	const made = "https://home.example/setup"
	answers := func(b bench) chan struct{} {
		held := make(chan struct{})
		b.machine.asks = func(context.Context, store.Home) (string, error) {
			<-held
			return made, nil
		}
		return held
	}
	ask := func(b bench) chan error {
		asked := make(chan error)
		go func() {
			link, err := b.node.SetupLink(b.Context(), "one")
			if err == nil && link != made {
				err = errors.New("it is " + link)
			}
			asked <- err
		}()
		return asked
	}
	on(t, func(b bench) {
		b.enter().Leave()
		b.take()
		answer := answers(b)
		first := ask(b)
		synctest.Wait()
		b.did("row draining", "terminate", "row closed 7, not due", "setup-link")
		// Whoever comes waits for that, and so does an operator.
		visits := make(chan Visit)
		go func() { visits <- b.enter() }()
		within, done := context.WithTimeout(b.Context(), time.Minute)
		defer done()
		if err := b.node.Open(within, "one"); !errors.Is(err, context.DeadlineExceeded) {
			b.Errorf("it opened meanwhile: %v", err)
		}
		if _, err := b.node.SetupLink(within, "one"); !errors.Is(err, context.DeadlineExceeded) {
			b.Errorf("another had it meanwhile: %v", err)
		}
		b.did()
		answer <- struct{}{}
		if err := <-first; err != nil {
			b.Error(err)
		}
		(<-visits).Leave()
		b.did("row waking", "start", "row open act")
		if strings.Contains(b.log.String(), "https:") {
			b.Errorf("the link is in\n%s", b.log)
		}
	}, lives)
	// Two that are asked for at once are made one after the other.
	on(t, func(b bench) {
		answer := answers(b)
		first, second := ask(b), ask(b)
		for range 2 {
			b.did("setup-link")
			answer <- struct{}{}
			select {
			case err := <-first:
				if err != nil {
					b.Error(err)
				}
			case err := <-second:
				if err != nil {
					b.Error(err)
				}
			}
		}
	}, lives)
}

func TestAHomeThatIsNotToBeOpenedHasNoSetupLink(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{
			{ID: "one", Host: host, State: store.Barred}, {ID: "two", Host: "two.example", State: store.Moving},
			{ID: "six", Host: "six.example", State: store.Removed}, {ID: "ten", Host: "ten.example", State: store.Standby},
		}, lives)
		for _, id := range []string{"one", "two", "six", "ten", "none"} {
			if link, err := b.node.SetupLink(t.Context(), id); err == nil {
				t.Errorf("%s has %q", id, link)
			}
		}
		b.did()
	})
	// One that is not made leaves the home as it was.
	on(t, func(b bench) {
		b.machine.asks = func(context.Context, store.Home) (string, error) { return "", errors.New("no such command") }
		if _, err := b.node.SetupLink(b.Context(), "one"); err == nil {
			b.Error("there is a link")
		}
		b.enter().Leave()
	}, lives)
	// So does a home that cannot be written down as draining.
	on(t, func(b bench) {
		b.enter().Leave()
		b.take()
		b.rows.breaks("row draining")
		if _, err := b.node.SetupLink(b.Context(), "one"); err == nil {
			b.Error("there is a link")
		}
		b.did("row draining")
		b.enter().Leave()
		b.rows.breaks()
	}, lives)
}

// A home that is asked for again and again is open whenever its operator
// looks: so the one who removes it closes it, and nobody opens it meanwhile.
func TestAHomeIsClosedToBeRemovedAndItsRowGoesLast(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := changed(t, []store.Home{{ID: "one", Host: host, State: store.Closed, UIDCyfrd: 50000, UIDTeller: 50001, NextWake: due(time.Now().Add(time.Hour))}},
			func(_ *Config, b bench) { b.rows.last = 50000 }, lives)
		b.enter().Leave()
		synctest.Wait() // until it has said that it is idle, and when it is due
		b.take()
		// Not all of it goes at first, and then its name leads nowhere already.
		// Whoever asks for it while it goes is not let in.
		asked := make(chan error, 1)
		b.machine.unmakes = func(context.Context) error {
			go func() {
				_, err := b.node.Enter(t.Context(), host)
				asked <- err
			}()
			synctest.Wait()
			return errors.New("something holds it")
		}
		if err := b.node.Remove(t.Context(), "one"); err == nil || !strings.Contains(err.Error(), "something holds it") {
			t.Errorf("it was removed with %v", err)
		}
		if err := <-asked; !errors.Is(err, ErrUnknown) {
			t.Errorf("whoever asked for it as it went was answered %v", err)
		}
		b.did("row draining", "terminate", "row closed 7, not due", "row removed", "unmake")
		b.is(store.Removed)
		if _, err := b.node.Enter(t.Context(), host); !errors.Is(err, ErrUnknown) {
			t.Errorf("its name leads to it: %v", err)
		}
		if id, _, is := b.node.Named(host); is {
			t.Errorf("its name is still that of %s", id)
		}
		// Its name is nobody's before it is all gone.
		if _, err := b.node.Create(t.Context(), host); err == nil || !strings.Contains(err.Error(), "something holds it") {
			t.Errorf("another is at its name: %v", err)
		}
		b.did("unmake")
		// Asked again, it is taken away whole.
		b.machine.unmakes = nil
		if err := b.node.Remove(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.did("unmake", "row gone")
		if err := b.node.Remove(t.Context(), "one"); !errors.Is(err, ErrNoID) {
			t.Errorf("it is there still: %v", err)
		}
		if _, err := b.node.Create(t.Context(), host); err != nil {
			t.Error(err)
		}
		// What it has left anywhere is not the next one's.
		b.did("add "+host, "make /srv/homes/ 50002 50003", "row closed")
		time.Sleep(24 * time.Hour)
		b.did() // What was due is not any more.
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
	// What another node keeps of it goes first, and while it does not all of the home is
	// here still, and nobody has it.
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed}}, lives)
		b.enter().Leave()
		b.take()
		for _, left := range []error{errors.New("the node k is away"), nil} {
			b.machine.recalls = func(home store.Home) error { return left }
			err := b.node.Remove(t.Context(), "one")
			if (err == nil) != (left == nil) || err != nil && !strings.Contains(err.Error(), "the node k is away") {
				b.Errorf("it was removed with %v", err)
			}
			if left != nil {
				b.did("row draining", "terminate", "row closed 7, not due", "row removed", "recall")
				b.is(store.Removed)
				if _, _, is := b.node.Named(host); is {
					b.Error("its name leads to it")
				}
			}
		}
		b.did("recall", "unmake", "row gone")
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
	// What cannot be written down is not begun.
	on(t, func(b bench) {
		b.rows.breaks("row removed")
		if err := b.node.Remove(b.Context(), "one"); err == nil {
			b.Error("it was removed")
		}
		b.did("row removed")
		b.enter().Leave()
		b.rows.breaks()
	}, lives)
	// One that does not close is not removed.
	on(t, func(b bench) {
		b.enter().Leave()
		b.take()
		b.rows.breaks("row draining")
		if err := b.node.Remove(b.Context(), "one"); err == nil {
			b.Error("it was removed")
		}
		b.did("row draining")
		b.enter().Leave()
		b.rows.breaks()
	}, lives)
	for state, says := range map[store.State]string{store.Barred: "the home is barred: `cyfr-hostd node unbar` ends that", store.Moving: errMoving.Error()} {
		synctest.Test(t, func(t *testing.T) {
			b := with(t, []store.Home{{ID: "one", Host: host, State: state}}, lives)
			if err := b.node.Remove(t.Context(), "one"); err == nil || err.Error() != says {
				t.Errorf("one that is %s was removed: %v", state, err)
			}
			b.did()
		})
	}
}

// A restore that is declared takes away what is made in a home before it has
// opened once, a link among it. So the home opens first, for whoever asks for
// its link, and where no node serves that could open it that is said.
func TestAHomeWhoseRestoreIsDeclaredOpensOnceBeforeItsLinkIsMade(t *testing.T) {
	declares := func(b bench) {
		b.Helper()
		b.machine.asks = func(context.Context, store.Home) (string, error) { return "rst_one", nil }
		if declared, _, err := b.node.Unbar(b.Context()); err != nil || len(declared) != 1 {
			b.Errorf("%v, %v", declared, err)
		}
		b.did("declare", "row declared")
		b.machine.asks = func(context.Context, store.Home) (string, error) { return "https://home.example/setup", nil }
	}
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Barred}}, lives)
		if _, err := b.node.SetupLink(t.Context(), "one"); err == nil || err.Error() != "the home is barred: `cyfr-hostd node unbar` ends that" {
			t.Errorf("one that is barred has a link: %v", err)
		}
		declares(b)
		if link, err := b.node.SetupLink(t.Context(), "one"); err != nil || link != "https://home.example/setup" {
			t.Errorf("%q, %v", link, err)
		}
		b.did("row waking", "start", "row open act", "row draining", "terminate", "row closed 7, not due", "setup-link")
		// It has opened by now, and the next is made as any is.
		if _, err := b.node.SetupLink(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.did("setup-link")
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
	// Whoever is let in first has opened it too.
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Barred}}, lives)
		declares(b)
		b.enter().Leave()
		b.take()
		if _, err := b.node.SetupLink(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.did("row draining", "terminate", "row closed 7, not due", "setup-link")
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
	// One that does not open has no link, and why is said.
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Barred}}, func(p *fake) { p.ends(78) })
		declares(b)
		if link, err := b.node.SetupLink(t.Context(), "one"); err == nil || !strings.Contains(err.Error(), "did not open to run it") || !strings.Contains(err.Error(), "it ended with 78") {
			t.Errorf("%q, %v", link, err)
		}
		if did := b.take(); slices.Contains(did, "setup-link") {
			t.Errorf("it did %v", did)
		}
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
	// The next node knows it by its row, and a command by itself opens nothing.
	for _, alone := range []bool{false, true} {
		synctest.Test(t, func(t *testing.T) {
			b := changed(t, []store.Home{{ID: "one", Host: host, State: store.Closed, Declared: true}}, func(c *Config, _ bench) { c.Alone = alone }, lives)
			link, err := b.node.SetupLink(t.Context(), "one")
			if alone {
				if err == nil || !strings.Contains(err.Error(), "start cyfr-hostd first") {
					t.Errorf("%q, %v", link, err)
				}
				b.did()
				return
			}
			if err != nil {
				t.Error(err)
			}
			b.did("row waking", "start", "row open act", "row draining", "terminate", "row closed 7, not due", "setup-link")
			if err := b.node.Stop(t.Context()); err != nil {
				t.Error(err)
			}
		})
	}
}

// An operator names a home by its id or by its hostname, and each leads to
// the one home. What no home has is said by what it would be.
func TestAHomeIsFoundByItsIDOrItsHostname(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const one, gone = "abcdefghijklmnop", "qrstuvwxyz234567"
		b := with(t, []store.Home{
			{ID: one, Host: host, State: store.Closed}, {ID: gone, Host: "gone.example", State: store.Removed},
			{ID: "abcdefghijklmn22", Host: "word", State: store.Open, Reported: true},
		}, lives)
		for named, want := range map[string]Found{one: {one, host}, host: {one, host}, gone: {gone, "gone.example"}, "word": {"abcdefghijklmn22", "word"}} {
			if found, err := b.node.Find(named); err != nil || found != want {
				t.Errorf("%s is %+v, %v", named, found, err)
			}
		}
		// The name of one that was removed leads nowhere, and its id to what is left of it.
		for named, want := range map[string]error{"aaaaaaaaaaaaaaaa": ErrNoID, "gone.example": ErrUnknown, "other.example": ErrUnknown, "": ErrUnknown, "Home.example": ErrUnknown} {
			if found, err := b.node.Find(named); !errors.Is(err, want) || found != (Found{}) {
				t.Errorf("%q is %+v, %v", named, found, err)
			}
		}
		in, reported := b.node.States()
		if !maps.Equal(in, map[store.State]int{store.Closed: 2, store.Removed: 1}) || reported != 1 || !b.node.Serves() {
			t.Errorf("it has %v, %d reported", in, reported)
		}
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
		if b.node.Serves() {
			t.Error("a node that has stopped serves")
		}
	})
}

// Making a home takes a while, and one is made at a time: two would be given
// the same users. A node that stops has made it by then, or taken it away.
func TestHomesAreMadeOneAtATime(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, nil, lives)
		b.machine.slow = time.Second
		made := make(chan error, 3)
		for _, name := range []string{"one.example", "two.example", "two.example"} {
			go func() {
				_, err := b.node.Create(t.Context(), name)
				made <- err
			}()
			synctest.Wait()
		}
		within, done := context.WithTimeout(t.Context(), time.Millisecond)
		defer done()
		if _, err := b.node.Create(within, "late.example"); !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("whoever gives up waiting is told %v", err)
		}
		// Nobody takes one away that is being made.
		listed, err := b.node.List()
		if err != nil || len(listed) != 1 {
			t.Fatalf("%+v, %v", listed, err)
		}
		if err := b.node.Remove(within, listed[0].ID); !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("one that is being made was removed: %v", err)
		}
		for i, taken := range []bool{false, false, true} {
			if err := <-made; errors.Is(err, ErrNameTaken) != taken || err != nil != taken {
				t.Errorf("%d: %v", i, err)
			}
		}
		b.did("add one.example", "make /srv/homes/ 50000 50001", "row closed", "add two.example", "make /srv/homes/ 50002 50003", "row closed")

		b = with(t, nil, lives)
		b.machine.slow = time.Second
		go func() {
			_, err := b.node.Create(t.Context(), "one.example")
			made <- err
		}()
		synctest.Wait()
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
		if did := b.take(); !slices.Equal(did, []string{"add one.example", "make /srv/homes/ 50000 50001", "row closed"}) {
			t.Errorf("it had done %v as the node stopped", did)
		}
		if err := <-made; err != nil {
			t.Error(err)
		}
		if _, err := b.node.Create(t.Context(), "late.example"); err == nil || !strings.Contains(err.Error(), "stopping") {
			t.Errorf("a node that has stopped made a home: %v", err)
		}
	})
}

// What is not made whole is taken away again. Where that fails too it is found
// by its row, and its users are nobody else's meanwhile.
func TestAHomeThatIsNotMadeWholeIsInNobodysWay(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, nil, lives)
		b.machine.fails = errors.New("there is no room")
		if _, err := b.node.Create(t.Context(), host); err == nil || strings.Contains(err.Error(), "home remove") {
			t.Errorf("it is told %v", err)
		}
		b.did("add "+host, "make /srv/homes/ 50000 50001", "unmake", "row gone")
		b.machine.unmakes = func(context.Context) error { return errors.New("the engine is not there") }
		_, err := b.node.Create(t.Context(), host)
		listed, _ := b.node.List()
		if len(listed) != 1 || listed[0].State != store.Removed || err == nil || !strings.Contains(err.Error(), "home remove "+listed[0].ID) {
			t.Fatalf("it is told %v, and %+v is listed", err, listed)
		}
		b.did("add "+host, "make /srv/homes/ 50002 50003", "unmake")
		b.machine.fails = nil
		if _, err := b.node.Create(t.Context(), "other.example"); err != nil {
			t.Error(err)
		}
		b.did("add other.example", "make /srv/homes/ 50000 50001", "row closed")
		// Asked again, what is left goes first.
		if _, err := b.node.Create(t.Context(), host); err == nil {
			t.Error("another was made over what is left")
		}
		b.did("unmake")
		b.machine.unmakes = nil
		if _, err := b.node.Create(t.Context(), host); err != nil {
			t.Error(err)
		}
		b.did("unmake", "row gone", "add "+host, "make /srv/homes/ 50002 50003", "row closed")
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
	// The next node has it by its row, and an operator takes it away.
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Removed}}, lives)
		if err := b.node.Remove(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.did("unmake", "row gone")
	})
}

// An engine that answers nobody has nobody wait for ever, a node that stops
// least of all.
func TestANodeStopsWhateverAnOperatorHasItDo(t *testing.T) {
	never := func(ctx context.Context) error {
		<-ctx.Done()
		return ctx.Err()
	}
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed}}, lives)
		b.enter().Leave()
		b.machine.fails, b.machine.unmakes = errors.New("there is no room"), never
		made := make(chan error)
		go func() {
			_, err := b.node.Create(t.Context(), "other.example")
			made <- err
		}()
		synctest.Wait()
		began := time.Now()
		stopped := make(chan error)
		go func() { stopped <- b.node.Stop(t.Context()) }()
		// The home that is open does not wait for that.
		b.is(store.Closed)
		if err := <-made; err == nil {
			t.Error("it was made")
		}
		if err := <-stopped; err != nil || time.Since(began) != cleanWithin {
			t.Errorf("it stopped with %v, after %s", err, time.Since(began))
		}
	})
	// What is under way with a home is ended, and has ended before the node.
	on(t, func(b bench) {
		b.machine.asks = func(ctx context.Context, _ store.Home) (string, error) {
			<-ctx.Done()
			time.Sleep(3 * time.Second) // As long as that takes.
			b.deeds.did("its program is gone")
			return "", context.Cause(ctx)
		}
		asked := make(chan error)
		go func() {
			_, err := b.node.SetupLink(b.Context(), "one")
			asked <- err
		}()
		synctest.Wait()
		stopped := make(chan struct{})
		go func() {
			defer close(stopped)
			if err := b.node.Stop(b.Context()); err != nil {
				b.Error(err)
			}
			b.deeds.did("the node has stopped")
		}()
		if err := <-asked; !errors.Is(err, errStopping) {
			b.Errorf("whoever asked is told %v", err)
		}
		<-stopped
		b.did("setup-link", "its program is gone", "the node has stopped")
		for what, does := range map[string]func() error{
			"a link": func() error { _, err := b.node.SetupLink(b.Context(), "one"); return err },
			"a home": func() error { _, err := b.node.Create(b.Context(), "late.example"); return err },
			"a bar": func() error {
				_, err := b.node.Bar(b.Context(), "one")
				return err
			},
		} {
			if err := does(); !errors.Is(err, errStopping) {
				b.Errorf("%s is had of a node that has stopped: %v", what, err)
			}
		}
	}, lives)
	// Where it does not end, whoever stops the node hears of that.
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed}}, lives)
		b.machine.asks = func(context.Context, store.Home) (string, error) {
			time.Sleep(time.Hour)
			return "", nil
		}
		go func() { _, _ = b.node.SetupLink(t.Context(), "one") }()
		synctest.Wait()
		within, done := context.WithTimeout(t.Context(), time.Second)
		defer done()
		if err := b.node.Stop(within); !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("it stopped with %v", err)
		}
		time.Sleep(time.Hour)
	})
}

// A home that ended with a fault, or found another's lease, may have a lease
// that stands, and whoever has it the home's files.
func TestAHomeIsNotRemovedWhileALeaseMayStand(t *testing.T) {
	for _, one := range []struct {
		what  string
		start func(*fake)
		waits bool
	}{
		{"held", ends(75), true}, {"faulted", ends(70), true}, {"killed", func(p *fake) {
			p.exit = control.Exit{Signal: syscall.SIGKILL}
			close(p.ended)
			close(p.lines)
		}, true}, {"refused", ends(78), false}, {"closed", lives, false},
	} {
		on(t, func(b bench) {
			if visit, err := b.node.Enter(b.Context(), host); err == nil {
				visit.Leave()
			}
			if err := b.node.Close(b.Context(), "one"); err != nil {
				b.Error(err)
			}
			b.take()
			if one.waits {
				for _, wait := range []time.Duration{0, leaseFor - time.Millisecond} {
					time.Sleep(wait)
					if err := b.node.Remove(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), "lease") {
						b.Errorf("one that %s was removed after %s: %v", one.what, wait, err)
					}
				}
				b.did()
				time.Sleep(time.Millisecond)
			}
			if err := b.node.Remove(b.Context(), "one"); err != nil {
				b.Errorf("one that %s: %v", one.what, err)
			}
			b.did("row removed", "unmake", "row gone")
			b.home.state = store.Closed // For what is asked of every test's.
		}, one.start)
	}
	// Whatever ended one that ran as its node was killed, it is as little known.
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Open}, {ID: "two", Host: "two.example", State: store.Closed}}, lives)
		if err := b.node.Remove(t.Context(), "one"); err == nil {
			t.Error("one that ran was removed at once")
		}
		if until := time.Now().Add(leaseFor).UnixMilli(); b.rows.lease() != until {
			t.Errorf("it is written down until %d, and not until %d", b.rows.lease(), until)
		}
		if err := b.node.Remove(t.Context(), "two"); err != nil {
			t.Error(err)
		}
		time.Sleep(leaseFor)
		if err := b.node.Remove(t.Context(), "one"); err != nil {
			t.Error(err)
		}
	})
}

// A lease that may stand is one for as long, whatever becomes of the home or
// its node meanwhile: only a home that had it itself gives it back.
func TestALeaseThatMayStandIsNotForgotten(t *testing.T) {
	refused := func(b bench, what string) {
		b.Helper()
		if err := b.node.Remove(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), "lease") {
			b.Errorf("%s: it was removed: %v", what, err)
		}
	}
	for what, next := range map[string]func(*fake){"it refused": ends(78), "it was told to end first": silent} {
		on(t, func(b bench) {
			b.refused() // Another has its lease.
			until := time.Now().Add(leaseFor)
			if b.rows.lease() != until.UnixMilli() {
				b.Errorf("%s: it is written down until %d", what, b.rows.lease())
			}
			time.Sleep(5 * time.Second)
			go func() { _ = b.node.Open(b.Context(), "one") }()
			synctest.Wait()
			_ = b.node.Close(b.Context(), "one")
			refused(b, what)
			if b.rows.lease() != until.UnixMilli() {
				b.Errorf("%s: it is written down until %d then", what, b.rows.lease())
			}
			// The next node reads that.
			row := b.home.row
			row.State, row.Leased = store.Closed, b.rows.lease()
			next := with(b.T, []store.Home{row}, lives)
			refused(next, what+", by the next node")
			time.Sleep(time.Until(until))
			if err := next.node.Remove(b.Context(), "one"); err != nil {
				b.Error(err)
			}
		}, ends(75), next)
	}
	on(t, func(b bench) {
		b.refused()
		time.Sleep(time.Second)
		b.enter().Leave()
		if err := b.node.Close(b.Context(), "one"); err != nil || b.rows.lease() != 0 {
			b.Errorf("it gave its lease back, and is written down until %d: %v", b.rows.lease(), err)
		}
	}, ends(75), lives)
	// A clock that was set back does not have it stand for a year.
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, Leased: time.Now().Add(8_000 * time.Hour).UnixMilli()}}, lives)
		refused(b, "after a while")
		time.Sleep(leaseFor)
		if err := b.node.Remove(t.Context(), "one"); err != nil {
			t.Error(err)
		}
	})
}

// However often a node begins and the home refuses to open, the lease is over
// when it was to be over at first, and no sooner by any part of a moment.
func TestALeaseIsNoShorterEachTimeItIsWrittenDown(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		time.Sleep(123_456 * time.Nanosecond) // Seldom is it a whole millisecond.
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed}}, ends(75))
		b.refused()
		over := time.Now().Add(leaseFor)
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
		until := b.rows.lease()
		if time.UnixMilli(until).Before(over) || time.UnixMilli(until-1).After(over) {
			t.Errorf("a lease that is over at %s is written down as over at %s", over, time.UnixMilli(until))
		}
		for i := range 200 {
			time.Sleep(50*time.Millisecond + 1_777*time.Nanosecond)
			b = with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, Reported: i > 0, Leased: until}}, ends(78))
			if err := b.node.Open(t.Context(), "one"); err == nil {
				t.Error("it opened")
			}
			if is := b.rows.lease(); is != until {
				t.Fatalf("after %d times it is %d ms from what it was", i+1, is-until)
			}
			if err := b.node.Remove(t.Context(), "one"); err == nil {
				t.Fatalf("it was removed %s before that was over", time.Until(over))
			}
			if err := b.node.Stop(t.Context()); err != nil {
				t.Error(err)
			}
		}
		b = with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, Leased: until}}, lives)
		time.Sleep(time.Until(over) - time.Nanosecond)
		if err := b.node.Remove(t.Context(), "one"); err == nil {
			t.Error("it was removed a moment before that was over")
		}
		time.Sleep(time.Millisecond)
		if err := b.node.Remove(t.Context(), "one"); err != nil {
			t.Error(err)
		}
	})
	// Another that may have begun meanwhile makes it longer, and never shorter.
	now := time.Now()
	last := leaseOf(now.Add(time.Hour).UnixMilli(), now)
	for range 3 {
		next := last.longer(now)
		if next.until < last.until || next.over.Before(last.over) {
			t.Errorf("%+v is after %+v", next, last)
		}
		last, now = next, now.Add(-time.Minute) // Of a clock that is set back.
	}
}

func TestEveryHomeIsBarredUntilItsRestoreIsDeclared(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{
			{ID: "one", Host: host, State: store.Closed},
			{ID: "two", Host: "two.example", State: store.Closed}, {ID: "six", Host: "six.example", State: store.Moving},
			{ID: "ten", Host: "ten.example", State: store.Standby},
		}, next(time.Hour), lives)
		b.enter().Leave()
		for range 2 { // Barring what is barred is nothing, and it is held all the same.
			if held, err := b.node.Bar(t.Context()); err != nil || !slices.Equal(held, []string{"one", "two"}) {
				t.Errorf("%v are held, %v", held, err)
			}
		}
		// What a node that serves has of them may change, held or not.
		if parts, err := b.node.Parts(t.Context()); err == nil {
			t.Errorf("a snapshot is of %v", parts)
		}
		b.is(store.Barred)
		b.take()
		time.Sleep(24 * time.Hour)
		b.refused()
		b.did()
		// The second cannot declare it. The first has by then.
		b.machine.asks = func(_ context.Context, home store.Home) (string, error) {
			if home.ID == "two" {
				return "", errors.New("it is damaged")
			}
			return "rst_" + home.ID, nil
		}
		declared, skipped, err := b.node.Unbar(t.Context())
		if err == nil || !slices.Equal(declared, []Declared{{"one", "rst_one"}}) || !slices.Equal(skipped, []string{"six", "ten"}) {
			t.Errorf("%v, and not %v, %v", declared, skipped, err)
		}
		b.is(store.Open) // It was due meanwhile.
		if state := b.node.all["two"].now(); state != store.Barred {
			t.Errorf("one that is not declared is %s", state)
		}
		// One that is not barred is not declared, and one that is moving or on
		// standby is not barred.
		if _, _, err := b.node.Unbar(t.Context(), "one"); err == nil {
			t.Error("a home that is open was declared")
		}
		if held, err := b.node.Bar(t.Context(), "six"); err == nil || len(held) != 0 {
			t.Errorf("one that is moving was barred: %v", held)
		}
		if held, err := b.node.Bar(t.Context(), "ten"); err == nil || len(held) != 0 {
			t.Errorf("one that is on standby was barred: %v", held)
		}
		if held, err := b.node.Bar(t.Context(), "two", "none"); !errors.Is(err, ErrNoID) || len(held) != 0 {
			t.Errorf("one that is not there was barred: %v, %v", held, err)
		}
		// Each is barred by itself: where one is not, another is, and is told of.
		if held, err := b.node.Bar(t.Context(), "one", "six", "two"); err == nil || !strings.Contains(err.Error(), "six: the home is moving") || !slices.Equal(held, []string{"one", "two"}) {
			t.Errorf("%v are held, %v", held, err)
		}
		b.is(store.Barred)
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

// That nothing was declared is no restore of the homes there are, which
// whoever restored them would take it for.
func TestWhereNoHomeIsBarredNoneIsDeclared(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, state := range []store.State{store.Closed, store.Open, store.Moving, store.Standby} {
			b := with(t, []store.Home{{ID: "one", Host: host, State: state}}, lives)
			declared, skipped, err := b.node.Unbar(t.Context())
			if err == nil {
				t.Errorf("of one that is %s it is said that %v were declared", state, declared)
			}
			if !slices.Equal(skipped, []string{"one"}) {
				t.Errorf("one that is %s is not named: %v", state, skipped)
			}
		}
		for _, homes := range [][]store.Home{nil, {{ID: "one", Host: host, State: store.Removed}}} {
			b := with(t, homes, lives)
			if declared, _, err := b.node.Unbar(t.Context()); err != nil || len(declared) != 0 {
				t.Errorf("of a machine with no home: %v, %v", declared, err)
			}
		}
	})
}

// A restore of them all is under way before any home is held, holds each that is not
// declared by whichever node there is, and is over once nobody is held.
func TestARestoreOfAllHomesIsOverOnceNoneIsHeld(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		all := []store.Home{{ID: "one", Host: host, State: store.Closed}, {ID: "two", Host: "two.example", State: store.Closed}, {ID: "six", Host: "six.example", State: store.Moving}}
		b := with(t, all, lives)
		b.rows.breaks("restore begun")
		if held, err := b.node.Bar(t.Context()); err == nil || len(held) != 0 {
			t.Errorf("%v are held, and no restore is under way: %v", held, err)
		}
		b.did("restore begun")
		b.rows.breaks()
		if _, err := b.node.Bar(t.Context(), "one"); err != nil || b.rows.Restoring() {
			t.Errorf("a restore of one is one of all: %v", err)
		}
		b.did("row barred")
		if _, err := b.node.Bar(t.Context()); err != nil {
			t.Error(err)
		}
		b.did("restore begun", "row barred")
		if _, _, err := b.node.Unbar(t.Context(), "one"); err != nil || !b.rows.Restoring() {
			t.Errorf("one of two is declared, and it is over: %v", err)
		}
		if _, err := b.node.Create(t.Context(), "new.example"); !errors.Is(err, errRestoring) {
			t.Errorf("one is made meanwhile: %v", err)
		}
		// The next node has the rows of before, by which nobody is held.
		next := changed(t, all, func(_ *Config, next bench) { next.rows.declared = b.rows.declared }, lives)
		if one, two := next.node.all["one"].now(), next.node.all["two"].now(); one != store.Closed || two != store.Barred {
			t.Errorf("the next node has one %s, and the other %s", one, two)
		}
		next.take()
		if _, _, err := next.node.Unbar(t.Context(), "two"); err != nil {
			t.Error(err)
		}
		next.did("declare", "row declared", "restore over")
		if _, err := next.node.Create(t.Context(), "new.example"); err != nil {
			t.Error(err)
		}
		// Where all that there is is moving nobody is declared, and it is over by that.
		moves := changed(t, all[2:], func(_ *Config, b bench) { b.rows.declared = map[string]bool{} }, lives)
		if declared, skipped, err := moves.node.Unbar(t.Context()); err != nil || len(declared) != 0 || !slices.Equal(skipped, []string{"six"}) || moves.rows.Restoring() {
			t.Errorf("%v, and not %v, %v", declared, skipped, err)
		}
	})
}

func TestAMachineThatIsBeingRestoredHoldsEveryHome(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := changed(t, []store.Home{
			{ID: "one", Host: host, State: store.Open}, {ID: "two", Host: "two.example", State: store.Barred},
			{ID: "six", Host: "six.example", State: store.Moving}, {ID: "ten", Host: "ten.example", State: store.Standby},
		}, func(_ *Config, b bench) { b.rows.declared = map[string]bool{} }, lives)
		b.is(store.Barred)
		time.Sleep(time.Hour)
		b.refused()
		if did := b.take(); len(did) != 2 || did[1] != "row barred" {
			t.Errorf("it did %v", did)
		}
		if moving, standby := b.node.all["six"].now(), b.node.all["ten"].now(); moving != store.Moving || standby != store.Standby {
			t.Errorf("one that was moving is %s, and one on standby %s", moving, standby)
		}
		// Nor is one made that would open with nothing declared of it.
		if id, err := b.node.Create(t.Context(), "new.example"); !errors.Is(err, errRestoring) {
			t.Errorf("%q was made: %v", id, err)
		}
		b.did()
	})
}

// An operator's command while no node serves opens nothing.
func TestANodeThatIsAloneOpensNoHomeByItself(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := changed(t, []store.Home{
			{ID: "one", Host: host, State: store.Closed, NextWake: due(time.Now().Add(time.Hour))},
			{ID: "two", Host: "two.example", State: store.Open},
		}, func(c *Config, _ bench) { c.Alone = true }, lives)
		if did := b.take(); !slices.Equal(did, []string{"row closed 0"}) {
			t.Errorf("it did %v", did)
		}
		if _, err := b.node.SetupLink(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		time.Sleep(24 * time.Hour)
		b.did("setup-link")
		if parts, err := b.node.Parts(t.Context()); err != nil || len(parts) != 2 {
			t.Errorf("a snapshot is of %v, %v", parts, err)
		}
		if err := b.node.Open(t.Context(), "one"); err == nil {
			t.Error("it opened a home")
		}
		b.did()
	})
}

func TestTheListIsWhatAnOperatorMaySee(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		at := due(time.Now().Add(time.Hour))
		b := with(t, []store.Home{
			{ID: "one", Host: host, State: store.Closed, NextWake: at},
			{ID: "three", Host: "a.example", State: store.Closed, Reported: true},
		}, lives)
		listed, err := b.node.List()
		if err != nil || len(listed) != 2 || listed[0].ID != "three" || !listed[0].Reported || listed[0].NextWake != nil || listed[0].Bytes != 5 ||
			listed[1].Host != host || listed[1].State != store.Closed || *listed[1].NextWake != at.V || listed[1].Reported {
			t.Errorf("%+v, %v", listed, err)
		}
	})
}

// barrier is contracts/vectors/restore_barrier.json, which every side that
// spells any of a restore is held to.
type barrier struct {
	DeclaredPrefix string `json:"declared_prefix"`
	CountPrefix    string `json:"count_prefix"`
	IDPattern      string `json:"id_pattern"`
	Outputs        struct {
		Accepted []struct {
			Declared    [][2]string
			Output, Why string
		}
		Refused []struct{ Output, Why string }
	}
}

func TestADeclaredRestoreIsReadAndWrittenAsItIsPinned(t *testing.T) {
	text, err := os.ReadFile(filepath.Join("..", "..", "..", "contracts", "vectors", "restore_barrier.json"))
	if err != nil {
		t.Fatal(err)
	}
	var pinned barrier
	if err := json.Unmarshal(text, &pinned); err != nil {
		t.Fatal(err)
	}
	if pinned.DeclaredPrefix != declaredPrefix || pinned.CountPrefix != countPrefix || regexp.MustCompile(pinned.IDPattern).String() != restoreID.String() {
		t.Errorf("it is spelled another way: %+v", pinned)
	}
	if len(pinned.Outputs.Accepted) == 0 || len(pinned.Outputs.Refused) == 0 {
		t.Fatal("there is nothing to be held to")
	}
	for _, one := range pinned.Outputs.Accepted {
		var want []Declared
		for _, pair := range one.Declared {
			want = append(want, Declared{pair[0], pair[1]})
		}
		got, err := ReadDeclared(one.Output)
		if err != nil || !slices.Equal(got, want) {
			t.Errorf("%s: %v, %v", one.Why, got, err)
		}
		if again, err := ReadDeclared(WriteDeclared(want)); err != nil || !slices.Equal(again, want) {
			t.Errorf("%s: written and read, it is %v, %v", one.Why, again, err)
		}
	}
	for why, output := range map[string]string{
		"less than none": "CYFR_RESTORE_DECLARED=-1\n", "less than none, and then one": "CYFR_RESTORE_DECLARED=-1\nCYFR_RESTORE_ID=a:rst_1\nCYFR_RESTORE_DECLARED=1\n",
		"one before it is":   "CYFR_RESTORE_DECLARED=1\nCYFR_RESTORE_ID=a:rst_1\n",
		"none, and then one": "CYFR_RESTORE_DECLARED=0\nCYFR_RESTORE_ID=a:rst_1\nCYFR_RESTORE_DECLARED=1\n", "a count past any": "CYFR_RESTORE_DECLARED=4294967296\n",
	} {
		if got, err := ReadDeclared(output); err == nil {
			t.Errorf("%s: %v", why, got)
		}
	}
	for _, one := range pinned.Outputs.Refused {
		if got, err := ReadDeclared(one.Output); err == nil {
			t.Errorf("%s: %v", one.Why, got)
		}
	}
}
