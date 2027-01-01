// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/link"
)

// machineRegion is the region file of the scenario's machine, in its
// link-state volume.
func (s *updateScenario) machineRegion() string {
	return filepath.Join(s.linkVolume(), filepath.Base(link.RegionFile))
}

// regionScenario is a restore scenario whose snapshot, the update's, was
// taken of a server whose link runs on region 7.
func regionScenario(t *testing.T) *restoreScenario {
	return newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.linkRegion("7\n") })
}

// A restore puts the snapshot's relay region back where the link service
// reads it, in place of this machine's or on a machine that has no volume
// yet: through a one-off run of the snapshot's link service, after every
// other part and before the declaration and the start, so the restored
// link service starts on the region the snapshot's server ran on. The
// link service's own reader takes what was written.
func TestRestorePutsTheLinksRegionBack(t *testing.T) {
	for name, machine := range map[string]func(*restoreScenario){
		"over this machine's": func(r *restoreScenario) { r.linkRegion("3\n") },
		"on another machine": func(r *restoreScenario) {
			if err := os.RemoveAll(r.linkVolume()); err != nil {
				t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			r := regionScenario(t)
			machine(r)
			out, err := r.restore(true)
			if err != nil {
				t.Fatalf("restore answered %v\n%s", err, out)
			}
			if region, err := link.ReadRegion(r.machineRegion()); err != nil || region != 7 {
				t.Errorf("the link service reads region %d (%v), want the snapshot's 7; the file holds %q", region, err, read(t, r.machineRegion()))
			}
			if info, err := os.Stat(r.machineRegion()); err != nil || info.Mode().Perm() != 0600 {
				t.Errorf("the region file is %v (%v), want its user's alone", info, err)
			}
			if entries, _ := os.ReadDir(r.linkVolume()); len(entries) != 1 {
				t.Errorf("the write left %d entries in the volume, want the region alone", len(entries))
			}
			log := r.log()
			wrote := slices.IndexFunc(log, writesRegion)
			last := -1
			for i, line := range log {
				if strings.Contains(line, "cyfr-restore-write-") && !writesRegion(line) {
					last = i
				}
			}
			declared, started := at(log, profiles+testOffline+testMark), at(log, "ENGINE start restore")
			if wrote < 0 || last < 0 || wrote < last || declared < wrote || started < declared {
				t.Errorf("the region was not written after the other parts (%d after %d), before the declaration (%d) and the start (%d):\n%s", wrote, last, declared, started, strings.Join(log, "\n"))
			}
			if wrote >= 0 && !strings.HasSuffix(log[wrote], " sh "+link.RegionFile+" 7") {
				t.Errorf("the region's write names %q, want the link service's own file and the snapshot's region", log[wrote])
			}
			if !strings.Contains(out, "Restoring the private link's relay region...\n") {
				t.Errorf("the restore did not say it puts the region back:\n%s", out)
			}
		})
	}
}

// A snapshot with no region restores none: the machine's region stays as
// it is, and no run of the link service is made.
func TestRestoreOfASnapshotWithNoRegionRestoresNone(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.linkRegion("3\n")
	if out, err := r.restore(true); err != nil {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if got := read(t, r.machineRegion()); got != "3\n" {
		t.Errorf("the machine's region is %q, want it left as it was", got)
	}
	if slices.ContainsFunc(r.log(), writesRegion) {
		t.Errorf("the restore ran the link service:\n%s", strings.Join(r.log(), "\n"))
	}
}

// A snapshot whose region the link service's reader refuses, or one
// beside a compose file with no link service to put it back for, is
// refused before anything changes: no docker call, no engine step, the
// configuration and the machine's region as they were.
func TestRestoreRefusesARegionItCannotPutBack(t *testing.T) {
	file := func(content string) func(*restoreScenario) {
		return func(r *restoreScenario) {
			if err := os.WriteFile(filepath.Join(r.dir, linkRegionPart), []byte(content), 0600); err != nil {
				t.Fatal(err)
			}
		}
	}
	unreadable := "its link-region does not hold a relay region's number, so the link could not run on it; nothing was changed"
	for name, c := range map[string]struct {
		edit func(*restoreScenario)
		want string
	}{
		"no number": {file("eu\n"), unreadable},
		"empty":     {file(""), unreadable},
		"zero":      {file("0\n"), unreadable},
		"padded":    {file("07\n"), unreadable},
		"spaced":    {file(" 7\n"), unreadable},
		"no link service": {func(r *restoreScenario) {
			compose := strings.Replace(read(t, filepath.Join(r.dir, "compose")), "\n  link:\n", "\n  other:\n", 1)
			if err := os.WriteFile(filepath.Join(r.dir, "compose"), []byte(compose), 0600); err != nil {
				t.Fatal(err)
			}
		}, "it holds the link's relay region (link-region), but its compose file declares no link service to put it back for; nothing was changed"},
	} {
		t.Run(name, func(t *testing.T) {
			r := regionScenario(t)
			r.linkRegion("3\n")
			c.edit(r)
			before := read(t, filepath.Join(r.project, "docker-compose.yml"))
			out, err := r.restore(true)
			if want := r.dir + " cannot be restored: " + c.want; err == nil || err.Error() != want || out != "" {
				t.Fatalf("restore answered %v and printed %q, want %q and nothing printed", err, out, want)
			}
			if log := r.log(); log != nil {
				t.Errorf("docker or the engine ran before the refusal:\n%s", strings.Join(log, "\n"))
			}
			r.configAsBefore(before, string(r.live))
			if got := read(t, r.machineRegion()); got != "3\n" {
				t.Errorf("the machine's region is %q, want it as it was", got)
			}
		})
	}
}

// A restore refused after the stop leaves the machine's region as it was,
// the region being the last part put back; and a write of the region that
// fails leaves it whole, the one before, with the restore undeclared and
// barred, which the same restore run again puts back from the start.
func TestARestoreRefusedOrCutShortLeavesTheMachinesRegion(t *testing.T) {
	t.Run("refused", func(t *testing.T) {
		r := regionScenario(t)
		r.linkRegion("3\n")
		r.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:12Z"}]}`+"\n")
		if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "every server of the database stopped") {
			t.Fatalf("restore answered %v\n%s", err, out)
		}
		r.stoppedUndeclared()
		if got := read(t, r.machineRegion()); got != "3\n" || slices.ContainsFunc(r.log(), writesRegion) {
			t.Errorf("the machine's region is %q, want it as it was and no write run:\n%s", got, strings.Join(r.log(), "\n"))
		}
	})
	t.Run("the write fails", func(t *testing.T) {
		r := regionScenario(t)
		r.linkRegion("3\n")
		r.answer("link-write.exit", "1")
		out, err := r.restore(true)
		if err == nil || !strings.Contains(err.Error(), "Putting the snapshot back failed: the link's relay region could not be written"+regionUnwritten+"") || !strings.Contains(err.Error(), "run `"+restoreCommand(r.dir)+"` again") {
			t.Fatalf("restore answered %v\n%s", err, out)
		}
		if got := read(t, r.machineRegion()); got != "3\n" {
			t.Errorf("the machine's region is %q, want it whole as it was", got)
		}
		log := r.log()
		if slices.ContainsFunc(log, func(line string) bool {
			return strings.Contains(line, testMark) || strings.HasPrefix(line, "ENGINE start")
		}) {
			t.Errorf("the restore went on past the failed write:\n%s", strings.Join(log, "\n"))
		}
		r.barred()
		r.answer("link-write.exit", "0")
		if err := os.Remove(filepath.Join(r.fake, "link-write.exit")); err != nil {
			t.Fatal(err)
		}
		if out, err := r.restore(true); err != nil {
			t.Fatalf("the restore run again answered %v\n%s", err, out)
		}
		if region, err := link.ReadRegion(r.machineRegion()); err != nil || region != 7 {
			t.Errorf("after the restore run again the link service reads region %d (%v), want 7", region, err)
		}
	})
}

// The region's script, cut short at its rename, leaves the folder as it
// was: the region before whole, and no file beside it.
func TestTheRegionsScriptRemovesItsFileWhenItFails(t *testing.T) {
	folder, bin := t.TempDir(), t.TempDir()
	region := filepath.Join(folder, filepath.Base(link.RegionFile))
	if err := os.WriteFile(region, []byte("3\n"), 0600); err != nil {
		t.Fatal(err)
	}
	// Asked what it is, it says as macOS's does; only a rename leaves a trace.
	if err := os.WriteFile(filepath.Join(bin, "mv"), []byte("#!/bin/sh\n[ \"$1\" = --version ] && exit 64\ncat '"+folder+"/.region-restore' >'"+bin+"/reached'\nexit 1\n"), 0755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	if out, err := exec.Command("sh", "-c", containerPrograms+linkRegionScript, "sh", region, "7").CombinedOutput(); err == nil {
		t.Fatalf("the script answered no failure:\n%s", out)
	}
	if got := read(t, filepath.Join(bin, "reached")); got != "7\n" {
		t.Fatalf("the script failed before its rename, whose file held %q", got)
	}
	if entries, _ := os.ReadDir(folder); len(entries) != 1 || read(t, region) != "3\n" {
		t.Errorf("the failed script left %d entries and the region %q, want the region before alone", len(entries), read(t, region))
	}
}
