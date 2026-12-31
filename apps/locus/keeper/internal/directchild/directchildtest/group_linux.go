// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package directchildtest is what the direct launchers' tests share.
package directchildtest

import (
	"os/exec"
	"syscall"
	"testing"
)

// Group is a process group the test makes, for a child that moves itself
// out of its own group to join: a helper that leads a group of its own, so
// the group's number is the helper's pid, 2 or more wherever the test runs
// (the test binary's own group is 1 when it runs as a container's first
// process). The helper is in the test's session, as its children are, and
// is ended by its own pid when the test ends, or with the test binary
// should it die first.
func Group(t testing.TB) int {
	t.Helper()
	helper := exec.Command("/bin/sh", "-c", "exec sleep 60")
	helper.SysProcAttr = &syscall.SysProcAttr{Setpgid: true, Pdeathsig: syscall.SIGKILL}
	if err := helper.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = helper.Process.Kill(); _ = helper.Wait() })
	return helper.Process.Pid
}
