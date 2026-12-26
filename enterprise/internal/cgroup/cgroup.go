// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package cgroup has each process of a home's in a group of its own of the
// kernel's (cgroup v2): what it may use of the machine is bounded there, and
// whatever it started is found there and ended with it, by this cyfr-hostd or
// by the next one.
package cgroup

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const (
	mount = "/sys/fs/cgroup"
	// daemon is the group of cyfr-hostd itself, beside those of the homes:
	// the kernel bounds no group that has both processes and groups in it.
	daemon      = "daemon"
	homes       = "homes"
	controllers = "+memory +pids +cpu"
	// lookAgainAfter is how often a group is asked whether it is empty.
	lookAgainAfter = 10 * time.Millisecond
)

// Limits are what one group may use.
type Limits struct {
	// Memory is in bytes, none of it on a disk.
	Memory    int64
	Processes int
	// Weight is its share of the processors where there are not enough, from 1
	// to 10,000: 100 is any other group's.
	Weight int
}

// Tree is the groups of a node's homes.
type Tree struct {
	// Base is the group they are in, below the root of all groups.
	Base string
	path string
	// bounds is whether the kernel bounds what is in them.
	bounds bool
	// dirs keeps a sibling's cleanup from removing a parent during creation.
	dirs sync.Mutex
}

// Open is the tree in the group base, a path below the root of all groups, or
// where base is empty in the one this process is in. It has to be this
// process's to change: a service manager hands one over (systemd by
// Delegate=yes). What runs in it already goes into a group of its own there.
func Open(base string) (*Tree, error) {
	var about unix.Statfs_t
	if err := unix.Statfs(mount, &about); err != nil || about.Type != unix.CGROUP2_SUPER_MAGIC {
		return nil, fmt.Errorf("%s is no cgroup v2: %v", mount, err)
	}
	if base == "" {
		own, err := Own()
		if err != nil {
			return nil, err
		}
		// Started there by a service manager, or by this function before.
		if base = own; filepath.Base(own) == daemon {
			base = filepath.Dir(own)
		}
	}
	at := filepath.Join(mount, base)
	aside := filepath.Join(at, daemon)
	if err := mkdir(aside); err != nil {
		return nil, err
	}
	running, err := pids(at)
	if err != nil {
		return nil, err
	}
	for _, pid := range running {
		if err := write(aside, "cgroup.procs", strconv.Itoa(pid)); err != nil && !errors.Is(err, unix.ESRCH) {
			return nil, err
		}
	}
	t := &Tree{Base: base, path: filepath.Join(at, homes), bounds: true}
	if err := errors.Join(write(at, "cgroup.subtree_control", controllers), mkdir(t.path), write(t.path, "cgroup.subtree_control", controllers)); err != nil {
		return nil, fmt.Errorf("the group %s is not this process's to share out: %w", at, err)
	}
	return t, nil
}

// Find is the tree that a cyfr-hostd opened in the group base, for whoever is
// in another group, or nil where there is none any more: then nothing is left
// of what was in it.
func Find(base string) *Tree {
	t := &Tree{Base: base, path: filepath.Join(mount, base, homes), bounds: true}
	if _, err := os.Stat(t.path); err != nil {
		return nil
	}
	return t
}

// Discard takes the tree away that an earlier cyfr-hostd had, of which no
// group is left, and what that was in itself where it is empty too.
func (t *Tree) Discard() error {
	if err := os.Remove(t.path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	// A service manager may have a use for it, or take it away.
	_ = os.Remove(filepath.Join(filepath.Dir(t.path), daemon))
	return nil
}

// Unbounded is a tree in the folder of a group that this process may change
// and that bounds nothing, for a test that does not run as root.
func Unbounded(folder string) (*Tree, error) {
	t := &Tree{path: filepath.Join(folder, homes)}
	return t, mkdir(t.path)
}

// Own is the path of the group this process is in.
func Own() (string, error) {
	text, err := os.ReadFile("/proc/self/cgroup")
	if err != nil {
		return "", err
	}
	path, found := strings.CutPrefix(strings.TrimSpace(string(text)), "0::/")
	if !found || strings.Contains(path, "\n") {
		return "", fmt.Errorf("this process is not of one cgroup v2: %q", text)
	}
	return "/" + path, nil
}

// Group is the group of one program of a home's.
type Group struct {
	tree       *Tree
	home, path string
}

// Group is the group of the program of the home.
func (t *Tree) Group(home, program string) *Group {
	above := filepath.Join(t.path, home)
	return &Group{tree: t, home: above, path: filepath.Join(above, program)}
}

// Make creates a fresh group with these limits and returns its folder for
// starting the process. The caller closes the folder.
func (g *Group) Make(limits Limits) (*os.File, error) {
	g.tree.dirs.Lock()
	defer g.tree.dirs.Unlock()
	// On some kernels, a group that has been killed also kills the next
	// process cloned into it.
	if err := remove(g.path); err != nil {
		return nil, err
	}
	if err := mkdir(g.home); err != nil {
		return nil, err
	}
	if g.tree.bounds {
		if err := write(g.home, "cgroup.subtree_control", controllers); err != nil {
			return nil, err
		}
	}
	if err := os.Mkdir(g.path, 0o755); err != nil {
		return nil, err
	}
	if g.tree.bounds {
		// What is past its memory ends whole, and not one process of it.
		err := errors.Join(
			write(g.path, "memory.max", strconv.FormatInt(limits.Memory, 10)),
			write(g.path, "memory.oom.group", "1"),
			write(g.path, "pids.max", strconv.Itoa(limits.Processes)),
			write(g.path, "cpu.weight", strconv.Itoa(limits.Weight)))
		// A kernel that accounts for no swap has no such file, and no swap of
		// a group's to bound.
		if swap := write(g.path, "memory.swap.max", "0"); swap != nil && !errors.Is(swap, fs.ErrNotExist) {
			err = errors.Join(err, swap)
		}
		if err != nil {
			return nil, err
		}
	}
	return os.Open(g.path)
}

// Empty is whether no process is in the group, which one that is not there
// has none in.
func (g *Group) Empty() (bool, error) {
	text, err := os.ReadFile(filepath.Join(g.path, "cgroup.events"))
	if errors.Is(err, fs.ErrNotExist) || errors.Is(err, unix.ENODEV) {
		return true, nil
	}
	if err != nil {
		return false, err
	}
	return strings.Contains(string(text), "populated 0"), nil
}

// Wait answers once the group is empty.
func (g *Group) Wait(ctx context.Context) error {
	for {
		if empty, err := g.Empty(); err != nil || empty {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(lookAgainAfter):
		}
	}
}

// Terminate asks every process in the group to end.
func (g *Group) Terminate() error {
	running, err := pids(g.path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	for _, pid := range running {
		if told := unix.Kill(pid, unix.SIGTERM); told != nil && !errors.Is(told, unix.ESRCH) {
			err = errors.Join(err, told)
		}
	}
	return err
}

// Kill ends every process in the group, those it starts meanwhile too.
func (g *Group) Kill() error {
	if err := write(g.path, "cgroup.kill", "1"); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}

// Remove takes the group away, which is empty, and the home's with it once
// that has no other.
func (g *Group) Remove() error {
	g.tree.dirs.Lock()
	defer g.tree.dirs.Unlock()
	if err := remove(g.path); err != nil {
		return err
	}
	if err := remove(g.home); err != nil && !errors.Is(err, unix.EBUSY) && !errors.Is(err, unix.ENOTEMPTY) {
		return err
	}
	return nil
}

// RemoveHome removes the home's group after its programs' groups are gone.
func (t *Tree) RemoveHome(home string) error {
	t.dirs.Lock()
	defer t.dirs.Unlock()
	return remove(filepath.Join(t.path, home))
}

func remove(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}

func pids(folder string) (all []int, err error) {
	text, err := os.ReadFile(filepath.Join(folder, "cgroup.procs"))
	if err != nil {
		return nil, err
	}
	for one := range strings.FieldsSeq(string(text)) {
		pid, err := strconv.Atoi(one)
		if err != nil {
			return nil, err
		}
		// 0 is one that is not of this process's namespace, and nobody it
		// could tell: to the kernel it would be this process itself.
		if pid > 0 {
			all = append(all, pid)
		}
	}
	return all, nil
}

func mkdir(path string) error {
	if err := os.Mkdir(path, 0o755); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	return nil
}

func write(folder, name, text string) error {
	file, err := os.OpenFile(filepath.Join(folder, name), os.O_WRONLY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	_, err = file.WriteString(text)
	return errors.Join(err, file.Close())
}
