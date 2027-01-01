// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// refusing is a Locus that refuses to start, and what a start says of it.
var refusing = &access.LocusDown{Refused: true, Said: "the profile is another. Load this one", Container: "p-locus-1"}

const (
	refusingSaid = "CYFR is running, but no reagents, programs or builds can run in it yet. The part that runs them, locus, refuses to start: the profile is another. Load this one. Once that is fixed, run `cyfr up` again"
	openAlone    = "CYFR is running, but no reagents, programs or builds can run in it yet.\n"
)

// endsWithoutLocus fails unless err says why Locus is down, with the status that
// is neither a success's nor a failed start's.
func endsWithoutLocus(t *testing.T, err error, out string) {
	t.Helper()
	if err == nil || err.Error() != refusingSaid || ExitStatus(err) != exitWithoutLocus || exitWithoutLocus != 4 {
		t.Errorf("it answered %v (exit %d), want exit 4 and %q\n%s", err, ExitStatus(err), refusingSaid, out)
	}
}

// cyfr up waits for Locus and never says alone that CYFR runs where that does
// not: a first start still gives the setup link, and asks no question.
func TestUpSaysThatNothingRunsWhereLocusIsDown(t *testing.T) {
	t.Run("the first start", func(t *testing.T) {
		s := newFirstRunScenario(t)
		s.engine.locusDown = refusing
		out, err := firstUp(t, true, "5")
		endsWithoutLocus(t, err, out)
		if want := openAlone + "\n  Open on this computer: " + projectPrivate(t) + "/\n" + setHere(projectPrivate(t), setupTokenOf(t)); !strings.HasSuffix(out, want+"Error: "+refusingSaid+"\n") {
			t.Errorf("the first run printed:\n%s\nwant it to end, before why:\n%s", out, want)
		}
	})
	up := func(t *testing.T, prepare func(s *updateScenario)) (*updateScenario, string, error) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.engine.startReceipt = okReceipt("start")
		prepare(s)
		var out bytes.Buffer
		err := upSetUp(context.Background(), initOptions{noPull: true}, &out)
		return s, out.String(), err
	}
	t.Run("a later start", func(t *testing.T) {
		s, out, err := up(t, func(s *updateScenario) { s.engine.locusDown = refusing })
		endsWithoutLocus(t, err, out)
		if !strings.Contains(out, openAlone) || strings.Contains(out, "CYFR is running.\n") || strings.Contains(out, "Warning:") {
			t.Errorf("cyfr up printed:\n%s", out)
		}
		if len(s.engine.locusWaits) != 1 || s.engine.locusWaits[0] != access.LocusDeadline {
			t.Errorf("it waited for Locus %v, want once, for %v", s.engine.locusWaits, access.LocusDeadline)
		}
	})
	t.Run("on this machine alone", func(t *testing.T) {
		_, out, err := up(t, func(s *updateScenario) {
			s.engine.startReceipt = startedLocalFor("start", "tailnet_not_joined", map[string]string{"started": "local"})
			s.engine.locusDown = refusing
		})
		if ExitStatus(err) != exitStartedLocally || !strings.Contains(out, refusingSaid+".\n") {
			t.Errorf("it answered %v (exit %d):\n%s", err, ExitStatus(err), out)
		}
	})
	t.Run("a Locus that runs and does not answer for a part", func(t *testing.T) {
		_, out, err := up(t, func(s *updateScenario) {
			s.engine.locusDown = &access.LocusDown{Runs: true, Stands: "A part of locus, which runs them, does not answer", Said: "builds has no room"}
		})
		const says = "CYFR is running, but not all reagents, programs and builds can run in it yet"
		if want := says + ". A part of locus, which runs them, does not answer, and last said: builds has no room. Once that is fixed, run `cyfr up` again"; err == nil || err.Error() != want || ExitStatus(err) != exitWithoutLocus {
			t.Errorf("it answered %v (exit %d), want exit 4 and %q", err, ExitStatus(err), want)
		}
		if !strings.Contains(out, says+".\n") || strings.Contains(out, "no reagents, programs or builds can run") {
			t.Errorf("cyfr up printed:\n%s", out)
		}
	})
	t.Run("interrupted while it waits", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.engine.startReceipt = okReceipt("start")
		s.engine.locusDown = refusing
		ctx, stop := context.WithCancel(t.Context())
		s.engine.locusWait = stop
		var out bytes.Buffer
		err := upSetUp(ctx, initOptions{noPull: true}, &out)
		if err == nil || !strings.Contains(err.Error(), "cyfr up was interrupted after CYFR had begun to start") || strings.Contains(err.Error()+out.String(), "Locus") {
			t.Errorf("it answered %v\n%s", err, out.String())
		}
	})
	t.Run("a start that failed waits for none", func(t *testing.T) {
		s, _, err := up(t, func(s *updateScenario) { s.engine.startErr = access.ErrWaitStopped })
		if ExitStatus(err) != exitFailure || len(s.engine.locusWaits) != 0 {
			t.Errorf("it answered %v and waited %v", err, s.engine.locusWaits)
		}
	})
	t.Run("a Locus that is up", func(t *testing.T) {
		_, out, err := up(t, func(*updateScenario) {})
		if err != nil || !strings.Contains(out, "CYFR is running.\n") {
			t.Errorf("it answered %v:\n%s", err, out)
		}
	})
}

// cyfr access status says it afterwards, looking once, and nothing of it where
// nothing of the stack runs.
func TestAccessStatusSaysThatLocusIsDown(t *testing.T) {
	s := newAccessProject(t)
	s.locusDown = refusing
	head := access.Head{Browser: "none", Host: "localhost", Port: 4000, Profiles: []string{}}
	s.status = access.Status{Head: head, Words: access.Describe(head, testPrivate), Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}, {Service: readerService, Name: "p-locus-1", State: "restarting"}}}
	const says = "CYFR is running, but no reagents, programs or builds can run in it yet. The part that runs them, locus, refuses to start: the profile is another. Load this one.\n"
	var out bytes.Buffer
	if err := runAccessStatus(context.Background(), &out); err != nil || !strings.Contains(out.String(), says) || len(s.locusWaits) != 1 || s.locusWaits[0] != 0 {
		t.Errorf("status answered %v after waits of %v:\n%s", err, s.locusWaits, out.String())
	}
	s.status.Containers = []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "exited"}}
	out.Reset()
	if err := runAccessStatus(context.Background(), &out); err != nil || strings.Contains(out.String(), "can run in it") {
		t.Errorf("status of a stopped stack answered %v:\n%s", err, out.String())
	}
}

// A restore whose Locus does not come up is done, and says and answers what
// cyfr up does.
func TestARestoreSaysThatLocusIsDown(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.engine.locusDown = refusing
	out, err := r.restore(true)
	endsWithoutLocus(t, err, out)
	if !strings.Contains(out, "Restored the backup of release 0.8.0") {
		t.Errorf("the restore printed:\n%s", out)
	}
}

// One interrupted while it waits for Locus says that it is done, and nothing of
// Locus.
func TestARestoreInterruptedAsItWaitsForLocusIsDone(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.engine.locusDown = refusing
	ctx, stop := context.WithCancel(t.Context())
	r.engine.locusWait = stop
	var out bytes.Buffer
	err := runRestore(ctx, r.dir, true, &out, &out)
	const want = "cyfr restore was interrupted after CYFR had started again. The restore is done. Run `cyfr access status` to see what runs"
	if err == nil || err.Error() != want || ExitStatus(err) != exitFailure {
		t.Errorf("it answered %v (exit %d), want %q", err, ExitStatus(err), want)
	}
	if !strings.Contains(out.String(), "Restored the backup of release 0.8.0") || strings.Contains(out.String(), "can run in it") {
		t.Errorf("the restore printed:\n%s", out.String())
	}
}

// An update does not wait out a Locus that refuses to start: it ends at once, by
// Locus's own words.
func TestAnUpdateEndsAtOnceWhereLocusRefuses(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	saved := stackHealthWindow
	t.Cleanup(func() { stackHealthWindow = saved })
	stackHealthWindow = 6 * time.Second
	s.engine.locusDown = refusing
	s.stackAnswer(map[string]string{"locus": "restarting/starting"})
	began := time.Now()
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "locus (restarting) did not start. "+refusing.Why()) || strings.Contains(err.Error(), "within") {
		t.Errorf("the update answered %v\n%s", err, out)
	}
	if took := time.Since(began); took > stackHealthWindow/2 {
		t.Errorf("it took %v", took)
	}
}
