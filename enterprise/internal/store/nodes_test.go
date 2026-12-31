// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"crypto/ed25519"
	"crypto/sha256"
	"errors"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
)

// public is a key that is the name's own.
func public(name string) ed25519.PublicKey {
	of := sha256.Sum256([]byte(name))
	return ed25519.NewKeyFromSeed(of[:]).Public().(ed25519.PublicKey)
}

func node(name string) Node {
	return Node{
		ID: identity.IDOf(public(name)), Public: public(name), Address: name + ".example:7000", KVM: true, Capacity: 64 << 30, Available: 40 << 30, Reserved: 2 << 30,
		Processors: 16, DiskFree: 1 << 40, Active: 5, Hibernated: 9, HibernatedBytes: 3 << 30, KeptDisks: 11, State: NodeReady, Epoch: 3, At: 1789305249602,
	}
}

// silent is a node that is trusted and has said nothing.
func silent(name string) Node {
	return Node{ID: node(name).ID, Public: public(name), State: NodeOffline}
}

func nodes(t *testing.T, s *Store) []Node {
	t.Helper()
	all, err := s.Nodes()
	must(t, err)
	return all
}

func trusts(t *testing.T, s *Store, names ...string) {
	t.Helper()
	for _, name := range names {
		must(t, s.Trust(node(name).ID, public(name)))
	}
}

func reports(t *testing.T, s *Store, n Node, writes bool) {
	t.Helper()
	if written, err := s.Report(n); err != nil || written != writes {
		t.Errorf("%+v: %v, %v", n, written, err)
	}
}

// sorted are the nodes as they are listed: by their ids.
func sorted(all ...Node) []Node {
	slices.SortFunc(all, func(a, b Node) int { return strings.Compare(a.ID, b.ID) })
	return all
}

func TestWhatANodeSaysLastIsThereAfterTheFileIsOpenedAgain(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	if got := nodes(t, s); len(got) != 0 {
		t.Errorf("a new file holds %+v", got)
	}
	trusts(t, s, "one", "two", "one")
	if got := nodes(t, s); !reflect.DeepEqual(got, sorted(silent("one"), silent("two"))) {
		t.Errorf("before either says anything it holds %+v", got)
	}
	one, two := node("one"), node("two")
	reports(t, s, two, true)
	reports(t, s, one, true)
	// All it says is new, whatever it is.
	two = Node{ID: two.ID, Public: two.Public, Address: "elsewhere.example:7000", Capacity: 1, Available: 2, Reserved: 3, Processors: 4, DiskFree: 5, Active: 6, Hibernated: 7, HibernatedBytes: 8, KeptDisks: 9, State: NodeDraining, Epoch: 3, At: two.At + 1}
	reports(t, s, two, true)
	// Trusted again it is as it was.
	trusts(t, s, "two")
	must(t, s.Close())
	s = open(t, path)
	if got := nodes(t, s); !reflect.DeepEqual(got, sorted(one, two)) {
		t.Errorf("opened again, it holds %+v", got)
	}
	must(t, s.Untrust(one.ID))
	if err := s.Untrust(one.ID); !errors.Is(err, ErrUntrusted) {
		t.Errorf("it went twice: %v", err)
	}
	if got := nodes(t, s); !reflect.DeepEqual(got, []Node{two}) {
		t.Errorf("it holds %+v", got)
	}
}

// What a node is known by is its operator's word, which no report gives or
// changes: not one of a node nobody trusts, nor one that names another key.
func TestWhatANodeIsKnownByNeverChangesByWhatItSays(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.db")
	s := open(t, path)
	stranger := node("stranger")
	if written, err := s.Report(stranger); written || !errors.Is(err, ErrUntrusted) {
		t.Errorf("a node nobody trusts: %v, %v", written, err)
	}
	if _, err := s.Trusted(stranger.ID); !errors.Is(err, ErrUntrusted) {
		t.Errorf("it is known by a key: %v", err)
	}
	trusts(t, s, "one")
	reports(t, s, node("one"), true)
	for what, change := range map[string]func(*Node){
		"another key":        func(n *Node) { n.Public = public("two") },
		"no key":             func(n *Node) { n.Public = nil },
		"a part of its key":  func(n *Node) { n.Public = n.Public[:31] },
		"another node's id":  func(n *Node) { n.ID = node("two").ID },
		"the other whole":    func(n *Node) { *n = node("two") },
		"no id":              func(n *Node) { n.ID = "" },
		"its key and no row": func(n *Node) { n.ID, n.Public = stranger.ID, stranger.Public },
	} {
		other := node("one")
		other.At++
		change(&other)
		if written, err := s.Report(other); written || err == nil {
			t.Errorf("%s: %v, %v", what, written, err)
		}
	}
	for what, one := range map[string]struct {
		id  string
		key ed25519.PublicKey
	}{"another's key": {node("one").ID, public("two")}, "no key": {node("one").ID, nil}, "a longer one": {node("one").ID, append(public("one"), 0)}, "no id": {"", public("one")}} {
		if s.Trust(one.id, one.key) == nil {
			t.Errorf("trusted by %s", what)
		}
	}
	if got := nodes(t, s); !reflect.DeepEqual(got, []Node{node("one")}) {
		t.Errorf("it holds %+v", got)
	}
	// Whoever writes past this package is found out as it is read.
	_, err := s.db.Exec("UPDATE nodes SET public_key = ?", []byte(public("two")))
	must(t, err)
	if key, err := s.Trusted(node("one").ID); err == nil {
		t.Errorf("it is known by %x", key)
	}
	if all, err := s.Nodes(); err == nil {
		t.Errorf("it holds %+v", all)
	}
	if s.Trust(node("one").ID, public("one")) == nil {
		t.Error("it is trusted by one key and known by another")
	}
}

// No number that a node says of itself is less than nothing, and no state is one
// there is not, whoever writes the row.
func TestARowOfANodeHoldsWhatOneCanBe(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one")
	for what, change := range map[string]func(*Node){
		"capacity": func(n *Node) { n.Capacity = -1 }, "available": func(n *Node) { n.Available = -1 }, "processors": func(n *Node) { n.Processors = -1 },
		"active": func(n *Node) { n.Active = -1 }, "reserved": func(n *Node) { n.Reserved = -1 }, "hibernated": func(n *Node) { n.Hibernated = -1 },
		"hibernated bytes": func(n *Node) { n.HibernatedBytes = -1 }, "kept disks": func(n *Node) { n.KeptDisks = -1 }, "free": func(n *Node) { n.DiskFree = -1 },
		"at": func(n *Node) { n.At = -1 }, "epoch": func(n *Node) { n.Epoch = -1; n.At = 1 }, "state": func(n *Node) { n.State = "lost" }, "no state": func(n *Node) { n.State = "" },
	} {
		wrong := node("one")
		change(&wrong)
		if what == "epoch" || what == "at" {
			// Such a one comes after nothing: it is written past the report.
			_, err := s.db.Exec("UPDATE nodes SET report_epoch = ?, reported_at = ?", wrong.Epoch, wrong.At)
			if err == nil {
				t.Errorf("%s is %+v", what, wrong)
			}
			continue
		}
		if written, err := s.Report(wrong); written || err == nil {
			t.Errorf("%s: %v, %v", what, written, err)
		}
	}
	for _, key := range [][]byte{nil, {}, make([]byte, 31), make([]byte, 33)} {
		if _, err := s.db.Exec("UPDATE nodes SET public_key = ?", key); err == nil {
			t.Errorf("its key has %d bytes", len(key))
		}
	}
	if got := nodes(t, s); !reflect.DeepEqual(got, []Node{silent("one")}) {
		t.Errorf("it holds %+v", got)
	}
}

// A report may come late, or twice. The clock of a node counts within one
// epoch, and of two that are of one moment the first is what it said.
func TestAReportThatComesAfterALaterOneIsPassedOver(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one")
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
		"reserved": func(n *Node) { n.Reserved++ }, "hibernated": func(n *Node) { n.Hibernated++ }, "free": func(n *Node) { n.DiskFree++ }, "state": func(n *Node) { n.State = NodeDraining },
		"hibernated bytes": func(n *Node) { n.HibernatedBytes++ }, "kept disks": func(n *Node) { n.KeptDisks++ },
	} {
		other := last
		change(&other)
		reports(t, s, other, false)
		if got := nodes(t, s); !reflect.DeepEqual(got, []Node{last}) {
			t.Errorf("its %s is another: it holds %+v", what, got)
		}
	}
}

func TestOfManyReportsOfOneMomentOneIsKept(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "hostd.db"))
	trusts(t, s, "one")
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
	trusts(t, s, "one")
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
