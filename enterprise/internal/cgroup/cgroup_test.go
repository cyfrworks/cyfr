// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cgroup

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// tree is one that this test may use: as root one that bounds what is in it,
// and else one in this process's own group, where that is its to change.
func tree(t *testing.T) *Tree {
	t.Helper()
	if os.Geteuid() == 0 {
		if all, err := Open(""); err == nil {
			return all
		}
	}
	own, err := Own()
	if err != nil {
		t.Skip(err)
	}
	folder := filepath.Join(mount, own, "test-"+strconv.Itoa(os.Getpid()))
	if err := os.Mkdir(folder, 0o755); err != nil {
		t.Skip("no group is this test's to change: ", err)
	}
	all, err := Unbounded(folder)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := os.Remove(all.path); err != nil {
			t.Error(err)
		}
		if err := os.Remove(folder); err != nil {
			t.Error(err)
		}
	})
	return all
}

var limits = Limits{Memory: 64 << 20, Processes: 32, Weight: 50}

// starts starts a shell in the group.
func starts(t *testing.T, g *Group, script string) *exec.Cmd {
	t.Helper()
	folder, err := g.Make(limits)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	cmd := exec.Command("/bin/sh", "-c", script)
	cmd.SysProcAttr = &syscall.SysProcAttr{UseCgroupFD: true, CgroupFD: int(folder.Fd())}
	if err := cmd.Start(); err != nil {
		t.Skip("no process is started in a group here: ", err)
	}
	return cmd
}

func within(t *testing.T, d time.Duration) context.Context {
	ctx, done := context.WithTimeout(t.Context(), d)
	t.Cleanup(done)
	return ctx
}

func TestAGroupEndsWithAllThatWasStartedInIt(t *testing.T) {
	g := tree(t).Group("one", "cyfrd")
	if empty, err := g.Empty(); err != nil || !empty {
		t.Errorf("a group there is none of is empty: %v, %v", empty, err)
	}
	if err := g.Kill(); err != nil {
		t.Error(err)
	}
	// It leaves one that is of no group of processes of its own, and ends.
	cmd := starts(t, g, "setsid sleep 60 & exit 0")
	if err := cmd.Wait(); err != nil {
		t.Fatal(err)
	}
	if empty, err := g.Empty(); err != nil || empty {
		t.Errorf("it is empty: %v, %v", empty, err)
	}
	if err := g.Remove(); err == nil {
		t.Error("it was taken away with a process in it")
	}
	if err := g.Wait(within(t, 50*time.Millisecond)); err == nil {
		t.Error("it is empty by itself")
	}
	if err := g.Kill(); err != nil {
		t.Fatal(err)
	}
	if err := g.Wait(within(t, 5*time.Second)); err != nil {
		t.Error(err)
	}
	if err := g.Remove(); err != nil {
		t.Error(err)
	}
	if _, err := os.Stat(g.home); !os.IsNotExist(err) {
		t.Errorf("the home's group is there still: %v", err)
	}
}

func TestAProcessInAGroupIsToldToEnd(t *testing.T) {
	all := tree(t)
	g, other := all.Group("one", "teller"), all.Group("one", "cyfrd")
	cmd := starts(t, g, "trap 'exit 7' TERM; while :; do sleep 0.01; done")
	beside := starts(t, other, "sleep 60")
	time.Sleep(50 * time.Millisecond)
	if err := g.Terminate(); err != nil {
		t.Error(err)
	}
	if err := cmd.Wait(); err == nil || cmd.ProcessState.ExitCode() != 7 {
		t.Errorf("it ended with %v", err)
	}
	if err := g.Wait(within(t, 5*time.Second)); err != nil {
		t.Error(err)
	}
	if err := g.Remove(); err != nil {
		t.Error(err)
	}
	// Its neighbour has not heard.
	if empty, err := other.Empty(); err != nil || empty {
		t.Errorf("the other group is empty: %v, %v", empty, err)
	}
	if err := other.Kill(); err != nil {
		t.Error(err)
	}
	_ = beside.Wait()
	if err := other.Wait(within(t, 5*time.Second)); err != nil {
		t.Error(err)
	}
	if err := other.Remove(); err != nil {
		t.Error(err)
	}
	if err := all.Group("none", "cyfrd").Terminate(); err != nil {
		t.Errorf("a group there is none of: %v", err)
	}
}

func TestSiblingGroupCanBeMadeDuringRemoval(t *testing.T) {
	var all *Tree
	if os.Geteuid() == 0 {
		all = tree(t)
	} else {
		var err error
		if all, err = Unbounded(t.TempDir()); err != nil {
			t.Fatal(err)
		}
	}
	for _, old := range []struct {
		name          string
		teller, stale bool
	}{
		{"both absent", false, false},
		{"cyfrd absent", true, false},
		{"cyfrd stale", true, true},
	} {
		t.Run(old.name, func(t *testing.T) {
			cyfrd, teller := all.Group("siblings", "cyfrd"), all.Group("siblings", "teller")
			t.Cleanup(func() {
				for _, group := range []*Group{cyfrd, teller} {
					if err := group.Remove(); err != nil {
						t.Error(err)
					}
				}
			})
			makeGroup := func(group *Group) *os.File {
				t.Helper()
				folder, err := group.Make(limits)
				if err != nil {
					t.Fatal(err)
				}
				return folder
			}
			for i := range 128 {
				if old.teller {
					_ = makeGroup(teller).Close()
				}
				var previous *os.File
				if old.stale {
					previous = makeGroup(cyfrd)
					if err := cyfrd.Kill(); err != nil {
						_ = previous.Close()
						t.Fatal(err)
					}
				}
				removed := make(chan error, 1)
				go func() { removed <- teller.Remove() }()
				fresh, makeErr := cyfrd.Make(limits)
				if err := <-removed; err != nil {
					t.Errorf("iteration %d: removing teller: %v", i, err)
				}
				if makeErr != nil {
					if previous != nil {
						_ = previous.Close()
					}
					t.Fatalf("iteration %d: making cyfrd: %v", i, makeErr)
				}
				if previous != nil {
					before, beforeErr := previous.Stat()
					after, afterErr := fresh.Stat()
					_ = previous.Close()
					if beforeErr != nil || afterErr != nil || os.SameFile(before, after) {
						t.Errorf("iteration %d: want a fresh group, got old group %v (%v) and new group %v (%v)", i, before, beforeErr, after, afterErr)
					}
				}
				_ = fresh.Close()
				if err := cyfrd.Remove(); err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}

func TestAGroupIsBounded(t *testing.T) {
	all := tree(t)
	if !all.bounds {
		t.Skip("it takes root, and a group that is this test's")
	}
	g := all.Group("one", "cyfrd")
	folder, err := g.Make(limits)
	if err != nil {
		t.Fatal(err)
	}
	folder.Close()
	for name, want := range map[string]string{
		"memory.max": "67108864", "memory.oom.group": "1", "pids.max": "32", "cpu.weight": "50",
	} {
		if is, err := os.ReadFile(filepath.Join(g.path, name)); err != nil || strings.TrimSpace(string(is)) != want {
			t.Errorf("%s is %s, %v", name, is, err)
		}
	}
	// One that takes more than its memory is ended.
	cmd := starts(t, g, "head -c 200000000 /dev/zero | tail -c 200000000 >/dev/null; exit 0")
	if err := cmd.Wait(); err == nil {
		t.Error("it had as much memory as it wanted")
	}
	if err := g.Wait(within(t, 5*time.Second)); err != nil {
		t.Error(err)
	}
	if err := g.Remove(); err != nil {
		t.Error(err)
	}
}
