// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// A run its bound ends is ended whole before runWithin answers, a child
// that ignores SIGTERM among them, which never finishes its work after the
// answer; the answer is errOverran, never the run's own status. A run
// within its bound answers its own, and what it left running in its group
// is ended before the answer too.
func TestRunWithinEndsTheWholeTreeAtItsBound(t *testing.T) {
	marker := filepath.Join(t.TempDir(), "finished")
	c := exec.Command("/bin/sh", "-c", "(trap '' TERM; /bin/sleep 0.6; printf finished > \"$1\") & wait", "probe", marker)
	start := time.Now()
	err := runWithin(200*time.Millisecond, c)
	if !errors.Is(err, errOverran) || err.Error() != "it did not finish within 200ms" {
		t.Fatalf("the bounded run answered %v", err)
	}
	if took := time.Since(start); took > 2*boundGrace {
		t.Errorf("the bounded run took %v", took)
	}
	time.Sleep(time.Second) // sleep-ok: longer than the child's own work, which a bound that ended it never finishes
	if _, err := os.Stat(marker); err == nil {
		t.Error("a child finished its work after the bound answered")
	}

	left := filepath.Join(t.TempDir(), "left")
	var exit *exec.ExitError
	if err := runWithin(time.Minute, exec.Command("/bin/sh", "-c", "(/bin/sleep 0.6; printf left > \"$1\") & exit 7", "probe", left)); !errors.As(err, &exit) || exit.ExitCode() != 7 {
		t.Errorf("a run within its bound answered %v, want its status 7", err)
	}
	time.Sleep(time.Second) // sleep-ok: longer than the work the run left behind, which its end ended
	if _, err := os.Stat(left); err == nil {
		t.Error("what a run left running in its group finished after it answered")
	}
}
