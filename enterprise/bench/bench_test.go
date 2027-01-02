// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package bench measures a node of twenty homes that all wake at once, and
// close again. It says how long it is from the first byte of a request for a
// closed home to the first byte of its answer, and what an open home has of
// memory to itself, and holds the node to leaving nothing behind:
//
//	CYFR_BENCH_DIR=/srv/bench go test -v ./bench/
//
// CYFR_BENCH_DIR is a folder on the disk that is measured. Without it the
// homes are where the system has what is temporary, which may be memory: then
// no wake waits for a disk, and that is said.
//
// The homes are fake ones, and the numbers so of cyfr-hostd's own part. With
// CYFR_PROGRAMS, a folder of the real cyfrd and cyfr-teller, they are of
// both: test/boot.sh measures those, as root, and they are held to the
// ceilings below.
package bench

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"maps"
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
	// wakesWithin is how long a home is asked that says when to ask again: it did not come to be open for now,
	// as on a machine that has much to do, and is tried again by then.
	wakesWithin = time.Minute
)

// The ceilings of the real programs. A home alone is to be woken in the time
// a person takes for none, 95 times in 100, where it takes 26 ms on the
// machine this was written on. Half of all homes have so many MB of memory
// at the most, where they have 2.7 and 0.4 there. A program that comes to
// need more has its ceiling raised with it.
const wokenWithin = 150 * time.Millisecond

var mostMB = map[string]float64{"cyfrd": 8, "teller": 2}

// bench is a node that is measured.
type bench struct {
	*testing.T
	*hosttest.Node
	// real is whether its homes are the real programs'. Those do not say yet
	// that they rest, and are closed by their operator.
	real bool
	// late are the homes that were asked again, each by its id, since that was last looked at, and rested
	// those that nobody was in for so long between two visits that they may have closed.
	late, rested *sync.Map
}

func starts(t *testing.T, homesOf int, quiet time.Duration) bench {
	t.Helper()
	b := bench{T: t, late: new(sync.Map), rested: new(sync.Map)}
	b.Node = hosttest.StartIn(t, os.Getenv("CYFR_BENCH_DIR"), homesOf, func(c *homes.Config, h *homes.Host) {
		if b.real = hosttest.Real(h); !b.real {
			c.Quiet = quiet
		}
	})
	return b
}

// visit asks the home, by a connection of its own, and is how long that took to
// its first byte and, of a fake one, what it is. Where the answer says when to ask
// again that is done, and is in how long it took.
func (b bench) visit(home hosttest.Home) (time.Duration, fakehome.Answer) {
	b.T.Helper()
	began := time.Now()
	took, got, text, err := b.Times(home.Host, "/")
	for err == nil && got.StatusCode == http.StatusServiceUnavailable {
		after, none := strconv.Atoi(got.Header.Get("Retry-After"))
		wait := time.Duration(after) * time.Second
		if none != nil || time.Since(began)+wait > wakesWithin {
			break
		}
		b.late.Store(home.ID, true)
		time.Sleep(wait)
		before := time.Since(began)
		took, got, text, err = b.Times(home.Host, "/")
		took += before
	}
	var answer fakehome.Answer
	switch {
	case err != nil || got.StatusCode >= 500 || got.StatusCode == http.StatusMisdirectedRequest:
		b.T.Errorf("%s: %v, %v", home.Host, got, err)
	case b.real:
	default:
		if err := json.Unmarshal(text, &answer); err != nil || answer.Home != home.ID {
			b.T.Errorf("%s was answered by %s, %v", home.Host, text, err)
		}
	}
	return took, answer
}

// closes has every home be closed, and is how long that took.
func (b bench) closes(all []hosttest.Home) time.Duration {
	b.T.Helper()
	began := time.Now()
	if b.real {
		var closing sync.WaitGroup
		for _, home := range all {
			closing.Go(func() {
				if err := b.Close(b.T.Context(), home.ID); err != nil {
					b.T.Error(err)
				}
			})
		}
		closing.Wait()
	}
	for _, home := range all {
		b.Closed(home)
	}
	return time.Since(began)
}

// what is what is measured.
func (b bench) what() string {
	if b.real {
		return "cyfrd, each beside its cyfr-teller"
	}
	return "this test's own program, each beside another"
}

func TestTwentyHomesWakeAtOnceAndClose(t *testing.T) {
	b := starts(t, count, quiet)
	on := filesystem(t, b.Root)
	var (
		mu         sync.Mutex
		cold, warm []time.Duration
		closing    []time.Duration
		late       int
	)
	opened := map[string]int64{}
	for round := range rounds {
		var all sync.WaitGroup
		for _, home := range b.Homes {
			all.Go(func() {
				began := time.Now()
				woke, _ := b.visit(home)
				again, _ := b.visit(home)
				if time.Since(began)-woke >= quiet {
					b.rested.Store(home.ID, true)
				}
				mu.Lock()
				defer mu.Unlock()
				cold, warm = append(cold, woke), append(warm, again)
			})
		}
		all.Wait()
		closing = append(closing, b.closes(b.Homes))
		for id, row := range b.Rows() {
			// Each was opened once in each round. One that was asked again, or may have closed between the
			// two visits, was so once at the least.
			_, isLate := b.late.LoadAndDelete(id)
			_, hasRested := b.rested.LoadAndDelete(id)
			if more := row.Generation - opened[id]; row.State != store.Closed || more < 1 || more > 1 && !isLate && !hasRested {
				t.Errorf("%s is written down as %+v, and was opened %d times before round %d", id, row, opened[id], round+1)
			}
			if opened[id] = row.Generation; isLate {
				late++
			}
		}
	}
	b.Halt() // Which fails where a socket is left.
	t.Logf("%d homes of %s, %d times, all at once, on %s:", count, b.what(), rounds, on)
	t.Logf("woken    p50 %s, p95 %s, most %s", at(cold, 50), at(cold, 95), at(cold, 100))
	t.Logf("open     p50 %s, p95 %s, most %s", at(warm, 50), at(warm, 95), at(warm, 100))
	t.Logf("all closed after %s at the most", at(closing, 100))
	if late > 0 {
		t.Logf("%d were asked again, since they were not open in their time:", late)
		for line := range strings.Lines(b.Log.String()) {
			if strings.Contains(line, `"level":"WARN"`) {
				t.Log(strings.TrimSpace(line))
			}
		}
	}

	// One alone, as most are woken.
	one := starts(t, 1, quiet)
	var alone []time.Duration
	for range count {
		woke, _ := one.visit(one.Homes[0])
		alone = append(alone, woke)
		one.closes(one.Homes)
	}
	t.Logf("one alone, %d times: woken p50 %s, p95 %s, most %s", count, at(alone, 50), at(alone, 95), at(alone, 100))
	if is := at(alone, 95); b.real && is > wokenWithin {
		t.Errorf("one alone is woken in %s, and is to be in %s", is, wokenWithin)
	}
}

// Twenty that stay open, each two processes of its own.
func TestWhatAnOpenHomeHasOfMemory(t *testing.T) {
	b := starts(t, count, homes.Quiet)
	private := map[string][]int{}
	for _, home := range b.Homes {
		_, answer := b.visit(home)
		pids := map[string]int{"cyfrd": answer.PID}
		if b.Grouped {
			for _, program := range []string{"cyfrd", "teller"} {
				pids[program] = hosttest.Running(home.ID, program)
			}
		}
		for program, pid := range pids {
			kb, err := privateKB(pid)
			if errors.Is(err, fs.ErrPermission) {
				// As root without CAP_SYS_PTRACE, of a home that is another user's.
				t.Logf("private memory is not this test's to read, and is not said: %v", err)
				return
			}
			if err != nil || kb == 0 {
				t.Fatalf("the %s of %s has %d kB to itself, %v", program, home.Host, kb, err)
			}
			private[program] = append(private[program], kb)
		}
	}
	for _, program := range slices.Sorted(maps.Keys(private)) {
		all := private[program]
		slices.Sort(all)
		if is := float64(all[count/2]) / 1024; b.real && is > mostMB[program] {
			t.Errorf("a %s has %.1f MB to itself, and is to have %.1f at the most", program, is, mostMB[program])
		}
		t.Logf("%d open homes of %s: private memory of a %s p50 %.1f MB, p95 %.1f MB, most %.1f MB", count, b.what(), program,
			float64(all[count/2])/1024, float64(all[count*95/100-1])/1024, float64(all[count-1])/1024)
	}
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
