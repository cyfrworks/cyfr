// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// controlVector is tests/fixtures/locus_test_control.json, the control's
// one definition.
type controlVector struct {
	Prefix  string   `json:"prefix"`
	Routes  []string `json:"routes"`
	States  []string `json:"states"`
	Answers []struct {
		Name   string          `json:"name"`
		Route  string          `json:"route"`
		Status int             `json:"status"`
		Value  json.RawMessage `json:"value"`
		Answer string          `json:"answer"`
	} `json:"answers"`
}

// The control serves the vector's routes under its prefix and no other,
// names the vector's states and no other, and writes each runners and
// retire_busy answer of the vector as its bytes from its value.
func TestTheTestControlIsTheVectors(t *testing.T) {
	var v controlVector
	vector(t, "locus_test_control.json", &v)
	equal(t, "the prefix", ControlPrefix, v.Prefix)
	var routes []string
	for route := range testControls {
		routes = append(routes, strings.TrimPrefix(route, ControlPrefix))
	}
	want := slices.Clone(v.Routes)
	slices.Sort(routes)
	slices.Sort(want)
	equal(t, "the routes", routes, want)
	var states []string
	for _, name := range stateNames {
		states = append(states, name)
	}
	want = slices.Clone(v.States)
	slices.Sort(states)
	slices.Sort(want)
	equal(t, "the states", states, want)
	if len(v.Answers) < 6 {
		t.Fatalf("%d answers", len(v.Answers))
	}
	for _, c := range v.Answers {
		var answer wirejson.Ordered
		switch {
		case c.Status != 200:
			t.Fatalf("%s: the control answers no status %d the helper reads", c.Name, c.Status)
		case c.Route == "runners":
			var rs []struct {
				ID          string  `json:"id"`
				State       string  `json:"state"`
				PID         int     `json:"pid"`
				Athanor     *string `json:"athanor"`
				ExecutionID *string `json:"execution_id"`
			}
			if err := json.Unmarshal(c.Value, &rs); err != nil {
				t.Fatalf("%s: %v", c.Name, err)
			}
			list := []controlRunner{}
			for _, r := range rs {
				list = append(list, controlRunner{ID: r.ID, State: r.State, PID: r.PID, Athanor: deref(r.Athanor), ExecutionID: deref(r.ExecutionID)})
			}
			answer = workerwire.Ok(runnersValue(list))
		case c.Route == "retire_busy":
			var ids []string
			if err := json.Unmarshal(c.Value, &ids); err != nil {
				t.Fatalf("%s: %v", c.Name, err)
			}
			answer = workerwire.Ok(idsValue(ids))
		case c.Route == "await_reports":
			// Its one answer is the real handler's, compared in the
			// listener's test below.
			continue
		default:
			t.Fatalf("%s names no route of the control", c.Name)
		}
		got, err := wirejson.Write(answer)
		if err != nil || string(got) != c.Answer {
			t.Errorf("%s: the control writes %s (%v); the vector says %s", c.Name, got, err, c.Answer)
		}
	}
}

// vectorAnswer is the bytes of the vector's answer named name.
func vectorAnswer(t *testing.T, name string) string {
	t.Helper()
	var v controlVector
	vector(t, "locus_test_control.json", &v)
	for _, c := range v.Answers {
		if c.Name == name {
			return c.Answer
		}
	}
	t.Fatalf("the vector has no answer %s", name)
	return ""
}

// The control asked after its service has ended: await_reports is answered
// unavailable, since no report will come, and the ended pool's runners and
// busy runners are none.
func TestTheControlAskedAfterItsServiceEndedAnswersSo(t *testing.T) {
	r := startService(t)
	addr := strings.TrimPrefix(r.url, "http://")
	r.cancel()
	if a := postTo(t, addr, ControlPrefix+"await_reports"); a.status != 503 || a.body != `{"v":4,"error":"unavailable"}` {
		t.Fatalf("await_reports was answered %+v", a)
	}
	for _, route := range []string{"runners", "retire_busy"} {
		if a := postTo(t, addr, ControlPrefix+route); a.status != 200 || a.body != `{"v":4,"ok":[]}` {
			t.Fatalf("%s was answered %+v", route, a)
		}
	}
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

// The test build's control on the service's listener (D13): every runner
// with its state, pid and execution; every busy runner retired, its report
// awaited; and nothing else of the service changed by it.
func TestTheTestControlReadsRunnersRetiresTheBusyAndAwaitsReports(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	addr := strings.TrimPrefix(r.url, "http://")
	type listedRunner struct {
		ID          string  `json:"id"`
		State       string  `json:"state"`
		PID         int     `json:"pid"`
		Athanor     *string `json:"athanor"`
		ExecutionID *string `json:"execution_id"`
	}
	var got answered
	var runners struct {
		Ok []listedRunner `json:"ok"`
	}
	// A runner's pid is listed once its handle has read the keeper's
	// spawned event, which may come after the pool made it busy: until
	// then the control lists it 0, as the vector says.
	r.waitUntil("the busy runner's pid", func() bool {
		got = postTo(t, addr, ControlPrefix+"runners")
		runners.Ok = nil
		if got.status != 200 || json.Unmarshal([]byte(got.body), &runners) != nil {
			t.Fatalf("runners was answered %+v", got)
		}
		return slices.ContainsFunc(runners.Ok, func(p listedRunner) bool { return p.State == "busy" && p.PID > 0 })
	})
	busy := 0
	for _, p := range runners.Ok {
		if p.State == "busy" {
			busy++
			if p.ID != h.ID() || deref(p.ExecutionID) != a.Assignment.ExecutionID || deref(p.Athanor) != a.Assignment.AthanorID || p.PID <= 0 {
				t.Fatalf("the busy runner is %+v", p)
			}
		}
	}
	if busy != 1 {
		t.Fatalf("%d busy runners: %s", busy, got.body)
	}
	// The runners answer is the bytes the vector's codec writes for the
	// runners it reports.
	var listed []controlRunner
	for _, p := range runners.Ok {
		listed = append(listed, controlRunner{ID: p.ID, State: p.State, PID: p.PID, Athanor: deref(p.Athanor), ExecutionID: deref(p.ExecutionID)})
	}
	if want, _ := wirejson.Write(workerwire.Ok(runnersValue(listed))); got.body != string(want) {
		t.Fatalf("runners was answered %s; its codec writes %s", got.body, want)
	}
	done := make(chan answered, 1)
	go func() { done <- postTo(t, addr, ControlPrefix+"retire_busy") }()
	r.waitUntil("the busy runner released", func() bool { return len(r.keeper.released()) == 1 })
	r.frame(h, runnerwire.Exit{Runner: h.ID(), Open: []string{a.Assignment.Attempt}})
	if a := <-done; a.status != 200 || a.body != `{"v":4,"ok":["`+h.ID()+`"]}` {
		t.Fatalf("retire_busy was answered %+v", a)
	}
	if a := postTo(t, addr, ControlPrefix+"retire_busy"); a.status != 200 || a.body != vectorAnswer(t, "none_busy") {
		t.Fatalf("retire_busy with none busy was answered %+v", a)
	}
	if a := postTo(t, addr, ControlPrefix+"await_reports"); a.status != 200 || a.body != vectorAnswer(t, "reports_answered") {
		t.Fatalf("await_reports was answered %+v", a)
	}
	equal(t, "the report's attempts", attemptsOf(r.reports()[0]), []string{a.Assignment.Attempt})
}
