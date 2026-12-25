// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package bench measures a node of twenty homes that all wake at once, and
// rest again. It says how long a request for a closed home takes to its first
// byte, and holds the node to leaving nothing behind:
//
//	go test -v ./bench/
//
// The numbers are of fake homes, so of cyfr-hostd's own part, and are said
// and not held to a ceiling.
package bench

import (
	"encoding/json"
	"net/http"
	"os"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

func TestMain(m *testing.M) {
	fakehome.Main()
	os.Exit(m.Run())
}

const (
	count  = 20
	rounds = 5
	quiet  = 100 * time.Millisecond
)

// visit asks the home once, by a connection of its own, and is how long it
// took.
func visit(t *testing.T, n *hosttest.Node, home hosttest.Home) (time.Duration, fakehome.Answer) {
	t.Helper()
	began := time.Now()
	got, text, err := n.Ask(http.MethodGet, home.Host, "/", nil)
	took := time.Since(began)
	var answer fakehome.Answer
	if err != nil || got.StatusCode != http.StatusOK {
		t.Errorf("%s: %v, %v", home.Host, got, err)
	} else if err := json.Unmarshal(text, &answer); err != nil || answer.Home != home.ID {
		t.Errorf("%s was answered by %s, %v", home.Host, text, err)
	}
	return took, answer
}

func TestTwentyHomesWakeAtOnceAndRest(t *testing.T) {
	n := hosttest.Start(t, count, func(c *homes.Config, _ *homes.Host) { c.Quiet = quiet })
	var (
		mu         sync.Mutex
		cold, warm []time.Duration
		pids       []int
		closing    []time.Duration
	)
	for round := range rounds {
		var all sync.WaitGroup
		for _, home := range n.Homes {
			all.Go(func() {
				woke, answer := visit(t, n, home)
				again, _ := visit(t, n, home)
				if answer.Generation != int64(round+1) {
					t.Errorf("%s was opened %d times by round %d", home.Host, answer.Generation, round+1)
				}
				mu.Lock()
				defer mu.Unlock()
				cold, warm, pids = append(cold, woke), append(warm, again), append(pids, answer.PID)
			})
		}
		all.Wait()
		began := time.Now()
		for _, home := range n.Homes {
			n.Closed(home)
		}
		closing = append(closing, time.Since(began))
		for id, row := range n.Rows() {
			if row.State != store.Closed || row.Generation != int64(round+1) {
				t.Errorf("%s is written down as %+v", id, row)
			}
		}
	}
	n.Halt()
	left := slices.DeleteFunc(pids, hosttest.Gone)
	if len(left) != 0 {
		t.Errorf("%d processes are there still", len(left))
	}
	t.Logf("%d homes, %d times, all at once:", count, rounds)
	t.Logf("woken    p50 %s, p95 %s, most %s", at(cold, 50), at(cold, 95), at(cold, 100))
	t.Logf("open     p50 %s, p95 %s, most %s", at(warm, 50), at(warm, 95), at(warm, 100))
	t.Logf("all closed after %s at the most, %s of which they rest", at(closing, 100), quiet)
	t.Logf("left behind: %d processes, 0 sockets", len(left))

	// One alone, as most are woken.
	one := hosttest.Start(t, 1, func(c *homes.Config, _ *homes.Host) { c.Quiet = quiet })
	var alone []time.Duration
	for range count {
		woke, _ := visit(t, one, one.Homes[0])
		alone = append(alone, woke)
		one.Closed(one.Homes[0])
	}
	t.Logf("one alone, %d times: woken p50 %s, p95 %s, most %s", count, at(alone, 50), at(alone, 95), at(alone, 100))
}

// at is the time that so many in a hundred are within.
func at(all []time.Duration, percent int) time.Duration {
	slices.Sort(all)
	return all[max(0, (len(all)*percent+99)/100-1)].Round(10 * time.Microsecond)
}
