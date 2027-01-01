// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// goes is a test of a node with one home that is kept in object storage, which
// has all of it as stored says.
func goes(t *testing.T, state store.State, stored func() (Stored, error), test func(bench), starts ...func(*fake)) {
	t.Helper()
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: state, Replicated: true}}, starts...)
		b.machine.stored = stored
		test(b)
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
		if len(b.node.places) != 0 {
			t.Error("a home that is closed has a place")
		}
	})
}

func settled() (Stored, error) { return Stored{Claimed: true, Copied: true, Settled: true}, nil }

// It is written down as moving once it has closed, and nobody opens it from then
// on: not a request, not a wake that is due, not its operator and not a restart.
func TestAHomeThatIsHandedOverOpensForNobody(t *testing.T) {
	goes(t, store.Closed, settled, func(b bench) {
		b.enter().Leave()
		b.take()
		if err := b.node.HandOver(b.Context(), "one", false, func() error { return b.rows.write("row moving, and its transfer") }); err != nil {
			t.Error(err)
		}
		b.is(store.Moving)
		b.did("row draining", "terminate", "row closed 7, not due", "row moving, and its transfer")
		if after := b.refused(); after != later {
			t.Errorf("a request is to come again after %s", after)
		}
		for what, err := range map[string]error{
			"open": b.node.Open(b.Context(), "one"), "remove": b.node.Remove(b.Context(), "one"), "replicate": b.node.Replicate(b.Context(), "one"),
		} {
			if err == nil || !strings.Contains(err.Error(), errMoving.Error()) {
				t.Errorf("%s: %v", what, err)
			}
		}
		if _, err := b.node.SetupLink(b.Context(), "one"); !errors.Is(err, errMoving) {
			t.Errorf("a link: %v", err)
		}
		if held, err := b.node.Bar(b.Context(), "one"); !errors.Is(err, errMoving) || len(held) != 0 {
			t.Errorf("%v is barred, %v", held, err)
		}
		time.Sleep(24 * time.Hour)
		b.is(store.Moving)
		b.did()
		if err := b.node.Reclaim(b.Context(), "one", Closed, func(_, to store.State) error { return b.rows.write("row " + string(to) + ", and its transfer") }); err != nil {
			t.Error(err)
		}
		b.enter().Leave()
		b.did("row closed, and its transfer", "row waking", "start replicated", "row open act")
	}, lives)
}

// What cannot be written down has not happened.
func TestAHomeIsWhereItWasWhereAStepIsNotWritten(t *testing.T) {
	broken := errors.New("the disk is full")
	goes(t, store.Closed, settled, func(b bench) {
		if err := b.node.HandOver(b.Context(), "one", false, func() error { return broken }); !errors.Is(err, broken) {
			t.Errorf("it is handed over: %v", err)
		}
		b.is(store.Closed)
		b.enter().Leave()
	}, lives)
	goes(t, store.Moving, settled, func(b bench) {
		if err := b.node.Reclaim(b.Context(), "one", Closed, func(_, _ store.State) error { return broken }); !errors.Is(err, broken) {
			t.Errorf("it is reclaimed: %v", err)
		}
		b.is(store.Moving)
	}, lives)
}

// The storage lacks something: the home is opened for that and closed again, and
// is not handed over where it is lacking still.
func TestAHomeIsOpenedToSendWhatIsMissing(t *testing.T) {
	asked := 0
	goes(t, store.Closed, func() (Stored, error) {
		asked++
		return Stored{Claimed: true, Copied: true, Settled: asked > 2}, nil
	}, func(b bench) {
		if err := b.node.HandOver(b.Context(), "one", false, func() error { return b.rows.write("moving") }); err != nil {
			t.Error(err)
		}
		b.did("row waking", "start replicated", "row open act", "row draining", "terminate", "row closed 7, not due", "moving")
	}, lives)
	goes(t, store.Closed, func() (Stored, error) { return Stored{Claimed: true, Copied: true}, nil }, func(b bench) {
		if err := b.node.HandOver(b.Context(), "one", false, func() error { return b.rows.write("moving") }); err == nil || !strings.Contains(err.Error(), "does not close with all of it") {
			t.Errorf("it is handed over: %v", err)
		}
		b.is(store.Closed)
	}, lives)
	// One that does not open says why, and stays.
	goes(t, store.Closed, func() (Stored, error) { return Stored{Claimed: true}, nil }, func(b bench) {
		if err := b.node.HandOver(b.Context(), "one", false, func() error { return b.rows.write("moving") }); err == nil || !strings.Contains(err.Error(), "ended with 78") {
			t.Errorf("it is handed over: %v", err)
		}
		b.is(store.Closed)
	}, ends(78))
}

// A restore was declared of the home since the storage had all of it: the home
// opens once to run that, whatever the storage says, and goes as it is then.
func TestARestoreThatIsDeclaredGoesWithTheHome(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, Replicated: true, Declared: true}}, lives)
		b.machine.stored = settled
		if err := b.node.HandOver(t.Context(), "one", false, func() error { return b.rows.write("moving") }); err != nil {
			t.Error(err)
		}
		b.did("row waking", "start replicated", "row open act", "row draining", "terminate", "row closed 7, not due", "moving")
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

// A home that comes to this node is moving until it is open here, however often
// it ends before, and is its operator's to see to by no end of those.
func TestAHomeThatArrivesIsMovingUntilItIsOpen(t *testing.T) {
	goes(t, store.Moving, settled, func(b bench) {
		for _, says := range []string{"ended with 78", "ended with 75", "ended with 76"} {
			if err := b.node.Arrive(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), says) {
				t.Errorf("it is open: %v", err)
			}
			b.is(store.Moving)
			b.did("start replicated", "row moving 0")
			b.refused()
		}
		// It is not begun again before it may be, which is longer each time.
		began := time.Now()
		if err := b.node.Arrive(b.Context(), "one"); err != nil {
			t.Error(err)
		}
		if waited := time.Since(began); waited != 4*time.Second {
			t.Errorf("it is begun again after %s", waited)
		}
		b.is(store.Open)
		b.did("start replicated", "row open act")
		b.enter().Leave()
		// Open or closed since, there is nothing left to do.
		for range 2 {
			if err := b.node.Arrive(b.Context(), "one"); err != nil {
				t.Error(err)
			}
			b.did()
			if err := b.node.Close(b.Context(), "one"); err != nil {
				t.Error(err)
			}
			b.take()
		}
		b.is(store.Closed)
	}, ends(78), ends(75), ends(76), lives)
}

// behind and rolledBack end as a home does that refuses the file of its own that is here, by either of
// what it asks of that.
func behind(p *fake) {
	p.said = "cyfrd: the home's file has less than object storage was told of it: it was put back without saying so"
	p.ends(78)
}

func rolledBack(p *fake) {
	p.said = "cyfrd: the home's file is of opening 1, and 2 was already served: it was put back, or made anew, without saying so"
	p.ends(78)
}

// A home that has yet to answer here opens with the file that is here. That is set aside where the
// home refuses it for being an old one, and for nothing else that ends with 78, and is deleted once the
// home is open. A home that opens without it never misses it.
func TestAFileThatIsBehindIsSetAside(t *testing.T) {
	for _, state := range []store.State{store.Moving, store.Standby} {
		opens := func(b bench) error {
			if state == store.Standby {
				return b.node.Claim(b.Context(), "one", "")
			}
			return b.node.Arrive(b.Context(), "one")
		}
		full := func(p *fake) {
			p.said = "cyfrd: the disk has no room to open this home: 5 bytes have to be free"
			p.ends(78)
		}
		row := "row " + string(state) + " 0"
		goes(t, state, settled, func(b bench) {
			if err := opens(b); err == nil || !strings.Contains(err.Error(), "no room") {
				t.Errorf("%s: it is open: %v", state, err)
			}
			b.did("start replicated", row)
			if err := opens(b); err != nil {
				t.Errorf("%s: %v", state, err)
			}
			b.did("start replicated", row, "sets aside", "start replicated", "row open act", "drops")
		}, full, behind, lives)
		goes(t, state, settled, func(b bench) {
			if err := opens(b); err != nil {
				t.Errorf("%s: %v", state, err)
			}
			b.did("start replicated", row, "sets aside", "start replicated", "row open act", "drops")
		}, rolledBack, lives)
		// It does not open for something else then: the file is aside, and is asked for nowhere.
		goes(t, state, settled, func(b bench) {
			if err := opens(b); err == nil || !strings.Contains(err.Error(), "ended with 75") {
				t.Errorf("%s: it is open: %v", state, err)
			}
			b.did("start replicated", row, "sets aside", "start replicated", row)
			// And it is there again for a home that this node has by its operator's word after all.
			if err := b.node.Reclaim(b.Context(), "one", Barred, func(from, to store.State) error { b.deeds.did("row %s", to); return nil }); err != nil {
				t.Errorf("%s: %v", state, err)
			}
			b.did("returns", "row barred")
			b.is(store.Barred)
		}, behind, ends(75), lives)
		// Where there is no file nothing is set aside, whatever the home says.
		goes(t, state, settled, func(b bench) {
			b.machine.lacks = true
			if err := opens(b); err == nil || !strings.Contains(err.Error(), "has less than") {
				t.Errorf("%s: it is open: %v", state, err)
			}
			b.did("start replicated", row)
		}, behind)
	}
}

// Of a home that is here, and has answered, a file that is behind is its operator's to see to.
func TestAFileOfAHomeThatIsHereIsNotSetAside(t *testing.T) {
	goes(t, store.Closed, settled, func(b bench) {
		if err := b.node.Open(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), "has less than") {
			t.Errorf("it is open: %v", err)
		}
		if b.machine.aside {
			t.Error("its file is set aside")
		}
		b.take()
	}, behind)
}

// The node stops while a home arrives: the home is moving for the next one.
func TestAHomeThatArrivesAsTheNodeStopsIsMovingStill(t *testing.T) {
	goes(t, store.Moving, settled, func(b bench) {
		arrived := make(chan error)
		go func() { arrived <- b.node.Arrive(b.Context(), "one") }()
		synctest.Wait()
		b.did("start replicated")
		if err := b.node.Stop(b.Context()); err != nil {
			t.Error(err)
		}
		if err := <-arrived; err == nil {
			t.Error("it is open")
		}
		b.is(store.Moving)
		b.did("terminate", "row moving 0")
	}, silent)
}

// What is taken away here of a home that is another node's, or that does not
// come, is what is here: what the storage has of it stays. What its programs keep here
// goes with a home that has gone from here, and with no other.
func TestAHomeIsWithdrawnFromThisMachineAlone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Moving, Replicated: true}}, lives)
		storage := false
		b.machine.unmakesOf = func(home store.Home) { storage = storage || home.Replicated }
		b.machine.unmakes = func(context.Context) error {
			if b.home.now() != store.Removed {
				t.Error("it is taken away before that is written down")
			}
			return nil
		}
		b.rows.breaks("row gone")
		if err := b.node.Withdraw(t.Context(), "one", Had{}); err == nil {
			t.Error("its row is there and it is gone")
		}
		b.rows.breaks()
		for range 2 {
			if err := b.node.Withdraw(t.Context(), "one", Had{}); err != nil {
				t.Error(err)
			}
		}
		b.did("custody", "row removed", "unmake", "row gone", "custody", "unmake", "row gone")
		if storage {
			t.Error("what the storage has of it is taken away")
		}
		if _, err := b.node.Enter(t.Context(), host, someone); !errors.Is(err, ErrUnknown) {
			t.Errorf("its name leads somewhere: %v", err)
		}
	})
	for state, departs := range map[store.State]bool{store.Moving: true, store.Standby: false, store.Closed: false} {
		goes(t, state, settled, func(b bench) {
			b.machine.unmakesOf = func(home store.Home) {
				if home.Replicated {
					t.Error("what the storage has of one that has gone is taken away")
				}
			}
			if err := b.node.Depart(b.Context(), "one", true, Had{}); (err == nil) != departs {
				t.Errorf("one that is %s has gone from here: %v", state, err)
			}
			if !departs {
				b.is(state)
				b.did()
				return
			}
			b.did("custody", "row removed", "unmake, disks too", "row gone")
			if err := b.node.Depart(b.Context(), "one", true, Had{}); err != nil {
				t.Error(err)
			}
			b.did()
		}, lives)
	}
	goes(t, store.Closed, settled, func(b bench) {
		if err := b.node.Withdraw(b.Context(), "one", Had{}); err == nil {
			t.Error("a home that goes nowhere is withdrawn")
		}
		b.is(store.Closed)
		b.did()
	}, lives)
}

// The last look at what the home's programs keep is of a home that is closed for
// good, and after it nothing but that the home is moving is written.
func TestWhatProgramsKeepIsLookedAtOnceNothingKeepsMore(t *testing.T) {
	goes(t, store.Closed, settled, func(b bench) {
		b.enter().Leave()
		b.take()
		late := true
		b.machine.keeps = func(closed bool) (bool, error) {
			b.deeds.did("look, closed %v", closed)
			return closed && late, nil // What a keeper has as it ends is there then.
		}
		if _, err := b.node.Leaves(b.Context(), "one", false); err != nil {
			t.Error(err)
		}
		if err := b.node.HandOver(b.Context(), "one", false, func() error { return b.rows.write("moving") }); !errors.Is(err, ErrPrograms) {
			t.Errorf("it goes: %v", err)
		}
		b.is(store.Closed)
		b.did("look, closed false", "row draining", "terminate", "row closed 7, not due", "look, closed true")
		late = false
		if err := b.node.HandOver(b.Context(), "one", false, func() error { return b.rows.write("moving") }); err != nil {
			t.Error(err)
		}
		b.did("look, closed true", "moving")
	}, lives)
}

// What was sealed for a home to a key of this node is of use for as long as that key is here, and neither the
// teller here has what opens the home by that opening nor the node that sent it says that it has.
func TestWhatWasSealedIsOfUseWhileItMayBeTheLast(t *testing.T) {
	stuck := errors.New("it is stuck")
	for name, one := range map[string]struct {
		state store.State
		// keys is what the teller here says, which keeps what opening 7 had where it says nothing.
		keys    error
		had     Had
		isSpent bool
		fails   error
	}{
		"its key is here":                              {state: store.Barred, keys: ErrKeyless, had: Had{Opening: 3}},
		"nothing is known of who has the home":         {state: store.Barred, keys: ErrKeyless},
		"the other has it by an earlier opening":       {state: store.Barred, keys: ErrKeyless, had: Had{Opening: 3, Said: 2}},
		"the other has it":                             {state: store.Barred, keys: ErrKeyless, had: Had{Opening: 3, Said: 3}, isSpent: true},
		"it is to another key":                         {state: store.Barred, keys: ErrKeyless, had: Had{Opening: 3, Unsent: true}, isSpent: true},
		"no teller is here":                            {state: store.Barred, keys: errNothing, had: Had{Opening: 3}, isSpent: true},
		"its import was cut off":                       {state: store.Barred, keys: &CutOff{}, had: Had{Opening: 3}, isSpent: true},
		"its teller says nothing":                      {state: store.Barred, keys: stuck, had: Had{Opening: 3}, fails: stuck},
		"this node has it":                             {state: store.Barred, had: Had{Opening: 7}, isSpent: true},
		"this node has an earlier opening":             {state: store.Barred, had: Had{Opening: 8}},
		"it is on its way here by something else":      {state: store.Moving, keys: ErrKeyless, had: Had{Opening: 3}},
		"it is stood by for, with an earlier opening":  {state: store.Standby, had: Had{Opening: 8}},
		"it is stood by for, with what that has":       {state: store.Standby, had: Had{Opening: 7}, isSpent: true},
		"it is being taken away, and its key is there": {state: store.Removed, keys: ErrKeyless, had: Had{Opening: 3}},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				b := changed(t, []store.Home{{ID: "one", Host: host, Folder: "/srv/homes/one", State: one.state, Replicated: true}}, func(c *Config, _ bench) {
					c.Has = func(context.Context, store.Home, Had) error { t.Error("another node is asked"); return nil }
				}, lives)
				b.machine.custody = func(_ context.Context, what string) error {
					if what == "custody" {
						return one.keys
					}
					return nil
				}
				if is, err := b.node.Spent(t.Context(), "one", one.had); is != one.isSpent || !errors.Is(err, one.fails) {
					t.Errorf("it is spent: %t, %v", is, err)
				}
				b.is(one.state)
			})
		})
	}
	// hostd.db was put back to before the home came here, and its folder was not.
	root := t.TempDir()
	n := &Node{Config: Config{Root: root}}
	if is, err := n.Spent(t.Context(), "two", Had{Opening: 3}); !is || err != nil {
		t.Errorf("of a home that was never here it is spent: %t, %v", is, err)
	}
	if err := os.MkdirAll(filepath.Join(root, "homes", "two", "teller"), 0o700); err != nil {
		t.Fatal(err)
	}
	for said, want := range map[int64]bool{0: false, 3: true} {
		if is, err := n.Spent(t.Context(), "two", Had{Opening: 3, Said: said}); is != want || err != nil {
			t.Errorf("of a folder that nothing is known of, where the other has it by %d, it is spent: %t, %v", said, is, err)
		}
	}
}

// What opens a home goes from here by nothing but another node's word of now that it has the home, or
// by its operator's that the home is to be removed. Without that nothing of the home goes, whoever has
// it go and for whatever. Nobody is asked only of one that nothing here opens, where that is known of what was
// sent to it too. One that is asked has to have had the home by the opening that what is here is of.
func TestWhatOpensAHomeStaysUntilAnotherNodeHasIt(t *testing.T) {
	no := &Unanswered{Node: "a", Why: "it is off"}
	for name, one := range map[string]struct {
		state store.State
		does  func(b bench, had Had) error
	}{
		"it does not come":        {store.Moving, func(b bench, had Had) error { return b.node.Withdraw(b.Context(), "one", had) }},
		"it is not stood by for":  {store.Standby, func(b bench, had Had) error { return b.node.Withdraw(b.Context(), "one", had) }},
		"it was being taken away": {store.Removed, func(b bench, had Had) error { return b.node.Withdraw(b.Context(), "one", had) }},
		"it went":                 {store.Moving, func(b bench, had Had) error { return b.node.Depart(b.Context(), "one", true, had) }},
		"a key is made for it anew": {store.Moving, func(b bench, had Had) error {
			_, err := b.node.Prepare(b.Context(), "one", "t", &had)
			return err
		}},
		"it is stood by for anew": {store.Standby, func(b bench, had Had) error {
			_, err := b.node.Await(b.Context(), "one", "s", &had, true)
			return err
		}},
	} {
		for has, is := range map[string]struct {
			// keys is what its teller says of what is here, and over what it says once the import was done again.
			keys, over error
			unsent     bool
			// opening is by which it is asked for, or none where nobody is. goes is whether it goes.
			opening int64
			goes    bool
		}{
			"nobody has it":                          {opening: 7, unsent: true},
			"another has it":                         {opening: 7, goes: true},
			"there is no folder":                     {keys: errNothing, goes: true},
			"nothing opens it, and nothing was sent": {keys: ErrKeyless, unsent: true, goes: true},
			"what was sent opens by it":              {keys: ErrKeyless, opening: 3},
			"its import was cut off":                 {keys: &CutOff{}, over: &CutOff{}, unsent: true, opening: 3},
			"its import was cut off, and is over":    {keys: &CutOff{}, unsent: true, opening: 9},
			"its teller says nothing":                {keys: errors.New("it is stuck"), unsent: true, opening: 3},
		} {
			stays := !is.goes
			t.Run(name+", "+has, func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					var asked []int64
					b := changed(t, []store.Home{{ID: "one", Host: host, Folder: "/srv/homes/one", State: one.state, Replicated: true}}, func(c *Config, b bench) {
						c.Has = func(_ context.Context, home store.Home, had Had) error {
							if asked = append(asked, had.Opening); home.ID != "one" || had.Node != "a" {
								t.Errorf("%s is asked for %s", had.Node, home.ID)
							}
							if is.goes {
								return nil
							}
							return no
						}
					}, lives)
					b.machine.custody = func(_ context.Context, what string) error {
						switch what {
						case "custody":
							return is.keys
						case "finishes":
							return is.over
						}
						return nil
					}
					if err := one.does(b, Had{Node: "a", Opening: 3, Unsent: is.unsent}); stays && !errors.Is(err, no) || !stays && err != nil {
						t.Errorf("it is answered %v", err)
					}
					if is.opening == 0 && asked != nil || is.opening != 0 && !slices.Equal(asked, []int64{is.opening}) {
						t.Errorf("it is asked by %v, and not by %d", asked, is.opening)
					}
					if stays {
						did := []string{"custody"}
						if isCutOff(is.keys) {
							did = append(did, "finishes")
						}
						b.did(did...)
						b.is(one.state)
					}
				})
			})
		}
	}
	synctest.Test(t, func(t *testing.T) {
		b := changed(t, []store.Home{{ID: "one", Host: host, State: store.Barred}}, func(c *Config, b bench) {
			c.Has = func(context.Context, store.Home, Had) error { t.Error("another node is asked"); return no }
		}, lives)
		if err := b.node.Remove(b.Context(), "one"); err != nil {
			t.Errorf("its operator has it removed: %v", err)
		}
	})
}
