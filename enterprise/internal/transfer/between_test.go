// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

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
}

func (r between) Send(t store.Transfer, to ed25519.PublicKey) error {
	r.begins()
	return r.Rows.Send(t, to)
}

func (r between) Expect(home store.Home, t store.Transfer, from ed25519.PublicKey) error {
	r.begins()
	return r.Rows.Expect(home, t, from)
}

func (r between) MoveTransfer(t store.Transfer) error {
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
	if err := a.Abandon(t.Context(), id); err != nil {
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
		err := s.Abandon(t.Context(), row.ID)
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
// has none by it.
func TestAPlaceThatIsAskedForTooLateIsNotGiven(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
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
		eventually(t, what+": it is taken away", func() bool { return len(lettersIn(bucket)) == 0 }, b)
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
	eventually(t, "it is refused", func() bool { return b.transfer(id).State == store.TransferAbandoned }, b)
	time.Sleep(3 * b.Listens)
	if said := lettersIn(bucket); !slices.Contains(said, "group/transfers/"+id+"/"+refused) {
		t.Errorf("why is taken away before it was heard: %q", said)
	}
	if err := errors.Join(b.Node.Remove(t.Context(), there), a.host.Group.(*replica.Group).Letters().Delete(t.Context(), id, kinds...)); err != nil {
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
		if method == "DELETE" && strings.HasPrefix(key, letters) {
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
