// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/places"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// The home's own node is lost, and the one that stood by has the home, with the
// keyring that its teller kept last. The first comes back, and has it never again.
func TestAHomeIsTakenOverByTheNodeThatStoodBy(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	var mu sync.Mutex
	var said [][]byte
	bucket.Sees(func(key string, text []byte) {
		if mu.Lock(); strings.HasPrefix(key, saidAt) {
			said = append(said, bytes.Clone(text))
		}
		mu.Unlock()
	})
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	// It is said by the claim of a home that is closed, and by that of each opening.
	if claim := claimOf(t, bucket, home); claim.Standby != b.key.ID() || claim.Owner != a.key.ID() || claim.Open {
		t.Errorf("its claim is %+v", claim)
	}
	keeps(t, a, b, home)
	was := a.is()
	if claim := claimOf(t, bucket, home); claim.Standby != b.key.ID() || !claim.Open || claim.Generation != was.Generation {
		t.Errorf("open, its claim is %+v", claim)
	}
	hearsOf(t, a, b, home, was.Generation)
	keeps(t, a, b, home)
	// What the teller keeps changes while the home is open.
	before := a.keyring(home)
	if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it has the other secret", func() bool { return b.keyring(home) == a.keyring(home) && b.keyring(home) != before }, a, b)
	keeps(t, a, b, home)
	if _, err := b.asks(); err == nil || b.state(home) != store.Standby {
		t.Errorf("it is opened where it is on standby: %v", err)
	}
	if err := b.Node.Open(t.Context(), home); err == nil {
		t.Error("its operator opens it where it is on standby")
	}

	a.stops()
	b.stands(bucket, home, 0)
	b.tries(bucket, home, "at once", "may be at work on the home still", "and has to for 20s", "Ask again in")
	// To the very moment: whatever this machine is at meanwhile takes no time.
	b.time.holds()
	last := b.listed(home).Stood
	eventually(t, "it has looked since", func() bool {
		before := last
		time.Sleep(3 * b.Looks)
		last = b.listed(home).Stood
		return last == before
	}, b)
	b.time.passes(SilentFor - time.Second - last)
	b.tries(bucket, home, "a second too early", "has stood unchanged for 19s", "Ask again in 1s")
	b.time.passes(time.Second)
	claimed := claimOf(t, bucket, home)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatalf("it is not taken over: %v\n%s", err, b.log)
	}
	is := b.is()
	if is.Home != home || is.Generation <= claimed.Generation || is.Teller.Keyring != b.keyring(home) || is.Teller.Keyring == before || is.Teller.Floor != is.Generation {
		t.Errorf("it is %+v with %+v, after %+v", is, is.Teller, claimed)
	}
	if claim := claimOf(t, bucket, home); claim.Owner != b.key.ID() || claim.Standby != "" || !claim.Open || claim.Generation != is.Generation {
		t.Errorf("its claim is %+v", claim)
	}
	if row := b.stand(home); row.State != store.StandbyTaken || b.state(home) != store.Open {
		t.Errorf("it is %s, by %+v", b.state(home), row)
	}
	if left, err := os.ReadDir(filepath.Join(b.root, "homes", home)); err != nil || len(left) != 3 {
		t.Errorf("it has %v, %v", left, err)
	}
	if left := lettersIn(bucket); len(left) != 0 {
		t.Errorf("there is %q still", left)
	}
	if err := b.Standbys.TakeOver(t.Context(), home); !errors.Is(err, ErrNone) {
		t.Errorf("it is taken over twice: %v", err)
	}

	// The first is there again, and is told as it opens the home.
	a.starts()
	if err := a.Node.Open(t.Context(), home); err == nil || !strings.Contains(err.Error(), "76") {
		t.Errorf("it opens where it was: %v", err)
	}
	eventually(t, "it knows", func() bool { return a.stand(home).State == store.StandbyTaken }, a)
	if why := a.listed(home).Why; !strings.Contains(why, "took the home over") {
		t.Errorf("it is over since %q", why)
	}
	if claim := claimOf(t, bucket, home); claim.Owner != b.key.ID() {
		t.Errorf("its claim is %+v", claim)
	}
	if err := a.Node.Remove(t.Context(), home); err != nil {
		t.Errorf("what was left there is not taken away: %v", err)
	}
	a.gone(home)
	if again := b.is(); again.Activation != is.Activation {
		t.Errorf("it is %+v, and was %+v", again, is)
	}

	// The secret was nowhere but with a teller.
	secret, err := os.ReadFile(filepath.Join(b.root, "homes", home, "teller", "keyring.json"))
	if err != nil || !strings.HasPrefix(string(secret), fakehome.SecretBegins) {
		t.Fatalf("it keeps %q, %v", secret, err)
	}
	b.stops()
	a.stops()
	mu.Lock()
	defer mu.Unlock()
	for _, one := range said {
		if bytes.Contains(one, []byte(fakehome.SecretBegins)) {
			t.Errorf("it was said: %s", one)
		}
	}
	for _, one := range []*side{a, b} {
		if text := one.log.String(); strings.Contains(text, fakehome.SecretBegins) || strings.Contains(text, "ciphertext") {
			t.Errorf("it wrote down\n%s", text)
		}
		err := filepath.WalkDir(one.root, func(path string, entry fs.DirEntry, err error) error {
			if err != nil || !entry.Type().IsRegular() || filepath.Base(path) == "fakehome" || filepath.Base(path) == "keyring.json" {
				return err
			}
			text, err := os.ReadFile(path)
			if bytes.Contains(text, []byte(fakehome.SecretBegins)) || bytes.Contains(text, []byte("ciphertext")) {
				t.Errorf("%s has it", path)
			}
			return err
		})
		if err != nil {
			t.Error(err)
		}
	}
	if len(said) < 6 {
		t.Errorf("%d things were said", len(said))
	}
}

// The usual time is the 15 seconds that a home goes on for without its claim, and
// 5 more, where nobody says otherwise.
func TestAClaimHasToStandForTwentySeconds(t *testing.T) {
	t.Parallel()
	_, a, _, _ := two(t)
	if SilentFor != 20*time.Second || a.Silent != SilentFor {
		t.Errorf("it has to stand for %s, and for %s", SilentFor, a.Silent)
	}
	began := time.Now()
	at := func(s int) time.Time { return began.Add(time.Duration(s) * time.Second) }
	var w watch
	for i, one := range []struct {
		version         string
		began, answered int
		stood           int
	}{
		// What a look took is not counted, whichever look it is.
		// Nor does what is not there stand, from the first look on.
		{"", 0, 1, 0}, {"", 40, 41, 0},
		{"one", 50, 53, 0}, {"one", 75, 76, 22}, {"", 77, 78, 0},
		{"one", 0, 3, 0}, {"one", 5, 9, 2}, {"one", 23, 30, 20},
		// Another version begins anew, and so does one that was there before.
		{"two", 31, 32, 0}, {"two", 52, 53, 20}, {"one", 54, 55, 0}, {"", 80, 81, 0},
	} {
		w.sees(one.version, at(one.began), at(one.answered))
		if stood := w.stood(); stood != time.Duration(one.stood)*time.Second {
			t.Errorf("after look %d it has stood for %s", i, stood)
		}
	}
}

// Each thing that has to be so, with all others so.
func TestAHomeIsNotTakenOverUnlessAllIsAsItHasToBe(t *testing.T) {
	t.Parallel()
	names := func(change func(*replica.Claim)) func(*testing.T, *sides) {
		return func(t *testing.T, s *sides) { changes(t, s.bucket, s.home, change) }
	}
	for what, one := range map[string]struct {
		is   func(*testing.T, *sides)
		says string
	}{
		"the node was started again": {func(t *testing.T, s *sides) { s.b.again() }, "since this node began to watch"},
		"the claim was written anew": {names(func(*replica.Claim) {}), "may be at work on the home still"},
		"it was handed to another":   {names(func(c *replica.Claim) { c.OfferedTo = strings.Repeat("0", 32) }), "does not name this node"},
		"it was handed to this one": {func(t *testing.T, s *sides) {
			changes(t, s.bucket, s.home, func(c *replica.Claim) { c.OfferedTo = s.b.key.ID() })
		}, "does not name this node"},
		"it is removed":                         {names(func(c *replica.Claim) { c.Retired, c.Open = true, false }), "does not name this node"},
		"nobody stands by":                      {names(func(c *replica.Claim) { c.Standby = "" }), "does not name this node"},
		"another stands by":                     {names(func(c *replica.Claim) { c.Standby = strings.Repeat("0", 32) }), "does not name this node"},
		"another has it":                        {names(func(c *replica.Claim) { c.Owner = strings.Repeat("0", 32) }), "does not name this node"},
		"there is no copy of it":                {names(func(c *replica.Claim) { c.Base, c.At, c.Runs = nil, nil, []replica.Run{} }), "is in the object storage yet"},
		"it is new, and there is no copy of it": {names(func(c *replica.Claim) { c.Base, c.At, c.Runs, c.Fresh = nil, nil, []replica.Run{}, true }), "is in the object storage yet"},
		"the claim was put back": {func(t *testing.T, s *sides) {
			old := bytes.Clone(s.bucket.Get(claimKey(s.home)))
			s.a.starts()
			hearsOf(t, s.a, s.b, s.home, s.a.is().Generation)
			s.a.stops()
			s.bucket.Put(claimKey(s.home), old)
		}, replica.ErrPutBack.Error()},
		"what the teller keeps was changed here": {func(t *testing.T, s *sides) {
			if err := fakehome.Rotates(filepath.Join(s.b.root, "homes", s.home, "teller")); err != nil {
				t.Fatal(err)
			}
		}, "were changed on this machine"},
		"what was said last is not to be had": {func(t *testing.T, s *sides) {
			holds(s.bucket, func(method, key string, _ []byte) bool {
				return method == http.MethodGet && strings.HasSuffix(key, "/"+current)
			})
		}, "what the home's teller kept last is not known"},
		"what was said last is gone": {func(t *testing.T, s *sides) {
			if err := s.b.box.Delete(t.Context(), s.b.stand(s.home).ID, current); err != nil {
				t.Fatal(err)
			}
		}, "is not in the object storage any more"},
		"it was opened since": {names(func(c *replica.Claim) { c.Generation++ }), "was opened by"},
		"the storage is silent": {func(t *testing.T, s *sides) {
			holds(s.bucket, func(_, key string, _ []byte) bool { return strings.HasSuffix(key, "/claim") })
		}, "is not known"},
		"a restore is declared of it here": {func(t *testing.T, s *sides) {
			plants(t, filepath.Join(s.b.root, "homes", s.home, "home", "declared"), "")
		}, "a restore of this home is declared"},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			a.stops()
			b.stands(bucket, home, SilentFor)
			one.is(t, &sides{bucket, a, b, home})
			// Of a claim that is another, the time that it has to stand is over too, but
			// where that is what is asked for.
			if !strings.Contains(one.says, "watch") && !strings.Contains(one.says, "at work") && !strings.Contains(one.says, "known") {
				if claim := claimOf(t, bucket, home); claim.Owner == b.key.ID() {
					t.Fatalf("it is there by %+v", claim)
				}
				b.stands(bucket, home, SilentFor)
			}
			b.tries(bucket, home, what, one.says)
			// One that began, and was refused by the home itself, may be gone on with.
			want := store.StandbyStanding
			if strings.Contains(what, "restore") {
				want = store.StandbyTaking
			}
			if stand := b.stand(home); stand.State != want {
				t.Errorf("it is %+v", stand)
			}
		})
	}
}

// What the teller kept last has not come: nothing at all, or not the last of it.
func TestAHomeIsNotTakenOverWithoutWhatItsTellerKeptLast(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	free := holds(bucket, puts(bundle))
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it stands by", func() bool { return b.stand(home).Covers > 0 }, a, b)
	b.stands(bucket, home, SilentFor)
	b.tries(bucket, home, "with nothing", "has nothing yet of what the home's teller keeps")
	free()
	keeps(t, a, b, home)
	first := b.keyring(home)
	free = holds(bucket, puts(bundle))
	was := a.is()
	if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it knows that there is more", func() bool {
		row := b.stand(home)
		return row.Now == a.stand(home).Now && row.Now.Generation == was.Generation && !row.Current()
	}, a, b)
	a.stops()
	b.stands(bucket, home, SilentFor)
	b.tries(bucket, home, "with the one before", "kept something else since")
	if b.keyring(home) != first {
		t.Error("what it had is not there any more")
	}
	// It is once the other node is there again, and sends it.
	free()
	a.starts()
	keeps(t, a, b, home)
	a.stops()
	b.stands(bucket, home, SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Error(err)
	}
}

// A setup link is made of a home that is closed: its claim is of a later opening,
// of which its teller heard nothing. The node that stands by is told that it has all
// there is still.
func TestAHomeIsTakenOverAfterASetupLinkWasMade(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	for range 2 {
		if _, err := a.SetupLink(t.Context(), home); err != nil {
			t.Fatal(err)
		}
	}
	claim := claimOf(t, bucket, home)
	if claim.Standby != b.key.ID() {
		t.Errorf("its claim is %+v", claim)
	}
	eventually(t, "it knows of the last opening", func() bool { return b.stand(home).Covers == claim.Generation }, a, b)
	if row := b.stand(home); row.Holds.Generation >= claim.Generation || !row.Current() {
		t.Errorf("it is %+v", row)
	}
	a.stops()
	b.stands(bucket, home, SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Error(err)
	}
}

// Each node has a Locus of its own. A home that is taken over is known to that of the
// node it is on, by a credential of the opening there, for as long as it is open.
func TestAHomeThatIsTakenOverIsKnownToItsNodesLocus(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	knows := func(s *side) bool {
		_, err := os.Lstat(filepath.Join(s.root, "locus", "homes", home+".json"))
		return err == nil
	}
	for one, at := range map[*side]string{a: "first.example", b: "second.example"} {
		one.stops()
		locus := &locusdir.Locus{At: at, Folder: filepath.Join(one.root, "locus"), Log: slog.New(slog.NewJSONHandler(one.log, nil))}
		if err := locus.Make(); err != nil {
			t.Fatal(err)
		}
		one.host.Locus = locus
		one.starts()
	}
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	keeps(t, a, b, home)
	was := a.is()
	if was.Locus != "first.example:4200" || !knows(a) || knows(b) {
		t.Errorf("at the first it is told of %q; the first's Locus knows it: %t, the second's: %t", was.Locus, knows(a), knows(b))
	}
	hearsOf(t, a, b, home, was.Generation)
	a.stops()
	if knows(a) || knows(b) {
		t.Errorf("closed, the first's Locus knows it: %t, the second's: %t", knows(a), knows(b))
	}
	b.stands(bucket, home, SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if is := b.is(); is.Locus != "second.example:4200" || is.Builds != "second.example:4100" || !knows(b) || knows(a) {
		t.Errorf("taken over it is told of %q; the second's Locus knows it: %t, the first's: %t", is.Locus, knows(b), knows(a))
	}
	if err := b.Node.Close(t.Context(), home); err != nil || knows(b) {
		t.Errorf("it has closed, %v, and its Locus knows it: %t", err, knows(b))
	}
}

// The disks that a home's people have on the node that stands by are theirs all the while,
// whatever is begun there anew: the home has them there once it is taken over, and is
// without them where it is removed then; and they stay there where nobody stands by any
// more.
func TestTheDisksOnTheNodeThatStandsByStay(t *testing.T) {
	t.Parallel()
	for what, ends := range map[string]func(*testing.T, *sides){
		"it is taken over": func(t *testing.T, s *sides) {
			s.a.stops()
			s.b.stands(s.bucket, s.home, SilentFor)
			if err := s.b.Standbys.TakeOver(t.Context(), s.home); err != nil {
				t.Fatal(err)
			}
			s.b.is()
		},
		"it is cleared where the home is": func(t *testing.T, s *sides) {
			if err := s.a.Clear(t.Context(), s.home); err != nil {
				t.Error(err)
			}
			clears(t, s)
		},
		"it is cleared where it is on standby": func(t *testing.T, s *sides) {
			if err := s.b.Clear(t.Context(), s.home); err != nil {
				t.Error(err)
			}
			clears(t, s)
		},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			b.stops()
			locus := &locusdir.Locus{At: "second.example", Folder: filepath.Join(b.root, "locus"), Log: slog.New(slog.NewJSONHandler(b.log, nil))}
			disk := filepath.Join(b.root, "locus", "private", "kept", home, strings.Repeat("0a", 32), "note")
			if err := errors.Join(locus.Make(), os.MkdirAll(filepath.Dir(disk), 0o700), os.WriteFile(disk, []byte("kept"), 0o600)); err != nil {
				t.Fatal(err)
			}
			b.host.Locus = locus
			b.starts()
			// The home's own node has it run there.
			secret := strings.Repeat("0a", 32)
			if err := errors.Join(b.rows.Heed(store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 1, Live: true}, a.key.Public(), false, nil), locus.Give(home, secret)); err != nil {
				t.Fatal(err)
			}
			has := func(when string) {
				t.Helper()
				if text, err := os.ReadFile(disk); err != nil || string(text) != "kept" {
					t.Errorf("%s: the disk is %q, %v", when, text, err)
				}
				is := b.stand(home).State
				own := is == store.StandbyTaking || is == store.StandbyTaken
				if text, err := os.ReadFile(filepath.Join(b.root, "locus", "homes", home+".json")); err != nil || strings.Contains(string(text), secret) == own {
					t.Errorf("%s: its Locus knows it by %q, %v", when, text, err)
				}
			}
			// Until something of its teller has come, all of it is made anew by each node.
			free := holds(bucket, puts(bundle))
			if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
				t.Fatal(err)
			}
			eventually(t, "it stands by", func() bool { return b.stand(home).KID != "" }, a, b)
			has("as it stands by")
			b.again()
			eventually(t, "it stands by again", func() bool { return b.stand(home).Covers > 0 }, a, b)
			free()
			keeps(t, a, b, home)
			has("once it has what the teller keeps")
			ends(t, &sides{bucket, a, b, home})
			has("then")
			if b.state(home) != store.Open {
				return
			}
			if b.is().Locus == "" {
				t.Error("it is taken over, and has no Locus where its people's disks are")
			}
			if err := b.Node.Remove(t.Context(), home); err != nil {
				t.Error(err)
			}
			if _, err := os.Lstat(disk); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("once the home is removed the disk is there still: %v", err)
			}
		})
	}
}

// A home is taken over, and does not open: as many as may be are open here. What its own node
// had it be known by to the Locus here is gone all the same, from the step on by which the home
// is this node's. So what that node withdraws then has ended, and is told so. Where it does not
// go the home is not taken over, and is that node's still, with what it runs here.
func TestWhatRunsHereForAHomesOwnNodeEndsAsTheHomeIsTakenOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	b.stops()
	locus := &locusdir.Locus{At: "second.example", Folder: filepath.Join(b.root, "locus"), Log: slog.New(slog.NewJSONHandler(b.log, nil))}
	if err := locus.Make(); err != nil {
		t.Fatal(err)
	}
	b.host.Locus = locus
	b.change = func(c *homes.Config, _ *Config) { c.MostOpen = 0 }
	b.starts()
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	keeps(t, a, b, home)
	is := store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 1, Live: true}
	secret := strings.Repeat("0a", 32)
	if err := errors.Join(b.rows.Heed(is, a.key.Public(), false, nil), b.rows.While(is, func() error { return locus.Give(home, secret) })); err != nil {
		t.Fatal(err)
	}
	known := func(when string, want bool) {
		t.Helper()
		text, err := os.ReadFile(filepath.Join(b.root, "locus", "homes", home+".json"))
		if err != nil && !errors.Is(err, fs.ErrNotExist) || strings.Contains(string(text), secret) != want {
			t.Errorf("%s: its Locus knows it by %q, %v", when, text, err)
		}
		if got, _, err := b.rows.Known(home, b.key.ID()); err != nil || got.Live != want {
			t.Errorf("%s: it is written down as %+v, %v", when, got, err)
		}
	}
	a.stops()
	b.stands(bucket, home, SilentFor)
	b.rows.Unknown = func(string) error { return errors.New("the disk says no") }
	b.tries(bucket, home, "what it is known by does not go", "the disk says no")
	if is := b.stand(home).State; is != store.StandbyStanding {
		t.Errorf("it is %s", is)
	}
	known("it is not taken over", true)
	b.rows.Unknown = locus.Take
	b.tries(bucket, home, "it does not open", "as many homes are open")
	if is := b.stand(home).State; is != store.StandbyTaking {
		t.Errorf("it is %s", is)
	}
	known("it is taken over, and does not open", false)
	// What the other says of it from then on is nothing here.
	is.Epoch, is.Live = 2, false
	if err := b.rows.Heed(is, a.key.Public(), false, nil); !errors.Is(err, store.ErrOwn) {
		t.Errorf("what is withdrawn: %v", err)
	}
	known("it is withdrawn", false)
}

// No node stands by for a home with what is kept there by another's word, or by nobody's that
// is known. The home's own node is told, and what is kept stays.
func TestANodeDoesNotStandByWithTheDisksOfAnother(t *testing.T) {
	t.Parallel()
	for what, by := range map[string]bool{"a third node's": true, "nobody's": false} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			b.stops()
			locus := &locusdir.Locus{At: "second.example", Folder: filepath.Join(b.root, "locus"), Log: slog.New(slog.NewJSONHandler(b.log, nil))}
			disk := filepath.Join(b.root, "locus", "private", "kept", home, strings.Repeat("0a", 32))
			if err := errors.Join(locus.Make(), os.MkdirAll(disk, 0o700)); err != nil {
				t.Fatal(err)
			}
			b.host.Locus = locus
			b.starts()
			whose := "nothing says whose it is"
			if by {
				c := at(t, bucket)
				trusts(t, b, c)
				whose = "by the word of the node " + c.key.ID()
				if err := b.rows.Heed(store.Credential{Home: home, Node: b.key.ID(), By: c.key.ID(), Epoch: 1}, c.key.Public(), false, nil); err != nil {
					t.Fatal(err)
				}
			}
			if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
				t.Fatal(err)
			}
			eventually(t, "it is over", func() bool { return a.stand(home).State == store.StandbyCleared && len(lettersIn(bucket)) == 0 }, a, b)
			if why := a.listed(home).Why; !strings.Contains(why, whose) || !strings.Contains(why, "node rebind "+home) {
				t.Errorf("it is over since %q", why)
			}
			b.gone(home)
			if _, err := os.Lstat(disk); err != nil {
				t.Errorf("what is kept there: %v", err)
			}
		})
	}
}

// The first node is back after its home was taken over, and what is left there is removed, of
// which not all goes at first. Until it has, the home is not placed there.
func TestNoHomeIsPlacedWhereWhatItLeftIsStillToGo(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	a.stops()
	b.stands(bucket, home, SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	free := make(chan struct{})
	a.change = func(config *homes.Config, _ *Config) { config.Rows = stuck{config.Rows, free} }
	a.starts()
	eventually(t, "it knows", func() bool { return a.stand(home).State == store.StandbyTaken }, a)
	places := func() error {
		return a.rows.Heed(store.Credential{Home: home, Node: a.key.ID(), By: b.key.ID(), Epoch: 1, Live: true}, b.key.Public(), false, nil)
	}
	for _, when := range []string{"before", "once it has begun"} {
		if err := places(); !errors.Is(err, store.ErrOwn) {
			t.Errorf("%s: it is placed there: %v", when, err)
		}
		if err := a.Node.Remove(t.Context(), home); err == nil || !strings.Contains(err.Error(), "the disk says no") {
			t.Fatalf("%s: it is removed: %v", when, err)
		}
	}
	close(free)
	if err := a.Node.Remove(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if err := places(); err != nil {
		t.Errorf("all of it is gone, and it is not placed there: %v", err)
	}
}

// stuck does not have the row of a home be gone, before it is told to.
type stuck struct {
	homes.Rows
	until chan struct{}
}

func (s stuck) Remove(id string) error {
	select {
	case <-s.until:
		return s.Rows.Remove(id)
	default:
		return errors.New("the disk says no")
	}
}

// signs is what the page has of the nodes that signed the home over, as a node reads it.
func (s *side) signs(home string) (from []string) {
	s.Helper()
	shown, err := s.book.Handovers(s.Context(), home)
	if err != nil {
		s.Fatal(err)
	}
	for _, text := range shown {
		is, err := identity.Says(text)
		if err != nil {
			s.Fatal(err)
		}
		from = append(from, is.From+" to "+is.To)
	}
	return from
}

// groupAs is the storage as another node has it, by what one has.
func groupAs(s *side, node string) *replica.Group {
	its := s.host.Group.(*replica.Group)
	return &replica.Group{Storage: its.Storage, Prefix: its.Prefix, Node: node, Log: its.Log}
}

// none is a hostd.db in which nothing is written down.
type none struct{ places.Rows }

func (none) Credentials() ([]store.Credential, error) { return nil, nil }

// keptAt are the nodes at which the home may keep something, as this one has it.
func (s *side) keptAt(home string) (nodes []string) {
	s.Helper()
	all, err := s.rows.Credentials()
	if err != nil {
		s.Fatal(err)
	}
	for _, one := range all {
		if one.Home == home && one.By == s.key.ID() {
			nodes = append(nodes, one.Node)
		}
	}
	return nodes
}

// The node that takes a home over knows from the storage where it keeps something, also what
// came to that since it stands by, and also where the first is gone for good. The first signs
// the home over once it is back, whenever that is, and whoever has the home by then.
func TestTheNodeThatTakesAHomeOverKnowsWhereItKeepsSomething(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	c := at(t, bucket)
	trusts(t, b, c)
	one, two := strings.Repeat("1", 32), strings.Repeat("2", 32)
	page := func() string { return string(bucket.Get("group/places/" + home)) }
	was := page()
	if was == "" {
		t.Fatal("nothing stands beside its claim as another node stands by")
	}
	// What is written down here alone comes to stand there by itself, and what is added
	// for a place before that is.
	if err := a.rows.Inherit(home, a.key.ID(), []string{one}); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it stands there", func() bool { return page() != was }, a)
	if err := a.book.Adds(t.Context(), home, two); err != nil {
		t.Fatal(err)
	}
	a.stops()
	b.stands(bucket, home, SilentFor)
	free := holds(bucket, func(method, key string, _ []byte) bool {
		return method == http.MethodPut && strings.HasPrefix(key, "places/")
	})
	if err := b.Standbys.TakeOver(t.Context(), home); err == nil || !strings.Contains(err.Error(), "where it keeps something") {
		t.Errorf("it is taken over, and where it keeps something is not known: %v", err)
	}
	if b.stand(home).State != store.StandbyTaking {
		t.Errorf("it is %+v", b.stand(home))
	}
	free()
	eventually(t, "it is taken over", func() bool { return b.stand(home).State == store.StandbyTaken }, b)
	if got := b.keptAt(home); !slices.Equal(got, []string{one, two}) {
		t.Errorf("it knows of %v", got)
	}
	// What the first was still to add is not written.
	if err := (&places.Book{Key: a.key, Group: groupAs(b, a.key.ID()), Rows: none{}, Log: slog.New(slog.DiscardHandler)}).Adds(t.Context(), home, strings.Repeat("3", 32)); !errors.Is(err, replica.ErrElsewhere) {
		t.Errorf("the first adds something: %v", err)
	}
	if from := b.signs(home); len(from) != 0 {
		t.Errorf("it is signed over by %q", from)
	}
	// It goes on to a third before the first is back.
	if err := b.Appoint(t.Context(), home, c.key.ID()); err != nil {
		t.Fatal(err)
	}
	keeps(t, b, c, home)
	b.stops()
	c.stands(bucket, home, SilentFor)
	if err := c.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	a.starts()
	b.starts()
	eventually(t, "each knows", func() bool {
		return a.stand(home).State == store.StandbyTaken && b.stand(home).State == store.StandbyTaken
	}, a, b)
	from := c.signs(home)
	slices.Sort(from)
	want := []string{a.key.ID() + " to " + b.key.ID(), b.key.ID() + " to " + c.key.ID()}
	slices.Sort(want)
	if !slices.Equal(from, want) {
		t.Errorf("it is signed over by %q", from)
	}
	if got := c.keptAt(home); !slices.Equal(got, []string{one, two}) {
		t.Errorf("the last knows of %v", got)
	}
	if err := errors.Join(c.book.Adds(t.Context(), home), a.Node.Remove(t.Context(), home), b.Node.Remove(t.Context(), home)); err != nil {
		t.Error(err)
	}
}

// A home goes to no node that is not to have it, and only one that may go has a
// node stand by.
func TestWhoMayStandByAndForWhat(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	refused := func(what, id, node, says string) {
		t.Helper()
		if err := a.Appoint(t.Context(), id, node); err == nil || !strings.Contains(err.Error(), says) {
			t.Errorf("%s: %v", what, err)
		}
	}
	refused("the node itself", home, a.key.ID(), "this node itself")
	refused("one that is not trusted", home, strings.Repeat("0", 32), "does not trust it")
	plain, err := a.Create(t.Context(), "plain.example")
	if err != nil {
		t.Fatal(err)
	}
	refused("a home that is not in the bucket", plain, b.key.ID(), "not kept in object storage")
	refused("no home", "abcdefghijklmnop", b.key.ID(), homes.ErrNoID.Error())
	if _, err := a.Bar(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	refused("a home that is barred", home, b.key.ID(), "barred")
	if _, _, err := a.Unbar(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	changes(t, bucket, home, func(c *replica.Claim) { c.Owner = b.key.ID() })
	refused("a home that is another's by its claim", home, b.key.ID(), replica.ErrElsewhere.Error())
	if err := a.Node.Open(t.Context(), home); err == nil {
		t.Error("it opens")
	}
	refused("a home that its operator has to see to", home, b.key.ID(), "has to see to first")
	changes(t, bucket, home, func(c *replica.Claim) { c.Owner = a.key.ID() })
	if err := a.Node.Open(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	moving := store.Stand{ID: strings.Repeat("0", 32), Home: home, Host: host}
	if err := a.rows.Send(store.Transfer{ID: moving.ID, Home: home, Host: host, From: a.key.ID(), To: b.key.ID(), State: store.TransferPreparing, Started: 1}, b.key.Public()); err != nil {
		t.Fatal(err)
	}
	refused("a home that is on its way", home, b.key.ID(), store.ErrTransferring.Error())
	if err := a.rows.MoveTransfer(store.Transfer{ID: moving.ID, State: store.TransferAbandoned}); err != nil {
		t.Fatal(err)
	}
	if len(lettersIn(bucket)) != 0 || a.stand(home).ID != "" {
		t.Errorf("there is %q, and %+v", lettersIn(bucket), a.stand(home))
	}
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	refused("a home that has one", home, b.key.ID(), store.ErrStandby.Error())
	keeps(t, a, b, home)
	for _, s := range []*side{a, b} {
		other := map[*side]*side{a: b, b: a}[s]
		if err := s.rows.Untrust(other.key.ID()); !errors.Is(err, store.ErrStands) {
			t.Errorf("the other is trusted no more: %v", err)
		}
	}
	if err := a.Node.Remove(t.Context(), home); !errors.Is(err, store.ErrStandby) {
		t.Errorf("the home is removed: %v", err)
	}
	if err := a.Standbys.TakeOver(t.Context(), home); err == nil || !strings.Contains(err.Error(), "is this node's") {
		t.Errorf("it is taken over where it is: %v", err)
	}
	if err := a.Clear(t.Context(), plain); !errors.Is(err, ErrNone) {
		t.Errorf("nobody stands by, and is cleared: %v", err)
	}
}

// clears fails unless nobody stands by for the home any more, by its claim, and
// nothing of it is on the node that did.
func clears(t *testing.T, s *sides) {
	t.Helper()
	eventually(t, "nothing is left of what was said", func() bool {
		return len(lettersIn(s.bucket)) == 0 && s.a.stand(s.home).State == store.StandbyCleared && s.b.stand(s.home).State == store.StandbyCleared
	}, s.a, s.b)
	s.b.gone(s.home)
	if claim := claimOf(t, s.bucket, s.home); claim.Standby != "" || claim.Owner != s.a.key.ID() {
		t.Errorf("its claim is %+v", claim)
	}
	s.a.is()
	if claim := claimOf(t, s.bucket, s.home); claim.Standby != "" || !claim.Open {
		t.Errorf("open again, its claim is %+v", claim)
	}
	if err := errors.Join(s.a.rows.Untrust(s.b.key.ID()), s.b.rows.Untrust(s.a.key.ID())); err != nil {
		t.Error(err)
	}
}

// Nobody stands by any more by either operator's word, whichever node is there to
// hear of it, and another may from then on.
func TestAStandbyIsCleared(t *testing.T) {
	t.Parallel()
	for what, one := range map[string]func(*testing.T, *sides){
		"where the home is": func(t *testing.T, s *sides) {
			s.a.is()
			if err := s.a.Clear(t.Context(), s.home); err != nil {
				t.Error(err)
			}
			if claim := claimOf(t, s.bucket, s.home); claim.Standby != "" {
				t.Errorf("it is answered before its claim says so: %+v", claim)
			}
		},
		"while the other node is away": func(t *testing.T, s *sides) {
			s.b.stops()
			if err := s.a.Clear(t.Context(), s.home); err != nil {
				t.Error(err)
			}
			s.a.again()
			s.b.starts()
		},
		"where it is on standby": func(t *testing.T, s *sides) {
			if err := s.b.Clear(t.Context(), s.home); err != nil {
				t.Error(err)
			}
			s.b.gone(s.home)
			eventually(t, "it is known why", func() bool { return strings.Contains(s.a.listed(s.home).Why, "operator") }, s.a)
		},
		"there, while the home's node is away": func(t *testing.T, s *sides) {
			s.a.stops()
			if err := s.b.Clear(t.Context(), s.home); err != nil {
				t.Error(err)
			}
			s.b.again()
			s.a.starts()
		},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			s := &sides{bucket, a, b, home}
			one(t, s)
			clears(t, s)
			// What asked for it is put there again, and nothing comes of it.
			trusts(t, a, b)
			if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
				t.Fatal(err)
			}
			keeps(t, a, b, home)
		})
	}
}

// ends has what this node takes away of a home that it stands by for fail, for as long as it
// is to: before any of it went, or once all has.
type ends struct {
	Homes
	fails *atomic.Bool
	after bool
}

func (e ends) Withdraw(ctx context.Context, id string) error {
	if !e.fails.Load() {
		return e.Homes.Withdraw(ctx, id)
	}
	if e.after {
		if err := e.Homes.Withdraw(ctx, id); err != nil {
			return err
		}
	}
	return errors.New("the disk says no")
}

// A node that stands by no more says so before it takes anything away, and goes on with that
// wherever it was ended: also where the home is gone there already. By whichever operator's
// word it is, nobody takes the home over meanwhile, and the other node is free of it after.
func TestAStandbyThatIsClearedInTheMiddleGoesOn(t *testing.T) {
	t.Parallel()
	for what, breaks := range map[string]func(b *side, fails *atomic.Bool){
		"before anything went": func(b *side, fails *atomic.Bool) {
			b.wraps = func(is Homes) Homes { return ends{Homes: is, fails: fails} }
		},
		"once all of it went": func(b *side, fails *atomic.Bool) {
			b.wraps = func(is Homes) Homes { return ends{Homes: is, fails: fails, after: true} }
		},
		"with its row still there": func(b *side, fails *atomic.Bool) {
			b.change = func(config *homes.Config, _ *Config) { config.Rows = held{config.Rows, fails} }
		},
	} {
		for _, again := range []bool{false, true} {
			for _, there := range []bool{false, true} {
				t.Run(fmt.Sprintf("%s, started again: %v, by the word of the home's own node: %v", what, again, there), func(t *testing.T) {
					t.Parallel()
					bucket, a, b, home := pair(t)
					s := &sides{bucket, a, b, home}
					fails := new(atomic.Bool)
					fails.Store(true)
					breaks(b, fails)
					b.again()
					if there {
						if err := a.Clear(t.Context(), home); err != nil {
							t.Fatal(err)
						}
						eventually(t, "it is told", func() bool { return b.stand(home).State == store.StandbyLeaving && b.listed(home).Why != "" }, b)
					} else if err := b.Clear(t.Context(), home); err == nil || !strings.Contains(err.Error(), "goes by itself") || !strings.Contains(err.Error(), "the disk says no") {
						t.Fatalf("it is answered %v", err)
					}
					if is := b.listed(home); is.State != store.StandbyLeaving {
						t.Fatalf("it is %s: %s", is.State, is.Why)
					}
					if err := b.TakeOver(t.Context(), home); err == nil || !strings.Contains(err.Error(), "no more") {
						t.Errorf("it is taken over: %v", err)
					}
					if err := b.rows.Untrust(a.key.ID()); !errors.Is(err, store.ErrStands) {
						t.Errorf("the other node is trusted no more: %v", err)
					}
					if again {
						b.stops()
						fails.Store(false)
						b.starts()
					} else {
						fails.Store(false)
					}
					clears(t, s)
				})
			}
		}
	}
}

// hostd.db is put back to when this node was leaving a home, which it stood by for again since and
// has taken over. What it was to take away then is the home itself by now, and stays, whoever has
// it go on: this node as it starts, or its operator. The home's claim says whose it is.
func TestAHomeThatIsThisNodesSinceIsNotTakenAwayByAnOldStandby(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	fails := new(atomic.Bool)
	fails.Store(true)
	b.wraps = func(is Homes) Homes { return ends{Homes: is, fails: fails} }
	b.again()
	if err := b.Clear(t.Context(), home); err == nil {
		t.Fatal("it is cleared")
	}
	b.stops()
	database := filepath.Join(b.root, "hostd.db")
	backup, err := os.ReadFile(database)
	if err != nil {
		t.Fatal(err)
	}
	fails.Store(false)
	b.starts()
	clears(t, &sides{bucket, a, b, home})
	trusts(t, a, b)
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	keeps(t, a, b, home)
	a.stops()
	b.stands(bucket, home, SilentFor)
	if err := b.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	has := b.keyring(home)
	b.stops()
	if err := os.WriteFile(database, backup, 0o600); err != nil {
		t.Fatal(err)
	}
	b.starts()
	if is := b.stand(home); is.State != store.StandbyLeaving {
		t.Fatalf("it is %s", is.State)
	}
	eventually(t, "it is known why it waits", func() bool { return strings.Contains(b.listed(home).Why, "names this node") }, b)
	if err := b.Clear(t.Context(), home); err == nil || !strings.Contains(err.Error(), "names this node") {
		t.Errorf("it is cleared: %v", err)
	}
	if is := b.keyring(home); is == "" || is != has {
		t.Errorf("its teller has %q, and had %q", is, has)
	}
	if claim := claimOf(t, bucket, home); claim.Owner != b.key.ID() {
		t.Errorf("its claim is %+v", claim)
	}
}

// hostd.db is put back to when this node stood by, and the home's own node, which had nobody
// stand by after that, has handed the home to this one since. What it said then is there still,
// and takes nothing away: what this node has of the home may be all there is of its keys. Once
// the claim hands it to nobody it goes as it was to.
func TestAHomeThatIsHandedToThisNodeIsNotTakenAwayByAnOldWord(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	b.stops()
	if err := a.Clear(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is said", func() bool {
		return slices.ContainsFunc(lettersIn(bucket), func(key string) bool { return strings.HasSuffix(key, "/"+dismiss) })
	}, a)
	a.stops()
	changes(t, bucket, home, func(claim *replica.Claim) { claim.OfferedTo = b.key.ID() })
	has := b.keyring(home)
	b.starts()
	eventually(t, "it is known why it waits, or it is over", func() bool {
		return b.stand(home).State.Finished() || strings.Contains(b.listed(home).Why, "handed to this node")
	}, b)
	if err := b.Clear(t.Context(), home); err == nil || !strings.Contains(err.Error(), "handed to this node") {
		t.Errorf("it is cleared: %v", err)
	}
	if is := b.stand(home); is.State != store.StandbyStanding {
		t.Errorf("it is %s", is.State)
	}
	if is := b.keyring(home); is == "" || is != has {
		t.Errorf("its teller has %q, and had %q", is, has)
	}
	changes(t, bucket, home, func(claim *replica.Claim) { claim.OfferedTo = "" })
	a.starts()
	clears(t, &sides{bucket, a, b, home})
}

// held is stuck for as long as it is to be.
type held struct {
	homes.Rows
	fails *atomic.Bool
}

func (h held) Remove(id string) error {
	if h.fails.Load() {
		return errors.New("the disk says no")
	}
	return h.Rows.Remove(id)
}
