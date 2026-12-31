// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const whom = `{"loci":{"loc_c56becd6b425f543725007c8c3d3440c":{"tls_key":"c9ESyzLpV0TyUnPEBMv_HP4gHOGtD2edoJwFZSjguy4"}},"v":1}`

// places has the home at host ask for a place, and is the answer.
func (d *daemon) places(host, ask string) (is map[string]string) {
	d.Helper()
	request, err := http.NewRequest(http.MethodGet, "http://"+d.address+"/place?ask="+url.QueryEscape(ask), nil)
	if err != nil {
		d.Fatal(err)
	}
	request.Host = host
	got, err := http.DefaultClient.Do(request)
	if err != nil {
		d.Fatal(err)
	}
	defer got.Body.Close()
	text, err := io.ReadAll(got.Body)
	if err != nil || got.StatusCode != http.StatusOK || json.Unmarshal(text, &is) != nil {
		d.Fatalf("it is answered %d, %s, %v", got.StatusCode, text, err)
	}
	return is
}

// identity is a node's id and its key, as it prints them.
func identityOf(t *testing.T, root string) (id, key string) {
	t.Helper()
	out := does(t, root, "node", "identity")
	if _, err := fmt.Sscanf(out, "CYFR_NODE_ID=%s\nCYFR_NODE_KEY=%s\n", &id, &key); err != nil {
		t.Fatalf("it printed %q, %v", out, err)
	}
	return id, key
}

// Two nodes, each a process of its own: a home of the one is known to the Locus of the
// other for as long as it is open, and the other's machine is taken away once it says
// itself that nothing is left there.
func TestAHomeIsPlacedOnAnotherNodeUntilThatIsDrained(t *testing.T) {
	// What runs on this very machine is nobody's here.
	machine(t)
	a, k := daemons(t), daemons(t)
	with := []string{"--locus", "10.0.0.2", "--kvm-listen", "127.0.0.1:0", "--kvm-host", "kvm-1.example"}
	runs := must(t, k, with...)
	if err := os.WriteFile(filepath.Join(k, "locus/public/locus.json"), []byte(whom), 0o444); err != nil {
		t.Fatal(err)
	}
	has := must(t, a, "--place")
	idA, keyA := identityOf(t, a)
	idK, keyK := identityOf(t, k)
	id, _ := creates(t, a, "home.example")
	ask := func(more string) string {
		return `{"op":"place","handle":"h_1","memory_bytes":1073741824,"processors":1` + more + `}`
	}
	if is := has.places("home.example", ask("")); is["is"] != "unavailable" {
		t.Errorf("before the nodes know each other it is answered %v", is)
	}
	does(t, k, "node", "trust", idA, keyA)
	does(t, a, "node", "trust", idK, keyK, "--at", runs.kvm)
	var placed map[string]string
	eventually(t, "it is placed", func() bool { placed = has.places("home.example", ask("")); return placed["is"] == "placed" })
	at := filepath.Join(k, "locus/homes", id+".json")
	text, err := os.ReadFile(at)
	if err != nil || !strings.Contains(string(text), `"secret":"`+placed["credential"]+`"`) || placed["node_id"] != idK || placed["address"] != "kvm-1.example:4200" || placed["identities"] != whom {
		t.Errorf("it is answered %v, and is known by %s, %v", placed, text, err)
	}
	if about, err := os.Lstat(at); err != nil || about.Mode() != 0o400 {
		t.Errorf("that is %v, %v", about, err)
	}
	if is := has.places("home.example", strings.Replace(ask(""), "{", `{"home":"ponmlkjihgfedcba",`, 1)); is["is"] != "refused" {
		t.Errorf("another home's is answered %v", is)
	}
	if list := does(t, a, "node", "list"); !strings.Contains(list, runs.kvm) || !strings.Contains(list, "ready") || !strings.Contains(list, "ago") {
		t.Errorf("it lists\n%s", list)
	}
	if is := does(t, k, "node", "status"); !strings.Contains(is, "VIRTUAL MACHINES") {
		t.Errorf("it stands as\n%s", is)
	}
	// It is started again meanwhile, and the home is known still.
	runs.ends(runs.terminate)
	runs = must(t, k, append(with[:3:3], runs.kvm, "--kvm-host", "kvm-1.example")...)
	if _, err := os.Lstat(at); err != nil {
		t.Errorf("a restart took it away: %v", err)
	}
	// A disk is made there.
	disk := filepath.Join(k, "locus/private/kept", id, "0a.img")
	if err := os.MkdirAll(disk, 0o700); err != nil {
		t.Fatal(err)
	}
	refuses(t, a, "is not draining", "node", "drained", idK)
	refuses(t, k, "is not draining", "node", "drained", idK)
	// A node is its own operator's to drain, and no other's.
	refuses(t, a, "--kvm-listen", "node", "drain")
	if out, said, exit := types(t, k, "node", "drain"); exit != operator.Done || out != "draining\n" || !strings.Contains(said, "node drained") {
		t.Errorf("it is drained with %d: %q, %s", exit, out, said)
	}
	refuses(t, a, "not known to be empty", "node", "drained", idK)
	refuses(t, k, "disks are kept", "node", "drained", idK)
	if is := has.places("home.example", ask(`,"node_id":"`+idK+`"`)); is["is"] != "placed" {
		t.Errorf("where its disk is, it is answered %v", is)
	}
	if is := has.places("home.example", `{"op":"release","handle":"h_1","memory_bytes":1073741824,"last":true,"node_id":"`+idK+`"}`); is["is"] != "released" {
		t.Errorf("it is answered %v", is)
	}
	gone := func() bool { _, err := os.Lstat(at); return errors.Is(err, fs.ErrNotExist) }
	eventually(t, "it is known there no more", gone)
	if err := os.RemoveAll(filepath.Dir(disk)); err != nil {
		t.Fatal(err)
	}
	refuses(t, a, "not known to be empty", "node", "drained", idK)
	for _, by := range []string{k, a, k} {
		if out := does(t, by, "node", "drained", idK); out != "CYFR_NODE_DRAINED="+idK+"\n" {
			t.Errorf("it printed %q", out)
		}
	}
	if is := has.places("home.example", ask("")); is["is"] == "placed" {
		t.Errorf("a node that is drained has %v", is)
	}
	// Started as one that runs nothing for others it is drained still, and its own homes
	// have no Locus: it said that nothing comes there.
	runs.ends(runs.terminate)
	bare := must(t, k, "--locus", "10.0.0.2")
	creates(t, k, "own.example")
	if is, _ := bare.ask("own.example"); is.Locus != "" {
		t.Errorf("a home of its own has its Locus at %q", is.Locus)
	}
	does(t, k, "node", "undrain")
	does(t, k, "home", "close", "own.example")
	if is, _ := bare.ask("own.example"); is.Locus == "" {
		t.Error("a home of its own has no Locus once the node is drained no more")
	}
	bare.ends(bare.terminate)
	runs = must(t, k, append(with[:3:3], runs.kvm, "--kvm-host", "kvm-1.example")...)
	eventually(t, "it is placed again", func() bool { return has.places("home.example", ask(""))["is"] == "placed" })
	// Its node closes it, and it is known nowhere by the time that has ended.
	said := has.ends(has.terminate) + runs.ends(runs.terminate)
	if !gone() {
		t.Error("a home that is closed is known there still")
	}
	if strings.Contains(said, placed["credential"]) || strings.Contains(said, "h_1") {
		t.Errorf("what is a home's alone is written down\n%s", said)
	}
}

// While a restore is under way every other node is held, and one that is trusted no more has no
// home known to the Locus here from that moment, whether that was to be so before or not. What
// is under way with it, as the backup has it, holds up neither the first time that it is asked
// for nor the next, where something could not be taken. Nothing else goes: neither what is
// another's nor what is being written for a home that opens.
func TestANodeThatIsTrustedNoMoreHasNoHomeHereDuringARestore(t *testing.T) {
	machine(t)
	root := daemons(t)
	with := []string{"--locus", "10.0.0.2", "--kvm-listen", "127.0.0.1:0", "--kvm-host", "kvm-1.example"}
	d := must(t, root, with...)
	own, _ := creates(t, root, "own.example")
	self, _ := identityOf(t, root)
	const first, second, ended, others = "abcdefghijklmnop", "bcdefghijklmnopq", "defghijklmnopqrs", "qrstuvwxyz234567"
	var nodes []*identity.Key
	for range 2 {
		node, err := identity.Load(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		does(t, root, "node", "trust", node.ID(), identity.WritePublic(node.Public()))
		nodes = append(nodes, node)
	}
	d.ends(d.terminate)
	at := func(name string) string { return filepath.Join(root, "locus", "homes", name) }
	rows, err := store.New(filepath.Join(root, "hostd.db"))
	if err != nil {
		t.Fatal(err)
	}
	for home, by := range map[string]*identity.Key{first: nodes[0], second: nodes[0], ended: nodes[0], others: nodes[1]} {
		if err := rows.Heed(store.Credential{Home: home, Node: self, By: by.ID(), Epoch: 1, Live: true}, by.Public(), false, nil); err != nil {
			t.Fatal(err)
		}
	}
	stands := store.Stand{ID: strings.Repeat("0a", 16), Home: first, Host: "first.example", Primary: nodes[0].ID(), Node: self, State: store.StandbyStanding, Started: 1}
	if err := errors.Join(rows.Ended(ended, self), rows.AddStand(stands), rows.Close()); err != nil {
		t.Fatal(err)
	}
	database := filepath.Join(root, "hostd.db")
	backup, err := os.ReadFile(database)
	if err != nil {
		t.Fatal(err)
	}
	does(t, root, "node", "list") // It is opened since.
	if err := os.WriteFile(database, backup, 0o600); err != nil {
		t.Fatal(err)
	}
	d = must(t, root, with...)
	if list := does(t, root, "node", "list"); strings.Count(list, " held ") != 2 {
		t.Errorf("no restore is under way:\n%s", list)
	}
	does(t, root, "node", "unbar", own)
	if _, status := d.ask("own.example"); status != http.StatusOK {
		t.Fatalf("its own home answered %d", status)
	}
	half := "cdefghijklmnopqr.json.new"
	// What homes of other nodes were known by went as it started. This is there all the same.
	for _, name := range []string{half, second + ".json", ended + ".json", others + ".json"} {
		if err := os.WriteFile(at(name), []byte("{}"), 0o400); err != nil {
			t.Fatal(err)
		}
	}
	stays := at(first + ".json")
	if err := os.MkdirAll(filepath.Join(stays, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	knows := func(when string, names ...string) {
		t.Helper()
		all, err := os.ReadDir(filepath.Join(root, "locus", "homes"))
		var is []string
		for _, one := range all {
			is = append(is, one.Name())
		}
		if slices.Sort(names); err != nil || !slices.Equal(is, names) {
			t.Errorf("%s its Locus knows %q, %v", when, is, err)
		}
	}
	knows("before that", first+".json", second+".json", ended+".json", others+".json", own+".json", half)
	for range 2 {
		refuses(t, root, first+" (", "node", "untrust", nodes[0].ID())
		knows("while one cannot be taken", first+".json", others+".json", own+".json", half)
	}
	if err := errors.Join(os.RemoveAll(stays), os.WriteFile(stays, []byte("{}"), 0o400)); err != nil {
		t.Fatal(err)
	}
	// What a home of its keeps here is said once it can be looked at, and as often as it is
	// asked for.
	disks := programsKept(t, root, second)
	all := filepath.Dir(disks)
	if err := errors.Join(os.Rename(all, all+".old"), os.Symlink(all+".old", all)); err != nil {
		t.Fatal(err)
	}
	refuses(t, root, "is trusted no more", "node", "untrust", nodes[0].ID())
	knows("after that", others+".json", own+".json", half)
	if err := errors.Join(os.Remove(all), os.Rename(all+".old", all)); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if out, said, exit := types(t, root, "node", "untrust", nodes[0].ID()); exit != operator.Done || out != "not trusted any more: "+nodes[0].ID()+"\n" || !strings.Contains(said, "what the home "+second+" keeps here stays") {
			t.Errorf("it ended with %d, and printed %q: %s", exit, out, said)
		}
	}
	if err := os.RemoveAll(disks); err != nil {
		t.Fatal(err)
	}
	refuses(t, root, "does not trust it", "node", "untrust", nodes[0].ID())
	d.ends(d.terminate)
}

// A node that is started without --place says nothing of it to its homes.
func TestAHomeIsToldOfNoPlaceWhereThereIsNone(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	d.ask("home.example")
	if _, err := os.Lstat(filepath.Join(root, "homes", id, "run", "witness.sock")); err != nil {
		t.Error(err)
	}
	if _, err := os.Lstat(filepath.Join(root, "homes", id, "run", "place.sock")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("there is one: %v", err)
	}
	own, _ := identityOf(t, root)
	refuses(t, root, "serve --place", "node", "drained", own)
	refuses(t, root, "serve --place", "node", "drain")
	// Nor does it have a Locus to look at for a node that it never knew.
	stranger := strings.Repeat("0", 32)
	if out, said, exit := types(t, root, "node", "untrust", stranger); exit != operator.NotDone || out != "" ||
		said != "cyfr-hostd: the node "+stranger+": this node does not trust it: `cyfr-hostd node trust` has it do so\n" {
		t.Errorf("a node that it does not know is trusted no more with %d: %q, %s", exit, out, said)
	}
	d.ends(d.terminate)
}

// machine is what /proc says of a machine whose Locus runs, and has no virtual machine, which a
// test's nodes find. It is what the Locus stops by, and starts again.
func machine(t *testing.T) (locus func(runs bool)) {
	t.Helper()
	at := t.TempDir()
	keeper := filepath.Join(at, "100/cgroup")
	locus = func(runs bool) {
		t.Helper()
		err := os.RemoveAll(filepath.Dir(keeper))
		if runs {
			err = errors.Join(err, os.Mkdir(filepath.Dir(keeper), 0o700), os.WriteFile(filepath.Join(at, "100/status"), []byte("Name:\tlocus\nUid:\t0\t0\t0\t0\n"), 0o600), os.WriteFile(keeper, []byte("0::/docker/1f/service/keeper\n"), 0o600))
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	if err := errors.Join(os.WriteFile(filepath.Join(at, "meminfo"), []byte("MemTotal: 67108864 kB\nMemAvailable: 41943040 kB\n"), 0o600),
		os.MkdirAll(filepath.Join(at, "self/ns"), 0o700), os.Symlink("pid:[4026531836]", filepath.Join(at, "self/ns/pid")), os.Mkdir(filepath.Join(at, "9"), 0o700)); err != nil {
		t.Fatal(err)
	}
	locus(true)
	t.Setenv(procOf, at)
	return locus
}

// A machine's Locus is started once cyfr-hostd has made what it is given, and may end. Before it
// runs what the machine has is not known: that is said, no home is placed there, and the node is
// not drained.
func TestANodeWhoseLocusDoesNotRunIsNotMeasured(t *testing.T) {
	locus := machine(t)
	locus(false)
	a, k := daemons(t), daemons(t)
	runs, has := runsMachines(t, k, "127.0.0.1:0"), must(t, a, "--place")
	id, key := identityOf(t, k)
	knows(t, k, a)
	does(t, a, "node", "trust", id, key, "--at", runs.kvm)
	creates(t, a, "home.example")
	unknown := func(when string) {
		t.Helper()
		if is := does(t, k, "node", "status"); !strings.Contains(is, "not to be measured: no Locus is seen to run") {
			t.Errorf("%s: it stands as\n%s", when, is)
		}
	}
	unknown("before its Locus runs")
	if is := has.places("home.example", asksPlace); is["is"] != "unavailable" {
		t.Errorf("a home is answered %v", is)
	}
	locus(true)
	eventually(t, "it is placed once it does", func() bool { return has.places("home.example", asksPlace)["is"] == "placed" })
	locus(false)
	unknown("once its Locus has ended")
	if _, said, exit := types(t, k, "node", "drain"); exit != operator.Done {
		t.Errorf("it is drained with %d: %s", exit, said)
	}
	refuses(t, k, "no Locus is seen to run", "node", "drained", id)
	has.ends(has.terminate)
	if said := runs.ends(runs.terminate); !strings.Contains(said, "no home is placed on this machine before its Locus runs") {
		t.Errorf("it wrote down\n%s", said)
	}
}

// teller is what the teller of the home at host is, by its home's own word.
func (d *daemon) teller(host string) fakehome.Teller {
	d.Helper()
	request, err := http.NewRequest(http.MethodGet, "http://"+d.address+"/teller", nil)
	if err != nil {
		d.Fatal(err)
	}
	request.Host = host
	got, err := http.DefaultClient.Do(request)
	if err != nil {
		d.Fatal(err)
	}
	defer got.Body.Close()
	var is fakehome.Answer
	if err := json.NewDecoder(got.Body).Decode(&is); err != nil || is.Teller == nil {
		d.Fatalf("it is answered %d, %+v, %v", got.StatusCode, is, err)
	}
	return *is.Teller
}

// Nodes that are each a process of their own: the teller of a home that is placed on
// another node is shown a file that names that one's Locus, for as long as it is, and
// what the home keeps there is another node's by an operator's word, and goes with it.
func TestWhatAHomeHasAtAnotherNodeIsKnownAndGoesWithIt(t *testing.T) {
	machine(t)
	a, b, k := daemons(t), daemons(t), daemons(t)
	with := []string{"--locus", "10.0.0.2", "--kvm-host", "kvm-1.example", "--kvm-listen"}
	runs := must(t, k, append(with, "127.0.0.1:0")...)
	if err := os.WriteFile(filepath.Join(k, "locus/public/locus.json"), []byte(whom), 0o444); err != nil {
		t.Fatal(err)
	}
	has := must(t, a, "--place")
	stands := must(t, b)
	stands.ends(stands.terminate)
	idA, keyA := identityOf(t, a)
	idB, keyB := identityOf(t, b)
	idK, keyK := identityOf(t, k)
	does(t, k, "node", "trust", idA, keyA)
	does(t, a, "node", "trust", idK, keyK, "--at", runs.kvm)
	id, _ := creates(t, a, "home.example")
	loci := filepath.Join(a, "homes", id, "loci.json")
	says := func(what, want string) {
		t.Helper()
		text, err := os.ReadFile(loci)
		if errors.Is(err, fs.ErrNotExist) {
			err = nil
		}
		if err != nil || string(text) != want {
			t.Errorf("%s: its teller is shown %q, %v", what, text, err)
		}
	}
	if is := has.teller("home.example"); is.Identities != loci {
		t.Errorf("its teller reads %q", is.Identities)
	}
	says("before it is placed", "")
	place := `{"op":"place","handle":"h_1","memory_bytes":1073741824,"processors":1}`
	eventually(t, "it is placed", func() bool { return has.places("home.example", place)["is"] == "placed" })
	says("once it is placed", whom)
	// It is killed, and the next says so of nobody.
	has.kill()
	says("after it was killed", whom)
	has = must(t, a, "--place")
	says("by the next", "")
	eventually(t, "it is placed again", func() bool { return has.places("home.example", place)["is"] == "placed" })
	does(t, a, "home", "close", id)
	says("once it has closed", "")

	disk := filepath.Join(k, "locus/private/kept", id, "0a.img")
	if err := os.MkdirAll(disk, 0o700); err != nil {
		t.Fatal(err)
	}
	// Its keeper takes no other's word, and its own operator's alone.
	refuses(t, k, "does not trust it", "node", "rebind", id, idB)
	does(t, k, "node", "trust", idB, keyB)
	refuses(t, k, "never known", "node", "rebind", "aaaaaaaaaaaaaaaa", idB)
	if out := does(t, k, "node", "rebind", id, idB); !strings.Contains(out, id) || !strings.Contains(out, idB) {
		t.Errorf("it printed %q", out)
	}
	refuses(t, a, idK, "home", "remove", id, "--yes")
	if _, err := os.Lstat(disk); err != nil {
		t.Errorf("another node's word deleted it: %v", err)
	}
	// And while nobody serves there.
	said := runs.ends(runs.terminate)
	does(t, k, "node", "rebind", id, idA)
	refuses(t, a, idK, "home", "remove", id, "--yes")
	if state, _ := listed(t, a, "home.example"); state != "removed" {
		t.Errorf("it is %s", state)
	}
	if _, err := os.Lstat(filepath.Join(a, "homes", id, "home")); err != nil {
		t.Errorf("what is here of it went: %v", err)
	}
	runs = must(t, k, append(with, runs.kvm)...)
	// By a node too that places no home any more, or that serves none.
	said += has.ends(has.terminate)
	if out := does(t, a, "home", "remove", id, "--yes"); !strings.Contains(out, id) {
		t.Errorf("it printed %q", out)
	}
	for _, path := range []string{filepath.Dir(disk), filepath.Join(a, "homes", id)} {
		if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
			t.Errorf("%s is there still: %v", path, err)
		}
	}
	if said += runs.ends(runs.terminate); strings.Contains(said, "h_1") {
		t.Errorf("what is a home's alone is written down\n%s", said)
	}
}

const asksPlace = `{"op":"place","handle":"h_1","memory_bytes":1073741824,"processors":1}`

// runsMachines is a node that runs virtual machines for others, whose Locus says who it is.
// It is started with no object storage.
func runsMachines(t *testing.T, root, at string) *daemon {
	t.Helper()
	d := must(t, root, "--locus", "10.0.0.2", "--kvm-host", "kvm-1.example", "--kvm-listen", at)
	if err := os.WriteFile(filepath.Join(root, "locus/public/locus.json"), []byte(whom), 0o444); err != nil && !errors.Is(err, fs.ErrPermission) {
		t.Fatal(err)
	}
	return d
}

// A home of three daemons' moves while the one that keeps its people's disks is away, and the
// node that it left is gone by the time that one is back. The disks are there for the node
// that has the home, and go with the home at its word, by no operator's. Of a home that did
// not move they are nobody's once its node is trusted no more, and that is said.
func TestAHomesDisksOnAnotherNodeGoWhereTheHomeGoes(t *testing.T) {
	machine(t)
	bucket, first, second, keeper := replicatest.New(t), daemons(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	k := runsMachines(t, keeper, "127.0.0.1:0")
	at := k.kvm
	a, b := must(t, first, append(args, "--place")...), must(t, second, append(others, "--place")...)
	to := knows(t, first, second)
	knows(t, second, first)
	idA, idK := knows(t, keeper, first), ""
	knows(t, keeper, second)
	for _, root := range []string{first, second} {
		id, key := identityOf(t, keeper)
		does(t, root, "node", "trust", id, key, "--at", at)
		idK = id
	}
	homes, disks := map[string]string{}, map[string]string{}
	for _, host := range []string{"home.example", "stays.example"} {
		id, _ := creates(t, first, host)
		does(t, first, "home", "replicate", id)
		eventually(t, "it is placed", func() bool { return a.places(host, asksPlace)["is"] == "placed" })
		homes[host], disks[host] = id, filepath.Join(keeper, "locus/private/kept", id, "0a.img", "note")
		if err := errors.Join(os.MkdirAll(filepath.Dir(disks[host]), 0o700), os.WriteFile(disks[host], []byte(host), 0o600)); err != nil {
			t.Fatal(err)
		}
	}
	is := func(when, host string, there bool) {
		t.Helper()
		text, err := os.ReadFile(disks[host])
		if there && string(text) != host || !there && !errors.Is(err, fs.ErrNotExist) {
			t.Errorf("%s: the disk of %s is %q, %v", when, host, text, err)
		}
	}
	k.kill()
	id := transfers(t, first, "home.example", to)
	comes(t, first, id, "done")
	comes(t, second, id, "done")
	a.kill()
	k = runsMachines(t, keeper, at)
	eventually(t, "it is placed where its disk is", func() bool {
		return b.places("home.example", strings.TrimSuffix(asksPlace, "}")+`,"node_id":"`+idK+`"}`)["is"] == "placed"
	})
	is("once it has moved", "home.example", true)
	out, said, exit := types(t, keeper, "node", "untrust", idA)
	if exit != operator.Done || !strings.Contains(said, homes["stays.example"]) || strings.Count(said, "node rebind") != 1 {
		t.Errorf("it is trusted no more by %d: %q, %s", exit, out, said)
	}
	does(t, second, "home", "remove", "home.example", "--yes")
	is("once it is removed", "home.example", false)
	is("of another", "stays.example", true)
	for _, key := range bucket.Keys() {
		if strings.Contains(key, homes["home.example"]) {
			t.Errorf("there is still %s", key)
		}
	}
	b.ends(b.terminate)
	k.ends(k.terminate)
}

// The machine of a node that was drained is gone for good, and the node is trusted no more: no
// home that was placed there is held up by that as it is removed.
func TestANodeThatWasTakenAwayHoldsUpNoHome(t *testing.T) {
	machine(t)
	bucket, root, keeper := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, root, bucket)
	k := runsMachines(t, keeper, "127.0.0.1:0")
	a := must(t, root, append(args, "--place")...)
	knows(t, keeper, root)
	idK, key := identityOf(t, keeper)
	does(t, root, "node", "trust", idK, key, "--at", k.kvm)
	id, _ := creates(t, root, "home.example")
	does(t, root, "home", "replicate", id)
	eventually(t, "it is placed", func() bool { return a.places("home.example", asksPlace)["is"] == "placed" })
	does(t, root, "home", "close", id)
	if _, said, exit := types(t, keeper, "node", "drain"); exit != operator.Done {
		t.Fatalf("it does not drain: %s", said)
	}
	eventually(t, "it is drained", func() bool { _, _, exit := types(t, keeper, "node", "drained", idK); return exit == operator.Done })
	does(t, root, "node", "drained", idK)
	page := "group/places/" + id
	was := string(bucket.Get(page))
	// It is not trusted for longer than it takes to write down that nothing is there.
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, page) {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	refuses(t, root, "is trusted still", "node", "untrust", idK)
	bucket.Breaks(nil)
	does(t, root, "node", "untrust", idK)
	if is := string(bucket.Get(page)); is == "" || is == was {
		t.Errorf("what stands beside its claim is %q", is)
	}
	k.kill()
	does(t, root, "home", "remove", id, "--yes")
	a.ends(a.terminate)
}

// Two nodes of which the one runs the other's virtual machines and stands by for its home:
// the home's people go on there, whichever node is started again, and find their disks.
func TestAHomeGoesOnAtTheNodeThatStandsByForIt(t *testing.T) {
	machine(t)
	bucket, a, k := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, a, bucket)
	with, _ := keeps(t, k, bucket)
	with = append(with, "--locus", "10.0.0.2", "--kvm-host", "kvm-1.example", "--kvm-listen")
	runs := must(t, k, append(with, "127.0.0.1:0")...)
	if err := os.WriteFile(filepath.Join(k, "locus/public/locus.json"), []byte(whom), 0o444); err != nil {
		t.Fatal(err)
	}
	args = append(args, "--place")
	has := must(t, a, args...)
	idA, keyA := identityOf(t, a)
	idK, keyK := identityOf(t, k)
	does(t, k, "node", "trust", idA, keyA)
	does(t, a, "node", "trust", idK, keyK, "--at", runs.kvm)
	id, _ := creates(t, a, "home.example")
	does(t, a, "home", "replicate", id)
	place := `{"op":"place","handle":"h_1","memory_bytes":1073741824,"processors":1,"node_id":"` + idK + `"}`
	goesOn := func(when string) {
		t.Helper()
		eventually(t, when+" it is placed", func() bool { return has.places("home.example", place)["is"] == "placed" })
	}
	goesOn("at first")
	kept := programsKept(t, k, id)
	does(t, a, "standby", "set", id, "--to", idK)
	current(t, a, k)
	goesOn("stood by for")
	known := func() string {
		text, err := os.ReadFile(filepath.Join(k, "locus/homes", id+".json"))
		if err != nil {
			t.Error(err)
		}
		return string(text)
	}
	before := known()
	runs.ends(runs.terminate)
	runs = must(t, k, append(with, runs.kvm)...)
	if after := known(); after != before {
		t.Errorf("a restart of the node that stands by has it be known by %q, and not by %q", after, before)
	}
	goesOn("started again")
	does(t, a, "standby", "clear", id)
	eventually(t, "it is cleared there", func() bool { return standsBy(t, k).State == "cleared" })
	goesOn("cleared")
	if _, err := os.Lstat(kept); err != nil {
		t.Errorf("what its programs keep: %v", err)
	}
	has.ends(has.terminate)
	runs.ends(runs.terminate)
}
