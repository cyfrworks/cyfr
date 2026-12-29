// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// due is when a home is due, in a row.
func due(at time.Time) sql.Null[int64] { return sql.Null[int64]{V: at.UnixMilli(), Valid: true} }

// next is a home that opens, and is due so much later once it is told to end.
func next(after time.Duration) func(*fake) {
	return func(p *fake) {
		at := time.Now().Add(after).UnixMilli()
		p.opens()
		p.lines <- control.Line{Kind: control.Idle, NextWake: &at}
		<-p.told
		p.lines <- control.Line{Kind: control.Exited, NextWake: &at, Generation: 7}
		p.ends(0)
	}
}

func TestAHomeThatIsClosedWakesWhenItIsDue(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		// It is written down as it is said, whatever becomes of this node.
		b.opened([]string{"row waking", "start"}, fmt.Sprintf("row due %d", time.Now().Add(1000*time.Hour).UnixMilli()))
		time.Sleep(Quiet)
		b.is(store.Closed)
		b.take()
		// That is weeks away, and it is woken neither before nor after.
		time.Sleep(1000*time.Hour - Quiet - time.Millisecond)
		b.did()
		time.Sleep(time.Millisecond)
		// Its work is done, and nothing is due any more.
		b.opened([]string{"row waking", "start"}, "row not due")
		time.Sleep(Quiet)
		b.did("row draining", "terminate", "row closed 7, not due")
		time.Sleep(1000 * time.Hour)
		b.did()
	}, next(1000*time.Hour), lives)
	// An operator who closes it has it due all the same.
	on(t, func(b bench) {
		b.enter().Leave()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		time.Sleep(time.Hour)
		b.is(store.Open)
	}, next(time.Hour), lives)
}

// It is woken for what is due once it is, and once a minute after that at the
// most, where it does not say that it is done.
func TestAHomeThatStaysDueIsNotWokenAllTheTime(t *testing.T) {
	ends := func(p *fake) {
		p.opens()
		<-p.told
		p.ends(0)
	}
	on(t, func(b bench) {
		b.enter().Leave()
		time.Sleep(time.Hour)
		for range 3 {
			b.is(store.Open)
			if err := b.node.Close(b.Context(), "one"); err != nil {
				b.Error(err)
			}
			time.Sleep(longestBackOff - time.Millisecond)
			b.is(store.Closed)
			time.Sleep(time.Millisecond)
		}
	}, next(time.Minute), ends)
	// One that cannot open backs off as for any request.
	on(t, func(b bench) {
		b.enter().Leave()
		time.Sleep(Quiet)
		b.is(store.Closed)
		began := len(b.machine.started)
		time.Sleep(time.Hour + longestBackOff/2)
		if starts := len(b.machine.started) - began; starts < 45 || starts > 60 {
			b.Errorf("it was started %d times in an hour", starts)
		}
	}, next(Quiet+time.Minute), func(p *fake) { p.ends(70) })
}

func TestAHomeThatIsHeldIsNotWokenWhenItIsDue(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		at := due(time.Now().Add(time.Hour))
		b := with(t, []store.Home{
			{ID: "one", Host: host, State: store.Barred, NextWake: at},
			{ID: "two", Host: "two.example", State: store.Moving, NextWake: at},
			{ID: "six", Host: "six.example", State: store.Removed, NextWake: at},
			{ID: "new", Host: "new.example", State: store.Standby, NextWake: at},
			{ID: "ten", Host: "ten.example", State: store.Closed, Reported: true, NextWake: at},
		}, lives)
		time.Sleep(24 * time.Hour)
		b.did()
		// Once its operator has seen to it, it is due still.
		if err := b.node.Open(t.Context(), "ten"); err != nil {
			t.Error(err)
		}
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

// Where it cannot be written down it is once it can, though the home says
// nothing more.
func TestWhenAHomeIsDueIsWrittenDownOnceItCanBe(t *testing.T) {
	on(t, func(b bench) {
		b.rows.breaks("row due")
		visit := b.enter()
		at := fmt.Sprintf("row due %d", time.Now().Add(time.Hour).UnixMilli())
		b.opened([]string{"row waking", "start"}, at)
		b.rows.breaks()
		time.Sleep(longestBackOff)
		b.did(at)
		time.Sleep(time.Hour)
		b.did()
		visit.Leave()
	}, next(time.Hour))
}

// Nobody is told when a home is due before that is written down: a node that
// is killed then has it be due as it was, and whoever was told would wait.
func TestWhenAHomeIsDueIsToldOnceItIsWrittenDown(t *testing.T) {
	began := func() (at []int64) {
		for minute := range int64(savesAhead + 5) {
			at = append(at, time.Now().Add(time.Hour).UnixMilli()+60_000*minute)
		}
		return at
	}
	told := func(b bench, what string, want int64) {
		b.Helper()
		synctest.Wait()
		is := b.home.listed().NextWake
		if want == 0 && is != nil || want != 0 && (is == nil || *is != want) {
			b.Errorf("%s: it is due at %v, and not at %d", what, is, want)
		}
	}
	// One that says so many times at once has the last written down later.
	on(t, func(b bench) {
		visit := b.enter()
		p, all := <-b.machine.started, began()
		for _, at := range all {
			p.lines <- control.Line{Kind: control.Idle, NextWake: &at}
		}
		told(b, "at once", all[savesAhead-1])
		time.Sleep(saveEach - time.Millisecond)
		told(b, "before that is written down", all[savesAhead-1])
		time.Sleep(time.Millisecond)
		told(b, "once it is", all[len(all)-1])
		// What it says last as it closes is, with that.
		for i := range all {
			at := all[i] + 1
			p.lines <- control.Line{Kind: control.Idle, NextWake: &at}
		}
		synctest.Wait()
		visit.Leave()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		told(b, "once it is closed", all[len(all)-1]+1)
	}, func(p *fake) {
		p.opens()
		<-p.told
		p.ends(0)
	})
	// Where it cannot be written down it is due as it was, until it is.
	on(t, func(b bench) {
		visit := b.enter()
		p, all := <-b.machine.started, began()
		p.lines <- control.Line{Kind: control.Idle, NextWake: &all[0]}
		told(b, "at first", all[0])
		b.rows.breaks("row due", "row not due")
		p.lines <- control.Line{Kind: control.Idle, NextWake: &all[1]}
		told(b, "where that failed", all[0])
		p.lines <- control.Line{Kind: control.Idle}
		told(b, "where that failed too", all[0])
		b.rows.breaks()
		time.Sleep(longestBackOff)
		told(b, "once it could be", 0)
		visit.Leave()
	}, func(p *fake) {
		p.opens()
		<-p.told
		p.ends(0)
	})
}

// What is due may come while a home backs off, and does not open it before
// that is over. One that is to be tried again is, though more is due later.
func TestAHomeThatIsDueKeepsItsBackOff(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, NextWake: due(time.Now().Add(40 * time.Second))}}, ends(70))
		// At 0, 1, 3, 7, 15 and 31 s, and not again before 63.
		for _, wait := range []time.Duration{1, 2, 4, 8, 16, 0} {
			b.refused()
			time.Sleep(wait * time.Second)
		}
		time.Sleep(63*time.Second - 31*time.Second - time.Millisecond)
		synctest.Wait()
		if starts := len(b.machine.started); starts != 6 {
			t.Errorf("it was started %d times", starts)
		}
		time.Sleep(time.Millisecond)
		synctest.Wait()
		if starts := len(b.machine.started); starts != 7 {
			t.Errorf("it was started %d times once it was over", starts)
		}
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}

		b = with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, NextWake: due(time.Now().Add(time.Hour))}}, ends(75), lives)
		b.refused()
		time.Sleep(time.Second)
		b.is(store.Open)
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

// Whoever has a home aside is done with it before it opens, for what is due
// too, which was due meanwhile then.
func TestAHomeThatIsDueWaitsForItsOperator(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, NextWake: due(time.Now().Add(time.Minute))}}, lives)
		b.machine.asks = func(context.Context, store.Home) (string, error) {
			time.Sleep(time.Hour)
			return "", nil
		}
		if _, err := b.node.SetupLink(t.Context(), "one"); err != nil {
			t.Error(err)
		}
		b.opened([]string{"setup-link", "row waking", "start"}, "row not due")
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

// An operator who opens it where there is no place is told of that alone,
// and what is due opens it once there is one.
func TestAHomeThatWasReleasedIsDueStill(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := with(t, []store.Home{{ID: "one", Host: host, State: store.Closed, NextWake: due(time.Now())}}, ends(78), lives)
		b.is(store.Closed)
		b.node.places <- struct{}{}
		b.node.places <- struct{}{}
		if err := b.node.Open(t.Context(), "one"); err == nil || !strings.Contains(err.Error(), "room") || strings.Contains(err.Error(), "78") {
			t.Errorf("its operator is told %v", err)
		}
		<-b.node.places
		<-b.node.places
		time.Sleep(longestBackOff + placeAgain)
		b.is(store.Open)
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

func TestAHomeThatIsDueWaitsForAPlace(t *testing.T) {
	on(t, func(b bench) {
		b.enter().Leave()
		time.Sleep(Quiet)
		b.is(store.Closed)
		b.node.places <- struct{}{}
		b.node.places <- struct{}{}
		time.Sleep(time.Hour)
		b.is(store.Closed)
		<-b.node.places
		<-b.node.places
		time.Sleep(placeAgain)
		b.is(store.Open)
	}, next(time.Hour), lives)
}

// Whatever a home was when its node was killed, the next node ends what is
// left of it, and only then opens any; one that ran is closed, and due when it
// said last that it is; one that is held is as it was.
func TestANodeThatStartsClosesWhatWasRunning(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		later := due(time.Now().Add(time.Hour))
		var all []store.Home
		for _, state := range states {
			for _, reported := range []bool{false, true} {
				all = append(all, store.Home{
					ID: fmt.Sprint(state, reported), Host: fmt.Sprintf("%s-%v.example", state, reported),
					State: state, Reported: reported, NextWake: later,
				})
			}
		}
		// Every leftover takes a while, and all of them at once.
		b := changed(t, all, func(c *Config, b bench) {
			c.MostOpen = len(all)
			b.machine.clears = func(_ context.Context, home store.Home) error {
				time.Sleep(DrainWithin)
				b.deeds.did("clear %s", home.ID)
				return nil
			}
		}, lives)
		first := b.take()
		var want []string
		for _, home := range all {
			want = append(want, "clear "+home.ID)
			if Restarted(home.State) != home.State {
				is := "row closed 0"
				if home.Reported {
					is += ", reported"
				}
				want = append(want, is)
			}
		}
		slices.Sort(first)
		slices.Sort(want)
		if len(first) < len(want) || !slices.Equal(first[:len(want)], want) {
			t.Errorf("it did %q", first)
		}
		// Nobody has asked for any, and none is due.
		time.Sleep(time.Hour - DrainWithin - time.Second)
		b.did()
		for _, was := range all {
			is := b.node.all[was.ID].listed()
			if is.State != Restarted(was.State) || is.Reported != was.Reported || is.NextWake == nil || *is.NextWake != later.V {
				t.Errorf("what was %s is %+v", was.ID, is)
			}
		}
		time.Sleep(time.Second)
		synctest.Wait()
		for _, was := range all {
			want := Restarted(was.State)
			if want == store.Closed && !was.Reported {
				want = store.Open // It is due.
			}
			if is := b.node.all[was.ID].now(); is != want {
				t.Errorf("what was %s is %s when it is due", was.ID, is)
			}
		}
		if err := b.node.Stop(t.Context()); err != nil {
			t.Error(err)
		}
	})
}

// A node that cannot end what is left of a home, or cannot write that down,
// does not begin: another process of that home would have it opened twice.
func TestANodeThatCannotClearAHomeDoesNotStart(t *testing.T) {
	for what, change := range map[string]func(bench){
		"it is not ended": func(b bench) {
			b.machine.clears = func(context.Context, store.Home) error { return errors.New("stuck") }
		},
		"it is not written down": func(b bench) { b.rows.breaks("row closed") },
	} {
		did := new(deeds)
		b := bench{deeds: did, rows: &rows{deeds: did, homes: []store.Home{{ID: "one", Host: host, State: store.Open}}}, machine: &machine{deeds: did}}
		change(b)
		if _, err := New(t.Context(), Config{Users: Users{20000, 20003}, Rows: b.rows, Machine: b.machine, MostOpen: 1}); err == nil {
			t.Errorf("%s: it began", what)
		}
	}
}
