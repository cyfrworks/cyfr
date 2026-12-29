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
	return Transfer{ID: id, Home: home, Host: home + ".example", From: "node-1", To: "node-2", State: TransferPreparing, Without: home == "one", Started: 1789305249602}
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
		moved.Home, moved.Host, moved.From, moved.To, moved.Started, moved.Without = "x", "x", "x", "x", 1, !one.Without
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

// One that is over is not begun again by anybody.
func TestATransferThatIsOverStaysSo(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	for i, over := range []TransferState{TransferDone, TransferAbandoned} {
		one := transfer(fmt.Sprint("t", i), "one")
		must(t, s.AddTransfer(one))
		for _, state := range unfinished {
			one.State = state
			must(t, s.MoveTransfer(one))
			if state.Finished() {
				t.Errorf("one that is %s is over", state)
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
		if got := transfers(t, s); !over.Finished() || len(got) != i+1 || got[i] != one {
			t.Errorf("it holds %+v", got)
		}
		if err := s.AddTransfer(transfer(one.ID, "one")); err == nil || errors.Is(err, ErrTransferring) {
			t.Errorf("one that is %s began anew: %v", over, err)
		}
	}
	for what, change := range map[string]func(*Transfer){
		"no id": func(t *Transfer) { t.ID = "" }, "no home": func(t *Transfer) { t.Home = "" }, "no name": func(t *Transfer) { t.Host = "" },
		"from nowhere": func(t *Transfer) { t.From = "" }, "to nowhere": func(t *Transfer) { t.To = "" }, "to where it is": func(t *Transfer) { t.To = t.From },
	} {
		none := transfer("t9", "one")
		change(&none)
		if err := s.AddTransfer(none); err == nil || errors.Is(err, ErrTransferring) {
			t.Errorf("%s: %v", what, err)
		}
	}
	strange := transfer("t9", "one")
	strange.State = "lost"
	if s.AddTransfer(strange) == nil {
		t.Error("one began in a state there is not")
	}
	if s.MoveTransfer(strange) == nil {
		t.Error("one that is not there was changed")
	}
}

// A home and its transfer are written down in one step, or neither is.
func TestAHomeAndItsTransferMoveTogether(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	is := func(state State, as TransferState) {
		t.Helper()
		homes, moves := rows(t, s), transfers(t, s)
		if len(homes) != 1 || homes[0].State != state || len(moves) != 1 || moves[0].State != as {
			t.Fatalf("it holds %+v and %+v", homes, moves)
		}
	}
	coming, by := home(1), transfer("t1", home(1).ID)
	coming.State, coming.Replicated = Moving, true
	must(t, s.Add(home(2)))
	other := transfer("t0", home(1).ID)
	must(t, s.AddTransfer(other))
	if err := s.Expect(coming, by); !errors.Is(err, ErrTransferring) || len(rows(t, s)) != 1 {
		t.Fatalf("one of a home that is in another: %v, and it holds %+v", err, rows(t, s))
	}
	other.State = TransferAbandoned
	must(t, s.MoveTransfer(other))
	taken := coming
	taken.Host = home(2).Host
	if err := s.Expect(taken, by); !errors.Is(err, ErrTaken) || len(transfers(t, s)) != 1 {
		t.Fatalf("one of a name that is another's: %v", err)
	}
	must(t, s.Expect(coming, by))
	if got := rows(t, s); len(got) != 2 || !reflect.DeepEqual(got[1], coming) {
		t.Errorf("it holds %+v", got)
	}

	s = open(t, filepath.Join(t.TempDir(), "hostd.db"))
	one := home(1)
	one.Replicated = true
	must(t, s.Add(one))
	must(t, s.Send(by))
	is(Closed, TransferPreparing)
	by.State = TransferDraining
	// Of a home that is not as it is to be, neither moves.
	must(t, s.Move(one.ID, Open))
	if s.Shift(by, Closed, Moving) == nil {
		t.Error("a home that is open is moving")
	}
	is(Open, TransferPreparing)
	must(t, s.Move(one.ID, Closed))
	must(t, s.Shift(by, Closed, Moving))
	is(Moving, TransferDraining)
	by.State = TransferAbandoned
	must(t, s.Shift(by, Moving, Closed))
	is(Closed, TransferAbandoned)
	// Nor of a transfer that is over.
	by.State = TransferDraining
	if s.Shift(by, Closed, Moving) == nil {
		t.Error("a transfer that is over goes on")
	}
	is(Closed, TransferAbandoned)
}

// Only a home that may go is sent, whoever asked before.
func TestAHomeThatIsHeldIsNotSent(t *testing.T) {
	for what, change := range map[string]func(*Home){
		"not kept in object storage": func(h *Home) { h.Replicated = false }, "reported": func(h *Home) { h.Reported = true },
		"barred": func(h *Home) { h.State = Barred }, "moving": func(h *Home) { h.State = Moving }, "standing by": func(h *Home) { h.State = Standby },
		"removed": func(h *Home) { h.State = Removed }, "nowhere": func(h *Home) { h.ID = home(2).ID },
	} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		one := home(1)
		one.Replicated = true
		change(&one)
		must(t, s.Add(one))
		if s.Send(transfer("t1", home(1).ID)) == nil || len(transfers(t, s)) != 0 {
			t.Errorf("one that is %s is sent", what)
		}
	}
	for _, state := range []State{Closed, Waking, Open, Draining} {
		s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
		one := home(1)
		one.Replicated, one.State = true, state
		must(t, s.Add(one))
		must(t, s.Send(transfer("t1", one.ID)))
	}
}

// Neither a home nor a node goes that a transfer is of, before it is over.
func TestWhatATransferIsOfStaysUntilItIsOver(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one", "two")
	must(t, s.Add(home(1)))
	by := transfer("t1", home(1).ID)
	by.From, by.To = node("one").ID, node("two").ID
	must(t, s.AddTransfer(by))
	for _, state := range unfinished {
		by.State = state
		must(t, s.MoveTransfer(by))
		if err := s.Delete(home(1).ID); !errors.Is(err, ErrTransferring) {
			t.Errorf("%s: the home is removed: %v", state, err)
		}
		for _, name := range []string{"one", "two"} {
			if err := s.Untrust(node(name).ID); !errors.Is(err, ErrMoves) {
				t.Errorf("%s: the node %s is trusted no more: %v", state, name, err)
			}
		}
	}
	by.State = TransferDone
	must(t, s.MoveTransfer(by))
	must(t, s.Untrust(node("one").ID))
	must(t, s.Move(home(1).ID, Open))
	if s.Delete(home(1).ID) == nil {
		t.Error("a home that is open is removed")
	}
	must(t, s.Move(home(1).ID, Closed))
	must(t, s.Delete(home(1).ID))
	if got := rows(t, s); got[0].State != Removed {
		t.Errorf("it holds %+v", got)
	}
}
