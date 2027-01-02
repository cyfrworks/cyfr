// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/places"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// whose is what the Locus of a node says of itself, by a letter of its key.
func whose(name, letter string) string {
	return fmt.Sprintf(`{"loci":{%q:{"tls_key":%q}},"v":1}`, "loc_"+name, strings.Repeat(letter, 42)+"A")
}

// both is the two together, the first by name first.
func both(one, two string) string {
	return strings.TrimSuffix(one, `},"v":1}`) + "," + strings.TrimPrefix(two, `{"loci":{`)
}

// speaks has the node's Locus say that of itself, or nothing.
func (n *node) speaks(text string) {
	n.Helper()
	at := filepath.Join(n.locus.Folder, "public/locus.json")
	must(n.T, os.RemoveAll(at))
	if text != "" {
		must(n.T, os.WriteFile(at, []byte(text), 0o444))
	}
}

// What a home's teller takes for its Loci is known before the home is told of a place,
// and for no longer than something of the home may be there.
func TestATellerKnowsTheLocusOfEachNodeThatItsHomeIsAt(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	one, two := whose("k1", "a"), whose("k2", "b")
	k[0].speaks(one)
	k[1].speaks(two)
	a.speaks("")
	a.sees()
	is := func(what, home, want string) {
		t.Helper()
		if got := a.lociOf(home); got != want {
			t.Errorf("%s: it is %q, and not %q", what, got, want)
		}
	}
	asks := a.opened(home)
	is("nobody anywhere", home, "")
	if got := asks.place(question{node: k[0].self}); got.Is != placed || got.Identities != one {
		t.Errorf("it is told %+v", got)
	}
	is("at one", home, one)
	asks.place(question{node: k[1].self})
	is("at both", home, both(one, two))
	// Another home is known nothing by that.
	next := a.opened(other)
	is("another home", other, "")
	// What stays at a node has it stay.
	asks.place(question{releases: true, node: k[0].self, memory: gib})
	is("some of it is there still", home, both(one, two))
	asks.place(question{releases: true, node: k[0].self, memory: gib, last: true})
	is("nothing of it is", home, two)
	// It goes to another, and is known there before it leaves.
	k[0].gauge.asked = func() { is("while it is asked", home, two) }
	asks.place(question{leaves: k[1].self})
	k[0].gauge.asked = nil
	is("it left for the other", home, one)
	// The Locus there is another by now, and says so as more comes to it.
	again := whose("k1", "c")
	k[0].speaks(again)
	asks.place(question{node: k[0].self})
	is("it is another by now", home, again)
	// Nobody who is not placed is known, whatever else fails.
	k[1].speaks("")
	if got := asks.place(question{node: k[1].self}); got.Is != unavailable {
		t.Errorf("it is %s", got)
	}
	is("one that did not take it", home, again)
	a.over(asks.opening)
	is("it has closed", home, "")
	if got := asks.place(question{node: k[0].self}); got.Is == placed {
		t.Error("a home that has closed is placed")
	}
	is("it has closed, and asks", home, "")
	a.over(next.opening)
}

// The node's own Locus says who it is when it starts, which it does when it likes.
func TestATellerKnowsTheNodesOwnLocusAsItIsNow(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	k[0].speaks(whose("k1", "a"))
	a.speaks("")
	a.Start(nil)
	defer a.Stop()
	asks := a.opened(home)
	eventually(t, "it is placed", func() bool { return asks.place(question{}).Is == placed })
	for _, now := range []string{whose("a", "x"), whose("a", "y"), "", "none", whose("a", "x")} {
		a.speaks(now)
		want := whose("k1", "a")
		if strings.HasPrefix(now, "{") {
			want = both(now, want)
		}
		eventually(t, "it knows "+now, func() bool { return a.lociOf(home) == want })
	}
	// It takes the name of one that a home is at: nobody has it then.
	a.speaks(whose("k1", "z"))
	eventually(t, "it knows nobody by a name of two", func() bool { return a.lociOf(home) == "" })
	a.over(asks.opening)
}

// A home that is placed on its own node is told of a Locus that its teller knows.
func TestATellerKnowsTheNodesOwnLocusBeforeItsHomeIsPlacedThere(t *testing.T) {
	t.Parallel()
	a := begins(t, "a", 64*gib)
	a.has(home)
	asks := a.opened(home)
	a.locus.Admit(store.Home{ID: home})
	now := whose("a", "x")
	a.speaks(now)
	if got := asks.place(question{}); got.Is != placed || got.Identities != now || a.lociOf(home) != now {
		t.Errorf("it is told %+v, and its teller knows %q", got, a.lociOf(home))
	}
}

// Two Loci of one name and two keys are never both a home's.
func TestANodeWhoseLocusHasTheNameOfAnotherGetsNoHome(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	one := whose("same", "a")
	k[0].speaks(one)
	k[1].speaks(whose("same", "b"))
	a.sees()
	asks := a.opened(home)
	a.speaks("")
	must(t, asks.loci.Own(a.who))
	asks.place(question{node: k[0].self})
	if got := asks.place(question{node: k[1].self}); got.Is != unavailable || a.lociOf(home) != one || !strings.Contains(a.log.String(), locusdir.ErrTwo.Error()) {
		t.Errorf("it is told %+v, and its teller knows %q", got, a.lociOf(home))
	}
	// What it was given there meanwhile is taken back.
	a.settle(t.Context())
	if k[1].knows(home) != "" || k[0].knows(home) == "" {
		t.Error("it is known where its teller takes nobody's word, or not where it does")
	}
}

// Where it cannot be written whose word the teller is to take, no home is told of a place.
func TestAHomeIsNotPlacedWhereItsTellerIsNotTold(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	asks := a.opened(home)
	folder := filepath.Join(a.root, "homes", home)
	must(t, os.Chmod(folder, 0o777))
	asks.is("others may write there", asks.place(question{}), unavailable, nil)
	must(t, os.Chmod(folder, 0o711))
	a.settle(t.Context())
	if k[0].knows(home) != "" {
		t.Error("it is known there still")
	}
	asks.is("then", asks.place(question{}), placed, k[0])
}

func TestATellerTakesNoWordOfANodeThatIsNotTrusted(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	k[0].speaks(whose("k1", "a"))
	k[1].speaks(whose("k2", "b"))
	a.sees()
	asks := a.opened(home)
	a.speaks("")
	must(t, asks.loci.Own(a.who))
	asks.place(question{node: k[0].self})
	asks.place(question{node: k[1].self})
	must(t, a.Pool.Untrust(t.Context(), k[0].self))
	if got := a.lociOf(home); got != whose("k2", "b") {
		t.Errorf("it knows %q", got)
	}
	// Nor where it was asked before, and answers after.
	k[1].gauge.asked = func() { k[1].gauge.asked = nil; must(t, a.Pool.Untrust(t.Context(), k[1].self)) }
	if got := asks.place(question{node: k[1].self}); got.Is != unavailable || a.lociOf(home) != "" {
		t.Errorf("it is told %+v, and its teller knows %q", got, a.lociOf(home))
	}
}

// Where cyfr-hostd ended with a home open, nothing it said of that is so for the next.
func TestWhatATellerKnewOfAnOpeningIsGoneWithTheNext(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	k[0].speaks(whose("k1", "a"))
	a.sees()
	asks := a.opened(home)
	asks.place(question{})
	a.ends()
	if a.lociOf(home) == "" {
		t.Fatal("it was taken away, by whom?")
	}
	a.opens()
	a.opened(home)
	if got := a.lociOf(home); got != whom {
		t.Errorf("it knows %q", got)
	}
}

// remote is a node with a home that is closed, kept in object storage, and keeps a disk at a
// node where another home keeps one too.
func remote(t *testing.T) (a, k *node) {
	t.Helper()
	a, all := pair(t, 1)
	k = all[0]
	a.claims(home, 3, "")
	a.sees()
	for _, one := range []string{home, other} {
		asks := a.opened(one)
		asks.is("a place", asks.place(question{}), placed, k)
		k.keeps(one, 1)
		a.over(asks.opening)
	}
	a.settle(t.Context())
	return a, k
}

func (n *node) kept(home string) string { return filepath.Join(n.locus.Folder, "private/kept", home) }

func (n *node) isKept(home string) bool {
	n.Helper()
	_, err := os.Lstat(n.kept(home))
	if !errors.Is(err, fs.ErrNotExist) {
		must(n.T, err)
	}
	return err == nil
}

// passes has the Locus of the node have ended what it had, by the node's own clock, as
// soon as it is asked to.
func (n *node) passes() (stop func()) {
	done, over := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(over)
		for {
			select {
			case <-done:
				return
			case <-time.After(20 * time.Millisecond):
				n.clock.goes(time.Second)
			}
		}
	}()
	return func() { close(done); <-over }
}

func TestWhatAHomeKeepsAtAnotherNodeGoesWithTheHome(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	defer k.passes()()
	// What it leads to is nobody's to delete by that.
	elsewhere := filepath.Join(t.TempDir(), "victim")
	must(t, errors.Join(os.Mkdir(elsewhere, 0o700), os.WriteFile(filepath.Join(elsewhere, "file"), nil, 0o600), os.Symlink(elsewhere, filepath.Join(k.kept(home), "link"))))
	must(t, a.Forget(t.Context(), home))
	if k.isKept(home) || !k.isKept(other) {
		t.Error("it is kept still, or what is another home's went")
	}
	if _, err := os.Lstat(filepath.Join(elsewhere, "file")); err != nil {
		t.Errorf("what a link led to went: %v", err)
	}
	if got := a.credential(home, k); got != (store.Credential{}) {
		t.Errorf("it is written down still that it keeps something: %+v", got)
	}
	was := k.credential(home, k)
	if was.Live || was.By != a.self {
		t.Errorf("it is written down there as %+v", was)
	}
	// It may be asked again, and nothing is left to ask then.
	must(t, a.Forget(t.Context(), home))
	if k.credential(home, k) != was {
		t.Error("it was asked for once more")
	}
	// A folder that is a link goes as one.
	must(t, errors.Join(os.RemoveAll(k.kept(other)), os.Symlink(elsewhere, k.kept(other))))
	must(t, a.Forget(t.Context(), other))
	if _, err := os.Lstat(filepath.Join(elsewhere, "file")); err != nil || k.isKept(other) {
		t.Errorf("what a link led to went, or the link did not: %v", err)
	}
}

// Nothing is deleted before its Locus can have nothing of the home any more, whenever its
// credential went, and by a clock that nobody sets.
func TestNothingIsDeletedBeforeTheLocusHasEndedWhatItHad(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	of := seat{home, k.self}
	asks := func(what string, want error) {
		t.Helper()
		if err := a.erases(t.Context(), of); !errors.Is(err, want) || err != nil && want == nil {
			t.Errorf("%s: %v", what, err)
		}
		if k.isKept(home) != (want != nil) {
			t.Errorf("%s: it is kept: %v", what, k.isKept(home))
		}
	}
	k.clock.stops()
	asks("at once", errEnding)
	k.clock.goes(locusdir.GoneWithin - time.Millisecond)
	asks("a moment before", errEnding)
	// Another cyfr-hostd does not know since when.
	k.ends()
	k.opens()
	asks("after a restart", errEnding)
	k.clock.goes(locusdir.GoneWithin)
	asks("after it", nil)
}

// Whichever of the two ends in the middle of it, the same asked again is enough.
func TestWhatIsKeptGoesWhereverItWasEndedInTheMiddle(t *testing.T) {
	t.Parallel()
	for what, ends := range map[string]func(a, k *node){
		"the word is written down there and the Locus knows it still": func(_, k *node) {
			c := k.credential(home, k)
			c.Epoch, c.Live = c.Epoch+7, false
			must(t, errors.Join(k.locus.Give(home, strings.Repeat("0a", 32)), k.rows.Heed(c, public(t, k, c.By), true, nil)))
			k.ends()
			k.opens()
		},
		"it is known no more, and kept": func(a, k *node) {
			if err := a.erases(t.Context(), seat{home, k.self}); !errors.Is(err, errEnding) {
				t.Error(err)
			}
			k.ends()
			k.opens()
		},
		"half of it is deleted": func(_, k *node) { must(t, os.RemoveAll(filepath.Join(k.kept(home), "disk-0.img"))) },
		"all of it is, and nobody was told": func(a, k *node) {
			must(t, os.RemoveAll(k.kept(home)))
			a.ends()
			a.opens()
		},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			a, k := remote(t)
			ends(a, k)
			defer k.passes()()
			must(t, a.Forget(t.Context(), home))
			if k.isKept(home) || k.knows(home) != "" || a.credential(home, k) != (store.Credential{}) {
				t.Error("something is left")
			}
		})
	}
}

func public(t *testing.T, n *node, id string) ed25519.PublicKey {
	t.Helper()
	is, err := n.rows.Trusted(id)
	must(t, err)
	return is
}

// A home whose disks may be somewhere still says so, and by which node.
func TestAHomeIsNotGoneWhereANodeDoesNotSayThatItIs(t *testing.T) {
	t.Parallel()
	for what, one := range map[string]struct {
		does func(a, k *node)
		says string
	}{
		"it is gone":                 {func(_, k *node) { k.ends() }, "refused"},
		"nobody trusts it any more":  {func(a, k *node) { must(t, a.Pool.Untrust(t.Context(), k.self)) }, "does not trust it"},
		"it trusts this one no more": {func(a, k *node) { must(t, k.Pool.Untrust(t.Context(), a.self)) }, ""},
		"it has the home itself":     {func(_, k *node) { k.has(home) }, "it has the home itself"},
		"it is another's there": {func(_, k *node) {
			b := begins(t, "b", 0)
			trust(t, b, k)
			must(t, k.Rebind(t.Context(), home, b.self))
		}, "node rebind"},
		"its folder is a link": {func(_, k *node) {
			at := filepath.Join(k.locus.Folder, "private/kept")
			must(t, errors.Join(os.Rename(at, at+".old"), os.Symlink(at+".old", at)))
		}, "cannot be deleted"},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			a, k := remote(t)
			defer k.passes()()
			one.does(a, k)
			err := a.Forget(t.Context(), home)
			if err == nil || !strings.Contains(err.Error(), k.self) || !strings.Contains(err.Error(), one.says) || strings.Contains(err.Error(), "\n") {
				t.Errorf("it is %v", err)
			}
			if got := a.credential(home, k); got.Home == "" {
				t.Error("it is forgotten that something is there")
			}
			if at := k.kept(home); what != "its folder is a link" {
				if _, err := os.Lstat(at); err != nil {
					t.Errorf("it was deleted all the same: %v", err)
				}
			}
		})
	}
}

// What another node says of a home that is not its own there deletes nothing, and nor does
// what was said before.
func TestNoOtherNodeAndNoOldWordDeletesWhatAHomeKeeps(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	c, d, stranger := begins(t, "c", 0), begins(t, "d", 0), begins(t, "stranger", 0)
	trust(t, c, k)
	trust(t, d, k)
	must(t, errors.Join(stranger.rows.Trust(k.self, k.key.Public()), stranger.rows.Dial(k.self, k.dials)))
	says := func(by *node, kind string, q ask) []byte {
		q.Once = "x"
		text, err := by.says(k.self, kind, home, q)
		must(t, err)
		return text
	}
	was := k.credential(home, k)
	stays := func(what string, by *node, text []byte, want string) {
		t.Helper()
		is, err := by.sent(k, text)
		if want == "" && err == nil || want != "" && (err != nil || is.Is != want) {
			t.Errorf("%s: it is answered %+v, %v", what, is, err)
		}
		if !k.isKept(home) || k.credential(home, k) != was || k.knows(home) != "" {
			t.Errorf("%s: it is kept: %v, of %+v", what, k.isKept(home), k.credential(home, k))
		}
	}
	for _, epoch := range []int64{was.Epoch, was.Epoch + 1, 1 << 50} {
		k.clock.goes(locusdir.GoneWithin)
		stays("another that is trusted", c, says(c, asksForget, ask{Epoch: epoch}), others)
		stays("another that is trusted, with what it signed itself", c, says(c, asksForget, ask{Epoch: epoch, Handovers: [][]byte{signs(t, c, home, d.self, 9)}}), others)
		stays("the same, with what is of another home", c, says(c, asksForget, ask{Epoch: epoch, Handovers: [][]byte{signs(t, a, other, c.self, 9)}}), others)
		stays("the same, with what is to another", c, says(c, asksForget, ask{Epoch: epoch, Handovers: [][]byte{signs(t, a, home, d.self, 9)}}), others)
		stays("the same, with what is from before the last opening there was", c, says(c, asksForget, ask{Epoch: epoch, Handovers: [][]byte{signs(t, a, home, c.self, was.Opening-1)}}), others)
		stays("one that is not", stranger, says(stranger, asksForget, ask{Epoch: epoch}), "")
		stays("another, by the word of the one it is", c, says(a, asksForget, ask{Epoch: epoch}), "")
	}
	old := says(a, asksForget, ask{Epoch: was.Epoch})
	stays("what is old", a, old, behind)
	stays("what is of no epoch", a, says(a, asksForget, ask{}), failed)
	stays("what is of one that there is none of", a, says(a, asksForget, ask{Epoch: 1 << 60}), failed)
	// The home is opened again meanwhile: what was said before it did deletes nothing.
	begun := says(a, asksForget, ask{Epoch: was.Epoch + 1})
	if is, err := a.sent(k, begun); err != nil || is.Is != ending {
		t.Errorf("it is answered %+v, %v", is, err)
	}
	asks := a.opened(home)
	asks.is("it opens again", asks.place(question{node: k.self}), placed, k)
	k.clock.goes(2 * locusdir.GoneWithin)
	if is, err := a.sent(k, begun); err != nil || is.Is != behind || !k.isKept(home) || k.knows(home) == "" {
		t.Errorf("it is answered %+v, %v", is, err)
	}
	if err := a.Forget(t.Context(), home); err == nil || !k.isKept(home) {
		t.Errorf("of a home that is open: %v", err)
	}
}

// late are rows of which something is done after what a node said is written down, and before
// anything comes of it: as many times as that is asked, and then no more.
type late struct {
	*store.Store
	mu     sync.Mutex
	passes int
	then   func()
}

func (l *late) While(c store.Credential, do func() error) error {
	l.mu.Lock()
	l.passes--
	then := l.then
	if l.passes == 0 {
		l.then = nil
	} else {
		then = nil
	}
	l.mu.Unlock()
	if then != nil {
		then()
	}
	return l.Store.While(c, do)
}

// What a node said was heeded, and nothing has come of it yet as the home comes to this very
// node, or comes and goes again: nothing comes of it any more. Neither is the home known by
// that one's credential, nor does what it opened by here go, nor what it keeps.
func TestWhatWasAllowedBeforeAHomeCameDoesNothingToItAfter(t *testing.T) {
	t.Parallel()
	for what, one := range map[string]struct {
		kind string
		// passes is which of what comes of it the home comes before.
		passes int
	}{
		"it is given a credential":      {asksProvision, 1},
		"its credential is withdrawn":   {asksRevoke, 1},
		"it is to be known no more":     {asksForget, 1},
		"what it keeps is to go":        {asksForget, 2},
		"its operator says whose it is": {"rebind", 1},
		"its node is trusted no more":   {"untrust", 1},
	} {
		for _, again := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, and it went again: %v", what, again), func(t *testing.T) {
				t.Parallel()
				a, k := remote(t)
				c := begins(t, "c", 0)
				trust(t, c, k)
				asks := a.opened(home)
				asks.is("it is open", asks.place(question{node: k.self}), placed, k)
				k.ends()
				rows := new(late)
				k.wraps = func(is *store.Store) Rows { rows.Store = is; return rows }
				k.opens()
				secret, epoch := strings.Repeat("0a", 32), k.credential(home, k).Epoch
				says := func() (string, error) {
					epoch++
					text, err := a.says(k.self, one.kind, home, ask{Once: "x", Epoch: epoch, Secret: control.Secret(secret), Memory: gib, Processors: 1})
					must(t, err)
					is, err := a.sent(k, text)
					return is.Is, err
				}
				if one.passes == 2 {
					// It was told so before, and all that ran has ended.
					if is, err := says(); err != nil || is != ending {
						t.Fatalf("it is answered %s, %v", is, err)
					}
					k.clock.goes(locusdir.GoneWithin)
				}
				ours := ""
				rows.mu.Lock()
				rows.passes, rows.then = one.passes, func() {
					goes(t, home, a, k)
					if at := k.locus.Admit(store.Home{ID: home}); at != nil {
						ours = string(at.Secret)
					}
					if again {
						k.locus.Dismiss(store.Home{ID: home})
						ours = ""
						goes(t, home, k, a)
					}
				}
				rows.mu.Unlock()
				is, err := "", error(nil)
				switch one.kind {
				case "rebind":
					err = k.Rebind(t.Context(), home, c.self)
				case "untrust":
					err = k.Untrust(t.Context(), a.self)
				default:
					is, err = says()
				}
				rows.mu.Lock()
				came := rows.then == nil
				rows.mu.Unlock()
				if !came {
					t.Fatal("the home did not come in between")
				}
				if ours == "" && !again {
					t.Fatal("it did not open here")
				}
				if got := k.knows(home); got != ours {
					t.Errorf("it is known by %q, and not by %q", got, ours)
				}
				if !k.isKept(home) {
					t.Error("what it keeps went")
				}
				switch {
				case one.kind == "rebind" && err == nil, one.kind != "rebind" && err != nil:
					t.Errorf("it is answered %v", err)
				case is != "" && is != map[bool]string{false: own, true: behind}[again]:
					t.Errorf("it is answered %q", is)
				}
			})
		}
	}
}

// stuck has what the node's Locus knows the home by not be taken away, nor written anew,
// before mends is called, whoever tries: also root.
func (n *node) stuck(home string) (mends func()) {
	n.Helper()
	at := filepath.Join(n.locus.Folder, "homes", home+".json")
	aside := filepath.Join(n.root, "aside")
	must(n.T, errors.Join(os.Rename(at, aside), os.MkdirAll(filepath.Join(at, "x"), 0o700)))
	return func() {
		n.Helper()
		must(n.T, errors.Join(os.RemoveAll(at), os.Rename(aside, at)))
	}
}

// ended are rows of which something is done, once, after it is asked that a node be trusted no
// more, and before anything comes of it.
type ended struct {
	Rows
	then func()
}

func (e *ended) Untrust(node string) error {
	err := e.Rows.Untrust(node)
	if then := e.then; then != nil {
		e.then = nil
		then()
	}
	return err
}

// A home was placed here by a node that is trusted no more by now, and has gone on to another
// one. As it comes from there to this very node, in the middle of what is done for the first,
// it keeps what it opened by: at the first try and at any after it, whether this node is one
// of those that place homes or not.
func TestAHomeThatComesWhileANodeIsTrustedNoMoreKeepsItsOwn(t *testing.T) {
	t.Parallel()
	for _, pool := range []bool{true, false} {
		for _, again := range []bool{false, true} {
			t.Run(fmt.Sprintf("in a pool: %v, at another try: %v", pool, again), func(t *testing.T) {
				t.Parallel()
				a, k := remote(t)
				b := begins(t, "b", 0)
				trust(t, b, k)
				asks := a.opened(home)
				asks.is("it is open", asks.place(question{node: k.self}), placed, k)
				rows := &ended{Rows: k.Rows}
				k.Rows = rows
				goes(t, home, a, b)
				untrusts := func() error {
					if pool {
						return k.Untrust(t.Context(), a.self)
					}
					return Untrust(t.Context(), k.Rows, k.Book, k.locus, k.self, a.self)
				}
				if again {
					mends := k.stuck(home)
					if err := untrusts(); !errors.As(err, new(*Left)) {
						t.Fatalf("it is answered %v", err)
					}
					mends()
				}
				ours := ""
				rows.then = func() {
					goes(t, home, b, k)
					ours = string(k.locus.Admit(store.Home{ID: home}).Secret)
				}
				must(t, untrusts())
				if ours == "" || k.knows(home) != ours {
					t.Errorf("it is known by %q, and opened by %q", k.knows(home), ours)
				}
			})
		}
	}
}

// A word that is behind changes nothing, also where the home was signed over to whoever says
// it, who has yet to hear that another term has begun by that: what the home is known by stays, and so does the room that is held for it.
func TestAWordThatIsBehindTakesNothingAway(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	asks := a.opened(home)
	asks.is("it is open", asks.place(question{node: k.self}), placed, k)
	goes(t, home, a, b)
	shown, err := b.Book.Handovers(t.Context(), home)
	must(t, err)
	was, secret := k.credential(home, k), k.knows(home)
	_, held, _ := k.runs.reserved(home)
	for _, kind := range []string{asksRevoke, asksProvision, asksForget} {
		text, err := b.says(k.self, kind, home, ask{Once: "x", Term: was.Term, Epoch: was.Epoch + 1, Opening: b.lastOf(home), Handovers: shown, Secret: control.Secret(strings.Repeat("0a", 32)), Memory: gib, Processors: 1})
		must(t, err)
		is, err := b.sent(k, text)
		must(t, err)
		_, holds, _ := k.runs.reserved(home)
		if is.Is != behind || k.credential(home, k) != was || k.knows(home) != secret || holds != held || held == 0 {
			t.Errorf("%s: it is answered %s, and is %+v, known by %q, with %d bytes held", kind, is.Is, k.credential(home, k), k.knows(home), holds)
		}
	}
}

// unreadable are rows that cannot be read any more once a node is trusted no more.
type unreadable struct {
	Rows
	fails bool
}

func (r *unreadable) Untrust(node string) error {
	err := r.Rows.Untrust(node)
	r.fails = err == nil
	return err
}

func (r *unreadable) Credentials() ([]store.Credential, error) {
	if r.fails {
		return nil, errors.New("they cannot be read")
	}
	return r.Rows.Credentials()
}

// Once a node is trusted no more nothing is known of it, whatever cannot be read after that,
// and at each time that it is asked for.
func TestAllGoesOnceANodeIsTrustedNoMore(t *testing.T) {
	t.Parallel()
	a, k := begins(t, "a", 32*gib), begins(t, "k", 32*gib)
	trust(t, a, k)
	a.has(home)
	k.has(other)
	a.sees()
	k.sees()
	a.speaks(whose("a", "a"))
	asks, own := a.opened(home), k.opened(other)
	asks.is("one of the other's", asks.place(question{node: k.self}), placed, k)
	if got := own.place(question{node: a.self}); got.Is != placed {
		t.Fatalf("its own is told %+v", got)
	}
	k.Rows = &unreadable{Rows: k.Rows}
	gone := func(what string) {
		t.Helper()
		k.mu.Lock()
		_, fresh := k.fresh[a.self]
		k.mu.Unlock()
		if _, held, _ := k.runs.reserved(home); fresh || held != 0 || k.at(seat{other, a.self}) != nil || strings.Contains(k.lociOf(other), "loc_a") || k.knows(home) != "" {
			t.Errorf("%s: it is known that it has something: %v, %d bytes, %q", what, fresh, held, k.lociOf(other))
		}
	}
	must(t, k.Untrust(t.Context(), a.self))
	gone("with nothing to be read")
	// As if it were ended in the middle of that.
	k.Rows.(*unreadable).fails = false
	k.mu.Lock()
	k.fresh[a.self] = k.Now()
	k.mu.Unlock()
	if err := k.Untrust(t.Context(), a.self); !errors.Is(err, store.ErrUntrusted) {
		t.Errorf("it is answered %v", err)
	}
	gone("asked again")
}

// What a home is known by here is by the word of the node that gave it for as long as it is
// there. The next node's word is not heeded before it is gone, whatever the first one signed,
// and it goes with the first where that is trusted no more.
func TestWhatANodeGaveIsThatOnesUntilItIsGone(t *testing.T) {
	t.Parallel()
	for _, kind := range []string{asksRevoke, asksProvision, asksForget} {
		t.Run(kind, func(t *testing.T) {
			t.Parallel()
			a, k := remote(t)
			b := begins(t, "b", 0)
			trust(t, b, k)
			asks := a.opened(home)
			asks.is("it is open", asks.place(question{node: k.self}), placed, k)
			goes(t, home, a, b)
			shown, err := b.Book.Handovers(t.Context(), home)
			must(t, err)
			term, epoch := k.credential(home, k).Term+1, int64(0)
			says := func() string {
				t.Helper()
				epoch++
				text, err := b.says(k.self, kind, home, ask{Once: "x", Term: term, Epoch: epoch, Opening: b.lastOf(home), Handovers: shown, Secret: control.Secret(strings.Repeat("0a", 32)), Memory: gib, Processors: 1})
				must(t, err)
				is, err := b.sent(k, text)
				must(t, err)
				return is.Is
			}
			mends := k.stuck(home)
			if is := says(); is != failed || k.credential(home, k).By != a.self {
				t.Errorf("it is answered %s, and is known by the word of %s", is, k.credential(home, k).By)
			}
			mends()
			if k.knows(home) == "" {
				t.Fatal("it went by itself")
			}
			must(t, k.Untrust(t.Context(), a.self))
			if k.knows(home) != "" {
				t.Error("what the first node gave is there, and that is trusted no more")
			}
		})
	}
	// Once it can be taken away the next node's word is all there is.
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	asks := a.opened(home)
	asks.is("it is open", asks.place(question{node: k.self}), placed, k)
	goes(t, home, a, b)
	mends := k.stuck(home)
	b.settle(t.Context())
	mends()
	b.settle(t.Context())
	if is := k.credential(home, k); is.By != b.self || is.Live || k.knows(home) != "" || !k.isKept(home) {
		t.Errorf("it is %+v, known by %q", is, k.knows(home))
	}
}

// Nothing that was said of a home before it was removed has it be known again.
func TestAHomeThatIsRemovedIsNotKnownAgainByWhatWasSaidBefore(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	c := begins(t, "c", 0)
	trust(t, c, k)
	secret := control.Secret(strings.Repeat("0a", 32))
	last := k.credential(home, k).Epoch
	said := map[string][]byte{}
	for what, epoch := range map[string]int64{"the last": last, "one that was on its way": last + 1, "the first": 1} {
		text, err := a.says(k.self, asksProvision, home, ask{Once: "x", Epoch: epoch, Secret: secret, Memory: gib, Processors: 1})
		must(t, err)
		said[what] = text
	}
	stop := k.passes()
	must(t, a.Forget(t.Context(), home))
	stop()
	for range 2 {
		for what, text := range said {
			if is, err := a.sent(k, text); err != nil || is.Is != behind || k.knows(home) != "" || k.credential(home, k).Live {
				t.Errorf("%s: it is answered %+v, %v", what, is, err)
			}
		}
		if is, err := c.asks(t.Context(), k.self, asksProvision, home, ask{Epoch: 1 << 40, Secret: secret, Memory: gib, Processors: 1}); err != nil || is.Is != others {
			t.Errorf("another node is answered %+v, %v", is, err)
		}
		k.ends()
		k.opens()
	}
}

// signs is what the node says of a home that it had.
func signs(t *testing.T, by *node, home, to string, opening int64) []byte {
	t.Helper()
	text, err := by.key.HandsOver(home, to, opening)
	must(t, err)
	return text
}

func (n *node) book() *places.Book { return n.Book.(*places.Book) }

// parts has the last of the home go from the node, which it went from to the other.
func (n *node) parts(home, to string, last int64) {
	n.Helper()
	must(n.T, errors.Join(n.rows.Follows(home, n.self, to, last, false), n.rows.Move(home, store.Removed), n.rows.Remove(home)))
}

// goes has the home be the node to's by a transfer, as the two write that down, and by its
// claim.
func goes(t *testing.T, home string, from, to *node) {
	t.Helper()
	trust(t, from, to)
	last := from.lastOf(home)
	from.claims(home, last, to.self)
	must(t, errors.Join(from.rows.Move(home, store.Moving), from.book().Passes(t.Context(), home, to.self, last)))
	to.has(home)
	must(t, errors.Join(to.rows.Move(home, store.Moving), to.book().Takes(t.Context(), home, from.self, last, true)))
	to.claims(home, last+1, "")
	to.wasOpen(home)
	from.parts(home, to.self, last)
}

// taken has the home be the node to's since it took it over from the other, which knows of
// nothing yet.
func taken(t *testing.T, home string, from, to *node) (last int64) {
	t.Helper()
	trust(t, from, to)
	last = from.lastOf(home)
	to.has(home)
	to.claims(home, last+1, "")
	to.wasOpen(home)
	must(t, to.book().Takes(t.Context(), home, from.self, last, false))
	return last
}

// A home that went to another node is that one's to place where it keeps something from the
// moment that it asks, by what the node that it left has signed. That one may be gone by
// then, and says nothing of the home any more. The next has it deleted there too.
func TestAHomeThatWentToAnotherNodeKeepsItsDisks(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	goes(t, home, a, b)
	a.settle(t.Context())
	before := k.credential(home, k)
	if before.By != a.self {
		t.Fatalf("it is written down as %+v before anybody asked", before)
	}
	b.sees()
	asks := b.opened(home)
	asks.is("where its disk is", asks.place(question{node: k.self}), placed, k)
	now := k.credential(home, k)
	if now.By != b.self || now.Term <= before.Term || !now.Live || now.Opening != b.lastOf(home) || !k.isKept(home) {
		t.Errorf("it is written down as %+v, after %+v, and kept: %v", now, before, k.isKept(home))
	}
	// Nothing that the node it left says is heeded any more, of any epoch.
	for _, kind := range []string{asksRevoke, asksForget, asksProvision} {
		text, err := a.says(k.self, kind, home, ask{Once: "x", Term: now.Term, Epoch: now.Epoch + 5, Handovers: [][]byte{signs(t, a, home, b.self, 3)}, Secret: control.Secret(strings.Repeat("0a", 32)), Memory: gib, Processors: 1})
		must(t, err)
		if is, err := a.sent(k, text); err != nil || is.Is != others || k.credential(home, k) != now || k.knows(home) == "" {
			t.Errorf("%s: it is answered %+v, %v", kind, is, err)
		}
	}
	// The one that has it by now has it deleted, once the home is removed there.
	b.over(asks.opening)
	b.settle(t.Context())
	defer k.passes()()
	must(t, b.Forget(t.Context(), home))
	if k.isKept(home) || b.credential(home, k).Home != "" {
		t.Error("it is kept still")
	}
}

// The node that a home came to says at once whose it is by now, wherever it keeps something:
// what it was known by there before ends with that, and what the node before signs or says is
// old by then. One that is away hears it when it is back.
func TestANodeSaysWhoseAHomeIsThatCameToIt(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	a.sees()
	asks := a.opened(home)
	asks.is("it is open", asks.place(question{node: k.self}), placed, k)
	k.ends()
	goes(t, home, a, b)
	b.settle(t.Context())
	if is := b.credential(home, k); !is.Live {
		t.Errorf("it is given up: %+v", is)
	}
	b.ends()
	b.opens()
	k.opens()
	b.settle(t.Context())
	if is := k.credential(home, k); is.By != b.self || is.Live || k.knows(home) != "" || !k.isKept(home) || is.Opening != b.lastOf(home) {
		t.Errorf("it is %+v there, known by %q", is, k.knows(home))
	}
	if is := b.credential(home, k); is.Live || is.Home == "" {
		t.Errorf("it is told again, or is forgotten: %+v", is)
	}
}

// Two moves in a row, of which the node that keeps the disks heard nothing: it follows what
// each node signed to the last. What the one between had to say is of no use to it any more,
// and nor is it to the first once the home is back there.
func TestAHomeThatWentOnIsTheLastNodesInTheEnd(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b, c := begins(t, "b", 0), begins(t, "c", 0)
	trust(t, b, k)
	trust(t, c, k)
	goes(t, home, a, b)
	goes(t, home, b, c)
	c.settle(t.Context())
	if is := k.credential(home, k); is.By != c.self {
		t.Errorf("it is %+v", is)
	}
	b.settle(t.Context())
	old, err := c.Book.Handovers(t.Context(), home)
	must(t, err)
	// It comes back, and is the first one's again, wherever that was heard.
	goes(t, home, c, a)
	a.settle(t.Context())
	is := k.credential(home, k)
	if is.By != a.self {
		t.Errorf("it is %+v", is)
	}
	for _, one := range []*node{b, c} {
		for _, kind := range []string{asksForget, asksRevoke, asksProvision} {
			text, err := one.says(k.self, kind, home, ask{Once: "x", Term: is.Term, Epoch: 99, Opening: 99, Handovers: old, Secret: control.Secret(strings.Repeat("0a", 32)), Memory: gib, Processors: 1})
			must(t, err)
			if got, err := one.sent(k, text); err != nil || got.Is != others || k.credential(home, k) != is || !k.isKept(home) {
				t.Errorf("%s by %s, with what was signed before it came back: %+v, %v", kind, one.name, got, err)
			}
		}
	}
	a.sees()
	asks := a.opened(home)
	asks.is("it is back", asks.place(question{node: k.self}), placed, k)
}

// A node that was away while a home went to another and came back goes by what it heard last:
// it takes the word of the one between, by what was signed for that one then. That ends as
// the node that has the home reaches it, and does not begin where its operator says that the
// one between is trusted no more.
func TestANodeThatWasAwayGoesByWhatItHeardLast(t *testing.T) {
	t.Parallel()
	for what, trusted := range map[string]bool{"the one between is trusted": true, "it is trusted no more": false} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			a, k := remote(t)
			b := begins(t, "b", 0)
			trust(t, b, k)
			k.ends()
			goes(t, home, a, b)
			old, err := b.Book.Handovers(t.Context(), home)
			must(t, err)
			goes(t, home, b, a)
			k.opens()
			if !trusted {
				must(t, k.Untrust(t.Context(), b.self))
			}
			before := k.credential(home, k)
			says := func() (reply, error) {
				text, err := b.says(k.self, asksRevoke, home, ask{Once: "x", Term: 1, Epoch: 50, Opening: 4, Handovers: old})
				must(t, err)
				return b.sent(k, text)
			}
			is, err := says()
			if now := k.credential(home, k); trusted && (err != nil || is.Is != done || now.By != b.self) || !trusted && (err == nil || now != before) {
				t.Errorf("it is answered %+v, %v, and is %+v there", is, err, now)
			}
			a.settle(t.Context())
			now := k.credential(home, k)
			if now.By != a.self || now.Opening != a.lastOf(home) || !k.isKept(home) {
				t.Errorf("once the node that has the home has reached it, it is %+v", now)
			}
			if is, err := says(); err == nil && is.Is != others || k.credential(home, k) != now {
				t.Errorf("after that it is answered %+v, %v", is, err)
			}
		})
	}
}

// A home went to another node, and is this one's again since that was lost. That one signed
// nothing: what the home keeps at a third is this one's only where it had not heard of the
// other, or once its operator says so. Until then the home is not gone, and it is said why.
func TestAHomeThatWasTakenBackIsRemovedWhereverItKeepsSomething(t *testing.T) {
	t.Parallel()
	for what, heard := range map[string]bool{"it was placed there meanwhile": true, "it was not": false} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			a, k := remote(t)
			b := begins(t, "b", 0)
			trust(t, b, k)
			goes(t, home, a, b)
			if heard {
				b.settle(t.Context())
			}
			taken(t, home, b, a)
			must(t, a.rows.Delete(home))
			defer k.passes()()
			err := a.Forget(t.Context(), home)
			if heard {
				if err == nil || !strings.Contains(err.Error(), k.self) || !strings.Contains(err.Error(), "node rebind "+home+" "+a.self) || !k.isKept(home) {
					t.Fatalf("it is gone, or nobody is told what to do: %v", err)
				}
				must(t, k.Rebind(t.Context(), home, a.self))
				err = a.Forget(t.Context(), home)
			}
			if err != nil || k.isKept(home) {
				t.Errorf("it is kept still: %v", err)
			}
		})
	}
}

// The node that a home was taken over from is back, and signs it over then. Whoever took it
// over knew from the storage where it keeps something, and has it deleted there with no
// operator's word. Before that the removal says which node keeps it.
func TestAHomeThatWasTakenOverIsRemovedWhereverItKeepsSomething(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	last := taken(t, home, a, b)
	if is := b.credential(home, k); is.Home == "" {
		t.Error("it is not known there where the home keeps something")
	}
	must(t, b.rows.Delete(home))
	defer k.passes()()
	if err := b.Forget(t.Context(), home); err == nil || !strings.Contains(err.Error(), k.self) || !strings.Contains(err.Error(), "node rebind") || !k.isKept(home) {
		t.Errorf("before the first is back: %v", err)
	}
	must(t, a.book().Passes(t.Context(), home, b.self, last))
	a.parts(home, b.self, last)
	must(t, b.Forget(t.Context(), home))
	if k.isKept(home) {
		t.Error("it is kept still")
	}
}

// What the nodes before signed is not to be had for now, or was never signed: no place is
// given where the home is known by another's word, and that is said. It is once it is there.
func TestNoHomeIsPlacedByAnothersWordWithoutWhatThatOneSigned(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	goes(t, home, a, b)
	b.sees()
	asks := b.opened(home)
	was := k.credential(home, k)
	bucket := bucketOf(t)
	bucket.Breaks(func(r *http.Request) int {
		if strings.Contains(r.URL.Path, "/places/") {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	asks.is("the storage does not say", asks.place(question{node: k.self}), unavailable, nil)
	if err := b.Forget(t.Context(), home); err == nil {
		t.Error("it is removed all the same")
	}
	if k.credential(home, k) != was || !k.isKept(home) || !strings.Contains(b.log.String(), "what that one signed is not to be had") {
		t.Errorf("it is %+v there; it wrote down\n%s", k.credential(home, k), b.log)
	}
	bucket.Breaks(nil)
	asks.is("it does", asks.place(question{node: k.self}), placed, k)
}

// Whoever has the home next is to know each node at which it may keep something. So that
// stands beside its claim before anything of it is there, and where it cannot nothing is.
func TestWhereAHomeIsPlacedStandsBesideItsClaimBefore(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	a.claims(home, 1, "")
	a.sees()
	asks := a.opened(home)
	bucket := bucketOf(t)
	page := "group/places/" + home
	var written atomic.Bool
	bucket.Breaks(func(r *http.Request) int {
		if !written.Load() && r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, page) {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	asks.is("it is not written down", asks.place(question{node: k[0].self}), unavailable, nil)
	if k[0].credential(home, k[0]) != (store.Credential{}) || a.credential(home, k[0]) != (store.Credential{}) || k[0].knows(home) != "" {
		t.Error("something is there all the same")
	}
	written.Store(true)
	var writes atomic.Int64
	bucket.Sees(func(key string, _ []byte) {
		if key == page {
			if is := k[0].credential(home, k[0]); writes.Add(1) == 1 && is.Home != "" {
				t.Errorf("it is there first: %+v", is)
			}
		}
	})
	for range 2 {
		asks.is("it is", asks.place(question{node: k[0].self}), placed, k[0])
	}
	if many := writes.Load(); many != 1 {
		t.Errorf("it is written %d times", many)
	}
	// Once another has the home by its claim nothing more is written by this one, and it is
	// placed on no other node.
	b := begins(t, "b", 0)
	taken(t, home, a, b)
	writes.Store(0)
	asks.is("on another, once the home is another's", asks.place(question{node: k[1].self}), unavailable, nil)
	if writes.Load() != 0 || k[1].credential(home, k[1]) != (store.Credential{}) {
		t.Error("it is written down, or something is there")
	}
	if nodes := b.credential(home, k[0]); nodes.Home == "" {
		t.Error("the other does not know of the first")
	}
}

// hostd.db was put back to before the home was placed there: it keeps something there all the
// same, by what stands beside its claim, and is not gone before that is.
func TestAHomeWhoseNodeForgotWhereItKeepsSomethingIsRemovedThere(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	must(t, a.rows.Forgot(home, k.self, a.self))
	must(t, a.rows.Delete(home))
	defer k.passes()()
	must(t, a.Forget(t.Context(), home))
	if k.isKept(home) {
		t.Error("it is kept still")
	}
}

// The node that keeps a disk of the home has the last of a standby still to take away. It
// says so for as long, and nobody takes that for more: the home is placed there once it is
// done, by what was signed.
func TestANodeThatIsStillToForgetAHomeIsAskedAgain(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	k.has(home)
	must(t, k.rows.Move(home, store.Removed))
	goes(t, home, a, b)
	b.settle(t.Context())
	b.sees()
	asks := b.opened(home)
	asks.is("while it is", asks.place(question{node: k.self}), unavailable, nil)
	if err := b.Forget(t.Context(), home); err == nil || !strings.Contains(err.Error(), "it has the home itself") {
		t.Errorf("it is removed: %v", err)
	}
	must(t, k.rows.Remove(home))
	b.settle(t.Context())
	asks.is("once it is", asks.place(question{node: k.self}), placed, k)
	if is := k.credential(home, k); is.By != b.self || !k.isKept(home) {
		t.Errorf("it is %+v there", is)
	}
}

// A node that stood by for a home, or was to have it, and never kept anything of it, is as
// any other to whoever has the home since.
func TestAHomeIsPlacedWhereItOnceWasToCome(t *testing.T) {
	t.Parallel()
	a, all := pair(t, 1)
	k := all[0]
	b := begins(t, "b", 0)
	trust(t, b, k)
	a.claims(home, 1, "")
	row := store.Home{ID: home, Host: home + ".example", State: store.Standby, UIDCyfrd: 61_000, UIDTeller: 61_001, Folder: "/srv/" + home, Replicated: true}
	stand := store.Stand{ID: "s1", Home: home, Host: row.Host, Primary: a.self, Node: k.self, State: store.StandbyStanding, Started: 1}
	must(t, k.rows.StandBy(row, false, nil, stand, a.key.Public()))
	must(t, errors.Join(k.rows.Move(home, store.Removed), k.rows.Remove(home)))
	stand.State = store.StandbyCleared
	must(t, k.rows.MoveStand(stand))
	goes(t, home, a, b)
	b.sees()
	asks := b.opened(home)
	asks.is("the node that has it now", asks.place(question{node: k.self}), placed, k)
}

// The node by whose word a home is known where it keeps something is trusted no more there:
// what it signed counts for nothing any more. Which homes that is of is known, and each is
// the next node's once the operator says so.
func TestWhatIsKeptByTheWordOfANodeThatLeftIsForTheOperatorToSay(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	goes(t, home, a, b)
	k.has("bbbbbbbbbbbbbbbb")
	must(t, k.Untrust(t.Context(), a.self))
	kept, err := Kept(k.rows, k.locus, k.self, a.self)
	if must(t, err); !slices.Equal(kept, []string{home, other}) {
		t.Errorf("it is of %v", kept)
	}
	if kept, err := Kept(k.rows, k.locus, k.self, b.self); err != nil || len(kept) != 0 {
		t.Errorf("of the other it is of %v, %v", kept, err)
	}
	b.sees()
	asks := b.opened(home)
	asks.is("before it is said", asks.place(question{node: k.self}), unavailable, nil)
	if err := b.Forget(t.Context(), home); err == nil || !k.isKept(home) {
		t.Errorf("it is deleted: %v", err)
	}
	must(t, k.Rebind(t.Context(), home, b.self))
	asks.is("once it is", asks.place(question{node: k.self}), placed, k)
}

// Of as many nodes as a home has a handover of, what each signed is shown in one question.
func TestAsManyHandoversAsThereAreFitAQuestion(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	shown := make([][]byte, 0, identity.MostHandovers)
	for range identity.MostHandovers {
		shown = append(shown, signs(t, a, home, strings.Repeat("f", 32), 1<<53-1))
	}
	text, err := a.says(k.self, asksProvision, home, ask{Once: strings.Repeat("0", 32), Term: 1 << 52, Epoch: 1 << 52, Secret: control.Secret(strings.Repeat("0a", 32)), Memory: 1 << 52, Processors: 1 << 10, Opening: 1 << 52, Handovers: shown})
	if must(t, err); len(text) > mostSaid {
		t.Errorf("it takes %d bytes, and %d is the most", len(text), mostSaid)
	}
}

// A home is removed at the node that keeps something of it, and not all is gone: it gets no
// place there before it is, and what is made there since is not deleted with what was.
func TestAHomeGetsNoPlaceWhereSomethingOfItIsStillToGo(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	asks := a.opened(home)
	k[0].has(home)
	must(t, k[0].rows.Move(home, store.Removed))
	asks.is("before all of it is gone", asks.place(question{node: k[0].self}), unavailable, nil)
	must(t, k[0].rows.Remove(home))
	asks.is("once it is", asks.place(question{node: k[0].self}), placed, k[0])
}

// Where the home goes to the very node that keeps its disks, they are its own.
func TestAHomeThatWentToWhereItsDisksAreHasThem(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	goes(t, home, a, k)
	mine := k.locus.Admit(store.Home{ID: home})
	a.settle(t.Context())
	k.settle(t.Context())
	if k.knows(home) != string(mine.Secret) || !k.isKept(home) {
		t.Error("it is not known by its own opening, or lost what it keeps")
	}
}

func TestAnOperatorSaysWhoseAHomeIsWhereNoNodeCan(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	b.has(home)
	stranger := strings.Repeat("0", 32)
	was := k.credential(home, k)
	for what, one := range map[string]struct {
		home, to string
		is       error
	}{
		"a node that is not trusted": {home, b.self, store.ErrUntrusted}, "one that nobody knows": {home, stranger, store.ErrUntrusted},
		"this node itself": {home, k.self, nil},
	} {
		if err := k.Rebind(t.Context(), one.home, one.to); err == nil || one.is != nil && !errors.Is(err, one.is) || k.credential(home, k) != was {
			t.Errorf("%s: %v", what, err)
		}
	}
	trust(t, b, k)
	b.sees()
	if err := k.Rebind(t.Context(), "aaaaaaaaaaaaaaaa", b.self); !errors.Is(err, store.ErrUnknown) {
		t.Errorf("a home that was never here: %v", err)
	}
	// Something is there that nobody says is anybody's: its operator does.
	k.keeps("cccccccccccccccc", 1)
	must(t, k.Rebind(t.Context(), "cccccccccccccccc", b.self))
	if is := k.credential("cccccccccccccccc", k); is.By != b.self || is.Live || !k.isKept("cccccccccccccccc") {
		t.Errorf("it is written down as %+v", is)
	}
	k.has("bbbbbbbbbbbbbbbb")
	if err := k.Rebind(t.Context(), "bbbbbbbbbbbbbbbb", b.self); err == nil || !strings.Contains(err.Error(), "own") {
		t.Errorf("a home of the node's own: %v", err)
	}
	// It is open by the word of the node that is lost: what it has there ends first.
	old := a.opened(home)
	a.sees()
	old.is("it is open", old.place(question{node: k.self}), placed, k)
	began := time.Now()
	must(t, k.Rebind(t.Context(), home, b.self))
	if took := time.Since(began); took < locusdir.GoneWithin-100*time.Millisecond {
		t.Errorf("it took %s, and its Locus has longer to end what it had", took)
	}
	if is := k.credential(home, k); is != (store.Credential{Home: home, Node: k.self, By: b.self, Term: 1, Silent: true}) || k.knows(home) != "" || !k.isKept(home) {
		t.Errorf("it is written down as %+v, and known by %q", is, k.knows(home))
	}
	if all, _, _ := k.runs.reserved(""); all != 0 {
		t.Errorf("%d bytes are held for it still", all)
	}
	old.is("the old node", old.place(question{node: k.self}), unavailable, nil)
	asks := b.opened(home)
	asks.is("the new one", asks.place(question{node: k.self}), placed, k)
	// Typed again it is as it is, and ends nothing.
	now := k.credential(home, k)
	must(t, k.Rebind(t.Context(), home, b.self))
	if k.credential(home, k) != now || k.knows(home) == "" {
		t.Error("typed again it ends what the home has")
	}
	a.over(old.opening)
	a.settle(t.Context())
	if k.credential(home, k) != now || k.knows(home) == "" {
		t.Error("the old node took it away")
	}
}

// A machine that is taken away as it is to be has nothing of a home, which may be removed
// though nobody can be asked there any more.
func TestAHomeIsRemovedThatWasAtANodeWhichIsGoneForGood(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	for _, one := range []string{home, other} {
		k.keeps(one, 0)
	}
	k.clock.goes(promisedFor)
	must(t, k.Drain(t.Context(), true))
	must(t, k.Drained(t.Context(), k.self))
	must(t, a.Drained(t.Context(), k.self))
	k.ends()
	if err := a.Forget(t.Context(), home); err == nil {
		t.Error("a node that is trusted is not asked")
	}
	must(t, a.Pool.Untrust(t.Context(), k.self))
	must(t, a.Forget(t.Context(), home))
}

// A node says of its home an epoch or a term that there is none of, in whatever it says: nothing
// is written down of it, and nothing done.
func TestWhatIsOfNoEpochIsNotHeeded(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	was := k.credential(home, k)
	for _, kind := range []string{asksProvision, asksReserve, asksRevoke, asksForget} {
		for _, q := range []ask{{Epoch: -1 << 63}, {Epoch: -1}, {}, {Epoch: store.MostEpoch}, {Epoch: 1<<53 - 1}, {Epoch: 1<<63 - 1}, {Term: -1, Epoch: 9}, {Term: store.MostEpoch, Epoch: 9}, {Term: 1<<63 - 1, Epoch: 9}} {
			q.Once, q.Secret, q.Memory, q.Processors = "x", control.Secret(strings.Repeat("0a", 32)), gib, 1
			text, err := a.says(k.self, kind, home, q)
			must(t, err)
			if is, err := a.sent(k, text); err != nil || is.Is != failed || k.credential(home, k) != was || k.knows(home) != "" || !k.isKept(home) {
				t.Errorf("%s of epoch %d of term %d is answered %+v, %v, and it is %+v", kind, q.Epoch, q.Term, is, err, k.credential(home, k))
			}
		}
	}
}

// again is the home opened at the node of another, closed, and opened once more, after each of
// the two was started again too, and then removed.
func (n *node) again(t *testing.T, home string, k *node) {
	t.Helper()
	for _, when := range []string{"at first", "and again", "started again", "and once more"} {
		if when == "started again" {
			n.ends()
			k.ends()
			n.opens()
			k.opens()
		}
		n.sees()
		asks := n.opened(home)
		asks.is(when, asks.place(question{node: k.self}), placed, k)
		n.over(asks.opening)
		n.settle(t.Context())
		if k.knows(home) != "" || n.credential(home, k).Live {
			t.Errorf("%s: it is over, and is known there still: %+v, and here %+v", when, k.credential(home, k), n.credential(home, k))
		}
	}
	defer k.passes()()
	if err := n.Forget(t.Context(), home); err != nil || k.isKept(home) {
		t.Errorf("what it keeps is not deleted: %v", err)
	}
}

// A node says of its home an epoch a few short of the last there is, or that very one, and an
// opening that there never was. Whoever has the home next is not told of it: it is counted from
// the start, at both ends, and has the home placed and removed there as often as it likes.
func TestTheNextNodeCountsFromTheStart(t *testing.T) {
	t.Parallel()
	for what, comes := range map[string]func(t *testing.T, a, b, k *node){
		"it is signed over": func(t *testing.T, a, b, _ *node) { goes(t, home, a, b) },
		"the operator says so": func(t *testing.T, a, b, k *node) {
			b.has(home)
			must(t, k.Rebind(t.Context(), home, b.self))
		},
		"it is signed over, and the operator says so too": func(t *testing.T, a, b, k *node) {
			goes(t, home, a, b)
			b.settle(t.Context())
			must(t, k.Rebind(t.Context(), home, b.self))
		},
	} {
		for _, short := range []int64{1, 2, 3, 4} {
			t.Run(fmt.Sprintf("%s, %d before the end", what, short), func(t *testing.T) {
				t.Parallel()
				a, k := remote(t)
				b := begins(t, "b", 0)
				trust(t, b, k)
				text, err := a.says(k.self, asksRevoke, home, ask{Once: "x", Epoch: store.MostEpoch - short, Opening: a.lastOf(home)})
				must(t, err)
				if is, err := a.sent(k, text); err != nil || is.Is != done {
					t.Fatalf("it is answered %+v, %v", is, err)
				}
				comes(t, a, b, k)
				b.again(t, home, k)
				if is := k.credential(home, k); is.By != b.self || is.Term != 1 || is.Epoch > 99 {
					t.Errorf("it is counted by %+v", is)
				}
			})
		}
	}
}

// Both nodes are at the end of what they count by, whatever had them be: the one that keeps the
// home there says who may help. Once its operator has, both begin anew.
func TestBothNodesCountAnewByTheOperatorsWord(t *testing.T) {
	t.Parallel()
	for _, short := range []int64{0, 1, 2, 3} {
		t.Run(fmt.Sprintf("%d before the end", short), func(t *testing.T) {
			t.Parallel()
			a, k := remote(t)
			at := store.Behind{Epoch: store.MostEpoch - 1 - short}
			must(t, k.rows.Heed(store.Credential{Home: home, Node: k.self, By: a.self, Epoch: at.Epoch}, a.key.Public(), true, nil))
			a.sees()
			for short := short; ; short-- {
				asks := a.opened(home)
				got := asks.place(question{node: k.self})
				a.over(asks.opening)
				if got.Is != placed {
					break
				}
				if short <= 0 {
					t.Fatal("it is given a place by an epoch after the last")
				}
				a.settle(t.Context())
			}
			if err := a.erases(t.Context(), seat{home, k.self}); err == nil || !strings.Contains(err.Error(), "`cyfr-hostd node rebind "+home+" "+a.self+"`") {
				t.Errorf("why it is not deleted: %v", err)
			}
			must(t, k.Rebind(t.Context(), home, a.self))
			a.again(t, home, k)
			if is := k.credential(home, k); is.By != a.self || is.Term != 1 || is.Epoch > 99 {
				t.Errorf("it is counted by %+v", is)
			}
		})
	}
}

// keepsake is the book of a node that shows what it has kept, and not what stands by the claim.
type keepsake struct {
	*places.Book
	shown [][]byte
}

func (k *keepsake) Handovers(context.Context, string) ([][]byte, error) { return k.shown, nil }

// A node had the home once and handed it to a fourth, which has kept what was signed for it. The
// home went on, came to that node again and left it, while the one that keeps its disks was away.
// Whoever of them speaks first once that is back, and whomever its operator named: what was signed
// long ago has the fourth get nothing of the home, and who has the home is heeded.
func TestAnOldHandoverIsOfNoUseWhoeverSpeaksFirst(t *testing.T) {
	t.Parallel()
	silent := func(*testing.T, *node, *node) {}
	leaves := func(t *testing.T, b, _ *node) { b.settle(t.Context()) }
	for what, one := range map[string]struct {
		// names is whether the operator named the node between, and early whether that spoke
		// while it had the home.
		names, early bool
		speaks       func(t *testing.T, b, c *node)
	}{
		"nobody has spoken yet":                     {speaks: silent},
		"it spoke while it had the home":            {speaks: silent, early: true},
		"the one that has the home spoke first":     {speaks: func(t *testing.T, b, c *node) { c.settle(t.Context()); b.settle(t.Context()) }},
		"it speaks once the home has left it":       {speaks: leaves},
		"so, and the operator had named it":         {speaks: leaves, names: true},
		"it is named, and nobody has spoken of yet": {speaks: silent, names: true},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			a, k := remote(t)
			b, c, d := begins(t, "b", 0), begins(t, "c", 0), begins(t, "d", 0)
			for _, one := range []*node{b, c, d} {
				trust(t, one, k)
			}
			old := signs(t, b, home, d.self, 2)
			goes(t, home, a, b)
			if one.names {
				must(t, k.Rebind(t.Context(), home, b.self))
			}
			if one.early {
				b.settle(t.Context())
			}
			goes(t, home, b, c)
			one.speaks(t, b, c)
			d.has(home)
			d.Book = &keepsake{d.book(), [][]byte{old}}
			d.sees()
			asks := d.opened(home)
			if got := asks.place(question{node: k.self}); got.Is == placed || k.credential(home, k).By == d.self {
				t.Errorf("it gets a place by what was signed two moves ago: %s, and the home is known by %+v", got.Is, k.credential(home, k))
			}
			d.over(asks.opening)
			d.settle(t.Context())
			defer k.passes()()
			if err := d.Forget(t.Context(), home); !k.isKept(home) {
				t.Errorf("it has had the home's disks deleted: %v", err)
			}
			c.settle(t.Context())
			is := k.credential(home, k)
			if (is.By != c.self) != one.names {
				t.Errorf("the one that has the home is not heeded: %+v", is)
			}
			if one.names && !is.Silent {
				t.Errorf("the one that the operator named has said no opening, and is taken to have: %+v", is)
			}
			// The operator names who has it, where they had named another.
			must(t, k.Rebind(t.Context(), home, c.self))
			c.sees()
			has := c.opened(home)
			has.is("who has the home", has.place(question{node: k.self}), placed, k)
			c.over(has.opening)
		})
	}
}

// unread has the homes not be read, once.
type unread struct {
	Rows
	was bool
}

func (r *unread) Homes() ([]store.Home, error) {
	if !r.was {
		r.was = true
		return nil, errors.New("the disk says no")
	}
	return r.Rows.Homes()
}

// A node cannot read what homes it has at the moment that it is to say which opening it has one
// by. It says nothing then, and says it the next time: that is not taken for a home that it has
// not, nor for an opening.
func TestWhatIsNotReadIsNotSaid(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	goes(t, home, a, b)
	b.settle(t.Context())
	old, err := b.Book.Handovers(t.Context(), home)
	must(t, err)
	taken(t, home, b, a)
	must(t, k.Rebind(t.Context(), home, a.self))
	was := k.credential(home, k)
	rows := &unread{Rows: a.Rows}
	a.Rows = rows
	for _, when := range []string{"it is not read", "it is"} {
		a.settle(t.Context())
		if err := k.rows.Whose(home, k.self, b.self, true, old); !errors.As(err, new(*store.Elses)) {
			t.Errorf("%s: what the node before was given counts: %v", when, err)
		}
		if is := k.credential(home, k); when == "it is not read" && (!rows.was || is != was || !a.credential(home, k).Live) || when == "it is" && (is.Silent || is.Opening != a.lastOf(home)) {
			t.Errorf("%s: it is %+v there, and %+v here", when, is, a.credential(home, k))
		}
	}
}

// A home is open, with something at K, and K goes away. The home goes on from b to c, and b has to
// do with it again since: it stands by for c, tries to take the home over, or is to have it again.
// How far the home has come at c is known to b by that, and is no opening of b's. K is back, and b
// speaks first: nothing of the home is to be known there by its word any more. Who has the home
// has it there all the same, and by nobody's `node rebind`.
func TestANodeThatWaitsForAHomeLocksNobodyOut(t *testing.T) {
	t.Parallel()
	row := store.Home{ID: home, Host: home + ".example", State: store.Standby, UIDCyfrd: 50_100, UIDTeller: 50_101, Folder: "/srv/again", Replicated: true}
	stands := func(t *testing.T, b, c *node) store.Stand {
		stand := store.Stand{ID: strings.Repeat("0", 32), Home: home, Host: row.Host, Primary: c.self, Node: b.self, State: store.StandbyStanding, Started: 1}
		must(t, b.rows.StandBy(row, false, nil, stand, c.key.Public()))
		return stand
	}
	hears := func(t *testing.T, b, c *node) {
		_, err := b.rows.Witness(home, store.Mark{Generation: c.lastOf(home)})
		must(t, err)
	}
	takes := func(t *testing.T, b, c *node) {
		stand := stands(t, b, c)
		hears(t, b, c)
		stand.State, stand.Pinned = store.StandbyTaking, "a-version"
		must(t, b.rows.MoveStand(stand))
	}
	comes := func(t *testing.T, b, c *node) store.Transfer {
		moving := row
		moving.State = store.Moving
		transfer := store.Transfer{ID: strings.Repeat("0", 32), Home: home, Host: row.Host, From: c.self, To: b.self, State: store.TransferPreparing, Started: 1}
		must(t, b.rows.Expect(moving, false, nil, transfer, c.key.Public()))
		return transfer
	}
	for what, does := range map[string]func(t *testing.T, b, c *node){
		"it has no part in it any more": func(*testing.T, *node, *node) {},
		"it stands by":                  func(t *testing.T, b, c *node) { stands(t, b, c); hears(t, b, c) },
		"it stands by, and has not heard how far the home has come": func(t *testing.T, b, c *node) { stands(t, b, c) },
		"it tries to take the home over":                            takes,
		"it did, and what it made is taken away": func(t *testing.T, b, c *node) {
			takes(t, b, c)
			must(t, b.rows.Move(home, store.Removed))
		},
		"it is to have the home again": func(t *testing.T, b, c *node) { comes(t, b, c) },
		"it was offered the home, which stays where it is": func(t *testing.T, b, c *node) {
			transfer := comes(t, b, c)
			hears(t, b, c)
			transfer.State, transfer.Predecessor = store.TransferHandedOff, c.lastOf(home)
			must(t, b.rows.MoveTransfer(transfer))
		},
	} {
		for by, first := range map[string]bool{"by its own word": false, "by the word of the one before": true} {
			t.Run(what+", and it is known "+by, func(t *testing.T) {
				t.Parallel()
				a, k := remote(t)
				b, c := begins(t, "b", 0), begins(t, "c", 0)
				trust(t, b, k)
				trust(t, c, k)
				if first {
					k.ends()
					goes(t, home, a, b)
				} else {
					goes(t, home, a, b)
					b.sees()
					asks := b.opened(home)
					asks.is("where it was", asks.place(question{node: k.self}), placed, k)
					k.ends()
					b.over(asks.opening)
				}
				goes(t, home, b, c)
				c.claims(home, c.lastOf(home)+3, "") // It was open there since.
				does(t, b, c)
				k.opens()
				b.settle(t.Context())
				c.sees()
				asks := c.opened(home)
				asks.is("where its disks are", asks.place(question{node: k.self}), placed, k)
				if is := k.credential(home, k); is.By != c.self || is.Opening != c.lastOf(home) {
					t.Errorf("it is known by %+v", is)
				}
				c.over(asks.opening)
				c.settle(t.Context())
				defer k.passes()()
				if err := c.Forget(t.Context(), home); err != nil || k.isKept(home) {
					t.Errorf("what it keeps there is not deleted: %v", err)
				}
			})
		}
	}
}

// A home comes back to a node that had it before. Until it is open there that node says nothing
// for it, and says which opening it has the home by as soon as it is: what it signed as it had it
// before is of no use from then on.
func TestAHomeThatComesBackIsSpokenForOnceItIsOpen(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b, c := begins(t, "b", 0), begins(t, "c", 0)
	trust(t, b, k)
	trust(t, c, k)
	goes(t, home, a, b)
	b.settle(t.Context())
	goes(t, home, b, c)
	old, err := c.Book.Handovers(t.Context(), home)
	must(t, err)
	trust(t, c, b)
	last := c.lastOf(home)
	c.claims(home, last, b.self)
	must(t, errors.Join(c.rows.Move(home, store.Moving), c.book().Passes(t.Context(), home, b.self, last)))
	b.has(home)
	must(t, errors.Join(b.rows.Move(home, store.Moving), b.book().Takes(t.Context(), home, c.self, last, true)))
	b.settle(t.Context())
	if is, owed := k.credential(home, k), b.credential(home, k); is.By != b.self || is.Opening >= last || !owed.Live {
		t.Errorf("while it is on its way it is known by %+v, and %+v is still to be said", is, owed)
	}
	b.claims(home, last+1, "")
	b.wasOpen(home)
	b.settle(t.Context())
	if is, owed := k.credential(home, k), b.credential(home, k); is.By != b.self || is.Opening != last+1 || owed.Live {
		t.Errorf("once it was open it is known by %+v, and %+v is still to be said", is, owed)
	}
	if err := k.rows.Whose(home, k.self, c.self, true, old); !errors.As(err, new(*store.Elses)) {
		t.Errorf("what it signed as it had it before counts: %v", err)
	}
}
