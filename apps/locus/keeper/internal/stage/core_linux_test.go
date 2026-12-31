// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package stage

import (
	"fmt"
	"os"
	"strings"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"
)

// raiseHelperEnv has the test binary, run again, be a stage raising
// SIGSTOP on itself, as it raises a command's crash signal.
const raiseHelperEnv = "STAGE_TEST_RAISE"

// A stage that ends itself by its command's signal holds the core limit
// that stops every core as the signal is raised: SIGSTOP holds it there to
// be read.
func TestARaiseKeepsTheLimitThatStopsEveryCore(t *testing.T) {
	if os.Getenv(raiseHelperEnv) == "1" {
		raise(unix.SIGSTOP)
		os.Exit(0)
	}
	var own unix.Rlimit
	if err := unix.Getrlimit(unix.RLIMIT_CORE, &own); err != nil || own.Max < 1 {
		t.Skipf("this test's own hard core limit is below 1: %+v %v", own, err)
	}
	pid, err := syscall.ForkExec(os.Args[0], []string{os.Args[0], "-test.run=^TestARaiseKeepsTheLimitThatStopsEveryCore$"}, &syscall.ProcAttr{
		Env:   append(os.Environ(), raiseHelperEnv+"=1"),
		Files: []uintptr{0, 1, 2},
	})
	if err != nil {
		t.Fatal(err)
	}
	var ws unix.WaitStatus
	if _, err := unix.Wait4(pid, &ws, unix.WUNTRACED, nil); err != nil || !ws.Stopped() {
		t.Fatalf("the raising stage: %v, status %v", err, ws)
	}
	raw, rerr := os.ReadFile(fmt.Sprintf("/proc/%d/limits", pid))
	_ = unix.Kill(pid, unix.SIGKILL)
	_, _ = unix.Wait4(pid, &ws, 0, nil)
	if rerr != nil {
		t.Fatal(rerr)
	}
	var got string
	for _, line := range strings.Split(string(raw), "\n") {
		if rest, ok := strings.CutPrefix(line, "Max core file size"); ok {
			got = strings.Join(strings.Fields(rest)[:2], " ")
		}
	}
	// 1, soft and hard: the limit at which the kernel writes no core file
	// and pipes nothing to a piped core_pattern (fs/coredump.c's
	// coredump_pipe).
	if got != "1 1" {
		t.Fatalf("the stage raised its signal at the core limit %q, not \"1 1\"", got)
	}
}

// The start warns of a host's core_pattern that names a socket, which
// ignores every core limit, saying what an operator can do, and of one it
// cannot read; of no pipe and no file pattern.
func TestTheStartWarnsOfASocketCorePatternAndAnUnreadOne(t *testing.T) {
	for _, pattern := range []string{"@/run/coredump.socket\n", "@@/run/coredump.socket"} {
		got := CorePatternLine(pattern, nil)
		if !strings.Contains(got, strings.TrimSpace(pattern)) ||
			!strings.Contains(got, "on this host a crashing program's memory may be sent to the host's core collector, and CYFR cannot prevent it") ||
			!strings.Contains(got, "a pipe (|) or file form of the host's kernel.core_pattern keeps it from the collector") {
			t.Errorf("%q warned %q", pattern, got)
		}
	}
	if got := CorePatternLine("", os.ErrPermission); !strings.Contains(got, "could not be read (permission denied)") {
		t.Errorf("an unread pattern warned %q", got)
	}
	for _, pattern := range []string{"|/usr/share/apport/apport -p%p -s%s -c%c -d%d -P%P -u%u -g%g -F%F -- %E\n", "|/usr/lib/systemd/systemd-coredump %P %u %g %s %t %c %h %d %F", "core\n", "/var/crash/core.%e.%p", ""} {
		if got := CorePatternLine(pattern, nil); got != "" {
			t.Errorf("%q warned %q", pattern, got)
		}
	}
}
