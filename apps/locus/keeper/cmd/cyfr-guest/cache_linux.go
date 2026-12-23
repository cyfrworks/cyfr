// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"errors"
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// A guest keeps in its page cache what its sessions read or wrote, and on
// the host that cache is the VMM's anonymous memory: the host's keeper
// charges it to the person and cannot take it back. The guest's own kernel
// takes it back from where the alarm of its keeper's group is (keepMemory),
// and under that never. So each second the first process also writes the
// guest's dirty pages out and drops its clean page cache where a drop could
// take more than cacheFloor; free-page reporting (vm's boot arguments) then
// returns the freed pages to the host within seconds, so the person's VM is
// charged what its programs hold and its own system, not the files they
// touched. A drop takes no page a process maps, nor one written after the
// sync and still dirty, and it changes no file: a read after it reads the
// person's disk again.
const (
	// cacheEvery is the time from the end of one pass to the start of the
	// next: passes never overlap, and one held by a slow sync delays the
	// next rather than piling up.
	cacheEvery = time.Second
	// cacheFloor is the droppable cache below which a pass does nothing.
	cacheFloor = 64 << 20
)

// giveBackCache runs the cache's passes for the guest's life, apart from
// everything else the first process does: a sync that blocks on a slow disk
// holds this goroutine alone, never the reaping, the end's port or the
// relay's handoff. A pass that fails is said once, then again only after
// one succeeds.
func giveBackCache() {
	failing := false
	for {
		time.Sleep(cacheEvery) // a period, not a wait for an event
		err := cachePass()
		if err != nil && !failing {
			logf("giving back the page cache: %v", err)
		}
		failing = err != nil
	}
}

// cachePass is one pass on the guest's own /proc/meminfo, sync and
// drop_caches.
func cachePass() error {
	raw, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return err
	}
	return giveBack(raw, unix.Sync, func(mode []byte) error {
		return os.WriteFile("/proc/sys/vm/drop_caches", mode, 0o200)
	})
}

// giveBack drops the clean page cache where meminfo says a drop could take
// more than cacheFloor: it writes the dirty pages out (sync), then asks the
// kernel to drop the page cache alone, mode 1 (drop), never its dentries
// and inodes beside it.
func giveBack(meminfo []byte, sync func(), drop func(mode []byte) error) error {
	n, err := droppable(meminfo)
	if err != nil {
		return err
	}
	if n <= cacheFloor {
		return nil
	}
	sync()
	return drop([]byte("1"))
}

// droppable is what a drop of the page cache could take, from a
// /proc/meminfo: the file cache, less tmpfs's pages and the pages processes
// map, which a drop leaves.
func droppable(raw []byte) (uint64, error) {
	of, err := meminfoOf(raw, "Cached", "Buffers", "Shmem", "Mapped")
	if err != nil {
		return 0, err
	}
	// A mapped tmpfs page (a session's /dev/shm, a browser's) is in Shmem and
	// in Mapped both, so up to that much clean cache more stays: it never
	// drops for nothing.
	cache, held := of["Cached"]+of["Buffers"], of["Shmem"]+of["Mapped"]
	return cache - min(held, cache), nil
}

// meminfo reads names of the guest's /proc/meminfo, in bytes.
func meminfo(names ...string) (map[string]uint64, error) {
	raw, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return nil, err
	}
	return meminfoOf(raw, names...)
}

// meminfoOf is each of names as raw, a /proc/meminfo, says it, in bytes.
func meminfoOf(raw []byte, names ...string) (map[string]uint64, error) {
	of := map[string]uint64{}
	for _, line := range strings.Split(string(raw), "\n") {
		name, rest, _ := strings.Cut(line, ":")
		if !slices.Contains(names, name) {
			continue
		}
		kb, err := strconv.ParseUint(strings.TrimSuffix(strings.TrimSpace(rest), " kB"), 10, 54)
		if err != nil {
			return nil, fmt.Errorf("/proc/meminfo's %s: %w", name, err)
		}
		of[name] = kb << 10
	}
	for _, name := range names {
		if _, ok := of[name]; !ok {
			return nil, errors.New("/proc/meminfo has no " + name)
		}
	}
	return of, nil
}
