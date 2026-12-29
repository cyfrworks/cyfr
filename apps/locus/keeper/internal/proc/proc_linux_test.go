// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package proc

import (
	"os"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// started starts script under sh by Own, its input a pipe the test closes.
func started(t *testing.T, script string) (*own, *os.File) {
	t.Helper()
	null, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	defer null.Close()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	p, err := Own("/bin/sh", []string{"sh", "-c", script}, []string{}, []uintptr{r.Fd(), null.Fd(), null.Fd()}, "/", nil)
	_ = r.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = w.Close(); p.Kill(false); <-p.Done() })
	return p.(*own), w
}

func ended(t *testing.T, p Process) {
	t.Helper()
	select {
	case <-p.Done():
	case <-time.After(10 * time.Second):
		t.Fatal("the process was not reaped")
	}
}

// A process Own started is reaped by its pid and its end is its own; one
// whose end another wait took is said so, never read as an exit 0.
func TestOwnSaysAnEndAndOneAnotherWaitTook(t *testing.T) {
	p, in := started(t, "read x; exit 7")
	_ = in.Close()
	ended(t, p)
	if ws, err := p.Status(); err != nil || !ws.Exited() || ws.ExitStatus() != 7 {
		t.Fatalf("a process that exited 7 ended %v, %v", ws, err)
	}

	p, in = started(t, "read x; exit 0")
	// Own's reap waits on the lock, and another wait takes the child first.
	p.mu.Lock()
	_ = in.Close()
	var ws unix.WaitStatus
	_, err := unix.Wait4(p.pid, &ws, 0, nil)
	p.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	ended(t, p)
	if _, err := p.Status(); err == nil {
		t.Fatal("an end another wait took was read as the process's own")
	}
}

// A kill reaches a process Own started while it runs: Own's wait holds its
// lock only to reap, once the process has ended.
func TestOwnKillsARunningProcess(t *testing.T) {
	p, _ := started(t, "read x")
	go p.Kill(false)
	ended(t, p)
	if ws, err := p.Status(); err != nil || !ws.Signaled() || ws.Signal() != unix.SIGKILL {
		t.Fatalf("a killed process ended %v, %v", ws, err)
	}
}

// A signal reaches a running process, and is not said to have reached one that has
// ended, reaped or not.
func TestOwnSignalsARunningProcess(t *testing.T) {
	p, _ := started(t, "read x")
	if !p.Signal(unix.SIGTERM) {
		t.Fatal("a signal to a running process is not said to be sent")
	}
	ended(t, p)
	if ws, err := p.Status(); err != nil || !ws.Signaled() || ws.Signal() != unix.SIGTERM {
		t.Fatalf("a process sent SIGTERM ended %v, %v", ws, err)
	}
	if p.Signal(unix.SIGTERM) {
		t.Fatal("a signal to a reaped process is said to be sent")
	}

	// One that has ended, whose reap waits on the lock.
	p, in := started(t, "read x")
	p.mu.Lock()
	_ = in.Close()
	var end unix.Siginfo
	err := unix.Waitid(unix.P_PID, p.pid, &end, unix.WEXITED|unix.WNOWAIT, nil)
	sent := SignalChild(p.pid, unix.SIGTERM)
	p.mu.Unlock()
	if err != nil || sent {
		t.Fatalf("a signal to an ended process is said to be sent: %t, %v", sent, err)
	}
}

// A signal is named as an `exited` reply names it: its SIG name, or Go's
// spelling of one that has none.
func TestASignalIsNamedAsAnExitedReplyNamesIt(t *testing.T) {
	for sig, want := range map[unix.Signal]string{
		unix.SIGKILL: "SIGKILL", unix.SIGTERM: "SIGTERM", unix.SIGSYS: "SIGSYS", unix.Signal(40): "signal 40",
	} {
		if got := SignalName(sig); got != want {
			t.Errorf("signal %d is named %q, not %q", int(sig), got, want)
		}
	}
}
