// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/letters"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Each node ends at every step, before what it says next is there or after, and
// goes on from there as the next one: the other has what it is to have, and what
// the bucket was said to twice does nothing.
func TestAStandbyGoesOnWhereverEitherNodeEnded(t *testing.T) {
	t.Parallel()
	names := func(method, key string, text []byte) bool {
		return method == http.MethodPut && strings.HasSuffix(key, "/claim") && bytes.Contains(text, []byte(`"standby"`))
	}
	for what, one := range map[string]struct {
		refuses func(method, key string, text []byte) bool
		// is is whether it has come that far.
		is func(s *sides) bool
	}{
		"before its claim says so":                {names, func(s *sides) bool { return s.a.stand(s.home).State == store.StandbyNaming }},
		"before it was asked":                     {puts(appoint), func(s *sides) bool { return s.a.stand(s.home).State == store.StandbyNamed }},
		"before its key is there":                 {puts(importKey), func(s *sides) bool { return s.b.stand(s.home).KID != "" }},
		"before it is said what the teller keeps": {puts(current), func(s *sides) bool { return s.b.stand(s.home).KID != "" }},
		"before it is said how far it has come":   {puts(witness), func(s *sides) bool { return s.a.stand(s.home).WitnessSeq > 0 }},
		"before that is there":                    {puts(bundle), func(s *sides) bool { return s.b.stand(s.home).Now.Revision != "" }},
	} {
		for _, lost := range []bool{false, true} {
			t.Run(what+map[bool]string{true: ", as far as it knows"}[lost], func(t *testing.T) {
				t.Parallel()
				bucket, a, b, home := two(t)
				s := &sides{bucket, a, b, home}
				free := func() { bucket.Loses(nil) }
				if lost {
					// It is done, and nobody hears of that.
					bucket.Loses(func(key string, text []byte) bool {
						return one.refuses(http.MethodPut, strings.TrimPrefix(key, "group/"), text)
					})
				} else {
					free = holds(bucket, one.refuses)
				}
				go func() { _ = a.Appoint(t.Context(), home, b.key.ID()) }()
				eventually(t, "it has come so far", func() bool { return one.is(s) }, a, b)
				a.again()
				b.again()
				eventually(t, "it is so far still", func() bool { return one.is(s) || lost }, a, b)
				free()
				keeps(t, a, b, home)
				a.again()
				b.again()
				keeps(t, a, b, home)
			})
		}
	}
}

// The node that takes a home over ends once the home is claimed and before it is
// open. The next one opens it by itself, and by no other's word: it is this node's.
func TestAHomeThatWasClaimedOpensByItself(t *testing.T) {
	t.Parallel()
	for _, ends := range []bool{false, true} {
		t.Run(map[bool]string{true: "with its node", false: "alone"}[ends], func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			was := a.is()
			hearsOf(t, a, b, home, was.Generation)
			a.stops()
			b.stands(bucket, home, replica.SilentFor)
			fault := map[bool]string{true: "once silent-claimed", false: "once end-claimed"}[ends]
			plants(t, filepath.Join(b.root, "homes", home, "home", "fault"), fault)
			if ends {
				// It has claimed the home, and says nothing: its node ends meanwhile.
				go func() { _ = b.Standbys.TakeOver(t.Context(), home) }()
				eventually(t, "it is claimed", func() bool { return claimOf(t, bucket, home).Owner == b.key.ID() }, b)
				if b.stand(home).State != store.StandbyTaking || b.state(home) != store.Standby {
					t.Errorf("it is %s, by %+v", b.state(home), b.stand(home))
				}
				b.again()
			} else if err := b.Standbys.TakeOver(t.Context(), home); err == nil {
				t.Error("it says that it is open")
			}
			eventually(t, "it is this node's", func() bool { return b.stand(home).State == store.StandbyTaken }, b)
			if is := b.is(); is.Teller.Keyring != was.Teller.Keyring || is.Generation <= was.Generation {
				t.Errorf("it is %+v with %+v, and was %+v", is, is.Teller, was)
			}
		})
	}
}

// What comes is taken whole or not at all, however often it was cut off, and what
// was there before stays until then.
func TestWhatTheTellerKeepsIsTakenWhole(t *testing.T) {
	t.Parallel()
	for what, fault := range map[string]string{
		"it is cut off once it is there": "once cut", "it fails, and may not the next time": "once end 1 another teller holds --dir",
		"it is refused, and is sent again": "once end 78 bundle_unopened: it is another's",
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			before := b.keyring(home)
			was := a.is()
			hearsOf(t, a, b, home, was.Generation)
			free := holds(bucket, puts(bundle))
			if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
				t.Fatal(err)
			}
			eventually(t, "it knows that there is more", func() bool {
				row := b.stand(home)
				return row.Now == a.stand(home).Now && !row.Current()
			}, a, b)
			key := b.stand(home).KID
			plants(t, filepath.Join(b.root, "homes", home, "incoming", "custody-fault"), fault)
			if b.keyring(home) != before {
				t.Error("what it had is not there")
			}
			free()
			// With the other node gone once it has said it, what is there is all there is.
			if !strings.Contains(fault, "78") {
				eventually(t, "it is said", func() bool {
					text := bucket.Get(saidAt + b.stand(home).ID + "/" + bundle)
					return text != nil && heard(t, text).KID == key
				}, a, b)
				a.stops()
			}
			eventually(t, "it has it", func() bool {
				return b.stand(home).Current() && b.keyring(home) == a.keyring(home) && b.keyring(home) != before
			}, b)
		})
	}
}

// The same bundle is had again where the node ended before it wrote down that it
// has it, and one that is not what it is said to be takes nobody's place.
func TestWhatCameIsHadOnce(t *testing.T) {
	t.Parallel()
	_, a, b, home := two(t)
	row := store.Stand{ID: drawn(), Home: home, Host: host, Primary: a.key.ID(), Node: b.key.ID(), State: store.StandbyStanding, Started: 1}
	if err := b.Expect(t.Context(), homes.Leaving{ID: home, Host: host}, store.Standby, func(home store.Home, kept bool) error {
		return b.rows.StandBy(home, kept, nil, row, a.key.Public())
	}); err != nil {
		t.Fatal(err)
	}
	key, err := b.Await(t.Context(), home, row.ID, true, true)
	if err != nil {
		t.Fatal(err)
	}
	if again, err := b.Await(t.Context(), home, row.ID, false, false); err != nil || again != key {
		t.Errorf("it is another key, %+v, %v", again, err)
	}
	sealed, err := a.Seal(t.Context(), home, row.ID, key)
	if err != nil {
		t.Fatal(err)
	}
	wrong := sealed.Custody
	wrong.Revision = strings.Repeat("0", 32)
	if err := b.Receive(t.Context(), home, row.ID, sealed.Bundle, wrong); !errors.Is(err, homes.ErrBundle) || b.keyring(home) != "" {
		t.Errorf("what it is not said to be is had: %v", err)
	}
	for range 3 {
		if err := b.Receive(t.Context(), home, row.ID, sealed.Bundle, sealed.Custody); err != nil || b.keyring(home) != a.keyring(home) {
			t.Errorf("it is not had: %v", err)
		}
	}
	if err := b.Receive(t.Context(), home, row.ID, sealed.Bundle, wrong); !errors.Is(err, homes.ErrBundle) || b.keyring(home) != a.keyring(home) {
		t.Errorf("another is had in its place: %v", err)
	}
	if next, err := b.Await(t.Context(), home, row.ID, false, true); err != nil || next == key || b.keyring(home) != a.keyring(home) {
		t.Errorf("the next comes by %+v, %v", next, err)
	}
}

func drawn() string { return strings.ToLower(strings.Repeat("0123456789abcdef", 2)) }

// speaks has the node say something, whatever that is.
func speaks(t *testing.T, bucket *replicatest.Bucket, by *identity.Key, m identity.Message, body any) []byte {
	t.Helper()
	text, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	m.Body = text
	if text, err = by.Sign(m); err != nil {
		t.Fatal(err)
	}
	bucket.Put(saidAt+m.About+"/"+m.Kind, text)
	return text
}

// Whoever can write to the bucket may put anything there. What is heeded is what
// the other of the two nodes signed, for this one, of that standby, of its home and
// of its kind, and nothing else.
func TestNothingIsHeededButWhatTheOtherNodeSaid(t *testing.T) {
	t.Parallel()
	bucket := replicatest.New(t)
	a, b, third := at(t, bucket), at(t, bucket), at(t, bucket)
	trusts(t, a, b)
	trusts(t, third, b)
	const home = "abcdefghijklmnop"
	row := store.Stand{ID: drawn(), Home: home, Host: host, Primary: a.key.ID(), Node: b.key.ID(), State: store.StandbyStanding}
	right := identity.Message{From: a.key.ID(), To: b.key.ID(), Of: "standby", Kind: current, About: row.ID}
	body := said{Home: home, Host: host, Generation: 7, Revision: strings.Repeat("a", 32), Covers: 7, Seq: 3}
	hears := func() *said {
		t.Helper()
		heard, err := b.hears(t.Context(), row, current)
		if err != nil {
			t.Fatal(err)
		}
		return heard
	}
	speaks(t, bucket, a.key, right, body)
	if heard := hears(); heard == nil || !letters.Same(*heard, body) {
		t.Fatalf("what is right is heard as %+v", heard)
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
	for what, does := range map[string]func() []byte{
		"another trusted node's, that says it is this one's": func() []byte { return speaks(t, bucket, third.key, right, body) },
		"another trusted node's own": func() []byte {
			return speaks(t, bucket, third.key, with(func(m *identity.Message) { m.From = third.key.ID() }), body)
		},
		"one of a transfer": func() []byte {
			return speaks(t, bucket, a.key, with(func(m *identity.Message) { m.Of = "transfer" }), body)
		},
		"one to another node": func() []byte {
			return speaks(t, bucket, a.key, with(func(m *identity.Message) { m.To = third.key.ID() }), body)
		},
		"one of another home": func() []byte {
			return speaks(t, bucket, a.key, right, but(func(s *said) { s.Home = "ponmlkjihgfedcba" }))
		},
		"one of another name":     func() []byte { return speaks(t, bucket, a.key, right, but(func(s *said) { s.Host = "other.example" })) },
		"one of no revision":      func() []byte { return speaks(t, bucket, a.key, right, but(func(s *said) { s.Revision = "" })) },
		"one that has more to it": func() []byte { return speaks(t, bucket, a.key, right, but(func(s *said) { s.Why = "because" })) },
		"one of another standby": func() []byte {
			text := speaks(t, bucket, a.key, with(func(m *identity.Message) { m.About = strings.Repeat("1", 32) }), body)
			bucket.Put(saidAt+row.ID+"/"+current, text)
			return text
		},
		"one of another kind": func() []byte {
			text := speaks(t, bucket, a.key, with(func(m *identity.Message) { m.Kind = bundle }), body)
			bucket.Put(saidAt+row.ID+"/"+current, text)
			return text
		},
		"one that was changed on its way": func() []byte {
			text := speaks(t, bucket, a.key, right, body)
			text = bytes.Replace(text, []byte(a.key.ID()), []byte(third.key.ID()), 1)
			bucket.Put(saidAt+row.ID+"/"+current, text)
			return text
		},
	} {
		does()
		if heard := hears(); heard != nil {
			t.Errorf("%s is heard as %+v", what, heard)
		}
	}
}

// Of each kind a body has what one has and nothing else.
func TestABodyIsOfItsKind(t *testing.T) {
	const home = "abcdefghijklmnop"
	key, revision := &homes.Recipient{KID: "kid", Public: "key"}, strings.Repeat("a", 32)
	none, some, less := int64(0), int64(4), int64(-1)
	right := map[string][]said{
		appoint: {{Bytes: 5}, {}}, dismiss: {{}}, refused: {{Why: "no room"}}, importKey: {{Key: key}, {Key: key, Generation: 7, Revision: revision, Seq: 4}, {Key: key, WitnessSeq: 2}},
		current: {{Generation: 7, Revision: revision, Covers: 8, Seq: 1}}, bundle: {{KID: "kid", Bundle: []byte("sealed"), Generation: 7, Revision: revision}},
		witness: {{Generation: 7, AuthorityRev: &none, Seq: 1}, {Generation: 7, AuthorityRev: &some, Seq: 2}},
	}
	for what, body := range map[string]said{
		"no opening": {AuthorityRev: &some, Seq: 1}, "nothing of what was taken away": {Generation: 7, Seq: 1}, "less than nothing of it": {Generation: 7, AuthorityRev: &less, Seq: 1},
		"no place among those before": {Generation: 7, AuthorityRev: &some}, "what the teller keeps": {Generation: 7, AuthorityRev: &some, Seq: 1, Revision: revision},
	} {
		if body.Home, body.Host = home, host; body.Has(witness) {
			t.Errorf("one of how far a home has come has %s", what)
		}
	}
	if len(right) != len(kinds) {
		t.Errorf("there are %q", kinds)
	}
	for kind, all := range right {
		for _, body := range all {
			body.Home, body.Host = home, host
			for _, other := range kinds {
				// Nothing at all is what two kinds have.
				alike := other == kind || slices.ContainsFunc(right[other], func(one said) bool {
					one.Home, one.Host = home, host
					return letters.Same(one, body)
				}) || other == appoint && letters.Same(body, said{Home: home, Host: host})
				if body.Has(other) != alike {
					t.Errorf("a body of %s is one of %s: %v", kind, other, !alike)
				}
			}
			for what, change := range map[string]func(*said){"no home": func(s *said) { s.Home = "" }, "a path": func(s *said) { s.Home = "../../../claim" }, "no name": func(s *said) { s.Host = "" }} {
				wrong := body
				change(&wrong)
				if wrong.Has(kind) {
					t.Errorf("%s of %s is one", kind, what)
				}
			}
		}
	}
	if (said{Home: home, Host: host}).Has("else") {
		t.Error("there is a kind that there is not")
	}
}

// looked has it be known that the rows are read, as far as anybody waits for that.
type looked struct {
	Rows
	looks chan struct{}
}

func (r looked) Standbys() ([]store.Stand, error) {
	select {
	case r.looks <- struct{}{}:
	default:
	}
	return r.Rows.Standbys()
}

// A node is asked to stand by by whoever is not to: one that it does not trust, one
// that is not the home's by its claim, or that has another node stand by, and one
// whose word is old. Nothing is made there by any of it.
func TestANodeStandsByForNobodyWhoIsNotToAsk(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	third := at(t, bucket)
	// Each look at what other nodes say reads the rows once, between what is there and
	// what comes of it.
	looks := make(chan struct{})
	b.change = func(_ *homes.Config, c *Config) { c.Rows = looked{c.Rows, looks} }
	b.again()
	ask := func(by, to *side, id string) identity.Message {
		return identity.Message{From: by.key.ID(), To: to.key.ID(), Of: "standby", Kind: appoint, About: strings.Repeat(id, 32)}
	}
	body := said{Home: home, Host: host, Bytes: 1}
	nothing := func(what string) {
		t.Helper()
		// One that was at it is through, one that began after is, and the next is at it.
		for range 3 {
			select {
			case <-looks:
			case <-time.After(15 * time.Second):
				t.Fatalf("%s: it does not look", what)
			}
		}
		if row, state := b.stand(home), b.state(home); row.ID != "" || state != "" {
			t.Errorf("%s: it is %q, by %+v", what, state, row)
		}
	}
	if err := a.Node.Close(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	// The claim is as it is to be, and whoever asks is not.
	changes(t, bucket, home, func(c *replica.Claim) { c.Standby = b.key.ID() })
	speaks(t, bucket, third.key, ask(third, b, "1"), body)
	nothing("one that is not trusted")
	if err := b.rows.Trust(third.key.ID(), third.key.Public()); err != nil {
		t.Fatal(err)
	}
	nothing("one that does not have it")
	// Whoever asks is the one who may, and the claim is not as it is to be.
	changes(t, bucket, home, func(c *replica.Claim) { c.Standby = "" })
	speaks(t, bucket, a.key, ask(a, b, "2"), body)
	nothing("its claim names nobody")
	changes(t, bucket, home, func(c *replica.Claim) { c.Standby = third.key.ID() })
	nothing("its claim names another")
	if strings.Count(b.log.String(), "is not heeded") != 2 {
		t.Errorf("it wrote down\n%s", b.log)
	}
	// What is said between two others is read once.
	speaks(t, bucket, a.key, ask(a, third, "3"), body)
	eventually(t, "it is another's", func() bool { return b.box.Elsewhere(strings.Repeat("3", 32)) }, b)
	changes(t, bucket, home, func(c *replica.Claim) { c.Standby = b.key.ID() })
	eventually(t, "it stands by", func() bool { return b.stand(home).State == store.StandbyStanding }, b)
	if row := b.stand(home); row.ID != strings.Repeat("2", 32) || row.Primary != a.key.ID() {
		t.Errorf("it is %+v", row)
	}
}

// What asked a node to stand by, and that has ended since, is put there again by
// whoever kept it: it does not stand by, and says so.
func TestWhatIsOverDoesNotBeginAgain(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	key := saidAt + a.stand(home).ID + "/" + appoint
	asked := bytes.Clone(bucket.Get(key))
	if err := a.Clear(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	clears(t, &sides{bucket, a, b, home})
	trusts(t, a, b)
	for _, up := range []*side{a, b} {
		other := map[*side]*side{a: b, b: a}[up]
		other.stops()
		bucket.Put(key, asked)
		eventually(t, "it is answered", func() bool {
			return slices.ContainsFunc(lettersIn(bucket), func(one string) bool {
				return strings.HasSuffix(one, "/"+refused) || strings.HasSuffix(one, "/"+dismiss)
			})
		}, up)
		other.starts()
		eventually(t, "nothing is left of it", func() bool { return len(lettersIn(bucket)) == 0 }, a, b)
	}
	b.gone(home)
}

// A node that has no place for the home says so, and the home's claim names nobody
// again.
func TestANodeThatDoesNotStandBySaysWhy(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	if _, err := b.Create(t.Context(), host); err != nil {
		t.Fatal(err)
	}
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is over", func() bool { return a.stand(home).State == store.StandbyCleared && len(lettersIn(bucket)) == 0 }, a, b)
	if why := a.listed(home).Why; !strings.Contains(why, "another home has this name") {
		t.Errorf("it is over since %q", why)
	}
	if claim := claimOf(t, bucket, home); claim.Standby != "" {
		t.Errorf("its claim is %+v", claim)
	}
	a.is()
}

// Whoever has the bucket puts back what was there: a claim by which the home was the
// other node's before, one that names it without its ever having been taken over,
// and what was said of an earlier opening. Nobody opens the home by any of it, and
// what is known of the last opening stays.
func TestWhatIsPutBackIsNotTakenForNew(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	key := saidAt + a.stand(home).ID + "/" + current
	old := bytes.Clone(bucket.Get(key))
	was := a.is()
	if err := a.Node.Close(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if is := a.is(); is.Generation <= was.Generation {
		t.Fatalf("it is %+v, and was %+v", is, was)
	}
	last := claimOf(t, bucket, home).Generation
	hearsOf(t, a, b, home, last)
	a.stops()
	known := b.stand(home)
	bucket.Put(key, old)
	time.Sleep(8 * b.Looks)
	if is := b.stand(home); is != known {
		t.Errorf("it is %+v, and was %+v", is, known)
	}
	stays := func(what string) {
		t.Helper()
		eventually(t, what+": it is found out", func() bool { return strings.Contains(b.listed(home).Why, errForged.Error()) }, b)
		if b.state(home) != store.Standby || b.stand(home).State != store.StandbyStanding {
			t.Errorf("%s: it is %s, by %+v", what, b.state(home), b.stand(home))
		}
	}
	now := bytes.Clone(bucket.Get(claimKey(home)))
	changes(t, bucket, home, func(c *replica.Claim) { c.Owner, c.Standby = b.key.ID(), "" })
	stays("of an earlier stay there")
	a.starts()
	eventually(t, "it is found out where it was", func() bool { return strings.Contains(a.listed(home).Why, replica.ErrPutBack.Error()) }, a)
	if row := a.stand(home); row.State != store.StandbyNamed {
		t.Errorf("it is %+v", row)
	}
	bucket.Put(claimKey(home), now)
	keeps(t, a, b, home)

	// A node that has nothing of what the teller keeps has taken nothing over.
	bucket, a, b, home = two(t)
	holds(bucket, puts(bundle))
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it stands by", func() bool { return b.stand(home).Covers > 0 }, a, b)
	a.stops()
	changes(t, bucket, home, func(c *replica.Claim) { c.Owner, c.Standby, c.Generation = b.key.ID(), "", c.Generation+1 })
	stays("without a keyring")
}

// Whoever has the bucket has the home's claim name the node that stands by, which has
// all that it is to have, and was never told to take the home over. It is not opened
// by that, now or once that node was started again, nor is what is there deleted.
func TestAHomeIsNotOpenedByAClaimThatNobodyHereAskedFor(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	hearsOf(t, a, b, home, a.is().Generation)
	keyring := b.keyring(home)
	a.stops()
	now := bytes.Clone(bucket.Get(claimKey(home)))
	changes(t, bucket, home, func(c *replica.Claim) {
		c.Owner, c.Standby, c.Generation, c.Open = b.key.ID(), "", c.Generation+1, true
	})
	forged := bytes.Clone(bucket.Get(claimKey(home)))
	for range 2 {
		eventually(t, "it is said", func() bool { return b.listed(home).Why == errForged.Error() }, b)
		time.Sleep(8 * b.Looks)
		if b.state(home) != store.Standby || b.stand(home).State != store.StandbyStanding || b.Opening(home) || !bytes.Equal(bucket.Get(claimKey(home)), forged) {
			t.Errorf("it is %s, by %+v", b.state(home), b.stand(home))
		}
		b.tries(bucket, home, "by that claim", errUnnamed.Error())
		if err := b.Standbys.Clear(t.Context(), home); !errors.Is(err, errForged) || b.keyring(home) != keyring {
			t.Errorf("what is there is deleted: %v", err)
		}
		b.again()
	}
	bucket.Put(claimKey(home), now)
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Error(err)
	}
}

// A takeover began and is not over: what was written for it may be done later. Until
// the claim is of another version the home is not given up here, whoever asks and
// however often this node was started, and the takeover may be gone on with.
func TestAHomeThatIsBeingTakenOverIsNotGivenUp(t *testing.T) {
	t.Parallel()
	begun := func(t *testing.T) (s *sides, free func()) {
		t.Helper()
		bucket, a, b, home := pair(t)
		a.stops()
		b.stands(bucket, home, replica.SilentFor)
		free = holds(bucket, func(method, key string, _ []byte) bool {
			return method == http.MethodPut && strings.HasSuffix(key, "/claim")
		})
		_, version, err := b.host.Group.(*replica.Group).Claim(t.Context(), home)
		if err != nil {
			t.Fatal(err)
		}
		if err := b.Standbys.TakeOver(t.Context(), home); err == nil {
			t.Fatal("it is taken over with nothing written")
		}
		for range 2 {
			if row := b.stand(home); row.State != store.StandbyTaking || row.Pinned != version {
				t.Errorf("it is %+v, and the claim is of %s", row, version)
			}
			if err := b.Standbys.Clear(t.Context(), home); err == nil || !strings.Contains(err.Error(), "began to take the home over") {
				t.Errorf("it is given up: %v", err)
			}
			b.again()
		}
		// Nor by the other node's word, while the claim does not say so too.
		speaks(t, bucket, a.key, identity.Message{From: a.key.ID(), To: b.key.ID(), Of: "standby", Kind: dismiss, About: b.stand(home).ID}, said{Home: home, Host: host})
		time.Sleep(8 * b.Looks)
		if b.state(home) != store.Standby || b.stand(home).State != store.StandbyTaking {
			t.Errorf("it is %s, by %+v", b.state(home), b.stand(home))
		}
		return &sides{bucket, a, b, home}, free
	}
	t.Run("it is gone on with", func(t *testing.T) {
		t.Parallel()
		s, free := begun(t)
		free()
		s.b.tries(s.bucket, s.home, "at once", "since this node began to watch")
		s.b.stands(s.bucket, s.home, replica.SilentFor)
		if err := s.b.Standbys.TakeOver(t.Context(), s.home); err != nil {
			t.Fatal(err)
		}
		if row := s.b.stand(s.home); row.State != store.StandbyTaken || row.Pinned != "" {
			t.Errorf("it is %+v", row)
		}
		s.b.is()
	})
	t.Run("what was written is done late", func(t *testing.T) {
		t.Parallel()
		s, free := begun(t)
		free()
		changes(t, s.bucket, s.home, func(c *replica.Claim) { c.Owner, c.Standby, c.Generation = s.b.key.ID(), "", c.Generation+1 })
		eventually(t, "it is this node's", func() bool { return s.b.stand(s.home).State == store.StandbyTaken }, s.b)
		s.b.is()
	})
	t.Run("the claim is another", func(t *testing.T) {
		t.Parallel()
		s, free := begun(t)
		free()
		if err := s.b.box.Delete(t.Context(), s.b.stand(s.home).ID, dismiss); err != nil {
			t.Fatal(err)
		}
		changes(t, s.bucket, s.home, func(*replica.Claim) {})
		eventually(t, "it stands by again", func() bool { row := s.b.stand(s.home); return row.State == store.StandbyStanding && row.Pinned == "" }, s.b)
		if err := s.b.Standbys.Clear(t.Context(), s.home); err != nil {
			t.Error(err)
		}
		s.b.gone(s.home)
	})
}

// What was said of one opening is put there again within that very opening: the one
// before does not take the place of the last, whether or not that has come, and the
// last is waited for before anything is done by it.
func TestWhatWasSaidBeforeInOneOpeningIsOld(t *testing.T) {
	t.Parallel()
	for _, came := range []bool{true, false} {
		t.Run(map[bool]string{true: "the last came", false: "the last did not come"}[came], func(t *testing.T) {
			t.Parallel()
			bucket, a, b, home := pair(t)
			was := a.is()
			hearsOf(t, a, b, home, was.Generation)
			key := saidAt + a.stand(home).ID + "/" + current
			first := bytes.Clone(bucket.Get(key))
			free := func() {}
			if !came {
				free = holds(bucket, puts(bundle))
			}
			if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
				t.Fatal(err)
			}
			eventually(t, "it knows of the other", func() bool {
				row := b.stand(home)
				return row.Now == a.stand(home).Now && row.Now.Revision != heard(t, first).Revision && row.Current() == came
			}, a, b)
			a.stops()
			free()
			known, last := b.stand(home), bytes.Clone(bucket.Get(key))
			if one, other := heard(t, first), heard(t, last); one.Seq >= other.Seq || one.Covers != other.Covers || one.Generation != other.Generation {
				t.Fatalf("it said %+v, and then %+v", one, other)
			}
			bucket.Put(key, first)
			b.stands(bucket, home, replica.SilentFor)
			time.Sleep(8 * b.Looks)
			b.tries(bucket, home, "by what is old", "it was put back")
			if is := b.stand(home); is.Now != known.Now || is.Seq != known.Seq || is.Holds != known.Holds {
				t.Errorf("it is %+v, and was %+v", is, known)
			}
			bucket.Put(key, last)
			if !came {
				b.tries(bucket, home, "without the last", "kept something else since")
			} else if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
				t.Error(err)
			}
		})
	}
}

// The storage has what was said last, and this node did not hear of it: it is asked
// as the home is to be taken over, and not only now and then.
func TestWhatWasSaidLastIsAskedForAtTheTakeover(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	was := a.is()
	hearsOf(t, a, b, home, was.Generation)
	id := a.stand(home).ID
	reads := func(method, key string, _ []byte) bool {
		return method == http.MethodGet && strings.HasSuffix(key, "/"+current)
	}
	free := holds(bucket, reads)
	if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is said", func() bool { return heard(t, bucket.Get(saidAt+id+"/"+current)).Seq > b.stand(home).Seq }, a)
	a.stops()
	// It looks again so late that a takeover is before that.
	eventually(t, "it waits", func() bool { return strings.Contains(b.listed(home).Why, "does not answer") }, b)
	b.stops()
	b.change = func(_ *homes.Config, c *Config) { c.Looks, c.Silent = time.Hour, time.Nanosecond }
	b.starts()
	eventually(t, "it has looked once", func() bool { return b.listed(home).Why != "" }, b)
	_, _, _ = b.looksAt(t.Context(), b.only(), home)
	b.tries(bucket, home, "with nothing heard", "what the home's teller kept last is not known")
	free()
	b.tries(bucket, home, "with another said", "kept something else since")
}

// The home's own node was put back from a snapshot, hostd.db with it: what it says
// next is later than all it ever said, by what the other node heard.
func TestANodeThatWasPutBackCountsOn(t *testing.T) {
	t.Parallel()
	_, a, b, home := pair(t)
	for range 3 {
		if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
			t.Fatal(err)
		}
		a.again()
		keeps(t, a, b, home)
	}
	row := a.stand(home)
	row.Seq = 1
	if err := a.rows.MoveStand(row); err != nil {
		t.Fatal(err)
	}
	last := b.stand(home).Seq
	a.stops()
	if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
		t.Fatal(err)
	}
	a.starts()
	eventually(t, "it is heard", func() bool { return b.stand(home).Seq > last }, a, b)
	keeps(t, a, b, home)
}

// The teller at the home's own node was put back, and what it keeps is sealed to a
// key that is new: no teller here ever serves less than it has.
func TestWhatIsOlderDoesNotTakeThePlaceOfWhatIsHere(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	floor := filepath.Join(a.root, "homes", home, "teller", "floor")
	old, err := os.ReadFile(floor)
	if err != nil {
		t.Fatal(err)
	}
	was := a.is()
	hearsOf(t, a, b, home, was.Generation)
	if err := a.Node.Close(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	keeps(t, a, b, home)
	row := b.stand(home)
	a.Standbys.Stop()
	b.Standbys.Stop()
	if err := os.WriteFile(floor, old, 0o600); err != nil {
		t.Fatal(err)
	}
	key, err := b.Await(t.Context(), home, row.ID, false, false)
	if err != nil {
		t.Fatal(err)
	}
	sealed, err := a.Seal(t.Context(), home, row.ID, key)
	if err != nil || sealed.Generation >= row.Holds.Generation {
		t.Fatalf("it is of %+v, %v", sealed.Custody, err)
	}
	stays := func(what string) {
		t.Helper()
		if is, err := b.Holds(t.Context(), home); err != nil || is != row.Holds {
			t.Errorf("%s: it has %+v, %v, and had %+v", what, is, err, row.Holds)
		}
	}
	if err := b.Receive(t.Context(), home, row.ID, sealed.Bundle, sealed.Custody); !errors.Is(err, homes.ErrBundle) {
		t.Errorf("it is taken: %v", err)
	}
	stays("by the machine")
	// And it is not even tried where the node knows.
	b.again()
	// The key that it waited by was used up, and it makes another as it starts.
	eventually(t, "it waits by a key", func() bool { is := b.stand(home).KID; return is != "" && is != key.KID }, b)
	kid := b.stand(home).KID
	speaks(t, bucket, a.key, identity.Message{From: a.key.ID(), To: b.key.ID(), Of: "standby", Kind: current, About: row.ID},
		said{Home: home, Host: host, Generation: row.Now.Generation, Revision: strings.Repeat("a", 32), Covers: row.Covers, Seq: row.Seq + 100})
	speaks(t, bucket, a.key, identity.Message{From: a.key.ID(), To: b.key.ID(), Of: "standby", Kind: bundle, About: row.ID},
		said{Home: home, Host: host, KID: kid, Bundle: sealed.Bundle, Generation: sealed.Generation, Revision: sealed.Revision})
	eventually(t, "it waits by another", func() bool { is := b.stand(home).KID; return is != "" && is != kid }, b)
	stays("by what was said")
	if !strings.Contains(b.log.String(), "it was put back where the home is") {
		t.Errorf("it wrote down\n%s", b.log)
	}
}

// asked are homes that something is done with as they are asked.
type asked struct {
	Homes
	seals   func()
	follows func(context.Context)
}

func (h asked) Seal(ctx context.Context, id, standby string, to homes.Recipient) (homes.Sealed, error) {
	if h.seals != nil {
		h.seals()
	}
	return h.Homes.Seal(ctx, id, standby, to)
}

func (h asked) Follow(ctx context.Context, id string, heard func(store.Custody)) error {
	if h.follows == nil {
		return h.Homes.Follow(ctx, id, heard)
	}
	h.follows(ctx)
	return ctx.Err()
}

// What the teller keeps is another by the time that it is sealed, whoever has heard
// of that: it is said before it is there each time, so nothing comes that is ahead of
// what was said.
func TestWhatIsSealedIsSaidFirst(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	a.wraps = func(is Homes) Homes {
		left := 3
		return asked{Homes: is, seals: func() {
			if left--; left >= 0 {
				if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
					t.Error(err)
				}
			}
		}}
	}
	a.again()
	var mu sync.Mutex
	var last said
	bundles := 0
	bucket.Sees(func(key string, text []byte) {
		mu.Lock()
		defer mu.Unlock()
		switch {
		case strings.HasSuffix(key, "/"+current):
			is := heard(t, text)
			if is.Seq <= last.Seq {
				t.Errorf("it said %+v after %+v", is, last)
			}
			last = is
		case strings.HasPrefix(key, saidAt) && strings.HasSuffix(key, "/"+bundle):
			if is := heard(t, text); is.custody() != last.custody() {
				t.Errorf("there is %+v, and %+v was said", is.custody(), last.custody())
			}
			bundles++
		}
	})
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	keeps(t, a, b, home)
	mu.Lock()
	defer mu.Unlock()
	if bundles == 0 {
		t.Error("nothing was sealed")
	}
}

// Whoever follows the home's teller ends as soon as nobody stands by any more, and
// not only with the teller.
func TestNobodyFollowsATellerForAStandbyThatIsOver(t *testing.T) {
	t.Parallel()
	_, a, _, home := pair(t)
	var mu sync.Mutex
	began, going := 0, 0
	a.wraps = func(is Homes) Homes {
		return asked{Homes: is, follows: func(ctx context.Context) {
			count := func(by int) { mu.Lock(); defer mu.Unlock(); going += by; began++ }
			count(1)
			<-ctx.Done()
			count(-1)
		}}
	}
	a.again()
	is := func(want int) func() bool {
		return func() bool { mu.Lock(); defer mu.Unlock(); return began > 0 && going == want }
	}
	eventually(t, "it is followed", is(1), a)
	if err := a.Standbys.Clear(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	eventually(t, "nobody follows it", is(0), a)
}
