// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package bench measures a node of twenty homes that all wake at once, and
// rest again. It says how long a request for a closed home takes to its first
// byte and what an open home has of memory to itself, and holds the node to
// leaving nothing behind:
//
//	CYFR_BENCH_DIR=/srv/bench go test -v ./bench/
//
// CYFR_BENCH_DIR is a folder on the disk that is measured. Without it the
// homes are where the system has what is temporary, which may be memory: then
// no wake waits for a disk, and that is said.
//
// The numbers are of fake homes, so of cyfr-hostd's own part, and are said
// and not held to a ceiling.
package bench

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

func TestMain(m *testing.M) {
	fakehome.Main()
	os.Exit(m.Run())
}

const (
	count  = 20
	rounds = 5
	quiet  = 100 * time.Millisecond
)

// visit asks the home once, by a connection of its own, and is how long it
// took.
func visit(t *testing.T, n *hosttest.Node, home hosttest.Home) (time.Duration, fakehome.Answer) {
	t.Helper()
	began := time.Now()
	got, text, err := n.Ask(http.MethodGet, home.Host, "/", nil)
	took := time.Since(began)
	var answer fakehome.Answer
	if err != nil || got.StatusCode != http.StatusOK {
		t.Errorf("%s: %v, %v", home.Host, got, err)
	} else if err := json.Unmarshal(text, &answer); err != nil || answer.Home != home.ID {
		t.Errorf("%s was answered by %s, %v", home.Host, text, err)
	}
	return took, answer
}

func TestTwentyHomesWakeAtOnceAndRest(t *testing.T) {
	dir := os.Getenv("CYFR_BENCH_DIR")
	n := hosttest.StartIn(t, dir, count, func(c *homes.Config, _ *homes.Host) { c.Quiet = quiet })
	on := filesystem(t, n.Root)
	var (
		mu         sync.Mutex
		cold, warm []time.Duration
		pids       []int
		closing    []time.Duration
	)
	for round := range rounds {
		var all sync.WaitGroup
		for _, home := range n.Homes {
			all.Go(func() {
				woke, answer := visit(t, n, home)
				again, _ := visit(t, n, home)
				if answer.Generation != int64(round+1) {
					t.Errorf("%s was opened %d times by round %d", home.Host, answer.Generation, round+1)
				}
				mu.Lock()
				defer mu.Unlock()
				cold, warm, pids = append(cold, woke), append(warm, again), append(pids, answer.PID)
			})
		}
		all.Wait()
		began := time.Now()
		for _, home := range n.Homes {
			n.Closed(home)
		}
		closing = append(closing, time.Since(began))
		for id, row := range n.Rows() {
			if row.State != store.Closed || row.Generation != int64(round+1) {
				t.Errorf("%s is written down as %+v", id, row)
			}
		}
	}
	n.Halt()
	left := slices.DeleteFunc(pids, hosttest.Gone)
	if len(left) != 0 {
		t.Errorf("%d processes are there still", len(left))
	}
	t.Logf("%d homes, %d times, all at once, on %s:", count, rounds, on)
	t.Logf("woken    p50 %s, p95 %s, most %s", at(cold, 50), at(cold, 95), at(cold, 100))
	t.Logf("open     p50 %s, p95 %s, most %s", at(warm, 50), at(warm, 95), at(warm, 100))
	t.Logf("all closed after %s at the most, %s of which they rest", at(closing, 100), quiet)
	t.Logf("left behind: %d processes, 0 sockets", len(left))

	// One alone, as most are woken.
	one := hosttest.StartIn(t, dir, 1, func(c *homes.Config, _ *homes.Host) { c.Quiet = quiet })
	var alone []time.Duration
	for range count {
		woke, _ := visit(t, one, one.Homes[0])
		alone = append(alone, woke)
		one.Closed(one.Homes[0])
	}
	t.Logf("one alone, %d times: woken p50 %s, p95 %s, most %s", count, at(alone, 50), at(alone, 95), at(alone, 100))
}

// Twenty that stay open, each a process of its own.
func TestWhatAnOpenHomeHasOfMemory(t *testing.T) {
	n := hosttest.StartIn(t, os.Getenv("CYFR_BENCH_DIR"), count, nil)
	var private []int
	for _, home := range n.Homes {
		_, answer := visit(t, n, home)
		kb, err := privateKB(answer.PID)
		if errors.Is(err, fs.ErrPermission) {
			// As root without CAP_SYS_PTRACE, of a home that is another user's.
			t.Logf("private memory is not this test's to read, and is not said: %v", err)
			return
		}
		if err != nil || kb == 0 {
			t.Fatalf("%s has %d kB to itself, %v", home.Host, kb, err)
		}
		private = append(private, kb)
	}
	slices.Sort(private)
	t.Logf("%d open homes, each this test's own program: private memory p50 %.1f MB, most %.1f MB",
		count, float64(private[count/2])/1024, float64(private[count-1])/1024)
}

// privateKB is what the process has in memory that no other has too.
func privateKB(pid int) (sum int, err error) {
	text, err := os.ReadFile(fmt.Sprintf("/proc/%d/smaps_rollup", pid))
	if err != nil {
		return 0, err
	}
	for line := range strings.Lines(string(text)) {
		words := strings.Fields(line)
		if len(words) == 3 && (words[0] == "Private_Clean:" || words[0] == "Private_Dirty:") {
			kb, err := strconv.Atoi(words[1])
			if err != nil {
				return 0, err
			}
			sum += kb
		}
	}
	return sum, nil
}

// filesystem is what the folder is on, by name where it is a usual one.
func filesystem(t *testing.T, folder string) string {
	t.Helper()
	var about unix.Statfs_t
	if err := unix.Statfs(folder, &about); err != nil {
		t.Fatal(err)
	}
	names := map[int64]string{
		unix.TMPFS_MAGIC: "tmpfs, which is memory: no wake waits for a disk", unix.EXT4_SUPER_MAGIC: "ext4", unix.XFS_SUPER_MAGIC: "xfs",
		unix.BTRFS_SUPER_MAGIC: "btrfs", unix.OVERLAYFS_SUPER_MAGIC: "overlayfs",
	}
	if name, known := names[int64(about.Type)]; known {
		return name
	}
	return fmt.Sprintf("a file system of type %#x", about.Type)
}

// at is the time that so many in a hundred are within.
func at(all []time.Duration, percent int) time.Duration {
	slices.Sort(all)
	return all[max(0, (len(all)*percent+99)/100-1)].Round(10 * time.Microsecond)
}
