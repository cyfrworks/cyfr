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
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
)

// stood is the one standby that a node lists, as a program reads it.
type stood struct {
	State, Keys, Why, Primary, Standby string
	Unchanged                          *int64 `json:"unchanged_ms"`
}

// standsBy is the last standby of the node at root, or none.
func standsBy(t *testing.T, root string) (last stood) {
	t.Helper()
	var all []stood
	if err := json.Unmarshal([]byte(does(t, root, "standby", "list", "--json")), &all); err != nil {
		t.Fatal(err)
	}
	if len(all) > 0 {
		last = all[len(all)-1]
	}
	return last
}

// current waits until the node at second has what the teller at first keeps.
func current(t *testing.T, first, second string) {
	t.Helper()
	for until := time.Now().Add(40 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		has, stands := standsBy(t, first), standsBy(t, second)
		if has.State == "named" && has.Keys == "current" && stands.State == "standing" && stands.Keys == "current" {
			return
		}
		if time.Now().After(until) {
			t.Fatalf("it has %+v, and %+v", has, stands)
		}
	}
}

// takesOver has the node at root take the home over, as soon as that may be, and is how
// long that was after the home's own node was gone: it is refused until then, and
// is told each time how long it is yet.
func takesOver(t *testing.T, root, home string, gone time.Time) time.Duration {
	t.Helper()
	refused := 0
	for {
		out, said, exit := types(t, root, "standby", "takeover", home)
		if exit == operator.Done {
			if out != "took over "+home+" home.example\n" || !strings.Contains(said, "has to lead here") || refused == 0 {
				t.Errorf("it printed %q and %q, after it was refused %d times", out, said, refused)
			}
			return time.Since(gone)
		}
		refused++
		if !strings.Contains(said, "may be at work on the home still") || time.Since(gone) > 50*time.Second {
			t.Fatalf("it is not taken over after %s: %s", time.Since(gone), said)
		}
		time.Sleep(500 * time.Millisecond)
	}
}

// Two daemons, by what their operators type: the first is killed as it stands, and
// the other has the home 20 seconds later and no sooner, by its own time. Each was
// killed before at every step, and it came to the same.
func TestAHomeIsTakenOverFromADaemonThatIsKilled(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := must(t, first, args...), must(t, second, others...)
	home, _ := creates(t, first, "home.example")
	refused := func(root, says string, args ...string) {
		t.Helper()
		if _, said, exit := types(t, root, args...); exit != operator.NotDone || !strings.Contains(said, says) {
			t.Errorf("%q ended with %d: %s", args, exit, said)
		}
	}
	to := knows(t, first, second)
	refused(first, "home replicate", "standby", "set", home, "--to", to)
	does(t, first, "home", "replicate", home)
	from := knows(t, second, first)
	left, stays := programsKept(t, first, home), programsKept(t, second, home)
	does(t, second, "node", "rebind", home, from) // By whose word the home had it there.
	// It stops at each thing that is said, and each daemon is killed there.
	for _, kind := range []string{"appoint", "import_key", "current", "bundle"} {
		bucket.Breaks(func(r *http.Request) int {
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			if r.Method == http.MethodPut && strings.Contains(r.URL.Path, "/group/standby/") && strings.HasSuffix(r.URL.Path, "/"+kind) {
				return http.StatusServiceUnavailable
			}
			return 0
		})
		if kind == "appoint" {
			if out := does(t, first, "standby", "set", "home.example", "--to", to); out != "set: "+to+" stands by for "+home+" home.example\n" {
				t.Errorf("it printed %q", out)
			}
		}
		a.kill()
		b.kill()
		a, b = must(t, first, args...), must(t, second, others...)
	}
	bucket.Breaks(nil)
	was, _ := a.ask("home.example")
	current(t, first, second)
	if is := standsBy(t, second); is.Primary != from || is.Standby != to || is.Unchanged == nil {
		t.Errorf("it is listed as %+v", is)
	}
	refused(first, "standby clear", "home", "remove", home, "--yes")
	refused(first, "stands by for a home", "node", "untrust", to)
	refused(first, "a node stands by for the home", "home", "transfer", home, "--to", to, "--without-programs")
	refused(first, "is this node's", "standby", "takeover", home)
	refused(second, "stands by for", "home", "open", home)
	if _, status := b.ask("home.example"); status != http.StatusServiceUnavailable {
		t.Errorf("it answers %d where it is on standby", status)
	}
	// What was current may have been so before the last opening, of which the teller's
	// own floor says whether it has come.
	eventually(t, "it hears of the last opening", func() bool {
		floor, _ := os.ReadFile(filepath.Join(second, "homes", home, "teller", "floor"))
		return string(floor) == strconv.FormatInt(was.Generation, 10)
	})
	current(t, first, second)

	a.kill()
	took := takesOver(t, second, home, time.Now())
	if took < 14*time.Second || took > 40*time.Second {
		t.Errorf("it is taken over %s after", took)
	}
	is, status := b.ask("home.example")
	if status != http.StatusOK || is.Home != home || is.Generation <= was.Generation {
		t.Errorf("it answers %d as %+v", status, is)
	}
	a = must(t, first, args...)
	refused(first, "76", "home", "open", home)
	if _, status := a.ask("home.example"); status != http.StatusServiceUnavailable {
		t.Errorf("it answers %d where it was", status)
	}
	eventually(t, "it is known", func() bool { return standsBy(t, first).State == "taken" && standsBy(t, second).State == "taken" })
	does(t, first, "home", "remove", home, "--yes")
	if _, err := os.Lstat(left); !os.IsNotExist(err) {
		t.Errorf("what its programs kept where it was: %v", err)
	}
	if _, err := os.Lstat(stays); err != nil {
		t.Errorf("what its programs keep where it is now: %v", err)
	}
	if claim := claimOf(t, bucket, home); claim == nil || claim.Owner != to || claim.Standby != "" {
		t.Errorf("its claim is %+v", claim)
	}
	for _, key := range bucket.Keys() {
		if strings.HasPrefix(key, "group/standby/") {
			t.Errorf("there is %s still", key)
		}
	}
	a.ends(a.terminate)
	if said := b.ends(b.terminate); !strings.Contains(said, `"do":"standby takeover","homes":["`+home+`"],"exit":0`) {
		t.Errorf("it wrote down\n%s", said)
	}
	// With nobody serving, what is known is told, and nothing is done.
	if is := standsBy(t, second); is.State != "taken" {
		t.Errorf("it is %+v", is)
	}
	refused(second, "start cyfr-hostd first", "standby", "clear", home)
}

// What a node made for a home that it stands by for no more is gone but for a certificate, which
// cannot be deleted. The command goes on with that as it is typed again, by the home's name; and
// it goes on by itself, also once cyfr-hostd is started again. The other node is trusted for as long.
func TestAStandbyThatCannotBeClearedWholeIsClearedLater(t *testing.T) {
	t.Parallel()
	for _, how := range []string{"by itself", "started again"} {
		t.Run(how, func(t *testing.T) {
			t.Parallel()
			again := how == "started again"
			bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
			args, _ := keeps(t, first, bucket)
			others, _ := keeps(t, second, bucket)
			a, b := must(t, first, args...), must(t, second, others...)
			home, _ := creates(t, first, "home.example")
			to := knows(t, first, second)
			from := knows(t, second, first)
			does(t, first, "home", "replicate", home)
			does(t, first, "standby", "set", home, "--to", to)
			a.ask("home.example")
			current(t, first, second)
			stays := filepath.Join(second, "certs", "home.example")
			if err := os.MkdirAll(filepath.Join(stays, "x"), 0o700); err != nil {
				t.Fatal(err)
			}
			for range 2 {
				refuses(t, second, "goes by itself", "standby", "clear", "home.example")
				if is := standsBy(t, second); is.State != "leaving" {
					t.Errorf("it is listed as %+v", is)
				}
				if _, err := os.Lstat(filepath.Join(second, "homes", home)); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("the home is there: %v", err)
				}
			}
			refuses(t, second, "stands by for a home", "node", "untrust", from)
			if again {
				b.ends(b.terminate)
			}
			if err := os.RemoveAll(stays); err != nil {
				t.Fatal(err)
			}
			if again {
				// It takes such a certificate away by itself as it starts.
				b = must(t, second, others...)
			}
			eventually(t, "it is over", func() bool { return standsBy(t, second).State == "cleared" && standsBy(t, first).State == "cleared" })
			does(t, second, "node", "untrust", from)
			a.ends(a.terminate)
			b.ends(b.terminate)
		})
	}
}

// While a restore is under way no other node is heard, and none says that it has the home. So all that
// the node has of it stays by a clear, which ends the standby all the same, and the operator is told.
func TestAClearDuringARestoreTakesNothingAway(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := must(t, first, args...), must(t, second, others...)
	home, _ := creates(t, first, "home.example")
	to := knows(t, first, second)
	from := knows(t, second, first)
	does(t, first, "home", "replicate", home)
	does(t, first, "standby", "set", home, "--to", to)
	a.ask("home.example")
	current(t, first, second)
	b.ends(b.terminate)
	puts := copied(t, second)
	rows(t, second) // It is opened since.
	puts()
	b = must(t, second, others...)
	keyring := filepath.Join(second, "homes", home, "teller", "keyring.json")
	has, err := os.ReadFile(keyring)
	if err != nil {
		t.Fatal(err)
	}
	out, said, exit := types(t, second, "standby", "clear", "home.example")
	if exit != operator.Done || !strings.HasPrefix(out, "cleared, with a copy left: ") || !strings.Contains(said, "nothing of it is deleted") || !strings.Contains(said, "deletes its copy by this") {
		t.Errorf("it ended with %d, printed %q, and said %s", exit, out, said)
	}
	if is, state := standsBy(t, second).State, stateOf(t, second, home); is != "cleared" || state != "barred" {
		t.Errorf("the standby is %s, and the home %s", is, state)
	}
	if now, err := os.ReadFile(keyring); err != nil || !bytes.Equal(now, has) {
		t.Errorf("its keys are others: %v", err)
	}
	// It holds up nothing, and goes by its operator's word that it is removed.
	does(t, second, "node", "untrust", from)
	does(t, second, "home", "remove", home, "--yes")
	if claim := claimOf(t, bucket, home); claim == nil || claim.Retired {
		t.Errorf("its claim is %+v", claim)
	}
	eventually(t, "the home's own node hears of it", func() bool { return standsBy(t, first).State == "cleared" })
	if _, status := a.ask("home.example"); status != http.StatusOK {
		t.Errorf("it answers %d", status)
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}

// A node stands by for a home no more, and the home's own node sends it to that very one, which
// is not done with that yet: a certificate cannot be deleted there. The home comes
// once it is, and nothing that is done for the standby takes it away.
func TestAHomeComesToTheNodeThatStoodByOnceThatIsOver(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := must(t, first, args...), must(t, second, others...)
	home, _ := creates(t, first, "home.example")
	to := knows(t, first, second)
	knows(t, second, first)
	does(t, first, "home", "replicate", home)
	does(t, first, "standby", "set", home, "--to", to)
	a.ask("home.example")
	current(t, first, second)
	stays := filepath.Join(second, "certs", "other.example")
	if err := os.MkdirAll(filepath.Join(stays, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	refuses(t, second, "goes by itself", "standby", "clear", "home.example")
	eventually(t, "the home's own node hears of it", func() bool { return standsBy(t, first).State == "cleared" })
	id := transfers(t, first, home, to)
	for until := time.Now().Add(5 * time.Second); time.Now().Before(until); time.Sleep(50 * time.Millisecond) {
		if is := stateOf(t, second, home); is != "" {
			t.Fatalf("it is %s there, and the standby is %s", is, standsBy(t, second).State)
		}
	}
	if is, why := state(t, first, id); is != "preparing" {
		t.Errorf("it is %s: %s", is, why)
	}
	if err := os.RemoveAll(stays); err != nil {
		t.Fatal(err)
	}
	comes(t, first, id, "done")
	if is := standsBy(t, second).State; is != "cleared" {
		t.Errorf("the standby is %s", is)
	}
	if is, status := b.ask("home.example"); status != http.StatusOK || is.Home != home {
		t.Errorf("it answers %d as %+v", status, is)
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}

// The other way round: a transfer is given up, and the node that the home was to go to is not
// done with that yet, for the same reason. The home's own node has that one stand by meanwhile,
// which it does once it is, and nothing that is done for the transfer takes that away.
func TestANodeStandsByOnceATransferToItIsOver(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := must(t, first, args...), must(t, second, others...)
	home, _ := creates(t, first, "home.example")
	to := knows(t, first, second)
	knows(t, second, first)
	does(t, first, "home", "replicate", home)
	a.ask("home.example")
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/bundle") {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	id := transfers(t, first, home, to)
	eventually(t, "it is on its way there", func() bool { return stateOf(t, second, home) == "moving" })
	stays := filepath.Join(second, "certs", "other.example")
	if err := os.MkdirAll(filepath.Join(stays, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	does(t, first, "transfer", "abandon", id)
	bucket.Breaks(nil)
	eventually(t, "the home is gone there", func() bool { return stateOf(t, second, home) == "" })
	does(t, first, "standby", "set", home, "--to", to)
	for until := time.Now().Add(5 * time.Second); time.Now().Before(until); time.Sleep(50 * time.Millisecond) {
		if is := stateOf(t, second, home); is != "" {
			is, why := state(t, second, id)
			t.Fatalf("it stands by, and the transfer is %s there: %s", is, why)
		}
	}
	if err := os.RemoveAll(stays); err != nil {
		t.Fatal(err)
	}
	a.ask("home.example")
	current(t, first, second)
	if is, _ := state(t, second, id); is != "abandoned" {
		t.Errorf("the transfer is %s", is)
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}

// hasBack has the home be had back at root, from which it was taken over, by what its operator types:
// the node that did has nothing that opens it any more, and says so.
func hasBack(t *testing.T, root, home string) {
	t.Helper()
	eventually(t, "it hears that the home was taken over", func() bool { return standsBy(t, root).State == "taken" })
	types(t, root, "node", "unbar", home)
	id := ""
	eventually(t, "it can be had back", func() bool {
		var all []struct{ ID, State, Why string }
		if err := json.Unmarshal([]byte(does(t, root, "transfer", "list", "--json")), &all); err != nil {
			t.Fatal(err)
		}
		for _, one := range all {
			if one.State != "done" && one.State != "abandoned" && strings.Contains(one.Why, "transfer abandon") {
				id = one.ID
			}
		}
		return id != ""
	})
	for until := time.Now().Add(40 * time.Second); ; time.Sleep(time.Second) {
		_, said, exit := types(t, root, "transfer", "abandon", id)
		if exit == operator.Done {
			break
		}
		if time.Now().After(until) {
			t.Fatal(said)
		}
	}
}

// A standby that was cleared stuck halfway as a backup was made: a folder of the home's could not be
// deleted. That was mended, the node stood by again and took the home over, and is put back. Its
// operator types what its lists name, and nothing that object storage has of the home goes by that:
// the home's first node has it back.
func TestAHomeStaysWhereItsNodeIsPutBackToAClearThatWasStuck(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root deletes any folder")
	}
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := must(t, first, args...), must(t, second, others...)
	home, _ := creates(t, first, "home.example")
	to := knows(t, first, second)
	knows(t, second, first)
	does(t, first, "home", "replicate", home)
	does(t, first, "standby", "set", home, "--to", to)
	a.ask("home.example")
	current(t, first, second)
	stays := filepath.Join(second, "homes", home, "home", "stays")
	if err := errors.Join(os.MkdirAll(filepath.Join(stays, "x"), 0o700), os.Chmod(stays, 0o500)); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(stays, 0o700) })
	refuses(t, second, "goes by itself", "standby", "clear", home)
	if is := stateOf(t, second, home); is != "removed" {
		t.Errorf("it is %s", is)
	}
	b.ends(b.terminate)
	puts := copied(t, second)
	if err := os.Chmod(stays, 0o700); err != nil {
		t.Fatal(err)
	}
	b = must(t, second, others...)
	eventually(t, "it is over", func() bool { return standsBy(t, second).State == "cleared" && standsBy(t, first).State == "cleared" })
	does(t, first, "standby", "set", home, "--to", to)
	a.ask("home.example")
	current(t, first, second)
	a.ends(a.terminate)
	takesOver(t, second, home, time.Now())
	b.ends(b.terminate)
	puts()
	b = must(t, second, others...)
	types(t, second, "node", "unbar") // No home is held, and the trust in the other node is.
	b.ends(b.terminate)
	b = must(t, second, others...)
	eventually(t, "it is listed", func() bool { return strings.Contains(standsBy(t, second).Why, "standby clear "+home) })
	if why := standsBy(t, second).Why; strings.Contains(why, "takeover") {
		t.Errorf("it is listed as %q", why)
	}
	does(t, second, "standby", "clear", home)
	if is := stateOf(t, second, home); is != "" {
		t.Errorf("it is listed as %s", is)
	}
	refuses(t, second, "no home has this id", "home", "remove", home, "--yes")
	if claim := claimOf(t, bucket, home); claim == nil || claim.Retired || claim.Owner != to {
		t.Fatalf("its claim is %+v", claim)
	}
	a = must(t, first, args...)
	hasBack(t, first, home)
	if is, status := a.ask("home.example"); status != http.StatusOK || is.Home != home {
		t.Errorf("it answers %d as %+v; the home is %s", status, is, stateOf(t, first, home))
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}

// The node that stands by is put back to before what the home's teller keeps had come to it, after it
// took the home over. No command has it open the home there, by keys that a teller made for itself.
// The home's first node has it back, with the keys it had.
func TestAHomeIsNotOpenedByANodeWithoutItsKeys(t *testing.T) {
	t.Parallel()
	withoutItsKeys(t, func(root string, _ bool, more ...string) *daemon { return must(t, root, more...) }, func(root string) string {
		id, _ := creates(t, root, "home.example")
		return id
	})
}

// The same with the real programs. The real teller does make keys where it finds nothing.
func TestAHomeOfTheRealProgramsIsNotOpenedWithoutItsKeys(t *testing.T) {
	t.Parallel()
	groups := map[string]string{}
	withoutItsKeys(t, func(root string, other bool, more ...string) *daemon {
		if _, is := groups[root]; !is {
			groups[root] = apart(t, root)
		}
		if other {
			more = append(more, "--first-user", "52000", "--last-user", "52999")
		}
		return realIn(t, groups[root], root, more...)
	}, func(root string) string { return makes(t, root, "home.example") })
}

func withoutItsKeys(t *testing.T, starts func(root string, other bool, more ...string) *daemon, makes func(root string) string) {
	t.Helper()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := starts(first, false, args...), starts(second, true, others...)
	home := makes(first)
	a.reaches("home.example")
	keyring := func(root string) string {
		text, err := os.ReadFile(filepath.Join(root, "homes", home, "teller", "keyring.json"))
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			t.Fatal(err)
		}
		return string(text)
	}
	was := keyring(first)
	to := knows(t, first, second)
	knows(t, second, first)
	does(t, first, "home", "replicate", home)
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/bundle") {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	does(t, first, "standby", "set", home, "--to", to)
	a.reaches("home.example")
	eventually(t, "it stands by, and has nothing yet", func() bool {
		_, err := os.Lstat(filepath.Join(second, "homes", home, "incoming", "import.json"))
		is := standsBy(t, second)
		return err == nil && is.State == "standing" && is.Keys != "current"
	})
	b.ends(b.terminate)
	puts := copied(t, second)
	b = starts(second, true, others...)
	bucket.Breaks(nil)
	current(t, first, second)
	a.ends(a.terminate)
	takesOver(t, second, home, time.Now())
	b.ends(b.terminate)
	puts()
	b = starts(second, true, others...)
	types(t, second, "node", "unbar") // No home is held, and the trust in the other node is.
	b.ends(b.terminate)
	b = starts(second, true, others...)
	eventually(t, "it is listed", func() bool { return strings.Contains(standsBy(t, second).Why, "what opens the home") })
	refuses(t, second, "what opens the home", "standby", "takeover", home)
	if keyring(second) != "" {
		t.Error("its teller has made keys of its own")
	}
	does(t, second, "standby", "clear", home)
	if is := stateOf(t, second, home); is != "" {
		t.Errorf("it is listed as %s", is)
	}
	a = starts(first, false, args...)
	hasBack(t, first, home)
	if !a.reaches("home.example") {
		t.Errorf("it does not open; the home is %s", stateOf(t, first, home))
	}
	if is := keyring(first); is == "" || is != was {
		t.Errorf("its teller has other keys than it had")
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}

// frozen stops the process and all that it started, and is what has them go on: a
// machine that is cut off, and comes back as it was.
func frozen(t *testing.T, pids ...int) (thaw func()) {
	t.Helper()
	all := func(signal syscall.Signal) {
		for _, pid := range pids {
			if err := syscall.Kill(pid, signal); err != nil && !errors.Is(err, syscall.ESRCH) {
				t.Error(err)
			}
		}
	}
	all(syscall.SIGSTOP)
	t.Cleanup(func() { all(syscall.SIGCONT) })
	return func() { all(syscall.SIGCONT) }
}

// The same with the real programs. What the real teller says of itself as it serves
// is what is sent, the real cyfrd takes the home over in the place of the claim that
// stood, with its files and its keys, and the one that comes back as if nothing had
// been is told so by its next write, and ends.
func TestAHomeOfTheRealProgramsIsTakenOver(t *testing.T) {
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
	does(t, first, "standby", "set", home, "--to", to)
	if claim := claimOf(t, bucket, home); claim.Standby != to || claim.Open {
		t.Errorf("its claim is %+v", claim)
	}
	current(t, first, second)
	folder := func(root string) string { return filepath.Join(root, "homes", home, "teller") }
	same := func(what string) {
		t.Helper()
		current(t, first, second)
		for _, name := range []string{"keyring.json", "floor", "policy.json"} {
			had, _ := os.ReadFile(filepath.Join(folder(first), name))
			has, _ := os.ReadFile(filepath.Join(folder(second), name))
			if !bytes.Equal(had, has) || name != "policy.json" && len(has) == 0 {
				t.Errorf("%s: its %s is another", what, name)
			}
		}
	}
	same("closed")
	// It opens, by which its floor rises, and its claim names the other still.
	if !a.reaches("home.example") {
		t.Fatal("it does not open")
	}
	last := claimOf(t, bucket, home)
	if last.Standby != to || !last.Open {
		t.Errorf("open, its claim is %+v", last)
	}
	floor := func() string { text, _ := os.ReadFile(filepath.Join(folder(second), "floor")); return string(text) }
	before := floor()
	eventually(t, "its floor comes as it opens", func() bool {
		had, _ := os.ReadFile(filepath.Join(folder(first), "floor"))
		return floor() == string(had)
	})
	same("open")
	if floor() == "" {
		t.Errorf("its floor is %q, and was %q", floor(), before)
	}
	// Its operator changes what the teller may reach, while that serves.
	teller, err := os.Stat(folder(first))
	if err != nil {
		t.Fatal(err)
	}
	policy := filepath.Join(folder(first), "policy.json")
	if err := errors.Join(os.WriteFile(policy+".new", []byte(`{"private_hosts":["printer.example"]}`), 0o600),
		os.Chown(policy+".new", int(teller.Sys().(*syscall.Stat_t).Uid), -1), os.Rename(policy+".new", policy)); err != nil {
		t.Fatal(err)
	}
	eventually(t, "the policy comes", func() bool {
		has, _ := os.ReadFile(filepath.Join(folder(second), "policy.json"))
		return bytes.Contains(has, []byte("printer.example"))
	})
	same("with a policy")

	// The first is cut off as it stands, its home open.
	cyfrd := hosttest.Running(home, "cyfrd")
	if cyfrd == 0 {
		t.Fatal("no process of it runs")
	}
	thaw := frozen(t, cyfrd, a.cmd.Process.Pid)
	stopped := time.Now()
	took := takesOver(t, second, home, stopped)
	t.Logf("it is open %s after its node was cut off", took.Round(time.Millisecond))
	if took < 15*time.Second {
		t.Error("the first may have had it still")
	}
	if !b.reaches("home.example") {
		t.Errorf("it does not open there; the daemon wrote down\n%s", b.ends(b.terminate))
	}
	taken := claimOf(t, bucket, home)
	if taken.Owner != to || taken.Standby != "" || taken.Generation <= last.Generation || taken.Base == nil || taken.At.Seq < last.At.Seq {
		t.Errorf("its claim is %+v, after %+v", taken, last)
	}
	// It comes back as if nothing had been, and has the home no more.
	thaw()
	gone(t, cyfrd)
	// Its own time was over, by which it ended. As it opens next it is told whose it is.
	eventually(t, "it is told", func() bool {
		_, said, exit := types(t, first, "home", "open", home)
		if exit != operator.NotDone {
			t.Fatalf("it opens where it was: %d, %s", exit, said)
		}
		return strings.Contains(said, "76")
	})
	if state, reported := listed(t, first, "home.example"); state != "closed" || !reported {
		t.Errorf("it is %s, and reported: %v", state, reported)
	}
	eventually(t, "it is known", func() bool { return standsBy(t, first).State == "taken" })
	if claim := claimOf(t, bucket, home); claim.Owner != to || claim.Generation < taken.Generation {
		t.Errorf("its claim is %+v", claim)
	}
	// What it did not give back is waited out.
	removed := false
	for until := time.Now().Add(30 * time.Second); !removed && time.Now().Before(until); time.Sleep(500 * time.Millisecond) {
		_, said, exit := types(t, first, "home", "remove", home, "--yes")
		if removed = exit == operator.Done; !removed && !strings.Contains(said, "its lease may stand") {
			t.Fatalf("it is not removed: %s", said)
		}
	}
	if claim := claimOf(t, bucket, home); !removed || claim == nil || claim.Owner != to {
		t.Errorf("it is removed there: %v, and its claim is %+v", removed, claim)
	}
	// It is a home as any where it is now.
	does(t, second, "home", "close", home)
	if out := does(t, second, "home", "setup-link", home); !setupLink.MatchString(out) {
		t.Error("it is given no link there")
	}
	if !b.reaches("home.example") {
		t.Error("it does not open there again")
	}
	for _, one := range []*daemon{a, b} {
		if said := one.ends(one.terminate); strings.Contains(said, "ciphertext") || strings.Contains(said, "came, and is not what") {
			t.Errorf("it wrote down\n%s", said)
		}
	}
}
