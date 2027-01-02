// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build windows

package access

import (
	"context"
	"errors"
	"os/exec"
	"time"

	"golang.org/x/sys/windows"
)

// run runs docker in a Job Object of its own (StartInJob). The deadline, a
// cancelled ctx and the call's end each terminate the whole job.
func (s *systemDocker) run(ctx context.Context, bin string, args []string, deadline time.Duration, _ string, streams func(*exec.Cmd)) (int, error) {
	cmd := exec.Command(bin, args...)
	streams(cmd)
	cmd.WaitDelay = waitGrace
	job, err := StartInJob(cmd)
	if err != nil {
		return -1, err
	}
	defer windows.CloseHandle(job)
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	timer := time.NewTimer(deadline)
	defer timer.Stop()
	hit := false
	select {
	case err = <-done:
	case <-timer.C:
		windows.TerminateJobObject(job, watchdogDeadline)
		hit = true
		err = <-done
	case <-ctx.Done():
		windows.TerminateJobObject(job, 1)
		err = <-done
		return -1, errors.Join(ctx.Err(), err)
	}
	return exitStatus(err, hit)
}
