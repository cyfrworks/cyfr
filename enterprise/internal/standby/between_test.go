// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"path/filepath"
	"slices"
	"strings"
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
			eventually(t, "it hears of the opening", func() bool { return b.stand(home).Holds.Generation == was.Generation }, a, b)
			a.stops()
			b.stands(bucket, home, SilentFor)
			fault := map[bool]string{true: "once silent-claimed", false: "once end-claimed"}[ends]
			plants(t, filepath.Join(b.root, "homes", home, "home", "fault"), fault)
			if ends {
				// It has claimed the home, and says nothing: its node ends meanwhile.
				go func() { _ = b.Standbys.TakeOver(t.Context(), home) }()
				eventually(t, "it is claimed", func() bool { return claimOf(t, bucket, home).Owner == b.key.ID() }, b)
				if b.stand(home).State != store.StandbyStanding || b.state(home) != store.Standby {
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
			eventually(t, "it hears of the opening", func() bool { return b.stand(home).Holds.Generation == was.Generation }, a, b)
			free := holds(bucket, puts(bundle))
			if err := fakehome.Rotates(filepath.Join(a.root, "homes", home, "teller")); err != nil {
				t.Fatal(err)
			}
			eventually(t, "it knows that there is more", func() bool { return b.stand(home).Now == a.stand(home).Now && !b.stand(home).Current() }, a, b)
			key := b.stand(home).KID
			plants(t, filepath.Join(b.root, "homes", home, "incoming", "custody-fault"), fault)
			if b.keyring(home) != before {
				t.Error("what it had is not there")
			}
			free()
			// With the other node gone once it has said it, what is there is all there is.
			if !strings.Contains(fault, "78") {
				eventually(t, "it is said", func() bool {
					said := new(said)
					var whole struct {
						Message struct{ Body []byte } `json:"message"`
					}
					return json.Unmarshal(bucket.Get(saidAt+b.stand(home).ID+"/"+bundle), &whole) == nil && json.Unmarshal(whole.Message.Body, said) == nil && said.KID == key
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
	if err := b.Expect(t.Context(), homes.Leaving{ID: home, Host: host}, store.Standby, func(home store.Home) error {
		return b.rows.StandBy(home, row, a.key.Public())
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
	right := identity.Message{From: a.key.ID(), To: b.key.ID(), Kind: current, About: row.ID}
	body := said{Home: home, Host: host, Generation: 7, Revision: strings.Repeat("a", 32), Covers: 7}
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
	right := map[string][]said{
		appoint: {{Bytes: 5}, {}}, dismiss: {{}}, refused: {{Why: "no room"}}, importKey: {{Key: key}, {Key: key, Generation: 7, Revision: revision}},
		current: {{Generation: 7, Revision: revision, Covers: 8}}, bundle: {{KID: "kid", Bundle: []byte("sealed"), Generation: 7, Revision: revision}},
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

// A node is asked to stand by by whoever is not to: one that it does not trust, one
// that is not the home's by its claim, or that has another node stand by, and one
// whose word is old. Nothing is made there by any of it.
func TestANodeStandsByForNobodyWhoIsNotToAsk(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := two(t)
	third := at(t, bucket)
	ask := func(by, to *side, id string) identity.Message {
		return identity.Message{From: by.key.ID(), To: to.key.ID(), Kind: appoint, About: strings.Repeat(id, 32)}
	}
	body := said{Home: home, Host: host, Bytes: 1}
	nothing := func(what string) {
		t.Helper()
		time.Sleep(8 * b.Looks)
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
	eventually(t, "it hears of the last opening", func() bool { return b.stand(home).Covers == last && b.stand(home).Current() }, a, b)
	a.stops()
	known := b.stand(home)
	bucket.Put(key, old)
	time.Sleep(8 * b.Looks)
	if is := b.stand(home); is != known {
		t.Errorf("it is %+v, and was %+v", is, known)
	}
	stays := func(what string) {
		t.Helper()
		eventually(t, what+": it is found out", func() bool { return strings.Contains(b.listed(home).Why, replica.ErrPutBack.Error()) }, b)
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
