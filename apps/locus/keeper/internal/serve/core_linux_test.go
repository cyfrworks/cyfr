// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/proc"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/stage"
)

// noCoreDump is the core limit, as coreLimit reads it, at which the kernel
// writes no core file and pipes nothing to a piped core_pattern
// (fs/coredump.c's coredump_pipe): 1, soft and hard.
const noCoreDump = "1 1"

// coreLimit is the calling process's core limit as /proc/self/limits
// gives it, `<soft> <hard>`.
func coreLimit() string {
	raw, err := os.ReadFile("/proc/self/limits")
	if err != nil {
		return "unread: " + err.Error()
	}
	for _, line := range strings.Split(string(raw), "\n") {
		if rest, ok := strings.CutPrefix(line, "Max core file size"); ok {
			if f := strings.Fields(rest); len(f) >= 2 {
				return f[0] + " " + f[1]
			}
		}
	}
	return "absent"
}

// crash is a spawn's command: it prints its core limit and the host's
// core_pattern, has a child of its own die by SIGSEGV in its folder, and
// prints whether the kernel wrote that child's core anywhere, a file or a
// piped core_pattern's collector (the wait status's core bit), and how
// many core files the folder holds.
func crash() int {
	fmt.Println("core", coreLimit())
	pattern, err := os.ReadFile(stage.CorePatternPath)
	fmt.Printf("pattern %q %v\n", strings.TrimSpace(string(pattern)), err)
	cmd := exec.Command("/bin/sh", "-c", `kill -SEGV $$`)
	_ = cmd.Run()
	if cmd.ProcessState == nil {
		fmt.Println("child not started")
		return 1
	}
	ws := cmd.ProcessState.Sys().(syscall.WaitStatus)
	fmt.Printf("child %s dumped %t\n", unix.SignalName(ws.Signal()), ws.CoreDump())
	cores, _ := filepath.Glob("core*")
	fmt.Printf("cores %d\n", len(cores))
	return 0
}

// A spawn's command, and the child it starts, hold the core limit that
// stops every core: the child's death by SIGSEGV gives its memory to no
// core file and, where the host's core_pattern is a pipe, to no collector.
func TestASpawnAndItsChildHoldTheLimitThatStopsEveryCore(t *testing.T) {
	k := boundedKeeper(t)
	spawnID, uid, rc := k.spawn(t, "core", `cd "$HOME" && exec `+k.helper+` crash`, map[string]string{}, false)
	rc.readUntil(t, func() bool { return false })
	out := string(rc.got[frame.StreamStdout])
	t.Logf("the spawn said:\n%s%s", out, rc.got[frame.StreamStderr])
	if pattern, err := os.ReadFile(stage.CorePatternPath); err != nil {
		t.Logf("the host's core_pattern is unread: %v", err)
	} else if kind := stage.CorePatternKind(strings.TrimSpace(string(pattern))); kind == "pipe" {
		t.Logf("the host's core_pattern is a pipe: the child's clear core bit shows by run that the kernel piped nothing")
	} else {
		t.Logf("the host's core_pattern is a %s: the child's clear core bit shows no core file, not the pipe's skip", kind)
	}
	for _, want := range []string{"core " + noCoreDump + "\n", "child SIGSEGV dumped false\n", "cores 0\n"} {
		if !strings.Contains(out, want) {
			t.Errorf("the spawn did not say %q", want)
		}
	}
	if exited := k.reply(t); exited["type"] != protocol.TypeExited || exited["code"] != float64(0) {
		t.Fatalf("exit: %v", exited)
	}
	if released := k.reply(t); released["type"] != protocol.TypeReleased || released["spawn_id"] != spawnID {
		t.Fatalf("after exited: %v", released)
	}
	assertRetired(t, k, uid)
}

// A tool the keeper starts outside any space, as it starts a device's
// maker or a disk's mkfs, holds the keeper's core limit.
func TestAToolTheKeeperStartsHoldsItsCoreLimit(t *testing.T) {
	k := newKeeper(t)
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	p, err := k.s.startTool(k.helper, []string{k.helper, "limits"}, nil, []uintptr{0, w.Fd(), 2}, "/", &syscall.SysProcAttr{Setpgid: true})
	w.Close()
	if err != nil {
		t.Fatal(err)
	}
	out, _ := io.ReadAll(r)
	select {
	case <-p.Done():
	case <-time.After(20 * time.Second):
		t.Fatal("the tool did not end")
	}
	if got := strings.TrimSpace(string(out)); got != noCoreDump {
		t.Fatalf("the tool's core limit is %q, not %q", got, noCoreDump)
	}
}

// A signal to a tool is said to be sent where it still runs alone, not where it has
// ended, though the keeper is yet to reap it.
func TestASignalToAToolThatEndedIsNotSaidToBeSent(t *testing.T) {
	s := &server{waiters: map[int]*child{}}
	start := func(script string) proc.Process {
		p, err := s.startTool("/bin/sh", []string{"sh", "-c", script}, []string{"PATH=/usr/bin:/bin"}, []uintptr{0, 1, 2}, "/", nil)
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	reaped := func(p proc.Process) {
		var ws unix.WaitStatus
		_, err := unix.Wait4(p.Pid(), &ws, 0, nil)
		if err != nil || !ws.Signaled() || ws.Signal() != unix.SIGTERM {
			t.Fatalf("it ended %v, %v", ws, err)
		}
		s.mu.Lock()
		close(s.waiters[p.Pid()].done)
		s.mu.Unlock()
		if p.Signal(unix.SIGTERM) {
			t.Error("a signal to a reaped tool is said to be sent")
		}
	}
	runs := start("exec sleep 60")
	if !runs.Signal(unix.SIGTERM) {
		t.Error("a signal to a running tool is not said to be sent")
	}
	reaped(runs)
	over := start("kill -TERM $$")
	var end unix.Siginfo
	if err := unix.Waitid(unix.P_PID, over.Pid(), &end, unix.WEXITED|unix.WNOWAIT, nil); err != nil {
		t.Fatal(err)
	}
	if over.Signal(unix.SIGTERM) {
		t.Error("a signal to a tool that ended is said to be sent")
	}
	reaped(over)
}

// The keeper and the guard refuse to start where they cannot set their
// core limit, their first step, saying what to change: a hard limit of 0
// cannot be raised without CAP_SYS_RESOURCE, and at 0 a piped core_pattern
// is given every crashing process's memory. With a hard limit they can
// lower, each goes on to its usage.
func TestTheKeeperAndTheGuardRefuseToStartWhereTheyCannotForbidCoreDumps(t *testing.T) {
	raw, err := os.ReadFile("/proc/self/status")
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range strings.Split(string(raw), "\n") {
		if hex, ok := strings.CutPrefix(line, "CapEff:"); ok {
			if eff, err := strconv.ParseUint(strings.TrimSpace(hex), 16, 64); err != nil || eff&(1<<unix.CAP_SYS_RESOURCE) != 0 {
				t.Skipf("this test holds CAP_SYS_RESOURCE, which raises any hard limit (%v)", err)
			}
		}
	}
	var own unix.Rlimit
	if err := unix.Getrlimit(unix.RLIMIT_CORE, &own); err != nil || own.Max < 1 {
		t.Skipf("this test's own hard core limit is below 1: %+v %v", own, err)
	}
	binary := keeperBinary(t)
	run := func(script, command string) (int, string) {
		t.Helper()
		cmd := exec.Command("/bin/sh", "-c", script, binary, command)
		out, _ := cmd.CombinedOutput()
		if cmd.ProcessState == nil {
			t.Fatalf("%s did not start: %s", script, out)
		}
		return cmd.ProcessState.ExitCode(), string(out)
	}
	refusal := "refusing to start: the container's hard core limit is 0 (operation not permitted), and CYFR needs to set it to 1 to keep a crashing program's memory from the host's core collector: " +
		"start the container with a core limit of 1, in compose's ulimits (as the shipped docker-compose.yml does), the engine's default-ulimits (daemon.json) or its own unit's LimitCORE"
	for _, command := range []string{"serve", "guard-control"} {
		// guard-control takes no argument, so one gives its usage.
		if code, out := run(`exec "$0" "$1" usage`, command); code != ExitUsage {
			t.Errorf("with its core limit settable, %s ended %d, not at its usage (%d): %s", command, code, ExitUsage, out)
		}
		code, out := run(`ulimit -c 0 && exec "$0" "$1" usage`, command)
		if code != ExitConfig || !strings.Contains(out, refusal) {
			t.Errorf("under a hard core limit of 0, %s ended %d: %s", command, code, out)
		}
	}
}
