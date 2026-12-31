// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"fmt"
	"math/rand/v2"
	"testing"
)

// count is how many places are taken.
func (p *places) count() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.held)
}

// taking has whose take places, and keeps whose connections were reset for
// them.
type taking struct {
	p     *places
	reset []string
}

func (k *taking) takes(whose string, n int) (got []*held) {
	for i := range n {
		name := fmt.Sprintf("%s#%d", whose, i)
		if h := k.p.take(whose, func() { k.reset = append(k.reset, name) }); h != nil {
			got = append(got, h)
		}
	}
	return got
}

// holds is how many places a home, or a person of one, has.
func (k *taking) holds(whose string) (n int) {
	k.p.mu.Lock()
	defer k.p.mu.Unlock()
	for h := range k.p.held {
		if h.home == whose || h.person == whose {
			n++
		}
	}
	return n
}

// Whoever is alone has every place and loses none, and one that comes later
// comes to as many as they hold, home beside home and person beside person, and
// no further.
func TestNobodyIsKeptOutByWhatAnotherHolds(t *testing.T) {
	k := &taking{p: newPlaces(12)}
	if got := k.takes("a/one", 20); len(got) != 12 || len(k.reset) != 0 {
		t.Fatalf("alone it has %d places, %q reset", len(got), k.reset)
	}
	k.takes("b/one", 20)
	if a, b := k.holds("a"), k.holds("b"); a != 6 || b != 6 {
		t.Fatalf("two homes hold %d and %d", a, b)
	}
	k.takes("c/one", 20)
	if a, b, c := k.holds("a"), k.holds("b"), k.holds("c"); a != 4 || b != 4 || c != 4 {
		t.Fatalf("three homes hold %d, %d and %d", a, b, c)
	}
	// Another person of a home has of that home's alone.
	k.takes("a/two", 20)
	if one, two, b := k.holds("a/one"), k.holds("a/two"), k.holds("b"); one != 2 || two != 2 || b != 4 {
		t.Fatalf("two persons of a home hold %d and %d, and another home %d", one, two, b)
	}
	if k.p.count() != 12 {
		t.Errorf("%d places are taken", k.p.count())
	}
}

// Of whoever holds most the connection goes that passed nothing longest, and
// what lost its place gives none back.
func TestAPlaceGoesFromTheConnectionThatPassedNothingLongest(t *testing.T) {
	k := &taking{p: newPlaces(3)}
	held := k.takes("a/one", 3)
	for i, h := range held {
		h.passed.Store(int64([]int{2, 1, 3}[i]))
	}
	mine := k.takes("a/two", 1)
	if len(mine) != 1 || len(k.reset) != 1 || k.reset[0] != "a/one#1" {
		t.Fatalf("%d places for another person, %q reset", len(mine), k.reset)
	}
	k.p.leave(held[1])
	if k.p.count() != 3 {
		t.Fatalf("%d places are taken", k.p.count())
	}
	// In a person's VM nobody has a home's name.
	k.p.leave(held[0])
	if got := k.takes("ath_1", 1); len(got) != 1 || len(k.reset) != 1 {
		t.Errorf("one free place was given %d times, %q reset", len(got), k.reset)
	}
}

// However connections come and go, one is lost by nobody but who holds most: by
// the home that does, where it holds at least two more than the comer's, or else
// within the comer's home, and there by the person who does. So whoever holds
// little loses none to those who hold more. And no place is refused while one is
// free, or while another holds two more than the comer.
func TestOnlyWhoeverHoldsMostLosesAConnection(t *testing.T) {
	random := rand.New(rand.NewPCG(1, 2))
	k := &taking{p: newPlaces(24)}
	var open []*held
	var lost string
	resets := 0
	for range 20000 {
		if len(open) > 0 && random.IntN(3) == 0 {
			at := random.IntN(len(open))
			k.p.leave(open[at])
			open = append(open[:at], open[at+1:]...)
			continue
		}
		// Some ask often and some seldom.
		home := string(rune('a' + min(random.IntN(4), random.IntN(4))))
		whose := fmt.Sprintf("%s/%d", home, min(random.IntN(3), random.IntN(3)))
		homes, persons, most, mostOfHome := map[string]int{}, map[string]int{}, 0, 0
		for h := range k.p.held {
			homes[h.home]++
			persons[h.person]++
			most = max(most, homes[h.home])
			if h.home == home {
				mostOfHome = max(mostOfHome, persons[h.person])
			}
		}
		lost = ""
		full := k.p.count() == 24
		h := k.p.take(whose, func() { lost = "?" })
		if h == nil {
			if !full || most > homes[home]+1 || mostOfHome > persons[whose]+1 {
				t.Fatalf("%s was refused a place: %v %v", whose, homes, persons)
			}
			continue
		}
		open = append(open, h)
		if lost == "" {
			continue
		}
		resets++
		for person, n := range persons {
			after := k.holds(person)
			if person == whose {
				after--
			}
			if after != n {
				lost = person
			}
		}
		from, _ := whoseOf(lost)
		mostThere := 0
		for person, n := range persons {
			if its, _ := whoseOf(person); its == from {
				mostThere = max(mostThere, n)
			}
		}
		switch {
		case !full, persons[lost] != mostThere:
			t.Fatalf("%s lost one to %s: %v", lost, whose, persons)
		case from != home && (homes[from] != most || most < homes[home]+2):
			t.Fatalf("%s lost one to %s: %v", from, home, homes)
		case from == home && persons[lost] < persons[whose]+2:
			t.Fatalf("%s lost one to %s: %v", lost, whose, persons)
		}
	}
	if resets < 1000 {
		t.Fatalf("only %d connections were lost", resets)
	}
}
