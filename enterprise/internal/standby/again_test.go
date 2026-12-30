// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"context"
	"errors"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// These are of a home that this node took over, and that its operator has it take over again, since
// hostd.db was put back.

// putBackSince is a pair of which b took the home over, and is put back to before that. own is the
// folder of the home's own files there.
func putBackSince(t *testing.T) (bucket *replicatest.Bucket, b *side, home, own string) {
	t.Helper()
	bucket, a, b, home := pair(t)
	keeps(t, a, b, home)
	back := b.backup()
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	b.is()
	back()
	b.says(home, "names this node", "standby takeover "+home)
	return bucket, b, home, filepath.Join(b.root, "homes", home, "home")
}

// claiming is what holds refuses as a home is to be claimed.
func claiming(method, key string, _ []byte) bool {
	return method == http.MethodPut && strings.HasSuffix(key, "/claim")
}

// opened is Homes that has something happen as a home that is taken over has opened.
type opened struct {
	Homes
	then func()
}

func (o opened) Claim(ctx context.Context, id, version string) error {
	err := o.Homes.Claim(ctx, id, version)
	if err == nil {
		o.then()
	}
	return err
}

// The home opens, and what is left of the takeover does not go through: the storage did not answer
// where the home keeps something, whoever typed it is gone, or this node ended. The home is open for
// its people, nobody is told that it is not, and the takeover comes to its end: by itself, or as it is
// typed again. The home is as any other then.
func TestATakeoverThatOpenedTheHomeIsFinished(t *testing.T) {
	t.Parallel()
	for _, how := range []string{"the storage did not answer", "whoever typed it is gone", "this node ended"} {
		t.Run(how, func(t *testing.T) {
			t.Parallel()
			bucket, b, home, _ := putBackSince(t)
			ctx, gone := context.WithCancel(t.Context())
			defer gone()
			var open atomic.Bool
			b.wraps = func(is Homes) Homes {
				return opened{is, func() {
					if open.Store(true); how == "whoever typed it is gone" {
						gone()
					}
				}}
			}
			b.again()
			b.says(home, "standby takeover "+home)
			free := holds(bucket, func(_, key string, _ []byte) bool {
				return open.Load() && how != "whoever typed it is gone" && strings.HasPrefix(key, "places/")
			})
			if err := b.Standbys.TakeOver(ctx, home); err == nil || b.state(home) != store.Open {
				t.Fatalf("it is not as this test needs it: %v, and the home is %s", err, b.state(home))
			}
			b.is() // Its people are in it.
			if why := b.listed(home).Why; strings.Contains(why, "did not open") {
				t.Errorf("of a home that is open it says %q", why)
			}
			if how == "this node ended" {
				b.again()
			}
			free()
			if err := b.Standbys.TakeOver(t.Context(), home); err != nil && b.stand(home).State != store.StandbyTaken {
				t.Errorf("it is not gone on with: %v", err)
			}
			b.over(home, store.StandbyTaken, "took the home over")
			b.is()
			if err := b.Node.Remove(t.Context(), home); err != nil {
				t.Errorf("it is not removed: %v", err)
			}
		})
	}
}

// What an opening that was cut short had fetched is there for the next one (Arca's home.db.pulled).
func TestWhatWasFetchedIsThereForTheNextTry(t *testing.T) {
	t.Parallel()
	bucket, b, home, own := putBackSince(t)
	free := holds(bucket, claiming)
	if err := b.Standbys.TakeOver(t.Context(), home); err == nil {
		t.Fatal("it is open")
	}
	part := filepath.Join(own, "home.db.pulled")
	plants(t, part, "29 of 30 minutes")
	if err := b.Standbys.TakeOver(t.Context(), home); err == nil {
		t.Fatal("it is open")
	}
	if _, err := os.Stat(part); err != nil {
		t.Errorf("what was fetched is gone: %v", err)
	}
	free()
	b.over(home, store.StandbyTaken, "took the home over")
}

// Whoever typed it stops waiting, and types it again while the home opens still: that goes on.
func TestAnOpeningThatGoesOnIsNotBegunAnew(t *testing.T) {
	t.Parallel()
	bucket, b, home, own := putBackSince(t)
	waits, asked := make(chan struct{}), make(chan struct{}, 100)
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/claim") {
			asked <- struct{}{}
			<-waits
		}
		return 0
	})
	ctx, stop := context.WithCancel(t.Context())
	go func() { <-asked; stop() }()
	if err := b.Standbys.TakeOver(ctx, home); err == nil || !b.Opening(home) {
		t.Fatalf("the home was not opening any more: %v", err)
	}
	part := filepath.Join(own, "home.db.pulled")
	plants(t, part, "on its way")
	ctx, stop = context.WithTimeout(t.Context(), 300*time.Millisecond)
	defer stop()
	if err := b.Standbys.TakeOver(ctx, home); err == nil {
		t.Error("it is open")
	}
	if _, err := os.Stat(part); err != nil || !b.Opening(home) {
		t.Errorf("the opening that went on was ended, or what it had fetched is gone: %v", err)
	}
	close(waits)
	b.over(home, store.StandbyTaken, "took the home over")
}

// Why it did not open is told after this node was started again too, and it opens by itself as soon as
// it can: its operator said that this node took it over.
func TestWhyATakeoverDidNotOpenIsToldAfterARestart(t *testing.T) {
	t.Parallel()
	bucket, b, home, _ := putBackSince(t)
	free := holds(bucket, claiming)
	if err := b.Standbys.TakeOver(t.Context(), home); err == nil {
		t.Fatal("it is open with nothing written")
	}
	b.says(home, "the home did not open", "it is not written")
	b.again()
	b.says(home, "the home did not open", "it is not written")
	free()
	b.over(home, store.StandbyTaken, "took the home over")
	b.is()
}

// Its operator has this node stand by for it no more, where it does not open after all: it is this
// node's by its claim, and barred, with the file that was here.
func TestATakeoverThatDoesNotOpenIsCleared(t *testing.T) {
	t.Parallel()
	bucket, b, home, _ := putBackSince(t)
	free := holds(bucket, claiming)
	defer free()
	if err := b.Standbys.TakeOver(t.Context(), home); err == nil {
		t.Fatal("it is open with nothing written")
	}
	if err := b.Standbys.Clear(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	b.over(home, store.StandbyTaken, "operator's word")
	if is := b.state(home); is != store.Barred {
		t.Errorf("it is %s", is)
	}
}

// hostd.db alone is put back, from while this node stood by, and not the homes' files: those are of
// now, and have what the object storage has not been sent yet. The home opens with them.
func TestAFileOfNowIsWhatTheHomeOpensWith(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	keeps(t, a, b, home)
	b.stops()
	text, err := os.ReadFile(filepath.Join(b.root, "hostd.db"))
	if err != nil {
		t.Fatal(err)
	}
	b.starts()
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	b.is()
	b.stops()
	own := filepath.Join(b.root, "homes", home, "home")
	plants(t, filepath.Join(own, "fault"), "unshipped")
	b.starts()
	b.is()
	b.reduces() // The object storage has yet to hear of it as the machine goes down.
	was := b.is()
	b.stops()
	if err := os.Remove(filepath.Join(own, "fault")); err != nil {
		t.Fatal(err)
	}
	for _, beside := range []string{"-wal", "-shm"} {
		_ = os.Remove(filepath.Join(b.root, "hostd.db"+beside))
	}
	if err := os.WriteFile(filepath.Join(b.root, "hostd.db"), text, 0o600); err != nil {
		t.Fatal(err)
	}
	b.rests = true
	b.starts()
	if _, err := b.Unbar(t.Context()); err != nil && !errors.Is(err, homes.ErrNoneHeld) {
		t.Error(err)
	}
	if _, err := b.rows.Trusts(); err != nil {
		t.Error(err)
	}
	b.again()
	b.says(home, "standby takeover "+home)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if now := b.is(); now.Authority < was.Authority {
		t.Errorf("%d things were taken away in it, and it knows of %d", was.Authority, now.Authority)
	}
}

// A takeover was tried once, which fetched the home's file here and did not get to write the claim. The
// home went on where it was, and this node heard how far, so its witness knows of more than that file
// has. A backup is of that moment. Later the home is taken over, and this node is put back: the file is
// refused by what the witness knows, before the storage is asked, and is an old one all the same.
func TestAFileThatATakeoverLeftHereIsNotInTheWay(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	keeps(t, a, b, home)
	own := filepath.Join(b.root, "homes", home, "home")
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	free := holds(bucket, claiming)
	if err := b.Standbys.TakeOver(t.Context(), home); err == nil {
		t.Fatal("it is open with nothing written")
	}
	left, err := os.ReadFile(filepath.Join(own, "home.db"))
	if err != nil {
		t.Fatal("it left no file here")
	}
	free()
	a.starts()
	a.is()
	a.reduces()
	knows(t, a, b, home)
	keeps(t, a, b, home)
	back := b.backup()
	if now, err := os.ReadFile(filepath.Join(own, "home.db")); err != nil || string(now) != string(left) || b.kept(home).AuthorityRev == 0 {
		t.Fatalf("the backup has a file of opening %q, %v, and the witness knows of %+v", now, err, b.kept(home))
	}
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	b.is()
	b.reduces()
	was := b.is()
	back()
	b.says(home, "names this node", "standby takeover "+home)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if now := b.is(); now.Teller.Keyring != was.Teller.Keyring || now.Generation <= was.Generation || now.Authority != was.Authority {
		t.Errorf("it answers %+v, and did %+v", now, was)
	}
	if _, err := os.Lstat(filepath.Join(own, "home.db.aside")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("the old file is there still: %v", err)
	}
}
