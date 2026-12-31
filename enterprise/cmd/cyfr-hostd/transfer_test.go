// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
)

// knows has the node at root trust the one at the other, as their operators do.
func knows(t *testing.T, root, other string) (id string) {
	t.Helper()
	is := regexp.MustCompile(`^CYFR_NODE_ID=([0-9a-f]{32})\nCYFR_NODE_KEY=([0-9a-f]{64})\n$`).FindStringSubmatch(does(t, other, "node", "identity"))
	if is == nil {
		t.Fatal("it does not say who it is")
	}
	does(t, root, "node", "trust", is[1], is[2])
	if said := does(t, root, "node", "list"); !strings.Contains(said, is[1]) || !strings.Contains(said, is[2]) {
		t.Errorf("it trusts\n%s", said)
	}
	return is[1]
}

// transfers has the home go to the node, and is the transfer's id.
func transfers(t *testing.T, root, home, to string, more ...string) string {
	t.Helper()
	out := does(t, root, append([]string{"home", "transfer", home, "--to", to}, more...)...)
	id, is := strings.CutPrefix(strings.TrimSpace(out), "CYFR_TRANSFER_ID=")
	if !is {
		t.Fatalf("it printed %q", out)
	}
	return id
}

// state is how far the transfer is by the node at root, and why it waits.
func state(t *testing.T, root, id string) (state, why string) {
	t.Helper()
	var all []struct{ ID, State, Why string }
	if err := json.Unmarshal([]byte(does(t, root, "transfer", "list", "--json")), &all); err != nil {
		t.Fatal(err)
	}
	for _, one := range all {
		if one.ID == id {
			return one.State, one.Why
		}
	}
	return "", ""
}

func comes(t *testing.T, root, id, want string) {
	t.Helper()
	is, why := "", ""
	for until := time.Now().Add(40 * time.Second); is != want; time.Sleep(20 * time.Millisecond) {
		if time.Now().After(until) {
			t.Fatalf("the transfer is %q on %s, and not %s, since %q", is, root, want, why)
		}
		is, why = state(t, root, id)
	}
}

// A home goes from one daemon to another by what their operators type, and each
// daemon is killed as it stands at every step: the transfer goes on once both are
// there again, and at no moment does the home answer at both.
func TestAHomeGoesToAnotherDaemonWhateverIsKilled(t *testing.T) {
	t.Parallel()
	const prefix = "/" + replicatest.Name + "/group/"
	puts := func(kind string) func(*http.Request, []byte) bool {
		return func(r *http.Request, _ []byte) bool {
			return r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, prefix+"transfers/") && strings.HasSuffix(r.URL.Path, "/"+kind)
		}
	}
	for name, one := range map[string]struct {
		holds    func(r *http.Request, body []byte) bool
		from, to string
		// answers is what the home's name is answered with by the first.
		answers int
	}{
		"preparing": {puts("import_key"), "preparing", "preparing", http.StatusOK},
		"draining":  {puts("bundle"), "draining", "preparing", http.StatusServiceUnavailable},
		"shipped": {func(r *http.Request, body []byte) bool {
			return r.Method == http.MethodPut && bytes.Contains(body, []byte(`"offered_to"`))
		}, "shipped", "preparing", http.StatusServiceUnavailable},
		"offered": {func(r *http.Request, _ []byte) bool {
			return r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, prefix+"places/")
		}, "handed_off", "preparing", http.StatusServiceUnavailable},
		"handed over": {puts("handed_off"), "handed_off", "preparing", http.StatusServiceUnavailable},
		"claimed":     {puts("claimed"), "handed_off", "claimed", http.StatusServiceUnavailable},
		"routed":      {puts("routed"), "claimed", "routed", http.StatusServiceUnavailable},
		"deleted": {func(r *http.Request, _ []byte) bool {
			return r.Method == http.MethodDelete && strings.HasPrefix(r.URL.Path, prefix+"transfers/")
		}, "routed", "done", http.StatusMisdirectedRequest},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
			args, _ := keeps(t, first, bucket)
			others, _ := keeps(t, second, bucket)
			a, b := must(t, first, args...), must(t, second, others...)
			home, _ := creates(t, first, "home.example")
			does(t, first, "home", "replicate", home)
			to := knows(t, first, second)
			from := knows(t, second, first)
			was, _ := a.ask("home.example")
			left, stays := programsKept(t, first, home), programsKept(t, second, home)
			does(t, second, "node", "rebind", home, from) // By whose word the home had it there.
			bucket.Breaks(func(r *http.Request) int {
				body, _ := io.ReadAll(r.Body)
				r.Body = io.NopCloser(bytes.NewReader(body))
				if one.holds(r, body) {
					return http.StatusServiceUnavailable
				}
				return 0
			})
			refuses(t, first, "--without-programs", "home", "transfer", home, "--to", to)
			id := transfers(t, first, "home.example", to, "--without-programs")
			both := func(when string) {
				t.Helper()
				comes(t, first, id, one.from)
				comes(t, second, id, one.to)
				// What is here goes once the other has said that it has it, to what it is asked.
				here := 0
				eventually(t, when+": it answers as it is to", func() bool { _, here = a.ask("home.example"); return here == one.answers })
				if _, there := b.ask("home.example"); here == http.StatusOK && there == http.StatusOK {
					t.Errorf("%s: it answers %d and %d", when, here, there)
				}
			}
			both("before")
			a.kill()
			b.kill()
			a, b = must(t, first, args...), must(t, second, others...)
			both("after")
			if one.from == "routed" {
				if _, said, exit := types(t, first, "transfer", "abandon", id); exit != operator.NotDone || !strings.Contains(said, "was handed to the other node") {
					t.Errorf("it is abandoned: %d, %s", exit, said)
				}
			}
			bucket.Breaks(nil)
			comes(t, first, id, "done")
			comes(t, second, id, "done")
			is, there := b.ask("home.example")
			if _, here := a.ask("home.example"); there != http.StatusOK || here != http.StatusMisdirectedRequest || is.Home != home || is.Generation <= was.Generation {
				t.Errorf("it answers %d here, and there %d as %+v", here, there, is)
			}
			for _, path := range []string{filepath.Join(first, "homes", home), left} {
				if _, err := os.Lstat(path); !os.IsNotExist(err) {
					t.Errorf("%s is there: %v", path, err)
				}
			}
			if _, err := os.Lstat(stays); err != nil {
				t.Errorf("what its programs keep where it is now: %v", err)
			}
			a.ends(a.terminate)
			b.ends(b.terminate)
		})
	}
}

// What an operator is told where a home does not go, and that it stays where it
// is once its transfer is abandoned, on both sides.
func TestATransferIsAbandonedByItsOperator(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a := must(t, first, args...)
	home, _ := creates(t, first, "home.example")
	b := must(t, second, others...)
	b.ends(b.terminate) // It has been there, and has a key.
	to := knows(t, first, second)
	refused := func(says string, args ...string) {
		t.Helper()
		if _, said, exit := types(t, first, args...); exit != operator.NotDone || !strings.Contains(said, says) {
			t.Errorf("%q ended with %d: %s", args, exit, said)
		}
	}
	refused("home replicate", "home", "transfer", home, "--to", to)
	does(t, first, "home", "replicate", home)
	id := transfers(t, first, home, to)
	refused("in a transfer", "home", "remove", home, "--yes")
	refused("on its way", "node", "untrust", to)
	refused("in a transfer", "home", "transfer", home, "--to", to)
	if is, _ := state(t, first, id); is != "preparing" {
		t.Errorf("it is %s", is)
	}
	if out := does(t, first, "transfer", "abandon", id); out != "abandoned "+id+": "+home+" home.example stays here\n" {
		t.Errorf("it printed %q", out)
	}
	if _, status := a.ask("home.example"); status != http.StatusOK {
		t.Errorf("it answers %d", status)
	}
	refused("abandoned by now", "transfer", "abandon", id)
	refused("no transfer has this id", "transfer", "abandon", strings.Repeat("0", 32))
	does(t, first, "node", "untrust", to)
	refused("does not trust it", "home", "transfer", home, "--to", to)
	// The other node comes, trusts the first, and makes nothing of what is over.
	knows(t, second, first)
	b = must(t, second, others...)
	eventually(t, "what was said is gone", func() bool {
		for _, key := range bucket.Keys() {
			if strings.HasPrefix(key, "group/transfers/") {
				return false
			}
		}
		return true
	})
	if out := does(t, second, "home", "list", "--json"); strings.TrimSpace(out) != "[]" {
		t.Errorf("there is %s", out)
	}
	b.ends(b.terminate)
	if said := a.ends(a.terminate); !strings.Contains(said, `"do":"transfer abandon","homes":["`+home+`"],"exit":0,"transfer":"`+id+`"`) || !strings.Contains(said, `"do":"node untrust","homes":null,"exit":0,"node":"`+to+`"`) {
		t.Errorf("it wrote down\n%s", said)
	}
	// With nobody serving, what is known is told, and nothing goes.
	if is, _ := state(t, first, id); is != "abandoned" {
		t.Errorf("it is %s", is)
	}
	knows(t, first, second)
	refused("start cyfr-hostd first", "home", "transfer", home, "--to", to)
	refused("start cyfr-hostd first", "transfer", "abandon", id)
	// Nor where it is started with no bucket.
	a = must(t, first)
	refused("--replica-bucket", "home", "transfer", home, "--to", to)
	a.ends(a.terminate)
}

// The backup was made while the home was on its way to another node. It is held as any other
// once that is put back, and no node goes on with the transfer before it is declared. Given
// up then, the home stays, and opens by its restore, which is run, and by nothing else.
func TestAHomeThatWasOnItsWayIsHeldWhereItWasPutBack(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := must(t, first, args...), must(t, second, others...)
	home, _ := creates(t, first, "home.example")
	does(t, first, "home", "replicate", home)
	to := knows(t, first, second)
	knows(t, second, first)
	was, _ := a.ask("home.example")
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/bundle") {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	id := transfers(t, first, home, to)
	comes(t, first, id, "draining")
	a.ends(a.terminate)
	b.ends(b.terminate)
	database := filepath.Join(first, "hostd.db")
	backup, err := os.ReadFile(database)
	if err != nil {
		t.Fatal(err)
	}
	if is, _ := state(t, first, id); is != "draining" {
		t.Errorf("it is %s", is)
	}
	if err := os.WriteFile(database, backup, 0o600); err != nil {
		t.Fatal(err)
	}
	a = must(t, first, args...)
	refuses(t, first, "a restore was under way", "home", "transfer", home, "--to", to)
	if _, status := a.ask("home.example"); status != http.StatusServiceUnavailable {
		t.Errorf("it answers %d", status)
	}
	out, said, exit := types(t, first, "node", "unbar")
	if exit != operator.Done || !strings.Contains(out, home) || !strings.HasSuffix(out, "CYFR_RESTORE_DECLARED=1\n") || !strings.Contains(said, "before it is started again") || !strings.Contains(said, "trusted again, as when the backup was made: "+to) {
		t.Errorf("it ended with %d, printed %q, and said %s", exit, out, said)
	}
	a.ends(a.terminate)
	a = must(t, first, args...)
	comes(t, first, id, "abandoned") // It is this node's by its claim, whatever the backup had.
	if is, status := a.ask("home.example"); status != http.StatusOK || is.Authority <= was.Authority {
		t.Errorf("it answers %d as %+v, and was %+v", status, is, was)
	}
	a.ends(a.terminate)
}

// A home left this node and came back since the backup, and has other users here by that. All of the
// machine is put back by README's steps: the home is as it was then, its restore is declared, and it
// opens. Each home has users of its own only where the programs are the real ones.
func TestAHomeOfTheRealProgramsThatCameBackSinceIsRestored(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	group := apart(t, first)
	a := realIn(t, group, first, args...)
	b := realIn(t, apart(t, second), second, append(others, "--first-user", "52000", "--last-user", "52999")...)
	home := makes(t, first, "home.example")
	if !a.reaches("home.example") {
		t.Fatalf("it does not open; the daemon wrote down\n%s", a.ends(a.terminate))
	}
	does(t, first, "home", "replicate", home)
	to, from := knows(t, first, second), knows(t, second, first)
	does(t, first, "home", "close", home)
	a.ends(a.terminate)
	puts := copied(t, first)
	was := rows(t, first)
	a = realIn(t, group, first, args...)
	id := transfers(t, first, home, to)
	comes(t, first, id, "done")
	id = transfers(t, second, home, from)
	comes(t, second, id, "done")
	comes(t, first, id, "done")
	if !a.reaches("home.example") {
		t.Fatal("it did not come back")
	}
	a.ends(a.terminate)
	if now := rows(t, first); now["home.example"].UIDCyfrd == was["home.example"].UIDCyfrd {
		t.Errorf("it has the users that it had: %+v, and %+v", now, was)
	}
	puts()
	a = realIn(t, group, first, args...)
	does(t, first, "node", "unbar")
	a.ends(a.terminate)
	a = realIn(t, group, first, args...)
	does(t, first, "home", "open", home)
	if !a.reaches("home.example") {
		t.Errorf("it does not open; the daemon wrote down\n%s", a.ends(a.terminate))
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}

// apart is a cgroup that only the daemon at root is in with its homes, as each of
// two nodes has one that are two machines: a home has one id on both. It is none
// where the groups are not this test's.
func apart(t *testing.T, root string) string {
	t.Helper()
	groups := hosttest.Groups(t)
	if groups == nil || groups.Base != "/" {
		return ""
	}
	own := "/" + filepath.Base(root)
	for _, name := range []string{own, own + "/daemon"} {
		if err := os.Mkdir("/sys/fs/cgroup"+name, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return own + "/daemon"
}

// The same with the real programs: a home that was set up somewhere is had
// somewhere else, with its files, its people and its keys, from the bucket and by
// its own teller alone, and the node it left has nothing of it any more.
func TestAHomeOfTheRealProgramsGoesToAnotherNode(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a := realIn(t, apart(t, first), first, args...)
	b := realIn(t, apart(t, second), second, append(others, "--first-user", "52000", "--last-user", "52999")...)
	home := makes(t, first, "home.example")
	if !a.reaches("home.example") {
		t.Fatalf("it does not open; the daemon wrote down\n%s", a.ends(a.terminate))
	}
	does(t, first, "home", "replicate", home)
	to := knows(t, first, second)
	knows(t, second, first)
	keyring := filepath.Join("homes", home, "teller", "keyring.json")
	keys, err := os.ReadFile(filepath.Join(first, keyring))
	if err != nil {
		t.Fatal(err)
	}
	before := claimOf(t, bucket, home)
	id := transfers(t, first, home, to)
	comes(t, first, id, "done")
	comes(t, second, id, "done")
	if !b.reaches("home.example") {
		t.Errorf("it does not open there; the daemon wrote down\n%s", b.ends(b.terminate))
	}
	after := claimOf(t, bucket, home)
	if after.Owner != to || after.OfferedTo != "" || after.Generation <= before.Generation || after.At.Seq < before.At.Seq || after.Base == nil {
		t.Errorf("its claim is %+v, after %+v", after, before)
	}
	if came, err := os.ReadFile(filepath.Join(second, keyring)); err != nil || !bytes.Equal(came, keys) {
		t.Errorf("its keyring is another: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(first, "homes", home)); !os.IsNotExist(err) {
		t.Errorf("its folder is there: %v", err)
	}
	// It is a home as any: it closes, is given a link, and opens again there.
	does(t, second, "home", "close", home)
	if out := does(t, second, "home", "setup-link", home); !setupLink.MatchString(out) {
		t.Error("it is given no link there")
	}
	if !b.reaches("home.example") {
		t.Error("it does not open there again")
	}
	// And goes back, by a transfer of its own.
	back := knows(t, second, first)
	id = transfers(t, second, home, back)
	comes(t, second, id, "done")
	comes(t, first, id, "done")
	if !a.reaches("home.example") {
		t.Error("it does not open where it came back to")
	}
	for _, one := range []*daemon{a, b} {
		said := one.ends(one.terminate)
		if strings.Contains(said, "ERROR") || strings.Contains(said, "ciphertext") || strings.Contains(said, "a transfer waits") {
			t.Errorf("it wrote down\n%s", said)
		}
	}
	for _, key := range bucket.Keys() {
		if strings.HasPrefix(key, "group/transfers/") {
			t.Errorf("there is %s still", key)
		}
	}
}

// A machine is put back to when the import of what opens a home was cut off there: the keyring is in its place,
// and `import.json` is there yet. The home came since, and that keyring is the last. The import is done again
// by the real teller, of the real bundle, and the home opens by what the bucket has of it: the real cyfrd
// declares no restore of a home of which it has no file. That holds as well where the files of a home are lost
// that its operator had barred. The import may have been cut off before the keyring was there, too.
func TestAHomeOfTheRealProgramsOpensByAnImportThatWasCutOff(t *testing.T) {
	t.Parallel()
	for name, there := range map[string][]string{"once its keyring was there": {"floor", "keyring.json"}, "before its keyring was": {"floor"}} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			opensByWhatWasCutOff(t, there)
		})
	}
}

// opensByWhatWasCutOff is that of an import that had put these in their place.
func opensByWhatWasCutOff(t *testing.T, there []string) {
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	others = append(others, "--first-user", "52000", "--last-user", "52999")
	group := apart(t, second)
	a := realIn(t, apart(t, first), first, args...)
	b := realIn(t, group, second, others...)
	home := makes(t, first, "home.example")
	if !a.reaches("home.example") {
		t.Fatalf("it does not open; the daemon wrote down\n%s", a.ends(a.terminate))
	}
	does(t, first, "home", "replicate", home)
	to := knows(t, first, second)
	knows(t, second, first)
	folder := filepath.Join(second, "homes", home)
	teller := filepath.Join(folder, "teller")
	pending := filepath.Join(teller, "import.json")
	sent := make(chan []byte, 1)
	bucket.Sees(func(key string, text []byte) {
		if strings.HasSuffix(key, "/bundle") {
			select {
			case sent <- bytes.Clone(text):
			default:
			}
		}
	})
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/bundle") {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	id := transfers(t, first, home, to)
	comes(t, first, id, "draining")
	eventually(t, "its teller waits there", func() bool { _, err := os.Lstat(pending); return err == nil })
	// What an import puts in its place is what the home leaves the first node with.
	left := map[string][]byte{}
	for _, name := range []string{"floor", "keyring.json"} {
		text, err := os.ReadFile(filepath.Join(first, "homes", home, "teller", name))
		if err != nil {
			t.Fatal(err)
		}
		left[name] = text
	}
	b.ends(b.terminate)
	puts := copied(t, second)
	b = realIn(t, group, second, others...)
	bucket.Breaks(nil)
	comes(t, first, id, "done")
	comes(t, second, id, "done")
	b.ends(b.terminate)
	var letter struct {
		Message struct {
			Body []byte `json:"body"`
		} `json:"message"`
	}
	var body struct {
		Bundle []byte `json:"bundle"`
	}
	if err := json.Unmarshal(<-sent, &letter); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(letter.Message.Body, &body); err != nil || len(body.Bundle) == 0 {
		t.Fatalf("what was sent is not to be read: %v", err)
	}
	puts()
	about, err := os.Stat(pending)
	if err != nil {
		t.Fatal(err)
	}
	by := about.Sys().(*syscall.Stat_t)
	for _, name := range there {
		path := filepath.Join(teller, name)
		if err := errors.Join(os.WriteFile(path, left[name], map[string]os.FileMode{"floor": 0o600, "keyring.json": 0o400}[name]), os.Lchown(path, int(by.Uid), int(by.Gid))); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(folder, "import.bundle"), body.Bundle, 0o600); err != nil {
		t.Fatal(err)
	}
	b = realIn(t, group, second, others...)
	types(t, second, "node", "unbar") // No home is held, and the trust in the other node is.
	b.ends(b.terminate)
	b = realIn(t, group, second, others...)
	comes(t, second, id, "done")
	if !b.reaches("home.example") {
		_, why := state(t, second, id)
		t.Errorf("it does not open, since %q; the daemon wrote down\n%s", why, b.ends(b.terminate))
	}
	for _, path := range []string{pending, filepath.Join(folder, "import.bundle")} {
		if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s is there still: %v", path, err)
		}
	}
	if keyring, err := os.ReadFile(filepath.Join(teller, "keyring.json")); err != nil || !bytes.Equal(keyring, left["keyring.json"]) {
		t.Errorf("its keyring is another: %v", err)
	}

	does(t, second, "node", "bar", home)
	files, err := filepath.Glob(filepath.Join(folder, "home", "*"))
	if err != nil || len(files) == 0 {
		t.Fatalf("it has %q, %v", files, err)
	}
	for _, path := range files {
		if err := os.RemoveAll(path); err != nil {
			t.Fatal(err)
		}
	}
	if out, said, exit := types(t, second, "node", "unbar", home); exit != operator.Done || out != "CYFR_RESTORE_DECLARED=0\n" || !strings.Contains(said, "by what the object storage has of it") {
		t.Errorf("it ended with %d, and printed %q and %q", exit, out, said)
	}
	if !b.reaches("home.example") {
		t.Errorf("it does not open without its files; the daemon wrote down\n%s", b.ends(b.terminate))
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}
