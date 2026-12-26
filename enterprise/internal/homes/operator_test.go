// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

func TestAHomeIsClosedForItsSetupLinkAndOpensForWhoAsksMeanwhile(t *testing.T) {
	const made = "https://home.example/setup"
	answers := func(b bench) chan struct{} {
		held := make(chan struct{})
		b.machine.asks = func(store.Home) (string, error) {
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
			{ID: "six", Host: "six.example", State: store.Removed},
		}, lives)
		for _, id := range []string{"one", "two", "six", "none"} {
			if link, err := b.node.SetupLink(t.Context(), id); err == nil {
				t.Errorf("%s has %q", id, link)
			}
		}
		b.did()
	})
	// One that is not made leaves the home as it was.
	on(t, func(b bench) {
		b.machine.asks = func(store.Home) (string, error) { return "", errors.New("no such command") }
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

func TestAHomeIsRemovedOnceItIsClosedAndItsRowGoesLast(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, UIDCyfrd: 20000, UIDTeller: 20001, NextWake: due(time.Now().Add(time.Hour))}}, lives)
		b.enter().Leave()
		b.take()
		if err := b.node.Remove(t.Context(), "one"); err == nil {
			t.Error("a home that is open was removed")
		}
		b.did()
		if err := b.node.Close(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.take()
		// Not all of it goes at first, and then its name leads nowhere already.
		b.machine.unmakes = errors.New("something holds it")
		if err := b.node.Remove(t.Context(), "one"); err == nil || !strings.Contains(err.Error(), "something holds it") {
			t.Errorf("it was removed with %v", err)
		}
		b.did("row removed", "unmake")
		b.is(store.Removed)
		if _, err := b.node.Enter(t.Context(), host); !errors.Is(err, ErrUnknown) {
			t.Errorf("its name leads to it: %v", err)
		}
		if b.node.Has(host) {
			t.Error("its name is a home's still")
		}
		// Its users and its name are nobody's yet.
		if _, err := b.node.Create(t.Context(), host); !errors.Is(err, store.ErrTaken) {
			t.Errorf("another is at its name: %v", err)
		}
		// Asked again, it is taken away whole.
		b.machine.unmakes = nil
		if err := b.node.Remove(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.did("unmake", "row gone")
		if err := b.node.Remove(t.Context(), "one"); !errors.Is(err, ErrUnknown) {
			t.Errorf("it is there still: %v", err)
		}
		if _, err := b.node.Create(t.Context(), host); err != nil {
			t.Error(err)
		}
		b.did("make /srv/homes/ 20000 20001", "add "+host)
		time.Sleep(24 * time.Hour)
		b.did() // What was due is not any more.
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
	for _, state := range []store.State{store.Barred, store.Moving} {
		synctest.Test(t, func(t *testing.T) {
			b := with(t, []store.Home{{ID: "one", Host: host, State: state}}, lives)
			if err := b.node.Remove(t.Context(), "one"); err == nil {
				t.Errorf("one that is %s was removed", state)
			}
			b.did()
		})
	}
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
		for i, taken := range []bool{false, false, true} {
			if err := <-made; errors.Is(err, store.ErrTaken) != taken || err != nil != taken {
				t.Errorf("%d: %v", i, err)
			}
		}
		b.did("make /srv/homes/ 20000 20001", "add one.example", "make /srv/homes/ 20002 20003", "add two.example")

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
		if did := b.take(); !slices.Equal(did, []string{"make /srv/homes/ 20000 20001", "add one.example"}) {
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

func TestEveryHomeIsBarredUntilItsRestoreIsDeclared(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{
			{ID: "one", Host: host, State: store.Closed},
			{ID: "two", Host: "two.example", State: store.Closed}, {ID: "six", Host: "six.example", State: store.Moving},
		}, next(time.Hour), lives)
		b.enter().Leave()
		if parts, err := b.node.Parts(t.Context()); err == nil {
			t.Errorf("there is a snapshot of a home that is open: %v", parts)
		}
		if err := b.node.Close(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		// Nor of one that the next request may open.
		if parts, err := b.node.Parts(t.Context()); err == nil {
			t.Errorf("there is a snapshot of a home that is closed: %v", parts)
		}
		for range 2 { // Barring what is barred is nothing.
			if err := b.node.Bar(t.Context()); err != nil {
				t.Error(err)
			}
		}
		if parts, err := b.node.Parts(t.Context()); err != nil || len(parts) != 3 || parts[0].ID != "one" {
			t.Errorf("a snapshot is of %v, %v", parts, err)
		}
		b.is(store.Barred)
		b.take()
		time.Sleep(24 * time.Hour)
		b.refused()
		b.did()
		// The second cannot declare it. The first has by then.
		b.machine.asks = func(home store.Home) (string, error) {
			if home.ID == "two" {
				return "", errors.New("it is damaged")
			}
			return "rst_" + home.ID, nil
		}
		declared, err := b.node.Unbar(t.Context())
		if err == nil || !slices.Equal(declared, []Declared{{"one", "rst_one"}}) {
			t.Errorf("%v, %v", declared, err)
		}
		b.is(store.Open) // It was due meanwhile.
		if state := b.node.all["two"].now(); state != store.Barred {
			t.Errorf("one that is not declared is %s", state)
		}
		// One that is not barred is not declared, and one that is moving is not
		// barred.
		if _, err := b.node.Unbar(t.Context(), "one"); err == nil {
			t.Error("a home that is open was declared")
		}
		if err := b.node.Bar(t.Context(), "six"); err == nil {
			t.Error("one that is moving was barred")
		}
		if err := b.node.Bar(t.Context(), "two", "none"); !errors.Is(err, ErrUnknown) {
			t.Errorf("one that is not there was barred: %v", err)
		}
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

func TestAMachineThatIsBeingRestoredHoldsEveryHome(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := changed(t, []store.Home{
			{ID: "one", Host: host, State: store.Open}, {ID: "two", Host: "two.example", State: store.Barred},
			{ID: "six", Host: "six.example", State: store.Moving},
		}, func(c *Config, _ bench) { c.Barred = true }, lives)
		b.is(store.Barred)
		time.Sleep(time.Hour)
		b.refused()
		if did := b.take(); len(did) != 2 || did[1] != "row barred" {
			t.Errorf("it did %v", did)
		}
		if state := b.node.all["six"].now(); state != store.Moving {
			t.Errorf("one that was moving is %s", state)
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
		if did := b.take(); len(did) != 1 || !strings.HasPrefix(did[0], "row closed 0, due ") {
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

// barrier is tests/fixtures/restore_barrier.json, which every side that
// spells any of a restore is held to.
type barrier struct {
	Name           string `json:"name"`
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
	text, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "fixtures", "restore_barrier.json"))
	if err != nil {
		t.Fatal(err)
	}
	var pinned barrier
	if err := json.Unmarshal(text, &pinned); err != nil {
		t.Fatal(err)
	}
	if pinned.Name != RestoreBar || pinned.DeclaredPrefix != declaredPrefix || pinned.CountPrefix != countPrefix || regexp.MustCompile(pinned.IDPattern).String() != restoreID.String() {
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
	for _, one := range pinned.Outputs.Refused {
		if got, err := ReadDeclared(one.Output); err == nil {
			t.Errorf("%s: %v", one.Why, got)
		}
	}
}
