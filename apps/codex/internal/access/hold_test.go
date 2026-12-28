// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"testing"
)

// heldAndStopped holds the running stack for cause and stops all of it,
// as a command that stops the stack itself does, then ends the process
// there: the lock's descriptor closed, nothing else cleaned up, and the
// home opened by a new engine, as the next command.
func heldAndStopped(t *testing.T, h *testHome, cause string) {
	t.Helper()
	h.fake.startStack(t, h.head())
	if err := h.e.Hold(cause); err != nil {
		t.Fatal(err)
	}
	if _, err := h.e.Stop(bg, cause, true); err != nil {
		t.Fatal(err)
	}
	if running := h.fake.runningServices(); len(running) != 0 {
		t.Fatalf("%v still run after the stop", running)
	}
	h.crash()
	h.open()
}

// holdJournal is the hold the journal holds, failing when it holds none.
func holdJournal(t *testing.T, h *testHome) journal {
	t.Helper()
	j, err := h.e.readJournal()
	if err != nil || j == nil {
		t.Fatalf("the journal holds %+v (%v), want the hold", j, err)
	}
	return *j
}

// A command that dies after it held and stopped the running stack, under
// any cause, a cause the engine has never named included, leaves the start
// it owed to the next command's recovery: .env's head starts as Start
// starts it, and the hold's receipt, durable, names the cause; nothing of
// the hold is left and the start after the recovery runs.
func TestRecoveryStartsTheStackADeadCommandHeld(t *testing.T) {
	for _, cause := range []string{"backup", "update", "a-command-not-yet-written"} {
		t.Run(cause, func(t *testing.T) {
			h := newHome(t)
			heldAndStopped(t, h, cause)
			j := holdJournal(t, h)
			wantDigest := requestDigest(map[string]any{"op": "hold", "cause": cause})
			if j.Op != "hold" || j.Cause != cause || j.Phase != "held" || len(j.RequestID) != 32 || j.RequestDigest != wantDigest {
				t.Errorf("the hold is %+v", j)
			}
			receipts, err := h.e.Resume(bg)
			if err != nil {
				t.Fatal(err)
			}
			head := h.head()
			want := Receipt{RequestID: j.RequestID, RequestDigest: wantDigest, Op: "hold", Cause: cause, State: "completed", Outcome: "ok", FinalHead: &head}
			if len(receipts) != 1 {
				t.Fatalf("recovery answered %+v, want the hold's receipt", receipts)
			}
			got := receipts[0]
			got.At = want.At
			if !reflect.DeepEqual(got, want) {
				t.Errorf("recovery answered %+v, want %+v", got, want)
			}
			durable, ok, err := h.e.readReceipt(j.RequestID)
			durable.At = want.At
			if err != nil || !ok || !reflect.DeepEqual(durable, want) {
				t.Errorf("the durable receipt is %+v (found %v, %v)", durable, ok, err)
			}
			h.assertConverged(baseStack...)
			if rc, err := h.e.Start(bg, "up"); err != nil || rc.Outcome != "ok" {
				t.Errorf("the start after recovery answered %+v, %v", rc, err)
			}
			if again, err := h.e.Resume(bg); err != nil || len(again) != 0 {
				t.Errorf("a second recovery answered %+v, %v", again, err)
			}
		})
	}
}

// A hold strands no start: Start while the journal holds it is not
// refused, and it closes the hold with no receipt of its own, the command
// that held the stack reporting its start; nothing is left for recovery.
func TestTheHoldersStartClosesTheHold(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	if err := h.e.Hold("backup"); err != nil {
		t.Fatal(err)
	}
	j := holdJournal(t, h)
	if _, err := h.e.Stop(bg, "backup", true); err != nil {
		t.Fatal(err)
	}
	if rc, err := h.e.StartWithin(bg, "backup", HealthDeadline); err != nil || rc.Outcome != "ok" {
		t.Fatalf("the holder's start answered %+v, %v", rc, err)
	}
	h.assertConverged(baseStack...)
	if _, ok, err := h.e.readReceipt(j.RequestID); ok || err != nil {
		t.Errorf("the closed hold wrote a receipt (%v)", err)
	}
	h.crash()
	h.open()
	if receipts, err := h.e.Resume(bg); err != nil || len(receipts) != 0 {
		t.Errorf("recovery after the holder's start answered %+v, %v", receipts, err)
	}
}

// A start that fails closes the hold too: the command reports it, and the
// next command does not start the stack again on the hold's account.
func TestAFailedStartOfTheHolderClosesTheHold(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	if err := h.e.Hold("backup"); err != nil {
		t.Fatal(err)
	}
	h.fake.mu.Lock()
	h.fake.st.Health = "unhealthy"
	h.fake.mu.Unlock()
	if _, err := h.e.StartWithin(bg, "backup", HealthDeadline); err == nil || !strings.Contains(err.Error(), unhealthyWords) {
		t.Fatalf("the unhealthy start answered %v", err)
	}
	if j, err := h.e.readJournal(); j != nil || err != nil {
		t.Errorf("the journal holds %+v (%v) after the holder's start", j, err)
	}
}

// Release closes the hold with nothing started: a command that dies after
// it, as an update after its switch, leaves the stack stopped, and the
// next command's recovery starts nothing and answers no receipt.
func TestAReleasedHoldStartsNothing(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	if err := h.e.Hold("update"); err != nil {
		t.Fatal(err)
	}
	if _, err := h.e.Stop(bg, "update", true); err != nil {
		t.Fatal(err)
	}
	if err := h.e.Release(); err != nil {
		t.Fatal(err)
	}
	h.crash()
	h.open()
	before := len(h.fake.calls())
	receipts, err := h.e.Resume(bg)
	if err != nil || len(receipts) != 0 {
		t.Errorf("recovery after the release answered %+v, %v", receipts, err)
	}
	for _, c := range h.fake.calls()[before:] {
		if strings.Contains(" "+c.String()+" ", " up ") {
			t.Errorf("recovery after the release started %s", c)
		}
	}
	h.assertConverged()
	if err := h.e.Release(); err != nil {
		t.Errorf("a release with no hold answered %v", err)
	}
}

// A dead holder's start that fails in recovery is told, its reason in the
// receipt, and the hold is finished, so no later command starts it again
// on the hold's account.
func TestRecoveryOfAHoldWhoseStartFailsFinishesIt(t *testing.T) {
	h := newHome(t)
	heldAndStopped(t, h, "backup")
	j := holdJournal(t, h)
	h.fake.mu.Lock()
	h.fake.st.Health = "unhealthy"
	h.fake.mu.Unlock()
	receipts, err := h.e.Resume(bg)
	if err != nil {
		t.Fatal(err)
	}
	want := Receipt{RequestID: j.RequestID, RequestDigest: j.RequestDigest, Op: "hold", Cause: "backup", State: "completed", Outcome: "failed",
		Payload: map[string]string{"reason": unhealthyWords}}
	if len(receipts) != 1 {
		t.Fatalf("recovery answered %+v", receipts)
	}
	got := receipts[0]
	got.At = want.At
	if !reflect.DeepEqual(got, want) {
		t.Errorf("recovery answered %+v, want %+v", got, want)
	}
	if j, err := h.e.readJournal(); j != nil || err != nil {
		t.Errorf("the journal holds %+v (%v) after recovery", j, err)
	}
}

// A start that failed is said only for as long as CYFR does not run: the
// receipt of it goes with the next start that works, and with a release, which
// a command makes that puts something else in the stack's place. Another
// operation's receipt stays.
func TestAFailedStartIsForgottenOnceCYFRRuns(t *testing.T) {
	for name, mends := range map[string]func(h *testHome) error{
		"a start":   func(h *testHome) error { _, err := h.e.Start(bg, "up"); return err },
		"a release": func(h *testHome) error { return h.e.Release() },
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			h.fake.startStack(t, h.head())
			if _, err := h.e.Switch(bg, h.request(id(1), domainTarget, "")); err != nil {
				t.Fatal(err)
			}
			heldAndStopped(t, h, "backup")
			h.fake.mu.Lock()
			h.fake.st.Health = "unhealthy"
			h.fake.mu.Unlock()
			if _, err := h.e.Resume(bg); err != nil {
				t.Fatal(err)
			}
			if s, err := h.e.Status(bg); err != nil || s.Last == nil || s.Last.Op != "hold" || s.Last.Outcome != "failed" {
				t.Fatalf("the status after the start that failed is %+v, %v", s.Last, err)
			}
			h.fake.mu.Lock()
			h.fake.st.Health = "healthy"
			h.fake.mu.Unlock()
			if err := mends(h); err != nil {
				t.Fatal(err)
			}
			if s, err := h.e.Status(bg); err != nil || s.Last == nil || s.Last.RequestID != id(1) {
				t.Errorf("the last change is %+v, %v, not the switch", s.Last, err)
			}
		})
	}
}

// A command that is to stop the stack itself makes no start that is owed: the
// hold stands, and stands for the next command where this one makes no use of
// it.
func TestAnOwedStartIsLeftToWhoeverStopsTheStack(t *testing.T) {
	h := newHome(t)
	heldAndStopped(t, h, "backup")
	j := holdJournal(t, h)
	if receipts, err := h.e.ResumeOwing(bg); err != nil || len(receipts) != 0 {
		t.Fatalf("it answered %+v, %v", receipts, err)
	}
	if running := h.fake.runningServices(); len(running) != 0 {
		t.Errorf("it started %v", running)
	}
	if again := holdJournal(t, h); again.RequestID != j.RequestID {
		t.Errorf("the hold is %+v, not %+v", again, j)
	}
	if receipts, err := h.e.Resume(bg); err != nil || len(receipts) != 1 || receipts[0].Outcome != "ok" {
		t.Errorf("the next command's recovery answered %+v, %v", receipts, err)
	}
	h.assertConverged(baseStack...)
}

// A start whose wait is stopped leaves what it started, and says which it was.
func TestAStartsWaitStopsWithItsContext(t *testing.T) {
	h := newHome(t)
	ctx, stop := context.WithCancel(bg)
	h.fake.mu.Lock()
	h.fake.st.Health = "starting"
	h.fake.mu.Unlock()
	h.fake.hook = func(_ context.Context, call *fakeCall) *fakeAnswer {
		if call.Args[0] == "inspect" {
			stop()
		}
		return nil
	}
	before := h.clock.Now()
	if _, err := h.e.Start(ctx, "backup"); !errors.Is(err, ErrWaitStopped) {
		t.Fatalf("the start answered %v", err)
	}
	if waited := h.clock.Now().Sub(before); waited > HealthDeadline/2 {
		t.Errorf("it waited %s", waited)
	}
	h.assertConverged(baseStack...)
}

// A hold is refused while the journal holds another operation, which it
// leaves as it was, and without the lock.
func TestHoldRefusesOverAnotherOperationAndWithoutTheLock(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	r := h.request(id(1), domainTarget, "")
	if !h.killAt("journal:switch:stopped", func(e *Engine) { e.Switch(bg, r) }) {
		t.Fatal("the switch never stopped")
	}
	journalPath := filepath.Join(h.dir, stateDir, journalFile)
	before, _ := os.ReadFile(journalPath)
	if err := h.e.Hold("backup"); err == nil || err.Error() != "access: the switch "+id(1)+" is unfinished" {
		t.Errorf("a hold over an unfinished switch answered %v", err)
	}
	if after, _ := os.ReadFile(journalPath); string(after) != string(before) {
		t.Errorf("the refused hold changed the journal:\n%s", after)
	}

	other := newHome(t)
	e, err := Open(other.dir, other.fake)
	if err != nil {
		t.Fatal(err)
	}
	if err := e.Hold("backup"); err == nil {
		t.Error("a hold without the lock was taken")
	}
}

// A hold whose recovery cannot read .env stays for the next command, and
// recovery answers the error with no receipt and starts nothing; once .env
// reads again, the next recovery starts the stack. .env is made unreadable
// by a directory in its place, which every system's read refuses, where a
// mode bit holds back neither root nor Windows.
func TestAHoldStaysWhileEnvCannotBeRead(t *testing.T) {
	h := newHome(t)
	heldAndStopped(t, h, "backup")
	j := holdJournal(t, h)
	env := filepath.Join(h.dir, ".env")
	if err := os.Rename(env, env+".aside"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(env, 0o700); err != nil {
		t.Fatal(err)
	}
	if _, err := os.ReadFile(env); err == nil {
		t.Fatal("a directory in .env's place reads")
	}
	before := len(h.fake.calls())
	receipts, err := h.e.Resume(bg)
	if err == nil || len(receipts) != 0 {
		t.Errorf("recovery over an unreadable .env answered %+v, %v", receipts, err)
	}
	if calls := h.fake.calls()[before:]; slices.ContainsFunc(calls, func(c fakeCall) bool { return strings.Contains(" "+c.String()+" ", " up ") }) {
		t.Errorf("recovery over an unreadable .env started the stack: %v", calls)
	}
	if after := holdJournal(t, h); after.RequestID != j.RequestID {
		t.Errorf("the hold became %+v", after)
	}

	if err := os.Remove(env); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(env+".aside", env); err != nil {
		t.Fatal(err)
	}
	receipts, err = h.e.Resume(bg)
	if err != nil || len(receipts) != 1 || receipts[0].RequestID != j.RequestID || receipts[0].Outcome != "ok" {
		t.Errorf("recovery once .env reads answered %+v, %v", receipts, err)
	}
	h.assertConverged(baseStack...)
}

// A release that fails leaves the hold: the next command's recovery starts
// CYFR as .env then holds it, as the update says when it cannot release.
func TestAHoldWhoseReleaseFailsIsStartedByTheNextCommand(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	if err := h.e.Hold("update"); err != nil {
		t.Fatal(err)
	}
	if _, err := h.e.Stop(bg, "update", true); err != nil {
		t.Fatal(err)
	}
	h.e.failWrite = func(name, step string) error {
		if filepath.Base(name) == journalFile && step == "remove" {
			return errors.New("injected removal failure")
		}
		return nil
	}
	if err := h.e.Release(); err == nil || !strings.Contains(err.Error(), "injected removal failure") {
		t.Fatalf("the release answered %v", err)
	}
	j := holdJournal(t, h)
	h.crash()
	h.open()
	receipts, err := h.e.Resume(bg)
	if err != nil || len(receipts) != 1 || receipts[0].RequestID != j.RequestID || receipts[0].Outcome != "ok" || receipts[0].Cause != "update" {
		t.Fatalf("recovery answered %+v, %v", receipts, err)
	}
	if final := receipts[0].FinalHead; final == nil || final.Digest() != h.head().Digest() {
		t.Errorf("recovery started %+v, want .env's head", final)
	}
	h.assertConverged(baseStack...)
}

// A start of the holder that .env refuses before any docker call closes
// the hold all the same: the command answered, and the next command
// recovers nothing.
func TestAHoldersStartRefusedByEnvClosesTheHold(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	if err := h.e.Hold("backup"); err != nil {
		t.Fatal(err)
	}
	if _, err := h.e.Stop(bg, "backup", true); err != nil {
		t.Fatal(err)
	}
	env := filepath.Join(h.dir, ".env")
	original, err := os.ReadFile(env)
	if err != nil {
		t.Fatal(err)
	}
	writeFile(t, env, append(append([]byte{}, original...), "COMPOSE_FILE=other.yml\n"...))
	if _, err := h.e.StartWithin(bg, "backup", HealthDeadline); refusalCode(err) != "compose_env_refused" {
		t.Fatalf("the holder's start answered %v", err)
	}
	if j, err := h.e.readJournal(); j != nil || err != nil {
		t.Errorf("the journal holds %+v (%v) after the refused start", j, err)
	}
	writeFile(t, env, original)
	h.crash()
	h.open()
	before := len(h.fake.calls())
	if receipts, err := h.e.Resume(bg); err != nil || len(receipts) != 0 {
		t.Errorf("recovery after the refused start answered %+v, %v", receipts, err)
	}
	if calls := h.fake.calls()[before:]; slices.ContainsFunc(calls, func(c fakeCall) bool { return strings.Contains(" "+c.String()+" ", " up ") }) {
		t.Errorf("recovery after the refused start started the stack: %v", calls)
	}
	h.assertConverged()
}

// A recovery whose start worked and whose receipt could not be written
// leaves the hold unfinished, its answer the receipt the hold gives with
// why the outcome was lost; CYFR runs.
func TestAHoldWhoseRecoveryReceiptFailsStaysUnfinished(t *testing.T) {
	h := newHome(t)
	heldAndStopped(t, h, "backup")
	j := holdJournal(t, h)
	h.e.failWrite = func(name, step string) error {
		if filepath.Base(filepath.Dir(name)) == receiptsDir && step == "write" {
			return errors.New("injected receipt failure")
		}
		return nil
	}
	receipts, _ := h.e.Resume(bg)
	if len(receipts) != 1 {
		t.Fatalf("recovery answered %+v", receipts)
	}
	got := receipts[0]
	want := Receipt{RequestID: j.RequestID, RequestDigest: j.RequestDigest, Op: "hold", Cause: "backup", State: "accepted", Phase: "held", At: got.At,
		Code: "access_outcome_unknown", Payload: map[string]string{"reason": got.Payload["reason"]}}
	if !reflect.DeepEqual(got, want) || !strings.Contains(got.Payload["reason"], "injected receipt failure") {
		t.Errorf("recovery answered %+v, want %+v", got, want)
	}
	if running := h.fake.runningServices(); !slices.Equal(running, baseStack) {
		t.Errorf("%v run, want the started stack", running)
	}
}

// A release whose removal of the journal worked and whose directory sync
// failed answers an error with the hold gone: the next command's recovery
// starts nothing, which is why the update says the next command "may"
// start CYFR.
func TestAHoldWhoseReleaseSyncFailsStartsNothing(t *testing.T) {
	if runtime.GOOS == "windows" || os.Geteuid() == 0 {
		t.Skip("needs a directory this user may write and not read")
	}
	h := newHome(t)
	h.fake.startStack(t, h.head())
	if err := h.e.Hold("update"); err != nil {
		t.Fatal(err)
	}
	if _, err := h.e.Stop(bg, "update", true); err != nil {
		t.Fatal(err)
	}
	state := filepath.Join(h.dir, stateDir)
	info, err := os.Stat(state)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(state, info.Mode().Perm()) })
	if err := os.Chmod(state, 0o300); err != nil {
		t.Fatal(err)
	}
	if err := h.e.Release(); err == nil || !strings.Contains(err.Error(), "permission denied") {
		t.Fatalf("the release answered %v", err)
	}
	if err := os.Chmod(state, info.Mode().Perm()); err != nil {
		t.Fatal(err)
	}
	if j, err := h.e.readJournal(); j != nil || err != nil {
		t.Fatalf("the journal holds %+v (%v): the removal did not happen", j, err)
	}
	h.crash()
	h.open()
	before := len(h.fake.calls())
	if receipts, err := h.e.Resume(bg); err != nil || len(receipts) != 0 {
		t.Errorf("recovery answered %+v, %v", receipts, err)
	}
	if calls := h.fake.calls()[before:]; slices.ContainsFunc(calls, func(c fakeCall) bool { return strings.Contains(" "+c.String()+" ", " up ") }) {
		t.Errorf("recovery started the stack: %v", calls)
	}
	h.assertConverged()
}
