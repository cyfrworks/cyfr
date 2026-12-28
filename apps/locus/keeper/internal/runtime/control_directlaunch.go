// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"net/http"
	"syscall"

	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The test build's control of the service, on its listener alone (D13):
// what the core's tests observe of the service, they ask the Go role's
// child process over these routes. Their one definition is
// contracts/vectors/locus_test_control.json, which the core's test helper
// reads too: each route a POST, its body ignored but signal's, answered 200
// with a WorkerWire answer once done, unsigned: the direct launcher isolates
// nothing (a runner can read and signal this process), so no key would
// bound what the test build exposes. The shipped binary has none of it
// (control_shipped.go).
//
//   - runners: every runner the pool holds, in its order, each its id,
//     state, OS pid, and the athanor and execution it was given for, null
//     while it holds none. The pid is read from the runner's process
//     (processes.Pid), 0 before it has one and from the moment its exit is
//     heard, before its reap: a listed pid is never one the kernel has back.
//   - retire_busy: every busy runner tainted with no grace, answered once
//     none is left being ended, each released, with the ids of those it
//     ended. It is the one way anything but the service taints a runner.
//   - await_reports: answered once no report of a runner's end is in
//     flight, each answered by CYFR or given up; answered unavailable, 503,
//     once the service has ended, since no report of it will be.
//   - signal: its body {"runner": id, "signal": "STOP", "CONT" or "KILL"}
//     and nothing else; the runner's process is sent the signal while it
//     runs (processes.Signal), answered true, or false for a runner whose
//     process has exited or that this role runs none of. It is the one way
//     a test signals a runner: the role holds its child, so no signal goes
//     to a pid the child's reap gave back. Any other body is refused 400
//     malformed, as the listener refuses one.
//
// A pool that has ended holds no runner: runners and retire_busy then
// answer none. A control whose caller goes is answered nothing.
var testControls = map[string]func(*Service, http.ResponseWriter, *http.Request){
	ControlPrefix + "runners":       runnersControl,
	ControlPrefix + "retire_busy":   retireBusyControl,
	ControlPrefix + "await_reports": awaitReportsControl,
	ControlPrefix + "signal":        signalControl,
}

// processes are the runners' processes the control reads and signals by
// runner: the direct launcher's, or those of a test's keeper over it. A
// keeper without them lists no pid and signals nothing.
type processes interface {
	Pid(runner string) int
	Signal(runner string, sig syscall.Signal) bool
}

// controlSignals are the signals the signal route sends, by the names its
// body gives.
var controlSignals = map[string]syscall.Signal{"STOP": syscall.SIGSTOP, "CONT": syscall.SIGCONT, "KILL": syscall.SIGKILL}

// signalBodyBytes bounds a signal route's body.
const signalBodyBytes = 1024

// ControlPrefix begins every route of the test control.
const ControlPrefix = "/locus/test/v1/"

// controlRunner is one runner as the control lists it.
type controlRunner struct {
	ID, State            string
	PID                  int
	Athanor, ExecutionID string
}

// runnersValue is the value of runners' answer: each runner's members, an
// athanor or execution it does not hold null.
func runnersValue(rs []controlRunner) []any {
	out := []any{}
	for _, r := range rs {
		out = append(out, map[string]any{
			"id": r.ID, "state": r.State, "pid": r.PID,
			"athanor": nullable(r.Athanor), "execution_id": nullable(r.ExecutionID),
		})
	}
	return out
}

func nullable(s string) any {
	if s == "" {
		return nil
	}
	return s
}

// idsValue is the value of retire_busy's answer.
func idsValue(ids []string) []any {
	out := []any{}
	for _, id := range ids {
		out = append(out, id)
	}
	return out
}

func runnersControl(s *Service, w http.ResponseWriter, _ *http.Request) {
	var rs []controlRunner
	p, _ := s.o.Keeper.(processes)
	for _, r := range s.pool.Runners() {
		pid := 0
		if p != nil {
			pid = p.Pid(r.ID)
		}
		rs = append(rs, controlRunner{ID: r.ID, State: r.State, PID: pid, Athanor: r.Athanor, ExecutionID: r.ExecutionID})
	}
	answer(w, http.StatusOK, workerwire.Ok(runnersValue(rs)))
}

func retireBusyControl(s *Service, w http.ResponseWriter, r *http.Request) {
	ended, err := s.pool.RetireBusy(r.Context())
	if err != nil {
		// Only the request's own context ends the wait: its caller is gone.
		return
	}
	answer(w, http.StatusOK, workerwire.Ok(idsValue(ended)))
}

func awaitReportsControl(s *Service, w http.ResponseWriter, r *http.Request) {
	if err := s.AwaitReports(r.Context()); err != nil {
		answer(w, http.StatusServiceUnavailable, workerwire.Error("unavailable", nil))
		return
	}
	answer(w, http.StatusOK, workerwire.Ok(true))
}

func signalControl(s *Service, w http.ResponseWriter, r *http.Request) {
	runner, sig, ok := signalAsk(w, r)
	if !ok {
		s.o.Log.Warn("%s %q refused: malformed", r.Method, r.URL.Path)
		answer(w, http.StatusBadRequest, workerwire.Error("malformed", nil))
		return
	}
	p, _ := s.o.Keeper.(processes)
	answer(w, http.StatusOK, workerwire.Ok(p != nil && p.Signal(runner, sig)))
}

// signalAsk is a signal route's body read: a runner's id and a signal of
// controlSignals, its two members and no other.
func signalAsk(w http.ResponseWriter, r *http.Request) (string, syscall.Signal, bool) {
	body, over, err := listener.ReadBody(w, r, signalBodyBytes)
	if over || err != nil {
		return "", 0, false
	}
	o, err := wirejson.Object(body)
	if err != nil || len(o) != 2 {
		return "", 0, false
	}
	runner, _ := o["runner"].(string)
	name, _ := o["signal"].(string)
	sig, known := controlSignals[name]
	return runner, sig, runner != "" && known
}
