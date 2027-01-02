// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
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
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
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
				_, err := b.node.Enter(t.Context(), host, someone)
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
		b.did("row draining", "terminate", "row closed 7, not due", "row removed", "unmake, disks too")
		b.is(store.Removed)
		if _, err := b.node.Enter(t.Context(), host, someone); !errors.Is(err, ErrUnknown) {
			t.Errorf("its name leads to it: %v", err)
		}
		if id, _, is := b.node.Named(host); is {
			t.Errorf("its name is still that of %s", id)
		}
		// Its name is nobody's before it is all gone.
		if _, err := b.node.Create(t.Context(), host); err == nil || !strings.Contains(err.Error(), "something holds it") {
			t.Errorf("another is at its name: %v", err)
		}
		b.did("row removed", "unmake, disks too")
		// Asked again, it is taken away whole.
		b.machine.unmakes = nil
		if err := b.node.Remove(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.did("custody", "row removed", "unmake, disks too", "row gone")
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
		b.did("custody", "row removed", "recall", "unmake, disks too", "row gone")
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
	// One that is barred goes as any does, which may be all that is left to do with it. What it
	// keeps here stays where it may have been put back, and is another node's by its claim.
	for what, one := range map[string]struct {
		home   store.Home
		others bool
		did    string
	}{
		"barred":                           {store.Home{State: store.Barred}, false, "unmake, disks too"},
		"barred, and another's":            {store.Home{State: store.Barred}, true, "unmake"},
		"put back":                         {store.Home{State: store.Barred, Held: true}, false, "unmake, disks too"},
		"put back, and another's":          {store.Home{State: store.Barred, Held: true}, true, "unmake"},
		"put back, declared and another's": {store.Home{State: store.Closed, Declared: true}, true, "unmake"},
	} {
		synctest.Test(t, func(t *testing.T) {
			one.home.ID, one.home.Host = "one", host
			b := with(t, []store.Home{one.home}, lives)
			b.machine.others = one.others
			if err := b.node.Remove(t.Context(), "one"); err != nil {
				t.Errorf("%s: %v", what, err)
			}
			did := []string{"row removed", one.did, "row gone"}
			if one.home.State == store.Barred { // Its keyring may be the last, and be known as none.
				did = append([]string{"custody"}, did...)
			}
			b.did(did...)
		})
	}
	for state, says := range map[store.State]string{store.Moving: errMoving.Error()} {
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
		if is, err := b.node.Unbar(b.Context()); err != nil || len(is.Declared) != 1 {
			b.Errorf("%v, %v", is.Declared, err)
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
		made := make(chan error, 1)
		duplicates := make(chan error, 2)
		for _, attempt := range []struct {
			name   string
			result chan<- error
		}{
			{"one.example", made},
			{"two.example", duplicates},
			{"two.example", duplicates},
		} {
			go func() {
				_, err := b.node.Create(t.Context(), attempt.name)
				attempt.result <- err
			}()
			synctest.Wait()
		}
		within, done := context.WithTimeout(t.Context(), time.Millisecond)
		defer done()
		if _, err := b.node.Create(within, "late.example"); !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("whoever gives up waiting is told %v", err)
		}
		// Nobody takes one away that is being made.
		listed := b.node.List()
		if len(listed) != 1 {
			t.Fatalf("%+v", listed)
		}
		if err := b.node.Remove(within, listed[0].ID); !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("one that is being made was removed: %v", err)
		}
		if err := <-made; err != nil {
			t.Errorf("one.example: %v", err)
		}
		first, second := <-duplicates, <-duplicates
		if errors.Is(first, ErrNameTaken) {
			first, second = second, first
		}
		if first != nil || !errors.Is(second, ErrNameTaken) {
			t.Errorf("two.example: want one success and one name refusal, got %v and %v", first, second)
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
		listed := b.node.List()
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
		b.did("row removed", "unmake, disks too")
		b.machine.unmakes = nil
		if _, err := b.node.Create(t.Context(), host); err != nil {
			t.Error(err)
		}
		b.did("row removed", "unmake, disks too", "row gone", "add "+host, "make /srv/homes/ 50002 50003", "row closed")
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
		b.did("custody", "row removed", "unmake, disks too", "row gone")
	})
	// What is left of one that a transfer or a standby has is not its operator's to take
	// away, nor what its programs keep: whose those are is another node's to say.
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Removed}}, lives)
		b.rows.breaks("row removed")
		if err := b.node.Remove(t.Context(), "one"); err == nil {
			t.Error("it was removed")
		}
		b.did("custody", "row removed")
	})
}

// A keyring that is whole, and that no teller serves by since its import was cut off, may be the last that
// opens the home. Its operator is told so before it goes, however the home stands here, and also where that
// import could be done again: whoever removes the home was not told that it could. By their second word it
// goes, as it does once another node has said that it has the home.
func TestAKeyringThatMayBeTheLastGoesByASecondWord(t *testing.T) {
	for _, state := range []store.State{store.Barred, store.Removed} {
		synctest.Test(t, func(t *testing.T) {
			b := with(t, []store.Home{{ID: "one", Host: host, State: state}}, lives)
			b.machine.custody = func(context.Context, string) error { return &CutOff{} }
			if err := b.node.Remove(t.Context(), "one"); !errors.Is(err, ErrLast) || !strings.Contains(err.Error(), "deletes a keyring") || !strings.Contains(err.Error(), "node unbar") {
				t.Errorf("it is told %v", err)
			}
			b.did("custody")
			b.is(state)
			if err := b.node.RemoveLast(t.Context(), "one"); err != nil {
				t.Error(err)
			}
			b.did("row removed", "unmake, disks too", "row gone")
		})
	}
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
			if visit, err := b.node.Enter(b.Context(), host, someone); err == nil {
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
			b.did("row removed", "unmake, disks too", "row gone")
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
			if held, err := b.node.Bar(t.Context(), "two", "one"); err != nil || !slices.Equal(held, []string{"one", "two"}) {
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
		is, err := b.node.Unbar(t.Context())
		declared, skipped := is.Declared, is.Skipped
		if err == nil || !slices.Equal(declared, []Declared{{"one", "rst_one"}}) || !slices.Equal(skipped, []string{"six", "ten"}) {
			t.Errorf("%v, and not %v, %v", declared, skipped, err)
		}
		b.is(store.Open) // It was due meanwhile.
		if state := b.node.all["two"].now(); state != store.Barred {
			t.Errorf("one that is not declared is %s", state)
		}
		// One that is not barred is not declared, and one that is moving or on
		// standby is not barred.
		if _, err := b.node.Unbar(t.Context(), "one"); err == nil {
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

// Whose a home is by its claim is asked before its restore is declared, whatever its row says. One
// that is another's is not declared, and no restore waits for it. While nobody answers, nothing
// is done with it, and nothing of it is deleted. Where there is nobody to ask, that is said.
func TestAHomeIsDeclaredOnlyIfItIsThisNodesByItsClaim(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		rows := []store.Home{
			{ID: "one", Host: "one.example", State: store.Barred, Held: true},
			{ID: "two", Host: "two.example", State: store.Barred, Held: true},
			{ID: "six", Host: "six.example", State: store.Moving, Held: true, Replicated: true},
		}
		b := with(t, rows, lives)
		b.machine.asks = func(_ context.Context, home store.Home) (string, error) { return "rst_" + home.ID, nil }
		b.machine.stored = func() (Stored, error) { return Stored{}, nil }
		silent := errors.New("it does not answer")
		b.machine.whose = func(store.Home) (restored.Is, error) { return restored.Is{}, silent }
		if is, err := b.node.Unbar(t.Context()); !errors.Is(err, silent) || !strings.Contains(err.Error(), "is held as before") || len(is.Declared)+len(is.Elsewhere) != 0 {
			t.Errorf("%+v, %v", is, err)
		}
		if err := b.node.Remove(t.Context(), "one"); !errors.Is(err, silent) || b.node.all["one"].now() != store.Barred || !b.node.all["one"].isHeld() {
			t.Errorf("it is removed: %v", err)
		}
		b.machine.whose = func(home store.Home) (restored.Is, error) {
			if home.ID == "one" {
				return restored.Is{What: restored.Ours, Claimed: true, Why: "it is here"}, nil
			}
			return restored.Is{What: restored.Elsewhere, Claimed: true, Why: "it is there"}, nil
		}
		is, err := b.node.Unbar(t.Context())
		if err != nil || !slices.Equal(is.Declared, []Declared{{"one", "rst_one"}}) || !slices.Equal(is.Elsewhere, []Another{{"six", "it is there"}, {"two", "it is there"}}) || is.Unasked {
			t.Errorf("%+v, %v", is, err)
		}
		for id, state := range map[string]store.State{"one": store.Closed, "two": store.Barred, "six": store.Moving} {
			if home := b.node.all[id]; home.now() != state || home.isHeld() || !home.told().Replicated {
				t.Errorf("%s is %s, held: %v, by %+v", id, home.now(), home.isHeld(), home.told())
			}
		}
		// Asked again it is as it was.
		if is, err := b.node.Unbar(t.Context()); err != nil || len(is.Declared) != 0 || !slices.Equal(is.Elsewhere, []Another{{"two", "it is there"}}) {
			t.Errorf("%+v, %v", is, err)
		}

		// One that is closed is asked about only by its name, and is none to declare.
		if is, err := b.node.Unbar(t.Context(), "one"); err == nil || !strings.Contains(err.Error(), "the home is closed") || len(is.Declared)+len(is.Elsewhere) != 0 {
			t.Errorf("%+v, %v", is, err)
		}
		b.machine.whose = func(store.Home) (restored.Is, error) {
			return restored.Is{What: restored.Elsewhere, Claimed: true, Why: "it is there"}, nil
		}
		if is, err := b.node.Unbar(t.Context(), "one"); err != nil || !slices.Equal(is.Elsewhere, []Another{{"one", "it is there"}}) || b.node.all["one"].now() != store.Closed {
			t.Errorf("%+v, %v", is, err)
		}

		b = with(t, rows[:1], lives)
		b.machine.asks = func(_ context.Context, home store.Home) (string, error) { return "rst_" + home.ID, nil }
		if is, err := b.node.Unbar(t.Context()); err != nil || len(is.Declared) != 1 || !is.Unasked {
			t.Errorf("with nobody to ask: %+v, %v", is, err)
		}
	})
}

// A node that was put back whole has homes that open, one that nothing here opens, and one whose restore
// cannot be declared. Without a name all that can be are declared, wherever the two come among them. The
// one stays barred, and no restore waits for it; the other is named, and waits. By its name the one is
// refused.
func TestOneHomeHoldsUpNoOtherAsAllAreDeclared(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var rows []store.Home
		for _, id := range []string{"1", "2", "3", "4", "5"} {
			rows = append(rows, store.Home{ID: id, Host: "at" + id + ".example", State: store.Barred, Held: true, Replicated: true})
		}
		b := with(t, rows, lives)
		b.machine.stored = func() (Stored, error) { return Stored{}, nil }
		asked := ""
		b.machine.whose = func(home store.Home) (restored.Is, error) {
			asked = home.ID
			return restored.Is{What: restored.Ours, Claimed: true, Why: "it is here"}, nil
		}
		b.machine.custody = func(_ context.Context, what string) error {
			if what == "custody" && asked == "1" {
				return ErrKeyless
			}
			return nil
		}
		b.machine.asks = func(_ context.Context, home store.Home) (string, error) {
			if home.ID == "3" {
				return "", errors.New("it is damaged")
			}
			return "rst_" + home.ID, nil
		}
		is, err := b.node.Unbar(t.Context())
		if want := []Declared{{"2", "rst_2"}, {"4", "rst_4"}, {"5", "rst_5"}}; !slices.Equal(is.Declared, want) || !slices.Equal(is.Keyless, []string{"1"}) || is.CutOff != nil || is.Fetched != nil {
			t.Errorf("%+v", is)
		}
		if err == nil || err.Error() != "3: it is damaged" {
			t.Errorf("it fails by %v", err)
		}
		for id, held := range map[string]bool{"1": false, "3": true} {
			if home := b.node.all[id]; home.now() != store.Barred || home.isHeld() != held {
				t.Errorf("%s is %s, held: %t", id, home.now(), home.isHeld())
			}
		}
		if is, err := b.node.Unbar(t.Context(), "1"); !errors.Is(err, ErrKeyless) || len(is.Keyless) != 0 {
			t.Errorf("%+v, %v", is, err)
		}
		// Where the object storage does not answer it is not asked for each of them.
		b = with(t, rows, lives)
		times := 0
		b.machine.whose = func(store.Home) (restored.Is, error) { times++; return restored.Is{}, replica.ErrSilent }
		if is, err := b.node.Unbar(t.Context()); !errors.Is(err, replica.ErrSilent) || len(is.Declared) != 0 || times != 1 {
			t.Errorf("%+v, %v, asked %d times", is, err, times)
		}
	})
}

// Of a home that is this node's by its claim, and whose import was cut off, the restore is declared once that
// is done again, by the one command that is typed for any home. Where it cannot be, the home stays barred, and
// is told as one whose keyring is here: beside the others, or by its name.
func TestAnImportThatWasCutOffIsOverAsTheRestoreIsDeclared(t *testing.T) {
	for name, over := range map[string]error{"it is done again": nil, "what it came by is not here": &CutOff{Why: "it is lost"}} {
		for _, named := range [][]string{nil, {"one"}} {
			t.Run(fmt.Sprintf("%s, by its name: %t", name, named != nil), func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					b := with(t, []store.Home{{ID: "one", Host: host, State: store.Barred, Held: true, Replicated: true}}, lives)
					b.machine.whose = func(store.Home) (restored.Is, error) {
						return restored.Is{What: restored.Ours, Claimed: true}, nil
					}
					b.machine.custody = func(_ context.Context, what string) error {
						if what == "custody" {
							return &CutOff{}
						}
						return over
					}
					b.machine.asks = func(context.Context, store.Home) (string, error) { return "rst_1", nil }
					is, err := b.node.Unbar(t.Context(), named...)
					if over == nil {
						if err != nil || !slices.Equal(is.Declared, []Declared{{"one", "rst_1"}}) {
							t.Errorf("%+v, %v", is, err)
						}
						b.did("custody", "finishes", "declare", "row declared")
						b.is(store.Closed)
						return
					}
					b.is(store.Barred)
					said := ""
					switch {
					case named != nil && err != nil:
						said = err.Error()
					case named == nil && err == nil && len(is.CutOff) == 1 && is.CutOff[0].Home == "one":
						said = is.CutOff[0].Why
					}
					if !strings.Contains(said, "the keyring of the home is here, and may be the last") || !strings.Contains(said, "it is lost") || strings.Contains(said, "nothing that opens the home is here") || is.Declared != nil || is.Keyless != nil {
						t.Errorf("%+v, %v", is, err)
					}
				})
			})
		}
	}
}

// The import is done again and is cut off once more, as where the disk is full. Its operator reads that, and not
// that the home has no file here, which is so of every one that has yet to open: what they would do about that
// is to remove it. Nor is a restore declared where a file is here: a home that is closed goes by one word, and
// its keyring may be the last.
func TestAnImportThatIsCutOffAgainIsWhyNoRestoreIsDeclared(t *testing.T) {
	for _, lacks := range []bool{true, false} {
		for _, named := range [][]string{nil, {"one"}} {
			synctest.Test(t, func(t *testing.T) {
				b := with(t, []store.Home{{ID: "one", Host: host, State: store.Barred, Held: true, Replicated: true}}, lives)
				b.machine.lacks = lacks
				b.machine.whose = func(store.Home) (restored.Is, error) {
					return restored.Is{What: restored.Ours, Claimed: true}, nil
				}
				b.machine.custody = func(_ context.Context, what string) error {
					if what == "custody" {
						return &CutOff{}
					}
					return fmt.Errorf("%w: the disk is full", errUnfinished)
				}
				b.machine.asks = func(context.Context, store.Home) (string, error) {
					if lacks {
						return "", errors.New("there is no home in the folder")
					}
					return "rst_1", nil
				}
				is, err := b.node.Unbar(t.Context(), named...)
				if !errors.Is(err, errUnfinished) || !strings.Contains(err.Error(), "the disk is full") || is.Declared != nil || is.Fetched != nil {
					t.Errorf("without a file: %t: %+v, %v", lacks, is, err)
				}
				b.did("custody", "finishes")
				b.is(store.Barred)
			})
		}
	}
}

// A home that is this node's by its claim, and that its teller can open, has no file here that a restore could
// be declared of, as where it came since the backup. It opens by what the object storage has of it, and no
// restore of it is declared. One without its keys is not opened so, nor one that is in no object storage.
func TestAHomeWithNoFileHereIsFetchedAndNotDeclared(t *testing.T) {
	for name, one := range map[string]struct {
		claimed bool
		keys    error
		fetched bool
	}{"its teller has its keys": {true, nil, true}, "its teller has none": {true, ErrKeyless, false}, "it was here alone": {false, nil, false}} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				b := with(t, []store.Home{{ID: "one", Host: host, State: store.Barred, Held: true, Replicated: one.claimed}}, lives)
				b.machine.lacks = true
				b.machine.whose = func(store.Home) (restored.Is, error) {
					return restored.Is{What: restored.Ours, Claimed: one.claimed}, nil
				}
				b.machine.custody = func(context.Context, string) error { return one.keys }
				b.machine.asks = func(context.Context, store.Home) (string, error) {
					return "", errors.New("there is no home in the folder")
				}
				is, err := b.node.Unbar(t.Context())
				if (err == nil) != one.claimed || slices.Equal(is.Fetched, []string{"one"}) != one.fetched || is.Declared != nil {
					t.Errorf("%+v, %v", is, err)
				}
				if !one.fetched {
					b.is(store.Barred)
					return
				}
				b.is(store.Closed)
				b.enter().Leave()
				if err := b.node.Stop(t.Context()); err != nil {
					t.Error(err)
				}
			})
		})
	}
}

// The files of a home that comes back are taken away first where a restore of them was declared,
// and stay else.
func TestWhatWasPutBackGivesWayToAHomeThatComesBack(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for declared, want := range map[bool][]string{true: {"empties"}, false: nil} {
			b := with(t, []store.Home{{ID: "one", Host: host, State: store.Moving, Declared: declared, Replicated: true}}, lives)
			b.take()
			if err := b.node.Renews(t.Context(), "one"); err != nil {
				t.Error(err)
			}
			b.did(want...)
		}
	})
}

// A home that is held and on its way stays after all, and is barred: nobody opens it before
// its restore is declared, and it may be removed. One that is another node's by now is waited
// for no more, and stays on its way.
func TestAHomeThatIsHeldAndOnItsWayIsNotOpenedByStaying(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		held := store.Home{ID: "one", Host: host, State: store.Moving, Held: true}
		b := with(t, []store.Home{held}, lives)
		to := store.State("")
		if err := b.node.Reclaim(t.Context(), "one", Closed, func(_, is store.State) error { to = is; return nil }); err != nil || to != store.Barred {
			t.Errorf("it is written down as %q, %v", to, err)
		}
		b.is(store.Barred)
		b.refused()
		if is, err := b.node.Unbar(t.Context()); err != nil || len(is.Declared) != 1 {
			t.Errorf("%v are declared, %v", is.Declared, err)
		}
		b.is(store.Closed)

		b = with(t, []store.Home{held}, lives)
		broken := errors.New("the disk says no")
		if err := b.node.Gone(t.Context(), "one", func(store.State) error { return broken }); !errors.Is(err, broken) || !b.node.all["one"].isHeld() {
			t.Errorf("it is held no more, and that is not written down: %v", err)
		}
		if err := b.node.Gone(t.Context(), "one", func(store.State) error { return nil }); err != nil {
			t.Error(err)
		}
		b.is(store.Moving)
		if is, err := b.node.Unbar(t.Context()); !errors.Is(err, ErrNoneHeld) || len(is.Declared) != 0 {
			t.Errorf("%v are declared, %v", is.Declared, err)
		}
	})
}

// A home that comes to be this node's again is as what is here of it: one whose files may be
// from before is barred, unless its restore is declared, and so is one that this node stood by
// for, or that is nobody's by its claim.
func TestWhatIsHereOfAHomeSaysHowItStays(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for what, one := range map[string]struct {
			home store.Home
			as   Stays
			is   store.State
		}{
			"as it was":                           {store.Home{State: store.Moving}, Closed, store.Closed},
			"put back":                            {store.Home{State: store.Moving}, PutBack, store.Barred},
			"put back, and declared":              {store.Home{State: store.Moving, Declared: true}, PutBack, store.Closed},
			"nobody's, though it is declared":     {store.Home{State: store.Moving, Declared: true}, Barred, store.Barred},
			"one that this node had stood by for": {store.Home{State: store.Standby}, Closed, store.Barred},
		} {
			one.home.ID, one.home.Host = "one", host
			b := with(t, []store.Home{one.home}, lives)
			var from, to store.State
			if err := b.node.Reclaim(t.Context(), "one", one.as, func(was, is store.State) error { from, to = was, is; return nil }); err != nil || from != one.home.State || to != one.is {
				t.Errorf("%s: it was %s, and is %s, %v", what, from, to, err)
			}
			b.is(one.is)
		}
	})
}

// That nothing was declared is no restore of the homes there are, which
// whoever restored them would take it for.
func TestWhereNoHomeIsBarredNoneIsDeclared(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, state := range []store.State{store.Closed, store.Open, store.Moving, store.Standby} {
			b := with(t, []store.Home{{ID: "one", Host: host, State: state}}, lives)
			is, err := b.node.Unbar(t.Context())
			declared, skipped := is.Declared, is.Skipped
			if err == nil {
				t.Errorf("of one that is %s it is said that %v were declared", state, declared)
			}
			if !slices.Equal(skipped, []string{"one"}) {
				t.Errorf("one that is %s is not named: %v", state, skipped)
			}
		}
		for _, homes := range [][]store.Home{nil, {{ID: "one", Host: host, State: store.Removed}}} {
			b := with(t, homes, lives)
			if is, err := b.node.Unbar(t.Context()); err != nil || len(is.Declared) != 0 {
				t.Errorf("of a machine with no home: %v, %v", is.Declared, err)
			}
		}
	})
}

// The rows were put back: each home that is held is by its row, and is until its own restore
// is declared, by whichever node there is. One that was on its way to another node is
// declared too, and is on its way still: it opens here by its restore, if it stays.
func TestAMachineThatIsBeingRestoredHoldsEveryHome(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := changed(t, []store.Home{
			{ID: "one", Host: host, State: store.Barred, Held: true}, {ID: "two", Host: "two.example", State: store.Barred, Held: true},
			{ID: "six", Host: "six.example", State: store.Moving, Held: true, Replicated: true}, {ID: "ten", Host: "ten.example", State: store.Standby},
		}, func(_ *Config, b bench) { b.rows.restoring = true }, lives)
		time.Sleep(time.Hour)
		b.refused()
		// Nor is one made that would open with nothing declared of it.
		if id, err := b.node.Create(t.Context(), "new.example"); !errors.Is(err, errRestoring) {
			t.Errorf("%q was made: %v", id, err)
		}
		b.did()
		b.machine.asks = func(_ context.Context, home store.Home) (string, error) { return "rst_" + home.ID, nil }
		if _, err := b.node.Unbar(t.Context(), "ten"); !errors.Is(err, errStandby) {
			t.Errorf("one that is another's is declared: %v", err)
		}
		if is, err := b.node.Unbar(t.Context(), "one"); err != nil || len(is.Declared) != 1 {
			t.Errorf("%v, %v", is.Declared, err)
		}
		is, err := b.node.Unbar(t.Context())
		declared, skipped := is.Declared, is.Skipped
		if err != nil || !slices.Equal(declared, []Declared{{"six", "rst_six"}, {"two", "rst_two"}}) || !slices.Equal(skipped, []string{"one", "ten"}) {
			t.Errorf("%v, and not %v, %v", declared, skipped, err)
		}
		b.did("declare", "row declared", "declare", "row declared", "declare", "row declared")
		six := b.node.all["six"]
		if state := six.now(); state != store.Moving {
			t.Errorf("one that was on its way is %s", state)
		}
		if _, err := b.node.Unbar(t.Context(), "six"); !errors.Is(err, errMoving) {
			t.Errorf("it is declared twice: %v", err)
		}
		if err := b.node.Reclaim(t.Context(), "six", PutBack, func(_, _ store.State) error { return nil }); err != nil {
			t.Error(err)
		}
		six.mu.Lock()
		defer six.mu.Unlock()
		if six.state != store.Closed || !six.declared {
			t.Errorf("it stays, is %s, and opens by its restore: %v", six.state, six.declared)
		}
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

// One that cannot be measured is in the list with the others, and the reason beside it.
func TestTheListIsWhatAnOperatorMaySee(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		at := due(time.Now().Add(time.Hour))
		b := with(t, []store.Home{
			{ID: "one", Host: host, State: store.Closed, NextWake: at},
			{ID: "three", Host: "a.example", State: store.Closed, Reported: true},
			{ID: "damaged", Host: "damaged.example", State: store.Closed},
		}, lives)
		b.machine.damaged = "damaged"
		listed := b.node.List()
		if len(listed) != 3 || listed[0].ID != "three" || !listed[0].Reported || listed[0].NextWake != nil || listed[0].Bytes != 5 || listed[0].Unmeasured != nil ||
			listed[1].Unmeasured == nil || listed[1].Bytes != 0 || listed[1].State != store.Closed ||
			listed[2].Host != host || listed[2].State != store.Closed || *listed[2].NextWake != at.V || listed[2].Reported {
			t.Errorf("%+v", listed)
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
