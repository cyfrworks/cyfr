// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !windows

package cmd

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// A restore killed at any step leaves a home that either is untouched
// (killed before the bar) or is barred from starting: the restore's record says
// so, so 'cyfr up' refuses and cyfrd refuses every start, and the stopped
// containers that predate the bar are gone before anything of the snapshot
// lands. Killed once the restore is declared, the bar is down. Run again, the
// restore puts every part back and declares it.
func TestARestoreKilledLeavesTheHomeBarredOrUntouched(t *testing.T) {
	for asks, compose := range map[string][]byte{access.RestoreRecord: shippedCompose(t), ".env": askingEnv(t)} {
		for _, c := range []struct {
			kill string
			// barred: the bar is up; landed: the parts are back.
			barred, landed bool
		}{
			{"stop-cyfrd", false, false},
			{"rm", true, false},
			{"config", true, false},
			{"eval", true, false},
			{"mark", true, true},
			{"up", false, true},
		} {
			t.Run(asks+" "+c.kill, func(t *testing.T) {
				r := newRestoreScenario(t, compose, nil, nil)
				r.edit(".env", editedEnv)
				r.edit("data/home/blobs/ab/x", "rewritten")
				r.answer(c.kill+".kill", "")
				cmd := exec.Command(os.Args[0], "-test.run=^TestRestoreProcessHelper$", "-test.count=1")
				cmd.Env = append(os.Environ(), "CYFR_TEST_RESTORE_SNAPSHOT="+r.dir)
				out, err := cmd.CombinedOutput()
				var exit *exec.ExitError
				if !errors.As(err, &exit) || exit.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
					t.Fatalf("the restore was not killed at %s (%v):\n%s", c.kill, err, out)
				}

				log := r.log()
				rm := slices.IndexFunc(log, func(line string) bool { return strings.HasPrefix(line, profiles+"rm --force cyfrd") })
				read1 := slices.IndexFunc(log, func(line string) bool { return strings.HasSuffix(line, " config --format json") })
				if c.kill != "stop-cyfrd" && (rm < 0 || read1 >= 0 && read1 < rm) {
					t.Errorf("the stopped cyfrd container was not removed before the configuration read:\n%s", strings.Join(log, "\n"))
				}
				snapshot, barred := restoreBarred(filepath.Join(r.project, ".env"))
				if barred != c.barred || barred && snapshot != r.dir {
					t.Errorf("killed at %s, the bar is of %q (%v), want barred %v", c.kill, snapshot, barred, c.barred)
				}
				if got, want := read(t, filepath.Join(r.project, "data", "home", "blobs", "ab", "x")), map[bool]string{true: "blob", false: "rewritten"}[c.landed]; got != want {
					t.Errorf("killed at %s, the blob holds %q, want %q", c.kill, got, want)
				}
				switch {
				case c.barred:
					r.barred()
					// The compose file in place gives cyfrd the bar from .env.
					if values, err := access.ReadEnvValues(".env"); err != nil || asks == ".env" && (c.kill == "eval" || c.landed) && values[restoreBarrier] != r.dir {
						t.Errorf("killed at %s, .env gives cyfrd the bar %q (%v)", c.kill, values[restoreBarrier], err)
					}
				case !c.landed:
					if got := read(t, filepath.Join(r.project, ".env")); got != editedEnv {
						t.Errorf("killed before the bar, .env holds %q, want it as it was", got)
					}
				default:
					if got := read(t, filepath.Join(r.project, ".env")); got != string(r.env) {
						t.Errorf("killed after the declaration, .env holds %q, want the snapshot's", got)
					}
				}

				// The lock dies with the restore that held it; the restore runs
				// again from the start and lowers the bar.
				if err := os.Remove(filepath.Join(r.fake, c.kill+".kill")); err != nil {
					t.Fatal(err)
				}
				if out, err := r.restore(true); err != nil {
					t.Fatalf("the restore run again: %v\n%s", err, out)
				}
				if _, barred := restoreBarred(filepath.Join(r.project, ".env")); barred {
					t.Errorf("the restore run again left the bar up")
				}
				if got := read(t, filepath.Join(r.project, "data", "home", "blobs", "ab", "x")); got != "blob" {
					t.Errorf("the restore run again left the blob %q", got)
				}
			})
		}
	}
}
