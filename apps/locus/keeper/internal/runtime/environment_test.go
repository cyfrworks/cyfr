// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"reflect"
	"testing"
	"time"
)

// The environment the service gives a runner is runner_control.json's
// written environment of its settings, and nothing else.
func TestTheRunnersEnvironmentIsTheVectorsWritten(t *testing.T) {
	var top struct {
		Environment struct {
			Written struct {
				Settings struct {
					RunnerID  string `json:"runner_id"`
					ServiceID string `json:"service_id"`
					Boot      string `json:"boot"`
				} `json:"settings"`
				Environment map[string]string `json:"environment"`
			} `json:"written"`
		} `json:"environment"`
	}
	vector(t, "runner_control.json", &top)
	w := top.Environment.Written
	if len(w.Environment) == 0 {
		t.Fatal("the vector writes no environment")
	}
	if got := RunnerEnvironment(w.Settings.RunnerID, w.Settings.ServiceID, w.Settings.Boot); !reflect.DeepEqual(got, w.Environment) {
		t.Fatalf("the runner's environment %v; the vector's %v", got, w.Environment)
	}
}

// The watch waits the grace past a subtree's deadline, at once for one
// already past it, and never more than the grace past the longest a
// subtree runs, however far its deadline.
func TestTheWatchWaitsTheGracePastTheDeadlineAndNoLongerThanTheCeiling(t *testing.T) {
	const now = int64(1_789_305_249_602)
	grace := 5 * time.Second
	for _, c := range []struct {
		deadline uint64
		want     time.Duration
	}{
		{uint64(now) + 1_000, 6 * time.Second},
		{uint64(now), grace},
		{uint64(now) - 60_000, 0},
		{0, 0},
		{uint64(now) + 1_800_000, 30*time.Minute + grace},
		{uint64(now) + 1_800_001, 30*time.Minute + grace},
		{1<<53 - 1, 30*time.Minute + grace},
		{1<<64 - 1, 30*time.Minute + grace},
	} {
		if got := watchDelay(c.deadline, now, grace); got != c.want {
			t.Errorf("a deadline of %d waits %v; want %v", c.deadline, got, c.want)
		}
	}
	if longestSubtree != 30*time.Minute {
		t.Fatalf("the longest a subtree runs is %v", longestSubtree)
	}
}
