// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"crypto/ed25519"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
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

// remote is a node with a home that is closed, and keeps a disk at a node where another
// home keeps one too.
func remote(t *testing.T) (a, k *node) {
	t.Helper()
	a, all := pair(t, 1)
	k = all[0]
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
	asks("at once", errEnding)
	k.clock.goes(locusdir.GoneWithin - time.Second)
	asks("a second before", errEnding)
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
			must(t, errors.Join(k.locus.Give(home, strings.Repeat("0a", 32)), k.rows.Heed(c, public(t, k, c.By))))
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
		stays("another that is trusted, to one of its own", c, says(c, asksHandoff, ask{Epoch: epoch, To: d.self}), others)
		stays("the same, to itself", c, says(c, asksHandoff, ask{Epoch: epoch, To: c.self}), failed)
		stays("the same, to the one it is", c, says(c, asksHandoff, ask{Epoch: epoch, To: a.self}), done)
		stays("one that is not", stranger, says(stranger, asksForget, ask{Epoch: epoch}), "")
		stays("another, by the word of the one it is", c, says(a, asksForget, ask{Epoch: epoch}), "")
	}
	old := says(a, asksForget, ask{Epoch: was.Epoch})
	stays("what is old", a, old, behind)
	stays("what is of no epoch", a, says(a, asksForget, ask{}), failed)
	stays("what is of one that there is none of", a, says(a, asksForget, ask{Epoch: 1 << 60}), failed)
	stays("to a node that is none", a, says(a, asksHandoff, ask{Epoch: was.Epoch + 1, To: "nobody"}), failed)
	stays("to the node itself", a, says(a, asksHandoff, ask{Epoch: was.Epoch + 1, To: k.self}), failed)
	stays("to one that it does not trust", a, says(a, asksHandoff, ask{Epoch: was.Epoch + 1, To: stranger.self}), failed)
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

// goes has the home be the node to's by a transfer that is done, as the two write that
// down, and by its claim.
func goes(t *testing.T, home string, from, to *node) {
	t.Helper()
	all, err := from.rows.Homes()
	must(t, err)
	row := store.Transfer{ID: fmt.Sprintf("%032x", time.Now().UnixNano()), Home: home, Host: home + ".example", From: from.self, To: to.self, State: store.TransferDone, Started: 1}
	for _, one := range all {
		if one.ID == home {
			must(t, errors.Join(from.rows.Delete(home), from.rows.Remove(home)))
		}
	}
	var at []string
	known, err := from.rows.Credentials()
	must(t, err)
	for _, c := range known {
		if c.Home == home && c.By == from.self {
			at = append(at, c.Node)
		}
	}
	to.has(home)
	to.owns(home, to.self)
	must(t, errors.Join(from.rows.AddTransfer(row), to.rows.AddTransfer(row), to.rows.Inherit(home, to.self, at)))
}

// A home that went to another node is that one's to place where it keeps something, once
// the node that it left has said so, and that one has it deleted there too.
func TestAHomeThatWentToAnotherNodeKeepsItsDisks(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, a, b)
	trust(t, b, k)
	b.sees()
	goes(t, home, a, b)
	asks := b.opened(home)
	asks.is("before it is handed on", asks.place(question{node: k.self}), unavailable, nil)
	// The node that keeps it is away for a while, and nobody waits for that.
	k.ends()
	a.settle(t.Context())
	a.settle(t.Context())
	if lines(a.log.String(), "does not know yet that a home is another node's") != 1 || a.credential(home, k).Home == "" {
		t.Errorf("it is given up, or that is not said once\n%s", a.log)
	}
	// By the next cyfr-hostd as well.
	a.ends()
	a.opens()
	k.opens()
	before := k.credential(home, k)
	a.settle(t.Context())
	if is := k.credential(home, k); is.By != b.self || is.Epoch <= before.Epoch || is.Live {
		t.Errorf("it is written down as %+v, after %+v", is, before)
	}
	if got := a.credential(home, k); got.Home != "" {
		t.Errorf("it is owed still: %+v", got)
	}
	b.sees()
	asks.is("where its disk is", asks.place(question{node: k.self}), placed, k)
	if !k.isKept(home) {
		t.Error("what it keeps went")
	}
	// Nothing that the node it left says is heeded any more, of any epoch.
	now := k.credential(home, k)
	for _, kind := range []string{asksRevoke, asksForget, asksHandoff, asksProvision} {
		text, err := a.says(k.self, kind, home, ask{Once: "x", Epoch: now.Epoch + 5, To: a.self, Secret: control.Secret(strings.Repeat("0a", 32)), Memory: gib, Processors: 1})
		must(t, err)
		if is, err := a.sent(k, text); err != nil || kind != asksRevoke && kind != asksHandoff && is.Is != others || k.credential(home, k) != now || k.knows(home) == "" {
			t.Errorf("%s: it is answered %+v, %v", kind, is, err)
		}
	}
	// The one that has it by now has it deleted, once the home is removed there.
	b.over(asks.opening)
	b.settle(t.Context())
	defer k.passes()()
	must(t, a.Forget(t.Context(), home))
	if !k.isKept(home) {
		t.Error("the node it left deleted it")
	}
	must(t, b.Forget(t.Context(), home))
	if k.isKept(home) {
		t.Error("it is kept still")
	}
}

// Two moves in a row, of which the node that keeps the disks hears late and in the wrong
// order: it is told whose the home is, by its claim, and not whose it was.
func TestAHomeThatWentOnIsTheLastNodesInTheEnd(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b, c := begins(t, "b", 0), begins(t, "c", 0)
	trust(t, b, k)
	trust(t, c, k)
	goes(t, home, a, b)
	goes(t, home, b, c)
	b.settle(t.Context())
	if is := k.credential(home, k); is.By != a.self {
		t.Errorf("it is %+v by the word of one that it was not", is)
	}
	a.settle(t.Context())
	if is := k.credential(home, k); is.By != c.self {
		t.Errorf("it is %+v", is)
	}
	// It is not asked at every turn, and is once it is time.
	b.settle(t.Context())
	if b.credential(home, k).Home == "" {
		t.Error("it is asked again at once")
	}
	b.clock.goes(handsAgain)
	b.settle(t.Context())
	if is := k.credential(home, k); is.By != c.self || b.credential(home, k).Home != "" {
		t.Errorf("it is %+v, or is owed still", is)
	}
	// It comes back, and is the first one's again.
	trust(t, a, k)
	goes(t, home, c, a)
	c.settle(t.Context())
	a.sees()
	asks := a.opened(home)
	asks.is("it is back", asks.place(question{node: k.self}), placed, k)
	a.settle(t.Context())
	if k.knows(home) == "" {
		t.Error("a home that is back is handed on again")
	}
}

// A home went to another node, and is this one's again since that was lost: a transfer that
// once was says nothing. What it keeps at a third is this one's to have deleted as it removes
// the home, and is handed to nobody meanwhile.
func TestAHomeThatWasTakenBackIsRemovedWhereverItKeepsSomething(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	goes(t, home, a, b)
	a.settle(t.Context())
	must(t, k.Rebind(t.Context(), home, a.self))
	a.has(home)
	a.owns(home, a.self)
	a.sees()
	asks := a.opened(home)
	asks.is("it is back", asks.place(question{node: k.self}), placed, k)
	a.over(asks.opening)
	a.settle(t.Context())
	// As it is while it is removed.
	must(t, a.rows.Delete(home))
	a.settle(t.Context())
	if is := k.credential(home, k); is.By != a.self || a.credential(home, k).Home == "" {
		t.Fatalf("it is handed on: %+v", is)
	}
	k.ends()
	if err := a.Forget(t.Context(), home); err == nil || !strings.Contains(err.Error(), k.self) {
		t.Errorf("the node does not answer, and is not named: %v", err)
	}
	k.opens()
	defer k.passes()()
	must(t, a.Forget(t.Context(), home))
	if k.isKept(home) {
		t.Error("it is kept still")
	}
}

// Whose a home is by now is not known: no node is told anything of it before it is.
func TestNoHomeIsHandedOnWithoutItsClaim(t *testing.T) {
	t.Parallel()
	a, k := remote(t)
	b := begins(t, "b", 0)
	trust(t, b, k)
	goes(t, home, a, b)
	for what, change := range map[string]func(*claims){
		"it does not answer": func(c *claims) { c.fails = errors.New("the storage is silent") },
		"it is nobody's":     func(c *claims) { c.of[home] = "" },
		"it is this node's":  func(c *claims) { c.of[home] = a.self },
	} {
		c := a.claims()
		c.mu.Lock()
		change(c)
		c.mu.Unlock()
		a.settle(t.Context())
		if is := k.credential(home, k); is.By != a.self || a.credential(home, k).Home == "" {
			t.Errorf("%s: it is handed on: %+v", what, is)
		}
		c.mu.Lock()
		c.fails = nil
		c.mu.Unlock()
	}
	a.owns(home, b.self)
	a.settle(t.Context())
	if is := k.credential(home, k); is.By != b.self {
		t.Errorf("it is not handed on: %+v", is)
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
	if k.knows(home) != string(mine.Secret) || !k.isKept(home) || a.credential(home, k).Home != "" {
		t.Error("it is not known by its own opening, lost what it keeps, or is owed still")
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
	live := k.credential(home, k)
	began := time.Now()
	must(t, k.Rebind(t.Context(), home, b.self))
	if took := time.Since(began); took < locusdir.GoneWithin-100*time.Millisecond {
		t.Errorf("it took %s, and its Locus has longer to end what it had", took)
	}
	if is := k.credential(home, k); is.By != b.self || is.Live || is.Epoch <= live.Epoch || k.knows(home) != "" || !k.isKept(home) {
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
