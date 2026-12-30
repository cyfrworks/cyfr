// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"fmt"
	"slices"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Either node, or both, is put back to a moment before the one stood by for the other's home, or
// while it did, or after it had taken the home over, and whichever is back first. At no moment is
// the home open on both. And while anything is left that opens it, on either node, it opens by
// itself, or by what one of the two operators can type.
func TestWhicheverOfTheTwoIsPutBackTheHomeIsOpenOnOne(t *testing.T) {
	t.Parallel()
	const asIs, before, stands, taken = "as it is", "before", "stood by for", "taken over"
	for _, now := range []string{stands, taken} {
		may := []string{asIs, before, stands, taken}
		if now == stands {
			may = may[:3]
		}
		for _, toA := range may {
			for _, toB := range may {
				// What a node is put back to is not what it is already.
				if toA == asIs && toB == asIs {
					continue
				}
				orders := []string{"a", "b"}
				if toA == asIs || toB == asIs {
					orders = orders[:1]
				}
				for _, first := range orders {
					t.Run(fmt.Sprintf("%s, a %s, b %s, %s first", now, toA, toB, first), func(t *testing.T) {
						t.Parallel()
						bucket, a, b, home := two(t)
						for _, s := range []*side{a, b} {
							s.moves = true
							s.again()
						}
						keyring, both := a.is().Teller.Keyring, []*side{a, b}
						var did []string
						notes := func(what string, more ...any) { did = append(did, fmt.Sprintf(what, more...)) }
						back := map[*side]func(){}
						keeps := func(at string) {
							for s, to := range map[*side]string{a: toA, b: toB} {
								if to == at {
									back[s] = s.backup()
								}
							}
						}
						keepsUp := func() {
							t.Helper()
							is := a.is()
							hearsOf(t, a, b, home, is.Generation)
							eventually(t, "it has what the teller keeps", func() bool { row := b.stand(home); return row.Current() && row.KID != "" }, a, b)
						}
						keeps(before)
						if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
							t.Fatal(err)
						}
						keepsUp()
						keeps(stands)
						if now == taken {
							keepsUp()
							a.stops()
							b.stands(bucket, home, replica.SilentFor)
							if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
								t.Fatal(err)
							}
							b.is()
							a.starts() // And is told.
							a.over(home, store.StandbyTaken, "")
							keeps(taken)
						}
						for _, s := range both {
							s.stops()
						}
						for _, s := range both {
							if back[s] == nil {
								s.starts()
							}
						}
						state := func(s *side) string {
							if !s.runs {
								return "off"
							}
							return string(s.state(home))
						}
						settles := func() {
							t.Helper()
							is := func() (all string) {
								for _, s := range both {
									if s.runs {
										rows, err := s.rows.Transfers()
										all += fmt.Sprint(rows, err, s.stand(home).State, s.state(home))
									}
								}
								return all + claimOf(t, bucket, home).Write
							}
							last, since := is(), time.Now()
							for until := time.Now().Add(15 * time.Second); time.Since(since) < 400*time.Millisecond && time.Now().Before(until); time.Sleep(20 * time.Millisecond) {
								if now := is(); now != last {
									last, since = now, time.Now()
								}
							}
						}
						opens := func(when string) bool {
							t.Helper()
							on := 0
							for _, s := range both {
								if s.runs {
									if is, err := s.asks(); err == nil && is.Teller != nil && is.Teller.Keyring == keyring {
										on++
									}
								}
							}
							notes("%s: it is open on %d; a has it %q, b has it %q; the claim names a: %t", when, on, state(a), state(b), claimOf(t, bucket, home).Owner == a.key.ID())
							if on > 1 {
								t.Errorf("%s: the home is open on both", when)
							}
							return on > 0
						}
						order := slices.Clone(both)
						if first == "b" {
							slices.Reverse(order)
						}
						for _, s := range order {
							if back[s] != nil {
								back[s]()
								settles()
								opens("once it is back")
							}
						}
						settles()
						// What the two operators can type, by what `transfer list`, `standby list` and
						// `home list` show on each.
						on := false
						for try := range 4 {
							if on = opens("by itself, or by what was typed"); on || try == 3 {
								break
							}
							for _, s := range both {
								all, err := s.transfers.List()
								if err != nil {
									t.Fatal(err)
								}
								for _, one := range all {
									if !one.State.Finished() {
										told, err := s.transfers.Abandon(t.Context(), one.ID, true)
										notes("transfer abandon, which was %s and said %q: %q, %v", one.State, one.Why, told, err)
									}
								}
								if s.state(home) == store.Standby {
									notes("standby takeover: %v", s.Standbys.TakeOver(t.Context(), home))
								}
								if s.state(home) == store.Barred {
									is, err := s.Unbar(t.Context(), home)
									notes("node unbar: %+v, %v", is, err)
								}
							}
							settles()
						}
						if !on && slices.ContainsFunc(both, func(s *side) bool { return s.keyring(home) == keyring }) {
							t.Errorf("it opens on neither, and what opens it is there")
						} else if !on {
							t.Errorf("nothing is left that opens it")
						}
						if t.Failed() {
							for _, one := range did {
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
