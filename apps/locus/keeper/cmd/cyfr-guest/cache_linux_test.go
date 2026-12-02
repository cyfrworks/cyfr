// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"fmt"
	"testing"
)

func meminfoOf(cached, buffers, shmem, mapped uint64) []byte {
	return fmt.Appendf(nil, "MemTotal:        4765952 kB\nMemFree:         3067104 kB\nBuffers:         %8d kB\n"+
		"Cached:          %8d kB\nShmem:           %8d kB\nMapped:          %8d kB\nAnonPages:         77824 kB\n",
		buffers, cached, shmem, mapped)
}

func TestDroppableIsTheFileCacheLessTmpfsAndMappedPages(t *testing.T) {
	// The guest after a 1,216 MiB fetch (the probe's figures): 1,291 MiB
	// cached, 5 MiB buffers, 53 MiB mapped, nothing in tmpfs.
	got, err := droppable(meminfoOf(1291<<10, 5<<10, 20, 53<<10))
	if err != nil || got != (1291+5-53)<<20-20<<10 {
		t.Fatalf("droppable = %d, %v", got, err)
	}
	if got <= cacheFloor {
		t.Fatalf("a fetch's cache of %d bytes is under the floor", got)
	}
}

func TestAMappedOrTmpfsCacheIsNothingToDrop(t *testing.T) {
	for _, c := range []struct{ cached, buffers, shmem, mapped uint64 }{
		{cached: 520 << 10, buffers: 4 << 10, mapped: 468 << 10}, // 418 MiB mapped by a process, as the probe's
		{cached: 900 << 10, shmem: 890 << 10},                    // a scratch home on the guest's tmpfs
		{cached: 30 << 10, buffers: 8 << 10, mapped: 50 << 10},   // more mapped than cached: nothing
	} {
		got, err := droppable(meminfoOf(c.cached, c.buffers, c.shmem, c.mapped))
		if err != nil || got > cacheFloor {
			t.Fatalf("%+v: droppable = %d, %v: a pass would drop", c, got, err)
		}
	}
}

func TestAMeminfoWithoutItsLinesIsRefused(t *testing.T) {
	if _, err := droppable([]byte("MemTotal: 4765952 kB\nCached: 1000 kB\n")); err == nil {
		t.Fatal("a meminfo with no Buffers, Shmem or Mapped line was read")
	}
	if _, err := droppable([]byte("Cached: lots kB\nBuffers: 1 kB\nShmem: 1 kB\nMapped: 1 kB\n")); err == nil {
		t.Fatal("a meminfo whose Cached is not a number was read")
	}
}
