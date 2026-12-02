// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// A guest keeps in its page cache everything its sessions read or wrote, and
// on the host that cache is the VMM's anonymous memory: the host's keeper
// charges it to the person, cannot take it back, and a guest the size of the
// pool is never short of memory itself, so it never lets go. Each second the
// first process writes the guest's dirty pages out and drops its clean page
// cache where a drop could take more than cacheFloor; free-page reporting
// (vm's boot arguments) then returns the freed pages to the host within
// seconds, so the person's VM is charged what its programs hold and its own
// system, not the files they touched. A drop takes no page a process maps,
// nor one written after the sync and still dirty, and it changes no file:
// a read after it reads the person's disk again.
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

// cachePass drops the guest's clean page cache where a drop could take more
// than cacheFloor, after writing its dirty pages out.
func cachePass() error {
	raw, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return err
	}
	n, err := droppable(raw)
	if err != nil {
		return err
	}
	if n <= cacheFloor {
		return nil
	}
	unix.Sync()
	return os.WriteFile("/proc/sys/vm/drop_caches", []byte("1"), 0o200)
}

// droppable is what a drop of the page cache could take, from a
// /proc/meminfo: the file cache, less tmpfs's pages and the pages processes
// map, which a drop leaves.
func droppable(meminfo []byte) (uint64, error) {
	kb := map[string]uint64{}
	for _, line := range strings.Split(string(meminfo), "\n") {
		name, rest, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		switch name {
		case "Cached", "Buffers", "Shmem", "Mapped":
			n, err := strconv.ParseUint(strings.TrimSuffix(strings.TrimSpace(rest), " kB"), 10, 64)
			if err != nil {
				return 0, fmt.Errorf("/proc/meminfo's %s: %w", name, err)
			}
			kb[name] = n
		}
	}
	for _, name := range []string{"Cached", "Buffers", "Shmem", "Mapped"} {
		if _, ok := kb[name]; !ok {
			return 0, errors.New("/proc/meminfo has no " + name)
		}
	}
	cache, held := kb["Cached"]+kb["Buffers"], kb["Shmem"]+kb["Mapped"]
	if cache <= held {
		return 0, nil
	}
	return (cache - held) << 10, nil
}
