// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// pair is a home that goes from the one node to the other, of which either, or both, are put
// back at some moment to an earlier one.
type pair struct {
	*testing.T
	bucket *replicatest.Bucket
	a, b   *side
	home   string
	// keyring is what the secret of the home is known by, without which nothing opens it.
	keyring string
	did     []string
}

func (p *pair) notes(what string, more ...any) { p.did = append(p.did, fmt.Sprintf(what, more...)) }

// on are the nodes that the home answers on, by all that opens it.
func (p *pair) on() (all []string) {
	for _, one := range []struct {
		name string
		*side
	}{{"a", p.a}, {"b", p.b}} {
		if one.runs {
			if is, err := one.asks(host, "/teller"); err == nil && is.Teller != nil && is.Teller.Keyring == p.keyring {
				all = append(all, one.name)
			}
		}
	}
	return all
}

// opens is whether the home answers on a node, and fails the test where it does on both.
func (p *pair) opens(when string) bool {
	p.Helper()
	on := p.on()
	p.notes("%s: it is open on %v; a has it %q, b has it %q; the claim names a: %t", when, on, p.stateOn(p.a), p.stateOn(p.b), claimOf(p.T, p.bucket, p.home).Owner == p.a.key.ID())
	if len(on) > 1 {
		p.Errorf("%s: the home is open on both", when)
	}
	return len(on) > 0
}

func (p *pair) stateOn(s *side) store.State {
	if !s.runs {
		return "off"
	}
	return s.state(p.home)
}

// kept is whether anything is left that opens the home: what its teller keeps, on either.
func (p *pair) kept() bool {
	return slices.ContainsFunc([]*side{p.a, p.b}, func(s *side) bool {
		return fakehome.Keyring(filepath.Join(s.root, "homes", p.home, "teller")) == p.keyring
	})
}

// settles waits until the nodes have nothing more to do by themselves.
func (p *pair) settles() {
	p.Helper()
	is := func() (all string) {
		for _, s := range []*side{p.a, p.b} {
			if s.runs {
				rows, err := s.rows.Transfers()
				all += fmt.Sprint(rows, err, s.state(p.home))
			}
		}
		return fmt.Sprint(all, lettersIn(p.bucket), claimOf(p.T, p.bucket, p.home).Write)
	}
	last, since := is(), time.Now()
	for until := time.Now().Add(15 * time.Second); time.Since(since) < 400*time.Millisecond && time.Now().Before(until); time.Sleep(20 * time.Millisecond) {
		if now := is(); now != last {
			last, since = now, time.Now()
		}
	}
}

// commands are what the two operators can type, each on their own node, by what `transfer list`
// and `home list` show there.
func (p *pair) commands() {
	p.Helper()
	for name, s := range map[string]*side{"a": p.a, "b": p.b} {
		all, err := s.Transfers.List()
		if err != nil {
			p.Fatal(err)
		}
		for _, one := range all {
			if !one.State.Finished() {
				told, err := s.Abandon(p.Context(), one.ID)
				p.notes("%s, transfer abandon, which was %s and said %q: %q, %v", name, one.State, one.Why, told, err)
			}
		}
		if s.state(p.home) == store.Barred {
			is, err := s.Unbar(p.Context(), p.home)
			p.notes("%s, node unbar: %+v, %v", name, is, err)
			if err != nil && !errors.Is(err, homes.ErrNoneHeld) {
				p.Error(err)
			}
		}
	}
}

// Either node, or both, is put back to a moment before the transfer or in the middle of it, after
// it had come as far as it says, and whichever is back first. At no moment is the home open on
// both. And while anything is left that opens it, on either node, it opens by itself, or by what
// one of the two operators can type.
func TestWhicheverOfTheTwoIsPutBackTheHomeIsOpenOnOne(t *testing.T) {
	t.Parallel()
	const asIs, before = "as it is", "before"
	come := []string{"draining", "handed over", "claimed there", "claimed, and known", "done"}
	backs := []string{asIs, before, "draining", "claimed there"}
	for reached, now := range come {
		// A node is put back to no later moment than there was.
		may := slices.DeleteFunc(slices.Clone(backs), func(back string) bool {
			at := slices.Index(come, back)
			return at > reached || at >= 0 && at == reached && now != "claimed there"
		})
		for _, toA := range may {
			for _, toB := range may {
				orders := []string{"a", "b"}
				if toA == asIs || toB == asIs {
					orders = orders[:1]
				}
				if toA == asIs && toB == asIs {
					continue
				}
				for _, first := range orders {
					t.Run(fmt.Sprintf("%s, a %s, b %s, %s first", now, toA, toB, first), func(t *testing.T) {
						t.Parallel()
						bucket, a, b, home := two(t)
						p := &pair{T: t, bucket: bucket, a: a, b: b, home: home, keyring: a.is(host).Teller.Keyring}
						back := map[*side]func(){}
						keeps := func(at string) {
							for s, to := range map[*side]string{a: toA, b: toB} {
								if to == at {
									back[s] = s.backup()
								}
							}
						}
						keeps(before)
						id := ""
						for _, at := range come[:reached+1] {
							free := func() {}
							if at != "done" {
								free = holds(bucket, points[at].refuses)
							}
							if id == "" {
								id = begins(t, a, b, home, false)
							}
							from, to := store.TransferDone, store.TransferDone
							if at != "done" {
								from, to = points[at].from, points[at].to
							}
							a.comes(id, from)
							b.comes(id, to)
							if at == "draining" {
								eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
							}
							keeps(at)
							if at == now {
								a.stops()
								b.stops()
							}
							free()
						}
						// Whoever is not put back is there all along.
						for _, s := range []*side{a, b} {
							if back[s] == nil {
								s.starts()
							}
						}
						order := []*side{a, b}
						if first == "b" {
							order = []*side{b, a}
						}
						for _, s := range order {
							if back[s] != nil {
								back[s]()
								p.settles()
								p.opens("once it is back")
							}
						}
						p.settles()
						for try := 0; !p.opens("by itself, or by what was typed") && try < 3; try++ {
							p.commands()
							p.settles()
						}
						// Only a home that had come to the other node, and was deleted here for that,
						// is lost with what that one has of it.
						lost := now == "done" && toA == asIs && (toB == before || toB == "draining")
						if on := len(p.on()) > 0; !on && p.kept() {
							t.Errorf("it opens on neither, and what opens it is there")
						} else if on == lost {
							t.Errorf("it is open: %t, and there was something to open it: %t", on, !lost)
						}
						if t.Failed() {
							for _, one := range p.did {
								t.Log(one)
							}
							t.Logf("a wrote down\n%s\nb wrote down\n%s", a.log, b.log)
						}
					})
				}
			}
		}
	}
}
