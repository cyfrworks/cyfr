// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"encoding/json"
	"fmt"
	"reflect"
	"testing"

	"github.com/cyfr/locus/keeper/internal/backends/backendstest"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// A program that waits for its next work, of the text's "A program that
// waits": what gives it up, and what does not.

func (r *ownerRig) sendLine(t *testing.T, o lb.Owner, id, line string, rests bool) backendstest.Answer {
	t.Helper()
	m := map[string]any{"session": id, "lines": []string{}}
	if line != "" {
		m["lines"] = []string{line}
	}
	if rests {
		m["rests"] = true
	}
	return r.c.Session(t, o, "send", m)
}

func (r *ownerRig) waits(t *testing.T, o lb.Owner, id string) {
	t.Helper()
	if a := r.sendLine(t, o, id, "", true); a.Status != 200 {
		t.Fatalf("the send its program waits after: %s", a.Raw)
	}
}

func (r *ownerRig) asksRoom(t *testing.T, id string) {
	t.Helper()
	r.keeper.mu.Lock()
	sp := r.keeper.spawns[id]
	r.keeper.mu.Unlock()
	sp.push(t, keeperclient.Event{Kind: keeperclient.EventGiveWay})
}

func (r *ownerRig) releases() int { return r.keeper.saw()["releases"].(int) }

func restRig(t *testing.T) (*ownerRig, lb.Owner) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	return r, o
}

// The keeper's ask ends a program that waits, and what is sent to it after
// is refused with nothing written; one given work before the ask came keeps
// its session and its line.
func TestAProgramThatWaitsGivesWayAndOneGivenWorkDoesNot(t *testing.T) {
	r, o := restRig(t)
	id := r.open(t, o, 1, nil)
	r.asksRoom(t, id)
	if r.releases() != 0 {
		t.Fatal("a program that never waited was ended")
	}
	r.waits(t, o, id)
	if a := r.sendLine(t, o, id, `{"t":"turn"}`, false); a.Status != 200 {
		t.Fatalf("work sent to a waiting program: %s", a.Raw)
	}
	r.asksRoom(t, id)
	if r.releases() != 0 {
		t.Fatal("a program given work was ended for its place")
	}
	r.waits(t, o, id)
	r.asksRoom(t, id)
	if r.releases() != 1 {
		t.Fatal("a program that waits kept its place")
	}
	if a := r.sendLine(t, o, id, `{"t":"turn"}`, false); a.Code() != "unknown_session" {
		t.Fatalf("work sent to a program ended for its place answered %s", a.Raw)
	}
	r.keeper.mu.Lock()
	told := append([]string{}, r.keeper.rests...)
	r.keeper.mu.Unlock()
	if want := []string{id + " true", id + " false", id + " true"}; !reflect.DeepEqual(told, want) {
		t.Fatalf("the keeper was told %v, not each change once: %v", told, want)
	}
}

// A program that ends while it waits is no crash: its key opens again at
// once, as often as it happens.
func TestAnEndWhileAProgramWaitsIsNoCrash(t *testing.T) {
	for name, end := range map[string]string{"a status": `{"exited":{"code":1},"released":true}`,
		"a signal": `{"exited":{"signal":"KILL"},"released":true}`} {
		t.Run(name, func(t *testing.T) {
			r, o := restRig(t)
			var p process
			if err := json.Unmarshal([]byte(end), &p); err != nil {
				t.Fatal(err)
			}
			defer func() { r.clock.Advance(ms(lb.CrashWindowMs)) }() // lets an open that is held go
			for n := 1; n <= len(lb.RestartBackoffMs)+1; n++ {
				opened := answerWithin(t, r.async(func() backendstest.Answer { return r.openOf(t, o, n, nil) }), "an open after ends while waiting")
				if opened.Status != 200 {
					t.Fatalf("open %d: %s", n, opened.Raw)
				}
				p.Session = opened.Body["session"].(string)
				r.waits(t, o, p.Session)
				r.process(t, "end", p)
			}
		})
	}
}

// An owner with every session open: one more open takes the place of the
// program that waited longest, once it has left, and is refused only while
// all of them work.
func TestAnOpenAtTheSessionBoundTakesALongestWaitingProgramsPlace(t *testing.T) {
	r, o := restRig(t)
	ids := []string{}
	for n := 1; n <= lb.MaxSessions; n++ {
		ids = append(ids, r.open(t, o, n, map[string]any{"key": fmt.Sprintf("k%d", n)}))
	}
	if a := r.openOf(t, o, 90, map[string]any{"key": "more"}); a.Code() != "capacity" {
		t.Fatalf("an open while all work answered %s", a.Raw)
	}
	r.waits(t, o, ids[4])
	r.clock.Advance(ms(1000))
	r.waits(t, o, ids[2])
	defer func() { r.clock.Advance(ms(lb.CloseWaitMs)) }() // lets the open go, should it still be held
	done := r.async(func() backendstest.Answer { return r.openOf(t, o, 91, map[string]any{"key": "more"}) })
	r.saw(t, 0, map[string]json.RawMessage{"releases": json.RawMessage(`1`)})
	noAnswer(t, done, "the open, before the program had left,")
	r.process(t, "left", process{Session: ids[4], Released: true})
	if a := answerWithin(t, done, "the open"); a.Status != 200 {
		t.Fatalf("the open took no waiting program's place: %s", a.Raw)
	}
	if a := r.sendLine(t, o, ids[2], `{"t":"turn"}`, false); a.Status != 200 {
		t.Fatalf("the program that waited less was ended: %s", a.Raw)
	}
}
