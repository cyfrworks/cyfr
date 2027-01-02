// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"errors"
	"fmt"
	"maps"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// trip is a home that goes from the first of some nodes to the next, and on, of which some are put
// back at some moment to an earlier one, and some are gone for good.
type trip struct {
	*testing.T
	bucket *replicatest.Bucket
	home   string
	// names and sides are the nodes, in the order in which they had the home.
	names []string
	sides []*side
	// back has a node be as it was at the moment that it is put back to.
	back map[string]func()
	// keyring is what the secret of the home is known by, without which nothing opens it.
	keyring string
	did     []string
}

// What a node comes to be, beside the moments of a transfer that it may be put back to.
const (
	notBack  = "as it is"
	toBefore = "before"
	unmade   = "before it was made"
	isGone   = "gone for good"
)

func (p *trip) notes(what string, more ...any) { p.did = append(p.did, fmt.Sprintf(what, more...)) }

func (p *trip) side(name string) *side { return p.sides[slices.Index(p.names, name)] }

// on are the nodes that the home answers on, by all that opens it.
func (p *trip) on() (all []string) {
	for i, one := range p.sides {
		if one.runs {
			if is, err := one.asks(host, "/teller"); err == nil && is.Teller != nil && is.Teller.Keyring == p.keyring {
				all = append(all, p.names[i])
			}
		}
	}
	return all
}

// opens is whether the home answers on a node, and fails the test where it does on two.
func (p *trip) opens(when string) bool {
	p.Helper()
	on, states := p.on(), ""
	owner := claimOf(p.T, p.bucket, p.home).Owner
	for i, one := range p.sides {
		is := store.State("off")
		if one.runs {
			is = one.state(p.home)
		}
		states += fmt.Sprintf(" %s has it %q,", p.names[i], is)
		if one.key.ID() == owner {
			states += " by its claim,"
		}
	}
	p.notes("%s: it is open on %v;%s", when, on, states)
	if len(on) > 1 {
		p.Errorf("%s: the home is open on %v", when, on)
	}
	return len(on) > 0
}

// kept is whether anything is left that opens the home on a node that is there: what its teller
// keeps.
func (p *trip) kept() bool {
	return slices.ContainsFunc(p.sides, func(s *side) bool { return s.runs && p.has(s) })
}

// has is whether what the home's teller keeps on that node opens it.
func (p *trip) has(s *side) bool {
	return fakehome.Keyring(filepath.Join(s.root, "homes", p.home, "teller")) == p.keyring
}

// turns has each transfer that is under way on the node do a step, and the node look at all that is said,
// each of them from its beginning to its end.
func (s *side) turns() {
	s.Helper()
	if s.rests {
		return // Nothing goes on by itself.
	}
	s.Transfers.mu.Lock()
	all := slices.Collect(maps.Values(s.under))
	s.Transfers.mu.Unlock()
	for _, t := range all {
		_ = s.Transfers.once(t) // Why it fails is what it says.
	}
	from := s.looked.Load()
	eventually(s.T, "it has looked", func() bool { return s.looked.Load() >= from+2 }, s)
}

// settles waits until the nodes have nothing more to do by themselves: nothing changes for a while, nor by
// what each does next, however long that takes a machine that has much to do, and each transfer that is not
// over says what it waits for.
func (p *trip) settles() {
	p.Helper()
	is := func() (all string, says bool) {
		says = true
		for _, s := range p.sides {
			if s.runs {
				rows, err := s.Transfers.List()
				for i, row := range rows {
					says = says && (row.State.Finished() || row.Why != "")
					rows[i].Why = "" // It may be told in other words each time.
				}
				all += fmt.Sprint(rows, err, s.state(p.home))
			}
		}
		return fmt.Sprint(all, lettersIn(p.bucket), claimOf(p.T, p.bucket, p.home).Owner), says
	}
	last, says := is()
	since := time.Now()
	for until := time.Now().Add(15 * time.Second); time.Now().Before(until); time.Sleep(20 * time.Millisecond) {
		still := says && time.Since(since) >= 400*time.Millisecond
		if still {
			for _, s := range p.sides {
				if s.runs {
					s.turns()
				}
			}
		}
		now, saysNow := is()
		if still && saysNow && now == last {
			return
		}
		if says = saysNow; now != last {
			last, since = now, time.Now()
		}
	}
}

// types is all that the operators can type, each on their own node, by what `transfer list` and
// `home list` show there. A node that has nothing that opens the home does not unbar it.
func (p *trip) types() {
	p.Helper()
	for i, s := range p.sides {
		if !s.runs {
			continue
		}
		all, err := s.Transfers.List()
		if err != nil {
			p.Fatal(err)
		}
		for _, one := range all {
			if one.State.Finished() {
				continue
			}
			if one.Why == "" {
				p.Errorf("%s says nothing of a transfer that is %s", p.names[i], one.State)
			}
			told, err := s.Abandon(p.Context(), one.ID, false)
			if unmeant := new(Unmeant); errors.As(err, &unmeant) {
				p.notes("%s is asked whether it is meant: %v", p.names[i], err)
				told, err = s.Abandon(p.Context(), one.ID, true)
			}
			p.notes("%s, transfer abandon, which was %s and said %q: %q, %v", p.names[i], one.State, one.Why, told, err)
		}
		if s.state(p.home) == store.Barred {
			is, err := s.Unbar(p.Context(), p.home)
			if len(is.Elsewhere) > 0 {
				err = errors.Join(err, s.Ask(p.home))
			}
			p.notes("%s, node unbar: %+v, %v", p.names[i], is, err)
			if keyless := errors.Is(err, homes.ErrKeyless) && !p.has(s); err != nil && !keyless && !errors.Is(err, homes.ErrNoneHeld) {
				p.Error(err)
			}
		}
	}
}

// keeps has each node that is to be put back to that moment be backed up.
func (p *trip) keeps(at string, to map[string]string) {
	p.Helper()
	for i, name := range p.names {
		if to[name] == at {
			p.back[name] = p.sides[i].backup()
		}
	}
}

// ends has all nodes be off, and then be what they are to be: whoever is not put back is there all
// along, and the others in that order. Then their operators type what there is, for as long as the
// home is open nowhere. It has to be open where something is left that opens it. At the end the
// nodes that were gone for good are back all the same, and open nothing.
func (p *trip) ends(to map[string]string, order []string) (open bool) {
	p.Helper()
	for _, one := range p.sides {
		one.stops()
	}
	for i, name := range p.names {
		if to[name] == notBack {
			p.sides[i].starts()
		}
	}
	for _, name := range order {
		if back := p.back[name]; back != nil {
			back()
			p.settles()
			p.opens(name + " is back")
		}
	}
	p.settles()
	for try := 0; !p.opens("by itself, or by what was typed") && try < 4; try++ {
		p.types()
		p.settles()
	}
	if open = len(p.on()) > 0; !open && p.kept() {
		p.Errorf("it opens nowhere, and what opens it is there")
	}
	for i, name := range p.names {
		if to[name] == isGone {
			p.sides[i].starts()
			p.settles()
			p.opens(name + " is back all the same")
			if on := p.on(); open && slices.Contains(on, name) {
				p.Errorf("it is open on %v", on)
			}
		}
	}
	if p.Failed() {
		for _, one := range p.did {
			p.Log(one)
		}
		for i, one := range p.sides {
			p.Logf("%s wrote down\n%s", p.names[i], one.log)
		}
	}
	return open
}

// orders are those in which the nodes may be back that are put back: either way around.
func orders(to map[string]string, names ...string) [][]string {
	back := slices.DeleteFunc(slices.Clone(names), func(name string) bool { return to[name] == notBack || to[name] == isGone })
	if len(back) < 2 {
		return [][]string{back}
	}
	other := slices.Clone(back)
	slices.Reverse(other)
	return [][]string{back, other}
}

// Either of two nodes, or both, is put back to a moment before the transfer or in the middle of it,
// after it had come as far as it says, and whichever is back first; or one of them is gone for good.
// The first may have made the home only since its backup, and has nothing of it then but what it
// sent. Or the home is on its way back to the second, which signed it over when it left. At no moment
// is the home open on both. And while anything is left that opens it, on a node that is there, it
// opens by itself, or by what one of the two operators can type.
func TestWhicheverOfTheTwoIsPutBackTheHomeIsOpenOnOne(t *testing.T) {
	t.Parallel()
	// By told the first has said that the home was handed over, while the other was off, and by said
	// the other has the home open and has said so, while the first was.
	const told, said = "handed over, and not heard", "said there, and not heard"
	come := []string{"draining", "handed over", told, "claimed there", "claimed, and known", said, "done"}
	backs := []string{notBack, toBefore, "draining", "claimed there", isGone}
	for reached, now := range come {
		// A node is put back to no later moment than there was.
		may := slices.DeleteFunc(slices.Clone(backs), func(back string) bool {
			at := slices.Index(come, back)
			return at > reached || at >= 0 && at == reached && now != "claimed there"
		})
		for _, toA := range append(slices.Clone(may), unmade) {
			for _, toB := range may {
				to := map[string]string{"a": toA, "b": toB}
				if toA == toB && (toA == notBack || toA == isGone) {
					continue
				}
				for _, returns := range []bool{false, true} {
					// What the second signed as the home left it matters where it is put back to when the
					// home was to come.
					if returns && (toB != "draining" && toB != "claimed there" || toA != notBack && toA != toBefore && toA != isGone) {
						continue
					}
					for _, order := range orders(to, "a", "b") {
						t.Run(fmt.Sprintf("%s%s, a %s, b %s, %v first", map[bool]string{true: "on its way back, "}[returns], now, toA, toB, order[:min(1, len(order))]), func(t *testing.T) {
							t.Parallel()
							bucket, a, b := none(t)
							p := &trip{T: t, bucket: bucket, names: []string{"a", "b"}, sides: []*side{a, b}, back: map[string]func(){}}
							p.keeps(unmade, to)
							if returns {
								p.home = b.makes(host)
								sends(t, bucket, b, a, p.home)
								quiet(t, bucket, a, b)
							} else {
								p.home = a.makes(host)
							}
							home := p.home
							p.keyring = a.is(host).Teller.Keyring
							p.keeps(toBefore, to)
							id, free := "", func() {}
							for _, at := range come[:reached+1] {
								if at != now && (at == told || at == said) || at == "claimed, and known" && now == said {
									continue
								}
								// What is held at one point is let go only as the next is held: between the two a node
								// could go further than that.
								if point, is := points[at]; is {
									free = holds(bucket, point.refuses)
								} else {
									free()
								}
								if at == said {
									a.stops()
								}
								if id == "" {
									id = begins(t, a, b, home, false)
								}
								switch point, is := points[at]; {
								case is:
									a.comes(id, point.from)
									b.comes(id, point.to)
								case at == told:
									eventually(t, "it is said", func() bool { return bucket.Get("group/transfers/"+id+"/"+handedOff) != nil }, a)
								case at == said:
									b.comes(id, store.TransferDone)
								default:
									a.comes(id, store.TransferDone)
									b.comes(id, store.TransferDone)
								}
								if at == "handed over" {
									eventually(t, "it is signed over", func() bool { return a.signed(home).To == b.key.ID() }, a)
								}
								if at == "draining" {
									eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
								}
								p.keeps(at, to)
								switch {
								case at == now:
									a.stops()
									b.stops()
								case at == "handed over" && now == told:
									b.stops()
								case at == "claimed there" && now == said:
									a.stops()
								}
							}
							free()
							open := p.ends(to, order)
							// Only a home that had come to the other node, and was deleted here for that, is
							// lost with what that one has of it.
							if toA == unmade || toA == isGone {
								// It is the other node's to open, by the key that it made and what was sent: as soon
								// as it is told that the home was handed over, by the first node alone.
								sent := now != "draining" && now != "done" && (now != "handed over" || toA == unmade)
								if opens := toB == "claimed there" || toB == notBack && (sent || now == "done") || toB == "draining" && sent; open != opens {
									t.Errorf("it is open: %t, and there was something to open it: %t", open, opens)
								}
							} else if lost := now == "done" && toA == notBack && (toB == toBefore || toB == "draining" || toB == isGone); open == lost {
								t.Errorf("it is open: %t, and there was something to open it: %t", open, !lost)
							}
						})
					}
				}
			}
		}
	}
}

// The home has gone on from the second node to a third, which the first knows or does not. Each of
// the three may be put back, and the third may be gone for good. What holds between two holds here:
// the first asks nobody but the third, whatever the second can say.
func TestWhicheverOfThreeIsPutBackTheHomeIsOpenOnOne(t *testing.T) {
	t.Parallel()
	for _, strangers := range []bool{false, true} {
		for _, toA := range []string{notBack, unmade, toBefore, "draining"} {
			for _, toB := range []string{notBack, toBefore} {
				for _, toC := range []string{notBack, toBefore, isGone} {
					to := map[string]string{"a": toA, "b": toB, "c": toC}
					for _, order := range orders(to, "a", "b", "c") {
						t.Run(fmt.Sprintf("strangers %t, a %s, b %s, c %s, %v first", strangers, toA, toB, toC, order[:min(1, len(order))]), func(t *testing.T) {
							t.Parallel()
							bucket, a, b := none(t)
							p := &trip{T: t, bucket: bucket, names: []string{"a", "b", "c"}, back: map[string]func(){}}
							p.sides = []*side{a}
							p.keeps(unmade, map[string]string{"a": toA})
							home := a.makes(host)
							others := []*side{a, b}
							if strangers {
								others = others[1:]
							}
							c := third(t, bucket, others...)
							was := a.is(host)
							p.home, p.sides, p.keyring = home, []*side{a, b, c}, was.Teller.Keyring
							p.keeps(toBefore, to)
							free := holds(bucket, points["draining"].refuses)
							id := begins(t, a, b, home, false)
							a.comes(id, store.TransferDraining)
							eventually(t, "it has made its key", func() bool { return b.transfer(id).KID != "" }, b)
							p.keeps("draining", to)
							free()
							arrives(t, bucket, a, b, home, id, was)
							sends(t, bucket, b, c, home)
							open := p.ends(to, order)
							if lost := toC != notBack && (toA == notBack || toA == unmade); open == lost {
								t.Errorf("it is open: %t, and there was something to open it: %t", open, !lost)
							}
						})
					}
				}
			}
		}
	}
}
