// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
)

const (
	there   = "ffffffffffffffffffffffffffffffff"
	elsenow = "00000000000000000000000000000000"
	claimAt = "group/homes/" + home + "/claim"
)

// settled is the claim of a home of this node's that closed with all it has.
func settled() replica.Claim {
	const digest = "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	return replica.Claim{
		Home: home, Owner: node, Generation: 7, Write: "first", Runs: []replica.Run{},
		At: &replica.Place{Chain: digest, Generation: 7, Fence: 41}, Base: &replica.Base{Chain: digest, Pieces: digest, Bytes: 4096},
	}
}

func puts(t *testing.T, bucket *replicatest.Bucket, claim replica.Claim) {
	t.Helper()
	text, err := json.Marshal(claim)
	if err != nil {
		t.Fatal(err)
	}
	bucket.Put(claimAt, text)
}

func claimIn(t *testing.T, bucket *replicatest.Bucket) replica.Claim {
	t.Helper()
	claim, err := replica.ReadClaim(bucket.Get(claimAt))
	if err != nil {
		t.Fatal(err)
	}
	return claim
}

func TestAHomeIsHandedOverByItsOwnerOnce(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	puts(t, bucket, settled())
	if err := group.Offer(t.Context(), home, there, 7, nil); err != nil {
		t.Fatal(err)
	}
	first := claimIn(t, bucket)
	want := settled()
	want.OfferedTo, want.Write = there, first.Write
	if first.Write == "first" || !reflect.DeepEqual(first, want) {
		t.Errorf("its claim is %+v, and is to be %+v", first, want)
	}
	// Asked again it is as it was, and also once the other node has it.
	if err := group.Offer(t.Context(), home, there, 7, nil); err != nil || claimIn(t, bucket).Write != first.Write {
		t.Errorf("again: %v, by %+v", err, claimIn(t, bucket))
	}
	if err := group.Offer(t.Context(), home, elsenow, 7, nil); !errors.Is(err, replica.ErrElsewhere) {
		t.Errorf("to another one: %v", err)
	}
	// It is not taken back.
	if err := group.Keep(t.Context(), home, there, 7); !errors.Is(err, replica.ErrHanded) || claimIn(t, bucket).Write != first.Write {
		t.Errorf("it is taken back: %v, by %+v", err, claimIn(t, bucket))
	}
	theirs := settled()
	theirs.Owner, theirs.Generation, theirs.Open = there, 8, true
	puts(t, bucket, theirs)
	if err := group.Offer(t.Context(), home, there, 7, nil); err != nil {
		t.Errorf("once it is there: %v", err)
	}
	if err := group.Keep(t.Context(), home, there, 7); !errors.Is(err, replica.ErrHanded) {
		t.Errorf("it is taken from who has it: %v", err)
	}
	if after := claimIn(t, bucket); !reflect.DeepEqual(after, theirs) {
		t.Errorf("its claim is %+v", after)
	}
}

// Nothing is written of a home that is not this node's, that is open, or of which
// something may be missing there.
func TestAHomeThatIsNotItsOwnersToGiveIsNotGiven(t *testing.T) {
	for what, one := range map[string]struct {
		change func(*replica.Claim)
		why    error
		keeps  bool
	}{
		"it is another's":            {func(c *replica.Claim) { c.Owner = elsenow }, replica.ErrElsewhere, false},
		"it was handed to another":   {func(c *replica.Claim) { c.OfferedTo = elsenow }, replica.ErrElsewhere, false},
		"it is removed":              {func(c *replica.Claim) { c.Retired = true }, replica.ErrElsewhere, false},
		"it is removed there":        {func(c *replica.Claim) { c.Retired, c.Owner, c.Generation = true, there, 8 }, replica.ErrElsewhere, false},
		"it was offered and removed": {func(c *replica.Claim) { c.Retired, c.OfferedTo = true, there }, replica.ErrElsewhere, false},
		"it is open, or was killed":  {func(c *replica.Claim) { c.Open = true }, replica.ErrUnsettled, true},
		"there is no whole copy yet": {func(c *replica.Claim) { c.Base = nil }, replica.ErrUnsettled, true},
	} {
		bucket := replicatest.New(t)
		group := groupOf(bucket, t)
		claim := settled()
		one.change(&claim)
		puts(t, bucket, claim)
		if group.Settled(&claim) {
			t.Errorf("%s: it is settled", what)
		}
		if err := group.Offer(t.Context(), home, there, 7, nil); !errors.Is(err, one.why) || !reflect.DeepEqual(claimIn(t, bucket), claim) {
			t.Errorf("%s: %v, by %+v", what, err, claimIn(t, bucket))
		}
		err := group.Keep(t.Context(), home, there, 7)
		if after := claimIn(t, bucket); one.keeps && (err != nil || after.Generation != claim.Generation || after.Write == claim.Write || after.Open != claim.Open) || !one.keeps && (!errors.Is(err, one.why) || !reflect.DeepEqual(after, claim)) {
			t.Errorf("%s: it is kept: %v, by %+v", what, err, after)
		}
	}
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	for _, err := range []error{group.Offer(t.Context(), home, there, 7, nil), group.Keep(t.Context(), home, there, 7)} {
		if !errors.Is(err, replica.ErrElsewhere) || len(bucket.Keys()) != 0 {
			t.Errorf("one with no claim: %v, and there is %q", err, bucket.Keys())
		}
	}
}

// The storage was put back to before the home's last opening. No node would open
// the home by that claim, so it is not handed over: the one that is there is what
// counts, and not the one that was read before.
func TestAClaimFromBeforeTheLastOpeningIsNotHandedOver(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	puts(t, bucket, settled())
	if err := group.Offer(t.Context(), home, there, 8, nil); !errors.Is(err, replica.ErrPutBack) || !reflect.DeepEqual(claimIn(t, bucket), settled()) {
		t.Errorf("it is handed over: %v, by %+v", err, claimIn(t, bucket))
	}
	// It stays this node's, and is not made to look later than it is.
	if err := group.Keep(t.Context(), home, there, 8); err != nil || claimIn(t, bucket).Generation != 7 {
		t.Errorf("it is kept: %v, by %+v", err, claimIn(t, bucket))
	}
	// The claim is put back between the look and the write.
	later := settled()
	later.Generation, later.Write = 8, "later"
	puts(t, bucket, later)
	var once sync.Once
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/claim") {
			once.Do(func() { puts(t, bucket, settled()) })
		}
		return 0
	})
	if err := group.Offer(t.Context(), home, there, 8, nil); err == nil || !reflect.DeepEqual(claimIn(t, bucket), settled()) {
		t.Errorf("it is handed over: %v, by %+v", err, claimIn(t, bucket))
	}
	bucket.Breaks(nil)
	puts(t, bucket, later)
	if err := group.Offer(t.Context(), home, there, 8, nil); err != nil || claimIn(t, bucket).OfferedTo != there {
		t.Errorf("one of the last opening is not: %v, by %+v", err, claimIn(t, bucket))
	}
}

// The home was the other node's once and came back, and the storage was put back to
// then: neither its claim nor the offer it had it by says that it was handed over
// since. What was handed over after the last opening here is, by either.
func TestAClaimFromWhenTheHomeWasThereBeforeSaysNothingOfNow(t *testing.T) {
	theirs := func(generation int64) replica.Claim {
		c := settled()
		c.Owner, c.Generation = there, generation
		return c
	}
	offered := func(generation int64) replica.Claim {
		c := settled()
		c.OfferedTo, c.Generation = there, generation
		return c
	}
	for what, one := range map[string]struct {
		claim  replica.Claim
		handed bool
	}{
		"theirs, from before": {theirs(8), false}, "theirs, of the very last opening here": {theirs(9), false}, "theirs, since": {theirs(10), true},
		"offered, from before": {offered(8), false}, "offered, as it was closed": {offered(9), true}, "offered, since": {offered(10), true},
	} {
		bucket := replicatest.New(t)
		group := groupOf(bucket, t)
		one.claim.At = &replica.Place{Chain: one.claim.At.Chain, Generation: 7, Fence: 41}
		puts(t, bucket, one.claim)
		offer, keep := group.Offer(t.Context(), home, there, 9, nil), group.Keep(t.Context(), home, there, 9)
		if one.handed && (offer != nil || !errors.Is(keep, replica.ErrHanded)) || !one.handed && (!errors.Is(offer, replica.ErrPutBack) || !errors.Is(keep, replica.ErrPutBack)) {
			t.Errorf("%s: it is offered with %v, and kept with %v", what, offer, keep)
		}
		if after := claimIn(t, bucket); !reflect.DeepEqual(after, one.claim) {
			t.Errorf("%s: its claim is %+v", what, after)
		}
	}
}

// The home was to be handed over, and nobody heard whether it was. That write may
// be done at any time after: once the home is kept, it is not any more.
func TestAWriteFromBeforeTheHomeWasKeptIsNotDoneAfter(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	puts(t, bucket, settled())
	var late *http.Request
	var text []byte
	bucket.Breaks(func(r *http.Request) int {
		if r.Method != http.MethodPut || !strings.HasSuffix(r.URL.Path, "/claim") {
			return 0
		}
		late = r.Clone(t.Context())
		read := new(bytes.Buffer)
		_, _ = read.ReadFrom(r.Body)
		text = read.Bytes()
		return http.StatusGatewayTimeout
	})
	if err := group.Offer(t.Context(), home, there, 7, nil); !errors.Is(err, replica.ErrSilent) {
		t.Fatalf("nobody heard of it: %v", err)
	}
	bucket.Breaks(nil)
	if err := group.Keep(t.Context(), home, there, 7); err != nil {
		t.Fatal(err)
	}
	kept := claimIn(t, bucket)
	again, err := http.NewRequest(http.MethodPut, bucket.URL+late.URL.Path, bytes.NewReader(text))
	if err != nil {
		t.Fatal(err)
	}
	again.Header = late.Header
	answer, err := http.DefaultClient.Do(again)
	if err != nil {
		t.Fatal(err)
	}
	answer.Body.Close()
	if answer.StatusCode != http.StatusPreconditionFailed || !reflect.DeepEqual(claimIn(t, bucket), kept) || !bytes.Contains(text, []byte(there)) {
		t.Errorf("it is done late with %d, and the claim is %+v", answer.StatusCode, claimIn(t, bucket))
	}
}

// The node that a home was offered to does not take it, or this one's operator has it stay: it
// is this node's alone again, unless it was claimed there first.
func TestAHomeThatWasOfferedIsHadBack(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	offered := settled()
	offered.OfferedTo = there
	for _, to := range []string{there, ""} {
		puts(t, bucket, offered)
		if err := group.Back(t.Context(), home, to); err != nil {
			t.Fatal(err)
		}
		if after := claimIn(t, bucket); after.OfferedTo != "" || after.Write == offered.Write || !group.Settled(&after) || after.Generation != offered.Generation {
			t.Errorf("its claim is %+v", after)
		}
	}
	claimed := settled()
	claimed.Owner, claimed.Generation = there, 8
	elsewhere, removed := offered, offered
	elsewhere.OfferedTo, removed.Retired = elsenow, true
	for what, claim := range map[string]replica.Claim{"it is claimed": claimed, "it is offered to another": elsewhere, "it is removed": removed} {
		puts(t, bucket, claim)
		if err := group.Back(t.Context(), home, there); !errors.Is(err, replica.ErrElsewhere) || !reflect.DeepEqual(claimIn(t, bucket), claim) {
			t.Errorf("%s: %v, by %+v", what, err, claimIn(t, bucket))
		}
	}
}

// A home is taken in the place of the version of its claim that was watched, and of no other: it
// is offered to this node by that, and to nobody else. One that is removed, or this node's, is not.
func TestAHomeIsTakenByTheVersionThatStood(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	lost := settled()
	lost.Owner, lost.Generation, lost.Open = there, 9, true
	puts(t, bucket, lost)
	_, version, err := group.Claim(t.Context(), home)
	if err != nil {
		t.Fatal(err)
	}
	if err := group.Take(t.Context(), home, "another"); !errors.Is(err, replica.ErrMoved) || !reflect.DeepEqual(claimIn(t, bucket), lost) {
		t.Errorf("by another version: %v, by %+v", err, claimIn(t, bucket))
	}
	if err := group.Take(t.Context(), home, version); err != nil {
		t.Fatal(err)
	}
	after := claimIn(t, bucket)
	if after.OfferedTo != node || after.Owner != there || after.Write == lost.Write || after.Generation != 9 {
		t.Errorf("its claim is %+v", after)
	}
	if err := group.Take(t.Context(), home, version); !errors.Is(err, replica.ErrMoved) || !reflect.DeepEqual(claimIn(t, bucket), after) {
		t.Errorf("once more by the same: %v, by %+v", err, claimIn(t, bucket))
	}
	for what, change := range map[string]func(*replica.Claim){"it is removed": func(c *replica.Claim) { c.Retired = true }, "it is this node's": func(c *replica.Claim) { c.Owner = node }} {
		claim := lost
		change(&claim)
		puts(t, bucket, claim)
		_, version, err := group.Claim(t.Context(), home)
		if err != nil {
			t.Fatal(err)
		}
		if err := group.Take(t.Context(), home, version); !errors.Is(err, replica.ErrElsewhere) {
			t.Errorf("%s: %v", what, err)
		}
	}
}

// A node does not take a home that another may be handing over to it at that moment: once this
// is done no offer that was begun before is.
func TestAHomeThatIsDeclinedIsNotOfferedByWhatWasBegunBefore(t *testing.T) {
	for what, one := range map[string]struct {
		change func(*replica.Claim)
		back   bool
		why    error
		moves  bool
	}{
		"it is where it was":               {func(*replica.Claim) {}, false, nil, true},
		"it is offered here":               {func(c *replica.Claim) { c.OfferedTo = node }, false, replica.ErrComes, false},
		"it is offered here, and is not":   {func(c *replica.Claim) { c.OfferedTo = node }, true, nil, true},
		"it is open where it was":          {func(c *replica.Claim) { c.Open = true }, true, nil, false},
		"it is offered to another":         {func(c *replica.Claim) { c.OfferedTo = elsenow }, true, nil, false},
		"it is another's by now":           {func(c *replica.Claim) { c.Owner = elsenow }, true, nil, false},
		"it is removed":                    {func(c *replica.Claim) { c.Retired = true }, true, nil, false},
		"it is this node's":                {func(c *replica.Claim) { c.Owner = node }, true, replica.ErrHere, false},
		"it is this node's, and goes away": {func(c *replica.Claim) { c.Owner, c.OfferedTo = node, there }, true, replica.ErrHere, false},
	} {
		bucket := replicatest.New(t)
		group := groupOf(bucket, t)
		claim := settled()
		claim.Owner = there
		one.change(&claim)
		puts(t, bucket, claim)
		err := group.Decline(t.Context(), home, there, one.back)
		after := claimIn(t, bucket)
		if !errors.Is(err, one.why) || (after.Write != claim.Write) != one.moves {
			t.Errorf("%s: %v, by %+v", what, err, after)
		}
		if after.Write, claim.Write = "", ""; one.moves {
			claim.OfferedTo = ""
		}
		if !reflect.DeepEqual(after, claim) {
			t.Errorf("%s: its claim is %+v, and was %+v", what, after, claim)
		}
	}
	if err := groupOf(replicatest.New(t), t).Decline(t.Context(), home, there, false); err != nil {
		t.Errorf("one that has no claim: %v", err)
	}
}

// The other node says that it does not take the home at any moment as it is handed over: it is
// heard, or what it did to the claim after that has the offer not be done.
func TestARefusalIsHeardOrTheOfferIsNotDone(t *testing.T) {
	bucket := replicatest.New(t)
	group, other := groupOf(bucket, t), groupOf(bucket, t)
	other.Node = there
	puts(t, bucket, settled())
	refuses := errors.New("it does not take the home")
	if err := group.Offer(t.Context(), home, there, 7, func(context.Context) error { return refuses }); !errors.Is(err, refuses) || !reflect.DeepEqual(claimIn(t, bucket), settled()) {
		t.Errorf("it is heard: %v, by %+v", err, claimIn(t, bucket))
	}
	// It says so right after it was asked, and moves the claim, before the offer is written.
	err := group.Offer(t.Context(), home, there, 7, func(ctx context.Context) error { return other.Decline(ctx, home, node, false) })
	if after := claimIn(t, bucket); err == nil || after.OfferedTo != "" || after.Owner != node {
		t.Errorf("it is offered all the same: %v, by %+v", err, after)
	}
}

// What is about one thing stands on two pages, and is taken away between them, its last at the end.
// Nobody is told of the half of it that was on the first: that the last is missing says that it was
// never there.
func TestWhatIsSaidAboutOneThingIsListedAsOfOneMoment(t *testing.T) {
	kinds := []string{"appoint", "bundle", "current", "dismiss"}
	before, gone, after := strings.Repeat("a", 32), strings.Repeat("b", 32), strings.Repeat("c", 32)
	for name, goes := range map[string]bool{"it stays": false, "it goes": true} {
		t.Run(name, func(t *testing.T) {
			bucket := replicatest.New(t)
			bucket.Lists(len(kinds) + 2)
			letters := groupOf(bucket, t).Letters(replica.Standbys)
			for _, about := range []string{before, gone, after} {
				for _, kind := range kinds {
					if err := letters.Post(t.Context(), about, kind, []byte("said")); err != nil {
						t.Fatal(err)
					}
				}
			}
			var lists atomic.Int64
			bucket.Breaks(func(r *http.Request) int {
				if r.URL.Query().Has("list-type") && lists.Add(1) == 2 && goes {
					if err := letters.Delete(t.Context(), gone, kinds...); err != nil {
						t.Error(err)
					}
				}
				return 0
			})
			want := map[string][]string{before: kinds, gone: kinds, after: kinds}
			if goes {
				delete(want, gone)
			}
			if all, err := letters.List(t.Context()); err != nil || !reflect.DeepEqual(all, want) {
				t.Errorf("there is %v, %v", all, err)
			}
			if is := lists.Load(); is < 2 {
				t.Errorf("it is on %d pages", is)
			}
		})
	}
}

// What is about one thing and has room on no page is listed all the same, and the list ends.
func TestMoreThanAPageAboutOneThingIsListed(t *testing.T) {
	bucket := replicatest.New(t)
	bucket.Lists(2)
	letters := groupOf(bucket, t).Letters(replica.Standbys)
	kinds := []string{"appoint", "bundle", "current", "dismiss", "witness"}
	one, other := strings.Repeat("a", 32), strings.Repeat("b", 32)
	for _, kind := range kinds {
		if err := errors.Join(letters.Post(t.Context(), one, kind, []byte("said")), letters.Post(t.Context(), other, kind, []byte("said"))); err != nil {
			t.Fatal(err)
		}
	}
	if all, err := letters.List(t.Context()); err != nil || !reflect.DeepEqual(all, map[string][]string{one: kinds, other: kinds}) {
		t.Errorf("there is %v, %v", all, err)
	}
}

func TestWhatNodesSayIsWhereNoHomeReachesIt(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	letters := group.Letters(replica.Transfers)
	about := strings.Repeat("a", 32)
	long := bytes.Repeat([]byte("x"), 5<<20)
	for kind, text := range map[string][]byte{"prepare": []byte("first"), "bundle": long, "abandon": []byte("last")} {
		if err := letters.Post(t.Context(), about, kind, text); err != nil {
			t.Fatal(err)
		}
		if read, err := letters.Read(t.Context(), about, kind); err != nil || !bytes.Equal(read, text) {
			t.Errorf("%s: it reads %d bytes, %v", kind, len(read), err)
		}
	}
	if err := letters.Post(t.Context(), strings.Repeat("b", 32), "prepare", []byte("of another")); err != nil {
		t.Fatal(err)
	}
	if read, err := letters.Read(t.Context(), about, "claimed"); err != nil || read != nil {
		t.Errorf("what nobody said is %q, %v", read, err)
	}
	had := bucket.Keys()
	socket := relays(t, group, home)
	for _, key := range []string{"transfers/" + about + "/bundle", "../../transfers/" + about + "/bundle", "log/../../../transfers/" + about + "/bundle", "/group/transfers/" + about + "/bundle", "transfers"} {
		for _, head := range []string{
			`{"op":"get","key":"` + key + `"}`, `{"op":"delete","key":"` + key + `"}`,
			`{"op":"put","key":"` + key + `","sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}`,
			`{"op":"list","under":"` + key + `"}`, `{"op":"list","under":"transfers/"}`, `{"op":"list","under":"log/","after":"` + key + `"}`,
		} {
			if answer, _, err := asks(t, socket, framed(head, "")); err == nil {
				t.Errorf("a home that asks %s is answered %s", head, answer)
			}
		}
	}
	// The control: what is its own it does reach.
	if answer, _, err := asks(t, socket, framed(`{"op":"get","key":"claim"}`, "")); err != nil || !strings.Contains(answer, "missing") {
		t.Errorf("of its own it is answered %s, %v", answer, err)
	}
	if has := bucket.Keys(); !reflect.DeepEqual(has, had) {
		t.Errorf("there is %q, and was %q", has, had)
	}
	all, err := letters.List(t.Context())
	if err != nil || len(all) != 2 || len(all[about]) != 3 {
		t.Errorf("there is %v, %v", all, err)
	}
	if err := letters.Delete(t.Context(), about, "prepare", "bundle", "abandon", "claimed"); err != nil {
		t.Error(err)
	}
	if all, err := letters.List(t.Context()); err != nil || len(all) != 1 {
		t.Errorf("there is %v, %v", all, err)
	}
	// One that is longer than any is not read, however it says that it is.
	bucket.Put("group/transfers/"+about+"/bundle", bytes.Repeat([]byte("x"), 7<<20))
	if read, err := letters.Read(t.Context(), about, "bundle"); err == nil {
		t.Errorf("it reads %d bytes", len(read))
	}
	bucket.Breaks(func(*http.Request) int { return http.StatusServiceUnavailable })
	if _, err := letters.Read(t.Context(), about, "bundle"); err == nil {
		t.Error("a storage that does not answer says that nothing was said")
	}
	if _, err := letters.List(t.Context()); err == nil {
		t.Error("a storage that does not answer has a list")
	}
}
