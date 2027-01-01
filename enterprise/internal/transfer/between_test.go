// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What happens between a look and what is written by it: the rows are those of a
// node, and a test does something at the moment before or after one is written.

type between struct {
	Rows
	// begins is called before a transfer is written down for the first time, and
	// moved once one is in another state.
	begins func()
	moved  func(store.Transfer)
	// moves may have one not be written in another state.
	moves func(store.Transfer) error
}

// forgets is a witness that knows of nothing.
type forgets struct{}

func (forgets) Kept(string) (store.Mark, error)             { return store.Mark{}, nil }
func (forgets) Keep(string, store.Mark) (store.Mark, error) { return store.Mark{}, nil }

func (r between) Send(t store.Transfer, to ed25519.PublicKey) error {
	r.begins()
	return r.Rows.Send(t, to)
}

func (r between) Expect(home store.Home, kept bool, shown [][]byte, t store.Transfer, from ed25519.PublicKey) error {
	r.begins()
	return r.Rows.Expect(home, kept, shown, t, from)
}

func (r between) MoveTransfer(t store.Transfer) error {
	if r.moves != nil {
		if err := r.moves(t); err != nil {
			return err
		}
	}
	err := r.Rows.MoveTransfer(t)
	if err == nil && r.moved != nil {
		r.moved(t)
	}
	return err
}

// An operator ends the trust in the other node after what it asked was read and
// before anything is written: no transfer begins, on whichever side that is, and
// the home is where it was. Else one node would hand over a home that the other
// does not hear of.
func TestTrustThatEndsAsATransferBeginsHasNoneBegin(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	ends := func(s *side, other string) func(Rows) Rows {
		var once sync.Once
		return func(rows Rows) Rows {
			return between{Rows: rows, begins: func() {
				once.Do(func() {
					if err := s.rows.Untrust(other); err != nil {
						t.Error(err)
					}
				})
			}}
		}
	}
	a.wraps, b.wraps = ends(a, b.key.ID()), ends(b, a.key.ID())
	a.again()
	b.again()
	if _, err := a.Begin(t.Context(), home, b.key.ID(), false); !errors.Is(err, store.ErrUntrusted) || len(lettersIn(bucket)) != 0 {
		t.Errorf("it goes: %v, and there is %q", err, lettersIn(bucket))
	}
	if err := a.rows.Trust(b.key.ID(), b.key.Public()); err != nil {
		t.Fatal(err)
	}
	id := begins(t, a, b, home, false)
	eventually(t, "the other trusts it no more", func() bool {
		_, err := b.rows.Trusted(a.key.ID())
		return errors.Is(err, store.ErrUntrusted)
	}, b)
	time.Sleep(5 * b.Listens)
	if rows, err := b.rows.Homes(); err != nil || len(rows) != 0 || b.transfer(id).ID != "" {
		t.Errorf("there is %+v, %v, by %+v", rows, err, b.transfer(id))
	}
	if state := a.transfer(id).State; state != store.TransferPreparing {
		t.Errorf("it is %s", state)
	}
	a.is(host)
	if err := b.rows.Trust(a.key.ID(), a.key.Public()); err != nil {
		t.Fatal(err)
	}
	arrives(t, bucket, a, b, home, id, was)
}

// The bucket was put back to before the home's last opening, once the home had
// closed: the claim there is one that the other node's teller refuses for good.
// It is not handed over, and the transfer is abandoned as any is until then.
func TestAHomeWhoseClaimWasPutBackIsNotHandedOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	// It is opened twice, so that there is an opening before the last.
	if err := a.Node.Close(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	a.is(host)
	free := holds(bucket, offers)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferShipped)
	old := claimOf(t, bucket, home)
	last := old.Generation
	old.Generation, old.At.Generation = last-1, last-1
	text, err := json.Marshal(old)
	if err != nil {
		t.Fatal(err)
	}
	bucket.Put("group/homes/"+home+"/claim", text)
	free()
	eventually(t, "it is found out", func() bool { return strings.Contains(a.why(id), replica.ErrPutBack.Error()) }, a)
	if claim := claimOf(t, bucket, home); claim.OfferedTo != "" || a.transfer(id).State != store.TransferShipped {
		t.Errorf("it is %+v, by %+v", a.transfer(id), claim)
	}
	if err := a.givesUp(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	b.comes(id, store.TransferAbandoned)
	b.gone(home)
	// That the storage was put back is as plain as it was.
	if claim := claimOf(t, bucket, home); claim.Generation != last-1 || claim.Owner != a.key.ID() {
		t.Errorf("its claim is %+v", claim)
	}
}

// hostd.db is a copy of another node's, whose transfers are of two nodes that this
// one is not: none goes on, is answered, is abandoned or has anything of it taken
// away, in whichever state it is.
func TestATransferOfTwoOtherNodesIsNobodysHere(t *testing.T) {
	t.Parallel()
	bucket := replicatest.New(t)
	s := at(t, bucket, hosttest.Root(t, ""), nil)
	from, to := strings.Repeat("1", 32), strings.Repeat("2", 32)
	had := map[string]string{}
	var rows []store.Transfer
	for i, state := range []store.TransferState{
		store.TransferPreparing, store.TransferDraining, store.TransferShipped, store.TransferHandedOff, store.TransferClaimed, store.TransferRouted, store.TransferDone, store.TransferAbandoned,
	} {
		row := store.Transfer{ID: drawn(), Home: "abcdefghijklmno" + string(rune('a'+i)), Host: host, From: from, To: to, State: state, KID: "kid", Predecessor: 7, Claimed: 8, Started: 1}
		if err := s.rows.AddTransfer(row); err != nil {
			t.Fatal(err)
		}
		rows = append(rows, row)
		for _, kind := range kinds {
			key := "group/transfers/" + row.ID + "/" + kind
			had[key] = "what one of the two said"
			bucket.Put(key, []byte(had[key]))
		}
	}
	claims := watches(bucket)
	s.again()
	time.Sleep(10 * s.Listens)
	for _, row := range rows {
		if is := s.transfer(row.ID); is != row {
			t.Errorf("it is %+v, and was %+v", is, row)
		}
		err := s.givesUp(t.Context(), row.ID)
		if !row.State.Finished() && !errors.Is(err, errOthers) || err == nil {
			t.Errorf("one that is %s is abandoned: %v", row.State, err)
		}
		if why := s.why(row.ID); (why == "") != row.State.Finished() {
			t.Errorf("one that is %s is so since %q", row.State, why)
		}
	}
	for key, text := range had {
		if is := bucket.Get(key); string(is) != text {
			t.Errorf("%s is %q", key, is)
		}
	}
	if len(claims.said) != 0 || len(lettersIn(bucket)) != len(had) {
		t.Errorf("it said %q", claims.said)
	}
}

// That a home does not come is heard before it was asked a place for, as it may
// be: what asks for that comes later, also to a node that was started again, and
// has none by it. It is refused, as whoever asks is told.
func TestAPlaceThatIsAskedForTooLateIsNotGiven(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.stops() // What it is made to say is of no transfer of its own.
	id := drawn()
	speaks(t, bucket, a, b.key.ID(), id, abandon, said{Home: home, Host: host})
	eventually(t, "it is heard", func() bool { return len(lettersIn(bucket)) == 0 }, b)
	late := func(what, id, host string, had int) {
		t.Helper()
		if row := b.transfer(id); row.State != store.TransferAbandoned || row.Home != home || row.Host != host || row.From != a.key.ID() || row.To != b.key.ID() {
			t.Errorf("%s: it is written down as %+v", what, row)
		}
		b.again()
		speaks(t, bucket, a, b.key.ID(), id, prepare, said{Home: home, Host: host, Bytes: 1})
		eventually(t, what+": it is refused", func() bool { return slices.Contains(lettersIn(bucket), "group/transfers/"+id+"/"+refused) }, b)
		time.Sleep(3 * b.Listens)
		if row := b.transfer(id); row.State != store.TransferAbandoned {
			t.Errorf("%s: it is %+v by then", what, row)
		}
		if rows, err := b.rows.Homes(); err != nil || len(rows) != had {
			t.Errorf("%s: there is %+v, %v", what, rows, err)
		}
	}
	late("abandoned", id, host, 0)
	// Nor by one that was refused, once why was heard and taken away, though there
	// is a place by then.
	const taken = "taken.example"
	there, err := b.Create(t.Context(), taken)
	if err != nil {
		t.Fatal(err)
	}
	id = drawn()
	speaks(t, bucket, a, b.key.ID(), id, prepare, said{Home: home, Host: taken, Bytes: 1})
	// It is written down before it is said.
	eventually(t, "it is refused", func() bool { return slices.Contains(lettersIn(bucket), "group/transfers/"+id+"/"+refused) }, b)
	time.Sleep(3 * b.Listens)
	if said := lettersIn(bucket); !slices.Contains(said, "group/transfers/"+id+"/"+refused) {
		t.Errorf("why is taken away before it was heard: %q", said)
	}
	if err := errors.Join(b.Node.Remove(t.Context(), there), a.host.Group.(*replica.Group).Letters(replica.Transfers).Delete(t.Context(), id, kinds...)); err != nil {
		t.Fatal(err)
	}
	late("refused", id, taken, 0)
}

// Whoever reads that a transfer was given up reads why, from the very moment that
// it is written down.
func TestWhyATransferWasGivenUpIsThereAsSoonAsThatIs(t *testing.T) {
	t.Parallel()
	_, a, b, home := two(t)
	whys := make(chan string, 8)
	a.wraps = func(rows Rows) Rows {
		return between{Rows: rows, begins: func() {}, moved: func(row store.Transfer) {
			if row.State == store.TransferAbandoned {
				whys <- a.why(row.ID)
			}
		}}
	}
	a.again()
	if _, err := b.Create(t.Context(), host); err != nil {
		t.Fatal(err)
	}
	begins(t, a, b, home, false)
	if why := <-whys; !strings.Contains(why, "another home has this name") {
		t.Errorf("it was given up since %q", why)
	}
}

// What the other node refused is taken away before what asked it: whichever of
// the two this node ends between, the rest goes too.
func TestARefusalIsNotLeftBehind(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	if _, err := b.Create(t.Context(), host); err != nil {
		t.Fatal(err)
	}
	// Of all that is to be taken away the first is, and nothing after it.
	var mu sync.Mutex
	gone := 0
	free := holds(bucket, func(method, key string, _ []byte) bool {
		mu.Lock()
		defer mu.Unlock()
		if method == "DELETE" && strings.HasPrefix(key, replica.Transfers) {
			gone++
			return gone > 1
		}
		return false
	})
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferAbandoned)
	eventually(t, "the first is gone", func() bool { mu.Lock(); defer mu.Unlock(); return gone > 1 }, a)
	a.again()
	free()
	eventually(t, "nothing is left of what was said", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
}

// refusing is a home that the other node does not take, since another has its name
// there, and what has that not be so any more.
func refusing(t *testing.T) (bucket *replicatest.Bucket, a, b *side, home string, room func()) {
	t.Helper()
	bucket, a, b, home = two(t)
	there, err := b.Create(t.Context(), host)
	if err != nil {
		t.Fatal(err)
	}
	return bucket, a, b, home, func() {
		t.Helper()
		if err := b.Node.Remove(t.Context(), there); err != nil {
			t.Fatal(err)
		}
	}
}

// stays fails unless the home is here as it was, and the other node has none of it
// and took it for refused.
func stays(t *testing.T, a, b *side, home, id string) {
	t.Helper()
	a.comes(id, store.TransferAbandoned)
	b.comes(id, store.TransferAbandoned)
	a.is(host)
	b.gone(home)
}

// A node looks at what the two have said, and by the time that it goes on by that the transfer is over and
// all of it was taken away. Nobody asks it anything then, and it says nothing more of that.
func TestWhatWasTakenAwayWhileItWasListedIsNotAnswered(t *testing.T) {
	t.Parallel()
	type does = func(method, key string, text []byte) bool
	tellsItsKey := func(*replicatest.Bucket) does { return puts(importKey) }
	// What begins a transfer goes first, and whoever fails at that has all of it stay.
	isTakenAway := func(bucket *replicatest.Bucket) does {
		return func(method, key string, _ []byte) bool {
			return method == http.MethodDelete && strings.HasSuffix(key, "/"+prepare) && bucket.Get("group/"+key) != nil
		}
	}
	begins := func(a, b *side, id string) {
		a.comes(id, store.TransferPreparing)
		b.comes(id, store.TransferPreparing)
	}
	leaves := func(a, b *side, id string) {
		b.comes(id, store.TransferDone)
		eventually(a.T, "the home is gone where it was", func() bool {
			all, err := a.rows.Homes()
			return err == nil && len(all) == 0
		}, a, b)
	}
	for name, test := range map[string]struct {
		// waits is what the storage does not do until the look has listed a message of the kind, and comes
		// how far the transfer comes before that.
		waits  func(*replicatest.Bucket) does
		sender bool
		comes  func(a, b *side, id string)
		kind   string
		// ends has the transfer be over, beside what waited.
		ends func(a, b *side, id string) error
	}{
		"no by the other node, which the sender gave up": {tellsItsKey, false, begins, prepare, func(a, _ *side, id string) error { return a.givesUp(a.Context(), id) }},
		"no by the other node, which said so already":    {tellsItsKey, false, begins, prepare, func(_, b *side, id string) error { return b.givesUp(b.Context(), id) }},
		"that nothing comes of it, by the sender":        {tellsItsKey, true, begins, prepare, func(a, _ *side, id string) error { return a.givesUp(a.Context(), id) }},
		"that it is open, by the other node":             {isTakenAway, false, leaves, handedOff, func(_, _ *side, _ string) error { return nil }},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			looks, other := b, a
			if test.sender {
				looks, other = a, b
			}
			free := holds(bucket, test.waits(bucket))
			id, err := a.Begin(t.Context(), home, b.key.ID(), false)
			if err != nil {
				t.Fatal(err)
			}
			test.comes(a, b, id)
			came, passes := looks.lists(test.kind)
			<-came
			if err := test.ends(a, b, id); err != nil {
				t.Fatal(err)
			}
			free()
			eventually(t, "nothing is left of what was said", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
			other.stops() // It would take away what is said again.
			looked := looks.looked.Load()
			passes()
			eventually(t, "that node has looked, and looked again", func() bool { return looks.looked.Load() >= looked+2 }, looks)
			if left := lettersIn(bucket); len(left) > 0 {
				t.Errorf("there is %v", left)
			}
		})
	}
}

// homesRead has something be done each time that a node reads which homes it has.
type homesRead struct {
	Rows
	before func()
}

func (r homesRead) Homes() ([]store.Home, error) {
	r.before()
	return r.Rows.Homes()
}

// What a node is asked is taken back while it finds out what to say. It answers what is asked still, and else
// says nothing: of a home that another node asks whether it has, and of a transfer that it began itself and
// knows nothing of any more, since hostd.db was put back.
func TestAQuestionThatWasTakenBackIsNotAnswered(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	// Each does here what a test has it do alone.
	a.Transfers.Stop()
	b.Transfers.Stop()
	asks, began := still(b.Transfers.Config), still(a.Transfers.Config)
	defer asks.Stop()
	defer began.Stop()
	for name, test := range map[string]struct {
		by           *Transfers
		to           *side
		kind, answer string
		body         said
	}{
		"it has the home":       {asks, a, confirm, routed, said{Generation: 1}},
		"it has not":            {asks, a, confirm, refused, said{Generation: 1000}},
		"nothing comes of that": {began, b, prepare, abandon, said{Bytes: 1}},
	} {
		for _, back := range []bool{false, true} {
			id, read := newID(), false
			test.body.Home, test.body.Host = home, host
			if err := test.by.box.Say(t.Context(), test.to.key.ID(), id, test.kind, test.body); err != nil {
				t.Fatal(err)
			}
			config := a.Transfers.Config
			config.Rows = homesRead{config.Rows, func() {
				read = true
				if back {
					if err := test.by.box.Kept.Delete(t.Context(), id, kinds...); err != nil {
						t.Error(err)
					}
				}
			}}
			answers := still(config)
			defer answers.Stop()
			if err := answers.begins(id, []string{test.kind}); err != nil || !read {
				t.Fatalf("%s: it finds out: %t, %v", name, read, err)
			}
			if said := bucket.Get("group/transfers/"+id+"/"+test.answer) != nil; said == back {
				t.Errorf("%s: taken back: %t, and there is %v", name, back, lettersIn(bucket))
			}
		}
	}
}

// The other node said no, and is away. The node that the home stays at knows nothing of that transfer any more,
// since hostd.db was put back, or said itself at that moment that nothing comes of it. It takes all away that
// was said, which that other node has no use for. But where it had sent what opens the home, that one learns
// by what is there who has the home, before the key to that goes: then all stays until it is back.
func TestWhatWasRefusedIsTakenAwayByTheNodeThatIsThere(t *testing.T) {
	t.Parallel()
	// Each also where that nothing comes of it cannot be written the first time.
	for name, test := range map[string]struct{ isKnown, isSent, isCutOff bool }{
		"put back":                                     {false, false, false},
		"put back, and it was sent":                    {false, true, false},
		"put back, and cut off":                        {false, false, true},
		"put back, and cut off, and it was sent":       {false, true, true},
		"at that moment":                               {true, false, false},
		"at that moment, and it was sent":              {true, true, false},
		"at that moment, and cut off":                  {true, false, true},
		"at that moment, and cut off, and it was sent": {true, true, true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			a.Transfers.Stop()
			b.Transfers.Stop()
			stays, other := still(a.Transfers.Config), still(b.Transfers.Config)
			defer stays.Stop()
			defer other.Stop()
			row := store.Transfer{ID: newID(), Home: home, Host: host, From: a.key.ID(), To: b.key.ID()}
			of := &under{Transfer: row}
			says := func(by *Transfers, kind string, body said) {
				if err := by.says(t.Context(), of, kind, body); err != nil {
					t.Fatal(err)
				}
			}
			says(stays, prepare, said{Bytes: 1})
			if test.isSent {
				none := int64(0)
				says(stays, bundle, said{KID: "a key", Bundle: []byte("sealed"), Generation: 1, AuthorityRev: &none})
			}
			err := other.ended(row)
			if err != nil {
				t.Fatal(err)
			}
			says(other, refused, said{Why: "there is no room"})
			free := func() {}
			if test.isCutOff {
				free = holds(bucket, puts(abandon))
			}
			if test.isKnown {
				if err := stays.ended(row); err != nil {
					t.Fatal(err)
				}
				err = stays.says(t.Context(), of, abandon, said{})
			} else {
				err = stays.looks()
			}
			if (err != nil) != test.isCutOff {
				t.Fatalf("that nothing comes of it is said: %v", err)
			}
			free()
			for range 3 {
				if err := stays.looks(); err != nil {
					t.Fatal(err)
				}
			}
			left := lettersIn(bucket)
			if test.isSent != slices.Contains(left, "group/transfers/"+row.ID+"/"+bundle) || !test.isSent && len(left) > 0 {
				t.Errorf("while the other node is away there is %v", left)
			}
			if test.isSent && !slices.Contains(left, "group/transfers/"+row.ID+"/"+abandon) {
				t.Errorf("the other node is not told: there is %v", left)
			}
			a.is(host)
			// It is back.
			if err := other.looks(); err != nil {
				t.Fatal(err)
			}
			if left := lettersIn(bucket); len(left) > 0 {
				t.Errorf("once it is back there is %v", left)
			}
		})
	}
}

// tellers is a node of which it is said what its teller has of a home: the key that something was sealed to, and
// what opens the home, by that opening, or nothing.
type tellers struct {
	Homes
	key  bool
	own  int64
	busy bool
}

func (h *tellers) Spent(_ context.Context, _ string, had homes.Had) (bool, error) {
	if h.busy {
		return false, homes.ErrAwake
	}
	return had.Unsent || !h.key || h.own >= had.Opening || had.Said >= had.Opening, nil
}

// This goes through every end of a transfer that is over, whatever each node knows by then, and has the storage
// stop at each request in turn. What opens the home and was sent goes only once the node that has the key to it
// has no use of it, or the home was open there, and by no list from before. All else goes with it, or stays.
func TestWhatOpensAHomeIsTakenAwayByOneRule(t *testing.T) {
	t.Parallel()
	for name, by := range map[string]end{
		"by the node that sent it":             {isSender: true, state: store.TransferAbandoned},
		"by the node that sent it, and is rid": {isSender: true, state: store.TransferDone},
		"by the one it was sent to":            {state: store.TransferAbandoned},
		"by that one, which knows nothing":     {isNew: true, state: store.TransferAbandoned},
	} {
		for _, isListedBefore := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, listed before: %t", name, isListedBefore), func(t *testing.T) {
				t.Parallel()
				by.goesThrough(t, isListedBefore)
			})
		}
	}
}

// end is who takes away what was said of a transfer that is over, and in which state that has it, or that it
// has no row of it.
type end struct {
	isSender, isNew bool
	state           store.TransferState
}

func (by end) goesThrough(t *testing.T, isListedBefore bool) {
	const opening = 5
	bucket, a, b, home := two(t)
	a.Transfers.Stop()
	b.Transfers.Stop()
	teller := &tellers{Homes: b.Node}
	config := b.Transfers.Config
	config.Homes = teller
	sender, receiver := still(a.Transfers.Config), still(config)
	defer sender.Stop()
	defer receiver.Stop()
	var requests, last atomic.Int64
	bucket.Breaks(func(r *http.Request) int {
		if requests.Add(1) > last.Load() {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	type knows struct {
		isRefused, isSent, isBusy bool
		// word is by which opening the sender says that it has the home, and own what opens it where it was sent
		// to: less than none is where it says nothing, and where the key is gone there.
		word, own int64
	}
	var all []knows
	for bits := range 8 {
		for _, word := range []int64{-1, 0, opening - 1, opening} {
			for _, own := range []int64{-1, 0, opening - 1, opening} {
				is := knows{bits&1 > 0, bits&2 > 0, bits&4 > 0, word, own}
				if by.isSender && (own != 0 || is.isBusy) || by.isNew && word < 0 || isListedBefore && !is.isSent {
					continue // There is no such thing.
				}
				all = append(all, is)
			}
		}
	}
	for _, is := range all {
		goes := !is.isSent || by.state == store.TransferDone || !by.isSender && (is.own < 0 || is.own >= opening || is.word >= opening)
		for stop, isStopped := int64(0), true; isStopped; stop++ {
			what := fmt.Sprintf("%+v, stopped after %d", is, stop)
			row := store.Transfer{ID: newID(), Home: home, Host: host, From: a.key.ID(), To: b.key.ID(), State: by.state}
			last.Store(math.MaxInt64)
			says := func(by *Transfers, kind string, body said) {
				if err := by.says(t.Context(), &under{Transfer: row}, kind, body); err != nil {
					t.Fatal(err)
				}
			}
			list := func() []string {
				all, err := sender.box.List(t.Context())
				if err != nil {
					t.Fatal(err)
				}
				return all[row.ID]
			}
			looks := func(there []string) error {
				if by.isSender {
					return sender.clears(row, there)
				} else if by.isNew && b.transfer(row.ID).ID == "" {
					return receiver.begins(row.ID, there)
				}
				return receiver.clears(row, there)
			}
			says(sender, prepare, said{Bytes: 1})
			if is.isRefused {
				says(receiver, refused, said{Why: "it is full"})
			}
			if is.word >= 0 {
				says(sender, abandon, said{Generation: is.word})
			}
			there := list()
			if is.isSent {
				none := int64(0)
				says(sender, bundle, said{KID: "k", Bundle: []byte("sealed"), Generation: opening, AuthorityRev: &none})
			}
			if !isListedBefore {
				there = list()
			}
			teller.key, teller.own, teller.busy = is.own >= 0, is.own, is.isBusy
			requests.Store(0)
			last.Store(stop)
			failed := looks(there)
			isStopped = requests.Load() > stop
			last.Store(math.MaxInt64)
			isThere := func() bool { return bucket.Get("group/transfers/"+row.ID+"/"+bundle) != nil }
			if is.isSent && is.isBusy && is.own >= 0 && !isThere() {
				t.Fatalf("%s: what opens the home is gone, and it is not known what is here", what)
			}
			teller.busy = false
			for range 3 {
				if there := list(); there != nil {
					if err := looks(there); err != nil {
						t.Fatalf("%s: %v", what, err)
					}
				}
			}
			left := list()
			// Where it was stopped after the refusal went, that is as if none had been there.
			isOver := by.state == store.TransferDone || !by.isSender && is.word >= 0 || by.isSender && is.isRefused && failed == nil
			switch {
			case !goes && !isThere():
				t.Fatalf("%s: what opens the home is gone, and there is %v", what, left)
			case goes && isOver && left != nil:
				t.Fatalf("%s: there is %v", what, left)
			case by.isSender && left != nil && !slices.Contains(left, abandon):
				t.Fatalf("%s: the other node is not told, and there is %v", what, left)
			}
			if err := sender.box.Kept.Delete(t.Context(), row.ID, kinds...); err != nil {
				t.Fatal(err)
			}
		}
	}
}

// The node that sent what opens the home lost it since, and the other one has its key still, and is barred. What
// was sent stays until somebody has the home: that is said there, and it goes once its operator removes the home.
func TestWhatWasSentStaysWhereTheSenderLostItsOwn(t *testing.T) {
	t.Parallel()
	for name, isLost := range map[string]bool{"it has lost it": true, "it has it": false} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := two(t)
			a.is(host)
			free := holds(bucket, offers)
			id := begins(t, a, b, home, false)
			at := "group/transfers/" + id + "/"
			eventually(t, "it was sent", func() bool { return bucket.Get(at+bundle) != nil && b.transfer(id).KID != "" }, a, b)
			a.stops()
			if told, err := b.Abandon(t.Context(), id, false); err != nil || b.state(home) != store.Barred {
				t.Fatalf("it is told %q, %v, and it is %s", told, err, b.state(home))
			}
			if isLost {
				teller := filepath.Join(a.root, "homes", home, "teller")
				files, err := os.ReadDir(teller)
				for _, one := range files {
					err = errors.Join(err, os.RemoveAll(filepath.Join(teller, one.Name())))
				}
				if err != nil {
					t.Fatal(err)
				}
			}
			free()
			a.starts()
			a.comes(id, store.TransferAbandoned)
			if !isLost {
				quiet(t, bucket, a, b)
				return
			}
			b.says(id, "may be the last that opens the home", "`cyfr-hostd home remove "+home+"`")
			looked := b.looked.Load()
			eventually(t, "it has looked, and looked again", func() bool { return b.looked.Load() >= looked+3 }, b)
			if bucket.Get(at+bundle) == nil {
				t.Errorf("what was sent is gone: there is %v", lettersIn(bucket))
			}
			if err := b.Node.Remove(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			quiet(t, bucket, a, b)
			eventually(t, "it says nothing more of that", func() bool { return !strings.Contains(b.why(id), "may be the last") }, b)
		})
	}
}

// The other node said no and did not hear that this arrived. It is no all the same:
// once the first has taken all away, what it asked is said again, with room for the
// home by then, and the home does not come.
func TestARefusalThatNobodyHeardOfIsOneAllTheSame(t *testing.T) {
	t.Parallel()
	bucket, a, b, home, room := refusing(t)
	var asked []byte
	bucket.Loses(func(key string, text []byte) bool {
		if strings.HasSuffix(key, "/"+prepare) {
			asked = slices.Clone(text)
		}
		return strings.HasSuffix(key, "/"+refused)
	})
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferAbandoned)
	if why := a.why(id); !strings.Contains(why, "another home has this name") {
		t.Errorf("it was given up since %q", why)
	}
	eventually(t, "nothing is left of what was said", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	bucket.Loses(nil)
	room()
	b.again()
	bucket.Put("group/transfers/"+id+"/"+prepare, asked)
	eventually(t, "nothing is left of what was said again", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	stays(t, a, b, home, id)
}

// What said no arrives late, when there is room for the home: it was no from the
// moment that it was decided, and no yes is said between.
func TestARefusalThatIsLateDoesNotMeetAnAcceptance(t *testing.T) {
	t.Parallel()
	bucket, a, b, home, room := refusing(t)
	first := make(chan []byte, 1)
	free := holds(bucket, func(method, key string, text []byte) bool {
		if !puts(refused)(method, key, text) {
			return false
		}
		select {
		case first <- slices.Clone(text):
		default:
		}
		return true
	})
	id := begins(t, a, b, home, false)
	late := <-first
	room()
	time.Sleep(5 * b.Listens)
	if row := b.transfer(id); row.State != store.TransferAbandoned || slices.Contains(lettersIn(bucket), "group/transfers/"+id+"/"+importKey) {
		t.Errorf("it comes after all: %+v, and there is %q", row, lettersIn(bucket))
	}
	if state := a.transfer(id).State; state != store.TransferPreparing {
		t.Errorf("it is %s before it heard", state)
	}
	free()
	stays(t, a, b, home, id)
	eventually(t, "nothing is left of what was said", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	// And once more, after all of it was taken away.
	bucket.Put("group/transfers/"+id+"/"+refused, late)
	eventually(t, "nothing is left of what came late", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	stays(t, a, b, home, id)
}

// The other node ended after it had written down that it does not take the home,
// and before it said so. It says so once it is there again, though it does not know
// why any more.
func TestARefusalIsSaidByTheNextNode(t *testing.T) {
	t.Parallel()
	bucket, a, b, home, room := refusing(t)
	// What the first one says is refused for good, and by what it says: it may be on its
	// way still as that node ends, and is there after that where anything may be.
	holds(bucket, func(method, key string, text []byte) bool {
		return puts(refused)(method, key, text) && strings.Contains(heard(t, text).Why, "another home has this name")
	})
	id := begins(t, a, b, home, false)
	b.comes(id, store.TransferAbandoned)
	if why := b.why(id); !strings.Contains(why, "another home has this name") {
		t.Errorf("there it is refused since %q", why)
	}
	b.stops()
	if state := a.transfer(id).State; state != store.TransferPreparing {
		t.Errorf("it is %s before it heard", state)
	}
	b.starts()
	a.comes(id, store.TransferAbandoned)
	if why := a.why(id); !strings.Contains(why, before) {
		t.Errorf("it was given up since %q", why)
	}
	room()
	stays(t, a, b, home, id)
	eventually(t, "nothing is left of what was said", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
}

// That a transfer was given up is not written, and what comes of it is another
// thing: the home goes all the way, or its operator has it stay. Why it was to be
// given up is nobody's to read then.
func TestWhyATransferWasNotGivenUpAfterAllIsForgotten(t *testing.T) {
	t.Parallel()
	for _, goes := range []bool{true, false} {
		t.Run(map[bool]string{true: "it goes", false: "it stays by another's word"}[goes], func(t *testing.T) {
			t.Parallel()
			bucket := replicatest.New(t)
			var keeps, failed atomic.Bool
			a := at(t, bucket, hosttest.Root(t, ""), func(_ *homes.Config, h *homes.Host) {
				h.Locus = locus{keeps: func() (bool, error) { return keeps.Load(), nil }}
			})
			b := at(t, bucket, hosttest.Root(t, ""), nil)
			trusts(t, a, b)
			home := a.makes(host)
			was := a.is(host)
			var free func()
			a.wraps = func(rows Rows) Rows {
				return between{Rows: rows, begins: func() {}, moves: func(row store.Transfer) error {
					if row.State != store.TransferAbandoned || failed.Swap(true) {
						return nil
					}
					keeps.Store(false)
					if !goes {
						free = holds(bucket, puts(bundle)) // It waits there for its operator.
					}
					return errors.New("the disk is full")
				}}
			}
			a.again()
			let := holds(bucket, puts(importKey))
			id := begins(t, a, b, home, false)
			b.comes(id, store.TransferPreparing)
			keeps.Store(true)
			let()
			if goes {
				arrives(t, bucket, a, b, home, id, was)
			} else {
				a.comes(id, store.TransferDraining)
				if err := a.givesUp(t.Context(), id); err != nil {
					t.Error(err)
				}
				free()
				b.comes(id, store.TransferAbandoned)
			}
			if why := a.why(id); !failed.Load() || why != "" {
				t.Errorf("it is %s since %q", a.transfer(id).State, why)
			}
		})
	}
}

// The storage was put back to the middle of the home's last opening, and the
// transfer is abandoned: the claim says still that the home was open, so the next
// transfer has the home send what the storage lacks before it goes.
func TestAHomeThatStaysIsNotTakenForSent(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	was := a.is(host)
	free := holds(bucket, offers)
	id := begins(t, a, b, home, false)
	a.comes(id, store.TransferShipped)
	middle := claimOf(t, bucket, home)
	middle.Open = true
	restores(t, bucket, middle)
	free()
	eventually(t, "it waits", func() bool { return strings.Contains(a.why(id), replica.ErrUnsettled.Error()) }, a)
	if err := a.givesUp(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	if claim := claimOf(t, bucket, home); !claim.Open || claim.Generation != middle.Generation {
		t.Errorf("its claim is %+v", claim)
	}
	b.comes(id, store.TransferAbandoned)
	last := a.transfer(id).Predecessor
	id = begins(t, a, b, home, false)
	arrives(t, bucket, a, b, home, id, was)
	if row := a.transfer(id); row.Predecessor <= last {
		t.Errorf("it went by opening %d with nothing sent since %d", row.Predecessor, last)
	}
}

// restores has the storage say that of the home's claim, whoever wrote it when.
func restores(t *testing.T, bucket *replicatest.Bucket, claim replica.Claim) {
	t.Helper()
	text, err := json.Marshal(claim)
	if err != nil {
		t.Fatal(err)
	}
	bucket.Put("group/homes/"+claim.Home+"/claim", text)
}

// The home was on the other node before and came back. The storage is put back to
// then while the home goes there again: what it says is of the first time, and has
// neither node take the home for handed over now.
func TestWhatTheStorageSaidTheFirstTimeIsNotHeededTheSecond(t *testing.T) {
	t.Parallel()
	for what, of := range map[string]func(a, b string, claim replica.Claim) bool{
		"its claim there": func(_, b string, claim replica.Claim) bool {
			return claim.Owner == b && claim.OfferedTo == "" && !claim.Open
		},
		"the offer it had by": func(a, b string, claim replica.Claim) bool { return claim.Owner == a && claim.OfferedTo == b },
	} {
		for when, one := range map[string]struct {
			refuses  func(method, key string, text []byte) bool
			from, to store.TransferState
		}{
			"before it is handed over": {offers, store.TransferShipped, store.TransferPreparing}, "after": {puts(handedOff), store.TransferHandedOff, store.TransferPreparing},
		} {
			t.Run(what+", "+when, func(t *testing.T) {
				t.Parallel()
				bucket, a, b, home := two(t)
				claims := watches(bucket)
				arrives(t, bucket, a, b, home, begins(t, a, b, home, false), a.is(host))
				arrives(t, bucket, b, a, home, begins(t, b, a, home, false), b.is(host))
				was := a.is(host)
				claims.mu.Lock()
				i := slices.IndexFunc(claims.all, func(claim replica.Claim) bool { return of(a.key.ID(), b.key.ID(), claim) })
				old := claims.all[i]
				claims.mu.Unlock()
				free := holds(bucket, one.refuses)
				id := begins(t, a, b, home, false)
				a.comes(id, one.from)
				now := claimOf(t, bucket, home)
				restores(t, bucket, old)
				free()
				waits := a
				if one.from == store.TransferHandedOff {
					waits = b
				}
				eventually(t, "it is found out", func() bool { return strings.Contains(waits.why(id), replica.ErrPutBack.Error()) }, a, b)
				if one.from == store.TransferShipped {
					if err := a.givesUp(t.Context(), id); !errors.Is(err, replica.ErrPutBack) || errors.Is(err, replica.ErrHanded) {
						t.Errorf("it is abandoned: %v", err)
					}
				}
				if from, to := a.transfer(id).State, b.transfer(id).State; from != one.from || to != one.to || claimOf(t, bucket, home).Write != old.Write {
					t.Errorf("it is %s and %s, by %+v", from, to, claimOf(t, bucket, home))
				}
				a.refuses("nobody has it by that")
				b.refuses("nobody has it by that")
				// Put right, it goes on.
				restores(t, bucket, now)
				arrives(t, bucket, a, b, home, id, was)
			})
		}
	}
}

// The same while the home is draining, where nothing of this transfer was handed
// over yet: it is not abandoned by what the storage said then, nor taken for handed
// over, though this node may not know how far the home was. Put right, it goes on.
func TestATransferThatDrainsIsNotTakenForHandedOver(t *testing.T) {
	t.Parallel()
	for what, of := range map[string]func(a, b string, claim replica.Claim) bool{
		"its claim there": func(_, b string, claim replica.Claim) bool {
			return claim.Owner == b && claim.OfferedTo == "" && !claim.Open
		},
		"the offer it had by": func(a, b string, claim replica.Claim) bool { return claim.Owner == a && claim.OfferedTo == b },
	} {
		for _, forgets := range []bool{false, true} {
			t.Run(what+map[bool]string{true: ", with nothing known of the last opening"}[forgets], func(t *testing.T) {
				t.Parallel()
				bucket, a, b, home := two(t)
				claims := watches(bucket)
				arrives(t, bucket, a, b, home, begins(t, a, b, home, false), a.is(host))
				arrives(t, bucket, b, a, home, begins(t, b, a, home, false), b.is(host))
				was := a.is(host)
				claims.mu.Lock()
				i := slices.IndexFunc(claims.all, func(claim replica.Claim) bool { return of(a.key.ID(), b.key.ID(), claim) })
				old := claims.all[i]
				claims.mu.Unlock()
				a.forgets = forgets
				a.again()
				free := holds(bucket, puts(bundle))
				id := begins(t, a, b, home, false)
				a.comes(id, store.TransferDraining)
				now := claimOf(t, bucket, home)
				restores(t, bucket, old)
				for range 2 {
					if err := a.givesUp(t.Context(), id); !errors.Is(err, replica.ErrPutBack) || errors.Is(err, replica.ErrHanded) {
						t.Errorf("it is abandoned: %v", err)
					}
				}
				if row := a.transfer(id); row.State != store.TransferDraining || claimOf(t, bucket, home).Write != old.Write {
					t.Errorf("it is %+v, by %+v", row, claimOf(t, bucket, home))
				}
				a.refuses("nobody has it by that")
				restores(t, bucket, now)
				if forgets {
					a.again()
				}
				free()
				arrives(t, bucket, a, b, home, id, was)
			})
		}
	}
}
