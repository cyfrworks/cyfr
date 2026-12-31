// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
)

// keeps is what a daemon is started with whose homes may be kept in the
// bucket, and the file of the key to that.
func keeps(t *testing.T, root string, bucket *replicatest.Bucket) (args []string, key string) {
	t.Helper()
	key = filepath.Join(root, "bucket.env")
	if err := os.WriteFile(key, []byte(replicatest.KeyFile()), 0o600); err != nil {
		t.Fatal(err)
	}
	return []string{
		"--replica-bucket", replicatest.Name, "--replica-region", replicatest.Region, "--replica-endpoint", bucket.URL,
		"--replica-prefix", "group", "--replica-credentials", key,
	}, key
}

// claimOf is the home's claim as the bucket has it, or nil.
func claimOf(t *testing.T, bucket *replicatest.Bucket, id string) *replica.Claim {
	t.Helper()
	text := bucket.Get("group/homes/" + id + "/claim")
	if text == nil {
		return nil
	}
	claim, err := replica.ReadClaim(text)
	if err != nil {
		t.Fatalf("%s: %v", text, err)
	}
	return &claim
}

// What an operator has done with a home that is kept in object storage too: by
// a daemon that serves, and by a command alone.
func TestAHomeIsKeptInObjectStorageToo(t *testing.T) {
	t.Parallel()
	root, bucket := daemons(t), replicatest.New(t)
	args, key := keeps(t, root, bucket)
	d := must(t, root, args...)
	id, _ := creates(t, root, "home.example")
	other, _ := creates(t, root, "other.example")
	if keys := bucket.Keys(); len(keys) != 0 {
		t.Errorf("nobody asked for it, and there is %q", keys)
	}
	if out := does(t, root, "home", "replicate", "home.example"); out != "replicated "+id+" home.example\n" {
		t.Errorf("it printed %q", out)
	}
	own, err := identity.Load(root)
	if err != nil {
		t.Fatal(err)
	}
	claim := claimOf(t, bucket, id)
	if claim == nil || claim.Owner != own.ID() || !claim.Open || claim.Base == nil {
		t.Fatalf("its claim is %+v, and the node is %s", claim, own.ID())
	}
	// It is claimed for each thing that is made in it, and once more as it opens.
	// Its teller is asked first whether it is old, and is gone after.
	does(t, root, "home", "close", id)
	starts := func() string {
		text, _ := os.ReadFile(filepath.Join(root, "homes", id, "teller", "starts"))
		return string(text)
	}
	before := starts()
	does(t, root, "home", "setup-link", id)
	if after := claimOf(t, bucket, id); after.Generation <= claim.Generation || after.Open {
		t.Errorf("its claim is %+v", after)
	}
	if after := starts(); after == before {
		t.Errorf("its teller started %s times by then, and no more", after)
	}
	if _, err := os.Stat(filepath.Join(root, "homes", id, "run", "teller.sock")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("its teller is there still: %v", err)
	}
	if _, status := d.ask("home.example"); status != http.StatusOK {
		t.Errorf("it answers %d", status)
	}
	// The key is nowhere but where it was: not in what is kept of the node, nor
	// in what a home is told.
	settings, err := os.ReadFile(settingsOf(root))
	if err != nil || strings.Contains(string(settings), replicatest.Secret) || !strings.Contains(string(settings), key) {
		t.Errorf("it keeps %s, %v", settings, err)
	}
	said := d.ends(d.terminate)
	if strings.Contains(said, replicatest.Secret) || strings.Contains(said, "ERROR") {
		t.Errorf("it wrote down\n%s", said)
	}
	if claim := claimOf(t, bucket, id); claim.Open {
		t.Error("it is closed, and its claim is not")
	}
	// With nobody serving.
	does(t, root, "home", "setup-link", id)
	if _, said, exit := types(t, root, "home", "replicate", other); exit != operator.NotDone || !strings.Contains(said, "start cyfr-hostd first") {
		t.Errorf("it ended with %d: %s", exit, said)
	}
	does(t, root, "home", "remove", id, "--yes")
	if keys := bucket.Keys(); len(keys) != 0 {
		t.Errorf("it is removed, and there is %q", keys)
	}
}

// The home is another node's by now: it does not open here, and its operator is
// told why. What is removed here of it is what is here.
func TestAHomeThatIsAnotherNodesDoesNotOpen(t *testing.T) {
	t.Parallel()
	root, bucket := daemons(t), replicatest.New(t)
	args, _ := keeps(t, root, bucket)
	d := must(t, root, args...)
	id, _ := creates(t, root, "home.example")
	does(t, root, "home", "replicate", id)
	does(t, root, "home", "close", id)
	claim := claimOf(t, bucket, id)
	claim.Owner = "another"
	theirs, err := json.Marshal(claim)
	if err != nil {
		t.Fatal(err)
	}
	bucket.Put("group/homes/"+id+"/claim", theirs)
	for _, does := range []string{"open", "setup-link"} {
		if _, said, exit := types(t, root, "home", does, id); exit != operator.NotDone || !strings.Contains(said, "ended with 76") {
			t.Errorf("home %s ended with %d: %s", does, exit, said)
		}
	}
	if state, reported := listed(t, root, "home.example"); state != "closed" || !reported {
		t.Errorf("it is %s, reported: %v", state, reported)
	}
	does(t, root, "home", "remove", id, "--yes")
	if text := bucket.Get("group/homes/" + id + "/claim"); string(text) != string(theirs) {
		t.Errorf("the other's claim is %s", text)
	}
	if said := d.ends(d.terminate); !strings.Contains(said, "is another node's, and stays in the object storage") {
		t.Errorf("it wrote down\n%s", said)
	}
}

// A storage that would let two nodes have one home is refused before any home
// is served, and one that is only silent keeps back the homes that are in it.
func TestAStorageThatIsNotToBeUsedIsNot(t *testing.T) {
	t.Parallel()
	for _, ignores := range []string{"If-Match", "If-None-Match"} {
		root, bucket := daemons(t), replicatest.New(t)
		bucket.Ignores(ignores)
		args, _ := keeps(t, root, bucket)
		if _, err := starts(t, root, args...); err == nil || !strings.Contains(err.Error(), "two nodes would have one home") {
			t.Errorf("one that ignores %s: %v", ignores, err)
		}
	}
	root, bucket := daemons(t), replicatest.New(t)
	args, key := keeps(t, root, bucket)
	if err := os.Chmod(key, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := starts(t, root, args...); err == nil || !strings.Contains(err.Error(), "this user's alone") {
		t.Errorf("a key that others read: %v", err)
	}
	if err := os.Chmod(key, 0o600); err != nil {
		t.Fatal(err)
	}
	bucket.Breaks(func(*http.Request) int { return http.StatusServiceUnavailable })
	d := must(t, root, args...)
	id, _ := creates(t, root, "home.example")
	if _, said, exit := types(t, root, "home", "replicate", id); exit != operator.NotDone || !strings.Contains(said, "does not answer") {
		t.Errorf("it ended with %d: %s", exit, said)
	}
	if _, status := d.ask("home.example"); status != http.StatusOK {
		t.Errorf("a home that is not in it answers %d", status)
	}
	bucket.Breaks(nil)
	does(t, root, "home", "replicate", id)
	d.ends(d.terminate)
	// A node that is started without it opens no home that is kept there, nor
	// removes one, of which something would be left.
	d = must(t, root)
	if _, status := d.ask("home.example"); status != http.StatusServiceUnavailable {
		t.Errorf("without its storage it answers %d", status)
	}
	for _, args := range [][]string{{"open", id}, {"setup-link", id}, {"remove", id, "--yes"}} {
		if _, said, exit := types(t, root, append([]string{"home"}, args...)...); exit != operator.NotDone || !strings.Contains(said, "--replica-bucket") {
			t.Errorf("home %s ended with %d: %s", args[0], exit, said)
		}
	}
	d.ends(d.terminate)
}

// The same with the real cyfrd, which keeps what is in it there: a home whose
// files are gone has them back from the bucket alone.
func TestAHomeOfTheRealProgramsIsHadBackFromObjectStorage(t *testing.T) {
	t.Parallel()
	root, bucket := daemons(t), replicatest.New(t)
	args, _ := keeps(t, root, bucket)
	d := real(t, root, args...)
	id := makes(t, root, "home.example")
	if !d.reaches("home.example") {
		t.Fatalf("it does not open; the daemon wrote down\n%s", d.ends(d.terminate))
	}
	does(t, root, "home", "replicate", id)
	first := claimOf(t, bucket, id)
	if first == nil || first.Base == nil || first.At == nil || first.At.Seq == 0 {
		t.Fatalf("its claim is %+v", first)
	}
	// A link that sets it up is there once it is told, and no link before it is
	// one any more.
	does(t, root, "home", "setup-link", id)
	does(t, root, "home", "close", id)
	second := claimOf(t, bucket, id)
	if second.Open || second.At.Seq <= first.At.Seq || second.Generation <= first.Generation {
		t.Errorf("its claim is %+v, after %+v", second, first)
	}
	// Nothing of its own is due, and the next copy of it is: by when the last was
	// made, whatever was done with the home since.
	var rows []struct {
		NextWake *int64 `json:"next_wake"`
	}
	if err := json.Unmarshal([]byte(does(t, root, "home", "list", "--json")), &rows); err != nil || len(rows) != 1 || rows[0].NextWake == nil {
		t.Errorf("it is due %+v, %v", rows, err)
	} else if next := time.UnixMilli(*rows[0].NextWake); next.Before(time.Now().Add(23*time.Hour)) || next.After(time.UnixMilli(second.Base.MadeAt).Add(7*24*time.Hour)) {
		t.Errorf("it is due at %s, of a copy at %d", next, second.Base.MadeAt)
	}
	folder := filepath.Join(root, "homes", id, "home")
	for _, name := range []string{"home.db", "home.db-wal", "home.db-shm", "blobs"} {
		if err := os.RemoveAll(filepath.Join(folder, name)); err != nil {
			t.Fatal(err)
		}
	}
	if out := does(t, root, "home", "open", id); !strings.HasPrefix(out, "opened ") || !d.reaches("home.example") {
		t.Errorf("it does not open again: %s", out)
	}
	if about, err := os.Stat(filepath.Join(folder, "home.db")); err != nil || about.Size() == 0 {
		t.Errorf("its file is %v", err)
	}
	does(t, root, "home", "close", id)
	third := claimOf(t, bucket, id)
	if third.Generation <= second.Generation || third.At.Seq <= second.At.Seq || !slices.ContainsFunc(third.Runs, func(run replica.Run) bool { return run.Generation == third.Generation }) {
		t.Errorf("its claim is %+v, after %+v", third, second)
	}
	does(t, root, "home", "remove", id, "--yes")
	if keys := bucket.Keys(); len(keys) != 0 {
		t.Errorf("it is removed, and there is %q", keys)
	}
	if said := d.ends(d.terminate); strings.Contains(said, "ERROR") {
		t.Errorf("it wrote down\n%s", said)
	}
}
