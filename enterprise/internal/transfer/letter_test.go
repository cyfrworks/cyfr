// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

func drawn() string {
	var id [16]byte
	_, _ = rand.Read(id[:])
	return hex.EncodeToString(id[:])
}

func signed(t *testing.T, by *identity.Key, m identity.Message, body any) []byte {
	t.Helper()
	text, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	m.Body = text
	if text, err = by.Sign(m); err != nil {
		t.Fatal(err)
	}
	return text
}

// Whoever can write to the bucket may put anything there. What is heeded is what
// the other node of the transfer signed, for this one, of that transfer, of its
// home and of its kind, and nothing else.
func TestNothingIsHeededButWhatTheOtherNodeSaid(t *testing.T) {
	t.Parallel()
	bucket := replicatest.New(t)
	a, b := at(t, bucket, hosttest.Root(t, ""), nil), at(t, bucket, hosttest.Root(t, ""), nil)
	third, stranger := at(t, bucket, hosttest.Root(t, ""), nil), at(t, bucket, hosttest.Root(t, ""), nil)
	trusts(t, a, b)
	trusts(t, third, b)
	const home = "abcdefghijklmnop"
	row := store.Transfer{ID: drawn(), Home: home, Host: host, From: a.key.ID(), To: b.key.ID(), State: store.TransferPreparing}
	right := identity.Message{From: a.key.ID(), To: b.key.ID(), Of: "transfer", Kind: handedOff, About: row.ID}
	none, less := int64(0), int64(-1)
	body := said{Home: home, Host: host, KID: "kid", Generation: 7, AuthorityRev: &none}
	hears := func(text []byte) *said {
		t.Helper()
		bucket.Put("group/transfers/"+row.ID+"/"+handedOff, text)
		heard, err := b.hears(t.Context(), row, handedOff)
		if err != nil {
			t.Fatal(err)
		}
		return heard
	}
	with := func(change func(*identity.Message)) identity.Message {
		m := right
		change(&m)
		return m
	}
	but := func(change func(*said)) said {
		s := body
		change(&s)
		return s
	}
	whole := signed(t, a.key, right, body)
	if heard := hears(whole); heard == nil || heard.Generation != 7 {
		t.Fatalf("what is right is heard as %+v", heard)
	}
	tampered := strings.Replace(string(whole), a.key.ID(), third.key.ID(), 1)
	var other struct {
		Message   map[string]any `json:"message"`
		Signature string         `json:"signature"`
	}
	if err := json.Unmarshal(whole, &other); err != nil {
		t.Fatal(err)
	}
	unsigned := strings.Replace(string(whole), other.Signature, strings.Repeat("A", len(other.Signature)-2)+"==", 1)
	for what, text := range map[string][]byte{
		"nothing": nil, "no message": []byte("{}"), "a part of one": whole[:len(whole)-1], "more than one": append(append([]byte{}, whole...), whole...),
		"one that nobody signed":                      []byte(unsigned),
		"one whose sender is another by now":          []byte(tampered),
		"another node's, that says it is this one's":  signed(t, third.key, right, body),
		"a stranger's, that says it is":               signed(t, stranger.key, right, body),
		"a stranger's own":                            signed(t, stranger.key, with(func(m *identity.Message) { m.From = stranger.key.ID() }), body),
		"a trusted node's that is not of it":          signed(t, third.key, with(func(m *identity.Message) { m.From = third.key.ID() }), body),
		"one to another node":                         signed(t, a.key, with(func(m *identity.Message) { m.To = third.key.ID() }), body),
		"one of a standby":                            signed(t, a.key, with(func(m *identity.Message) { m.Of = "standby" }), body),
		"one of another transfer":                     signed(t, a.key, with(func(m *identity.Message) { m.About = drawn() }), body),
		"one of another kind":                         signed(t, a.key, with(func(m *identity.Message) { m.Kind = prepare }), said{Home: home, Host: host}),
		"one of another kind, by its body":            signed(t, a.key, right, said{Home: home, Host: host}),
		"one of another home":                         signed(t, a.key, right, but(func(s *said) { s.Home = "ponmlkjihgfedcba" })),
		"one of another name":                         signed(t, a.key, right, but(func(s *said) { s.Host = "other.example" })),
		"one of no opening":                           signed(t, a.key, right, but(func(s *said) { s.Generation = 0 })),
		"one that lacks what was taken away":          signed(t, a.key, right, but(func(s *said) { s.AuthorityRev = nil })),
		"one with less than nothing taken away":       signed(t, a.key, right, but(func(s *said) { s.AuthorityRev = &less })),
		"one that has more to it":                     signed(t, a.key, right, but(func(s *said) { s.Why = "because" })),
		"one with a member that there is not":         signed(t, a.key, right, map[string]any{"home": home, "host": host, "kid": "kid", "generation": 7, "authority_rev": 0, "more": 1}),
		"one whose body is none":                      signed(t, a.key, right, "handed off"),
		"its own, sent back to the one that wrote it": signed(t, b.key, with(func(m *identity.Message) { m.From, m.To = b.key.ID(), a.key.ID() }), body),
	} {
		if heard := hears(text); heard != nil {
			t.Errorf("%s is heard as %+v", what, heard)
		}
	}
	// Two kinds have one body, and neither is said by the other.
	bucket.Put("group/transfers/"+row.ID+"/"+routed, signed(t, a.key, with(func(m *identity.Message) { m.Kind = claimed }), said{Home: home, Host: host, Generation: 8}))
	if heard, err := b.hears(t.Context(), row, routed); err != nil || heard != nil {
		t.Errorf("that it is claimed is heard as that it is open: %+v, %v", heard, err)
	}
	// A node that is trusted no more is not heard, whatever it said before.
	if err := b.rows.Untrust(a.key.ID()); err != nil {
		t.Fatal(err)
	}
	if heard := hears(whole); heard != nil {
		t.Errorf("one that is trusted no more is heard as %+v", heard)
	}
}

// Of each kind a body has what one has and nothing else.
func TestABodyIsOfItsKind(t *testing.T) {
	const home = "abcdefghijklmnop"
	key, some := &homes.Recipient{KID: "kid", Public: "key"}, int64(4)
	right := map[string]said{
		prepare: {Bytes: 5}, bundle: {KID: "kid", Bundle: []byte("sealed"), Generation: 7, AuthorityRev: &some}, handedOff: {KID: "kid", Generation: 7, AuthorityRev: &some}, abandon: {},
		refused: {Why: "no room"}, importKey: {Key: key}, claimed: {Generation: 8}, routed: {Generation: 8},
		confirm: {Generation: 8}, missing: {},
	}
	if len(right) != len(kinds) {
		t.Fatalf("there are %d kinds", len(kinds))
	}
	same := []string{claimed, routed, confirm}
	for kind, body := range right {
		body.Home, body.Host = home, host
		if kind == missing {
			body.Host = "" // Whoever says that does not know it.
		}
		for _, other := range kinds {
			alike := other == kind || slices.Contains(same, kind) && slices.Contains(same, other)
			// A home that has nothing on the disk yet is asked a place for all the same.
			alike = alike || kind == abandon && other == prepare
			// Who has a home stay says by which opening it has it, if it does.
			alike = alike || slices.Contains(same, kind) && other == abandon
			if body.Has(other) != alike {
				t.Errorf("the body of %q is one of %q: %v", kind, other, !alike)
			}
		}
		for what, change := range map[string]func(*said){"home": func(s *said) { s.Home = "one" }, "name": func(s *said) { s.Host = "a b" }} {
			wrong := body
			change(&wrong)
			if wrong.Has(kind) {
				t.Errorf("one of %q has no %s", kind, what)
			}
		}
	}
	if (said{Home: home, Host: host}).Has("else") {
		t.Error("there is a kind that there is not")
	}
}

// A node that this one does not trust has no home come here, and has none once
// what it said is said again of a transfer that is over.
func TestNoHomeComesByANodeThatIsNotTrusted(t *testing.T) {
	t.Parallel()
	bucket := replicatest.New(t)
	a, b := at(t, bucket, hosttest.Root(t, ""), nil), at(t, bucket, hosttest.Root(t, ""), nil)
	home := a.makes(host)
	was := a.is(host)
	if err := a.rows.Trust(b.key.ID(), b.key.Public()); err != nil {
		t.Fatal(err)
	}
	var first []byte
	claims := watches(bucket)
	id := begins(t, a, b, home, false)
	eventually(t, "it is said that it is not heeded", func() bool { return strings.Contains(b.log.String(), "is not heeded") }, b)
	if all, err := b.rows.Transfers(); err != nil || len(all) != 0 {
		t.Errorf("it holds %+v, %v", all, err)
	}
	first = bucket.Get("group/transfers/" + id + "/" + prepare)
	if strings.Count(b.log.String(), "is not heeded") != 1 {
		t.Errorf("it wrote down\n%s", b.log)
	}
	if err := b.rows.Trust(a.key.ID(), a.key.Public()); err != nil {
		t.Fatal(err)
	}
	arrives(t, bucket, a, b, home, id, was)

	// Somebody kept what was said, and says it again: nothing comes of it here,
	// and it is taken away.
	if err := b.Node.Remove(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	for i, text := range claims.said {
		var m struct{ Message identity.Message }
		if err := json.Unmarshal(text, &m); err != nil {
			t.Fatal(err)
		}
		if i == 0 && string(text) != string(first) {
			t.Error("the first that was said is another")
		}
		bucket.Put("group/transfers/"+id+"/"+m.Message.Kind, text)
	}
	eventually(t, "what was said again is gone", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	b.gone(home)
	if row := b.transfer(id); row.State != store.TransferDone {
		t.Errorf("it is %+v", row)
	}
}

// A node that is trusted sends the homes that it has, and no others: one that
// its claim does not name is not taken, and nothing is made of it.
func TestANodeSendsNoHomeButItsOwn(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	third := at(t, bucket, hosttest.Root(t, ""), nil)
	trusts(t, third, b)
	third.stops() // It would end what is said in its name, and that it began nothing of.
	for what, one := range map[string]struct{ id, home string }{"another's": {drawn(), home}, "nobody's": {drawn(), "abcdefghijklmnop"}} {
		bucket.Put("group/transfers/"+one.id+"/"+prepare, signed(t, third.key, identity.Message{From: third.key.ID(), To: b.key.ID(), Of: "transfer", Kind: prepare, About: one.id}, said{Home: one.home, Host: host}))
		eventually(t, what+" is refused", func() bool { return bucket.Get("group/transfers/"+one.id+"/"+refused) != nil }, b)
		eventually(t, what+" is over", func() bool { return b.transfer(one.id).State == store.TransferAbandoned }, b)
	}
	// What is there by an id that none is, is nothing.
	bucket.Put("group/transfers/..x/"+prepare, []byte("{}"))
	bucket.Put("group/transfers/stray", []byte("{}"))
	time.Sleep(3 * b.Listens)
	if all, err := b.rows.Homes(); err != nil || len(all) != 0 {
		t.Errorf("there is %+v, %v", all, err)
	}
	a.is(host)
}

// speaks has the node say something of the transfer, whatever it did.
func speaks(t *testing.T, bucket *replicatest.Bucket, by *side, to, id, kind string, body said) {
	t.Helper()
	bucket.Put("group/transfers/"+id+"/"+kind, signed(t, by.key, identity.Message{From: by.key.ID(), To: to, Of: "transfer", Kind: kind, About: id}, body))
}

// A trusted node that says what its home's claim does not is not believed: the
// claim alone has a home be somebody's, and no copy is deleted against it.
func TestTheClaimIsBelievedAndNoNodeAgainstIt(t *testing.T) {
	t.Parallel()
	t.Run("handed over, by one that did not", func(t *testing.T) {
		t.Parallel()
		bucket, a, b, home := two(t)
		was := a.is(host)
		free := holds(bucket, offers)
		id := begins(t, a, b, home, false)
		a.comes(id, store.TransferShipped)
		row := a.transfer(id)
		speaks(t, bucket, a, b.key.ID(), id, handedOff, said{Home: home, Host: host, KID: row.KID, Generation: row.Predecessor, AuthorityRev: new(int64)})
		eventually(t, "it is not believed", func() bool { return strings.Contains(b.why(id), "does not hand it to this node") }, b)
		if state := b.transfer(id).State; state != store.TransferPreparing {
			t.Errorf("it is %s", state)
		}
		b.refuses("nobody handed it over")
		free()
		arrives(t, bucket, a, b, home, id, was)
	})
	t.Run("not coming, by one that handed it over", func(t *testing.T) {
		t.Parallel()
		bucket, a, b, home := two(t)
		was := a.is(host)
		free := holds(bucket, puts(handedOff))
		id := begins(t, a, b, home, false)
		a.comes(id, store.TransferHandedOff)
		eventually(t, "it is signed over", func() bool { return a.signed(home).To == b.key.ID() }, a)
		speaks(t, bucket, a, b.key.ID(), id, abandon, said{Home: home, Host: host})
		// What is here of the home stays, and it comes, as the claim has it: by what was sent.
		eventually(t, "it is open there", func() bool { return b.state(home) == store.Open }, b)
		if is := b.is(host); is.Home != home || is.Teller.Keyring != was.Teller.Keyring {
			t.Errorf("it is another home: %+v", is.Teller)
		}
		free()
		arrives(t, bucket, a, b, home, id, was)
	})
	t.Run("open there, by one that never had it", func(t *testing.T) {
		t.Parallel()
		bucket, a, b, home := two(t)
		free := holds(bucket, puts(handedOff))
		id := begins(t, a, b, home, false)
		a.comes(id, store.TransferHandedOff)
		b.stops()
		free()
		for _, kind := range []string{claimed, routed} {
			speaks(t, bucket, b, a.key.ID(), id, kind, said{Home: home, Host: host, Generation: 1000})
		}
		eventually(t, "it is not believed", func() bool { return strings.Contains(a.why(id), "nothing of the home is deleted here") }, a)
		if rows, err := a.rows.Homes(); err != nil || len(rows) != 1 || rows[0].State != store.Moving {
			t.Errorf("there is %+v, %v", rows, err)
		}
	})
	t.Run("claimed, by an opening from before", func(t *testing.T) {
		t.Parallel()
		bucket, a, b, home := two(t)
		free := holds(bucket, puts(handedOff))
		id := begins(t, a, b, home, false)
		a.comes(id, store.TransferHandedOff)
		b.stops()
		free()
		speaks(t, bucket, b, a.key.ID(), id, claimed, said{Home: home, Host: host, Generation: a.transfer(id).Predecessor})
		eventually(t, "it is not believed", func() bool { return strings.Contains(a.why(id), "the last one here was") }, a)
		if state := a.transfer(id).State; state != store.TransferHandedOff {
			t.Errorf("it is %s", state)
		}
	})
}

// What the teller keeps was put back from before the home's last opening: the home
// does not go with that, and stays once it is abandoned.
func TestAKeyringThatWasPutBackDoesNotGo(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	free := holds(bucket, puts(importKey))
	id := begins(t, a, b, home, false)
	b.comes(id, store.TransferPreparing)
	if err := a.Node.Close(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if err := errors.Join(a.rows.Closed(home, store.Closed, store.Said{Generation: 1000}),
		os.WriteFile(filepath.Join(a.root, "homes", home, "home", "home.db"), []byte("1000"), 0o600)); err != nil {
		t.Fatal(err)
	}
	free()
	eventually(t, "it waits", func() bool { return strings.Contains(a.why(id), "it was put back") }, a)
	if state := a.transfer(id).State; state != store.TransferDraining {
		t.Errorf("it is %s", state)
	}
	if err := a.givesUp(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	b.comes(id, store.TransferAbandoned)
	a.is(host)
}
