// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// after is a Locus that has something happen once a home was admitted.
type after struct {
	homes.Locus
	then func()
}

func (l after) Admit(row store.Home) *control.Locus {
	is := l.Locus.Admit(row)
	l.then()
	return is
}

// knownBy is two nodes of which the second stands by for the first one's home, whose Locus knows
// the home by the first one's word: ready to take it over, or to take it over again since it was
// put back. file is what is there of the home for the Locus.
func knownBy(t *testing.T, restored bool) (a, b *side, home string, locus *locusdir.Locus, file func() string) {
	bucket, a, b, home := two(t)
	b.stops()
	locus = &locusdir.Locus{At: "second.example", Folder: filepath.Join(b.root, "locus"), Log: slog.New(slog.NewJSONHandler(b.log, nil))}
	if err := locus.Make(); err != nil {
		t.Fatal(err)
	}
	b.host.Locus = locus
	b.starts()
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	keeps(t, a, b, home)
	c := store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 1, Live: true}
	if err := b.rows.Heed(c, a.key.Public(), false, nil); err != nil {
		t.Fatal(err)
	}
	if restored {
		back := b.backup()
		a.stops()
		b.stands(bucket, home, replica.SilentFor)
		if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
			t.Fatal(err)
		}
		b.is()
		back()
		b.says(home, "names this node", "standby takeover "+home)
	} else {
		a.stops()
		b.stands(bucket, home, replica.SilentFor)
	}
	return a, b, home, locus, func() string {
		text, err := os.ReadFile(filepath.Join(b.root, "locus", "homes", home+".json"))
		if err != nil {
			return err.Error()
		}
		return string(text)
	}
}

// takes are the two ways in which a home comes to be the node's that stood by for it.
var takes = map[string]bool{"as it takes it over": false, "as it does so again after a restore": true}

// What the Locus knew the home by goes in the step that has the home be this node's. Where it does
// not go, the home does not open here, and nothing of it is left once it does.
func TestTheFormerWordEndsAsTheHomeIsTaken(t *testing.T) {
	for name, restored := range takes {
		t.Run(name, func(t *testing.T) {
			a, b, home, locus, file := knownBy(t, restored)
			secret := strings.Repeat("0a", 32)
			c := store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 2, Live: true}
			if err := errors.Join(b.rows.Heed(c, a.key.Public(), false, nil), b.rows.While(c, func() error { return locus.Give(home, secret) })); err != nil {
				t.Fatal(err)
			}
			b.rows.Unknown = func(string) error { return errors.New("the disk says no") }
			if err := b.Standbys.TakeOver(t.Context(), home); err == nil || b.state(home) != store.Standby || b.stand(home).State != store.StandbyStanding {
				t.Errorf("what the Locus knew it by stays, and the home is %s, by %+v: %v", b.state(home), b.stand(home), err)
			}
			b.rows.Unknown = locus.Take
			if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			all, err := b.rows.Credentials()
			if err != nil || slices.ContainsFunc(all, func(one store.Credential) bool { return one.Home == home && one.Live }) || strings.Contains(file(), secret) {
				t.Errorf("it is known here by %+v, %v", all, err)
			}
		})
	}
}

// The node that had the home withdraws it while it opens here: nothing of the home's own goes.
func TestAWithdrawalWhileTheHomeOpensTakesNothingOfItsOwn(t *testing.T) {
	for name, restored := range takes {
		t.Run(name, func(t *testing.T) {
			a, b, home, locus, file := knownBy(t, restored)
			c := store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 2}
			b.host.Locus = after{locus, func() {
				if err := b.rows.Heed(c, a.key.Public(), false, nil); !errors.Is(err, store.ErrOwn) {
					t.Errorf("it is heeded: %v", err)
				}
				if err := b.rows.While(c, func() error { return locus.Take(home) }); !errors.Is(err, store.ErrOwn) {
					t.Errorf("it is done: %v", err)
				}
			}}
			if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			if is := file(); b.state(home) != store.Open || !strings.Contains(is, "secret") {
				t.Errorf("the home is %s, and its Locus has of it: %s", b.state(home), is)
			}
		})
	}
}

// Or places it here then: the Locus knows the home by its own word all the same.
func TestTheFormerNodeHasNoneOfAHomeThatOpensHere(t *testing.T) {
	for name, restored := range takes {
		t.Run(name, func(t *testing.T) {
			a, b, home, locus, file := knownBy(t, restored)
			secret := strings.Repeat("0a", 32)
			c := store.Credential{Home: home, Node: b.key.ID(), By: a.key.ID(), Epoch: 2, Live: true}
			b.host.Locus = after{locus, func() {
				if err := b.rows.Heed(c, a.key.Public(), false, nil); !errors.Is(err, store.ErrOwn) {
					t.Errorf("it is heeded: %v", err)
				}
				if err := b.rows.While(c, func() error { return locus.Give(home, secret) }); !errors.Is(err, store.ErrOwn) {
					t.Errorf("it is done: %v", err)
				}
			}}
			if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
				t.Fatal(err)
			}
			if b.state(home) != store.Open || strings.Contains(file(), secret) {
				t.Errorf("the home is %s and this node's own, and its Locus knows it by the former node's secret", b.state(home))
			}
		})
	}
}
