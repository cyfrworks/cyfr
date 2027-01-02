// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build windows

package cmd

import (
	"errors"
	"fmt"
	"os/exec"
	"runtime"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/cyfr/codex/internal/access"
)

// runWithin runs cmd to its end, or for at most within, in a job of its own
// (access.StartInJob). At the bound the whole job is ended. A run the bound
// ended answers errOverran, never its own status.
func runWithin(within time.Duration, cmd *exec.Cmd) error {
	cmd.WaitDelay = boundGrace
	job, err := access.StartInJob(cmd)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(job)
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	bound := time.NewTimer(within)
	defer bound.Stop()
	select {
	case err := <-done:
		// What the run left behind in its job is ended too.
		return errors.Join(err, endJob(job))
	case <-bound.C:
	}
	gerr := endJob(job)
	<-done
	return errors.Join(fmt.Errorf("%w %v", errOverran, within), gerr)
}

// jobAccounting is JOBOBJECT_BASIC_ACCOUNTING_INFORMATION.
type jobAccounting struct {
	TotalUserTime, TotalKernelTime, ThisPeriodTotalUserTime, ThisPeriodTotalKernelTime int64
	TotalPageFaultCount, TotalProcesses, ActiveProcesses, TotalTerminatedProcesses     uint32
}

// endJob ends every process of job and waits until none is left, at most
// boundGrace, answering an error where one still is.
func endJob(job windows.Handle) error {
	_ = windows.TerminateJobObject(job, 1)
	deadline := time.Now().Add(boundGrace)
	for {
		active, err := activeProcesses(job)
		if err != nil {
			return err
		}
		if active == 0 {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("%d processes of the job were still running %v after it was ended", active, boundGrace)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: the pace of asking Windows whether a job it was asked to end is gone
	}
}

// activeProcesses is how many processes of job still run.
func activeProcesses(job windows.Handle) (uint32, error) {
	var info jobAccounting
	// Windows writes its answer to info's address, which the call takes as a
	// number: info must not move with the stack.
	var pin runtime.Pinner
	defer pin.Unpin()
	pin.Pin(&info)
	err := windows.QueryInformationJobObject(job, windows.JobObjectBasicAccountingInformation, uintptr(unsafe.Pointer(&info)), uint32(unsafe.Sizeof(info)), nil)
	return info.ActiveProcesses, err
}
