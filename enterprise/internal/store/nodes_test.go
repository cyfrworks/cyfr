// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"path/filepath"
	"reflect"
	"sync"
	"testing"
)

func node(id string) Node {
	return Node{
		ID: id, Address: id + ".example:7000", KVM: true, Capacity: 64 << 30, Available: 40 << 30, Reserved: 2 << 30,
		Processors: 16, DiskFree: 1 << 40, Active: 5, Hibernated: 9, State: "ready", Epoch: 3, At: 1789305249602,
	}
}

func nodes(t *testing.T, s *Store) []Node {
	t.Helper()
	all, err := s.Nodes()
	must(t, err)
	return all
}

func reports(t *testing.T, s *Store, n Node, writes bool) {
	t.Helper()
	if written, err := s.Report(n); err != nil || written != writes {
		t.Errorf("%+v: %v, %v", n, written, err)
	}
}

func TestWhatANodeSaysLastIsThereAfterTheFileIsOpenedAgain(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	if got := nodes(t, s); len(got) != 0 {
		t.Errorf("a new file holds %+v", got)
	}
	one, two := node("one"), node("two")
	reports(t, s, two, true)
	reports(t, s, one, true)
	// All it says is new, whatever it is.
	two = Node{ID: "two", Address: "elsewhere.example:7000", Capacity: 1, Available: 2, Reserved: 3, Processors: 4, DiskFree: 5, Active: 6, Hibernated: 7, State: "draining", Epoch: 3, At: two.At + 1}
	reports(t, s, two, true)
	must(t, s.Close())
	s = open(t, path)
	if got := nodes(t, s); !reflect.DeepEqual(got, []Node{one, two}) {
		t.Errorf("opened again, it holds %+v", got)
	}
	must(t, s.RemoveNode("one"))
	if s.RemoveNode("one") == nil {
		t.Error("it went twice")
	}
	if got := nodes(t, s); !reflect.DeepEqual(got, []Node{two}) {
		t.Errorf("it holds %+v", got)
	}
}

// A report may come late, or twice. The clock of a node counts within one
// epoch, and of two that are of one moment the first is what it said.
func TestAReportThatComesAfterALaterOneIsPassedOver(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	last := node("one")
	reports(t, s, last, true)
	for _, one := range []struct {
		epoch, at int64
		later     bool
	}{{3, last.At - 1, false}, {2, last.At + 1000, false}, {3, last.At, false}, {3, last.At + 1, true}, {4, 1, true}, {3, last.At + 2, false}} {
		report := last
		report.Epoch, report.At = one.epoch, one.at
		report.Available--
		reports(t, s, report, one.later)
		if one.later {
			last = report
		}
		if got := nodes(t, s); !reflect.DeepEqual(got, []Node{last}) {
			t.Errorf("after %+v it holds %+v", one, got)
		}
		// What it said last it may say again.
		reports(t, s, last, true)
	}
	// No part of it is another at that moment.
	for what, change := range map[string]func(*Node){
		"address": func(n *Node) { n.Address = "elsewhere" }, "KVM": func(n *Node) { n.KVM = false }, "capacity": func(n *Node) { n.Capacity++ },
		"available": func(n *Node) { n.Available++ }, "processors": func(n *Node) { n.Processors++ }, "active": func(n *Node) { n.Active++ },
		"reserved": func(n *Node) { n.Reserved++ }, "hibernated": func(n *Node) { n.Hibernated++ }, "free": func(n *Node) { n.DiskFree++ }, "state": func(n *Node) { n.State = "x" },
	} {
		other := last
		change(&other)
		reports(t, s, other, false)
		if got := nodes(t, s); !reflect.DeepEqual(got, []Node{last}) {
			t.Errorf("its %s is another: it holds %+v", what, got)
		}
	}
	if _, err := s.Report(Node{}); err == nil {
		t.Error("a node with no id was written down")
	}
}

func TestOfManyReportsOfOneMomentOneIsKept(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	var all sync.WaitGroup
	kept := make([]bool, 20)
	for i := range kept {
		all.Go(func() {
			report := node("one")
			report.Active = int64(i)
			var err error
			if kept[i], err = s.Report(report); err != nil {
				t.Error(err)
			}
		})
	}
	all.Wait()
	got := nodes(t, s)
	if len(got) != 1 {
		t.Fatalf("it holds %+v", got)
	}
	for i, was := range kept {
		if was != (got[0].Active == int64(i)) {
			t.Errorf("report %d was kept: %v, and %d is what is there", i, was, got[0].Active)
		}
	}
}

func TestTheLatestOfManyReportsAtOnceIsKept(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	var all sync.WaitGroup
	for at := range int64(50) {
		all.Go(func() {
			report := node("one")
			report.At, report.Active = at, at
			if _, err := s.Report(report); err != nil {
				t.Error(err)
			}
		})
	}
	all.Wait()
	if got := nodes(t, s); len(got) != 1 || got[0].At != 49 || got[0].Active != 49 {
		t.Errorf("it holds %+v", got)
	}
}
