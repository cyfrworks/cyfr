// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"os"
	"os/exec"
	"syscall"
	"testing"

	"golang.org/x/sys/windows"
)

// A job's process that still runs is counted wherever the stack ends: each
// depth asks from a goroutine of its own, whose stack is small, so at some
// of them it grows, and moves, inside the call.
func TestAJobsRunningProcessIsCountedAtEveryDepth(t *testing.T) {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(job)
	// This test's own program, suspended before it runs anything.
	c := exec.Command(os.Args[0])
	c.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_SUSPENDED}
	if err := c.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = c.Process.Kill()
		_ = c.Wait()
	}()
	h, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(c.Process.Pid))
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(h)
	if err := windows.AssignProcessToJobObject(job, h); err != nil {
		t.Fatal(err)
	}
	for depth := range 256 {
		counted := make(chan uint32)
		go below(depth, func() {
			active, err := activeProcesses(job)
			if err != nil {
				t.Error(err)
			}
			counted <- active
		})
		if active := <-counted; active != 1 {
			t.Errorf("at depth %d the job's one process was counted as %d", depth, active)
		}
	}
}

// below runs f under depth frames of the stack.
//
//go:noinline
func below(depth int, f func()) {
	if depth == 0 {
		f()
		return
	}
	below(depth-1, f)
}
