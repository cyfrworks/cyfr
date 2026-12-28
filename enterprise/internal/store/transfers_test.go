// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"errors"
	"fmt"
	"path/filepath"
	"reflect"
	"sync"
	"sync/atomic"
	"testing"
)

var unfinished = []TransferState{TransferPreparing, TransferDraining, TransferShipped, TransferHandedOff, TransferClaimed, TransferRouted}

func transfer(id, home string) Transfer {
	return Transfer{ID: id, Home: home, Host: home + ".example", From: "node-1", To: "node-2", State: TransferPreparing, Started: 1789305249602}
}

func transfers(t *testing.T, s *Store) []Transfer {
	t.Helper()
	all, err := s.Transfers()
	must(t, err)
	return all
}

// A node that ends in the middle of one goes on from where it was.
func TestATransferIsWhereItWasAfterTheFileIsOpenedAgain(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	one, other := transfer("t2", "one"), transfer("t1", "two")
	must(t, s.AddTransfer(one))
	must(t, s.AddTransfer(other))
	for _, state := range append(unfinished, TransferDone) {
		one.State = state
		switch state {
		case TransferShipped:
			one.KID = "a-key"
		case TransferHandedOff:
			one.Predecessor = 41
		case TransferClaimed:
			one.Claimed = 42
		}
		// What a transfer is of does not change on the way.
		moved := one
		moved.Home, moved.Host, moved.From, moved.To, moved.Started = "x", "x", "x", "x", 1
		must(t, s.MoveTransfer(moved))
		must(t, s.Close())
		s = open(t, path)
		if got := transfers(t, s); !reflect.DeepEqual(got, []Transfer{one, other}) {
			t.Fatalf("%s: it holds %+v", state, got)
		}
	}
}

func TestAHomeIsInOneTransferAtATime(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	for i, over := range []TransferState{TransferDone, TransferAbandoned} {
		one := transfer(fmt.Sprint("t", i), "one")
		must(t, s.AddTransfer(one))
		for _, state := range unfinished {
			one.State = state
			must(t, s.MoveTransfer(one))
			for _, second := range unfinished {
				two := transfer("another", "one")
				two.State = second
				if err := s.AddTransfer(two); !errors.Is(err, ErrTransferring) {
					t.Errorf("%s beside one that is %s: %v", second, state, err)
				}
			}
		}
		// Another home is in one of its own.
		beside := transfer(fmt.Sprint("beside", i), fmt.Sprint("two", i))
		must(t, s.AddTransfer(beside))
		one.State = over
		must(t, s.MoveTransfer(one))
	}
	must(t, s.AddTransfer(transfer("t9", "one")))
	if err := s.AddTransfer(transfer("t9", "three")); err == nil || errors.Is(err, ErrTransferring) {
		t.Errorf("two have one id: %v", err)
	}
}

func TestOfManyTransfersOfAHomeAtOnceOneBegins(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	var all sync.WaitGroup
	var began atomic.Int32
	for i := range 32 {
		all.Go(func() {
			switch err := s.AddTransfer(transfer(fmt.Sprint("t", i), "one")); {
			case err == nil:
				began.Add(1)
			case !errors.Is(err, ErrTransferring):
				t.Error(err)
			}
		})
	}
	all.Wait()
	if got := transfers(t, s); began.Load() != 1 || len(got) != 1 {
		t.Errorf("%d began, and it holds %+v", began.Load(), got)
	}
}

// One that is over is not begun again by anybody, and its row goes only then.
func TestATransferThatIsOverStaysSo(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	for _, over := range []TransferState{TransferDone, TransferAbandoned} {
		one := transfer("t1", "one")
		must(t, s.AddTransfer(one))
		for _, state := range unfinished {
			one.State = state
			must(t, s.MoveTransfer(one))
			if state.Finished() || s.RemoveTransfer(one.ID) == nil {
				t.Errorf("the row of one that is %s went", state)
			}
		}
		one.State = over
		must(t, s.MoveTransfer(one))
		for _, state := range append(unfinished, TransferDone, TransferAbandoned) {
			again := one
			again.State = state
			if s.MoveTransfer(again) == nil {
				t.Errorf("one that is %s was moved to %s", over, state)
			}
		}
		if got := transfers(t, s); !over.Finished() || !reflect.DeepEqual(got, []Transfer{one}) {
			t.Errorf("it holds %+v", got)
		}
		must(t, s.RemoveTransfer(one.ID))
		if got := transfers(t, s); len(got) != 0 {
			t.Errorf("it holds %+v", got)
		}
	}
	for what, change := range map[string]func(*Transfer){
		"no id": func(t *Transfer) { t.ID = "" }, "no home": func(t *Transfer) { t.Home = "" }, "no name": func(t *Transfer) { t.Host = "" },
		"from nowhere": func(t *Transfer) { t.From = "" }, "to nowhere": func(t *Transfer) { t.To = "" }, "to where it is": func(t *Transfer) { t.To = t.From },
	} {
		none := transfer("t1", "one")
		change(&none)
		if err := s.AddTransfer(none); err == nil || errors.Is(err, ErrTransferring) {
			t.Errorf("%s: %v", what, err)
		}
	}
	strange := transfer("t1", "one")
	strange.State = "lost"
	if s.AddTransfer(strange) == nil {
		t.Error("one began in a state there is not")
	}
	if s.MoveTransfer(strange) == nil || s.RemoveTransfer("t1") == nil {
		t.Error("one that is not there was changed")
	}
}
