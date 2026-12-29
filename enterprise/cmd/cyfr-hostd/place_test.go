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
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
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
	machine := t.TempDir()
	if err := errors.Join(os.WriteFile(filepath.Join(machine, "meminfo"), []byte("MemTotal: 67108864 kB\nMemAvailable: 41943040 kB\n"), 0o600),
		os.MkdirAll(filepath.Join(machine, "self/ns"), 0o700), os.Symlink("pid:[4026531836]", filepath.Join(machine, "self/ns/pid")), os.Mkdir(filepath.Join(machine, "9"), 0o700)); err != nil {
		t.Fatal(err)
	}
	t.Setenv(procOf, machine)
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
	d.ends(d.terminate)
}
