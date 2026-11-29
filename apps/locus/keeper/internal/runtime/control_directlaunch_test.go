// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
)

// The test build's control on the service's listener (D13): every runner
// with its state, pid and execution; every busy runner retired, its report
// awaited; and nothing else of the service changed by it.
func TestTheTestControlReadsRunnersRetiresTheBusyAndAwaitsReports(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	addr := strings.TrimPrefix(r.url, "http://")
	got := postTo(t, addr, ControlPrefix+"runners")
	var runners struct {
		Ok []struct {
			ID          string `json:"id"`
			State       string `json:"state"`
			PID         int    `json:"pid"`
			Athanor     string `json:"athanor"`
			ExecutionID string `json:"execution_id"`
		} `json:"ok"`
	}
	if got.status != 200 || json.Unmarshal([]byte(got.body), &runners) != nil {
		t.Fatalf("runners was answered %+v", got)
	}
	busy := 0
	for _, p := range runners.Ok {
		if p.State == "busy" {
			busy++
			if p.ID != h.ID() || p.ExecutionID != a.Assignment.ExecutionID || p.Athanor != a.Assignment.AthanorID || p.PID <= 0 {
				t.Fatalf("the busy runner is %+v", p)
			}
		}
	}
	if busy != 1 {
		t.Fatalf("%d busy runners: %s", busy, got.body)
	}
	done := make(chan answered, 1)
	go func() { done <- postTo(t, addr, ControlPrefix+"retire_busy") }()
	r.waitUntil("the busy runner released", func() bool { return len(r.keeper.released()) == 1 })
	r.frame(h, runnerwire.Exit{Runner: h.ID(), Open: []string{a.Assignment.Attempt}})
	if a := <-done; a.status != 200 || a.body != okAnswer {
		t.Fatalf("retire_busy was answered %+v", a)
	}
	if a := postTo(t, addr, ControlPrefix+"await_reports"); a.status != 200 || a.body != okAnswer {
		t.Fatalf("await_reports was answered %+v", a)
	}
	equal(t, "the report's attempts", attemptsOf(r.reports()[0]), []string{a.Assignment.Attempt})
}
