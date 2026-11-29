// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"net/http"

	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The test build's control of the service, on its listener alone (D13):
// what the core's tests observed of the Elixir service in its own VM, they
// ask the Go role's child process over these routes. Each is a POST, its
// body ignored, answered 200 with a WorkerWire answer once done, unsigned:
// the direct launcher isolates nothing (a runner can read and signal this
// process), so no key would bound what the test build exposes. The shipped
// binary has none of it (control_shipped.go).
//
//   - runners: every runner the pool holds, each its id, state, OS pid,
//     athanor and the execution it was given for.
//   - retire_busy: every busy runner tainted with no grace, answered once
//     none is left being ended, each released.
//   - await_reports: answered once no report of a runner's end is in
//     flight, each answered by CYFR or given up.
//
// A control whose caller goes is answered unavailable.
var testControls = map[string]func(*Service, http.ResponseWriter, *http.Request){
	ControlPrefix + "runners":       runnersControl,
	ControlPrefix + "retire_busy":   retireBusyControl,
	ControlPrefix + "await_reports": awaitReportsControl,
}

// ControlPrefix begins every route of the test control.
const ControlPrefix = "/locus/test/v1/"

func runnersControl(s *Service, w http.ResponseWriter, _ *http.Request) {
	out := []any{}
	for _, r := range s.pool.Runners() {
		out = append(out, map[string]any{
			"id": r.ID, "state": r.State, "pid": r.Handle.Info().PID,
			"athanor": r.Athanor, "execution_id": r.ExecutionID,
		})
	}
	answer(w, http.StatusOK, workerwire.Ok(out))
}

func retireBusyControl(s *Service, w http.ResponseWriter, r *http.Request) {
	if err := s.pool.RetireBusy(r.Context()); err != nil {
		answer(w, http.StatusServiceUnavailable, workerwire.Error("unavailable", nil))
		return
	}
	answer(w, http.StatusOK, workerwire.Ok(true))
}

func awaitReportsControl(s *Service, w http.ResponseWriter, r *http.Request) {
	if err := s.AwaitReports(r.Context()); err != nil {
		answer(w, http.StatusServiceUnavailable, workerwire.Error("unavailable", nil))
		return
	}
	answer(w, http.StatusOK, workerwire.Ok(true))
}
